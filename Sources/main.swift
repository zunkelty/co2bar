import AppKit
import ServiceManagement

enum AirQuality: Equatable, CaseIterable {
    case good, fair, poor

    init(ppm: Int) {
        if ppm > Config.poorAbove { self = .poor }
        else if ppm >= Config.fairFrom { self = .fair }
        else { self = .good }
    }

    var color: NSColor {
        switch self {
        case .good: return .systemGreen
        case .fair: return .systemYellow
        case .poor: return .systemRed
        }
    }

    var label: String {
        switch self {
        case .good: return "Good"
        case .fair: return "Fair"
        case .poor: return "Open a window"
        }
    }
}

enum DisplayState {
    case needsBoard
    case loading
    case signingIn
    case signedOut
    case reading(Reading)
    case failed(String, last: Reading?)
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var honeycomb: Honeycomb?
    private let slack = SlackStatusSync()
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private var state = DisplayState.loading
    private var lastReading: Reading?
    private var readingPeriod = Config.defaultReadingPeriod
    private var isFetching = false
    private var pollTask: Task<Void, Never>?
    private let pollingActivity = ProcessInfo.processInfo.beginActivity(
        options: .userInitiatedAllowingIdleSystemSleep,
        reason: "App Nap would delay polls by minutes, leaving the CO₂ value outdated"
    )

    private var isSignedIn: Bool { honeycomb?.isSignedIn ?? false }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
        render()

        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.restartPolling() }
        }

        if let board = Self.boardFromLaunchArguments() {
            if board.host != Board.load()?.host { Honeycomb.forgetTokens() }
            board.save()
            use(board)
        } else if let board = Board.load() {
            use(board)
        } else {
            askForBoard()
        }
    }

    private static func boardFromLaunchArguments() -> Board? {
        let arguments = CommandLine.arguments
        guard let flag = arguments.firstIndex(of: "--board"), flag + 1 < arguments.count else { return nil }
        return Board.parse(arguments[flag + 1])
    }

    private func use(_ board: Board) {
        honeycomb = Honeycomb(board: board)
        lastReading = nil
        readingPeriod = Config.defaultReadingPeriod
        if isSignedIn {
            restartPolling()
        } else {
            Task { await signIn() }
        }
    }

    @objc private func askForBoard() {
        guard let board = promptForBoardURL(current: honeycomb?.board.url) else {
            if honeycomb == nil {
                state = .needsBoard
                render()
            }
            return
        }
        if board.host != honeycomb?.board.host {
            Honeycomb.forgetTokens()
        }
        board.save()
        use(board)
    }

    private func promptForBoardURL(current: URL?) -> Board? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "https://ui.honeycomb.io/<team>/environments/<env>/board/<id>/…"
        field.stringValue = current?.absoluteString ?? ""

        var message = "Paste the link to the Honeycomb board that shows the CO₂ level."
        while true {
            let alert = NSAlert()
            alert.messageText = "Honeycomb board"
            alert.informativeText = message
            alert.accessoryView = field
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.window.initialFirstResponder = field
            NSApp.activate(ignoringOtherApps: true)
            guard alert.runModal() == .alertFirstButtonReturn else { return nil }
            if let board = Board.parse(field.stringValue) { return board }
            message = "That is not a Honeycomb board link. It looks like https://ui.honeycomb.io/<team>/environments/<env>/board/<id>/<name>."
        }
    }

    private func restartPolling() {
        pollTask?.cancel()
        pollTask = Task {
            while !Task.isCancelled, await fetch() {
                try? await Task.sleep(for: .seconds(nextPollDelay()))
            }
        }
    }

    // A reading becomes queryable 3–15 s after its timestamp, so poll quickly only in that window.
    private func nextPollDelay() -> TimeInterval {
        guard let lastReading else { return Config.fallbackPollInterval }
        let due = lastReading.time.addingTimeInterval(readingPeriod)
        let untilDue = due.timeIntervalSinceNow
        if untilDue > 0 { return untilDue }
        if untilDue > -Config.burstWindow { return Config.burstPollInterval }
        return Config.fallbackPollInterval
    }

    /// Returns false when polling should stop because there is no signed-in board.
    private func fetch() async -> Bool {
        guard let honeycomb else { return false }
        guard honeycomb.isSignedIn else {
            if case .signingIn = state { return false }
            state = .signedOut
            render()
            Task { await syncSlack() }
            return false
        }
        guard !isFetching else { return true }
        isFetching = true
        defer { isFetching = false }
        do {
            let snapshot = try await honeycomb.latestCO2()
            lastReading = snapshot.latest
            readingPeriod = snapshot.readingPeriod ?? readingPeriod
            state = .reading(snapshot.latest)
        } catch HoneycombError.signedOut {
            state = .signedOut
            render()
            Task { await syncSlack() }
            return false
        } catch {
            state = .failed(error.localizedDescription, last: lastReading)
        }
        render()
        Task { await syncSlack() }
        return true
    }

    private func syncSlack() async {
        switch state {
        case .reading(let reading):
            await slack.sync(reading: reading, isStale: isStale(reading))
        case .failed(_, last: .some(let reading)):
            await slack.sync(reading: reading, isStale: isStale(reading))
        case .needsBoard, .loading, .signingIn, .signedOut, .failed:
            await slack.sync(reading: nil, isStale: true)
        }
    }

    @objc private func signInFromMenu() {
        Task { await signIn() }
    }

    private func signIn() async {
        guard let honeycomb else { return }
        state = .signingIn
        render()
        do {
            try await honeycomb.signIn()
            restartPolling()
        } catch {
            state = .failed("Sign-in failed: \(error.localizedDescription)", last: lastReading)
            render()
        }
    }

    @objc private func signOut() {
        pollTask?.cancel()
        honeycomb?.signOut()
        lastReading = nil
        state = .signedOut
        render()
        Task { await syncSlack() }
    }

    @objc private func refreshNow() {
        restartPolling()
    }

    @objc private func openBoard() {
        if let url = honeycomb?.board.url { NSWorkspace.shared.open(url) }
    }

    @objc private func toggleSlackSync() {
        Task {
            await slack.setEnabled(!slack.isEnabled)
            if slack.isEnabled {
                await syncSlack()
            }
        }
    }

    @objc private func askForSlackToken() {
        guard let rawToken = promptForSlackToken() else { return }
        Task {
            do {
                _ = try await slack.connect(token: rawToken)
                await syncSlack()
            } catch {
                let alert = NSAlert()
                alert.alertStyle = .warning
                alert.messageText = "Could not connect to Slack"
                alert.informativeText = error.localizedDescription
                alert.addButton(withTitle: "OK")
                NSApp.activate(ignoringOtherApps: true)
                alert.runModal()
            }
        }
    }

    @objc private func disconnectSlack() {
        Task { await slack.disconnect() }
    }

    private func promptForSlackToken() -> String? {
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 420, height: 24))
        field.placeholderString = "xoxp-…"

        var message = "Paste a Slack User OAuth Token (xoxp-…) with users.profile:write (and users.profile:read so manual statuses aren't overwritten)."
        while true {
            let alert = NSAlert()
            alert.messageText = "Connect Slack"
            alert.informativeText = message
            alert.accessoryView = field
            alert.addButton(withTitle: "Save")
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Open api.slack.com")
            alert.window.initialFirstResponder = field
            NSApp.activate(ignoringOtherApps: true)
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                do {
                    return try SlackStatusSync.validateTokenFormat(field.stringValue)
                } catch {
                    message = error.localizedDescription
                }
            case .alertThirdButtonReturn:
                if let url = URL(string: "https://api.slack.com/apps") {
                    NSWorkspace.shared.open(url)
                }
            default:
                return nil
            }
        }
    }

    @objc private func toggleLaunchAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    private func render() {
        statusItem.button?.attributedTitle = title()
    }

    private func title() -> NSAttributedString {
        let font = NSFont.monospacedDigitSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        let text = NSMutableAttributedString()
        func append(_ string: String, color: NSColor = .labelColor) {
            text.append(NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color]))
        }

        switch state {
        case .reading(let reading) where !isStale(reading):
            append("● ", color: AirQuality(ppm: reading.ppm).color)
            append("\(reading.ppm) ppm")
        case .reading(let reading), .failed(_, last: .some(let reading)):
            append("● ", color: .tertiaryLabelColor)
            append("\(reading.ppm) ppm", color: .secondaryLabelColor)
        case .needsBoard, .loading, .signingIn, .signedOut, .failed:
            append("CO₂ –", color: .secondaryLabelColor)
        }
        return text
    }

    private func isStale(_ reading: Reading) -> Bool {
        Date().timeIntervalSince(reading.time) > Config.staleAfter
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        for line in statusLines() {
            let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }
        menu.addItem(.separator())

        if isSignedIn {
            menu.addItem(item("Refresh Now", #selector(refreshNow), key: "r"))
        }
        if honeycomb != nil {
            menu.addItem(item("Open Board in Honeycomb", #selector(openBoard), key: "o"))
        }
        menu.addItem(item(honeycomb == nil ? "Set Board…" : "Change Board…", #selector(askForBoard)))
        menu.addItem(.separator())

        if slack.isConnected {
            let syncItem = item("Sync Slack Status", #selector(toggleSlackSync))
            syncItem.state = slack.isEnabled ? .on : .off
            menu.addItem(syncItem)
            menu.addItem(item("Change Slack Token…", #selector(askForSlackToken)))
            menu.addItem(item("Disconnect Slack", #selector(disconnectSlack)))
        } else {
            menu.addItem(item("Connect Slack…", #selector(askForSlackToken)))
        }
        menu.addItem(.separator())

        let launchAtLogin = item("Launch at Login", #selector(toggleLaunchAtLogin))
        launchAtLogin.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(launchAtLogin)
        if isSignedIn {
            menu.addItem(item("Sign Out of Honeycomb", #selector(signOut)))
        } else if case .signingIn = state {
            menu.addItem(item("Restart Sign-In…", #selector(signInFromMenu)))
        } else if honeycomb != nil {
            menu.addItem(item("Sign In to Honeycomb…", #selector(signInFromMenu)))
        }
        menu.addItem(.separator())
        menu.addItem(NSMenuItem(title: "Quit CO2 Bar", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"))
    }

    private func item(_ title: String, _ action: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: key)
        item.target = self
        return item
    }

    private func statusLines() -> [String] {
        var lines: [String]
        switch state {
        case .needsBoard:
            lines = ["No Honeycomb board set"]
        case .loading:
            lines = ["Loading…"]
        case .signingIn:
            lines = ["Waiting for Honeycomb sign-in in your browser…"]
        case .signedOut:
            lines = ["Not signed in to Honeycomb"]
        case .reading(let reading):
            lines = readingLines(reading)
        case .failed(let message, let last):
            lines = (last.map(readingLines) ?? []) + ["⚠︎ \(message)"]
        }
        if let slackLine = slackStatusLine() {
            lines.append(slackLine)
        }
        return lines
    }

    private func slackStatusLine() -> String? {
        switch slack.state {
        case .disconnected:
            return nil
        case .pausedByUser:
            return "Slack: paused"
        case .waitingForReading:
            return "Slack: waiting for fresh reading"
        case .synced(let status, _):
            return "Slack: \(status.displayEmoji) \(status.text)"
        case .skippedCustomStatus(let emoji, let text):
            let current = [emoji, text].filter { !$0.isEmpty }.joined(separator: " ")
            return "Slack: keeping custom status (\(current))"
        case .failed(let message):
            return "Slack: ⚠︎ \(message)"
        }
    }

    private func readingLines(_ reading: Reading) -> [String] {
        let quality = AirQuality(ppm: reading.ppm)
        let age = RelativeDateTimeFormatter().localizedString(for: reading.time, relativeTo: Date())
        let time = reading.time.formatted(date: .omitted, time: .shortened)
        var lines = ["CO₂ \(reading.ppm) ppm · \(quality.label)", "Measured \(time) (\(age))"]
        if isStale(reading) { lines.append("⚠︎ Reading is out of date") }
        return lines
    }
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
