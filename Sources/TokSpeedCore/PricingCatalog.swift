import Foundation

enum CurrencyCode: String, Equatable, Codable, CaseIterable {
    case usd = "USD"
    case cny = "CNY"

    var symbol: String {
        switch self {
        case .usd: return "$"
        case .cny: return "¥"
        }
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = try container.decode(String.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard let code = CurrencyCode(rawValue: raw) else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Unsupported currency code: \(raw)"
            )
        }
        self = code
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(rawValue)
    }
}

/// API reference pricing in USD per 1,000,000 tokens.
struct ModelPricing: Equatable, Codable {
    let inputPerMillion: Double
    let cacheReadPerMillion: Double?
    let cacheWritePerMillion: Double?
    let outputPerMillion: Double
    let reasoningPerMillion: Double?

    init(
        inputPerMillion: Double,
        cacheReadPerMillion: Double? = nil,
        cacheWritePerMillion: Double? = nil,
        outputPerMillion: Double,
        reasoningPerMillion: Double? = nil
    ) {
        self.inputPerMillion = inputPerMillion
        self.cacheReadPerMillion = cacheReadPerMillion
        self.cacheWritePerMillion = cacheWritePerMillion
        self.outputPerMillion = outputPerMillion
        self.reasoningPerMillion = reasoningPerMillion
    }

    var isValid: Bool {
        guard inputPerMillion.isFinite, inputPerMillion >= 0,
              outputPerMillion.isFinite, outputPerMillion >= 0 else {
            return false
        }
        if let cacheReadPerMillion, (!cacheReadPerMillion.isFinite || cacheReadPerMillion < 0) {
            return false
        }
        if let cacheWritePerMillion, (!cacheWritePerMillion.isFinite || cacheWritePerMillion < 0) {
            return false
        }
        if let reasoningPerMillion, (!reasoningPerMillion.isFinite || reasoningPerMillion < 0) {
            return false
        }
        return true
    }

    private enum CodingKeys: String, CodingKey {
        case inputPerMillion
        case input
        case cacheReadPerMillion
        case cacheRead
        case cacheWritePerMillion
        case cacheWrite
        case outputPerMillion
        case output
        case reasoningPerMillion
        case reasoning
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        let decodedInput = try container.decodeIfPresent(Double.self, forKey: .inputPerMillion)
            ?? container.decodeIfPresent(Double.self, forKey: .input)
        guard let input = decodedInput else {
            throw DecodingError.keyNotFound(
                CodingKeys.inputPerMillion,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing input / inputPerMillion"
                )
            )
        }

        let decodedOutput = try container.decodeIfPresent(Double.self, forKey: .outputPerMillion)
            ?? container.decodeIfPresent(Double.self, forKey: .output)
        guard let output = decodedOutput else {
            throw DecodingError.keyNotFound(
                CodingKeys.outputPerMillion,
                DecodingError.Context(
                    codingPath: decoder.codingPath,
                    debugDescription: "Missing output / outputPerMillion"
                )
            )
        }

        let cacheRead = try container.decodeIfPresent(Double.self, forKey: .cacheReadPerMillion)
            ?? container.decodeIfPresent(Double.self, forKey: .cacheRead)
        let cacheWrite = try container.decodeIfPresent(Double.self, forKey: .cacheWritePerMillion)
            ?? container.decodeIfPresent(Double.self, forKey: .cacheWrite)
        let reasoning = try container.decodeIfPresent(Double.self, forKey: .reasoningPerMillion)
            ?? container.decodeIfPresent(Double.self, forKey: .reasoning)

        self.init(
            inputPerMillion: input,
            cacheReadPerMillion: cacheRead,
            cacheWritePerMillion: cacheWrite,
            outputPerMillion: output,
            reasoningPerMillion: reasoning
        )
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(inputPerMillion, forKey: .inputPerMillion)
        try container.encodeIfPresent(cacheReadPerMillion, forKey: .cacheReadPerMillion)
        try container.encodeIfPresent(cacheWritePerMillion, forKey: .cacheWritePerMillion)
        try container.encode(outputPerMillion, forKey: .outputPerMillion)
        try container.encodeIfPresent(reasoningPerMillion, forKey: .reasoningPerMillion)
    }
}

struct PricingConfigFile: Equatable, Codable {
    let currency: CurrencyCode?
    let rates: [String: Double]
    let models: [String: ModelPricing]

    init(
        currency: CurrencyCode? = nil,
        rates: [String: Double] = [:],
        models: [String: ModelPricing] = [:]
    ) {
        self.currency = currency
        self.rates = rates
        self.models = models
    }

    private enum CodingKeys: String, CodingKey {
        case currency
        case rates
        case models
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.currency = try container.decodeIfPresent(CurrencyCode.self, forKey: .currency)
        self.rates = try container.decodeIfPresent([String: Double].self, forKey: .rates) ?? [:]
        self.models = try container.decodeIfPresent([String: ModelPricing].self, forKey: .models) ?? [:]
    }
}

struct CostEstimateSummary: Equatable {
    static let empty = CostEstimateSummary(
        estimatedUSD: nil,
        pricedCount: 0,
        unpricedCount: 0,
        pricedTokens: 0,
        unpricedTokens: 0
    )

    /// Always nil when `pricedCount == 0` so unpriced usage is never disguised as $0.
    let estimatedUSD: Double?
    let pricedCount: Int
    let unpricedCount: Int
    let pricedTokens: Int64
    let unpricedTokens: Int64

    var totalCount: Int { pricedCount + unpricedCount }
    var totalTokens: Int64 { clampedAdd(pricedTokens, unpricedTokens) }

    /// Share of unpriced usage in [0, 1], measured by accounted tokens when available
    /// and falling back to record count when token totals are zero.
    var unpricedShare: Double {
        let tokens = totalTokens
        if tokens > 0 {
            return min(1.0, max(0.0, Double(unpricedTokens) / Double(tokens)))
        }
        let count = totalCount
        if count > 0 {
            return min(1.0, max(0.0, Double(unpricedCount) / Double(count)))
        }
        return 0.0
    }

    func convertedCost(using catalog: PricingCatalog) -> Double? {
        guard let estimatedUSD, estimatedUSD.isFinite, estimatedUSD >= 0 else { return nil }
        let converted = estimatedUSD * catalog.exchangeRate
        return converted.isFinite ? converted : nil
    }

    func formatted(
        using catalog: PricingCatalog,
        locale: Locale = Locale(identifier: L10n.language)
    ) -> String? {
        guard let estimatedUSD else { return nil }
        return catalog.formatUSD(estimatedUSD, locale: locale)
    }
}

/// Offline API-equivalent pricing catalog with optional user overrides from
/// `~/Library/Application Support/TokSpeed/pricing.json`.
struct PricingCatalog: Equatable {
    static let builtinCatalogVersion = "2026-04"
    static let defaultCNYRate: Double = 7.2

    let currency: CurrencyCode
    let exchangeRate: Double
    let rates: [CurrencyCode: Double]
    let configLoadError: String?
    let customModelCount: Int
    let configPath: String

    private let customByRawLower: [String: ModelPricing]
    private let customByNormalized: [String: ModelPricing]
    private let customRawSortedKeys: [String]
    private let customNormalizedSortedKeys: [String]

    static func defaultConfigPath(home: String = NSHomeDirectory()) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/TokSpeed/pricing.json")
    }

    static func load(configPath: String? = nil) -> PricingCatalog {
        let resolvedPath = configPath ?? defaultConfigPath()
        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: resolvedPath) else {
            return PricingCatalog(
                config: PricingConfigFile(),
                configPath: resolvedPath,
                configLoadError: nil
            )
        }

        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: resolvedPath, isDirectory: &isDirectory),
              !isDirectory.boolValue else {
            return PricingCatalog(
                config: PricingConfigFile(),
                configPath: resolvedPath,
                configLoadError: "Pricing config path is a directory"
            )
        }

        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: resolvedPath))
        } catch {
            return PricingCatalog(
                config: PricingConfigFile(),
                configPath: resolvedPath,
                configLoadError: "Failed to read pricing config: \(error.localizedDescription)"
            )
        }

        let jsonObject: Any
        do {
            jsonObject = try JSONSerialization.jsonObject(with: data, options: [])
        } catch {
            return PricingCatalog(
                config: PricingConfigFile(),
                configPath: resolvedPath,
                configLoadError: "Invalid JSON in pricing config: \(error.localizedDescription)"
            )
        }

        guard let root = jsonObject as? [String: Any] else {
            return PricingCatalog(
                config: PricingConfigFile(),
                configPath: resolvedPath,
                configLoadError: "Pricing config root must be a JSON object"
            )
        }

        var errors: [String] = []

        var parsedCurrency: CurrencyCode?
        if let rawCurrency = root["currency"], !(rawCurrency is NSNull) {
            if let text = rawCurrency as? String {
                let upper = text.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if let code = CurrencyCode(rawValue: upper) {
                    parsedCurrency = code
                } else {
                    errors.append("Unsupported currency '\(text)'")
                }
            } else {
                errors.append("Invalid currency field type")
            }
        }

        var parsedRates: [String: Double] = [:]
        if let rawRates = root["rates"], !(rawRates is NSNull) {
            if let dict = rawRates as? [String: Any] {
                for key in dict.keys.sorted() {
                    let normalizedKey = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                    guard !normalizedKey.isEmpty else { continue }
                    if let value = Self.strictDouble(dict[key]), value.isFinite, value > 0 {
                        parsedRates[normalizedKey] = value
                    } else {
                        errors.append("Invalid exchange rate for '\(key)'")
                    }
                }
            } else {
                errors.append("Invalid rates field type")
            }
        }

        var parsedModels: [String: ModelPricing] = [:]
        if let rawModels = root["models"], !(rawModels is NSNull) {
            if let dict = rawModels as? [String: Any] {
                for key in dict.keys.sorted() {
                    let trimmedKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedKey.isEmpty, !Self.isPlaceholderModel(trimmedKey.lowercased()) else {
                        errors.append("Ignored invalid model key '\(key)'")
                        continue
                    }
                    guard let entry = dict[key] as? [String: Any],
                          let pricing = Self.parseModelPricing(entry),
                          pricing.isValid else {
                        errors.append("Ignored invalid pricing entry for '\(key)'")
                        continue
                    }
                    parsedModels[trimmedKey] = pricing
                }
            } else {
                errors.append("Invalid models field type")
            }
        }

        let config = PricingConfigFile(
            currency: parsedCurrency,
            rates: parsedRates,
            models: parsedModels
        )
        return PricingCatalog(
            config: config,
            configPath: resolvedPath,
            configLoadError: errors.isEmpty ? nil : errors.joined(separator: "; ")
        )
    }

    init(
        config: PricingConfigFile = PricingConfigFile(),
        configPath: String = PricingCatalog.defaultConfigPath(),
        configLoadError: String? = nil
    ) {
        let resolvedCurrency = config.currency ?? .usd
        self.currency = resolvedCurrency

        var resolvedRates: [CurrencyCode: Double] = [
            .usd: 1.0,
            .cny: Self.defaultCNYRate
        ]
        for (key, value) in config.rates {
            let upper = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard let code = CurrencyCode(rawValue: upper), value.isFinite, value > 0 else { continue }
            if code == .usd {
                resolvedRates[.usd] = 1.0
            } else {
                resolvedRates[code] = value
            }
        }
        self.rates = resolvedRates
        self.exchangeRate = resolvedRates[resolvedCurrency]
            ?? (resolvedCurrency == .usd ? 1.0 : Self.defaultCNYRate)

        var byRaw: [String: ModelPricing] = [:]
        var byNormalized: [String: ModelPricing] = [:]
        var normalizedFromCanonicalKey = Set<String>()
        for key in config.models.keys.sorted() {
            guard let pricing = config.models[key], pricing.isValid else { continue }
            let rawLower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard !rawLower.isEmpty, !Self.isPlaceholderModel(rawLower) else { continue }
            byRaw[rawLower] = pricing
            let normalized = Self.normalizeModelName(rawLower)
            if !normalized.isEmpty, !Self.isPlaceholderModel(normalized) {
                let isCanonical = (rawLower == normalized)
                if isCanonical || !normalizedFromCanonicalKey.contains(normalized) {
                    byNormalized[normalized] = pricing
                    if isCanonical {
                        normalizedFromCanonicalKey.insert(normalized)
                    }
                }
            }
        }

        self.customByRawLower = byRaw
        self.customByNormalized = byNormalized
        self.customRawSortedKeys = Self.sortedKeysByDescendingLength(byRaw.keys)
        self.customNormalizedSortedKeys = Self.sortedKeysByDescendingLength(byNormalized.keys)
        self.customModelCount = byRaw.count
        self.configPath = configPath
        self.configLoadError = configLoadError
    }

    func exchangeRate(for targetCurrency: CurrencyCode) -> Double {
        switch targetCurrency {
        case .usd:
            return 1.0
        case .cny:
            if let rate = rates[.cny], rate.isFinite, rate > 0 {
                return rate
            }
            return Self.defaultCNYRate
        }
    }

    // MARK: - Normalization & Lookup

    static func normalizeModelName(_ raw: String) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !name.isEmpty else { return "" }

        // 1. Iteratively strip provider / router prefixes.
        var strippedPrefix = true
        while strippedPrefix {
            strippedPrefix = false
            for prefix in providerPrefixes {
                if name.hasPrefix(prefix) {
                    name.removeFirst(prefix.count)
                    strippedPrefix = true
                    break
                }
            }
        }

        // 2. Iteratively strip date / revision / latest suffixes.
        var strippedSuffix = true
        while strippedSuffix {
            strippedSuffix = false
            if name.hasSuffix("-latest") {
                name.removeLast("-latest".count)
                strippedSuffix = true
                continue
            }
            if name.hasSuffix("@latest") {
                name.removeLast("@latest".count)
                strippedSuffix = true
                continue
            }
            if let updated = stripRegexSuffix(name, regex: bedrockRevisionWithColonRegex) {
                name = updated
                strippedSuffix = true
                continue
            }
            if let updated = stripRegexSuffix(name, regex: dashedISODateSuffixRegex) {
                name = updated
                strippedSuffix = true
                continue
            }
            if let updated = stripRegexSuffix(name, regex: compactDateSuffixRegex) {
                name = updated
                strippedSuffix = true
                continue
            }
            if let updated = stripRegexSuffix(name, regex: atDateSuffixRegex) {
                name = updated
                strippedSuffix = true
                continue
            }
            // Strip bare `-vN` only when the stem already carries a version digit
            // (e.g. `claude-3-5-sonnet-v2` -> `claude-3-5-sonnet`), so model names
            // whose only version tag is `-vN` (such as `deepseek-v3`) stay intact.
            if let updated = stripRegexSuffix(name, regex: bareVersionSuffixRegex),
               updated.unicodeScalars.contains(where: { CharacterSet.decimalDigits.contains($0) }) {
                name = updated
                strippedSuffix = true
                continue
            }
        }

        // 3. Canonicalize common dotted / reordered Claude naming variants.
        name = canonicalizeClaudeName(name)
        return name
    }

    func pricing(for model: String, source: SourceMode? = nil) -> ModelPricing? {
        let rawLower = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !Self.isPlaceholderModel(rawLower) else { return nil }

        let normalized = Self.normalizeModelName(rawLower)
        guard !Self.isPlaceholderModel(normalized) else { return nil }

        // 2. Honest exclusion guard: local LM Studio weights, quantized local builds,
        // and :free routes never inherit custom normalized/prefix cloud overrides or the
        // built-in cloud API catalog.
        let excluded = (source == .lmstudio)
            || Self.isExcludedFromBuiltinPricing(rawLower: rawLower, normalized: normalized)

        if excluded {
            if source == .lmstudio {
                if let scopedExact = customByRawLower["lmstudio:\(rawLower)"] {
                    return scopedExact
                }
                if Self.builtinModels[normalized] != nil {
                    return nil
                }
            }
            return customByRawLower[rawLower]
        }

        // 3. User custom overrides (`pricing.json`) for cloud models:
        // exact (raw -> normalized) then boundary prefix.
        if let exactRaw = customByRawLower[rawLower] {
            return exactRaw
        }
        if let exactNormalized = customByNormalized[normalized] {
            return exactNormalized
        }
        for key in customRawSortedKeys where Self.matchesBoundaryPrefix(rawLower, prefix: key) {
            return customByRawLower[key]
        }
        for key in customNormalizedSortedKeys where Self.matchesBoundaryPrefix(normalized, prefix: key) {
            return customByNormalized[key]
        }

        // 4. Built-in cloud API catalog: exact match then safe boundary prefix (longest key first).
        if let exactBuiltin = Self.builtinModels[normalized] {
            return exactBuiltin
        }
        for key in Self.builtinSortedKeys where Self.matchesBuiltinBoundaryPrefix(normalized, prefix: key) {
            return Self.builtinModels[key]
        }
        return nil
    }

    // MARK: - Cost Estimation & Summarization

    /// Splits a `UsageBucket` into non-overlapping billable token components strictly
    /// honoring `SourceRegistry`'s `cacheAccounting` and `reasoningAccounting`.
    static func billableComponents(for bucket: UsageBucket) -> (
        uncachedInput: Int64,
        cachedInput: Int64,
        visibleOutput: Int64,
        reasoning: Int64
    ) {
        let descriptor = SourceRegistry.descriptor(for: bucket.source)
        let cacheAccounting = descriptor?.cacheAccounting ?? .includedInInput
        let reasoningAccounting = descriptor?.reasoningAccounting ?? .includedInOutput

        let rawInput = bucket.inputReported ? max(0, bucket.input) : 0
        let rawCached = max(0, bucket.cachedInput ?? 0)
        let uncachedInput: Int64
        let cachedInput: Int64
        if !bucket.inputReported {
            uncachedInput = 0
            cachedInput = rawCached
        } else {
            switch cacheAccounting {
            case .separateFromInput:
                uncachedInput = rawInput
                cachedInput = rawCached
            case .includedInInput:
                if rawCached > rawInput {
                    // Consistent with HistoryStore.cacheDenominatorExprSQL defensive rule.
                    uncachedInput = rawInput
                    cachedInput = rawCached
                } else {
                    uncachedInput = rawInput - rawCached
                    cachedInput = rawCached
                }
            }
        }

        let rawOutput = max(0, bucket.output)
        let rawReasoning = max(0, bucket.reasoning)
        let visibleOutput: Int64
        let reasoning: Int64
        switch reasoningAccounting {
        case .separateFromOutput:
            visibleOutput = rawOutput
            reasoning = rawReasoning
        case .includedInOutput:
            if rawReasoning > rawOutput {
                // Consistent with HistoryStore.reasoningDenominatorExprSQL defensive rule.
                visibleOutput = rawOutput
                reasoning = rawReasoning
            } else {
                visibleOutput = rawOutput - rawReasoning
                reasoning = rawReasoning
            }
        }

        return (uncachedInput, cachedInput, visibleOutput, reasoning)
    }

    func estimateUSD(for bucket: UsageBucket) -> Double? {
        let components = Self.billableComponents(for: bucket)
        return estimateUSD(
            source: bucket.source,
            model: bucket.model,
            uncachedInput: components.uncachedInput,
            cachedInput: components.cachedInput,
            visibleOutput: components.visibleOutput,
            reasoning: components.reasoning
        )
    }

    func estimateUSD(
        source: SourceMode,
        model: String,
        uncachedInput: Int64,
        cachedInput: Int64,
        visibleOutput: Int64,
        reasoning: Int64
    ) -> Double? {
        guard let pricing = pricing(for: model, source: source), pricing.isValid else {
            return nil
        }
        let uIn = max(0, uncachedInput)
        let cIn = max(0, cachedInput)
        let vOut = max(0, visibleOutput)
        let reas = max(0, reasoning)

        let cacheReadPrice = pricing.cacheReadPerMillion ?? pricing.inputPerMillion
        let reasoningPrice = pricing.reasoningPerMillion ?? pricing.outputPerMillion

        let total = (
            Double(uIn) * pricing.inputPerMillion
                + Double(cIn) * cacheReadPrice
                + Double(vOut) * pricing.outputPerMillion
                + Double(reas) * reasoningPrice
        ) / 1_000_000.0
        guard total.isFinite, total >= 0 else { return nil }
        return total
    }

    func summarize(buckets: [UsageBucket]) -> CostEstimateSummary {
        guard !buckets.isEmpty else { return .empty }
        var totalUSD = 0.0
        var pricedCount = 0
        var unpricedCount = 0
        var pricedTokens: Int64 = 0
        var unpricedTokens: Int64 = 0

        for bucket in buckets {
            let components = Self.billableComponents(for: bucket)
            let tokens = clampedAdd(
                clampedAdd(components.uncachedInput, components.cachedInput),
                clampedAdd(components.visibleOutput, components.reasoning)
            )
            if let usd = estimateUSD(
                source: bucket.source,
                model: bucket.model,
                uncachedInput: components.uncachedInput,
                cachedInput: components.cachedInput,
                visibleOutput: components.visibleOutput,
                reasoning: components.reasoning
            ) {
                totalUSD += usd
                pricedCount += 1
                pricedTokens = clampedAdd(pricedTokens, tokens)
            } else {
                unpricedCount += 1
                unpricedTokens = clampedAdd(unpricedTokens, tokens)
            }
        }

        return CostEstimateSummary(
            estimatedUSD: pricedCount > 0 ? totalUSD : nil,
            pricedCount: pricedCount,
            unpricedCount: unpricedCount,
            pricedTokens: pricedTokens,
            unpricedTokens: unpricedTokens
        )
    }

    func summarize(costGroups: [UsageCostGroup]) -> CostEstimateSummary {
        guard !costGroups.isEmpty else { return .empty }
        var totalUSD = 0.0
        var pricedCount = 0
        var unpricedCount = 0
        var pricedTokens: Int64 = 0
        var unpricedTokens: Int64 = 0

        for group in costGroups {
            let groupCount = max(0, group.count)
            let groupTokens = clampedAdd(
                clampedAdd(max(0, group.uncachedInput), max(0, group.cachedInput)),
                clampedAdd(max(0, group.visibleOutput), max(0, group.reasoning))
            )
            if let usd = estimateUSD(
                source: group.source,
                model: group.model,
                uncachedInput: group.uncachedInput,
                cachedInput: group.cachedInput,
                visibleOutput: group.visibleOutput,
                reasoning: group.reasoning
            ) {
                totalUSD += usd
                pricedCount += groupCount
                pricedTokens = clampedAdd(pricedTokens, groupTokens)
            } else {
                unpricedCount += groupCount
                unpricedTokens = clampedAdd(unpricedTokens, groupTokens)
            }
        }

        return CostEstimateSummary(
            estimatedUSD: (pricedCount > 0 && totalUSD.isFinite) ? totalUSD : nil,
            pricedCount: pricedCount,
            unpricedCount: unpricedCount,
            pricedTokens: pricedTokens,
            unpricedTokens: unpricedTokens
        )
    }

    func summarizeByGroup(costGroups: [UsageCostGroup]) -> [String: CostEstimateSummary] {
        guard !costGroups.isEmpty else { return [:] }
        let grouped = Dictionary(grouping: costGroups, by: \.groupKey)
        return grouped.mapValues { summarize(costGroups: $0) }
    }

    // MARK: - Formatting

    func formatUSD(_ usd: Double, locale: Locale = Locale(identifier: L10n.language)) -> String {
        guard usd.isFinite, usd >= 0 else { return "—" }
        let amount = usd * exchangeRate
        guard amount.isFinite, amount >= 0 else { return "—" }
        let symbol = currency.symbol
        if amount == 0 {
            return symbol + Self.formatDecimal(0.0, locale: locale)
        }
        if amount < 0.01 {
            return "<" + symbol + Self.formatDecimal(0.01, locale: locale)
        }
        return symbol + Self.formatDecimal(amount, locale: locale)
    }

    // MARK: - Built-in Offline Reference Catalog (USD / 1M tokens)

    static let builtinModels: [String: ModelPricing] = [
        // Anthropic
        "claude-opus-4-6": ModelPricing(inputPerMillion: 5.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 6.25, outputPerMillion: 25.0),
        "claude-opus-4-5": ModelPricing(inputPerMillion: 5.0, cacheReadPerMillion: 0.5, cacheWritePerMillion: 6.25, outputPerMillion: 25.0),
        "claude-opus-4-1": ModelPricing(inputPerMillion: 15.0, cacheReadPerMillion: 1.5, cacheWritePerMillion: 18.75, outputPerMillion: 75.0),
        "claude-opus-4": ModelPricing(inputPerMillion: 15.0, cacheReadPerMillion: 1.5, cacheWritePerMillion: 18.75, outputPerMillion: 75.0),
        "claude-sonnet-4-6": ModelPricing(inputPerMillion: 3.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75, outputPerMillion: 15.0),
        "claude-sonnet-4-5": ModelPricing(inputPerMillion: 3.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75, outputPerMillion: 15.0),
        "claude-sonnet-4": ModelPricing(inputPerMillion: 3.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75, outputPerMillion: 15.0),
        "claude-haiku-4-5": ModelPricing(inputPerMillion: 1.0, cacheReadPerMillion: 0.1, cacheWritePerMillion: 1.25, outputPerMillion: 5.0),
        "claude-haiku-4": ModelPricing(inputPerMillion: 1.0, cacheReadPerMillion: 0.1, cacheWritePerMillion: 1.25, outputPerMillion: 5.0),
        "claude-3-7-sonnet": ModelPricing(inputPerMillion: 3.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75, outputPerMillion: 15.0),
        "claude-3-5-sonnet": ModelPricing(inputPerMillion: 3.0, cacheReadPerMillion: 0.3, cacheWritePerMillion: 3.75, outputPerMillion: 15.0),
        "claude-3-5-haiku": ModelPricing(inputPerMillion: 0.8, cacheReadPerMillion: 0.08, cacheWritePerMillion: 1.0, outputPerMillion: 4.0),
        "claude-3-opus": ModelPricing(inputPerMillion: 15.0, cacheReadPerMillion: 1.5, cacheWritePerMillion: 18.75, outputPerMillion: 75.0),
        "claude-3-haiku": ModelPricing(inputPerMillion: 0.25, cacheReadPerMillion: 0.03, cacheWritePerMillion: 0.3, outputPerMillion: 1.25),

        // OpenAI
        "gpt-5.4": ModelPricing(inputPerMillion: 2.5, cacheReadPerMillion: 0.25, outputPerMillion: 15.0),
        "gpt-5.3-codex": ModelPricing(inputPerMillion: 1.75, cacheReadPerMillion: 0.175, outputPerMillion: 14.0),
        "gpt-5.2-codex": ModelPricing(inputPerMillion: 1.75, cacheReadPerMillion: 0.175, outputPerMillion: 14.0),
        "gpt-5.2": ModelPricing(inputPerMillion: 1.75, cacheReadPerMillion: 0.175, outputPerMillion: 14.0),
        "gpt-5.1-codex": ModelPricing(inputPerMillion: 1.25, cacheReadPerMillion: 0.125, outputPerMillion: 10.0),
        "gpt-5.1-codex-mini": ModelPricing(inputPerMillion: 0.25, cacheReadPerMillion: 0.025, outputPerMillion: 2.0),
        "gpt-5.1": ModelPricing(inputPerMillion: 1.25, cacheReadPerMillion: 0.125, outputPerMillion: 10.0),
        "gpt-5-codex": ModelPricing(inputPerMillion: 1.25, cacheReadPerMillion: 0.125, outputPerMillion: 10.0),
        "gpt-5-pro": ModelPricing(inputPerMillion: 15.0, cacheReadPerMillion: nil, outputPerMillion: 120.0),
        "gpt-5-mini": ModelPricing(inputPerMillion: 0.25, cacheReadPerMillion: 0.025, outputPerMillion: 2.0),
        "gpt-5-nano": ModelPricing(inputPerMillion: 0.05, cacheReadPerMillion: 0.005, outputPerMillion: 0.4),
        "gpt-5": ModelPricing(inputPerMillion: 1.25, cacheReadPerMillion: 0.125, outputPerMillion: 10.0),
        "gpt-4.1": ModelPricing(inputPerMillion: 2.0, cacheReadPerMillion: 0.5, outputPerMillion: 8.0),
        "gpt-4.1-mini": ModelPricing(inputPerMillion: 0.4, cacheReadPerMillion: 0.1, outputPerMillion: 1.6),
        "gpt-4.1-nano": ModelPricing(inputPerMillion: 0.1, cacheReadPerMillion: 0.025, outputPerMillion: 0.4),
        "gpt-4o": ModelPricing(inputPerMillion: 2.5, cacheReadPerMillion: 1.25, outputPerMillion: 10.0),
        "gpt-4o-mini": ModelPricing(inputPerMillion: 0.15, cacheReadPerMillion: 0.075, outputPerMillion: 0.6),
        "o1": ModelPricing(inputPerMillion: 15.0, cacheReadPerMillion: 7.5, outputPerMillion: 60.0),
        "o1-mini": ModelPricing(inputPerMillion: 1.1, cacheReadPerMillion: 0.55, outputPerMillion: 4.4),
        "o3": ModelPricing(inputPerMillion: 2.0, cacheReadPerMillion: 0.5, outputPerMillion: 8.0),
        "o3-mini": ModelPricing(inputPerMillion: 1.1, cacheReadPerMillion: 0.55, outputPerMillion: 4.4),
        "o4-mini": ModelPricing(inputPerMillion: 1.1, cacheReadPerMillion: 0.275, outputPerMillion: 4.4),
        "codex-mini": ModelPricing(inputPerMillion: 1.5, cacheReadPerMillion: 0.375, outputPerMillion: 6.0),

        // Google Gemini
        "gemini-3.1-pro": ModelPricing(inputPerMillion: 2.0, cacheReadPerMillion: 0.2, outputPerMillion: 12.0),
        "gemini-3-pro": ModelPricing(inputPerMillion: 2.0, cacheReadPerMillion: 0.2, outputPerMillion: 12.0),
        "gemini-3-flash": ModelPricing(inputPerMillion: 0.5, cacheReadPerMillion: 0.05, outputPerMillion: 3.0),
        "gemini-2.5-pro": ModelPricing(inputPerMillion: 1.25, cacheReadPerMillion: 0.125, outputPerMillion: 10.0),
        "gemini-2.5-flash": ModelPricing(inputPerMillion: 0.3, cacheReadPerMillion: 0.03, outputPerMillion: 2.5),
        "gemini-2.5-flash-lite": ModelPricing(inputPerMillion: 0.1, cacheReadPerMillion: 0.01, outputPerMillion: 0.4),
        "gemini-2.0-flash": ModelPricing(inputPerMillion: 0.1, cacheReadPerMillion: 0.025, outputPerMillion: 0.4),
        "gemini-2.0-flash-lite": ModelPricing(inputPerMillion: 0.075, cacheReadPerMillion: nil, outputPerMillion: 0.3),

        // Qwen
        "qwen3-coder-plus": ModelPricing(inputPerMillion: 1.0, cacheReadPerMillion: 0.2, outputPerMillion: 5.0),
        "qwen3-coder-flash": ModelPricing(inputPerMillion: 0.3, cacheReadPerMillion: 0.06, outputPerMillion: 1.5),
        "qwen3-coder": ModelPricing(inputPerMillion: 1.0, cacheReadPerMillion: 0.2, outputPerMillion: 5.0),
        "qwen3-max": ModelPricing(inputPerMillion: 1.2, cacheReadPerMillion: 0.24, outputPerMillion: 6.0),
        "qwen3-plus": ModelPricing(inputPerMillion: 0.4, cacheReadPerMillion: 0.08, outputPerMillion: 1.2),
        "qwen-max": ModelPricing(inputPerMillion: 1.6, cacheReadPerMillion: 0.32, outputPerMillion: 6.4),
        "qwen-plus": ModelPricing(inputPerMillion: 0.4, cacheReadPerMillion: 0.08, outputPerMillion: 1.2),
        "qwen-turbo": ModelPricing(inputPerMillion: 0.05, cacheReadPerMillion: 0.01, outputPerMillion: 0.2),
        "qwen-flash": ModelPricing(inputPerMillion: 0.05, cacheReadPerMillion: 0.01, outputPerMillion: 0.4),
        "qwen2.5-coder": ModelPricing(inputPerMillion: 0.3, cacheReadPerMillion: 0.06, outputPerMillion: 1.2),
        "qwq-plus": ModelPricing(inputPerMillion: 0.8, cacheReadPerMillion: 0.16, outputPerMillion: 2.4),

        // DeepSeek
        "deepseek-reasoner": ModelPricing(inputPerMillion: 0.28, cacheReadPerMillion: 0.028, outputPerMillion: 0.42),
        "deepseek-r1": ModelPricing(inputPerMillion: 0.55, cacheReadPerMillion: 0.14, outputPerMillion: 2.19),
        "deepseek-chat": ModelPricing(inputPerMillion: 0.28, cacheReadPerMillion: 0.028, outputPerMillion: 0.42),
        "deepseek-v3": ModelPricing(inputPerMillion: 0.28, cacheReadPerMillion: 0.028, outputPerMillion: 0.42),

        // MiniMax / GLM / Kimi
        "minimax-m2.5": ModelPricing(inputPerMillion: 0.3, cacheReadPerMillion: 0.03, outputPerMillion: 1.2),
        "minimax-m2": ModelPricing(inputPerMillion: 0.3, cacheReadPerMillion: 0.03, outputPerMillion: 1.2),
        "minimax-m1": ModelPricing(inputPerMillion: 0.4, cacheReadPerMillion: 0.04, outputPerMillion: 2.2),
        "minimax-01": ModelPricing(inputPerMillion: 0.2, cacheReadPerMillion: 0.02, outputPerMillion: 1.1),
        "glm-4.7": ModelPricing(inputPerMillion: 0.6, cacheReadPerMillion: 0.11, outputPerMillion: 2.2),
        "glm-4.6": ModelPricing(inputPerMillion: 0.6, cacheReadPerMillion: 0.11, outputPerMillion: 2.2),
        "glm-4.5": ModelPricing(inputPerMillion: 0.6, cacheReadPerMillion: 0.11, outputPerMillion: 2.2),
        "glm-4.5-air": ModelPricing(inputPerMillion: 0.2, cacheReadPerMillion: 0.03, outputPerMillion: 1.1),
        "glm-4-air": ModelPricing(inputPerMillion: 0.14, cacheReadPerMillion: 0.03, outputPerMillion: 0.14),
        "glm-4-flash": ModelPricing(inputPerMillion: 0.014, cacheReadPerMillion: 0.003, outputPerMillion: 0.014),
        "kimi-k2.5": ModelPricing(inputPerMillion: 0.6, cacheReadPerMillion: 0.1, outputPerMillion: 3.0),
        "kimi-k2": ModelPricing(inputPerMillion: 0.6, cacheReadPerMillion: 0.15, outputPerMillion: 2.5)
    ]

    private static let builtinSortedKeys: [String] = sortedKeysByDescendingLength(builtinModels.keys)

    // MARK: - Helpers

    private static let placeholderModels: Set<String> = [
        "", "unknown", "auto", "default", "—"
    ]

    private static let providerPrefixes: [String] = [
        "openrouter/",
        "anthropic/",
        "openai/",
        "google/",
        "gemini/",
        "azure/",
        "bedrock/",
        "vertex_ai/",
        "vertex/",
        "x-ai/",
        "xai/",
        "deepseek/",
        "dashscope/",
        "alibaba/",
        "qwen/",
        "moonshotai/",
        "moonshot/",
        "minimax/",
        "zhipuai/",
        "zhipu/",
        "z-ai/",
        "zai/",
        "models/",
        "us.anthropic.",
        "eu.anthropic.",
        "apac.anthropic.",
        "global.anthropic.",
        "anthropic."
    ]

    private static let localQuantRepoMarkers: [String] = [
        "mlx-community/",
        "lmstudio-community/"
    ]

    private static let bedrockRevisionWithColonRegex = try! NSRegularExpression(pattern: #"-v\d+:\d+$"#)
    private static let bareVersionSuffixRegex = try! NSRegularExpression(pattern: #"-v\d+$"#)
    private static let dashedISODateSuffixRegex = try! NSRegularExpression(pattern: #"-202\d-\d{2}-\d{2}$"#)
    private static let compactDateSuffixRegex = try! NSRegularExpression(pattern: #"-202\d{5}$"#)
    private static let atDateSuffixRegex = try! NSRegularExpression(pattern: #"@\d{8}$"#)

    private static let localQuantMarkerRegex = try! NSRegularExpression(
        pattern: #"(?:^|[-_.@/])(gguf|q\d+(?:_k(?:_[sml])?|_\d+|bit)|iq\d+(?:_[a-z0-9]+)?|[234568]bit|awq|gptq)(?=$|[-_.@/:])"#
    )

    private static let claude3DottedRegex = try! NSRegularExpression(
        pattern: #"^claude-3\.(\d+)-(opus|sonnet|haiku)(.*)$"#
    )
    private static let claude3FamilyFirstRegex = try! NSRegularExpression(
        pattern: #"^claude-(opus|sonnet|haiku)-3[\.-](\d+)(.*)$"#
    )
    private static let claude4DottedRegex = try! NSRegularExpression(
        pattern: #"^claude-(opus|sonnet|haiku)-([4-9])\.(\d+)(.*)$"#
    )
    private static let claude4VersionFirstMinorRegex = try! NSRegularExpression(
        pattern: #"^claude-([4-9])[\.-](\d+)-(opus|sonnet|haiku)(.*)$"#
    )
    private static let claude4VersionFirstMajorRegex = try! NSRegularExpression(
        pattern: #"^claude-([4-9])-(opus|sonnet|haiku)(.*)$"#
    )

    private static let formatterLock = NSLock()
    private static let currencyNumberFormatter: NumberFormatter = {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.usesGroupingSeparator = true
        f.minimumFractionDigits = 2
        f.maximumFractionDigits = 2
        f.roundingMode = .halfUp
        return f
    }()

    private static func formatDecimal(_ value: Double, locale: Locale) -> String {
        formatterLock.lock()
        defer { formatterLock.unlock() }
        currencyNumberFormatter.locale = locale
        return currencyNumberFormatter.string(from: NSNumber(value: value))
            ?? String(format: "%.2f", value)
    }

    private static func isPlaceholderModel(_ lowercased: String) -> Bool {
        placeholderModels.contains(lowercased)
    }

    private static func isExcludedFromBuiltinPricing(rawLower: String, normalized: String) -> Bool {
        if rawLower.hasSuffix(":free") || normalized.hasSuffix(":free") {
            return true
        }
        for marker in localQuantRepoMarkers {
            if rawLower.contains(marker) || normalized.contains(marker) {
                return true
            }
        }
        if matchesRegex(rawLower, regex: localQuantMarkerRegex)
            || matchesRegex(normalized, regex: localQuantMarkerRegex) {
            return true
        }
        return false
    }

    private static let builtinTierSuffixTokens: Set<String> = [
        "pro", "mini", "nano", "flash", "lite", "air", "max", "ultra",
        "haiku", "sonnet", "opus", "codex", "reasoner", "thinking", "turbo", "plus"
    ]

    static func matchesBoundaryPrefix(_ candidate: String, prefix: String) -> Bool {
        guard !prefix.isEmpty, candidate.hasPrefix(prefix) else { return false }
        if candidate.count == prefix.count { return true }
        let nextIndex = candidate.index(candidate.startIndex, offsetBy: prefix.count)
        let next = candidate[nextIndex]
        return next == "-" || next == "." || next == "_" || next == "/"
    }

    /// Stricter boundary-prefix check for the built-in cloud catalog so unknown higher-tier
    /// variants (`o3-pro`, `kimi-k2-thinking`) or newer minor versions (`gpt-5.5`, `minimax-m2.9`,
    /// `claude-opus-4-7`) are honestly reported as unpriced instead of silently inheriting a
    /// cheaper/older model's rate.
    static func matchesBuiltinBoundaryPrefix(_ candidate: String, prefix: String) -> Bool {
        guard matchesBoundaryPrefix(candidate, prefix: prefix) else { return false }
        if candidate.count == prefix.count { return true }

        let boundaryIndex = candidate.index(candidate.startIndex, offsetBy: prefix.count)
        let boundary = candidate[boundaryIndex]
        var tail = candidate[candidate.index(after: boundaryIndex)...]
        guard !tail.isEmpty else { return false }

        var firstToken = extractLeadingToken(from: tail)
        guard !firstToken.isEmpty else { return false }

        if boundary == "." && isAllASCIIDigits(firstToken) {
            // Only `.0` may match the base major version; reject unknown minor versions like `.3`, `.5`, `.9`.
            guard firstToken == "0" else { return false }
            let remainder = tail.dropFirst(firstToken.count)
            if remainder.isEmpty {
                return true
            }
            guard let nextBoundary = remainder.first,
                  nextBoundary == "-" || nextBoundary == "_" || nextBoundary == "/" else {
                return false
            }
            tail = remainder.dropFirst()
            guard !tail.isEmpty else { return false }
            firstToken = extractLeadingToken(from: tail)
            guard !firstToken.isEmpty else { return false }
        }

        // Reject standalone short numeric version segments (e.g. `claude-opus-4-7` -> `7`)
        // while keeping 4-digit/8-digit date snapshot tokens (e.g. `deepseek-r1-0528`, `2025-07`).
        if isAllASCIIDigits(firstToken) && firstToken.count < 4 {
            return false
        }

        // Reject cross-tier suffixes so cheaper/base models never swallow differently priced tiers.
        // Exception: Anthropic Claude `-thinking` shares the base Claude token pricing.
        if builtinTierSuffixTokens.contains(firstToken) {
            if firstToken == "thinking" && prefix.hasPrefix("claude-") {
                return true
            }
            return false
        }

        return true
    }

    private static func extractLeadingToken(from text: Substring) -> String {
        String(text.prefix { ch in
            ch != "-" && ch != "." && ch != "_" && ch != "/" && ch != ":"
        })
    }

    private static func isAllASCIIDigits(_ text: String) -> Bool {
        guard !text.isEmpty else { return false }
        return text.unicodeScalars.allSatisfy { $0.value >= 48 && $0.value <= 57 }
    }

    private static func sortedKeysByDescendingLength<S: Sequence>(_ keys: S) -> [String] where S.Element == String {
        keys.sorted { lhs, rhs in
            if lhs.count != rhs.count { return lhs.count > rhs.count }
            return lhs < rhs
        }
    }

    private static func matchesRegex(_ text: String, regex: NSRegularExpression) -> Bool {
        let range = NSRange(text.startIndex..., in: text)
        return regex.firstMatch(in: text, options: [], range: range) != nil
    }

    private static func stripRegexSuffix(_ text: String, regex: NSRegularExpression) -> String? {
        let nsRange = NSRange(text.startIndex..., in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange),
              let range = Range(match.range, in: text) else {
            return nil
        }
        let stripped = String(text[..<range.lowerBound])
        return stripped.isEmpty ? nil : stripped
    }

    private static func canonicalizeClaudeName(_ name: String) -> String {
        guard name.hasPrefix("claude-") else { return name }
        let nsRange = NSRange(name.startIndex..., in: name)

        if let m = claude3DottedRegex.firstMatch(in: name, options: [], range: nsRange),
           let minor = capture(name, match: m, index: 1),
           let family = capture(name, match: m, index: 2),
           let tail = capture(name, match: m, index: 3) {
            return "claude-3-\(minor)-\(family)\(tail)"
        }
        if let m = claude3FamilyFirstRegex.firstMatch(in: name, options: [], range: nsRange),
           let family = capture(name, match: m, index: 1),
           let minor = capture(name, match: m, index: 2),
           let tail = capture(name, match: m, index: 3) {
            return "claude-3-\(minor)-\(family)\(tail)"
        }
        if let m = claude4DottedRegex.firstMatch(in: name, options: [], range: nsRange),
           let family = capture(name, match: m, index: 1),
           let major = capture(name, match: m, index: 2),
           let minor = capture(name, match: m, index: 3),
           let tail = capture(name, match: m, index: 4) {
            return "claude-\(family)-\(major)-\(minor)\(tail)"
        }
        if let m = claude4VersionFirstMinorRegex.firstMatch(in: name, options: [], range: nsRange),
           let major = capture(name, match: m, index: 1),
           let minor = capture(name, match: m, index: 2),
           let family = capture(name, match: m, index: 3),
           let tail = capture(name, match: m, index: 4) {
            return "claude-\(family)-\(major)-\(minor)\(tail)"
        }
        if let m = claude4VersionFirstMajorRegex.firstMatch(in: name, options: [], range: nsRange),
           let major = capture(name, match: m, index: 1),
           let family = capture(name, match: m, index: 2),
           let tail = capture(name, match: m, index: 3) {
            return "claude-\(family)-\(major)\(tail)"
        }
        return name
    }

    private static func capture(_ text: String, match: NSTextCheckingResult, index: Int) -> String? {
        let range = match.range(at: index)
        guard range.location != NSNotFound, let swiftRange = Range(range, in: text) else {
            return nil
        }
        return String(text[swiftRange])
    }

    private static func strictDouble(_ raw: Any?) -> Double? {
        guard let num = raw as? NSNumber else { return nil }
        if CFGetTypeID(num) == CFBooleanGetTypeID() { return nil }
        return num.doubleValue
    }

    private static func parseModelPricing(_ dict: [String: Any]) -> ModelPricing? {
        func optionalField(_ primary: String, _ alias: String) -> (present: Bool, value: Double?) {
            if let raw = dict[primary], !(raw is NSNull) {
                return (true, strictDouble(raw))
            }
            if let raw = dict[alias], !(raw is NSNull) {
                return (true, strictDouble(raw))
            }
            return (false, nil)
        }

        let inputField = optionalField("inputPerMillion", "input")
        guard inputField.present, let input = inputField.value else { return nil }

        let outputField = optionalField("outputPerMillion", "output")
        guard outputField.present, let output = outputField.value else { return nil }

        let cacheReadField = optionalField("cacheReadPerMillion", "cacheRead")
        if cacheReadField.present && cacheReadField.value == nil { return nil }

        let cacheWriteField = optionalField("cacheWritePerMillion", "cacheWrite")
        if cacheWriteField.present && cacheWriteField.value == nil { return nil }

        let reasoningField = optionalField("reasoningPerMillion", "reasoning")
        if reasoningField.present && reasoningField.value == nil { return nil }

        return ModelPricing(
            inputPerMillion: input,
            cacheReadPerMillion: cacheReadField.value,
            cacheWritePerMillion: cacheWriteField.value,
            outputPerMillion: output,
            reasoningPerMillion: reasoningField.value
        )
    }
}
