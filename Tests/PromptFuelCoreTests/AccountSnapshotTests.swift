import Foundation
import Testing
@testable import PromptFuelCore

@Suite struct AccountSnapshotTests {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    struct Files {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        var bindings: URL { root.appendingPathComponent("app/QuotaIdentities") }
        func collector(installed: Date? = .distantPast) -> QuotaCollector {
            QuotaCollector(home: root, bindingDirectory: bindings, writerInstalledAt: installed)
        }
        func remove() { try? FileManager.default.removeItem(at: root) }
        func json(_ object: [String: Any], _ path: String) throws {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONSerialization.data(withJSONObject: object).write(to: file, options: .atomic)
        }
        func config() throws {
            try json(["providerInstances": [
                "codex": ["driver":"codex","usageAccess":"allowed"],
                "codex_w":["driver":"codex","usageAccess":"allowed","config":["shadowHomePath":"~/.codex_work"]],
                "claudeAgent":["driver":"claudeAgent","usageAccess":"allowed","config":["homePath":""]],
                "antigravity":["driver":"antigravity","usageAccess":"allowed","config":["authMethod":"oauth-business"]],
                "antigravity_p":["driver":"antigravity","displayName":"Antigravity - Personal","enabled":false,"usageAccess":"allowed"],
                "cursor":["driver":"cursor","usageAccess":"allowed"]
            ]], ".t3/userdata/settings.json")
        }
        func codex(_ personal: Bool, org: String, subject: String) throws {
            let claims: [String:Any] = ["email":subject+"@example.invalid","sub":subject,"https://api.openai.com/auth":["chatgpt_account_id":org]]
            let body = try JSONSerialization.data(withJSONObject: claims).base64EncodedString().replacingOccurrences(of: "=", with:"")
            try json(["tokens":["account_id":org,"id_token":"header."+body+".fixture","access_token":"SENSITIVE_FIXTURE",
                                "refresh_token":"SENSITIVE_FIXTURE"]], (personal ? ".codex/" : ".codex_work/")+"auth.json")
        }
        func claude(org: String, subject: String, owner: String?, at: Date, empty: Bool = false,
                    profileFetched: Date? = nil) throws {
            let ms = at.timeIntervalSince1970 * 1000
            var file: [String:Any] = ["oauthAccount":["accountUuid":subject,"emailAddress":subject+"@example.invalid",
                                                      "organizationUuid":org,"profileFetchedAt":profileFetched.map { $0.timeIntervalSince1970*1000 } ?? (ms-60_000)]]
            if let owner {
                let measured: [String:Any] = [
                    "seven_day":["utilization":46,"utilization_precise":46.25],
                    "limits":[["kind":"weekly_scoped","percent":67,"scope":["model":["display_name":"Fable"]]]],
                    "spend":["enabled":true,"percent":15]
                ]
                file["cachedUsageUtilization"] = ["accountUuid":owner, "fetchedAtMs":ms, "utilization":empty ? [:] : measured]
            }
            try json(file,".claude.json")
        }
        func cache(_ instance: String, driver: String, org: String, subject: String, windows: [[String:Any]], checked: Date,
                   enabled: Bool = true, authenticated: Bool = true, usageDate: Date? = nil, includeLimits: Bool = true,
                   resetCredits: [String:Any]? = nil, needsUsageAccess: Bool? = nil) throws {
            let iso = ISO8601DateFormatter().string(from: checked)
            var value: [String:Any] = ["instanceId":instance,"driver":driver,"enabled":enabled,"status":"ready","checkedAt":iso,
                                       "auth":["status":authenticated ? "authenticated":"unauthenticated","email":subject+"@example.invalid","workspaceId":org]]
            if includeLimits {
                var limits: [String:Any] = ["checkedAt":usageDate.map { ISO8601DateFormatter().string(from:$0) } ?? iso, "windows":windows]
                limits["resetCredits"] = resetCredits
                limits["needsUsageAccess"] = needsUsageAccess
                value["usageLimits"] = limits
            }
            try json(value, ".t3/caches/"+instance+".json")
        }
    }

    @Test func resetCreditsRestoreEachSelectedAccountIndependentlyOfItsWindows() async throws {
        let files = Files()
        defer { files.remove() }
        try files.config()
        try files.codex(true, org: "personal", subject: "alpha")
        try files.codex(false, org: "work", subject: "beta")
        let collector = files.collector()
        let earlier = now.addingTimeInterval(-60)
        let expiry = now.addingTimeInterval(30)
        func personal(_ count: Int?, at date: Date) throws {
            try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [week(20)], checked: date,
                            resetCredits: count.map { ["availableCount": $0, "nextExpiresAt": ISO8601DateFormatter().string(from: expiry)] })
        }
        try personal(2, at: earlier)
        try files.cache("codex_w", driver: "codex", org: "work", subject: "beta", windows: [], checked: earlier,
                        resetCredits: ["availableCount": 0])
        var snapshot = AppSnapshot()
        let noBinding = await collector.restoringCodexCredits(in: snapshot, now: now)
        #expect(noBinding.codexResetCredits == nil)
        #expect(!FileManager.default.fileExists(atPath: files.bindings.path))
        snapshot.accounts[.codexPersonal] = try await collector.read(.codexPersonal, now: now)
        snapshot.accounts[.codexWork] = try await collector.read(.codexWork, now: now)
        snapshot = await collector.restoringCodexCredits(in: snapshot, now: now)
        let last = try #require(snapshot.codexResetCredits?[.codexPersonal])
        #expect(last.inventory == .aggregate(count: 2, nextExpiry: expiry))
        #expect(last.inventory.at(expiry) == .awaitingUpdate)
        #expect(snapshot.codexResetCredits?[.codexWork]?.inventory == .aggregate(count: 0, nextExpiry: nil))
        #expect(snapshot.accounts[.codexWork]?.state == .unavailable)
        let key = try #require(AccountID.codexPersonal.resetCreditSourceKey)
        let hold = now.addingTimeInterval(300)
        snapshot.statuses[key] = SourceStatus(lastSuccess: earlier, staleAfter: now.addingTimeInterval(-1))
        let unchanged = await collector.restoringCodexCredits(in: snapshot, now: now)
        #expect(unchanged.statuses[key]?.isStale(at: now) == true)
        snapshot.statuses[key] = SourceStatus(lastSuccess: earlier, lastAttempt: earlier, staleAfter: earlier,
                                              retryAt: hold, message: "An earlier read failed.")
        try personal(3, at: now)
        let restored = await collector.restoringCodexCredits(in: snapshot, now: now)
        #expect(restored.codexResetCredits?[.codexPersonal]?.inventory == .aggregate(count: 3, nextExpiry: expiry))
        #expect(restored.accounts == snapshot.accounts)
        #expect(restored.statuses[key]?.message == nil)
        #expect(restored.statuses[key]?.lastSuccess == now)
        #expect(restored.statuses[key]?.isStale(at: now) == false)
        #expect(restored.statuses[key]?.retryAt == hold)
        try personal(4, at: now)
        let disputed = await collector.restoringCodexCredits(in: restored, now: now)
        #expect(disputed.codexResetCredits?[.codexPersonal]?.inventory == .awaitingUpdate)
        try personal(nil, at: now.addingTimeInterval(1))
        let omitted = await collector.restoringCodexCredits(in: disputed, now: now)
        #expect(omitted.codexResetCredits?[.codexPersonal]?.inventory == .notReported)
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [["bad": true]], checked: now,
                        resetCredits: ["availableCount": 1])
        #expect(try await collector.readCodexCredits(.codexPersonal, now: now, previous: nil)?.inventory == .aggregate(count: 1, nextExpiry: nil))
        await expectRetained { try await collector.read(.codexPersonal, now: now, previous: snapshot.accounts[.codexPersonal]) }
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [week(20)], checked: now,
                        resetCredits: ["availableCount": -1])
        #expect(try await collector.readCodexCredits(.codexPersonal, now: now, previous: nil)?.inventory == .notReported)
        #expect(try await collector.read(.codexPersonal, now: now).windows.first?.remaining == 80)
        var relabeled = snapshot
        relabeled.codexResetCredits?[.codexWork] = last
        try files.cache("codex_w", driver: "codex", org: "work", subject: "beta", windows: [], checked: now, includeLimits: false)
        #expect(await collector.restoringCodexCredits(in: relabeled, now: now).codexResetCredits?[.codexWork] == nil)
        try files.codex(true, org: "another-workspace", subject: "alpha")
        let changed = await collector.restoringCodexCredits(in: snapshot, now: now)
        #expect(changed.codexResetCredits?[.codexPersonal] == nil)
        #expect(changed.statuses[key]?.lastSuccess == nil && changed.statuses[key]?.staleAfter == nil)
        #expect(changed.statuses[key]?.message != "An earlier read failed.")
    }

    @Test func codexBarCreditsOnlyFallbackKeepsQuotaAndUsesItsOwnOwnerAndAge() async throws {
        let files = Files()
        defer { files.remove() }
        try files.config()
        try files.codex(true, org: "personal", subject: "alpha")
        let collector = files.collector()
        let older = now.addingTimeInterval(-300)
        let expiry = now.addingTimeInterval(1)
        let stock = "Library/Application Support/CodexBar/codex-account-snapshots.json"
        func writeItems(_ items: [Any], workspace: String = "personal", duplicate: Bool = false) throws {
            let email = "alpha@example.invalid"
            let record: [String:Any] = [
                "accountIdentity": ["normalizedEmail": email, "workspaceAccountID": workspace],
                "sourceLabel": "cli",
                "snapshot": ["accountEmail": email, "identity": ["providerID": "codex", "accountEmail": email],
                             "dataConfidence": "exact", "updatedAt": now.timeIntervalSinceReferenceDate,
                             "codexResetCredits": ["updatedAt": older.timeIntervalSinceReferenceDate,
                                                   "credits": items, "availableCount": 99]]]
            try files.json(["version": 1, "records": duplicate ? [record, record] : [record]], stock)
        }
        let input: [Any] = [["status": "available", "expires_at": expiry.timeIntervalSinceReferenceDate, "id": "private-fixture"],
                            ["status": "available"], ["status": "redeemed"], ["status": "redeeming"],
                            ["status": "expired"], ["status": "future"]]
        try writeItems(input)
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [week(20)], checked: now)
        var snapshot = AppSnapshot()
        snapshot.accounts[.codexPersonal] = try await collector.read(.codexPersonal, now: now)
        let restored = await collector.restoringCodexCredits(in: snapshot, now: now)
        let itemized = try #require(restored.codexResetCredits?[.codexPersonal])
        #expect(itemized.observedAt == older && itemized.cached)
        #expect(itemized.inventory == .items([ResetCreditItem(expiresAt: expiry), ResetCreditItem()], partial: true))
        #expect(itemized.inventory.at(expiry) == .items([ResetCreditItem()], partial: true))
        #expect(restored.accounts[.codexPersonal] == snapshot.accounts[.codexPersonal])
        #expect(!(try String(decoding: JSONEncoder().encode(itemized), as: UTF8.self)).contains("private-fixture"))
        for (items, expected): ([Any], ResetCreditInventory) in [
            ([], .items([], partial: false)), ([["status": "future"], 3], .notReported),
            ([["status": "available", "expires_at": "invalid"]], .notReported)
        ] {
            try writeItems(items)
            #expect(try await collector.readCodexCredits(.codexPersonal, now: now, previous: nil)?.inventory == expected)
        }
        try writeItems(input, workspace: "other")
        #expect(try await collector.readCodexCredits(.codexPersonal, now: now, previous: nil)?.inventory == .notReported)
        try writeItems(input, duplicate: true)
        #expect(try await collector.readCodexCredits(.codexPersonal, now: now, previous: nil)?.inventory == .notReported)
        try writeItems(input)
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [week(20)], checked: now,
                        resetCredits: ["availableCount": 0])
        let zero = try #require(try await collector.readCodexCredits(.codexPersonal, now: now, previous: itemized))
        #expect(zero.inventory == .aggregate(count: 0, nextExpiry: nil))
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [], checked: now, includeLimits: false)
        let transient = try #require(try await collector.readCodexCredits(.codexPersonal, now: now, previous: nil))
        #expect(transient.cached && transient.observedAt == older)
        let retained = try #require(try await collector.readCodexCredits(.codexPersonal, now: now, previous: zero))
        #expect(retained.cached && retained.inventory == zero.inventory && retained.observedAt == now)
        await expectRetained { try await collector.read(.codexPersonal, now: now, previous: snapshot.accounts[.codexPersonal]) }
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [], checked: now, needsUsageAccess: true)
        #expect(try await collector.readCodexCredits(.codexPersonal, now: now, previous: zero) == nil)
        try files.cache("codex", driver: "codex", org: "personal", subject: "alpha", windows: [], checked: now, authenticated: false)
        #expect(await collector.restoringCodexCredits(in: restored, now: now).codexResetCredits?[.codexPersonal] == nil)
    }

    @Test func creditsFollowTheGeneralWeeklySlotEvenWithoutItsUsualLabelOrResetDate() async throws {
        let files = Files()
        defer { files.remove() }
        try files.config()
        try files.codex(true, org: "p", subject: "alpha")
        let windows: [[String: Any]] = [
            ["id": "secondary", "kind": "weekly", "label": "Subscription cycle", "usedPercent": 20],
            ["id": "primary", "kind": "weekly", "label": "Weekly", "modelIds": ["model-a"], "usedPercent": 30],
            ["id": "secondary", "kind": "weekly", "label": "Weekly", "providerIds": ["subset"], "usedPercent": 40],
            ["id": "special", "kind": "weekly", "label": "Model A", "usedPercent": 50],
        ]
        try files.cache("codex", driver: "codex", org: "p", subject: "alpha", windows: windows, checked: now)
        let reading = try await files.collector().read(.codexPersonal, now: now)
        #expect(reading.windows.map(\.isGeneralWeekly) == [true, false, false, false])
        let legacy = QuotaWindow(label: "Model A", remaining: 30, start: now, reset: now.addingTimeInterval(7 * 86400), kind: "weekly")
        #expect(!legacy.isGeneralWeekly)
    }
    private func week(_ used: Double) -> [String:Any] {
        ["id":"primary","kind":"weekly","label":"Weekly","usedPercent":used,
         "resetsAt":ISO8601DateFormatter().string(from:now.addingTimeInterval(60 * 60 * 48)),"windowDurationMins":10_080]
    }

    private func expectRetained(_ read: () async throws -> AccountReading, sourceLocation: SourceLocation = #_sourceLocation) async {
        do {
            let replaced = try await read()
            Issue.record("A transient read replaced the last verified pin with \(replaced.state.rawValue).", sourceLocation: sourceLocation)
        } catch SourceFailure.unavailable {
            // The refresh engine preserves the last observation and marks it stale for this failure.
        } catch {
            Issue.record("Expected a transient unavailable source error.", sourceLocation: sourceLocation)
        }
    }

    @Test func sharedArchiveNeverUpdatesTheOtherAccount() async throws {
        let f=Files(); defer { f.remove() }; try f.config()
        try f.codex(true, org:"personal-org", subject:"personal-user")
        try f.codex(false, org:"work-org", subject:"work-user")
        let shared = f.root.appendingPathComponent(".codex/sessions")
        try FileManager.default.createDirectory(at:shared,withIntermediateDirectories:true)
        try FileManager.default.createSymbolicLink(at:f.root.appendingPathComponent(".codex_work/sessions"),withDestinationURL:shared)
        try f.json(["payload":["rate_limits":["primary":["used_percent":100]]]],".codex/sessions/unjoined.jsonl")
        try f.cache("codex",driver:"codex",org:"personal-org",subject:"personal-user",windows:[week(100)],checked:now)
        try f.cache("codex_w",driver:"codex",org:"work-org",subject:"work-user",windows:[],checked:now)
        let collector=f.collector()
        let personal=try await collector.read(.codexPersonal,now:now)
        let work=try await collector.read(.codexWork,now:now)
        #expect(personal.windows.first?.remaining == 0)
        #expect(work.state == .unavailable && work.windows.isEmpty && work.identity != nil)
        var oldSnapshot = AppSnapshot()
        var declared = work
        declared.state = .unlimited
        oldSnapshot.accounts[.codexWork] = declared
        let restored = await collector.restoringQuotaAccounts(in: oldSnapshot, now: now)
        #expect(restored.accounts[.codexWork]?.state == .unavailable)
        #expect(work.identity != personal.identity)
        try f.cache("codex_w",driver:"codex",org:"work-org",subject:"work-user",windows:[week(0)],checked:now)
        #expect(try await collector.read(.codexWork,now:now).windows.first?.remaining == 100)
        let file=f.root.appendingPathComponent(".codex_work/auth.json")
        let before=try Data(contentsOf:file)
        try f.cache("codex_w",driver:"codex",org:"personal-org",subject:"personal-user",windows:[week(88)],checked:now)
        #expect(try await collector.read(.codexWork,now:now).state == .unavailable)
        #expect(try Data(contentsOf:file) == before)
        let stored=try String(contentsOf:f.bindings.appendingPathComponent(AccountID.codexWork.rawValue),encoding:.utf8)
        #expect(stored.range(of:"^[0-9a-f]{64}$",options:.regularExpression) != nil)
    }

    @Test func claudePreservesObservationAndIsolatesSpendAndRotatedIdentity() async throws {
        let f=Files(); defer { f.remove() }; try f.config()
        let recorded=now.addingTimeInterval(-21_600)
        try f.claude(org:"one",subject:"alpha",owner:"alpha",at:recorded)
        let collector=f.collector()
        let x=try await collector.read(.claudeWork,now:now)
        #expect(x.state == .measured && x.windows.map(\.remaining) == [53.75,33] && x.observedAt == recorded)
        #expect(x.details.contains(where:{$0.label.contains("spending")}))
        #expect(try await f.collector(installed: nil).read(.claudeWork,now:now).state == .measured)
        try f.claude(org:"one",subject:"alpha",owner:nil,at:now)
        await expectRetained { try await collector.read(.claudeWork,now:now) }
        try f.claude(org:"one",subject:"alpha",owner:"alpha",at:recorded,profileFetched:now)
        await expectRetained { try await collector.read(.claudeWork,now:now) }
        try f.json(["oauthAccount":["accountUuid":"alpha","organizationUuid":"one","emailAddress":"alpha@example.invalid",
                                   "profileFetchedAt":1000], "cachedUsageUtilization":"unsupported cache shape"], ".claude.json")
        await expectRetained { try await collector.read(.claudeWork,now:now,previous:x) }
        try f.claude(org:"one",subject:"alpha",owner:"other",at:now)
        #expect(try await collector.read(.claudeWork,now:now).state == .unavailable)
        try f.claude(org:"one",subject:"alpha",owner:"alpha",at:now,empty:true)
        #expect(try await collector.read(.claudeWork,now:now).state == .unavailable)
        try f.claude(org:"two",subject:"beta",owner:"alpha",at:now)
        #expect(try await collector.read(.claudeWork,now:now).state == .unavailable)
        try f.claude(org:"two",subject:"beta",owner:"beta",at:now)
        #expect(try await f.collector().read(.claudeWork,now:now).state == .unavailable)
        try f.claude(org:"one",subject:"alpha",owner:"alpha",at:now)
        try f.json(["providerInstances":["claudeAgent":["driver":"claudeAgent","usageAccess":"allowed",
                                                       "config":["homePath":"/other-profile"]]]], ".t3/userdata/settings.json")
        #expect(try await collector.read(.claudeWork,now:now).state == .unavailable)
    }

    @Test func transientAndUnownedT3ReadingsDifferFromAccountBoundSavedSnapshot() async throws {
        let f = Files()
        defer { f.remove() }
        try f.config()
        try f.codex(true, org:"p", subject:"user")
        try f.codex(false, org:"w", subject:"work")
        try f.cache("codex", driver:"codex", org:"p", subject:"user", windows:[week(20)], checked:now)
        let collector = f.collector()
        let last = try await collector.read(.codexPersonal, now:now)
        #expect(last.windows.first?.remaining == 80 && last.observedAt == now)
        let reinstalled = QuotaCollector(home:f.root, bindingDirectory:f.bindings,
                                        writerInstalledAt:now.addingTimeInterval(1))
        await expectRetained { try await reinstalled.read(.codexPersonal, now:now) }
        await expectRetained { try await f.collector(installed: nil).read(.codexPersonal, now:now) }
        try f.cache("codex", driver:"codex", org:"p", subject:"user", windows:[], checked:now, includeLimits:false)
        await expectRetained { try await collector.read(.codexPersonal, now:now) }
        let earlier = now.addingTimeInterval(-600)
        try f.cache("codex", driver:"codex", org:"p", subject:"user", windows:[week(99)], checked:earlier, usageDate:now)
        await expectRetained { try await collector.read(.codexPersonal, now:now) }
        let record: [String:Any] = ["accountIdentity":["normalizedEmail":"user@example.invalid","workspaceAccountID":"p"],
                                    "sourceLabel":"oauth", "snapshot":[
                                        "accountEmail":"user@example.invalid", "identity":["providerID":"codex", "accountEmail":"user@example.invalid"],
                                        "dataConfidence":"exact", "updatedAt":earlier.timeIntervalSinceReferenceDate,
                                        "primary":["usedPercent":0,"isSyntheticPlaceholder":true],"secondary":["usedPercent":9,"windowMinutes":10_080]]]
        let stockSnapshot = "Library/Application Support/CodexBar/codex-account-snapshots.json"
        let stockConfig = ".config/codexbar/config.json"
        try f.json(["version":1,"records":[record]], stockSnapshot)
        try f.json(["ownerSetting":"keep"], stockConfig)
        let stockFiles = [stockSnapshot, stockConfig].map { f.root.appendingPathComponent($0) }
        let before = try stockFiles.map { try Data(contentsOf:$0) }
        let recovered = try await f.collector(installed: nil).read(.codexPersonal, now:now)
        #expect(recovered.windows.count == 1 && recovered.windows.first?.remaining == 91 && recovered.observedAt == earlier)
        #expect(try await collector.read(.codexPersonal, now:now).source == recovered.source)
        await expectRetained { try await collector.read(.codexPersonal, now:now, previous:last) }
        var unrelated = last
        unrelated.identity = "another-account"
        #expect(try await collector.read(.codexPersonal, now:now, previous:unrelated).observedAt == earlier)
        #expect(try await f.collector(installed: nil).read(.codexWork, now:now).state == .unavailable)
        var saved = AppSnapshot()
        saved.accounts[.codexPersonal] = last
        let hold = now.addingTimeInterval(300)
        saved.statuses[AccountID.codexPersonal.rawValue] = SourceStatus(lastSuccess:now, retryAt:hold)
        for auth in [["status":"unauthenticated"], ["status":"authenticated","email":"other@example.invalid"],
                     ["status":"authenticated","workspaceId":"other-workspace"]] {
            try f.json(["instanceId":"codex","driver":"codex","enabled":true,"status":"ready","auth":auth], ".t3/caches/codex.json")
            let live = try await collector.read(.codexPersonal, now:now, previous:last)
            #expect(live.state == .unavailable && live.windows.isEmpty)
            let launch = await collector.restoringQuotaAccounts(in:saved, now:now)
            #expect(launch.accounts[.codexPersonal]?.windows.isEmpty == true)
            #expect(launch.statuses[AccountID.codexPersonal.rawValue]?.lastSuccess == nil)
            #expect(launch.statuses[AccountID.codexPersonal.rawValue]?.retryAt == hold)
        }
        try f.cache("codex", driver:"codex", org:"w", subject:"work", windows:[week(99)], checked:now)
        #expect(try await collector.read(.codexPersonal, now:now).state == .unavailable)
        #expect(try await f.collector(installed: nil).read(.codexPersonal, now:now, previous:last).state == .unavailable)
        try f.cache("codex", driver:"codex", org:"p", subject:"user", windows:[], checked:now, authenticated:false)
        #expect(try await collector.read(.codexPersonal, now:now).state == .unavailable)
        #expect(try await f.collector(installed: nil).read(.codexPersonal, now:now, previous:last).state == .unavailable)
        try f.codex(true, org:"w", subject:"work")
        #expect(try await f.collector(installed: nil).read(.codexPersonal, now:now, previous:last).state == .unavailable)
        try f.codex(true, org:"new", subject:"another-user")
        #expect(try await f.collector(installed: nil).read(.codexPersonal, now:now, previous:last).state == .unavailable)
        #expect(try stockFiles.map { try Data(contentsOf:$0) } == before)
    }

    @Test func disconnectedAndUnownedSourcesNeverIssueQuotaRequests() async throws {
        let f=Files(); defer { f.remove() }; try f.config()
        let collector=f.collector()
        let personal=try await collector.read(.antigravityPersonal,now:now)
        #expect(personal.state == .disconnected && personal.observedAt == nil)
        try f.cache("antigravity",driver:"antigravity",org:"new-ambient",subject:"x",windows:[week(70)],checked:now)
        let work=try await collector.read(.antigravityWork,now:now)
        #expect(work.state == .unavailable && work.windows.isEmpty && work.observedAt == nil)
        #expect(!work.details.contains(where:{$0.label=="Completed model"}))
        try f.json(["providerInstances": ["antigravity": ["driver": "antigravity", "usageAccess": "allowed",
                   "displayName": "Antigravity - Personal", "config": ["authMethod": "oauth-personal"]]]], ".t3/userdata/settings.json")
        let settings = try QuotaFile.decode(QuotaSettings.self, at: f.root.appendingPathComponent(".t3/userdata/settings.json"))
        #expect(settings.selected(.antigravityWork, home: f.root) == nil)
        #expect(settings.selected(.antigravityPersonal, home: f.root)?.id == "antigravity")
        func workInstance(_ config: [String: Any], name: String? = nil) throws -> String? {
            var row: [String: Any] = ["driver": "antigravity", "usageAccess": "allowed", "config": config]
            row["displayName"] = name
            try f.json(["providerInstances": ["antigravity": row]], ".t3/userdata/settings.json")
            let file = f.root.appendingPathComponent(".t3/userdata/settings.json")
            return try QuotaFile.decode(QuotaSettings.self, at: file).selected(.antigravityWork, home: f.root)?.id
        }
        let google: [String: Any] = ["authMethod": "oauth-personal", "gcpProject": "work-project"]
        #expect(try workInstance(google) == "antigravity")
        #expect(try workInstance(google, name: "Antigravity - Personal") == nil)
        #expect(try workInstance(["authMethod": "gemini-api-key", "gcpProject": "work-project"]) == nil)
        #expect(try workInstance(["authMethod": "oauth-personal", "gcpProject": " "]) == nil)
        #expect(try workInstance(["authMethod": "oauth-personal"]) == nil)
        try f.config()
        try f.cache("cursor",driver:"cursor",org:"one",subject:"x",windows:[week(30)],checked:now)
        #expect(try await collector.read(.grok,now:now).windows.isEmpty)
    }

    @Test func cursorOverallBelongsToOneCompletedAccountCheck() async throws {
        let f = Files()
        defer { f.remove() }
        try f.config()
        let usageTime = now.addingTimeInterval(1)
        let reset = now.addingTimeInterval(7 * 86_400)
        let windows: [[String: Any]] = [("autoPercentUsed","Cursor Models",19.0), ("totalPercentUsed","Overall",23.75)].map { id,label,used in
            ["id":id, "kind":"monthly", "label":label, "usedPercent":used, "resetsAt":ISO8601DateFormatter().string(from:reset), "windowDurationMins":10_080]
        }
        func profile(_ subject: String) throws {
            try f.json(["authInfo":["email":subject+"@example.invalid", "userId":subject == "owner" ? 17 : 23]], ".cursor/cli-config.json")
        }
        func snapshot(_ subject: String) throws {
            try f.cache("cursor", driver:"cursor", org:"", subject:subject, windows:windows, checked:now, usageDate:usageTime)
        }
        let logs = f.root.appendingPathComponent(".t3/userdata/logs")
        try FileManager.default.createDirectory(at:logs, withIntermediateDirectories:true)
        func probe(_ name: String, _ id: String, _ parent: String, _ start: Int64) throws -> Data {
            let ns = Int64(now.timeIntervalSince1970) * 1_000_000_000 + start
            let obj: [String:Any] = ["type":"effect-span", "name":name, "traceId":"trace", "spanId":id, "parentSpanId":parent,
                                     "startTimeUnixNano":String(ns), "exit":["_tag":"Success"]]
            return try JSONSerialization.data(withJSONObject:obj) + Data([10])
        }
        let health = try probe("checkCursorProviderStatus","auth","cycle",5_000_000)
        let usage = try probe("readCursorUsageLimits","usage","cycle",1_006_000_000)
        let exchange = try probe("exchangeCursorApiKey","key","usage",1_300_000_000)
        let trace = logs.appendingPathComponent("server.trace.ndjson")
        let collector = f.collector()
        try profile("owner")
        try snapshot("owner")
        try (health + usage + exchange).write(to:trace)
        let value = try await collector.read(.grok, now:usageTime.addingTimeInterval(1))
        #expect(value.windows.map(\.label) == ["Overall","Cursor Models"])
        #expect(value.windows.first?.remaining == 76.25 && value.observedAt == usageTime)
        #expect(value.windows.first?.reset == reset && value.identity != nil)
        let ended = try await collector.read(.grok, now:reset)
        #expect(ended.windows.map(\.reset) == [reset, reset])
        var saved = AppSnapshot()
        saved.accounts[.grok] = value
        for failedProof in [health + usage, health + usage + (try probe("exchangeCursorApiKey","key","unrelated",1_300_000_000)),
                            health + (try probe("readCursorUsageLimits","usage","different-cycle",1_006_000_000)) + exchange,
                            health + usage + exchange + (try probe("readCursorUsageLimits","standalone","other-cycle",1_050_000_000))] {
            try failedProof.write(to:trace)
            await expectRetained { try await collector.read(.grok, now:usageTime, previous:value) }
        }
        try (health + usage + exchange).write(to:trace)
        await expectRetained { try await f.collector(installed: nil).read(.grok, now:usageTime, previous:value) }
        let cache = f.root.appendingPathComponent(".t3/caches/cursor.json")
        try FileManager.default.removeItem(at: cache)
        await expectRetained { try await collector.read(.grok, now:usageTime, previous:value) }
        try Data("{".utf8).write(to: cache)
        let retained = await collector.restoringQuotaAccounts(in:saved, now:usageTime)
        #expect(retained.accounts[.grok] == value && retained.statuses[AccountID.grok.rawValue]?.isStale(at:usageTime) == true)
        try snapshot("owner")
        var denied = try #require(JSONSerialization.jsonObject(with: Data(contentsOf:cache)) as? [String:Any])
        denied["usageLimits"] = ["needsUsageAccess": true]
        denied["status"] = "notReady"
        try f.json(denied, ".t3/caches/cursor.json")
        let deniedResult = try await collector.read(.grok, now:usageTime, previous:value)
        #expect(deniedResult.state == .unavailable && deniedResult.observedAt == nil)
        try snapshot("owner")
        try profile("replacement")
        #expect(try await collector.read(.grok, now:usageTime, previous:value).windows.isEmpty)
        #expect(await collector.restoringQuotaAccounts(in:saved, now:usageTime).accounts[.grok]?.windows.isEmpty == true)
        try snapshot("replacement")
        #expect(try await collector.read(.grok, now:usageTime, previous:value).windows.isEmpty)
    }

    @Test func offlineRelaunchChecksTheCurrentAccountBeforePublishingSavedQuota() async throws {
        let files = Files()
        defer { files.remove() }
        try files.config()
        try files.codex(true, org:"personal", subject:"owner")
        try files.codex(false, org:"work", subject:"staff")
        try files.cache("codex", driver:"codex", org:"personal", subject:"owner", windows:[week(14)], checked:now)
        try files.cache("codex_w", driver:"codex", org:"work", subject:"staff", windows:[], checked:now)
        try files.claude(org:"office", subject:"claude-user", owner:"claude-user", at:now)
        let reader = files.collector()
        var saved = AppSnapshot()
        let policy = SourceStatus(lastSuccess:now, lastAttempt:now, staleAfter:now.addingTimeInterval(600), retryAt:now.addingTimeInterval(300))
        for slot in [AccountID.codexPersonal, .codexWork, .claudeWork] {
            saved.accounts[slot] = try await reader.read(slot, now:now)
            saved.statuses[slot.rawValue] = policy
        }
        let folder = files.root.appendingPathComponent("PromptFuelSnapshot")
        try await SnapshotStore(directory:folder).save(saved, sequence:1)
        let loaded = try await SnapshotStore(directory:folder).load()
        #expect(await reader.restoringQuotaAccounts(in: loaded, now: now) == loaded)
        try FileManager.default.removeItem(at: files.root.appendingPathComponent(".t3/caches/codex.json"))
        let temporarilyMissing = await reader.restoringQuotaAccounts(in: loaded, now: now)
        #expect(temporarilyMissing.accounts[.codexPersonal] == saved.accounts[.codexPersonal])
        let staleStatus = temporarilyMissing.statuses[AccountID.codexPersonal.rawValue]
        #expect(staleStatus?.lastSuccess == now && staleStatus?.isStale(at:now) == true)
        #expect(staleStatus?.lastAttempt == now && staleStatus?.retryAt == policy.retryAt)
        try files.codex(true, org:"work", subject:"staff")
        let ambiguous = await reader.restoringQuotaAccounts(in: loaded, now: now)
        #expect(ambiguous.accounts[.codexWork]?.state == .unavailable)
        #expect(ambiguous.accounts[.codexPersonal]?.windows.isEmpty == true)
        try files.codex(true, org:"different", subject:"replacement")
        try files.cache("claudeAgent", driver:"claudeAgent", org:"another", subject:"other", windows:[], checked:now)
        try files.json(["instanceId":"codex_w","driver":"codex","auth":["status":"unauthenticated"]], ".t3/caches/codex_w.json")
        let restored = await reader.restoringQuotaAccounts(in: loaded, now: now)
        #expect(restored.accounts[.codexPersonal]?.windows.isEmpty == true)
        #expect(restored.accounts[.codexWork]?.state == .unavailable)
        #expect(restored.accounts[.claudeWork]?.windows.isEmpty == true)
        #expect(restored.statuses[AccountID.codexPersonal.rawValue]?.lastSuccess == nil)
        #expect(restored.statuses[AccountID.codexPersonal.rawValue]?.retryAt == policy.retryAt)
        try files.cache("claudeAgent", driver:"claudeAgent", org:"office", subject:"claude-user", windows:[], checked:now)
        let binding = files.bindings.appendingPathComponent(AccountID.claudeWork.rawValue)
        try FileManager.default.removeItem(at: binding)
        let unbound = await reader.restoringQuotaAccounts(in: loaded, now: now)
        #expect(unbound.accounts[.claudeWork]?.windows.isEmpty == true)
        #expect(!FileManager.default.fileExists(atPath: binding.path))
    }

#if os(macOS)
    @Test func anyInstalledT3BuildDatesTheWriterAndAMissingAppDoesNot() throws {
        let f = Files()
        defer { f.remove() }
        let bundle = f.root.appendingPathComponent("T3 Code (Nightly).app")
        #expect(QuotaCollector.installedWriter(bundle: bundle) == .mac(nil))
        let plist = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": "9.9.9-nightly.20991231.1"],
                                                       format: .xml, options: 0)
        try FileManager.default.createDirectory(at: bundle.appendingPathComponent("Contents"), withIntermediateDirectories: true)
        try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
        let installed = try #require(QuotaCollector.installedWriter(bundle: bundle).activeSince)
        var attributes = stat()
        #expect(stat(bundle.path, &attributes) == 0)
        // Whole seconds would admit a sample taken earlier in the install's second.
        #expect(installed == Date(timeIntervalSince1970: Double(attributes.st_ctimespec.tv_sec)
                                  + Double(attributes.st_ctimespec.tv_nsec) / 1e9))
    }
#endif
}
