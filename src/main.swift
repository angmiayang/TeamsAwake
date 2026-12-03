// TeamsAwake — a menu-bar app that stops Microsoft Teams from flipping to "Away".
//
// It never sets your Teams status. It only keeps macOS from reporting you idle,
// so Teams' own logic decides what to show: Available stays Available, a manual
// Busy stays Busy, and calls still show "In a call".

import AppKit
import ServiceManagement

// MARK: - Idle / system probes

enum System {
    /// Seconds since the last real keyboard/mouse/trackpad event — the same
    /// clock Teams reads to decide you are inactive.
    ///
    /// Note: kCGAnyInputEventType (0xFFFFFFFF) collides with the raw value of
    /// .tapDisabledByUserInput, so that case *is* the "any input" constant here.
    static var idleSeconds: Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState,
                                                eventType: .tapDisabledByUserInput)
    }

    static var screenIsLocked: Bool {
        guard let d = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (d["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }

    static var teamsIsRunning: Bool {
        NSWorkspace.shared.runningApplications.contains(where: isTeams)
    }

    /// When the Teams app was opened (earliest if several Teams windows/apps run).
    static var teamsOpenedAt: Date? {
        NSWorkspace.shared.runningApplications.filter(isTeams).compactMap(\.launchDate).min()
    }

    static func isTeams(_ app: NSRunningApplication) -> Bool {
        TeamsMatch.isTeams(bundleID: app.bundleIdentifier, name: app.localizedName,
                           isRegularApp: app.activationPolicy == .regular)
    }

    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    /// Post a mouse-moved event at the cursor's current position: resets the
    /// idle timer, moves the pointer zero pixels. Needs Accessibility access.
    @discardableResult
    static func resetIdleTimer() -> Bool {
        guard let probe = CGEvent(source: nil) else { return false }
        guard let move = CGEvent(mouseEventSource: nil,
                                 mouseType: .mouseMoved,
                                 mouseCursorPosition: probe.location,
                                 mouseButton: .left) else { return false }
        move.post(tap: .cghidEventTap)
        return true
    }

    static func openAccessibilitySettings() {
        let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        NSWorkspace.shared.open(url)
    }
}

// MARK: - Preferences

enum Prefs {
    private static let d = UserDefaults.standard
    private static let defaults: [String: Any] = [
        "enabled": true, "thresholdSeconds": 170.0,
        "respectLock": true, "requireTeams": true,
        "iconPointSize": 17.0,
        "followTeams": true,
        "capMinutes": 60.0,
        "activeHoursEnabled": false, "activeStart": 510, "activeEnd": 1080,
        "activeWeekdaysOnly": true,
        "pausedUntil": 0.0,
    ]
    static func registerDefaults() { d.register(defaults: defaults) }

    static var enabled: Bool {
        get { d.bool(forKey: "enabled") } set { d.set(newValue, forKey: "enabled") } }
    static var thresholdSeconds: Double {
        get { d.double(forKey: "thresholdSeconds") } set { d.set(newValue, forKey: "thresholdSeconds") } }
    static var respectLock: Bool {
        get { d.bool(forKey: "respectLock") } set { d.set(newValue, forKey: "respectLock") } }
    static var requireTeams: Bool {
        get { d.bool(forKey: "requireTeams") } set { d.set(newValue, forKey: "requireTeams") } }
    static var followTeams: Bool {
        get { d.bool(forKey: "followTeams") } set { d.set(newValue, forKey: "followTeams") } }

    /// Stop nudging after this many minutes with no real input; 0 = never.
    static var capMinutes: Double {
        get { d.double(forKey: "capMinutes") } set { d.set(newValue, forKey: "capMinutes") } }
    static var activeHoursEnabled: Bool {
        get { d.bool(forKey: "activeHoursEnabled") } set { d.set(newValue, forKey: "activeHoursEnabled") } }
    /// Minutes since midnight.
    static var activeStart: Int {
        get { d.integer(forKey: "activeStart") } set { d.set(newValue, forKey: "activeStart") } }
    static var activeEnd: Int {
        get { d.integer(forKey: "activeEnd") } set { d.set(newValue, forKey: "activeEnd") } }
    static var activeWeekdaysOnly: Bool {
        get { d.bool(forKey: "activeWeekdaysOnly") } set { d.set(newValue, forKey: "activeWeekdaysOnly") } }
    /// Unix time until which nudging is paused; 0 = not paused. Persisted so a
    /// relaunch does not silently cancel a pause.
    static var pausedUntil: Double {
        get { d.double(forKey: "pausedUntil") } set { d.set(newValue, forKey: "pausedUntil") } }
    static var isPaused: Bool { pausedUntil > Date().timeIntervalSince1970 }

    /// Menu-bar glyph size in points. macOS default for status items is ~15.
    static var iconPointSize: Double {
        get { d.double(forKey: "iconPointSize") } set { d.set(newValue, forKey: "iconPointSize") } }
}

// MARK: - App

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {

    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var timer: Timer?
    private var lastAction = "not run yet"
    private var revealUntil: Date?
    private var nudgeCount = 0
    private var onSince: Date? = Prefs.enabled ? Date() : nil
    private var governor = NudgeGovernor()
    private var trustWatcher = TrustWatcher()
    private var preciseTimer: Timer?

    private let pollInterval: TimeInterval = 20

    func applicationDidFinishLaunching(_ n: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        statusItem.menu = menu
        refreshIcon()

        timer = Timer.scheduledTimer(withTimeInterval: pollInterval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        timer?.tolerance = 5

        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(appLaunched(_:)),
                       name: NSWorkspace.didLaunchApplicationNotification, object: nil)
        nc.addObserver(self, selector: #selector(appTerminated(_:)),
                       name: NSWorkspace.didTerminateApplicationNotification, object: nil)

        tick()
    }

    // MARK: core loop

    private func tick() {
        // Re-evaluate the icon on EVERY exit path. Trust can be granted or
        // revoked while running, and the early returns below must not strand
        // a stale glyph in the menu bar.
        defer { refreshIcon(); updateVisibility(); schedulePrecise() }

        // Before any early return: losing access must be noticed even while
        // paused, locked or outside active hours.
        if let alert = trustWatcher.observe(trusted: System.hasAccessibility, nudgeNeeded: false) {
            warnAboutAccess(alert)
        }

        guard Prefs.enabled else { lastAction = "paused"; return }

        if Prefs.pausedUntil > 0 {
            if Prefs.isPaused {
                lastAction = "paused until " + Self.stamp.string(from: Date(timeIntervalSince1970: Prefs.pausedUntil))
                return
            }
            Prefs.pausedUntil = 0   // pause has expired
        }

        if Prefs.respectLock && System.screenIsLocked { lastAction = "idle — screen locked"; return }
        if Prefs.requireTeams && !System.teamsIsRunning { lastAction = "idle — Teams not running"; return }
        if Prefs.activeHoursEnabled &&
            !ActiveHours.contains(Date(), startMinute: Prefs.activeStart,
                                  endMinute: Prefs.activeEnd, weekdaysOnly: Prefs.activeWeekdaysOnly) {
            lastAction = "idle — outside active hours"; return
        }

        let now = Date()
        let idle = System.idleSeconds
        let cap: TimeInterval? = Prefs.capMinutes > 0 ? Prefs.capMinutes * 60 : nil

        switch governor.observe(now: now, idle: idle, threshold: Prefs.thresholdSeconds, cap: cap) {
        case .wait:
            lastAction = String(format: "watching (idle %.0fs)", idle)
        case .capped:
            lastAction = "stopped — no input for \(Int(Prefs.capMinutes)) min, letting your Mac idle"
        case .nudge:
            guard System.hasAccessibility else {
                lastAction = "BLOCKED — needs Accessibility access"
                if let alert = trustWatcher.observe(trusted: false, nudgeNeeded: true) {
                    warnAboutAccess(alert)
                }
                return
            }
            if System.resetIdleTimer() {
                governor.didNudge(at: now, idleBefore: idle)
                nudgeCount += 1
                lastAction = "reset idle timer at " + Self.clock.string(from: now)
            } else {
                lastAction = "FAILED — could not post the input event"
            }
        }
    }

    /// The 20 s poll is only for noticing state changes. The nudge itself is
    /// scheduled for the exact moment idle reaches the threshold, so the margin
    /// before Teams' own cut-off is the threshold, not threshold + poll jitter.
    private func schedulePrecise() {
        preciseTimer?.invalidate()
        preciseTimer = nil
        guard Prefs.enabled else { return }
        let remaining = Prefs.thresholdSeconds - System.idleSeconds
        guard remaining > 0 else { return }   // already past it; the poll covers the rest
        let t = Timer(timeInterval: remaining + 0.25, repeats: false) { [weak self] _ in self?.tick() }
        t.tolerance = 0.5
        RunLoop.main.add(t, forMode: .common)   // .common: also fires while the menu is open
        preciseTimer = t
    }

    // MARK: access warning

    /// A glyph change is easy to miss and the failure is silent, so interrupt once.
    /// Deferred to the next run-loop turn: tick() must not sit inside a modal alert.
    private func warnAboutAccess(_ kind: TrustWatcher.Alert) {
        DispatchQueue.main.async { [weak self] in
            let a = NSAlert()
            a.alertStyle = .warning
            switch kind {
            case .lost:
                a.messageText = "TeamsAwake lost Accessibility access"
                a.informativeText = "macOS has stopped letting TeamsAwake reset the idle timer, so Teams will go Away when you are idle.\n\nThis usually follows a rebuild or update of the app, or access being switched off in System Settings. If the switch still looks on, select TeamsAwake in the list, remove it with the − button, and grant access again."
            case .blocked:
                a.messageText = "TeamsAwake cannot keep you Available"
                a.informativeText = "You have been idle long enough for Teams to go Away, but TeamsAwake does not have Accessibility access, so macOS discarded its input event.\n\nGrant access, or remove a stale TeamsAwake entry with the − button and add it again."
            }
            a.addButton(withTitle: "Open Settings")
            a.addButton(withTitle: "Later")
            NSApp.activate(ignoringOtherApps: true)   // accessory apps are not frontmost by default
            if a.runModal() == .alertFirstButtonReturn { self?.grantAccess() }
        }
    }

    // MARK: following Teams

    private func isTeams(_ n: Notification) -> Bool {
        guard let app = n.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
        else { return false }
        return System.isTeams(app)
    }

    @objc private func appLaunched(_ n: Notification) {
        guard isTeams(n) else { return }
        tick()
    }

    @objc private func appTerminated(_ n: Notification) {
        guard isTeams(n) else { return }
        tick()
    }

    /// Hide the glyph while Teams is closed, but never hide it when setup is
    /// still incomplete or the user has just reopened the app to reach settings.
    private func updateVisibility() {
        statusItem.isVisible = IconVisibility.shouldShow(
            trusted: System.hasAccessibility,
            revealed: (revealUntil ?? .distantPast) > Date(),
            followTeams: Prefs.followTeams,
            requireTeams: Prefs.requireTeams,
            teamsRunning: System.teamsIsRunning)
    }

    /// Reopening the app from Finder reveals a hidden icon for a minute.
    func applicationShouldHandleReopen(_ sender: NSApplication,
                                       hasVisibleWindows flag: Bool) -> Bool {
        revealUntil = Date().addingTimeInterval(60)
        updateVisibility()
        return true
    }

    private static let clock: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm:ss"; return f
    }()
    private static let hm: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "HH:mm"; return f
    }()
    private static let stamp: DateFormatter = {
        let f = DateFormatter(); f.dateFormat = "EEE HH:mm"; return f
    }()

    private func refreshIcon() {
        guard let button = statusItem.button else { return }
        let ok = System.hasAccessibility
        let active = Prefs.enabled && !Prefs.isPaused
        let name = !ok ? "exclamationmark.triangle"
                 : active ? "bolt.circle.fill" : "bolt.slash.circle"
        let label = !ok ? "TeamsAwake — Accessibility access required"
                  : active ? "TeamsAwake — keeping you Available" : "TeamsAwake — paused"
        let cfg = NSImage.SymbolConfiguration(pointSize: Prefs.iconPointSize, weight: .regular)
        let img = NSImage(systemSymbolName: name, accessibilityDescription: label)?
            .withSymbolConfiguration(cfg)
        img?.isTemplate = true
        button.image = img
        button.toolTip = label
    }

    // MARK: menu

    func menuWillOpen(_ menu: NSMenu) { refreshIcon(); rebuildMenu() }

    private func rebuildMenu() {
        menu.removeAllItems()

        // Other settings keep their saved values; change them with `defaults write` (see README).
        if !System.hasAccessibility {
            let warn = NSMenuItem(title: "⚠  Grant Accessibility access…",
                                  action: #selector(grantAccess), keyEquivalent: "")
            warn.target = self
            menu.addItem(warn)
            menu.addItem(.separator())
        }

        menu.addItem(toggleRow())
        if Prefs.isPaused {   // a pause set by an older version
            let resume = NSMenuItem(title: "Resume now", action: #selector(resumeNow), keyEquivalent: "")
            resume.target = self
            menu.addItem(resume)
        }
        if let opened = System.teamsOpenedAt {
            let fmt = Calendar.current.isDateInToday(opened) ? Self.hm : Self.stamp
            menu.addItem(info("Teams opened: \(fmt.string(from: opened))"))
        } else {
            menu.addItem(info("Teams: not running"))
        }
        menu.addItem(info("On for: " + (onSince.map { Self.duration(since: $0) } ?? "off")))

        menu.addItem(.separator())
        let login = NSMenuItem(title: "Open at login",
                               action: #selector(toggleLoginItem), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)

        let quit = NSMenuItem(title: "Quit TeamsAwake",
                              action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    /// A real on/off switch at the top of the menu.
    private func toggleRow() -> NSMenuItem {
        let item = NSMenuItem()
        let row = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 34))

        let label = NSTextField(labelWithString: "Keep me Available")
        label.font = NSFont.menuFont(ofSize: 14)
        label.frame = NSRect(x: 14, y: 8, width: 170, height: 18)

        let sw = NSSwitch(frame: NSRect(x: 200, y: 6, width: 40, height: 22))
        sw.state = Prefs.enabled ? .on : .off
        sw.target = self
        sw.action = #selector(switchFlipped(_:))

        row.addSubview(label)
        row.addSubview(sw)
        item.view = row
        return item
    }

    private static func duration(since start: Date) -> String {
        let f = DateComponentsFormatter()
        f.allowedUnits = [.hour, .minute]; f.unitsStyle = .abbreviated
        return f.string(from: start, to: Date()) ?? "-"
    }

    @objc private func switchFlipped(_ sender: NSSwitch) {
        Prefs.enabled = (sender.state == .on)
        onSince = Prefs.enabled ? Date() : nil
        refreshIcon()
        tick()
        menu.cancelTracking()
    }

    private func info(_ s: String) -> NSMenuItem {
        let i = NSMenuItem(title: s, action: nil, keyEquivalent: "")
        i.isEnabled = false
        return i
    }

    // MARK: actions

    @objc private func resumeNow() { Prefs.pausedUntil = 0; tick() }

    @objc private func grantAccess() {
        // Triggers the system prompt, then opens the settings pane.
        AXIsProcessTrustedWithOptions([kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary)
        System.openAccessibilitySettings()
    }


    @objc private func toggleLoginItem() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            let a = NSAlert()
            a.messageText = "Could not change the login item"
            a.informativeText = "\(error.localizedDescription)\n\nThis usually works only once the app is in /Applications."
            a.runModal()
        }
    }
}

// MARK: - main

Prefs.registerDefaults()   // once, before anything reads a preference
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)   // menu bar only, no Dock icon
app.run()
