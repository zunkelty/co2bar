import Foundation

struct SlackStatus: Equatable {
    let emoji: String
    let displayEmoji: String
    let text: String
}

extension AirQuality {
    var slackEmoji: (shortcode: String, display: String) {
        switch self {
        case .good: return (":herb:", "🌿")
        case .fair: return (":melting_face:", "🫠")
        case .poor: return (":skull:", "💀")
        }
    }

    func slackStatus(ppm: Int) -> SlackStatus {
        let emoji = slackEmoji
        return SlackStatus(
            emoji: emoji.shortcode,
            displayEmoji: emoji.display,
            text: "CO₂ \(ppm) ppm"
        )
    }
}

struct SlackCredentials: Codable {
    let token: String
}

enum SlackSyncState: Equatable {
    case disconnected
    case pausedByUser
    case waitingForReading
    case synced(SlackStatus, at: Date)
    case skippedCustomStatus(emoji: String, text: String)
    case failed(String)
}

enum SlackError: LocalizedError {
    case invalidTokenPrefix(String)
    case http(Int)
    case api(String)
    case unexpectedResponse

    var errorDescription: String? {
        switch self {
        case .invalidTokenPrefix(let message):
            return message
        case .http(let status):
            return "Slack HTTP \(status)"
        case .api(let code):
            switch code {
            case "missing_scope":
                return "Token needs users.profile:write scope"
            case "invalid_auth", "token_revoked", "account_inactive":
                return "Slack token is invalid or revoked"
            case "not_allowed_token_type":
                return "Use a User OAuth Token (xoxp-), not a Bot token"
            default:
                return "Slack error: \(code)"
            }
        case .unexpectedResponse:
            return "Unexpected response from Slack"
        }
    }
}

struct SlackProfileStatus: Equatable {
    let emoji: String
    let text: String
    let expiration: Int

    func isEmpty(at now: Date = Date()) -> Bool {
        if expiration > 0 && TimeInterval(expiration) <= now.timeIntervalSince1970 {
            return true
        }
        return emoji.isEmpty && text.isEmpty
    }

    func isManagedByCO2Bar(at now: Date = Date()) -> Bool {
        if isEmpty(at: now) { return true }
        guard AirQuality.allCases.contains(where: { $0.slackEmoji.shortcode == emoji }) else {
            return false
        }
        let prefix = "CO₂ "
        let suffix = " ppm"
        guard text.hasPrefix(prefix), text.hasSuffix(suffix) else { return false }
        let ppmPart = text.dropFirst(prefix.count).dropLast(suffix.count)
        return !ppmPart.isEmpty && ppmPart.allSatisfy(\.isASCII) && ppmPart.allSatisfy(\.isNumber)
    }

    func isActiveCO2BarStatus(at now: Date = Date()) -> Bool {
        !isEmpty(at: now) && isManagedByCO2Bar(at: now)
    }
}

@MainActor
final class SlackStatusSync {
    private static let tokenAccount = "slack-token"
    private static let enabledKey = "slackSyncEnabled"

    private(set) var state: SlackSyncState = .disconnected
    private var hasActiveManagedStatus = false
    private var isSyncing = false

    init() {
        if !isConnected {
            state = .disconnected
        } else if !isEnabled {
            state = .pausedByUser
        } else {
            state = .waitingForReading
        }
    }

    var isConnected: Bool {
        Keychain.load(SlackCredentials.self, account: Self.tokenAccount) != nil
    }

    var isEnabled: Bool {
        get {
            if UserDefaults.standard.object(forKey: Self.enabledKey) == nil { return true }
            return UserDefaults.standard.bool(forKey: Self.enabledKey)
        }
        set {
            UserDefaults.standard.set(newValue, forKey: Self.enabledKey)
        }
    }

    static func validateTokenFormat(_ raw: String) throws -> String {
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !token.isEmpty else {
            throw SlackError.invalidTokenPrefix("Paste a Slack User OAuth Token starting with xoxp-.")
        }
        if token.hasPrefix("xoxb-") {
            throw SlackError.invalidTokenPrefix("That looks like a Bot token (xoxb-). Slack status updates require a User OAuth Token starting with xoxp-.")
        }
        guard token.hasPrefix("xoxp-") else {
            throw SlackError.invalidTokenPrefix("Token should start with xoxp- (User OAuth Token).")
        }
        return token
    }

    func connect(token rawToken: String) async throws -> String {
        let token = try Self.validateTokenFormat(rawToken)
        let json = try await post(method: "auth.test", body: nil, token: token)
        let user = (json["user"] as? String) ?? "unknown user"
        let team = (json["team"] as? String) ?? "Slack"

        Keychain.save(SlackCredentials(token: token), account: Self.tokenAccount)
        isEnabled = true
        state = .waitingForReading
        return "\(user) @ \(team)"
    }

    func disconnect() async {
        await clearManagedStatusIfNeeded()
        Keychain.delete(account: Self.tokenAccount)
        hasActiveManagedStatus = false
        state = .disconnected
    }

    func setEnabled(_ enabled: Bool) async {
        isEnabled = enabled
        guard isConnected else {
            state = .disconnected
            return
        }
        if enabled {
            state = .waitingForReading
        } else {
            await clearManagedStatusIfNeeded()
            state = .pausedByUser
        }
    }

    func sync(reading: Reading?, isStale: Bool) async {
        guard let credentials = Keychain.load(SlackCredentials.self, account: Self.tokenAccount) else {
            hasActiveManagedStatus = false
            state = .disconnected
            return
        }
        guard isEnabled else {
            state = .pausedByUser
            return
        }
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }

        guard let reading, !isStale else {
            if hasActiveManagedStatus {
                await clearManagedStatus(token: credentials.token)
            }
            state = .waitingForReading
            return
        }

        let target = AirQuality(ppm: reading.ppm).slackStatus(ppm: reading.ppm)
        let now = Date()
        if case .synced(let currentStatus, let syncedAt) = state,
           currentStatus == target,
           now.timeIntervalSince(syncedAt) < Config.slackRefreshInterval {
            return
        }

        do {
            if let existing = try await currentProfileStatus(token: credentials.token),
               !existing.isManagedByCO2Bar(at: now) {
                hasActiveManagedStatus = false
                state = .skippedCustomStatus(emoji: existing.emoji, text: existing.text)
                return
            }

            let expiration = Int(now.addingTimeInterval(Config.slackStatusExpiration).timeIntervalSince1970)
            try await setProfileStatus(emoji: target.emoji, text: target.text, expiration: expiration, token: credentials.token)
            hasActiveManagedStatus = true
            state = .synced(target, at: now)
        } catch {
            state = .failed(error.localizedDescription)
        }
    }

    private func clearManagedStatusIfNeeded() async {
        guard let credentials = Keychain.load(SlackCredentials.self, account: Self.tokenAccount) else { return }
        await clearManagedStatus(token: credentials.token)
    }

    private func clearManagedStatus(token: String) async {
        do {
            if let existing = try await currentProfileStatus(token: token) {
                guard existing.isActiveCO2BarStatus() else {
                    hasActiveManagedStatus = false
                    return
                }
            } else if !hasActiveManagedStatus {
                return
            }
            try await setProfileStatus(emoji: "", text: "", expiration: 0, token: token)
            hasActiveManagedStatus = false
        } catch {
            // Best-effort clear; status also has a short expiration.
        }
    }

    /// Returns `nil` only when the token lacks `users.profile:read` (`missing_scope`),
    /// so write-only tokens still work while tokens with read scope protect custom statuses.
    private func currentProfileStatus(token: String) async throws -> SlackProfileStatus? {
        do {
            let json = try await get(method: "users.profile.get", token: token)
            guard let profile = json["profile"] as? [String: Any] else { return nil }
            let emoji = (profile["status_emoji"] as? String) ?? ""
            let text = (profile["status_text"] as? String) ?? ""
            let expiration: Int
            if let intVal = profile["status_expiration"] as? Int {
                expiration = intVal
            } else if let doubleVal = profile["status_expiration"] as? Double {
                expiration = Int(doubleVal)
            } else {
                expiration = 0
            }
            return SlackProfileStatus(emoji: emoji, text: text, expiration: expiration)
        } catch SlackError.api("missing_scope") {
            return nil
        }
    }

    private func setProfileStatus(emoji: String, text: String, expiration: Int, token: String) async throws {
        let payload: [String: Any] = [
            "profile": [
                "status_text": text,
                "status_emoji": emoji,
                "status_expiration": expiration,
            ]
        ]
        _ = try await post(method: "users.profile.set", body: payload, token: token)
    }

    private func get(method: String, token: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!)
        request.httpMethod = "GET"
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try await send(request)
    }

    private func post(method: String, body: [String: Any]?, token: String) async throws -> [String: Any] {
        var request = URLRequest(url: URL(string: "https://slack.com/api/\(method)")!)
        request.httpMethod = "POST"
        request.timeoutInterval = 15
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try await send(request)
    }

    private func send(_ request: URLRequest) async throws -> [String: Any] {
        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            throw SlackError.http(status)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw SlackError.unexpectedResponse
        }
        if json["ok"] as? Bool != true {
            let code = (json["error"] as? String) ?? "unknown_error"
            throw SlackError.api(code)
        }
        return json
    }
}
