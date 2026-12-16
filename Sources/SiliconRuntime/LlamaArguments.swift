import Foundation
import SiliconCatalog
import SiliconCore
import SiliconPlanner

/// Builds the `llama-server` command line from a plan.
///
/// This type is the reason the app can promise "never open Terminal": every flag a user would
/// otherwise have to research is derived here from the model's architecture and the machine's
/// memory. It is pure and synchronous so it can be unit-tested and shown to the user verbatim in
/// Advanced mode.
public struct LlamaArguments: Sendable {

    public var model: InstalledModel
    public var configuration: LoadConfiguration
    public var port: Int
    public var installation: RuntimeInstallation?
    /// Flags supplied by the user in Advanced mode, appended verbatim.
    public var extraArguments: [String]
    /// A chat template to use instead of the one baked into the model file.
    public var chatTemplateFile: URL?

    public init(
        model: InstalledModel, configuration: LoadConfiguration,
        port: Int, installation: RuntimeInstallation? = nil,
        extraArguments: [String] = [], chatTemplateFile: URL? = nil
    ) {
        self.model = model
        self.configuration = configuration
        self.port = port
        self.installation = installation
        self.extraArguments = extraArguments
        self.chatTemplateFile = chatTemplateFile
    }

    /// Splits a command-line string into arguments, honouring quotes so a path with a space
    /// survives. Typing `--chat-template "a b"` should not become three flags.
    public static func split(_ line: String) -> [String] {
        var arguments: [String] = []
        var current = ""
        var quote: Character?

        for character in line {
            if let active = quote {
                if character == active { quote = nil } else { current.append(character) }
            } else if character == "\"" || character == "'" {
                quote = character
            } else if character.isWhitespace {
                if !current.isEmpty { arguments.append(current); current = "" }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { arguments.append(current) }
        return arguments
    }

    /// True when expert streaming runs on mainline's MoE cache rather than the slot pool.
    var usesMoECache: Bool {
        configuration.expertStreaming != nil
            && installation?.hasExpertStreaming != true
            && installation?.hasMoECache == true
    }

    /// The slot pool's `ubatch x experts_used <= slots` rule shrinks the micro-batch to a
    /// handful of tokens. The MoE cache has no such rule, and each micro-batch touches nearly
    /// every expert, so prompt processing re-reads most of the experts from disk once per
    /// micro-batch: the bigger it is, the fewer passes. Measured on DeepSeek V4.1 Flash
    /// (M5 Max, 36 GB): 5.4 tok/s prefill at 512, 11.0 tok/s at 2048.
    static let moeCacheMicroBatch = 2048

    public func build() -> [String] {
        let microBatch = usesMoECache
            ? max(configuration.microBatchSize, Self.moeCacheMicroBatch)
            : configuration.microBatchSize
        let batch = max(configuration.batchSize, microBatch)
        var arguments: [String] = [
            "--model", model.primaryFile.path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--ctx-size", String(configuration.contextLength),
            "--batch-size", String(batch),
            "--ubatch-size", String(microBatch),
        ]

        // On Apple Silicon the GPU shares the same physical memory as the CPU, so there is no
        // reason to leave any layer behind. 999 is the idiomatic "all of them".
        arguments += ["--n-gpu-layers", configuration.gpuLayerFraction >= 1.0
            ? "999"
            : String(Int(Double(model.shape?.blockCount ?? 32) * configuration.gpuLayerFraction))]

        // Recent llama.cpp takes on/off/auto here; older builds accept the bare flag. "auto"
        // is safe on both because it is also a valid value for the newer parser.
        arguments += ["--flash-attn", configuration.flashAttention ? "on" : "off"]

        if configuration.kvCachePrecision != .f16 {
            arguments += [
                "--cache-type-k", configuration.kvCachePrecision.rawValue,
                "--cache-type-v", configuration.kvCachePrecision.rawValue,
            ]
        }

        if configuration.threads > 0 {
            // Only the performance cores are worth scheduling on; including efficiency cores
            // slows generation because the fast cores end up waiting at each barrier.
            arguments += ["--threads", String(configuration.threads)]
        }

        if let parallelSequences = configuration.parallelSequences {
            arguments += ["--parallel", String(parallelSequences)]
        }

        if let projector = model.projectorFile {
            arguments += ["--mmproj", projector.path]
        }

        // An adapter built into the graph at load; the base file stays untouched. The
        // scaled form is llama.cpp's own `FNAME:SCALE`, and 1.0 is the adapter as published.
        if let lora = model.loraFile {
            let scale = model.loraScale ?? 1.0
            arguments += scale == 1.0
                ? ["--lora", lora.path]
                : ["--lora-scaled", "\(lora.path):\(scale)"]
        }

        // Jinja templating enables the model's own chat template and tool-call grammar, which
        // is what makes function calling work without per-model special cases.
        arguments += ["--jinja"]

        // A replacement template, when one is chosen and actually on disk. It goes after
        // --jinja because it is the template that engine renders.
        if let chatTemplateFile,
           FileManager.default.fileExists(atPath: chatTemplateFile.path) {
            arguments += ["--chat-template-file", chatTemplateFile.path]
        }

        // The /slots endpoint is how the app asks "are you busy?" before an idle unload.
        // External clients such as the harness talk to the server directly, so the server
        // itself is the only party that knows whether a generation is in flight.
        arguments += ["--slots"]

        arguments += expertStreamingArguments()

        // Last, so a user can override anything above it — llama.cpp takes the final value
        // when a flag is repeated.
        arguments += extraArguments

        return arguments
    }

    /// Flags for running an MoE model whose experts do not all fit in memory.
    ///
    /// Two llama.cpp mechanisms do this. The proof of concept in ggml-org/llama.cpp#23324
    /// (`--moe-n-slots`) is used when the build has it; otherwise mainline's expert cache
    /// stands in, sized to the same memory the planner gave the slot pool.
    func expertStreamingArguments() -> [String] {
        guard let streaming = configuration.expertStreaming else { return [] }
        if installation?.hasExpertStreaming != true, installation?.hasMoECache == true {
            return moeCacheArguments(slotCount: streaming.slotCount)
        }
        var arguments = ["--moe-n-slots", String(streaming.slotCount)]

        // `--moe-n-layers` must always be sent, even though `--help` documents "0 = all layers".
        //
        // That default only holds for the *context* parameters, which llama.cpp normalises from
        // 0 to INT32_MAX. The model loader reads the un-normalised *model* parameter, and its
        // check is `layer_idx >= params.moe.n_layers` — so with the flag omitted every layer is
        // skipped for offload and the expert tensors load in full. Measured on Qwen3-Coder-30B:
        // 19 GB resident without the flag, 5.3 GB with it. The feature silently does nothing.
        let layerCount = streaming.layerCount > 0
            ? streaming.layerCount
            : (model.shape?.moe?.moeLayerCount ?? model.shape?.blockCount ?? 0)
        if layerCount > 0 {
            arguments += ["--moe-n-layers", String(layerCount)]
        }

        // Both are required by the proof of concept, and for good reason:
        //  --no-mmap   so expert tensors are never mapped into the address space up front,
        //              which is the whole point — the pool is allocated explicitly instead.
        //  --no-warmup so the warmup pass does not try to touch every expert and defeat the
        //              slot pool by OOMing before the first real token.
        arguments += ["--no-mmap", "--no-warmup"]
        return arguments
    }

    /// The mainline equivalent of a `slotCount`-expert pool.
    ///
    ///  --cpu-moe            expert weights stay in host buffers, which with mmap means they
    ///                       stay in the file and the OS pages them in on demand;
    ///  --moe-cache-mib      a GPU-side LRU of the hot experts, sized to the slot pool;
    ///  --load-mode mmap     so 100+ GB of experts are mapped rather than read at load;
    ///  --lazy-mode on       per-layer embedding tables (DeepSeek V4.1's 100 GB Engram) are
    ///                       read a row at a time instead of being kept resident;
    ///  -ot …=CPU            those tables must live in a host buffer for lazy reads to apply;
    ///                       the pattern matches nothing on models without them;
    ///  --moe-cache-cpu-share 1
    ///                       once the cache is full, misses are computed on the CPU straight
    ///                       from the page cache instead of being copied to the GPU first.
    ///                       Unified memory makes the copy pure overhead; measured on
    ///                       DeepSeek V4.1 Flash it doubled prefill with no loss in generation;
    ///  --no-warmup          warmup touches every expert, which would read the whole file.
    func moeCacheArguments(slotCount: Int) -> [String] {
        let perSlot = model.shape.map {
            MemoryPlanner.weightBytes(
                MemoryPlanner.parametersPerExpertSlot($0), model.quantization
            )
        } ?? .zero
        let poolMiB = Int(perSlot.rawValue / 1_048_576) * max(slotCount, 1)
        // The planner sized the pool for the slot patch's few-token micro-batch. This mode
        // runs 2048-token batches, whose compute buffers the planner's estimate does not
        // capture for wide architectures; a quarter of the pool goes to them instead.
        // Measured on DeepSeek V4.1 Flash, 36 GB M5 Max, 32K context: the full 20.5 GB pool
        // fails every request with Metal's "Compute error"; 16 GB serves normally.
        let cacheMiB = max(1024, poolMiB * 3 / 4)
        return [
            "--cpu-moe",
            "--moe-cache-mib", String(cacheMiB),
            "--moe-cache-cpu-share", "1",
            "--load-mode", "mmap",
            "--lazy-mode", "on",
            "--override-tensor", "per_layer_token_embd\\.weight=CPU",
            "--no-warmup",
        ]
    }

    /// The command exactly as it will be run, for display in Advanced mode and for bug reports.
    public func displayCommand(executable: URL) -> String {
        ([executable.path] + build())
            .map { $0.contains(" ") ? "\"\($0)\"" : $0 }
            .joined(separator: " ")
    }

    /// Validates the configuration against constraints the runtime itself enforces, so the user
    /// sees a clear message instead of a crashed subprocess.
    public func validate() -> [String] {
        var problems: [String] = []

        if let parallelSequences = configuration.parallelSequences, parallelSequences <= 0 {
            problems.append("Parallel sequence count must be at least 1.")
        }

        if let streaming = configuration.expertStreaming {
            guard let moe = model.shape?.moe else {
                problems.append("Expert streaming only applies to mixture-of-experts models.")
                return problems
            }
            if !usesMoECache, !streaming.satisfiesConstraint(
                microBatch: configuration.microBatchSize,
                expertsUsedPerToken: moe.expertsUsedPerToken
            ) {
                let maximum = ExpertStreamingConfiguration.maximumMicroBatch(
                    slotCount: streaming.slotCount, expertsUsedPerToken: moe.expertsUsedPerToken
                )
                problems.append(
                    "Micro-batch \(configuration.microBatchSize) exceeds what a "
                    + "\(streaming.slotCount)-slot pool can hold. Lower it to \(maximum) or fewer, "
                    + "or raise the slot count."
                )
            }
            if streaming.slotCount > moe.expertCount {
                problems.append(
                    "Slot count \(streaming.slotCount) is larger than the model's "
                    + "\(moe.expertCount) experts — the extra slots would do nothing."
                )
            }
            if let installation, !installation.canStreamExperts {
                problems.append(
                    "The installed llama.cpp build has neither --moe-n-slots nor "
                    + "--moe-cache-mib, so it cannot stream experts from disk."
                )
            }
        }

        if !usesMoECache, configuration.microBatchSize > configuration.batchSize {
            problems.append("Micro-batch cannot exceed batch size.")
        }
        // Flags the app already owns would be set twice, and the user's value would win in a
        // way they probably did not intend.
        let managed: Set<String> = [
            "--model", "-m", "--port", "--host", "--ctx-size", "-c",
            "--n-gpu-layers", "-ngl", "--moe-n-slots", "--moe-n-layers",
        ]
        let conflicts = extraArguments.filter { managed.contains($0) }
        if !conflicts.isEmpty {
            problems.append(
                "\(conflicts.joined(separator: ", ")) is already set by the settings above. "
                + "Remove it from the extra arguments."
            )
        }
        if let shape = model.shape, configuration.contextLength > shape.trainingContextLength * 4 {
            problems.append(
                "Context \(configuration.contextLength) is far beyond the model's trained "
                + "\(shape.trainingContextLength); quality will degrade badly."
            )
        }
        return problems
    }
}

/// Builds the `mlx_lm.server` command line.
public struct MLXArguments: Sendable {
    public var model: InstalledModel
    public var configuration: LoadConfiguration
    public var port: Int

    public init(model: InstalledModel, configuration: LoadConfiguration, port: Int) {
        self.model = model
        self.configuration = configuration
        self.port = port
    }

    public func build() -> [String] {
        // MLX takes a model directory rather than a single weights file.
        [
            "--model", model.primaryFile.deletingLastPathComponent().path,
            "--host", "127.0.0.1",
            "--port", String(port),
            "--max-tokens", String(configuration.contextLength),
        ]
    }
}
