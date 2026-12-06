import Foundation

struct CursorProfileQuota {
    let home: URL
    let snapshotURL: URL

    private struct Profile: Decodable {
        struct Owner: Decodable, Equatable {
            let email: String
            let userId: Int64
        }
        let authInfo: Owner
    }

    private func profile() -> Profile.Owner? {
        guard let owner = try? QuotaFile.decode(Profile.self, at: home.appendingPathComponent(".cursor/cli-config.json")).authInfo,
              owner.userId > 0, owner.email.utf8.count <= 512, owner.email.contains("@") else { return nil }
        return owner
    }

    func reading(bindings: QuotaBindings, writerInstalledAt: Date?, now: Date, previous: AccountReading?) throws -> AccountReading {
        func unavailable(_ reason: String) -> AccountReading {
            AccountReading(account: .grok, state: .unavailable, source: "Selected Cursor profile", note: reason)
        }
        guard let owner = profile() else { return unavailable("Waiting for a signed-in Cursor profile.") }
        let digest = QuotaIdentity(email: owner.email, organization: "cursor", subject: String(owner.userId)).digest
        let existing = try bindings.existing(.grok, matches: digest)
        guard existing != false else { return unavailable("Account changed. Restore the selected Cursor profile to read this pin.") }
        let continuity = QuotaContinuity(account: .grok, identity: digest, bound: existing == true, previous: previous)
        guard let raw = try? QuotaFile.read(snapshotURL, maximum: 4 << 20),
              let snapshot = try? JSONDecoder().decode(T3QuotaSnapshot.self, from: raw) else {
            return try continuity.transient(unavailable("Waiting for a readable T3 Cursor account check."))
        }
        guard snapshot.instanceId == "cursor", snapshot.driver == "cursor", snapshot.enabled == true,
              snapshot.auth.status == "authenticated", snapshot.auth.email?.lowercased() == owner.email.lowercased() else {
            return unavailable("The selected T3 and Cursor profiles could not verify the same signed-in user.")
        }
        guard snapshot.needsUsageAccess != true else { return unavailable("The selected Cursor profile requires usage access.") }
        guard let installed = writerInstalledAt, snapshot.status == "ready",
              let checked = snapshot.checkedAt.flatMap(QuotaDate.parse), checked >= installed,
              let limits = snapshot.usageLimits else {
            return try continuity.transient(unavailable("Waiting for a verified T3 Cursor account check."))
        }
        guard limits.unavailable == nil, let observation = QuotaDate.parse(limits.checkedAt),
              observation >= checked, observation <= now,
              let windows = Self.windows(limits.windows, observedAt: observation),
              CursorCheckEvidence.matches(in: home.appendingPathComponent(".t3/userdata/logs"),
                                          healthTime: checked, usageTime: observation) else {
            return try continuity.transient(unavailable("Waiting for a Cursor allowance from a verified account check."))
        }
        guard profile() == owner, (try? QuotaFile.read(snapshotURL, maximum: 4 << 20)) == raw,
              try bindings.matchesOrEnrolls(.grok, digest: digest) else {
            return unavailable("The selected Cursor account changed during this read.")
        }
        return try continuity.newest(AccountReading(account: .grok, state: .measured, windows: windows, observedAt: observation,
                                                    source: "T3 Cursor account check", identity: digest,
                                                    details: [Fact("Allowance", "Current billing cycle for the selected Cursor account")]))
    }

    private static func windows(_ metrics: [T3QuotaSnapshot.Window], observedAt: Date) -> [QuotaWindow]? {
        var windows: [QuotaWindow] = []
        for (id, label) in [("totalPercentUsed","Overall"), ("autoPercentUsed","Cursor Models"), ("apiPercentUsed","Other Models")] {
            let matching = metrics.filter { $0.id == id }
            guard let metric = matching.first else { continue }
            guard matching.count == 1, metric.label == label, metric.kind == "monthly",
                  metric.usedPercent.isFinite, (0...100).contains(metric.usedPercent),
                  let end = metric.resetsAt.flatMap(QuotaDate.parse), end > observedAt else { return nil }
            var start: Date?
            if let minutes = metric.windowDurationMins {
                guard minutes.isFinite, minutes > 0, minutes <= 366 * 1440 else { return nil }
                let beginning = end.addingTimeInterval(-60 * minutes)
                // T3 rounds the provider's billing-cycle duration to whole minutes.
                guard beginning <= observedAt.addingTimeInterval(30) else { return nil }
                start = beginning
            }
            windows.append(QuotaWindow(label: label, remaining: 100 - metric.usedPercent, start: start, reset: end))
        }
        return windows.first?.label == "Overall" ? windows : nil
    }
}

private enum CursorCheckEvidence {
    private struct Span: Decodable {
        struct Exit: Decodable { let _tag: String }
        let type, name, spanId, parentSpanId, traceId, startTimeUnixNano: String
        let exit: Exit
        func starts(near date: Date) -> Bool {
            guard let nanos = Int64(startTimeUnixNano) else { return false }
            // T3 records its wall clock and trace clock separately. Uniqueness and parent IDs establish the check.
            return abs(Double(nanos) / 1e9 - date.timeIntervalSince1970) <= 0.1
        }
    }

    static func matches(in directory: URL, healthTime: Date, usageTime: Date) -> Bool {
        let health = "checkCursorProviderStatus", usage = "readCursorUsageLimits", exchange = "exchangeCursorApiKey"
        var spans = [Span]()
        for filename in ["server.trace.ndjson", "server.trace.ndjson.1"] {
            guard let data = try? QuotaFile.read(directory.appendingPathComponent(filename), maximum: 12 << 20) else { continue }
            for name in [health, usage, exchange] {
                let needle = Data("\"name\":\"\(name)\"".utf8)
                var cursor = data.startIndex
                while let hit = data.range(of: needle, in: cursor..<data.endIndex) {
                    let start = data[..<hit.lowerBound].lastIndex(of: 10).map { $0 + 1 } ?? data.startIndex
                    let end = data[hit.upperBound...].firstIndex(of: 10) ?? data.endIndex
                    cursor = min(end + 1, data.endIndex)
                    guard end - start <= 8192, let span = try? JSONDecoder().decode(Span.self, from: data[start..<end]),
                          span.type == "effect-span", span.name == name,
                          name == exchange || span.starts(near: name == health ? healthTime : usageTime) else { continue }
                    spans.append(span)
                }
            }
        }
        let checks = spans.filter { $0.name == health }, quotas = spans.filter { $0.name == usage }
        guard checks.count == 1, quotas.count == 1,
              let check = checks.first, let quota = quotas.first, check.exit._tag == "Success", quota.exit._tag == "Success",
              !check.parentSpanId.isEmpty, !check.traceId.isEmpty, quota.traceId == check.traceId, quota.parentSpanId == check.parentSpanId else { return false }
        // Only the default-endpoint API-key path exchanges the same SDK key that identified the user.
        return spans.contains { $0.name == exchange && $0.exit._tag == "Success" && $0.traceId == quota.traceId && $0.parentSpanId == quota.spanId }
    }
}
