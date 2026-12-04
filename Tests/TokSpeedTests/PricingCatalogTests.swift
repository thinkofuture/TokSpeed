import Foundation
@testable import TokSpeedApp
import XCTest

final class PricingCatalogTests: XCTestCase {
    private let enUS = Locale(identifier: "en_US")

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokspeed-pricing-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    private func makeBucket(
        source: SourceMode,
        model: String,
        input: Int64,
        inputReported: Bool = true,
        cachedInput: Int64? = nil,
        output: Int64,
        reasoning: Int64 = 0
    ) -> UsageBucket {
        UsageBucket(
            source: source,
            scope: "call:\(UUID().uuidString)",
            model: model,
            kind: .call,
            start: Date(timeIntervalSince1970: 1_770_000_000),
            input: input,
            inputReported: inputReported,
            cachedInput: cachedInput,
            output: output,
            reasoning: reasoning,
            total: nil,
            complete: true
        )
    }

    // MARK: - 1. Built-in Catalog Integrity & Paths

    func testBuiltinCatalogIntegrityAndDefaults() {
        XCTAssertEqual(PricingCatalog.builtinCatalogVersion, "2026-04")
        XCTAssertEqual(PricingCatalog.defaultCNYRate, 7.2, accuracy: 1e-9)
        XCTAssertEqual(CurrencyCode.usd.symbol, "$")
        XCTAssertEqual(CurrencyCode.cny.symbol, "¥")
        XCTAssertEqual(
            PricingCatalog.defaultConfigPath(home: "/Users/tester"),
            "/Users/tester/Library/Application Support/TokSpeed/pricing.json"
        )

        let expectedModels = [
            // Anthropic
            "claude-opus-4-6", "claude-opus-4-5", "claude-opus-4-1", "claude-opus-4",
            "claude-sonnet-4-6", "claude-sonnet-4-5", "claude-sonnet-4",
            "claude-haiku-4-5", "claude-haiku-4",
            "claude-3-7-sonnet", "claude-3-5-sonnet", "claude-3-5-haiku",
            "claude-3-opus", "claude-3-haiku",
            // OpenAI
            "gpt-5.4", "gpt-5.3-codex", "gpt-5.2-codex", "gpt-5.2",
            "gpt-5.1-codex", "gpt-5.1-codex-mini", "gpt-5.1",
            "gpt-5-codex", "gpt-5-pro", "gpt-5-mini", "gpt-5-nano", "gpt-5",
            "gpt-4.1", "gpt-4.1-mini", "gpt-4.1-nano", "gpt-4o", "gpt-4o-mini",
            "o1", "o1-mini", "o3", "o3-mini", "o4-mini", "codex-mini",
            // Google
            "gemini-3.1-pro", "gemini-3-pro", "gemini-3-flash",
            "gemini-2.5-pro", "gemini-2.5-flash", "gemini-2.5-flash-lite",
            "gemini-2.0-flash", "gemini-2.0-flash-lite",
            // Qwen
            "qwen3-coder-plus", "qwen3-coder-flash", "qwen3-coder",
            "qwen3-max", "qwen3-plus", "qwen-max", "qwen-plus",
            "qwen-turbo", "qwen-flash", "qwen2.5-coder", "qwq-plus",
            // DeepSeek
            "deepseek-reasoner", "deepseek-r1", "deepseek-chat", "deepseek-v3",
            // MiniMax / GLM / Kimi
            "minimax-m2.5", "minimax-m2", "minimax-m1", "minimax-01",
            "glm-4.7", "glm-4.6", "glm-4.5", "glm-4.5-air", "glm-4-air", "glm-4-flash",
            "kimi-k2.5", "kimi-k2"
        ]

        let catalog = PricingCatalog()
        for model in expectedModels {
            XCTAssertEqual(
                PricingCatalog.normalizeModelName(model),
                model,
                "Builtin model key should already be canonical: \(model)"
            )
            let pricing = catalog.pricing(for: model)
            XCTAssertNotNil(pricing, "Expected builtin pricing for \(model)")
            XCTAssertTrue(pricing?.isValid == true, "Invalid builtin pricing for \(model)")
        }

        for (key, pricing) in PricingCatalog.builtinModels {
            XCTAssertTrue(pricing.isValid, "Builtin entry invalid: \(key)")
            XCTAssertEqual(PricingCatalog.normalizeModelName(key), key)
        }
    }

    // MARK: - 2. Model Normalization & Provider/Date/Variant Stripping

    func testModelNameNormalization() {
        let cases: [(String, String)] = [
            ("  Anthropic/Claude-Sonnet-4-5-20250929  ", "claude-sonnet-4-5"),
            ("openrouter/anthropic/claude-3.5-sonnet", "claude-3-5-sonnet"),
            ("us.anthropic.claude-sonnet-4-5-20250929-v1:0", "claude-sonnet-4-5"),
            ("bedrock/eu.anthropic.claude-opus-4-1-20250805-v1:0", "claude-opus-4-1"),
            ("apac.anthropic.claude-3-5-haiku-20241022-v1:0", "claude-3-5-haiku"),
            ("vertex_ai/claude-3-7-sonnet@20250219", "claude-3-7-sonnet"),
            ("vertex/claude-3.5-sonnet-v2@20241022", "claude-3-5-sonnet"),
            ("claude-4.5-sonnet", "claude-sonnet-4-5"),
            ("claude-sonnet-4.5", "claude-sonnet-4-5"),
            ("claude-4.5-sonnet-20250929", "claude-sonnet-4-5"),
            ("claude-4.5-sonnet@latest", "claude-sonnet-4-5"),
            ("claude-opus-4.6", "claude-opus-4-6"),
            ("claude-4.6-opus", "claude-opus-4-6"),
            ("claude-4-sonnet-latest", "claude-sonnet-4"),
            ("openai/gpt-4o-2024-08-06", "gpt-4o"),
            ("azure/gpt-4.1-mini-2025-04-14", "gpt-4.1-mini"),
            ("google/models/gemini-2.5-pro-latest", "gemini-2.5-pro"),
            ("gemini/gemini-2.5-flash", "gemini-2.5-flash"),
            ("dashscope/qwen3-coder-plus-2025-07-22", "qwen3-coder-plus"),
            ("alibaba/qwen-plus-latest", "qwen-plus"),
            ("qwen/qwen2.5-coder", "qwen2.5-coder"),
            ("deepseek/deepseek-v3", "deepseek-v3"),
            ("deepseek/deepseek-r1-0528", "deepseek-r1-0528"),
            ("moonshotai/kimi-k2.5", "kimi-k2.5"),
            ("moonshot/kimi-k2", "kimi-k2"),
            ("minimax/minimax-m2.5", "minimax-m2.5"),
            ("zhipuai/glm-4.6", "glm-4.6"),
            ("zhipu/glm-4.5-air", "glm-4.5-air"),
            ("z-ai/glm-4.7", "glm-4.7"),
            ("zai/glm-4.7", "glm-4.7"),
            ("x-ai/grok-4", "grok-4"),
            ("xai/grok-4", "grok-4")
        ]

        for (raw, expected) in cases {
            XCTAssertEqual(
                PricingCatalog.normalizeModelName(raw),
                expected,
                "Normalization mismatch for '\(raw)'"
            )
        }

        // Verify normalized lookups resolve to the expected builtin entries.
        let catalog = PricingCatalog()
        XCTAssertEqual(
            catalog.pricing(for: "bedrock/us.anthropic.claude-sonnet-4-5-20250929-v1:0"),
            PricingCatalog.builtinModels["claude-sonnet-4-5"]
        )
        XCTAssertEqual(
            catalog.pricing(for: "claude-4.5-sonnet-20250929"),
            PricingCatalog.builtinModels["claude-sonnet-4-5"]
        )
        XCTAssertEqual(
            catalog.pricing(for: "deepseek/deepseek-v3"),
            PricingCatalog.builtinModels["deepseek-v3"]
        )
        XCTAssertEqual(
            catalog.pricing(for: "deepseek/deepseek-r1-0528"),
            PricingCatalog.builtinModels["deepseek-r1"]
        )
    }

    // MARK: - 3. Boundary Prefix Matching & Anti-Swallowing

    func testBoundaryPrefixPreventsSwallowing() {
        let catalog = PricingCatalog()

        // gpt-5 must NEVER swallow gpt-50
        XCTAssertNotNil(catalog.pricing(for: "gpt-5"))
        XCTAssertNil(catalog.pricing(for: "gpt-50"))
        XCTAssertNil(catalog.pricing(for: "gpt-50-mini"))
        XCTAssertNil(catalog.pricing(for: "openai/gpt-500"))

        // gpt-4o must NEVER swallow gpt-4o-mini
        let gpt4o = catalog.pricing(for: "gpt-4o")
        let gpt4oMini = catalog.pricing(for: "gpt-4o-mini")
        XCTAssertNotNil(gpt4o)
        XCTAssertNotNil(gpt4oMini)
        XCTAssertNotEqual(gpt4o, gpt4oMini)
        XCTAssertEqual(catalog.pricing(for: "gpt-4o-mini-2024-07-18"), gpt4oMini)
        XCTAssertEqual(catalog.pricing(for: "gpt-4o-mini-audio-preview"), gpt4oMini)

        // claude-sonnet-4 must NEVER swallow claude-sonnet-4-5 or claude-opus-4 swallow claude-opus-4-5
        let opus4 = catalog.pricing(for: "claude-opus-4")
        let opus45 = catalog.pricing(for: "claude-opus-4-5")
        XCTAssertNotEqual(opus4, opus45)
        XCTAssertEqual(catalog.pricing(for: "claude-opus-4-5-thinking"), opus45)
        XCTAssertEqual(catalog.pricing(for: "claude-4.5-opus-thinking"), opus45)

        // Distinguish claude-sonnet-4 vs claude-sonnet-4-5 with custom override on 4-5
        let customCatalog = PricingCatalog(
            config: PricingConfigFile(
                models: [
                    "claude-sonnet-4-5": ModelPricing(inputPerMillion: 4.2, cacheReadPerMillion: 0.42, outputPerMillion: 21.0)
                ]
            )
        )
        XCTAssertEqual(
            customCatalog.pricing(for: "claude-sonnet-4-5-thinking")?.inputPerMillion,
            4.2
        )
        XCTAssertEqual(
            customCatalog.pricing(for: "claude-sonnet-4-thinking")?.inputPerMillion,
            PricingCatalog.builtinModels["claude-sonnet-4"]?.inputPerMillion
        )

        // Longer prefix beats shorter prefix for codex / gemini / qwen variants
        XCTAssertEqual(
            catalog.pricing(for: "gpt-5.1-codex-mini-preview"),
            PricingCatalog.builtinModels["gpt-5.1-codex-mini"]
        )
        XCTAssertEqual(
            catalog.pricing(for: "gemini-2.5-flash-lite-preview-06-17"),
            PricingCatalog.builtinModels["gemini-2.5-flash-lite"]
        )
        XCTAssertEqual(
            catalog.pricing(for: "qwen3-coder-flash-2025-07"),
            PricingCatalog.builtinModels["qwen3-coder-flash"]
        )

        // Boundary characters (`-`, `.`, `_`, `/`) work, non-boundary alphanumeric does not
        XCTAssertEqual(catalog.pricing(for: "gpt-5-preview"), PricingCatalog.builtinModels["gpt-5"])
        XCTAssertEqual(catalog.pricing(for: "gpt-5.0"), PricingCatalog.builtinModels["gpt-5"])
        XCTAssertEqual(catalog.pricing(for: "gpt-5_exp"), PricingCatalog.builtinModels["gpt-5"])
        XCTAssertEqual(catalog.pricing(for: "gpt-5/custom"), PricingCatalog.builtinModels["gpt-5"])
        XCTAssertNil(catalog.pricing(for: "gpt-5x"))

        // Higher-priced tiers and unknown newer minor versions must NOT silently inherit cheaper/older base rates
        for unpricedVariant in [
            "o3-pro",
            "o1-pro",
            "claude-opus-4-7",
            "claude-opus-4.7",
            "claude-4.7-opus",
            "gpt-5.3",
            "gpt-5.5",
            "gpt-5.0-pro",
            "minimax-m2.9",
            "kimi-k2.9",
            "kimi-k2-thinking",
            "qwen3-coder-thinking",
            "glm-4.7-air"
        ] {
            XCTAssertNil(
                catalog.pricing(for: unpricedVariant),
                "Built-in boundary prefix must NOT swallow unknown tier/version '\(unpricedVariant)'"
            )
        }
        // Known catalog entries that happen to contain minor versions/tiers still match exactly
        XCTAssertEqual(catalog.pricing(for: "gpt-5.3-codex"), PricingCatalog.builtinModels["gpt-5.3-codex"])
        XCTAssertEqual(catalog.pricing(for: "gpt-4o-audio-preview"), PricingCatalog.builtinModels["gpt-4o"])
    }

    // MARK: - 4. Placeholder, Unknown, LM Studio, Quantized & :free Honesty

    func testPlaceholdersUnknownLocalQuantizedAndFreeRoutesReturnNil() {
        let catalog = PricingCatalog()

        // Placeholders & unknown models -> nil (never $0)
        for name in ["", "   ", "unknown", "UNKNOWN", "auto", "default", "—", "completely-unknown-model-v9"] {
            XCTAssertNil(catalog.pricing(for: name), "Expected nil for '\(name)'")
            let bucket = makeBucket(source: .claude, model: name, input: 100_000, output: 10_000)
            XCTAssertNil(catalog.estimateUSD(for: bucket), "Expected nil USD for '\(name)'")
        }

        // LM Studio local weights NEVER fall into builtin cloud API catalog
        for localModel in ["qwen2.5-coder-32b", "qwen3-32b", "qwen2.5-coder", "deepseek-r1", "gpt-5"] {
            XCTAssertNil(
                catalog.pricing(for: localModel, source: .lmstudio),
                "LM Studio model '\(localModel)' must not fall into cloud pricing"
            )
            let bucket = makeBucket(source: .lmstudio, model: localModel, input: 1_000_000, output: 100_000)
            XCTAssertNil(catalog.estimateUSD(for: bucket))
        }

        // Quantized models & :free routes NEVER fall into builtin cloud API catalog even on cloud sources
        let excludedNames = [
            "mlx-community/Qwen2.5-Coder-32B-Instruct-4bit",
            "lmstudio-community/DeepSeek-R1-Distill-Qwen-32B-GGUF",
            "qwen2.5-coder-32b-gguf",
            "deepseek-r1-q4_k_m",
            "qwen3-coder-q8_0",
            "qwen2.5-coder-4bit",
            "deepseek-v3-8bit",
            "deepseek/deepseek-r1:free",
            "google/gemini-2.0-flash-exp:free",
            "qwen/qwen3-coder:free"
        ]
        for excluded in excludedNames {
            XCTAssertNil(catalog.pricing(for: excluded, source: nil), "Should exclude '\(excluded)'")
            XCTAssertNil(catalog.pricing(for: excluded, source: .opencode), "Should exclude '\(excluded)' on opencode")
        }
    }

    func testLMStudioAndExcludedModelsRespectExplicitCustomConfig() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("pricing.json")
        let json = """
        {
          "models": {
            "qwen2.5-coder-32b": { "input": 0.12, "output": 0.24 },
            "mlx-community/qwen3-32b-4bit": { "input": 0.05, "output": 0.10 },
            "deepseek-r1": { "input": 1.0, "output": 3.0 }
          }
        }
        """
        try json.write(to: configURL, atomically: true, encoding: .utf8)

        let catalog = PricingCatalog.load(configPath: configURL.path)
        XCTAssertNil(catalog.configLoadError)
        XCTAssertEqual(catalog.customModelCount, 3)

        // Explicitly configured LM Studio model matches
        let lmPricing = catalog.pricing(for: "qwen2.5-coder-32b", source: .lmstudio)
        XCTAssertEqual(lmPricing?.inputPerMillion, 0.12)
        XCTAssertEqual(lmPricing?.outputPerMillion, 0.24)

        // Unconfigured LM Studio model still returns nil
        XCTAssertNil(catalog.pricing(for: "gpt-5", source: .lmstudio))

        // Explicitly configured mlx-community quantized model matches
        let mlxPricing = catalog.pricing(for: "mlx-community/Qwen3-32B-4bit", source: .lmstudio)
        XCTAssertEqual(mlxPricing?.inputPerMillion, 0.05)

        // Custom cloud "deepseek-r1" must NOT swallow ":free" route (':' is not a boundary char)
        XCTAssertNil(catalog.pricing(for: "deepseek/deepseek-r1:free", source: .opencode))
        XCTAssertEqual(catalog.pricing(for: "deepseek/deepseek-r1", source: .opencode)?.inputPerMillion, 1.0)
    }

    func testCloudCustomOverridesNeverLeakIntoLMStudioQuantizedOrFreeModels() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("pricing.json")
        let json = """
        {
          "currency": "USD",
          "rates": { "CNY": 7.35 },
          "models": {
            "qwen3-coder": { "input": 1.5, "output": 6.0 },
            "gpt-5": { "input": 2.0, "output": 12.0 },
            "deepseek-r1": { "input": 0.9, "output": 2.7 }
          }
        }
        """
        try json.write(to: configURL, atomically: true, encoding: .utf8)

        let catalog = PricingCatalog.load(configPath: configURL.path)
        XCTAssertNil(catalog.configLoadError)
        XCTAssertEqual(catalog.currency, .usd)
        XCTAssertEqual(catalog.exchangeRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(catalog.exchangeRate(for: .cny), 7.35, accuracy: 1e-9)
        XCTAssertEqual(catalog.rates[.cny] ?? -1, 7.35, accuracy: 1e-9)

        // Cloud sources pick up custom overrides normally
        XCTAssertEqual(catalog.pricing(for: "qwen3-coder", source: .qwen)?.inputPerMillion, 1.5)
        XCTAssertEqual(catalog.pricing(for: "openai/gpt-5", source: .codex)?.inputPerMillion, 2.0)
        XCTAssertEqual(catalog.pricing(for: "deepseek/deepseek-r1", source: .opencode)?.inputPerMillion, 0.9)

        // LM Studio local runs MUST NOT inherit cloud overrides (even with identical bare model name)
        XCTAssertNil(catalog.pricing(for: "qwen3-coder", source: .lmstudio))
        XCTAssertNil(catalog.pricing(for: "lmstudio-community/qwen3-coder-4bit", source: .lmstudio))
        XCTAssertNil(catalog.pricing(for: "gpt-5", source: .lmstudio))
        XCTAssertNil(catalog.pricing(for: "deepseek-r1", source: .lmstudio))

        // Quantized & :free models on cloud sources MUST NOT inherit custom cloud overrides via normalized/prefix matching
        XCTAssertNil(catalog.pricing(for: "gpt-5-q4_k_m", source: .codex))
        XCTAssertNil(catalog.pricing(for: "deepseek-r1-gguf", source: .opencode))
        XCTAssertNil(catalog.pricing(for: "gpt-5:free", source: .opencode))
        XCTAssertNil(catalog.pricing(for: "openai/gpt-5:free", source: .opencode))

        // Explicit exact raw key for a quantized LM Studio model (or scoped `lmstudio:<model>`) DOES match
        let explicitLocalURL = dir.appendingPathComponent("pricing-explicit-local.json")
        let explicitJSON = """
        {
          "models": {
            "qwen3-coder": { "input": 1.5, "output": 6.0 },
            "lmstudio-community/qwen3-coder-4bit": { "input": 0.08, "output": 0.16 },
            "lmstudio:qwen3-coder": { "input": 0.04, "output": 0.08 }
          }
        }
        """
        try explicitJSON.write(to: explicitLocalURL, atomically: true, encoding: .utf8)
        let explicitCatalog = PricingCatalog.load(configPath: explicitLocalURL.path)
        XCTAssertEqual(
            explicitCatalog.pricing(for: "lmstudio-community/qwen3-coder-4bit", source: .lmstudio)?.inputPerMillion,
            0.08
        )
        XCTAssertEqual(
            explicitCatalog.pricing(for: "qwen3-coder", source: .lmstudio)?.inputPerMillion,
            0.04
        )
        XCTAssertEqual(
            explicitCatalog.pricing(for: "qwen3-coder", source: .qwen)?.inputPerMillion,
            1.5
        )
    }

    // MARK: - 5. Cache & Reasoning Accounting Honesty (No Double-Counting)

    func testCacheAndReasoningAccountingAcrossSources() {
        // Use clean custom rates to assert exact arithmetic without rounding ambiguity:
        // input = $10/M, cacheRead = $1/M, output = $20/M, reasoning = $40/M (and a model without reasoning override)
        let catalog = PricingCatalog(
            config: PricingConfigFile(
                models: [
                    "test-model-split": ModelPricing(
                        inputPerMillion: 10.0,
                        cacheReadPerMillion: 1.0,
                        outputPerMillion: 20.0,
                        reasoningPerMillion: 40.0
                    ),
                    "test-model-default-rates": ModelPricing(
                        inputPerMillion: 10.0,
                        cacheReadPerMillion: nil,
                        outputPerMillion: 20.0,
                        reasoningPerMillion: nil
                    )
                ]
            )
        )

        // 1) Claude: separateFromInput + includedInOutput
        // input=1M (uncached), cachedInput=2M (cacheRead), output=1M (includes 0.4M reasoning -> 0.6M visible + 0.4M reasoning)
        let claudeBucket = makeBucket(
            source: .claude,
            model: "test-model-split",
            input: 1_000_000,
            cachedInput: 2_000_000,
            output: 1_000_000,
            reasoning: 400_000
        )
        // Expected = 1*10 + 2*1 + 0.6*20 + 0.4*40 = 10 + 2 + 12 + 16 = $40.00
        XCTAssertEqual(catalog.estimateUSD(for: claudeBucket) ?? -1, 40.0, accuracy: 1e-9)

        // Claude with default reasoning rate (nil -> falls back to output rate $20/M):
        // Output total is still 1M * $20 = $20 (reasoning is NOT double-counted!)
        // Cache read falls back to input rate ($10/M): (1M + 2M) * $10 = $30 -> total $50.00
        let claudeDefaultRates = makeBucket(
            source: .claude,
            model: "test-model-default-rates",
            input: 1_000_000,
            cachedInput: 2_000_000,
            output: 1_000_000,
            reasoning: 400_000
        )
        XCTAssertEqual(catalog.estimateUSD(for: claudeDefaultRates) ?? -1, 50.0, accuracy: 1e-9)

        // 2) Pi: separateFromInput + includedInOutput
        let piBucket = makeBucket(
            source: .pi,
            model: "test-model-split",
            input: 500_000,
            cachedInput: 1_500_000,
            output: 1_000_000,
            reasoning: 250_000
        )
        // Expected = 0.5*10 + 1.5*1 + 0.75*20 + 0.25*40 = 5 + 1.5 + 15 + 10 = $31.50
        XCTAssertEqual(catalog.estimateUSD(for: piBucket) ?? -1, 31.5, accuracy: 1e-9)

        // 3) OpenCode: separateFromInput + separateFromOutput
        // input=1M uncached, cachedInput=2M, output=0.6M visible, reasoning=0.4M separate
        let openCodeBucket = makeBucket(
            source: .opencode,
            model: "test-model-split",
            input: 1_000_000,
            cachedInput: 2_000_000,
            output: 600_000,
            reasoning: 400_000
        )
        // Expected = 1*10 + 2*1 + 0.6*20 + 0.4*40 = 10 + 2 + 12 + 16 = $40.00
        XCTAssertEqual(catalog.estimateUSD(for: openCodeBucket) ?? -1, 40.0, accuracy: 1e-9)

        // OpenCode with nil reasoning rate -> falls back to output rate ($20/M), both visible and reasoning billed once:
        // (1M + 2M)*10 + (0.6M + 0.4M)*20 = 30 + 20 = $50.00
        let openCodeDefaultRates = makeBucket(
            source: .opencode,
            model: "test-model-default-rates",
            input: 1_000_000,
            cachedInput: 2_000_000,
            output: 600_000,
            reasoning: 400_000
        )
        XCTAssertEqual(catalog.estimateUSD(for: openCodeDefaultRates) ?? -1, 50.0, accuracy: 1e-9)

        // 4) Codex / Gemini / Qwen: includedInInput + includedInOutput
        // input=3M (already includes 2M cached -> 1M uncached + 2M cached)
        // output=1M (already includes 0.4M reasoning -> 0.6M visible + 0.4M reasoning)
        for source in [SourceMode.codex, .gemini, .qwen] {
            let bucket = makeBucket(
                source: source,
                model: "test-model-split",
                input: 3_000_000,
                cachedInput: 2_000_000,
                output: 1_000_000,
                reasoning: 400_000
            )
            // Expected = 1*10 + 2*1 + 0.6*20 + 0.4*40 = $40.00 (no double-counting of cache or reasoning)
            XCTAssertEqual(
                catalog.estimateUSD(for: bucket) ?? -1,
                40.0,
                accuracy: 1e-9,
                "Unexpected cost for \(source.rawValue)"
            )
        }

        // Defensive check: includedInInput when malformed row has cachedInput > input or reasoning > output
        let anomalousCodex = makeBucket(
            source: .codex,
            model: "test-model-split",
            input: 1_000_000,
            cachedInput: 2_000_000,
            output: 200_000,
            reasoning: 500_000
        )
        // Treated defensively as separate: 1*10 + 2*1 + 0.2*20 + 0.5*40 = 10 + 2 + 4 + 20 = $36.00
        XCTAssertEqual(catalog.estimateUSD(for: anomalousCodex) ?? -1, 36.0, accuracy: 1e-9)

        // inputReported == false ignores input token count
        let noInputBucket = makeBucket(
            source: .antigravity,
            model: "test-model-split",
            input: 999_999,
            inputReported: false,
            cachedInput: nil,
            output: 500_000,
            reasoning: 250_000
        )
        // Antigravity is separateFromOutput -> 0.5*20 + 0.25*40 = $20.00
        XCTAssertEqual(catalog.estimateUSD(for: noInputBucket) ?? -1, 20.0, accuracy: 1e-9)

        // Direct SQL-aggregate helper method
        let direct = catalog.estimateUSD(
            source: .codex,
            model: "gpt-5",
            uncachedInput: 1_000_000,
            cachedInput: 2_000_000,
            visibleOutput: 500_000,
            reasoning: 500_000
        )
        // gpt-5 builtin: input=1.25, cacheRead=0.125, output=10.0, reasoning=nil (-> 10.0)
        // Expected = 1*1.25 + 2*0.125 + 0.5*10 + 0.5*10 = 1.25 + 0.25 + 10.0 = $11.50
        XCTAssertEqual(direct ?? -1, 11.5, accuracy: 1e-9)
        XCTAssertNil(
            catalog.estimateUSD(
                source: .lmstudio,
                model: "gpt-5",
                uncachedInput: 1_000_000,
                cachedInput: 0,
                visibleOutput: 100_000,
                reasoning: 0
            )
        )
    }

    // MARK: - 6. Config Loading, Aliases, CNY Currency, Validation & Safe Fallbacks

    func testModelPricingCodableAliasesAndValidation() throws {
        let shortJSON = Data("""
        { "input": 1.5, "cacheRead": 0.15, "cacheWrite": 2.0, "output": 6.0, "reasoning": 9.0 }
        """.utf8)
        let shortDecoded = try JSONDecoder().decode(ModelPricing.self, from: shortJSON)
        XCTAssertEqual(shortDecoded.inputPerMillion, 1.5)
        XCTAssertEqual(shortDecoded.cacheReadPerMillion, 0.15)
        XCTAssertEqual(shortDecoded.cacheWritePerMillion, 2.0)
        XCTAssertEqual(shortDecoded.outputPerMillion, 6.0)
        XCTAssertEqual(shortDecoded.reasoningPerMillion, 9.0)
        XCTAssertTrue(shortDecoded.isValid)

        let roundTripped = try JSONDecoder().decode(ModelPricing.self, from: JSONEncoder().encode(shortDecoded))
        XCTAssertEqual(roundTripped, shortDecoded)

        // Validation catches negative / non-finite fields
        XCTAssertFalse(ModelPricing(inputPerMillion: -0.1, outputPerMillion: 1.0).isValid)
        XCTAssertFalse(ModelPricing(inputPerMillion: 1.0, outputPerMillion: -1.0).isValid)
        XCTAssertFalse(ModelPricing(inputPerMillion: 1.0, cacheReadPerMillion: -0.01, outputPerMillion: 1.0).isValid)
        XCTAssertFalse(ModelPricing(inputPerMillion: 1.0, cacheWritePerMillion: .infinity, outputPerMillion: 1.0).isValid)
        XCTAssertFalse(ModelPricing(inputPerMillion: 1.0, outputPerMillion: 1.0, reasoningPerMillion: .nan).isValid)
        XCTAssertTrue(ModelPricing(inputPerMillion: 0.0, cacheReadPerMillion: 0.0, outputPerMillion: 0.0).isValid)
    }

    func testLoadCustomConfigWithCNYCurrencyAndRateOverride() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }
        let configURL = dir.appendingPathComponent("pricing.json")
        let json = """
        {
          "currency": "cny",
          "rates": { "CNY": 7.35 },
          "models": {
            "gpt-5": { "input": 2.0, "cacheRead": 0.2, "output": 12.0 },
            "custom-enterprise-v1": { "inputPerMillion": 4.0, "outputPerMillion": 16.0 }
          }
        }
        """
        try json.write(to: configURL, atomically: true, encoding: .utf8)

        let catalog = PricingCatalog.load(configPath: configURL.path)
        XCTAssertNil(catalog.configLoadError)
        XCTAssertEqual(catalog.currency, .cny)
        XCTAssertEqual(catalog.exchangeRate, 7.35, accuracy: 1e-9)
        XCTAssertEqual(catalog.customModelCount, 2)
        XCTAssertEqual(catalog.configPath, configURL.path)

        // Custom override beats builtin gpt-5
        XCTAssertEqual(catalog.pricing(for: "openai/gpt-5")?.inputPerMillion, 2.0)
        // Custom new model works
        XCTAssertEqual(catalog.pricing(for: "custom-enterprise-v1")?.outputPerMillion, 16.0)
        // Non-overridden builtin still works
        XCTAssertEqual(
            catalog.pricing(for: "claude-sonnet-4-5"),
            PricingCatalog.builtinModels["claude-sonnet-4-5"]
        )
    }

    func testLoadMissingCorruptNegativeAndInvalidRateFallbacks() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1) Missing config file: silent fallback, no error, and NEVER creates the file
        let missingPath = dir.appendingPathComponent("nested/pricing.json").path
        let missingCatalog = PricingCatalog.load(configPath: missingPath)
        XCTAssertNil(missingCatalog.configLoadError)
        XCTAssertEqual(missingCatalog.currency, .usd)
        XCTAssertEqual(missingCatalog.exchangeRate, 1.0, accuracy: 1e-9)
        XCTAssertEqual(missingCatalog.customModelCount, 0)
        XCTAssertEqual(missingCatalog.configPath, missingPath)
        XCTAssertFalse(FileManager.default.fileExists(atPath: missingPath))
        XCTAssertNotNil(missingCatalog.pricing(for: "gpt-5"))

        // 2) Corrupt JSON: fallback to builtin + diagnostic error
        let corruptURL = dir.appendingPathComponent("corrupt.json")
        try "{ not valid json".write(to: corruptURL, atomically: true, encoding: .utf8)
        let corruptCatalog = PricingCatalog.load(configPath: corruptURL.path)
        XCTAssertNotNil(corruptCatalog.configLoadError)
        XCTAssertEqual(corruptCatalog.currency, .usd)
        XCTAssertEqual(corruptCatalog.customModelCount, 0)
        XCTAssertEqual(corruptCatalog.pricing(for: "gpt-5"), PricingCatalog.builtinModels["gpt-5"])

        // 3) Directory path instead of file: fallback + diagnostic error
        let dirCatalog = PricingCatalog.load(configPath: dir.path)
        XCTAssertNotNil(dirCatalog.configLoadError)
        XCTAssertEqual(dirCatalog.customModelCount, 0)

        // 4) Negative prices, bool values & invalid CNY rate: bad entries ignored safely, valid entries kept
        let partialURL = dir.appendingPathComponent("partial-invalid.json")
        let partialJSON = """
        {
          "currency": "CNY",
          "rates": { "CNY": -5.0 },
          "models": {
            "gpt-5": { "input": -1.0, "output": 10.0 },
            "bad-unknown": { "input": -2.0, "output": 5.0 },
            "bad-bool": { "input": true, "output": 5.0 },
            "good-custom": { "input": 3.0, "output": 9.0 }
          }
        }
        """
        try partialJSON.write(to: partialURL, atomically: true, encoding: .utf8)
        let partialCatalog = PricingCatalog.load(configPath: partialURL.path)
        XCTAssertNotNil(partialCatalog.configLoadError)
        XCTAssertEqual(partialCatalog.currency, .cny)
        // Invalid CNY rate (-5) falls back to defaultCNYRate (7.2)
        XCTAssertEqual(partialCatalog.exchangeRate, PricingCatalog.defaultCNYRate, accuracy: 1e-9)
        XCTAssertEqual(partialCatalog.customModelCount, 1)
        // Negative override must NOT clobber builtin gpt-5
        XCTAssertEqual(partialCatalog.pricing(for: "gpt-5"), PricingCatalog.builtinModels["gpt-5"])
        // Negative/bool unknown models remain nil
        XCTAssertNil(partialCatalog.pricing(for: "bad-unknown"))
        XCTAssertNil(partialCatalog.pricing(for: "bad-bool"))
        // Valid custom entry in the same file still loads
        XCTAssertEqual(partialCatalog.pricing(for: "good-custom")?.inputPerMillion, 3.0)
    }

    // MARK: - 7. CostEstimateSummary & Formatting

    func testCostEstimateSummaryUnpricedShareAndFormatting() {
        let usdCatalog = PricingCatalog()
        let cnyCatalog = PricingCatalog(config: PricingConfigFile(currency: .cny))

        // Empty list
        let empty = usdCatalog.summarize(buckets: [])
        XCTAssertEqual(empty, .empty)
        XCTAssertNil(empty.estimatedUSD)
        XCTAssertEqual(empty.totalCount, 0)
        XCTAssertEqual(empty.unpricedShare, 0.0, accuracy: 1e-9)
        XCTAssertNil(empty.convertedCost(using: usdCatalog))
        XCTAssertNil(empty.formatted(using: usdCatalog, locale: enUS))

        // All unpriced -> estimatedUSD MUST be nil (never $0)
        let allUnpriced = usdCatalog.summarize(buckets: [
            makeBucket(source: .lmstudio, model: "qwen2.5-coder-32b", input: 500_000, output: 100_000),
            makeBucket(source: .opencode, model: "deepseek/deepseek-r1:free", input: 200_000, output: 50_000),
            makeBucket(source: .claude, model: "unknown", input: 100_000, output: 50_000)
        ])
        XCTAssertNil(allUnpriced.estimatedUSD)
        XCTAssertEqual(allUnpriced.pricedCount, 0)
        XCTAssertEqual(allUnpriced.unpricedCount, 3)
        XCTAssertEqual(allUnpriced.totalCount, 3)
        XCTAssertEqual(allUnpriced.pricedTokens, 0)
        XCTAssertEqual(allUnpriced.unpricedTokens, 1_000_000)
        XCTAssertEqual(allUnpriced.unpricedShare, 1.0, accuracy: 1e-9)
        XCTAssertNil(allUnpriced.convertedCost(using: usdCatalog))
        XCTAssertNil(allUnpriced.formatted(using: usdCatalog, locale: enUS))

        // Mixed priced + unpriced
        // Bucket 1 (priced): claude-sonnet-4-5, separateFromInput:
        //   input=200k ($0.60), cached=400k ($0.12), output=400k ($6.00) -> total tokens = 1,000,000, cost = $6.72
        // Bucket 2 (unpriced): lmstudio qwen2.5-coder-32b:
        //   input=2,500,000, output=500,000 -> total tokens = 3,000,000
        let mixed = usdCatalog.summarize(buckets: [
            makeBucket(source: .claude, model: "claude-sonnet-4-5", input: 200_000, cachedInput: 400_000, output: 400_000),
            makeBucket(source: .lmstudio, model: "qwen2.5-coder-32b", input: 2_500_000, output: 500_000)
        ])
        XCTAssertEqual(mixed.pricedCount, 1)
        XCTAssertEqual(mixed.unpricedCount, 1)
        XCTAssertEqual(mixed.totalCount, 2)
        XCTAssertEqual(mixed.pricedTokens, 1_000_000)
        XCTAssertEqual(mixed.unpricedTokens, 3_000_000)
        XCTAssertEqual(mixed.unpricedShare, 0.75, accuracy: 1e-9)
        XCTAssertEqual(mixed.estimatedUSD ?? -1, 6.72, accuracy: 1e-9)
        XCTAssertEqual(mixed.convertedCost(using: usdCatalog) ?? -1, 6.72, accuracy: 1e-9)
        XCTAssertEqual(mixed.convertedCost(using: cnyCatalog) ?? -1, 6.72 * 7.2, accuracy: 1e-9)
        XCTAssertEqual(mixed.formatted(using: usdCatalog, locale: enUS), "$6.72")
        XCTAssertEqual(mixed.formatted(using: cnyCatalog, locale: enUS), "¥48.38")

        // Formatting edge cases
        XCTAssertEqual(usdCatalog.formatUSD(0.0, locale: enUS), "$0.00")
        XCTAssertEqual(cnyCatalog.formatUSD(0.0, locale: enUS), "¥0.00")
        XCTAssertEqual(usdCatalog.formatUSD(0.004, locale: enUS), "<$0.01")
        XCTAssertEqual(cnyCatalog.formatUSD(0.0005, locale: enUS), "<¥0.01")
        XCTAssertEqual(usdCatalog.formatUSD(0.01, locale: enUS), "$0.01")
        XCTAssertEqual(usdCatalog.formatUSD(12.48, locale: enUS), "$12.48")
        XCTAssertEqual(cnyCatalog.formatUSD(12.48, locale: enUS), "¥89.86")
        XCTAssertEqual(usdCatalog.formatUSD(999.999, locale: enUS), "$1,000.00")
        XCTAssertEqual(usdCatalog.formatUSD(1_234.56, locale: enUS), "$1,234.56")
        XCTAssertEqual(usdCatalog.formatUSD(.nan, locale: enUS), "—")
        XCTAssertEqual(usdCatalog.formatUSD(-1.0, locale: enUS), "—")
    }

    func testCustomPrefixPriorityAndConfigEdgeCases() throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        // 1) Custom boundary prefix longest-key-first + default CNY rate when rates omitted
        let customPrefixURL = dir.appendingPathComponent("custom-prefix.json")
        let customPrefixJSON = """
        {
          "currency": "CNY",
          "models": {
            "corp-coder": { "input": 1.0, "output": 2.0 },
            "corp-coder-pro": { "input": 3.0, "output": 6.0 }
          }
        }
        """
        try customPrefixJSON.write(to: customPrefixURL, atomically: true, encoding: .utf8)
        let prefixCatalog = PricingCatalog.load(configPath: customPrefixURL.path)
        XCTAssertNil(prefixCatalog.configLoadError)
        XCTAssertEqual(prefixCatalog.currency, .cny)
        XCTAssertEqual(prefixCatalog.exchangeRate, PricingCatalog.defaultCNYRate, accuracy: 1e-9)
        XCTAssertEqual(prefixCatalog.pricing(for: "corp-coder-pro-2026")?.inputPerMillion, 3.0)
        XCTAssertEqual(prefixCatalog.pricing(for: "corp-coder-mini")?.inputPerMillion, 1.0)
        XCTAssertNil(prefixCatalog.pricing(for: "corp-coder2"))

        // 2) Unsupported currency & non-object root fallback cleanly with diagnostics
        let badCurrencyURL = dir.appendingPathComponent("bad-currency.json")
        try #"{"currency": "EUR", "models": []}"#.write(to: badCurrencyURL, atomically: true, encoding: .utf8)
        let badCurrencyCatalog = PricingCatalog.load(configPath: badCurrencyURL.path)
        XCTAssertEqual(badCurrencyCatalog.currency, .usd)
        XCTAssertEqual(badCurrencyCatalog.exchangeRate, 1.0, accuracy: 1e-9)
        XCTAssertNotNil(badCurrencyCatalog.configLoadError)

        let arrayRootURL = dir.appendingPathComponent("array-root.json")
        try #"[1, 2, 3]"#.write(to: arrayRootURL, atomically: true, encoding: .utf8)
        let arrayRootCatalog = PricingCatalog.load(configPath: arrayRootURL.path)
        XCTAssertEqual(arrayRootCatalog.currency, .usd)
        XCTAssertNotNil(arrayRootCatalog.configLoadError)

        // 3) PricingConfigFile Codable decoding with omitted optional fields
        let decodedEmpty = try JSONDecoder().decode(PricingConfigFile.self, from: Data("{}".utf8))
        XCTAssertNil(decodedEmpty.currency)
        XCTAssertTrue(decodedEmpty.rates.isEmpty)
        XCTAssertTrue(decodedEmpty.models.isEmpty)
    }
}
