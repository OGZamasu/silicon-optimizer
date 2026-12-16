import Foundation
import Testing
@testable import SiliconCatalog
@testable import SiliconCore
@testable import SiliconHardware
@testable import SiliconUI

/// Models added from Hugging Face have no catalog entry, so their load configuration comes
/// from the app's own context ladder rather than the AutoConfigurator's. That ladder used to
/// stop at 32K, leaving a small imported coder at a quarter of the window it could afford.
@MainActor
@Suite("Imported model context")
struct ImportedModelContextTests {

    /// A 128 GB Mac, so the verdict cannot hinge on what else this test machine has open.
    private static let roomyMac = SystemProfile(
        chipName: "Apple M5 Max", generation: .m5, variant: .max, modelIdentifier: "Mac17,7",
        totalMemory: .gib(128), performanceCores: 6, efficiencyCores: 12, gpuCores: 40,
        neuralEngineCores: 16, diskTotal: .gib(2048), diskFree: .gib(640),
        memoryBandwidthGBps: 614, ssdReadMBps: 7000
    )

    /// The header shape of Jackrong's DeepSeek V4.1 Flash distill of Qwen3.5-9B (`qwen35`).
    private static func importedDistill(trainingContext: Int = 262_144) -> InstalledModel {
        let file = URL(fileURLWithPath: "/tmp/imported/Distill-Qwen-9B-Q4_K_M.gguf")
        let shape = ModelShape(
            totalParameters: 9_197_093_888, blockCount: 33, embeddingLength: 4096,
            feedForwardLength: 12288, headCount: 16, headCountKV: 4,
            trainingContextLength: trainingContext, vocabSize: 152_064, headDimension: 256,
            hybrid: HybridAttention(
                fullAttentionLayers: 8, linearAttentionLayers: 24, mtpLayers: 1,
                recurrentStateElementsPerLayer: 548_864
            )
        )
        return InstalledModel(
            id: "hf:example/Distill-Qwen-9B-GGUF@Q4_K_M", name: "Distill 9B",
            catalogID: "hf:example/Distill-Qwen-9B-GGUF", quantization: .q4_K_M, format: .gguf,
            primaryFile: file, allFiles: [file], projectorFile: nil,
            sizeOnDisk: Bytes(5_780_090_880), installedAt: Date(), shape: shape,
            capabilities: [.reasoning, .coding, .toolCalling]
        )
    }

    @Test func anImportedModelGetsTheSameCeilingAsTheCatalog() {
        let app = AppModel(settings: .init())
        app.profile = Self.roomyMac
        #expect(app.defaultConfiguration(for: Self.importedDistill()).contextLength == 131_072)
    }

    @Test func theLadderNeverExceedsWhatTheModelWasTrainedOn() {
        let app = AppModel(settings: .init())
        app.profile = Self.roomyMac
        let short = Self.importedDistill(trainingContext: 40_960)
        #expect(app.defaultConfiguration(for: short).contextLength == 40_960)
    }
}
