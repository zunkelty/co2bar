import Foundation

enum Config {
    static let bundleID = "com.github.zunkelty.co2bar"
    static let scope = "mcp:read"

    static let callbackPort: UInt16 = 53682
    static var redirectURI: String { "http://127.0.0.1:\(callbackPort)/callback" }

    static let defaultReadingPeriod: TimeInterval = 60
    static let burstWindow: TimeInterval = 25
    static let burstPollInterval: TimeInterval = 3
    static let fallbackPollInterval: TimeInterval = 15
    static let staleAfter: TimeInterval = 5 * 60

    static let fairFrom = 750
    static let poorAbove = 1000

    static let slackStatusExpiration: TimeInterval = 15 * 60
    static let slackRefreshInterval: TimeInterval = 5 * 60
}
