// Caffeinater — a menu bar toggle for /usr/bin/caffeinate.
// On AC power it runs `caffeinate -dimsu`, on battery `caffeinate -dimu`
// (-s is only honoured on AC). Power changes are event-driven (no polling).
// Optional timeout: passed to caffeinate as -t, with a wall-clock backup timer.

import AppKit
import IOKit.ps

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private static let durations: [(title: String, seconds: TimeInterval?)] = [
        ("Unlimited", nil),
        ("15 minutes", 15 * 60),
        ("30 minutes", 30 * 60),
        ("1 hour", 60 * 60),
        ("2 hours", 2 * 60 * 60),
        ("4 hours", 4 * 60 * 60),
        ("8 hours", 8 * 60 * 60),
    ]
    private static let durationKey = "durationSeconds" // 0 = unlimited

    private var statusItem: NSStatusItem!
    private let toggleItem = NSMenuItem(title: "Enable", action: #selector(toggle), keyEquivalent: "")
    private let infoItem = NSMenuItem(title: "", action: nil, keyEquivalent: "")
    private var durationItems: [NSMenuItem] = []

    private var process: Process?
    private var wantActive = false
    private var currentOnAC = false
    private var powerSource: CFRunLoopSource?

    private var selectedDuration: TimeInterval?   // nil = unlimited
    private var deadline: Date?
    private var deadlineTimer: DispatchSourceTimer?

    // Restart protection if caffeinate dies unexpectedly.
    private var recentFailures: [Date] = []

    func applicationDidFinishLaunching(_ notification: Notification) {
        let saved = UserDefaults.standard.double(forKey: Self.durationKey)
        selectedDuration = saved > 0 ? saved : nil

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.toolTip = "Caffeinater"

        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.delegate = self
        toggleItem.target = self
        infoItem.isEnabled = false
        menu.addItem(toggleItem)
        menu.addItem(infoItem)
        menu.addItem(.separator())

        let durationMenu = NSMenu()
        durationMenu.autoenablesItems = false
        for (index, d) in Self.durations.enumerated() {
            let item = NSMenuItem(title: d.title, action: #selector(selectDuration(_:)), keyEquivalent: "")
            item.target = self
            item.tag = index
            durationMenu.addItem(item)
            durationItems.append(item)
        }
        let durationItem = NSMenuItem(title: "Duration", action: nil, keyEquivalent: "")
        durationItem.submenu = durationMenu
        menu.addItem(durationItem)

        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit Caffeinater", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
        statusItem.menu = menu

        currentOnAC = Self.isOnACPower()
        startPowerNotifications()
        refreshUI()
    }

    func applicationWillTerminate(_ notification: Notification) {
        deactivate()
    }

    // MARK: - Menu

    func menuWillOpen(_ menu: NSMenu) { refreshUI() }

    @objc private func toggle() {
        if wantActive { deactivate() } else { activate() }
        refreshUI()
    }

    @objc private func selectDuration(_ sender: NSMenuItem) {
        selectedDuration = Self.durations[sender.tag].seconds
        UserDefaults.standard.set(selectedDuration ?? 0, forKey: Self.durationKey)
        if wantActive { activate() } // restart the countdown with the new duration
        refreshUI()
    }

    private func refreshUI() {
        let running = process?.isRunning == true
        let symbol = running ? "cup.and.saucer.fill" : "cup.and.saucer"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: running ? "Caffeinate on" : "Caffeinate off")
        image?.isTemplate = true
        statusItem.button?.image = image

        let selectedTitle = Self.durations.first { $0.seconds == selectedDuration }?.title ?? "Unlimited"
        toggleItem.title = wantActive ? "Disable" : "Enable (\(selectedTitle))"
        toggleItem.state = running ? .on : .off
        for item in durationItems {
            item.state = Self.durations[item.tag].seconds == selectedDuration ? .on : .off
        }

        let power = currentOnAC ? "AC power" : "Battery"
        if running {
            var text = "Active: caffeinate \(Self.flags(onAC: currentOnAC)) (\(power))"
            if let deadline { text += " · \(Self.format(deadline.timeIntervalSinceNow)) left" }
            infoItem.title = text
        } else {
            infoItem.title = "Inactive (\(power))"
        }
    }

    private static func format(_ seconds: TimeInterval) -> String {
        let minutes = max(1, Int((seconds / 60).rounded(.up)))
        return minutes >= 60 ? String(format: "%dh %02dm", minutes / 60, minutes % 60) : "\(minutes) min"
    }

    // MARK: - Activation

    private func activate() {
        wantActive = true
        recentFailures.removeAll()
        deadline = selectedDuration.map { Date().addingTimeInterval($0) }
        scheduleDeadlineTimer()
        startCaffeinate()
    }

    private func deactivate() {
        wantActive = false
        deadline = nil
        deadlineTimer?.cancel()
        deadlineTimer = nil
        stopCaffeinate()
    }

    private func scheduleDeadlineTimer() {
        deadlineTimer?.cancel()
        deadlineTimer = nil
        guard let deadline else { return }
        // Wall-clock timer: still fires correctly after the Mac wakes from sleep.
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(wallDeadline: .now() + max(0, deadline.timeIntervalSinceNow), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in
            self?.deactivate()
            self?.refreshUI()
        }
        timer.resume()
        deadlineTimer = timer
    }

    // MARK: - caffeinate

    private static func flags(onAC: Bool) -> String { onAC ? "-dimsu" : "-dimu" }

    private func startCaffeinate() {
        stopCaffeinate()
        // -w <our pid>: caffeinate exits by itself if this app dies or is force-quit,
        // so it can never be left running as an orphan.
        var args = [Self.flags(onAC: currentOnAC), "-w", String(ProcessInfo.processInfo.processIdentifier)]
        if let deadline {
            let remaining = Int(deadline.timeIntervalSinceNow.rounded(.up))
            guard remaining > 0 else { deactivate(); return }
            args += ["-t", String(remaining)]
        }

        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/caffeinate")
        p.arguments = args
        p.standardInput = FileHandle.nullDevice
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        p.terminationHandler = { [weak self] proc in
            DispatchQueue.main.async { self?.caffeinateExited(proc) }
        }
        do {
            try p.run()
            process = p
        } catch {
            NSLog("Caffeinater: failed to launch caffeinate: \(error)")
            deactivate()
        }
    }

    private func stopCaffeinate() {
        guard let p = process else { return }
        process = nil
        p.terminationHandler = nil
        if p.isRunning { p.terminate() }
    }

    private func caffeinateExited(_ proc: Process) {
        // Ignore exits of processes we already replaced or stopped on purpose.
        guard proc === process else { return }
        process = nil
        if wantActive {
            if let deadline, deadline.timeIntervalSinceNow <= 2 {
                deactivate() // timeout reached normally
            } else {
                // Unexpected exit (e.g. killed externally): relaunch, but give up
                // if it keeps dying so we never spin in a crash loop.
                let now = Date()
                recentFailures = recentFailures.filter { now.timeIntervalSince($0) < 60 } + [now]
                if recentFailures.count <= 3 {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                        guard let self, self.wantActive, self.process == nil else { return }
                        self.startCaffeinate()
                        self.refreshUI()
                    }
                } else {
                    NSLog("Caffeinater: caffeinate keeps exiting; disabled.")
                    deactivate()
                }
            }
        }
        refreshUI()
    }

    // MARK: - Power source

    static func isOnACPower() -> Bool {
        guard let snapshot = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let type = IOPSGetProvidingPowerSourceType(snapshot)?.takeUnretainedValue() else {
            return true // Desktops without a battery report AC; default to AC.
        }
        return (type as String) == kIOPMACPowerKey
    }

    private func startPowerNotifications() {
        // Fires only when switching between unlimited (AC) and limited (battery) power,
        // not on every battery-percentage tick.
        let context = Unmanaged.passUnretained(self).toOpaque()
        guard let source = IOPSCreateLimitedPowerNotification({ ctx in
            guard let ctx else { return }
            Unmanaged<AppDelegate>.fromOpaque(ctx).takeUnretainedValue().powerChanged()
        }, context)?.takeRetainedValue() else { return }
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .defaultMode)
        powerSource = source
    }

    private func powerChanged() {
        let onAC = Self.isOnACPower()
        guard onAC != currentOnAC else { return }
        currentOnAC = onAC
        if wantActive { startCaffeinate() } // restart with the right flags, same deadline
        refreshUI()
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory) // menu bar only, no Dock icon
app.run()
