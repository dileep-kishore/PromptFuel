import Foundation

enum QuotaWriter: Equatable, Sendable {
    case mac(Date?)
    case linuxRunning(installed: Date, started: Date)
    case linuxStopped(installed: Date)
    case linuxBlocked(String)

    var diagnostic: String? {
        switch self {
        case .mac(nil): return "This T3 cache writer has not been verified for account changes."
        case .linuxStopped: return "Waiting for the verified T3 Codex server to run."
        case .linuxBlocked(let reason): return reason
        default: return nil
        }
    }

    var activeSince: Date? {
        switch self {
        case .mac(let date): return date
        case .linuxRunning(let installed, let started): return max(installed, started)
        default: return nil
        }
    }

    var usesMacSources: Bool {
        if case .mac = self { return true }
        return false
    }

    func acceptsPrevious(source: String?, observedAt: Date?, now: Date) -> Bool {
        switch self {
        case .mac: return true
        case .linuxBlocked: return false
        case .linuxStopped(let installed), .linuxRunning(let installed, _):
            guard source == "T3 scoped Codex app-server", let observedAt else { return false }
            return observedAt >= installed && observedAt <= now
        }
    }
}
