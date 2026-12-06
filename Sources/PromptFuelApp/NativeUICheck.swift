import AppKit
import PromptFuelCore

@MainActor
enum NativeUICheck {
    struct Failure: LocalizedError {
        var errorDescription: String?
        init(_ description: String) { errorDescription = description }
    }

    static func run(_ menu: MenuController, defaults: UserDefaults, directory: URL) async -> Bool {
        do {
            try await exercise(menu, defaults: defaults, directory: directory)
            return true
        } catch {
            fputs("Native UI check failed: \(error.localizedDescription)\n", stderr)
            return false
        }
    }

    static func require(_ result: Bool, _ description: String) throws {
        if !result { throw Failure(description) }
    }

    private static let firstPeer = "example-one"
    private static let secondPeer = "example-two"
    private static let fixtureHosts = HistoryHosts(peer1: firstPeer, peer2: secondPeer)

    static func configureFixture(_ defaults: UserDefaults) {
        defaults.set(100.0, forKey: "workWeeklyBudgetUSD")
        defaults.set(firstPeer, forKey: "historyPeer1")
        defaults.set(secondPeer, forKey: "historyPeer2")
    }

    static func sample(at now: Date) -> AppSnapshot {
        let start = now.addingTimeInterval(-3.5 * 86400), reset = now.addingTimeInterval(3.5 * 86400)
        var sample = AppSnapshot.empty
        fixtureHosts.bind(&sample)
        for (account, percent) in [(AccountID.claudeWork, 62.0), (.codexPersonal, 28.0)] {
            sample.accounts[account] = AccountReading(account: account, state: .measured,
                windows: [QuotaWindow(label: "Weekly", remaining: percent, start: start, reset: reset, generalWeekly: true)],
                observedAt: now, source: "Offline UI fixture")
        }
        sample.accounts[.codexWork] = AccountReading(account: .codexWork, state: .measured,
            windows: [QuotaWindow(label: "Session", remaining: 55, start: start, reset: reset)],
            observedAt: now, source: "Offline Work fixture")
        sample.statuses[ClaudeResetCredits.sourceKey] = SourceStatus(message: ClaudeResetCredits.permissionNeeded)
        sample.accounts[.codexPersonal]?.identity = "fixture-owner-personal"
        sample.accounts[.codexWork]?.identity = "fixture-owner-work"
        sample.codexResetCredits = [
            .codexPersonal: ResetCreditReading(identity: "fixture-owner-personal", source: "Offline Personal fixture",
                observedAt: now, inventory: .aggregate(count: 2, nextExpiry: reset)),
            .codexWork: ResetCreditReading(identity: "fixture-owner-work", source: "Offline Work fixture",
                observedAt: now, inventory: .aggregate(count: 0, nextExpiry: nil))
        ]
        sample.accounts[.antigravityPersonal] = AccountReading(account: .antigravityPersonal, state: .disconnected,
            source: "Fixture", note: "Disabled in the sample profile")
        sample.accounts[.grok] = AccountReading(account: .grok, state: .measured,
            windows: [QuotaWindow(label: "Overall", remaining: 76.25, start: start, reset: reset)],
            observedAt: now, source: "Offline Cursor fixture")
        sample.cursorBotAllowance = CursorBotAllowance(identity: "fixture-owner", observedAt: now, remaining: 73, reset: reset, shared: false)
        let week = WorkAntigravityWeek.window(containing: now)
        let coverage = fixtureHosts.enabled.map { host in
            let available = host != .peer2
            return WorkAntigravityHostCoverage(host: host, observedAt: available ? week.start : nil,
                                               checkedAt: available ? week.start : nil, requestCount: available ? 50 : 0,
                                               available: available, note: nil)
        }
        sample.workAntigravityWeek = WorkAntigravityWeek(start: week.start, end: week.end, tokens: 12_345_000,
            requestCount: 100, conflictedRequests: 0, coverage: coverage, estimatedSpendUSD: 30,
            pricedRequests: 84, pricingDate: now)
        let end = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 86400) * 86400)
        sample.history = [HistoryReport(days: 7, start: end.addingTimeInterval(-7 * 86400), end: end,
            grokModelRequests: 6, grokBotRequests: 4, grokCoveredDays: 5, grokRecordedRequests: 10)]
        sample.billing[.openRouter] = BillingReading(provider: .openRouter, balanceUSD: 42.50, observedAt: now)
        return sample
    }

    struct AccessibleEntry {
        let id: String?
        let role: String?
        let text: [String]
        let frame: NSRect?
        func contains(_ wanted: String) -> Bool {
            text.contains { $0.contains(wanted) }
        }
    }

    static func accessibleEntries(_ root: Any) -> [AccessibleEntry] {
        var seen = Set<ObjectIdentifier>()
        var entries = [AccessibleEntry]()
        func walk(_ node: Any, depth: Int) {
            guard depth < 24, seen.count < 300, let object = node as? NSObject,
                  seen.insert(ObjectIdentifier(object)).inserted else { return }
            // SwiftUI nodes can implement AX selectors without declaring NSAccessibilityProtocol.
            func read(_ name: String) -> Any? {
                let getter = NSSelectorFromString(name)
                return object.responds(to: getter) ? object.perform(getter)?.takeUnretainedValue() : nil
            }
            let text = ["accessibilityTitle", "accessibilityLabel", "accessibilityValue"].compactMap { read($0) as? String }
            let id = read("accessibilityIdentifier") as? String
            entries.append(AccessibleEntry(id: id, role: read("accessibilityRole") as? String, text: text,
                                           frame: id == nil ? nil : (object as AnyObject).accessibilityFrame?()))
            let children = read("accessibilityChildren") as? [Any] ?? []
            for child in children { walk(child, depth: depth + 1) }
        }
        walk(root, depth: 0)
        return entries
    }

    static func clickControl(_ id: String, in panel: MenuPanel) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        var target: NSRect?
        repeat {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            let matches = NativeUICheck.accessibleEntries(panel).filter { $0.id == id && $0.role == "AXButton" }
            if matches.count == 1, let frame = matches[0].frame, frame.height > 0 { target = frame; break }
            try await Task.sleep(for: .milliseconds(20))
        } while ContinuousClock.now < deadline
        guard let target else { throw Failure("The visible control is missing or duplicated: " + id) }
        guard id != "PromptFuel.connectClaude" || target.height >= 24 else { throw Failure("Connect Claude has a text-sized hit target") }
        let point = panel.convertPoint(fromScreen: NSPoint(x: target.minX + 8, y: target.midY))
        let stamp = ProcessInfo.processInfo.systemUptime
        func event(_ kind: NSEvent.EventType) -> NSEvent? {
            NSEvent.mouseEvent(with: kind, location: point, modifierFlags: [], timestamp: stamp, windowNumber: panel.windowNumber,
                               context: nil, eventNumber: 7813, clickCount: 1, pressure: kind == .leftMouseDown ? 1 : 0)
        }
        guard let down = event(.leftMouseDown), let up = event(.leftMouseUp) else { throw Failure("Could not create fixture mouse events") }
        // AppKit controls may consume mouse-up in their tracking loop; SwiftUI rows receive it in the next dispatch.
        NSApp.postEvent(up, atStart: true)
        NSApp.sendEvent(down)
        if let queued = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: false),
           queued.windowNumber == panel.windowNumber, queued.eventNumber == up.eventNumber,
           abs(queued.timestamp - up.timestamp) < 0.000_001,
           let release = NSApp.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) {
            NSApp.sendEvent(release)
        }
        await Task.yield()
    }

    static func assertPanel(_ panel: NSWindow, _ description: String, until accepts: ([AccessibleEntry]) -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(2)
        repeat {
            panel.contentView?.layoutSubtreeIfNeeded()
            panel.displayIfNeeded()
            let entries = accessibleEntries(panel)
            if accepts(entries) { return }
            try await Task.sleep(for: .milliseconds(25))
        } while ContinuousClock.now < deadline
        let controls = accessibleEntries(panel).filter { $0.id != nil || $0.role == "AXLink" }
        let detail = controls.map { "\($0.role ?? "?") \($0.id ?? "") \($0.text.joined(separator: " "))" }
        throw Failure(description + ". Visible controls: " + detail.joined(separator: " | "))
    }

    private static func containsAccessibleText(_ root: Any, _ wanted: String) -> Bool {
        accessibleEntries(root).contains { $0.contains(wanted) }
    }

    private static func checkOfflineSnapshot(_ directory: URL, defaults: UserDefaults) async throws {
        let folder = directory.appendingPathComponent("snapshot-only")
        var snapshot = sample(at: Date())
        guard let week = snapshot.workAntigravityWeek else { throw Failure("Weekly fixture missing") }
        let checkDate = week.start.addingTimeInterval(86400)
        let end = Date(timeIntervalSince1970: floor(checkDate.timeIntervalSince1970 / 86400) * 86400)
        snapshot.history = [HistoryReport(days: 7, start: end.addingTimeInterval(-7 * 86400), end: end,
            buckets: [HistoryDay(date: end.addingTimeInterval(-86400), tokens: 765, partial: true)])]
        try await SnapshotStore(directory: folder).save(snapshot, sequence: 1)
        let model = AppModel(offline: true, fixtureDirectory: folder, fixtureDefaults: defaults)
        model.start()
        defer { model.stop() }
        await model.waitForInitialLoad()
        func advance(to date: Date) async throws {
            model.advanceDisplayClock(to: date, systemChanged: true)
            let deadline = ContinuousClock.now + .seconds(2)
            while model.snapshot.historyReport(host: nil, days: 7, at: date) == nil, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        try await advance(to: week.end)
        try require(model.snapshot.workAntigravityWeek == nil &&
                    model.snapshot.historyReport(host: nil, days: 7, at: week.end)?.recordedTotal != 765,
                    "An expired offline summary survived its Friday and UTC cutoffs")
        try await advance(to: checkDate)
        try require(model.snapshot.historyReport(host: nil, days: 7, at: checkDate)?.recordedTotal == 765 &&
                    model.snapshot.workAntigravityWeek?.tokens == 12_345_000,
                    "An offline clock correction did not recover the saved week and UTC history")
    }

    private static func exercise(_ menu: MenuController, defaults: UserDefaults, directory: URL) async throws {
        try await checkOfflineSnapshot(directory, defaults: defaults)
        let prefs = menu.preferences
        try require(menu.capsule.loadedGlyphCount == PinID.allCases.count, "Provider glyph resources did not load")
        try require(prefs.pinned == [.claudeWork, .codexPersonal], "Initial pins must be Claude Work and Codex Personal")
        try require(menu.model.loadState == .loading && !menu.item.isVisible, "Pins appeared before cache verification")
        menu.toggleMenu()
        try require(!menu.panel.isVisible, "Panel opened before cache verification")

        var saved = sample(at: menu.model.now)
        let period = WorkAntigravityWeek.window(containing: menu.model.now)
        let checked = max(period.start, menu.model.now.addingTimeInterval(-120))
        let future = menu.model.now.addingTimeInterval(120)
        let hosts = [(HostID.peer1, checked, 12_345, "a"), (.local, future, 500, "b")]
        let today = Date(timeIntervalSince1970: floor(menu.model.now.timeIntervalSince1970 / 86400) * 86400)
        let expiredEnd = today.addingTimeInterval(-86400)
        let dayStart = Int64(expiredEnd.timeIntervalSince1970 * 1000)
        let history = directory.appendingPathComponent("History", isDirectory: true)
        try FileManager.default.createDirectory(at: history, withIntermediateDirectories: true)
        for (host, asOf, tokens, key) in hosts {
            let alias = String(repeating: key, count: 64)
            let event: [String: Any] = ["id": alias, "aliases": [alias], "stamp": Int64(checked.timeIntervalSince1970 * 1000),
                                         "account": "work", "usage": [tokens, 0, 0, 0, 0, 0]]
            let slice: [String: Any] = ["start": Int64(period.start.timeIntervalSince1970 * 1000), "available": true,
                                         "observedAt": asOf, "checkedAt": asOf, "requests": ["rows": [event], "conflicts": []]]
            let row: [String: Any] = ["id": String(repeating: "e", count: 64), "account": "claude",
                                      "stamp": dayStart + 1000, "usage": [221, 0, 0, 0, 0, 0]]
            let daySlice: [String: Any] = ["source": "claude", "day": dayStart, "observed": checked,
                                           "complete": true, "rows": [row], "conflicts": [], "notes": []]
            let slices: [String: Any] = host == .peer1 ? ["claude-" + String(dayStart): daySlice] : [:]
            let ledger: [String: Any] = ["version": 3, "slices": slices, "workAntigravity": slice]
            let data = try PropertyListSerialization.data(fromPropertyList: ledger, format: .binary, options: 0)
            try data.write(to: history.appendingPathComponent(fixtureHosts.ledgerName(for: host)))
        }
        saved.workAntigravityWeek = WorkAntigravityWeek(start: period.start, end: period.end, tokens: 12_845,
            requestCount: 2, conflictedRequests: 0, coverage: hosts.map {
                WorkAntigravityHostCoverage(host: $0.0, observedAt: $0.1, checkedAt: $0.1, requestCount: 1, available: true, note: nil)
            })
        let expiredBucket = HistoryDay(date: expiredEnd.addingTimeInterval(-86400), tokens: 765, partial: false)
        saved.history = [HistoryReport(days: 7, start: expiredEnd.addingTimeInterval(-7*86400), end: expiredEnd, buckets: [expiredBucket], grokModelRequests: 43)]
        saved.billingRevisions = [.openRouter: "fixture-wallet"]
        defaults.set("fixture-wallet", forKey: "billingRevision.openRouter")
        try await SnapshotStore(directory: directory).save(saved, sequence: 1)
        prefs.set(.openRouter, enabled: true)
        menu.model.start()
        await menu.model.waitForInitialLoad()
        menu.updateStrip()
        let deadline = ContinuousClock.now + .seconds(2)
        while menu.item.button?.window?.screen == nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        guard menu.model.loadState == .ready, menu.item.isVisible, let button = menu.item.button,
              let window = button.window, window.screen != nil else {
            throw Failure("Saved fixture state=\(menu.model.loadState), status item visible=\(menu.item.isVisible), screen attached=\(menu.item.button?.window?.screen != nil). \(menu.model.cacheNotice ?? "")")
        }
        try require(menu.capsule.accessibilitySummary.contains("$42.50 remaining"), "Verified saved wallet did not paint on the first strip")
        try require(menu.model.snapshot.accounts[.claudeWork]?.state == .unavailable &&
                    !menu.capsule.accessibilitySummary.contains("62%"), "An ownerless saved reading escaped identity validation")
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try require(menu.panel.isVisible && containsAccessibleText(menu.panel, "$42.50"), "First panel omitted the saved wallet")
        try require(menu.model.snapshot.workAntigravityWeek?.reading(at: menu.model.now)?.tokens == 12_345 &&
                    menu.model.snapshot.historyReport(host: nil, days: 7, at: menu.model.now)?.recordedTotal == 221,
                    "The first frame selected the wrong offline totals")
        try await clickControl("PromptFuel.account.antigravityWork", in: menu.panel)
        try await assertPanel(menu.panel, "A future host reading hid the other Mac's verified total in work details") {
            $0.contains { $0.contains("Recorded tokens") && $0.contains(12_345.formatted()) }
        }
        menu.navigation.tab = .history
        try await assertPanel(menu.panel, "History did not replace the prior UTC window with current offline ledger data") {
            $0.contains { $0.contains("221") } && !$0.contains { $0.contains("765") || $0.contains("43 recorded requests") }
        }
        try require(menu.model.snapshot.historyReport(host: .peer1, days: 30, at: menu.model.now)?.recordedTotal == 221,
                    "The per-host 30-day window omitted the offline ledger")
        let nextFriday = WorkAntigravityWeek.window(containing: menu.model.now).end
        let resetWeek = WorkWeekDisplay(saved: saved.workAntigravityWeek, now: nextFriday)
        try require(resetWeek.reading == nil, "A prior week's tokens remained visible after Friday's reset")
        try require(resetWeek.subtitle == "No reading for this week" && resetWeek.spoken.contains(resetWeek.subtitle),
                    "Friday rollover described a missing reading as partial logs")
        let emptyWeek = WorkAntigravityWeek(start: period.start, end: period.end, tokens: nil,
                                            requestCount: 0, conflictedRequests: 0, coverage: [])
        let waiting = WorkWeekDisplay(saved: emptyWeek, now: period.start)
        try require(waiting.subtitle == "No verified requests yet" && waiting.spoken.contains(waiting.subtitle),
                    "An empty scan sounded like a measured weekly total")
        let zeroWeek = WorkAntigravityWeek(start: period.start, end: period.end, tokens: 0,
                                           requestCount: 1, conflictedRequests: 0, coverage: [])
        let zero = WorkWeekDisplay(saved: zeroWeek, now: period.start)
        try require(zero.value == "0 tokens" && zero.spoken.contains("partial"), "A recorded zero became an empty scan")
        for contributed in [true, false] {
            var cachedHost = WorkAntigravityHostCoverage(host: .peer1, observedAt: checked, checkedAt: checked,
                requestCount: contributed ? 0 : 1, available: false, note: nil)
            cachedHost.contributed = contributed
            let week = WorkAntigravityWeek(start: period.start, end: period.end, tokens: 10, requestCount: 1,
                conflictedRequests: 0, coverage: [cachedHost])
            let display = WorkWeekDisplay(saved: week, now: menu.model.now)
            try require(display.budgetCoverage.contains("includes cached logs") == contributed &&
                        display.spoken.contains("includes cached records") == contributed,
                        "The work budget labeled cached evidence from the wrong host")
        }
        menu.closeMenu()
        var denied = menu.model.snapshot
        _ = denied.revokeBilling([.wallet, .spend], for: .openRouter, revision: "fixture-wallet")
        denied.statuses[BillingID.openRouter.rawValue] = SourceStatus(message: "The key budget lookup timed out.")
        menu.model.snapshot = denied
        menu.updateStrip()
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try require(menu.capsule.accessibilitySummary.contains("Management key") && !containsAccessibleText(menu.panel, "Management key"),
                    "The wallet pin lost its permission guidance or the full instructions appeared in Overview")
        try await clickControl("PromptFuel.wallet.openRouter", in: menu.panel)
        try await assertPanel(menu.panel, "The wallet row did not open its billing permission guidance") {
            menu.navigation.tab == .api && $0.contains { $0.contains("Management key") } &&
                $0.contains { $0.role == "AXLink" && $0.contains("Open billing") }
        }
        menu.closeMenu()
        prefs.set(.openRouter, enabled: false)

        let emptyStore = SnapshotStore(directory: directory.appendingPathComponent("empty"))
        menu.model.snapshot = try await emptyStore.load()
        menu.updateStrip()
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try require(menu.panel.isVisible && containsAccessibleText(menu.panel, "Awaiting reading"),
                    "An empty store must open with a missing-reading label")
        menu.closeMenu()

        let now = menu.model.now
        let sample = Self.sample(at: now)
        let reset = now.addingTimeInterval(3.5 * 86400)
        menu.model.snapshot = sample
        menu.updateStrip()
        try require(menu.capsule.accessibilitySummary.contains("Claude Work, 62% left"), "Missing accessible Claude reading")
        try require(menu.capsule.accessibilitySummary.contains("Codex Personal, 28% left"), "Missing accessible Codex reading")
        let current = menuReadings(snapshot: sample, preferences: prefs, now: now)
        try require(current.allSatisfy { $0.spoken.contains("observed Just now") }, "A current pin omitted its observation age")
        try require(Display.age(now.addingTimeInterval(120), now: now) == "Ahead of local clock",
                    "A future observation was labeled fresh")
        let initialWidth = menu.item.length
        try require(initialWidth < 159, "Default strip retained its original 159-point width")
        let slots = StripLayout(readings: current, budget: 540).slots
        try require(slots.map(\.x).first == 0 && slots.count == 2, "Default pins retained an outer margin")
        prefs.set(.antigravityWork, enabled: true)
        let workPeriod = WorkAntigravityWeek.window(containing: now)
        var workSample = sample
        workSample.accounts[.antigravityWork] = AccountReading(account: .antigravityWork, state: .observed, observedAt: now,
                                                                source: "Work activity fixture")
        func workPin(at date: Date) -> PinReading? {
            menuReadings(snapshot: workSample, preferences: prefs, now: date).first { $0.id == .antigravityWork }
        }
        defaults.removeObject(forKey: "workWeeklyBudgetUSD")
        try require(workPin(at: now)?.remaining == nil && workPin(at: now)?.value == "—",
                    "A profile with no configured budget showed a percentage")
        defaults.set(true, forKey: "workWeeklyBudgetUSD")
        try require(prefs.workWeeklyBudgetUSD == nil, "A boolean preference became a one-dollar budget")
        defaults.set(100.0, forKey: "workWeeklyBudgetUSD")
        let priced = workPin(at: now)
        try require(priced?.value == "≈70%" && priced?.remaining == 70 && priced?.stale == false &&
                    priced?.spoken.contains("Estimated 70%") == true && priced?.spoken.contains("84 of 100 requests priced") == true,
                    "The Antigravity Work pin lost its weekly estimate, circle, or accessible pricing coverage")
        let rollover = workPin(at: workPeriod.end)
        try require(rollover?.value == "—" && rollover?.remaining == nil, "An expired work estimate survived Friday rollover")
        guard let contributing = workSample.workAntigravityWeek?.coverage.first(where: \.contributedToTotal)?.host else {
            throw Failure("Expected a contributing work host")
        }
        workSample.statuses[contributing.rawValue] = SourceStatus(staleAfter: now)
        try require(workPin(at: now)?.stale == true && workPin(at: now)?.remaining == priced?.remaining,
                    "The work pin missed a contributing host’s freshness deadline")
        workSample.statuses.removeValue(forKey: contributing.rawValue)
        let retained = WorkAntigravityHostCoverage(host: .peer1, observedAt: now, checkedAt: now, requestCount: 1,
                                                   available: false, note: nil)
        let workStrip = CapsuleView(frame: .zero)
        for (spend, expected) in [(nil, nil), (0.0, 100.0), (4.0, 96.0), (100.0, 0.0)] as [(Double?, Double?)] {
            workSample.workAntigravityWeek = WorkAntigravityWeek(start: workPeriod.start, end: workPeriod.end, tokens: 20,
                requestCount: 1, conflictedRequests: 0, coverage: [retained], estimatedSpendUSD: spend,
                pricedRequests: spend == nil ? 0 : 1)
            let pin = workPin(at: now)
            let amountMatches = expected.map { abs((pin?.remaining ?? -1) - $0) < 0.00001 } ?? (pin?.remaining == nil)
            try require(amountMatches && pin?.value == (expected.map { "≈" + Display.percent($0) } ?? "—") &&
                        pin?.stale == (spend != nil), "The work pin confused unpriced tokens, zero spend, or an exhausted budget")
            workStrip.update(readings: [pin].compactMap { $0 }, budget: 200, animated: false)
            let discs = (workStrip.layer?.sublayers ?? []).compactMap { $0 as? CAShapeLayer }
            try require(expected == nil ? discs.isEmpty : (discs.count == 1 && discs[0].lineDashPattern != nil),
                        "The work strip did not draw the cached estimate disc or suppress it for missing prices")
        }
        let halfway = workPeriod.start.addingTimeInterval(workPeriod.duration / 2)
        let active = WorkAntigravityHostCoverage(host: .peer1, observedAt: halfway, checkedAt: halfway, requestCount: 2, available: true, note: nil)
        let partialWeek = WorkAntigravityWeek(start: workPeriod.start, end: workPeriod.end, tokens: 100,
            requestCount: 2, conflictedRequests: 0, coverage: [active], estimatedSpendUSD: 80, pricedRequests: 1)
        let ahead = WorkWeekDisplay(saved: partialWeek, now: halfway, budgetUSD: 100)
        try require(ahead.budgetStatus(at: halfway).contains("Above pace") && ahead.budgetPaceMark(at: halfway) == 0.5,
                    "Priced work already above even usage lost its estimated pace warning or tick")
        let estimateWidth = ceil(("≈100%" as NSString).size(withAttributes: [.font: PinID.valueFont]).width)
        try require(PinID.percentOffset + estimateWidth <= PinID.antigravityWork.slotWidth, "A full estimated work pin clipped its percentage")
        prefs.set(.antigravityWork, enabled: false)
        try checkStripAppearance(menu.capsule, slots: slots)
        try checkPopupMaterial(menu.panel)
        let animationsExpected = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion && window.isVisible
        menu.capsule.animate(reduceMotion: true)
        try require(!menu.capsule.hasAnimation, "Reduce Motion left an animation attached")
        menu.capsule.animate()
        try require(menu.capsule.hasAnimation == animationsExpected, "Fresh-reading animation did not respect the display setting")
        try await Task.sleep(for: .milliseconds(850))
        try require(!menu.capsule.hasAnimation, "Idle animation remained active")
        for value in [9.0, 10, 100] {
            var varied = sample
            varied.accounts[.codexPersonal]?.windows[0].remaining = value
            menu.model.snapshot = varied
            menu.updateStrip()
            try require(menu.item.length == initialWidth, "Pin geometry changed with a quota value")
            let pins = menuReadings(snapshot: varied, preferences: prefs, now: now)
            try require(StripLayout(readings: pins, budget: 540).slots.map(\.x) == slots.map(\.x),
                        "A neighboring account moved when the remaining percentage changed")
        }
        var stale = sample
        stale.statuses[AccountID.codexPersonal.rawValue] = SourceStatus(lastSuccess: now, message: "Offline fixture")
        try require(menuReadings(snapshot: stale, preferences: prefs, now: now).last?.stale == true, "Missing stale state")
        let expired = menuReadings(snapshot: sample, preferences: prefs, now: reset).last
        let missing = menuReadings(snapshot: .empty, preferences: prefs, now: reset).last
        try require(expired?.remaining == nil && expired?.value == "Reset" && expired?.value != missing?.value &&
                    expired?.spoken.contains("Awaiting reset reading") == true, "Expired and missing quotas collapsed")
        var zeroUse = sample
        zeroUse.accounts[.claudeWork]?.windows[0].remaining = 100
        func fullWindow() -> AccountPresentation { AccountPresentation(id: .claudeWork, snapshot: zeroUse, selected: nil, now: now) }
        try require(fullWindow().detail.contains("Pace pending"), "Full measured window omitted pending pace")
        zeroUse.accounts[.claudeWork]?.windows[0].start = nil
        try require(!fullWindow().detail.contains("Pace pending"), "Window with unknown start showed pending pace")
        let partial = HistoryReport(days: 7, start: now, end: reset, grokModelRequests: 4, grokBotRequests: 0, grokCoveredDays: 3)
        try require(GrokActivity.coverage(partial) == "Partial · 3 of 7 days covered", "Grok activity hid partial coverage")
        prefs.set(.openRouter, enabled: true)
        for amount in [0.0, 42.50, 999_999_999] {
            var varied = sample
            varied.billing[.openRouter]?.balanceUSD = amount
            let pins = menuReadings(snapshot: varied, preferences: prefs, now: now)
            let layout = StripLayout(readings: pins, budget: 195)
            try require(layout.slots.map(\.reading.id) == [.claudeWork, .codexPersonal] && layout.hiddenCount == 1,
                        "Money changed which pins fit")
        }
        prefs.set(.claudeWork, enabled: false)
        let reopened = PinPreferences(defaults: defaults)
        try require(reopened.pinned == [.codexPersonal, .openRouter], "Pin choice failed to survive reload")
        prefs.set(.claudeWork, enabled: true)
        prefs.set(.openRouter, enabled: false)
        try require(prefs.pinned == [.claudeWork, .codexPersonal], "Re-pinning moved a prior slot")

        menu.model.snapshot = sample
        menu.updateStrip()
        var times: [Double] = []
        for index in 0..<20 {
            NSApp.sendAction(button.action!, to: button.target, from: button)
            try require(menu.panel.isVisible && menu.navigation.tab == .overview, "A warm click missed the overview")
            times.append(menu.lastPaintMilliseconds)
            if index == 0 { try await checkOverviewRows(menu) }
            menu.closeMenu()
            try await Task.sleep(for: .milliseconds(10))
        }
        let p95 = times.sorted()[18]
        var ended = sample
        ended.accounts[.grok]?.windows[0].reset = now
        ended.cursorBotAllowance = CursorBotAllowance(identity: "fixture-owner", observedAt: now, remaining: 73, reset: now, shared: false)
        menu.model.snapshot = ended
        NSApp.sendAction(button.action!, to: button.target, from: button)
        let endedRows = accessibleEntries(menu.panel)
        for id in ["PromptFuel.account.grok", "PromptFuel.grokBotAllowance"] {
            try require(endedRows.contains { $0.id == id && $0.contains("Ended") && $0.contains("Awaiting reset") &&
                                             !$0.contains("76%") && !$0.contains("73%") },
                        "An expired allowance still appeared current: " + id)
        }
        try await clickControl("PromptFuel.grokBotAllowance", in: menu.panel)
        try await assertPanel(menu.panel, "The ended Cursor or Grok Bot window lost its end date in Details") { entries in
            entries.contains { $0.contains("Window ended") } &&
                !entries.contains { $0.contains("76% left") || $0.contains("73% left") }
        }
        menu.closeMenu()
        ended.accounts[.grok] = nil
        ended.statuses[AccountID.grok.rawValue] = SourceStatus(message: "Cursor fixture unavailable")
        ended.cursorBotAllowance = nil
        ended.statuses["cursorBotAllowance"] = SourceStatus(message: "Grok Bot fixture unavailable")
        menu.model.snapshot = ended
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try require(!containsAccessibleText(menu.panel, "Cursor fixture unavailable") && !containsAccessibleText(menu.panel, "Grok Bot fixture unavailable"),
                    "Overview repeated the full Cursor error messages")
        try await clickControl("PromptFuel.grokBotAllowance", in: menu.panel)
        try await assertPanel(menu.panel, "Grok detail lost separate errors or offered consent for a generic failure") { entries in
            menu.navigation.account == .grok && entries.contains { $0.contains("Cursor fixture unavailable") } &&
                entries.contains { $0.contains("Grok Bot fixture unavailable") } && entries.contains { $0.contains("Open Cursor usage") } &&
                !entries.contains { $0.contains("Connect Cursor…") || $0.contains("40% of activity") }
        }
        menu.closeMenu()
        ended.statuses["cursorBotAllowance"] = SourceStatus(message: "Connect Cursor to allow PromptFuel to read the selected CLI sign-in in Keychain.")
        menu.model.snapshot = ended
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try await clickControl("PromptFuel.grokBotAllowance", in: menu.panel)
        try await assertPanel(menu.panel, "The dashboard credential error omitted the Connect Cursor action") {
            $0.contains { ($0.role == "AXLink" || $0.role == "AXButton") && $0.contains("Connect Cursor…") }
        }
        menu.closeMenu()
        var shared = sample
        shared.cursorBotAllowance = CursorBotAllowance(identity: "fixture-owner", observedAt: now.addingTimeInterval(-3600),
                                                       remaining: 0, reset: reset, shared: true)
        shared.statuses["cursorBotAllowance"] = SourceStatus(staleAfter: now)
        menu.model.snapshot = shared
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try require(accessibleEntries(menu.panel).contains { $0.id == "PromptFuel.grokBotAllowance" && $0.contains("0%") && $0.contains("Cached") },
                    "Overview lost the cached, exhausted Bot allowance")
        try await clickControl("PromptFuel.grokBotAllowance", in: menu.panel)
        try await assertPanel(menu.panel, "The cached, exhausted shared pool lost its value, scope or age in Details") { entries in
            entries.contains { $0.contains("0% left") } && entries.contains { $0.contains("Shared weekly pool") } &&
                entries.contains { $0.contains("Cached · 1h") }
        }
        menu.closeMenu()
        var trial = sample
        trial.cursorBotAllowance = CursorBotAllowance(identity: "fixture-owner", observedAt: now, remaining: 73, reset: nil,
                                                      shared: false, trialExpiresAt: now)
        menu.model.snapshot = trial
        NSApp.sendAction(button.action!, to: button.target, from: button)
        try require(containsAccessibleText(menu.panel, "Trial ended") && !containsAccessibleText(menu.panel, "73% left"),
                    "An ended Bot trial still showed an allowance")
        menu.closeMenu()
        try await checkResetCreditPopup(menu)
        try await ResetCreditLifecycleCheck.run(delegate: menu)
        print(String(format: "NativeUICheck saved_first_paint=yes ownerless_quota_hidden=yes transparent_strip=yes adaptive_material=yes work_pin=96_percent_and_disc subscription_rows=aligned pace_and_balances=verified clicks=20 offline=true p95_AppKit_click_to_draw_ms=%.2f strip_points=%.0f finite_animation=%@",
                     p95, initialWidth, animationsExpected ? "yes" : "suppressed"))
        try require(p95 < 100, "Warm menu p95 reached \(p95) ms")
    }

    private static func checkOverviewRows(_ menu: MenuController) async throws {
        let initial = menu.model.snapshot
        defer { menu.model.snapshot = initial }
        let rows = accessibleEntries(menu.panel)
        let expected = [
            ("PromptFuel.account.claudeWork", "62%", "Below pace"),
            ("PromptFuel.account.codexPersonal", "28%", "Above pace"),
            ("PromptFuel.account.antigravityWork", "70%", ""),
            ("PromptFuel.account.grok", "76%", ""),
            ("PromptFuel.grokBotAllowance", "73%", ""),
            ("PromptFuel.wallet.openRouter", "$42.50", "")
        ]
        var frames: [NSRect] = []
        for (id, value, status) in expected {
            let found = rows.filter { $0.id == id && $0.role == "AXButton" }
            guard found.count == 1, let entry = found.first, let frame = entry.frame else {
                throw Failure("Overview needs one actionable row for " + id)
            }
            try require(entry.contains(value) && (status.isEmpty || entry.contains(status)), "Overview omitted the value or pace for " + id)
            if id == "PromptFuel.account.antigravityWork" {
                try require((entry.contains("≈") || entry.text.contains { $0.localizedCaseInsensitiveContains("estimated") }) &&
                            !entry.contains("Below pace") && !entry.contains("On pace"), "Incomplete work pricing looked like a confirmed budget or pace")
            }
            frames.append(frame)
        }
        try require(frames.allSatisfy { abs($0.minX - frames[0].minX) < 2 && abs($0.maxX - frames[0].maxX) < 2 },
                    "Subscription and wallet rows have different leading or trailing edges")
        let captions = ["requests priced", "recorded requests", "recorded tokens", "Cursor dashboard", "5 of 7 days", "Next expiry", "Resets in "]
        try require(!rows.contains { entry in captions.contains { entry.contains($0) } }, "Overview repeated source, date, coverage or history captions")
        for (id, title) in [("PromptFuel.account.grok", "Cursor · Overall"), ("PromptFuel.grokBotAllowance", "Grok Bot")] {
            try await clickControl(id, in: menu.panel)
            try await assertPanel(menu.panel, "The selected allowance opened with the wrong heading") { entries in
                entries.contains { $0.id == "PromptFuel.accountDetail.title" && $0.contains(title) }
            }
            menu.navigation.account = nil
            try await assertPanel(menu.panel, "Returning from the allowance did not restore Overview") { entries in
                entries.contains { $0.id == "PromptFuel.grokBotAllowance" }
            }
        }
        try await clickControl("PromptFuel.account.antigravityWork", in: menu.panel)
        try await assertPanel(menu.panel, "Work details lost its budget, exact estimate or pricing coverage") { entries in
            entries.contains { $0.contains("$100.00") } && entries.contains { $0.contains("$70.00") } &&
                entries.contains { $0.contains("84 of 100 requests priced") && $0.contains("2 of 3 hosts") }
        }
        menu.navigation.tab = .history
        try await assertPanel(menu.panel, "History lost independent Grok counts, their share or partial coverage") { entries in
            entries.contains { $0.contains("6 recorded requests") } && entries.contains { $0.contains("4 recorded requests") } &&
                entries.contains { $0.contains("40%") } && entries.contains { $0.contains("5 of 7 days covered") }
        }
        var changed = initial
        changed.accounts[.claudeWork]?.windows[0].remaining = 52
        changed.accounts[.claudeWork]?.windows.append(QuotaWindow(label: "Session", remaining: 83))
        changed.billing[.openRouter]?.balanceUSD = 0
        menu.model.snapshot = changed
        menu.navigation.reset()
        try await assertPanel(menu.panel, "Overview failed to distinguish on-pace usage and a measured zero wallet") { entries in
            entries.contains { $0.id == "PromptFuel.account.claudeWork" && $0.contains("Weekly") && $0.contains("52%") && $0.contains("On pace") } &&
                entries.contains { $0.id == "PromptFuel.wallet.openRouter" && $0.contains("$0.00") }
        }
        try await clickControl("PromptFuel.wallet.openRouter", in: menu.panel)
        try await assertPanel(menu.panel, "The zero wallet row did not open its API balance") { entries in
            menu.navigation.tab == .api && entries.contains { $0.contains("Prepaid balance") && $0.contains("$0.00") }
        }
    }

    private static func checkStripAppearance(_ view: CapsuleView, slots: [StripLayout.Slot]) throws {
        let bounds = view.bounds
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else { throw Failure("Cannot capture the strip") }
        defer { view.appearance = nil }
        for name in [NSAppearance.Name.aqua, .darkAqua] {
            view.appearance = NSAppearance(named: name)
            view.displayIfNeeded()
            view.cacheDisplay(in: bounds, to: bitmap)
            let x = Int((slots[1].x - 3) * CGFloat(bitmap.pixelsWide) / bounds.width)
            let alpha = bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)?.alphaComponent
            try require(alpha == 0, "The strip painted between its pins in \(name.rawValue)")

            let layers = view.layer?.sublayers ?? []
            let marks = layers.filter { $0.mask != nil }
            let discs = layers.compactMap { $0 as? CAShapeLayer }
            try require(marks.count == slots.count && discs.count == slots.count, "Each measured pin needs a logo and usage disc")
            var expectedMarks = [CGColor]()
            var expectedDisc: CGColor?
            view.effectiveAppearance.performAsCurrentDrawingAppearance {
                expectedMarks = slots.map { $0.reading.id.color.cgColor }
                expectedDisc = NSColor.labelColor.cgColor
            }
            for index in slots.indices {
                let mark = marks[index], disc = discs[index]
                try require(mark.bounds.width >= 20 && mark.backgroundColor == expectedMarks[index],
                            "The menu bar needs a larger provider-colored logo")
                let fill = (disc.sublayers?.first as? CAShapeLayer)?.fillColor
                try require((disc.path?.boundingBoxOfPath.width ?? 0) >= 13 && disc.strokeColor == expectedDisc && fill == disc.strokeColor,
                            "The usage disc needs a larger neutral outline and fill")
            }
        }
    }

    private static func checkPopupMaterial(_ panel: MenuPanel) throws {
        let host = panel.hostedPopup
        panel.updateMaterial(reduceTransparency: false)
        if #available(macOS 26.0, *) {
            let glass = panel.contentView as? NSGlassEffectView
            try require(glass != nil && glass?.contentView === host, "Popup content is outside its native glass")
        } else {
            let effect = panel.contentView as? NSVisualEffectView
            try require(effect?.material == .popover && effect?.blendingMode == .behindWindow,
                        "Popup is missing its native backdrop")
        }
        panel.updateMaterial(reduceTransparency: true)
        let solid = panel.contentView as? NSBox
        try require(solid != nil && solid?.contentView === host && solid?.fillColor.alphaComponent == 1,
                    "Reduce Transparency did not produce an opaque, readable popup")
        panel.updateMaterial(reduceTransparency: NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency)
    }
}
