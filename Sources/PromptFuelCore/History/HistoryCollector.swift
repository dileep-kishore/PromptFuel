import Foundation
#if os(Linux)
import Glibc
#else
import Darwin
#endif

public actor HistoryCollector {
    typealias PageReader = @Sendable (HostID, HistoryHosts, HistorySource, Range<Int64>, Int, String?, Bool, TimeInterval) async throws -> HistoryPage
    private let directory: URL
    private let ratesFile: URL?
    public nonisolated let hosts: HistoryHosts
    private let reader: PageReader
    private let observationDate: (@Sendable () -> Date)?
    private var loaded = false
    private var ledgers: [HostID:HistoryLedger] = [:]
    private var readOnlyDailyHistory: [HostID:HistoryLedger] = [:]
    private var loadErrors: [HostID:String] = [:]
    private var reading = Set<HostID>()
    private var failures: [HostID:Set<HistorySource>] = [:]
    private var rates = HistoryRates()

    public init(directory: URL, hosts: HistoryHosts = .init(), ratesFile: URL? = nil) {
        self.init(directory: directory, hosts: hosts, ratesFile: ratesFile, observationDate: { Date() }, reader: Self.page)
    }

    init(directory: URL, hosts: HistoryHosts, ratesFile: URL?, observationDate: (@Sendable () -> Date)? = nil, reader: @escaping PageReader) {
        self.directory = directory
        self.ratesFile = ratesFile
        self.reader = reader
        self.observationDate = observationDate
        self.hosts = hosts
    }

    private func url(_ host: HostID) -> URL { directory.appendingPathComponent(hosts.ledgerName(for: host)) }

    private func load() {
        guard !loaded else { return }
        loaded = true
        for host in hosts.enabled { load(host) }
    }

    private func load(_ host: HostID) {
        readOnlyDailyHistory[host] = nil
        let file = url(host)
        let name = file.lastPathComponent
        let unreadable = "Cannot read \(name). Check its permissions. History collection for this host is paused."
        var info = stat()
        guard lstat(file.path, &info) == 0 else {
            loadErrors[host] = errno == ENOENT ? nil : unreadable
            return
        }
        let invalid = "Cannot validate \(name). Restore a readable copy to resume history collection for this host."
        guard (info.st_mode & S_IFMT) == S_IFREG, info.st_size <= 128*1024*1024 else {
            loadErrors[host] = invalid
            return
        }
        guard let data = try? QuotaFile.read(file, maximum: Int(info.st_size)) else {
            loadErrors[host] = unreadable
            return
        }
        guard var ledger = try? PropertyListDecoder().decode(HistoryLedger.self, from: data),
              ledger.slices.count <= 90, ledger.slices.values.allSatisfy({ slice in
                  (0..<253_402_300_800_000).contains(slice.day) &&
                  (slice.observed.map { (0...253_402_300_800).contains($0.timeIntervalSince1970) } ?? true)
              }) else { loadErrors[host] = invalid; return }
        guard ledger.version == HistoryLedger.currentVersion else {
            loadErrors[host] = "\(name) uses an unsupported history format. Open it with a compatible build."
            return
        }
        guard ledger.slices.values.allSatisfy({ slice in
                  slice.source != .antigravity && slice.day % HistoryLedger.day == 0 &&
                  slice.rows.allSatisfy { $0.isValid(source: slice.source, range: slice.day..<slice.day+HistoryLedger.day) } &&
                  Set(slice.rows.map(\.id)).count == slice.rows.count && slice.conflicts.isEmpty &&
                  (slice.source != .grok || slice.accountScope != nil && slice.accountScope == ledger.cursorScope?.id)
              }), ledger.cursorScope.map({ scope in
                  HistoryLedger.digest(scope.id) && (scope.providerTime.map { (0...253_402_300_800_000).contains($0) } ?? true)
              }) ?? true,
              (ledger.unresolved ?? [:]).allSatisfy({ id, conflict in
                  HistoryLedger.digest(id) && conflict.days.count <= 30 && conflict.days.allSatisfy {
                      (0..<253_402_300_800_000).contains($0) && $0 % HistoryLedger.day == 0
                  }
              })
        else { loadErrors[host] = invalid; return }
        guard ledger.workAntigravity?.isValid != false, ledger.workPrior.map(WorkWeekRetention.valid) != false else {
            ledger.workAntigravity = nil
            ledger.workPrior = nil
            readOnlyDailyHistory[host] = ledger
            loadErrors[host] = invalid
            return
        }
        loadErrors[host] = nil
        ledgers[host] = ledger
    }

    private func persist(_ ledger: HistoryLedger, host: HostID) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        let data = try encoder.encode(ledger)
        guard data.count <= 128*1024*1024 else { throw HistoryError.budget }
        try data.write(to: url(host), options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url(host).path)
    }

    static func invocation(host: HostID, hosts: HistoryHosts, arguments: [String]) throws -> (URL, [String]) {
        if host == .local {
            return (URL(fileURLWithPath: "/usr/bin/python3"), ["-IB", "-"] + arguments)
        }
        guard let alias = hosts.alias(for: host) else { throw HistoryError.sourceUnavailable }
        let args = ["-T", "-o", "BatchMode=yes", "-o", "StrictHostKeyChecking=yes", "-o", "ForwardAgent=no",
                    "-o", "ClearAllForwardings=yes", "-o", "ForwardX11=no", "-o", "PermitLocalCommand=no",
                    "-o", "UpdateHostKeys=no", "-o", "RequestTTY=no", "-o", "ControlMaster=no", "-o", "ControlPath=none",
                    "-o", "ConnectTimeout=5", "-o", "ServerAliveInterval=5", "-o", "ServerAliveCountMax=2",
                    "--", alias, "/usr/bin/python3", "-IB", "-"]
        return (URL(fileURLWithPath: "/usr/bin/ssh"), args + arguments)
    }

    private static var projectorURL: URL? {
#if os(Linux)
        // SwiftPM's generated accessor can fall back to an unrelated build tree, or trap when a package is incomplete.
        guard let executable = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/self/exe") else { return nil }
        let directory = URL(fileURLWithPath: executable).deletingLastPathComponent()
        for name in ["PromptFuel_PromptFuelCore.bundle", "PromptFuel_PromptFuelCore.resources"] {
            let file = directory.appendingPathComponent(name).appendingPathComponent("history_projector.py")
            if FileManager.default.isReadableFile(atPath: file.path) { return file }
        }
        return nil
#else
        return Bundle.module.url(forResource: "history_projector", withExtension: "py")
#endif
    }

    private static func page(host: HostID, hosts: HistoryHosts, source: HistorySource, range: Range<Int64>,
                             offset: Int, revision: String?, fixture: Bool = false, timeout: TimeInterval = 65) async throws -> HistoryPage {
        guard let scriptURL = projectorURL,
              (0...(source == .antigravity ? 200_000 : 100_000)).contains(offset), revision.map(HistoryLedger.digest) ?? true
        else { throw HistoryError.invalid }
        let script = try Data(contentsOf: scriptURL)
        let budget = max(1, Int((timeout - min(5, timeout / 2)) * 1000))
        let expires = Int64(Date().timeIntervalSince1970 * 1000) + Int64(budget)
        let args = [host.rawValue,source.rawValue,String(range.lowerBound),String(range.upperBound),
                    String(offset),revision ?? "-", String(budget), String(expires)] + (fixture ? ["fixture"] : [])
        let (executable, arguments) = try invocation(host: host, hosts: hosts, arguments: args)
        let result = try await ProcessRunner.run(executable, arguments: arguments, input: script, timeout: timeout, maxOutput: 8*1024*1024)
        guard result.status == 0 else { throw HistoryError.sourceUnavailable }
        let page = try JSONDecoder().decode(HistoryPage.self, from: result.output)
        try page.validate(host: host, source: source, range: range, cursor: offset, revision: revision)
        return page
    }

    /// Runs the same bounded transport with a duplicate synthetic request, without touching user data on a peer.
    public func verifyTransport(host: HostID, now: Date = Date()) async throws -> Int {
        let end = HistoryLedger.end(now)
        let batch = try await Self.page(host: host, hosts: hosts, source: .codex, range: end-HistoryLedger.day..<end,
                                        offset: 0, revision: nil, fixture: true)
        guard batch.finished, batch.complete.count == 1, batch.rows.count == 1 else { throw HistoryError.invalid }
        return batch.rows[0].tokenCount
    }

    public func refresh(host: HostID, now: Date) async throws {
        guard hosts.enabled.contains(host) else { throw HistoryError.sourceUnavailable }
        guard reading.insert(host).inserted else { throw HistoryError.busy }
        defer { reading.remove(host) }
        if loaded && ledgers[host] == nil { load(host) } else { load() }
        if let problem = loadErrors[host] { throw SourceFailure.unavailable(problem) }
        let end = HistoryLedger.end(now)
        var reachedSource = false
        var failed = Set<HistorySource>()
        for source in HistorySource.daily {
            try Task.checkCancellation()
            let clock = ContinuousClock()
            let deadline = clock.now.advanced(by: .seconds(115))
            let range = (ledgers[host] ?? HistoryLedger()).range(source: source, now: now)
            var ranges = [range]
            var calls = 0
            do {
                while let chunk = ranges.popLast() {
                    var pages = [HistoryPage]()
                    var offset = 0
                    repeat {
                        try Task.checkCancellation()
                        calls += 1
                        let remaining = clock.now.duration(to: deadline).components.seconds
                        guard calls <= 40, remaining > 1 else { throw HistoryError.budget }
                        let result = try await reader(host, hosts, source, chunk, offset, pages.first?.revision, false, Double(min(65,remaining)))
                        if result.split {
                            let days = (chunk.upperBound - chunk.lowerBound) / HistoryLedger.day
                            guard days >= 2 else { throw HistoryError.budget }
                            let mid = chunk.lowerBound + (days/2) * HistoryLedger.day
                            // Collect the newest subdivision first so a busy source can still provide recent confirmed days.
                            ranges.append(chunk.lowerBound..<mid); ranges.append(mid..<chunk.upperBound)
                            break
                        }
                        guard result.available else { throw HistoryError.sourceUnavailable }
                        pages.append(result)
                        offset = result.next ?? 0
                    } while offset > 0
                    guard !pages.isEmpty else { continue }
                    var ledger = ledgers[host] ?? HistoryLedger()
                    try ledger.commit(pages, observed: now)
                    ledger.trim(at: end)
                    try persist(ledger, host: host)
                    ledgers[host] = ledger
                    reachedSource = true
                }
                if range.upperBound-range.lowerBound == 30*HistoryLedger.day, var ledger = ledgers[host] {
                    var dates = ledger.backfills ?? [:]
                    dates[source.rawValue] = now
                    ledger.backfills = dates
                    try persist(ledger, host: host)
                    ledgers[host] = ledger
                }
            } catch is CancellationError { throw CancellationError() }
            catch {
                failed.insert(source)
                // Independent sources can still succeed when an adapter or SSH host returns a faulty response.
            }
        }
        failures[host] = failed
        let clock = ContinuousClock()
        let reachedWork = try await refreshWorkWeek(host: host, now: observationDate?() ?? now, deadline: clock.now.advanced(by: .seconds(30)))
        if !reachedSource && !reachedWork { throw HistoryError.sourceUnavailable }
    }

    private func refreshWorkWeek(host: HostID, now: Date, deadline: ContinuousClock.Instant, retryRollover: Bool = true) async throws -> Bool {
        let range = WorkAntigravityWeek.range(containing: now)
        var ledger = ledgers[host] ?? HistoryLedger()
        var slice = WorkWeekSlice(start: range.lowerBound)
        var rejectedScope = false
        var failureNote = "Work request cache unavailable."
        do {
            let clock = ContinuousClock()
            var pages = [HistoryPage]()
            var cursor = 0
            repeat {
                try Task.checkCancellation()
                let remaining = clock.now.duration(to: deadline).components.seconds
                guard remaining > 1, pages.count < 40, cursor <= 200_000 else { throw HistoryError.budget }
                let page = try await reader(host, hosts, .antigravity, range, cursor, pages.first?.revision, false, Double(remaining))
                try page.validate(host: host, source: .antigravity, range: range, cursor: cursor, revision: pages.first?.revision)
                if pages.isEmpty {
                    if ledger.handleWorkScope(page, range: range) {
                        rejectedScope = true
                        break
                    }
                    if let existing = ledger.workAntigravity, existing.accountScope == page.accountScope {
                        if existing.start == range.lowerBound { slice = existing }
                        // Its verified requests, interruptions and watermark still apply to the overlapping reset week.
                        else if WorkAntigravityWeek.isLegacy(existing.start), range.contains(existing.start) {
                            slice = existing.rebased(to: range)
                        }
                    }
                    slice.accountScope = page.accountScope
                }
                guard page.available else {
                    if page.notes.contains("absent") { failureNote = "No work request cache on this host." }
                    else if page.notes.contains("unowned") { failureNote = "No verified work profile or sessions on this host." }
                    throw HistoryError.sourceUnavailable
                }
                pages.append(page)
                cursor = page.next ?? 0
            } while cursor > 0
            if !rejectedScope {
                let checked = observationDate?() ?? now
                let resumed = ledger.workAccessSuspended == true ? Int64(checked.timeIntervalSince1970 * 1000) : nil
                let trustedSince = [ledger.workTrustedSince, resumed].compactMap { $0 }.max()
                try slice.accept(pages, host: host, range: range, now: checked, trustedSince: trustedSince)
                if slice.available { ledger.workTrustedSince = trustedSince }
            }
        } catch is CancellationError { throw CancellationError() }
        catch {
            if let existing = ledger.workAntigravity, existing.start == range.lowerBound { slice = existing }
            slice.available = false
            slice.note = failureNote
        }
        if rejectedScope {
            ledgers[host] = ledger
            try persist(ledger, host: host)
            return false
        }
        let finished = observationDate?() ?? now
        if retryRollover, !range.contains(Int64(finished.timeIntervalSince1970 * 1000)) {
            return try await refreshWorkWeek(host: host, now: finished, deadline: deadline, retryRollover: false)
        }
        // A Friday-start slice from before the Thursday reset can start inside the current week; it is still the older one.
        if let existing = ledger.workAntigravity, existing.start != slice.start,
           existing.start > slice.start && !(WorkAntigravityWeek.isLegacy(existing.start) && range.contains(existing.start)) || !slice.available ||
               (slice.observedAt ?? .distantPast) < HistoryLedger.date(slice.start) {
            // Sleep or a clock correction can briefly request a week for which the host has no fresh source.
            ledger.workFailedWeek = slice.start
            if existing.start < slice.start, slice.available, slice.accountScope != nil {
                ledger.workAccessSuspended = nil
            }
        } else {
            if slice.available {
                try WorkWeekRetention.archive(in: &ledger, range: range, now: finished)
                if slice.accountScope != nil { ledger.workAccessSuspended = nil }
            }
            ledger.workFailedWeek = nil
            ledger.workAntigravity = slice
        }
        try persist(ledger, host: host)
        ledgers[host] = ledger
        return slice.available
    }

    public func workAntigravityWeek(now: Date) -> WorkAntigravityWeek? {
        load()
        return WorkAntigravityWeek.report(ledgers, hosts: hosts.enabled, now: now, rates: catalog(at: now))
    }

    public func cachedWorkWeekForDisplay(now: Date, offlineFallback: WorkAntigravityWeek? = nil) -> WorkAntigravityWeek? {
        load()
        let range = WorkAntigravityWeek.range(containing: now)
        // A clock adjustment can put a previously accepted host reading ahead of the display clock.
        let times = ledgers.values.compactMap(\.workAntigravity).filter { $0.start == range.lowerBound }
            .flatMap { [$0.checkedAt, $0.observedAt].compactMap { $0 } }
            .filter { $0 < HistoryLedger.date(range.upperBound) }
        if let week = WorkAntigravityWeek.report(ledgers, hosts: hosts.enabled, now: max(now, times.max() ?? now), rates: catalog(at: now)) { return week }
        guard let offlineFallback, offlineFallback.start == HistoryLedger.date(range.lowerBound),
              offlineFallback.end == HistoryLedger.date(range.upperBound), loadErrors.isEmpty,
              !ledgers.values.contains(where: {
                  $0.workAntigravity != nil || $0.workFailedWeek != nil || $0.workAccessSuspended == true ||
                      $0.workProjectScope != nil || $0.workTrustedSince != nil || $0.workPrior?.isEmpty == false
              }) else { return nil }
        return offlineFallback
    }

    private func catalog(at now: Date) -> HistoryRates {
        if rates.needsReload(at: now) {
            rates = HistoryRates.load(now: now, file: ratesFile)
        }
        return rates
    }

    public func reports(now: Date, offlineFallback: [HistoryReport] = []) -> [HistoryReport] {
        load()
        let rates = catalog(at: now)
        let daily = ledgers.merging(readOnlyDailyHistory) { verified, _ in verified }
        let selected: [HostID?] = [nil] + hosts.enabled.map(Optional.some)
        return [7,30].flatMap { days in selected.map { host in
            var report = HistoryReportBuilder.report(daily, hosts: hosts.enabled, failures: failures, rates: rates, host: host, days: days, now: now)
            if ledgers.isEmpty, loadErrors.isEmpty, let saved = offlineFallback.first(where: {
                $0.host == host && $0.days == days && $0.start == report.start && $0.end == report.end
            }) { return saved }
            for index in report.coverage.indices {
                if let problem = loadErrors[report.coverage[index].host] { report.coverage[index].note = problem }
            }
            return report
        }}
    }

    public func lastSuccess(host: HostID) -> Date? {
        load()
        guard let ledger = ledgers[host] else { return nil }
        let weekly = ledger.workAccessSuspended == true ? nil : ledger.workAntigravity?.observedAt
        return [ledger.slices.values.compactMap(\.observed).max(), weekly].compactMap { $0 }.max()
    }
}
