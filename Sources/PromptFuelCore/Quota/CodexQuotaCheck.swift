import Foundation

enum CodexQuotaCheck {
    case verified(T3QuotaSnapshot.Limits, Date)
    case transient(String)
    case denied(String)

    init(snapshot: T3QuotaSnapshot?, instance: String, driver: String, owner: QuotaIdentity,
         writer: QuotaWriter, now: Date) {
        guard let snapshot else {
            self = .transient("The selected profile has no readable T3 cache.")
            return
        }
        if snapshot.contradicts(instance: instance, driver: driver, owner: owner) {
            self = .denied("The selected T3 login does not match this Codex profile.")
            return
        }
        if snapshot.needsUsageAccess == true {
            self = .denied("The account has not granted usage access.")
            return
        }
        if let unavailable = snapshot.reportedUnavailable, unavailable.reason != "probeFailed" {
            self = .denied("The account did not supply a usable allowance.")
            return
        }
        guard let writerInstalledAt = writer.activeSince else {
            self = .transient(writer.diagnostic ?? "Waiting for a verified T3 writer.")
            return
        }
        guard snapshot.enabled == true, snapshot.status == "ready", snapshot.auth.status == "authenticated",
              snapshot.auth.email != nil, snapshot.auth.workspaceId != nil,
              let checked = snapshot.checkedAt.flatMap(QuotaDate.parse), checked <= now.addingTimeInterval(writer.usesMacSources ? 60 : 0),
              checked >= writerInstalledAt else {
            self = .transient("Waiting for an account-bound reading from the verified T3 build.")
            return
        }
        guard let limits = snapshot.usageLimits else {
            self = .transient("Waiting for the selected Codex account’s next usage reading.")
            return
        }
        // Session notifications have their own timestamp and no account identity.
        guard let timestamp = QuotaDate.parse(limits.checkedAt), timestamp == checked else {
            self = .transient("Waiting for an account-bound Codex health check.")
            return
        }
        if limits.unavailable != nil {
            self = .transient("The account’s usage probe failed.")
            return
        }
        self = .verified(limits, timestamp)
    }
}
