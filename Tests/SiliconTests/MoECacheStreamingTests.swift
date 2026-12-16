import Foundation
import Testing
@testable import SiliconCatalog
@testable import SiliconCore
@testable import SiliconHardware
@testable import SiliconPlanner
@testable import SiliconRuntime

/// A 38.7 GB M5 Max with a fast SSD: the machine DeepSeek V4.1 Flash was first run on.
private let m5Max = SystemProfile(
    chipName: "Apple M5 Max", generation: .m5, variant: .max, modelIdentifier: "Mac17,7",
    totalMemory: .gib(36), performanceCores: 6, efficiencyCores: 12, gpuCores: 32,
    neuralEngineCores: 16, diskTotal: .gib(2048), diskFree: .gib(640),
    memoryBandwidthGBps: 520, ssdReadMBps: 7000
)

private func mainlineBuild(moeCache: Bool) -> RuntimeInstallation {
    RuntimeInstallation(
        kind: .llamaCpp,
        executable: URL(fileURLWithPath: "/tmp/llama.cpp-b12973/llama-server"),
        version: "1.1.0-dev", hasExpertStreaming: false, hasMoECache: moeCache,
        source: .userPath
    )
}

private func deepseekInstall() -> InstalledModel {
    let entry = ModelCatalog.deepseekV4_1Flash
    let file = URL(fileURLWithPath: "/tmp/ds/DeepSeek-V4.1-Flash-1214-UD-IQ1_S-00001-of-00005.gguf")
    return InstalledModel(
        id: "deepseek-v4.1-flash@IQ1_S", name: entry.name, catalogID: entry.id,
        quantization: .iq1_S, format: .gguf, primaryFile: file, allFiles: [file],
        projectorFile: nil, sizeOnDisk: .gib(217), installedAt: Date(),
        shape: entry.shape, capabilities: entry.capabilities
    )
}

@Suite("MoE-cache expert streaming (mainline llama.cpp)")
struct MoECacheStreamingTests {

    @Test func catalogVariantNamesEveryShard() throws {
        let variant = try #require(ModelCatalog.deepseekV4_1Flash.variants.first)
        #expect(variant.quantization == .iq1_S)
        #expect(variant.allFiles.count == 5)
        #expect(variant.allFiles.last?.hasSuffix("-00005-of-00005.gguf") == true)
        #expect(ModelCatalog.entry(id: "deepseek-v4.1-flash") != nil)
    }

    @Test func plannerStreamsDeepSeekOnA36GBMac() throws {
        let configurator = AutoConfigurator(profile: m5Max)
        let recommendation = try #require(
            configurator.best(for: ModelCatalog.deepseekV4_1Flash, requireInteractive: false)
        )
        #expect(recommendation.configuration.expertStreaming != nil)
        // Too slow to recommend unprompted: it must never top the ranking.
        #expect(configurator.topPick()?.entry.id != ModelCatalog.deepseekV4_1Flash.id)
        #expect(recommendation.plan.verdict.isUsable)
        // Enough for the harness, and no more than the catalog allows.
        #expect(recommendation.configuration.contextLength == 32_768)
    }

    @Test func buildWithoutSlotsUsesTheMoECache() {
        var configuration = LoadConfiguration(contextLength: 32_768, kvCachePrecision: .q8_0)
        configuration.expertStreaming = ExpertStreamingConfiguration(slotCount: 64)
        configuration.microBatchSize = 10
        configuration.batchSize = 256
        let arguments = LlamaArguments(
            model: deepseekInstall(), configuration: configuration, port: 1,
            installation: mainlineBuild(moeCache: true)
        ).build()

        #expect(!arguments.contains("--moe-n-slots"))
        #expect(!arguments.contains("--no-mmap"))
        #expect(arguments.contains("--cpu-moe"))
        #expect(arguments.contains("--no-warmup"))
        #expect(consecutive(arguments, "--load-mode", "mmap"))
        #expect(consecutive(arguments, "--lazy-mode", "on"))
        // The slot pool's micro-batch rule does not apply to the cache.
        #expect(consecutive(arguments, "--ubatch-size", "2048"))
        #expect(consecutive(arguments, "--moe-cache-cpu-share", "1"))
        let index = try? #require(arguments.firstIndex(of: "--moe-cache-mib"))
        let mib = index.flatMap { Int(arguments[$0 + 1]) } ?? 0
        // 64 slots of ~263 MiB each, less the quarter kept for 2048-token compute buffers.
        #expect((12_000...13_000).contains(mib))
    }

    @Test func slotBuildKeepsTheProofOfConcept() {
        var configuration = LoadConfiguration()
        configuration.expertStreaming = ExpertStreamingConfiguration(slotCount: 64)
        configuration.microBatchSize = 8
        var both = mainlineBuild(moeCache: true)
        both.hasExpertStreaming = true
        let arguments = LlamaArguments(
            model: deepseekInstall(), configuration: configuration, port: 1, installation: both
        ).build()
        #expect(arguments.contains("--moe-n-slots"))
        #expect(!arguments.contains("--moe-cache-mib"))
    }

    @Test func moeCacheBuildPassesValidationAndSelection() throws {
        var configuration = LoadConfiguration(microBatchSize: 8)
        configuration.expertStreaming = ExpertStreamingConfiguration(slotCount: 64)
        let installation = mainlineBuild(moeCache: true)

        let problems = LlamaArguments(
            model: deepseekInstall(), configuration: configuration, port: 1,
            installation: installation
        ).validate()
        #expect(!problems.contains { $0.contains("cannot stream experts") })

        let selector = RuntimeSelector(available: [.llamaCpp: installation])
        #expect(try selector.select(model: deepseekInstall(), configuration: configuration)
            .kind == .llamaCpp)
    }

    @Test func buildWithNeitherIsRefused() {
        var configuration = LoadConfiguration(microBatchSize: 8)
        configuration.expertStreaming = ExpertStreamingConfiguration(slotCount: 64)
        let installation = mainlineBuild(moeCache: false)
        let selector = RuntimeSelector(available: [.llamaCpp: installation])
        #expect(throws: (any Error).self) {
            try selector.select(model: deepseekInstall(), configuration: configuration)
        }
    }

    private func consecutive(_ arguments: [String], _ flag: String, _ value: String) -> Bool {
        guard let index = arguments.firstIndex(of: flag), index + 1 < arguments.count
        else { return false }
        return arguments[index + 1] == value
    }
}
