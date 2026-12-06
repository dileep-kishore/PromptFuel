import CryptoKit
import Foundation

/// Every host in a report is priced against the same local T3 catalog, at the rates in that snapshot.
struct HistoryRates {
    var fetchedAt: Date?
    var readAt: Date?
    var models: [String:[String:Double]] = [:]

    func needsReload(at now: Date) -> Bool { readAt.map { now.timeIntervalSince($0) > 3600 } ?? true }

    static func workModelKey(_ name: String) -> String {
        let digest = SHA256.hash(data: Data(("vertex_ai/" + name).utf8))
        return "sha256:" + digest.map { String(format: "%02x", $0) }.joined()
    }

    static func load(now: Date, file override: URL? = nil) -> Self {
        let file = override ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".t3/userdata/usage-model-rates.json")
        var result = Self(readAt: now)
        guard let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize, size <= 32*1024*1024,
              let data = try? Data(contentsOf: file), let root = (try? JSONSerialization.jsonObject(with: data)) as? [String:Any],
              let fetched = root["fetchedAtMs"] as? Double, fetched.isFinite, fetched > 0,
              let catalog = root["document"] as? [String: Any] else { return result }
        result.fetchedAt = Date(timeIntervalSince1970: fetched/1000)
        var effortVariants: [String: [[String:Double]]] = [:]
        for (model,value) in catalog {
            guard model.hasPrefix("vertex_ai/gemini-") || model.hasPrefix("vertex_ai/claude-") ||
                    model.hasPrefix("claude-") || model.hasPrefix("anthropic/claude-") || model.hasPrefix("openai/") ||
                    model.hasPrefix("gpt-") || model.hasPrefix("codex-") || model.first == "o",
                  let fields = value as? [String:Any] else { continue }
            var rates = [String:Double]()
            for (key,value) in fields where key.contains("cost") && key.contains("token") {
                guard let n = value as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite, n.doubleValue >= 0, n.doubleValue <= 1 else { continue }
                rates[key] = n.doubleValue
            }
            if model.hasPrefix("vertex_ai/") {
                let name = String(model.dropFirst("vertex_ai/".count))
                // The projector drops T3 effort labels. A distinctly priced literal SKU would make that base key ambiguous.
                let base = name.replacingOccurrences(of: #"(?:-(?:extra-low|low|medium|high|tiered|control|thinking|agent|orchestrator|trial|n|r))+\z"#,
                                                     with: "", options: .regularExpression)
                if base != name {
                    let canonical = base == "gemini-3-flash" ? "gemini-3-flash-preview" : base
                    effortVariants[canonical, default: []].append(rates)
                }
                result.models["vertex_ai/" + workModelKey(name)] = rates
                guard UsageEvent.isPublicWorkModel(name) else { continue }
            }
            result.models[model] = rates
        }
        for (name, variants) in effortVariants {
            let key = "vertex_ai/" + workModelKey(name)
            if let baseRates = result.models[key], variants.contains(where: { $0 != baseRates }) {
                result.models.removeValue(forKey: key)
                result.models.removeValue(forKey: "vertex_ai/" + name)
            }
        }
        return result
    }

    func estimate(_ row: UsageEvent) -> Double? {
        if row.tier == "included" { return 0 }
        guard let model = row.model, let tier = row.tier, ["standard","priority"].contains(tier) else { return nil }
        let vendor = row.account == "claude" ? "anthropic/" : "openai/"
        guard let rate = models[model] ?? models[vendor+model] else { return nil }
        let mode = tier == "priority" ? "_priority" : ""
        let thresholds = [128, 200, 272].filter { rate["input_cost_per_token_above_\($0)k_tokens" + mode] != nil }
        return Self.estimate(row.usage, rates: rate, mode: mode, contextThresholds: thresholds)
    }

    func estimateWorkRequest(_ row: UsageEvent) -> Double? {
        guard fetchedAt != nil, !row.hasUnsupportedPricing, let model = row.model,
              let rate = models["vertex_ai/" + model] else { return nil }
        let ending = "k_tokens"
        let thresholds = rate.keys.compactMap { key -> Int? in
            guard key.hasSuffix(ending), let split = key.range(of: "_above_", options: .backwards),
                  ["input_cost_per_token", "output_cost_per_token", "cache_read_input_token_cost",
                   "cache_creation_input_token_cost"].contains(key[..<split.lowerBound]),
                  let limit = Int(key[split.upperBound...].dropLast(ending.count)),
                  (1...Int.max / 1000).contains(limit) else { return nil }
            return limit
        }
        return Self.estimate(row.usage, rates: rate, mode: "", contextThresholds: thresholds)
    }

    private static func estimate(_ u: [Int], rates rate: [String: Double], mode: String,
                                 contextThresholds: [Int]) -> Double? {
        let input = u[0] + u[1] + u[2]
        let large = contextThresholds.filter { input > $0 * 1000 }.max()
        let suffix = (large.map { "_above_\($0)k_tokens" } ?? "") + mode
        let quantities = [("input_cost_per_token",u[0]),("cache_read_input_token_cost",u[1]),
                          ("cache_creation_input_token_cost",u[2]-u[3]),("cache_creation_input_token_cost_above_1hr",u[3]),
                          ("output_cost_per_token",u[4])]
        var sum = 0.0
        for (key,count) in quantities where count > 0 {
            guard let unit = rate[key + suffix] else { return nil }
            sum += unit * Double(count)
        }
        return sum
    }
}
