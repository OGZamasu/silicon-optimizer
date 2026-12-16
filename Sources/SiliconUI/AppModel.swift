import AVFoundation
import Foundation
import Observation
import SiliconCatalog
import SiliconControl
import SiliconCore
import SiliconHardware
import SiliconPlanner
import SiliconRuntime
import SwiftUI

/// The application's single source of truth.
///
/// Everything that touches the filesystem, the network or a child process lives behind an actor;
/// this type is the main-actor façade that SwiftUI observes. Keeping the boundary in one place is
/// what makes the concurrency story simple enough to reason about.
@MainActor
@Observable
public final class AppModel {

    // MARK: - Hardware

    public internal(set) var profile: SystemProfile
    public private(set) var metrics = SystemMetrics()
    /// Rolling window for the dashboard graphs, newest last.
    public private(set) var history: [SystemMetrics] = []

    static let historyLength = 120        // two minutes at one sample per second

    // MARK: - Library

    public internal(set) var installedModels: [InstalledModel] = []
    public internal(set) var libraryError: String?
    public private(set) var downloads: [String: DownloadTask] = [:]

    private let library = ModelLibrary()

    // MARK: - Runtime

    public private(set) var runtimeState: RuntimeState = .idle
    public private(set) var loadedModel: InstalledModel?
    public private(set) var activeConfiguration: LoadConfiguration?
    public internal(set) var selector = RuntimeSelector(available: [:])
    public internal(set) var lastGeneration: GenerationMetrics?
    public private(set) var runtimeLog: String = ""
    /// What was loaded before the most recent unload — idle timeout or otherwise — so the
    /// exact same model and settings (context length included) can be brought back with one
    /// click rather than reconfigured from scratch. Cleared once something is loaded again;
    /// this describes a gap, not a history.
    public private(set) var lastLoaded: (model: InstalledModel, configuration: LoadConfiguration)?

    // MARK: - Benchmark

    public internal(set) var benchmarkPhase: BenchmarkRunner.Phase?
    public internal(set) var benchmarkReport: BenchmarkRunner.Report?
    public internal(set) var benchmarkFindings: [BenchmarkRunner.Finding] = []
    /// Correction applied to speed predictions, learned from a benchmark on this machine.
    /// Correction learned for one model, or 1.0 when it has never been benchmarked.
    public func calibration(for model: InstalledModel) -> Double {
        settings.speedCalibrations[model.catalogID ?? model.id] ?? 1.0
    }

    private var runtime: (any InferenceRuntime)?

    /// The load under way, from the moment it is asked for until it has an ending. An unload
    /// or a newer load marks it interrupted, which is how the load itself — and whoever
    /// asked for it — finds out that it was stopped on purpose.
    private var loadInProgress: LoadAttempt?
    /// Loads stopped before they finished, newest first. See
    /// `ControlAPI.Status.interruptedLoads`.
    public private(set) var interruptedLoads: [InterruptedLoad] = []
    /// Where a failed load leaves its account for `/status`. The shared recorder in the app;
    /// a test hands in its own, as the runtimes' own tests do, so it cannot read another
    /// suite's failures.
    @ObservationIgnored var loadFailures: LoadFailureRecorder = .shared
    /// Builds the runtime a load runs on, when a test wants a say: one wired to its own
    /// arbiter and recorder, pointed at a fake server on disk. Nil in the app, which uses
    /// the selector's.
    @ObservationIgnored
    var makeRuntime: (@MainActor (RuntimeSelector.Selection) -> any InferenceRuntime)?
    /// Where `trellisBaseDirectory` looks for the 3D engines: this Mac's home folder and
    /// disks in the app, a temporary tree under a test.
    @ObservationIgnored
    var trellisSearchRoots: @MainActor () -> (home: URL, disks: [URL]) = {
        (FileManager.default.homeDirectoryForCurrentUser, Settings.localDiskRoots())
    }
    /// How long a search that found nothing stands before the next one, so a Mac without the
    /// engines is not searched on every redraw of the 3D tab.
    @ObservationIgnored var trellisSearchInterval: Duration = .seconds(15)
    @ObservationIgnored private var trellisSearchMiss: (at: ContinuousClock.Instant, fallback: URL)?

    /// User-supplied llama.cpp flags from Advanced mode, applied to the next load.
    public private(set) var extraArguments: [String] = []

    public func setExtraArguments(_ line: String) {
        extraArguments = LlamaArguments.split(line)
    }

    /// The live runtime, for the control API to send prompts through.
    var activeRuntime: (any InferenceRuntime)? { runtime }

    // MARK: - Harness chat

    /// State of the DeepSeek Harness sidecar that serves the agentic chat.
    public internal(set) var harnessState: RuntimeState = .idle
    var harnessRuntime: HarnessRuntime?
    var harnessLifecycleGeneration = 0
    /// Ports for this app session, resolved once from the persisted choice after checking it
    /// is still free — a crashed predecessor can leave a squatter on it.
    var resolvedHarnessPorts: (web: Int, inference: Int)?
    /// The harness process id, kept here so app termination can reach it synchronously.
    var harnessProcessID: Int32?
    var harnessTerminationRegistered = false

    // MARK: - Model gateway

    /// The loopback server that lists every model this app can reach and routes external
    /// harness requests to whichever machine serves the one they named.
    var gatewayServer: GatewayServer?
    /// Full per-launch model/cloud authority, passed only to managed sidecars and the
    /// owner-readable discovery file.
    let gatewayToken = UUID().uuidString
    /// Browser-visible capability limited by GatewayServer to media and UI helper routes.
    let gatewayUIToken = UUID().uuidString
    /// The gateway's request ledger — what the Fleet tab shows.
    var gatewayLedger: GatewayLedger?

    // Swarm pairing (Bluetooth-style membership; see AppModel+SwarmPairing)
    var pairingServer: PairingServer?
    var pairingAddress: String?
    var pairingRequest: PendingPairing?
    var pairingDelivered = false
    var pairingPollTask: Task<Void, Never>?
    enum PairingApprovalState: Equatable {
        case idle
        case minting(String)
        case cancelling(String)
        case committing(String)
        case committed(String)
    }
    var pairingApprovalState: PairingApprovalState = .idle
    var pairingApprovalTask: Task<Void, Never>?
    var pairingStopTask: Task<Void, Never>?
    var pairingApprovalAdmin: String?
    struct PairingCleanupNeeded {
        var clientName: String
        var peers: [SwarmPeer]
        var admin: String?
    }
    var pairingCleanupNeeded: PairingCleanupNeeded?
    /// The code shown on the joiner's screen while awaiting the owner's decision.
    var joinCode: String?

    /// Context sizes chosen for stopped node models — applied on the next explicit
    /// Start, never by auto-starting the model (picking a size is a preference, not a
    /// launch command).
    var pendingNodeContext: [String: Int] = [:]
    /// Set before any credentials are delivered when one or more nodes cannot mint the
    /// joiner's individual key. The owner can retry or deny; the admin token is never used
    /// as a compatibility fallback.
    var pairingApprovalError: String?
    /// Peers already asked for this Mac's own client token this run.
    var clientTokenAttempted: Set<String> = []
    /// Resolved once per session from the persisted choice, like the harness ports.
    var resolvedGatewayPort: Int?
    /// Gateway-triggered local loads run one at a time through here.
    var gatewayEnsureTask: Task<Void, Never>?

    // MARK: - Cloud providers

    /// Bring-your-own-key remote providers. Loaded from its own file, never from settings:
    /// empty means the cloud does not exist as far as the rest of the app is concerned.
    public internal(set) var cloudCredentials: CloudCredentials = CloudCredentials.load()
    /// What each configured key can actually reach, asked of the provider rather than
    /// compiled in. Empty until the first refresh answers.
    public internal(set) var cloudModels: [CloudModel] = []
    /// Set while a refresh is in flight, so the settings pane can say so.
    public internal(set) var cloudRefreshing = false
    /// The last refresh failure, in the provider's own words, or nil.
    public internal(set) var cloudRefreshError: String?

    // MARK: - Qwen Code chat

    /// State of the Qwen Code sidecar behind the Chat tab's Qwen engine.
    public internal(set) var qwenState: RuntimeState = .idle
    var qwenRuntime: QwenCodeRuntime?
    var qwenLifecycleGeneration = 0
    var resolvedQwenPort: Int?
    var qwenProcessID: Int32?
    var qwenTerminationRegistered = false

    // MARK: - Codex chat

    /// State of the Codex sidecar behind the Chat tab's Codex engine.
    public internal(set) var codexState: RuntimeState = .idle

    // Pi engine (see AppModel+Pi)
    public enum PiEngineState: Equatable {
        case idle, starting(String), ready, stopping, failed(String)
    }
    public internal(set) var piState: PiEngineState = .idle
    public internal(set) var piItems: [PiItem] = []
    public internal(set) var piBusy = false
    public internal(set) var piCurrentModel: String?
    var piRuntime: PiRuntime?
    var piEventTask: Task<Void, Never>?
    /// Which start of Pi a runtime state belongs to; see `applyPiRuntimeState`.
    var piLifecycleGeneration = 0
    var piStreamingItem: PiItem?
    var piThinkingItem: PiItem?

    // Agent bridges: other AIs on this Mac and their connect state
    // (see AppModel+AgentBridge)
    public internal(set) var agentBridgeRows: [AgentBridge.Row] = []
    public internal(set) var agentBridgeBusy: AgentBridge.Client?
    public internal(set) var agentBridgeNotes: [String: String] = [:]

    // OpenMontage: the video studio this app plugs into (see AppModel+OpenMontage)
    public internal(set) var openMontageStatus: OpenMontageLink.Status = .notInstalled
    /// The step under way, or nil when idle. Doubles as the busy flag.
    public internal(set) var openMontageStage: String?
    public internal(set) var openMontageNote: String?

    // The Swarm page's People panel (see AppModel+SwarmPairing)
    internal(set) var swarmMembers: [SwarmMember] = []
    internal(set) var swarmMembersLoaded = false
    var codexRuntime: CodexRuntime?
    /// Which start or stop the Codex callbacks belong to. Bumped by each one, so a stop
    /// that finishes late cannot mark a newer session idle.
    var codexLifecycleGeneration = 0
    /// The rendered conversation: agent prose, commands, file changes, tool calls.
    public internal(set) var codexItems: [CodexChatItem] = []
    /// Approvals Codex is waiting on, oldest first.
    public internal(set) var codexApprovals: [CodexApproval] = []
    var codexThreadID: String?
    /// Whether a turn is streaming right now (drives the stop button and the input state).
    public internal(set) var codexTurnActive = false
    /// Running token totals for the thread, human-formatted.
    public internal(set) var codexTokenLabel: String?
    var codexProcessID: Int32?
    var codexTerminationRegistered = false

    // MARK: - Chat

    public var conversations: [Conversation] = [] {
        didSet { scheduleConversationSave() }
    }
    public var folders: [ConversationFolder] = [] {
        didSet { scheduleConversationSave() }
    }
    public var selectedConversationID: Conversation.ID?
    /// Filter applied to the conversation list.
    public var conversationSearch = ""

    // MARK: - Settings

    public var settings = Settings()

    // MARK: - Credentials

    /// Whether the credential comes from the user's Keychain, as in the running app, or arrived
    /// with injected settings, as in tests and previews, which must never reach for it.
    private let readsCredentialsFromKeychain: Bool
    /// Where Hugging Face's own rules put the hub cache for a child that inherits this app's
    /// environment — MFLUX, when no library is set. A scratch directory under injected
    /// settings; see `init`.
    @ObservationIgnored var fallbackHuggingFaceHub: URL

    /// The Keychain read in flight, so work that needs the token can wait for it rather than
    /// run without one.
    private var credentialLoad: Task<Void, Never>?

    /// Fetches the Hugging Face token off the main thread.
    ///
    /// `Settings.load()` leaves the credential behind on purpose. A freshly built app carries a
    /// new code identity, so its first Keychain read puts up a consent dialog, and reading on
    /// the main thread at launch parked the whole app behind it: no window, no control server,
    /// no handshake file, so the bundled MCP reported the app not running until the dialog was
    /// answered. The read now happens on a background thread while the app comes up, and the
    /// token lands in `settings` when the Keychain answers.
    func loadHuggingFaceToken() {
        guard readsCredentialsFromKeychain, !settings.isHuggingFaceTokenResolved,
              credentialLoad == nil
        else { return }
        let legacyToken = settings.huggingFaceToken
        credentialLoad = Task { [weak self] in
            let resolution = await withCheckedContinuation { continuation in
                // A GCD thread rather than the cooperative pool: this call can sit behind the
                // consent dialog for as long as the user leaves it, and Swift's pool is not
                // sized to lose a thread that way.
                DispatchQueue.global(qos: .userInitiated).async {
                    continuation.resume(
                        returning: Settings.resolveHuggingFaceToken(migrating: legacyToken)
                    )
                }
            }
            self?.adoptHuggingFaceToken(resolution)
        }
    }

    private func adoptHuggingFaceToken(_ resolution: Settings.HuggingFaceTokenResolution) {
        // A token typed into Settings while the Keychain was still deciding wins over the
        // stored one.
        guard case .token(let token) = resolution, !settings.isHuggingFaceTokenResolved
        else { return }
        let hadLegacyCopy = !settings.huggingFaceToken.isEmpty
        settings.huggingFaceToken = token
        // The document's plaintext copy is redundant now that the Keychain holds the token;
        // saving redacts it.
        if hadLegacyCopy { settings.save() }
    }

    /// The Hugging Face token once the Keychain has answered, or nil when there is none.
    ///
    /// Fetches from Hugging Face take the token from here rather than from `settings`, so a
    /// download started in the moments before the Keychain answers waits for the token instead
    /// of running anonymously and failing on a gated repository.
    public func huggingFaceToken() async -> String? {
        await credentialLoad?.value
        let token = settings.huggingFaceToken
        return token.isEmpty ? nil : token
    }

    // MARK: - ElevenLabs

    /// Key store, transport, client and account (see AppModel+ElevenLabs). The Keychain and
    /// the network only in the running app; under injected settings, memory and a transport
    /// that refuses everything, so no test can reach either.
    @ObservationIgnored lazy var elevenLabsLink: ElevenLabsLink =
        readsCredentialsFromKeychain ? .live(registry: eventMediaRegistry) : .inert()
    /// The ElevenLabs pane's session state (see ElevenLabsPaneState). Here rather than in the
    /// pane's views so results and the voices list survive a trip to another tab; the
    /// remembered section is written to the owner's preferences only in the running app.
    @ObservationIgnored lazy var elevenLabsPane = ElevenLabsPaneState(
        defaults: readsCredentialsFromKeychain ? .standard : nil,
        client: { [weak self] in self?.elevenLabsClient }
    )

    /// FreeVideo receipts and connection settings belong to this app instance. Injected
    /// settings keep tests independent of the user's saved files and running engine.
    @ObservationIgnored lazy var freeVideoStudio = FreeVideoStudio(
        storageURL: readsCredentialsFromKeychain ? FreeVideoStudioStore.applicationURL : nil
    )

    // MARK: - UI state

    /// The tab on screen, restored from last launch so reopening the window lands
    /// where the work was left.
    public var selectedTab: Tab = .dashboard {
        didSet {
            // A place that is not listed cannot be selected — not by a restored launch, a
            // link or a route that names it — so the selection stays where it was.
            if !selectedTab.isOffered(elevenLabsLinked: elevenLabsLinked) {
                selectedTab = oldValue.isOffered(elevenLabsLinked: elevenLabsLinked) ? oldValue : .settings
                return
            }
            guard selectedTab != oldValue, settings.lastTab != selectedTab.rawValue else { return }
            settings.lastTab = selectedTab.rawValue
            // Only the running app's: a model built for a test must not write preferences.
            if readsCredentialsFromKeychain { settings.save() }
        }
    }
    public var alert: AlertContent?
    /// Sidebar visibility for the main window, so the harness chat can take the whole
    /// window over and give it back.
    public var chatColumnVisibility: NavigationSplitViewVisibility = .all

    public enum Tab: String, CaseIterable, Identifiable, Hashable {
        case dashboard = "Dashboard"
        case models = "Models"
        case chat = "Chat"
        case images = "Images"
        case threeD = "3D"
        case audio = "Audio"
        case video = "Video"
        case swarm = "Swarm"
        case cloud = "Cloud"
        /// Listed only while an ElevenLabs key is linked: see `isOffered`.
        case elevenLabs = "ElevenLabs"
        case decisions = "Decisions"
        case settings = "Settings"

        public var id: String { rawValue }

        /// The order the menu bar offers these in: chat first, because that is what the
        /// menu is usually opened for, then the rest as the sidebar lists them. Settings is
        /// left out — it sits below the divider with Quit.
        ///
        /// Built from `allCases` rather than written out, because the hand-written version
        /// of this list was already missing Cloud by the time anyone looked.
        ///
        /// ElevenLabs is left out while no key is linked, as it is from the sidebar.
        public static func menuOrder(elevenLabsLinked: Bool) -> [Tab] {
            [.chat] + sidebarOrder(elevenLabsLinked: elevenLabsLinked)
                .filter { $0 != .chat && $0 != .settings }
        }

        /// The places the sidebar lists: every case, less the ones not on offer. Anything
        /// that lists places builds from this rather than from `allCases`.
        public static func sidebarOrder(elevenLabsLinked: Bool) -> [Tab] {
            allCases.filter { $0.isOffered(elevenLabsLinked: elevenLabsLinked) }
        }

        /// Whether this place exists right now. The ElevenLabs pane is only a place while a
        /// key is linked; without one, Settings is where it is connected.
        public func isOffered(elevenLabsLinked: Bool) -> Bool {
            self != .elevenLabs || elevenLabsLinked
        }

        public var systemImage: String {
            switch self {
            case .dashboard: "gauge.with.dots.needle.67percent"
            case .models: "square.stack.3d.up"
            case .chat: "bubble.left.and.bubble.right"
            case .images: "photo.on.rectangle.angled"
            case .threeD: "cube.transparent"
            case .audio: "waveform"
            case .video: "film"
            case .swarm: "point.3.connected.trianglepath.dotted"
            case .cloud: "cloud"
            case .elevenLabs: "waveform.and.mic"
            case .decisions: "arrow.triangle.branch"
            case .settings: "gearshape"
            }
        }
    }

    public struct AlertContent: Identifiable {
        public let id = UUID()
        public var title: String
        public var message: String
        /// When set, the alert offers this as a second button that opens `linkURL` —
        /// for errors whose fix lives on a web page, like a Hugging Face licence gate.
        public var linkTitle: String?
        public var linkURL: URL?
    }

    // MARK: - Image generation

    public internal(set) var imageRuntime: RuntimeInstallation?
    public internal(set) var imageState: RuntimeState = .idle
    /// Every image generated this session, newest first. Nothing is pruned — each one is already
    /// on disk in the configured output directory, so keeping the in-memory list around too is
    /// just what makes the gallery scrollable instead of showing only the latest.
    public internal(set) var generatedImages: [ImageResult] = []
    /// Set when an image had to be written somewhere other than the configured directory.
    public internal(set) var imageOutputWarning: String?
    public internal(set) var imageProgress: (step: Int, total: Int)?
    public var imagePrompt = ""
    public var imageConfiguration = ImageConfiguration()

    /// One prompt submitted for generation, either running now or waiting its turn.
    ///
    /// Captured at submit time rather than read live off `imagePrompt`/`imageConfiguration`, so
    /// editing the composer to queue up the next image does not retroactively change a job that
    /// is already queued or running.
    public struct ImageJob: Identifiable {
        public let id = UUID()
        public var prompt: String
        public var configuration: ImageConfiguration
        public var modelID: String
        public var modelName: String
        /// A control-API caller's seed. The composer has no seed field, so its jobs have none.
        public var seed: Int?
        /// A control-API caller that said the prompt must not leave this Mac. Nil follows the
        /// Settings choice of where images render, as the composer's jobs always have.
        public var localOnly: Bool?
        /// Who is waiting for the result: nobody for the composer's own jobs, whose outcome
        /// is on screen; a control-API call for the jobs it queued, which answers with it.
        var waiter: RenderWaiter<QueuedImage>?
        /// Whether whoever asked for it may spend the owner's money: `PaidLanes.allowed` where
        /// the job was made — false inside a swarm node's request, true for the owner.
        ///
        /// Carried on the job because the task that runs it is started by whichever job
        /// finished before it, and a task keeps its creator's task-locals: without this, a
        /// peer's render would shut the paid lanes for the owner's next one, and the owner's
        /// would open them for the peer's.
        var paidLanesAllowed = PaidLanes.allowed
    }

    /// Jobs waiting for the current generation to finish. Only one MFLUX process runs at a time —
    /// concurrent runs would fight over the same memory budget the plan is checked against.
    public internal(set) var imageQueue: [ImageJob] = []
    public internal(set) var currentImageJob: ImageJob?
    /// How image jobs ended, for `/events`: the ones the watcher has not read yet, and the
    /// latest. See `RenderEnding` and `takeEndings`.
    @ObservationIgnored var imageEndings: [RenderEnding] = []
    /// Switching model adopts that model's step count.
    ///
    /// These are not interchangeable numbers: schnell is distilled to finish in 4 steps and klein
    /// expects 8, so carrying a step count across a model switch quietly produces a worse image
    /// than the model is capable of. An explicit change to the stepper still stands until the
    /// next switch.
    ///
    /// Defaults to klein-4B rather than schnell: schnell is gated on Hugging Face and peaks at
    /// around 35 GB at 1024x1024, so it is the wrong thing to greet anyone with.
    public var selectedDiffusionModel: String = DiffusionCatalog.flux2Klein4B.id {
        didSet {
            guard selectedDiffusionModel != oldValue,
                  let entry = DiffusionCatalog.entry(id: selectedDiffusionModel) else { return }
            imageConfiguration.steps = entry.shape.defaultSteps
            // Where low-memory mode tiles the decode, it is what decides whether a render fits,
            // so the switch adopts the recommendation's choice rather than the last model's.
            if entry.shape.lowMemoryDecodeTileMegapixels != nil {
                imageConfiguration.lowRAM = recommendedImageConfiguration(for: entry).lowRAM
            }
        }
    }

    private var imageTask: Task<Void, Never>?
    /// The runtime actually running `currentImageJob`, kept so `cancelImage()` can terminate the
    /// child process rather than merely stop listening to it — otherwise a stopped job's mflux
    /// process would keep running unseen while the next queued job starts a second one alongside
    /// it, fighting over the same memory budget.
    private var activeImageRuntime: (any ImageRuntime)?
    private var activeNodeImageRuntime: NodeImageRuntime?
    private var imageWasCancelled = false
    /// Builds the runtime a local image job runs on. Tests swap this for one that renders
    /// nothing, so the queue's rules can be checked without MFLUX or a model.
    @ObservationIgnored var makeImageRuntime: @MainActor (AppModel) -> any ImageRuntime = {
        MFluxRuntime(
            installation: $0.imageRuntime, huggingFaceToken: $0.settings.huggingFaceToken,
            hubCache: $0.settings.resolvedEngineCacheDirectory, hub: $0.imageModelHub
        )
    }

    public var isGeneratingImage: Bool { imageTask != nil }

    // MARK: - Image model installation

    @Observable
    public final class ImageDownloadTask: Identifiable {
        public let id: String
        public var entry: DiffusionEntry
        public var progress: ModelDownloader.Progress?
        public var error: String?
        var task: Task<Void, Never>?

        init(entry: DiffusionEntry) {
            self.id = entry.id
            self.entry = entry
        }
    }

    public private(set) var imageDownloads: [String: ImageDownloadTask] = [:]
    /// Bumped when an install finishes, to re-run the installed checks, which hit the filesystem.
    public private(set) var imageLibraryVersion = 0

    public func isImageModelInstalled(_ entry: DiffusionEntry) -> Bool {
        _ = imageLibraryVersion
        return DiffusionInstaller.isInstalled(entry, hub: imageModelHub)
    }

    public func installedImageModelSize(_ entry: DiffusionEntry) -> Bytes {
        _ = imageLibraryVersion
        return DiffusionInstaller.installedSize(entry.repository, hub: imageModelHub)
    }

    /// The hub cache image models are downloaded into, found in and removed from: the one
    /// MFLUX reads. `hub` in the library's engine cache when a library is set — MFLUX is run
    /// with `HF_HOME` there — and otherwise `fallbackHuggingFaceHub`.
    var imageModelHub: URL {
        settings.resolvedEngineCacheDirectory.map { HuggingFaceHub.directory(home: $0) }
            ?? fallbackHuggingFaceHub
    }

    /// Downloads into the cache MFLUX is run against (`MFluxRuntime`'s `hubCache`), so the
    /// first render finds what was installed rather than fetching it again.
    private func imageInstaller() -> DiffusionInstaller? {
        guard let mflux = (imageRuntime ?? MFluxRuntime.locate())?.executable,
              let hf = DiffusionInstaller.locate(besideMFlux: mflux) else { return nil }
        let token = settings.huggingFaceToken.isEmpty ? nil : settings.huggingFaceToken
        return DiffusionInstaller(
            executable: hf, token: token, home: settings.resolvedEngineCacheDirectory,
            hub: imageModelHub
        )
    }

    public func installImageModel(_ entry: DiffusionEntry) {
        guard imageDownloads[entry.id] == nil else { return }
        guard let installer = imageInstaller() else {
            alert = AlertContent(
                title: "Cannot download image models",
                message: DiffusionInstaller.InstallError.toolMissing.localizedDescription
            )
            return
        }

        let download = ImageDownloadTask(entry: entry)
        imageDownloads[entry.id] = download

        let adapterFiles = entry.adapter.map { _ in
            DiffusionAdapterFiles(locks: imageAdapterLocks, hub: imageModelHub)
        }

        download.task = Task { [weak self] in
            do {
                // For an adapter entry this is its base's weights, which it cannot run without.
                try await installer.download(entry) { progress in
                    Task { @MainActor in self?.imageDownloads[entry.id]?.progress = progress }
                }
                // Then the one adapter file, checked against its reviewed digest.
                if let adapter = entry.adapter, let adapterFiles {
                    let variant = adapter.defaultVariant
                    try await adapterFiles.prepare(variant, of: adapter) { received, expected in
                        Task { @MainActor in
                            self?.imageDownloads[entry.id]?.progress = ModelDownloader.Progress(
                                bytesReceived: received, bytesExpected: expected,
                                bytesPerSecond: 0, currentFile: variant.file,
                                fileIndex: 0, fileCount: 1
                            )
                        }
                    }
                }
                guard let self else { return }
                self.imageLibraryVersion += 1
                self.imageDownloads[entry.id] = nil
            } catch is CancellationError {
                self?.imageDownloads[entry.id] = nil
            } catch {
                // The gated case gets the token-aware guidance instead of the generic
                // "add a token" — which is wrong advice for anyone who already has one.
                if case DiffusionInstaller.InstallError.accessDenied = error, let self {
                    self.imageDownloads[entry.id]?.error = self.gatedGuidance(for: entry)
                } else {
                    self?.imageDownloads[entry.id]?.error = error.localizedDescription
                }
            }
        }
    }

    public func cancelImageInstall(_ id: String) {
        imageDownloads[id]?.task?.cancel()
        imageDownloads[id] = nil
    }

    /// Removes the entry's own files. An adapter's are only the adapter's: the base weights
    /// it ran on stay, and so does the base entry (`DiffusionInstaller.removalTargets`).
    public func uninstallImageModel(_ entry: DiffusionEntry) {
        for directory in DiffusionInstaller.removalTargets(for: entry, hub: imageModelHub) {
            try? FileManager.default.removeItem(at: directory)
        }
        imageLibraryVersion += 1
    }

    /// What removing `entry` would stop, when that is more than itself: the installed
    /// entries that run on its weights — the few-step adapter on Qwen-Image 2.1's. Nil when
    /// removing it touches nothing else. Removing an adapter never touches its base.
    public func imageRemovalWarning(for entry: DiffusionEntry) -> String? {
        let dependents = DiffusionCatalog.all.filter {
            $0.baseEntryID == entry.id && isImageModelInstalled($0)
        }
        guard !dependents.isEmpty else { return nil }
        let names = dependents.map(\.name).joined(separator: " and ")
        return "\(names) runs on these weights, so it will not run until \(entry.name) is "
            + "installed again. Its adapter file stays, so installing either one again "
            + "fetches only these weights."
    }

    /// Where the reviewed adapter manifests are read from. Tests point it at their own.
    var imageAdapterLocks: URL { PinnedInstall.defaultLockRoot() }

    public func diffusionPlanner() -> DiffusionPlanner { DiffusionPlanner(profile: profile) }

    /// A path for the next generated image, inside the user's configured output directory.
    ///
    /// Falls back to the temporary directory if that directory cannot be created — an external
    /// volume that is no longer mounted, say. Throwing away an image that has already cost
    /// minutes of compute because a folder is missing would be the worse failure, so the run
    /// proceeds and `imageOutputWarning` explains where the file actually went.
    func nextImageOutputURL() -> URL {
        let directory = settings.resolvedImageOutputDirectory
        do {
            try FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            imageOutputWarning = nil
            return directory.appendingPathComponent(Settings.imageFilename())
        } catch {
            imageOutputWarning =
                "Could not write to \(directory.path) — saving to the temporary folder instead. "
                + "Check the output directory in Settings."
            return FileManager.default.temporaryDirectory
                .appendingPathComponent(Settings.imageFilename())
        }
    }

    public func diffusionPlan(
        for entry: DiffusionEntry, configuration: ImageConfiguration
    ) -> DiffusionPlan {
        // Whether a quantized copy can be read back is a fact about the model family, not
        // something the caller should have to remember to set, so it is filled in here — every
        // plan in the app goes through this method.
        var configuration = configuration
        configuration.canReuseQuantizedSave = entry.supportsQuantizedReuse
        return diffusionPlanner().plan(
            shape: entry.shape, configuration: configuration,
            otherAppsInUse: memoryUnavailableDuringImage
        )
    }

    /// The best image configuration this Mac can run for a given model — same idea as the
    /// language recommendation, walking down resolution and precision until it fits.
    public func recommendedImageConfiguration(for entry: DiffusionEntry) -> ImageConfiguration {
        let planner = diffusionPlanner()
        // An adapter trained at one size is recommended at that size: a smaller render that
        // fits is not a better one when nobody knows what the adapter does there.
        let sides = entry.adapter == nil ? [entry.shape.nativeResolution, 768, 512]
            : [entry.shape.nativeResolution]
        // Low-memory mode is tried too where it lowers the peak — a family whose runtime
        // decodes in tiles in that mode — and changes nothing for the others.
        let lowMemory = entry.shape.lowMemoryDecodeTileMegapixels == nil ? [false] : [false, true]
        for quantization in entry.quantizations.reversed() {
            for side in sides {
                for lowRAM in lowMemory {
                    let candidate = ImageConfiguration(
                        width: side, height: side,
                        steps: entry.shape.defaultSteps, quantization: quantization,
                        lowRAM: lowRAM
                    )
                    if planner.plan(
                        shape: entry.shape, configuration: candidate,
                        otherAppsInUse: memoryUnavailableDuringImage
                    ).verdict == .comfortable {
                        return candidate
                    }
                }
            }
        }
        // Nothing fit outright; fall back to the cheapest thing that runs at all. Low-memory
        // mode is on here not because it lowers the peak — it does not — but because at this
        // point the machine is tight enough that freeing between images is worth having.
        let side = entry.adapter == nil ? 512 : entry.shape.nativeResolution
        return ImageConfiguration(
            width: side, height: side, steps: entry.shape.defaultSteps,
            quantization: .mlx4, lowRAM: true
        )
    }

    /// Queues the composer's current prompt. Starts immediately if nothing else is running;
    /// otherwise waits behind whatever is already queued, so a second and third idea can be
    /// typed in while the first is still rendering instead of waiting for it to finish.
    public func generateImage() {
        guard let entry = DiffusionCatalog.entry(id: selectedDiffusionModel),
              !imagePrompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        else { return }

        // Warn rather than refuse: the estimate is not always right, and a hard block leaves
        // someone unable to run a model that would in fact work, with no way to proceed.
        let plan = diffusionPlan(for: entry, configuration: imageConfiguration)
        if !plan.verdict.isUsable {
            alert = AlertContent(
                title: "This may not fit in memory",
                message: refusalMessage(for: entry, plan: plan)
            )
        }

        var configuration = imageConfiguration
        configuration.steps = entry.normalizedSteps(configuration.steps)
        imageQueue.append(ImageJob(
            prompt: imagePrompt, configuration: configuration,
            modelID: entry.id, modelName: entry.name
        ))
        imagePrompt = ""
        advanceImageQueue()
    }

    /// Queues a job for a caller that answers with its result — the control API — and waits
    /// for it to finish.
    ///
    /// The same queue as the composer's, deliberately. A render that ran beside it would be a
    /// second MFLUX process fighting the first for the memory the plan was checked against,
    /// invisible to Stop, to `isGeneratingImage` and so to the sleep assertion, and would
    /// reset the Images tab's progress to idle under a job that was still running.
    ///
    /// Once queued the job belongs to the queue, as a clip belongs to the video queue: a
    /// caller that stops waiting leaves it to finish, and its image lands in the gallery.
    func renderQueued(_ job: ImageJob) async throws -> QueuedImage {
        var job = job
        let waiter = RenderWaiter<QueuedImage>()
        job.waiter = waiter
        imageQueue.append(job)
        advanceImageQueue()
        return try await waiter.wait()
    }

    /// Removes one job that has not started running yet. The one already in flight cannot be
    /// removed this way — use `cancelImage()` for that.
    public func removeQueuedImageJob(_ id: ImageJob.ID) {
        for job in imageQueue where job.id == id {
            job.waiter?.finish(.failure(QueuedRenderError.removedFromQueue))
        }
        imageQueue.removeAll { $0.id == id }
    }

    public func clearImageQueue() {
        for job in imageQueue {
            job.waiter?.finish(.failure(QueuedRenderError.removedFromQueue))
        }
        imageQueue.removeAll()
    }

    /// Starts the next queued job if nothing is running. Called after a job finishes, fails, or
    /// is cancelled, and after `generateImage()` queues a new one.
    private func advanceImageQueue() {
        guard !isGeneratingImage, !imageQueue.isEmpty else { return }
        let job = imageQueue.removeFirst()
        currentImageJob = job
        runImageJob(job)
    }

    // MARK: - Where images render

    /// True for the ability a node advertises when it can take an image job (#136).
    nonisolated static func isImageCapability(_ capability: PeerCapability) -> Bool {
        capability.id == "text-to-image" || capability.kind == "image"
    }

    /// The node that can render an image right now, if any.
    public var imageCapableNode: PeerStatus? {
        Self.imageNode(for: nil, among: swarmPeers)
    }

    /// The image models a node's `text-to-image` capability says it has installed: the
    /// comma-separated `models` in its settings (silicon-node, hub #136). The ids are the
    /// catalogue's own — `qwen-image`, `qwen-image-2.1-pruna` — so a match means the same
    /// model. Empty when the node does not say.
    nonisolated static func advertisedImageModels(_ capability: PeerCapability) -> [String] {
        (capability.settings["models"] ?? "")
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }

    /// The node for an image of `modelID`: one that advertises that very model, if any does,
    /// and otherwise the first that renders images at all — which renders with a model of its
    /// own choosing, as every node job did before nodes named their models.
    nonisolated static func imageNode(for modelID: String?, among peers: [PeerStatus]) -> PeerStatus? {
        func imageCapability(_ peer: PeerStatus) -> PeerCapability? {
            guard peer.reachable else { return nil }
            return peer.capabilities.first {
                isImageCapability($0) && $0.ready && $0.enabled != false
            }
        }
        if let modelID, let exact = peers.first(where: { peer in
            imageCapability(peer).map { advertisedImageModels($0).contains(modelID) } ?? false
        }) {
            return exact
        }
        return peers.first { imageCapability($0) != nil }
    }

    /// The model id to send a node with a job for `modelID`: that id when the node advertises
    /// it, so it renders the same model; nil otherwise, for the node's own default.
    nonisolated static func nodeImageModel(for modelID: String, on node: PeerStatus) -> String? {
        let advertised = node.capabilities
            .filter { isImageCapability($0) && $0.ready && $0.enabled != false }
            .flatMap(advertisedImageModels)
        return advertised.contains(modelID) ? modelID : nil
    }

    /// Where the next image job runs, honoring the user's choice. Auto means the
    /// strongest machine currently offering images — the fix for the swarm member
    /// whose weak Mac rendered locally and looked broken.
    var imageRenderTarget: PeerStatus? {
        imageRenderTarget(for: nil)
    }

    /// The same, for a job of one model: a node that has that model beats one that does not.
    func imageRenderTarget(for modelID: String?) -> PeerStatus? {
        switch settings.imageRenderLocation ?? "auto" {
        case "local": return nil
        default: return Self.imageNode(for: modelID, among: swarmPeers)
        }
    }

    private func runImageJob(_ job: ImageJob) {
        let target = imageRenderTarget(for: job.modelID)
        if Self.shouldRouteImageRemotely(
            localOnly: job.localOnly, hasCandidate: target != nil
        ), let node = target {
            runImageJob(job, onNode: node)
            return
        }
        noteActivity()
        let output = nextImageOutputURL()
        // Diffusion runs as a standalone process, so an InstalledModel is only a carrier for
        // the catalog id the runtime maps to its own alias.
        let carrier = InstalledModel(
            id: job.modelID, name: job.modelName, catalogID: job.modelID,
            quantization: job.configuration.quantization, format: .mlx,
            primaryFile: output, allFiles: [], projectorFile: nil,
            sizeOnDisk: .zero, installedAt: Date(), shape: nil, capabilities: []
        )
        let request = ImageRequest(
            prompt: job.prompt, configuration: job.configuration,
            seed: job.seed, output: output
        )

        imageState = .starting(stage: "Starting MFLUX…")
        imageProgress = nil
        imageWasCancelled = false
        let runtime = makeImageRuntime(self)
        activeImageRuntime = runtime

        // With the lanes as the job's caller had them, not as the job before it left them.
        imageTask = PaidLanes.$allowed.withValue(job.paidLanesAllowed) { Task { [weak self] in
            // How the job ended, told to whoever is waiting on it once, on the way out —
            // whichever way out it is. A caller left holding a connection for a render
            // that is not coming is a phone that hangs.
            var outcome: Result<QueuedImage, any Error> = .failure(ImageRuntimeError.noImageProduced)
            defer {
                job.waiter?.finish(outcome)
                self?.imageEndings.record(RenderEnding(
                    jobID: job.id, title: job.modelName,
                    outcome: outcome.map { $0.images.first?.image }
                ))
                Task { @MainActor in
                    guard let self else { return }
                    self.imageTask = nil
                    self.activeImageRuntime = nil
                    self.currentImageJob = nil
                    self.advanceImageQueue()
                }
            }
            do {
                for try await event in try await runtime.generate(request, model: carrier) {
                    guard let self else { return }
                    switch event {
                    case .stage(let stage):
                        imageState = .starting(stage: stage)
                    case .step(let index, let total):
                        imageProgress = (index, total)
                        imageState = .starting(stage: "Denoising \(index)/\(total)…")
                    case .finished(let result):
                        generatedImages.insert(result, at: 0)
                        imageProgress = nil
                        imageState = .idle
                        outcome = .success(QueuedImage(images: [result], node: nil))
                        // The composer's hand-offs below are for the composer's own next
                        // image. A control-API job that happened to finish first must not
                        // take them.
                        let isComposers = job.waiter == nil
                        if isComposers, routeNextImageToMesh {
                            routeNextImageToMesh = false
                            meshInputImage = result.image
                            // The 3D flow sets revision state per click; leaving it set
                            // would quietly turn the Images tab into revision mode too.
                            imageConfiguration.initImage = nil
                        }
                        if isComposers, let personaID = routeNextImageToPersonaMouth {
                            routeNextImageToPersonaMouth = nil
                            imageConfiguration.initImage = nil
                            if var persona = settings.personas.first(
                                where: { $0.id == personaID }
                            ) {
                                persona.openMouthPortraitPath = result.image.path
                                updatePersona(persona)
                            }
                        }
                    }
                }
                // Stop cancels this task as well as the process, and a cancelled task's stream
                // simply ends — so a stop can arrive here rather than in the catch below. An
                // image that made it out before the stop is still the answer.
                if let self, imageWasCancelled {
                    imageState = .idle
                    imageWasCancelled = false
                    if case .failure = outcome {
                        outcome = .failure(QueuedRenderError.stoppedOnMac)
                    }
                }
            } catch {
                outcome = .failure(error)
                guard let self else { return }
                // A user-requested stop tears down the process the same way a real failure does
                // — terminating it makes mflux exit non-zero — so it lands in this catch block
                // too. Report it as idle rather than as a failure the user didn't cause.
                if imageWasCancelled {
                    imageState = .idle
                    outcome = .failure(QueuedRenderError.stoppedOnMac)
                } else if case ImageRuntimeError.gated = error,
                          let entry = DiffusionCatalog.entry(id: job.modelID) {
                    // The fix is on a web page, so the alert must carry the way there —
                    // "accept the licence" with no model name and no link helps nobody.
                    imageState = .failed(
                        message: "\(entry.name) needs its licence accepted on Hugging Face."
                    )
                    // A control-API caller is told in its answer. An alert on the Mac for a
                    // render somebody else asked for is a dialog nobody here is waiting on.
                    if job.waiter == nil {
                        alert = AlertContent(
                            title: "\(entry.name) needs a licence agreement",
                            message: gatedGuidance(for: entry),
                            linkTitle: "Open licence page",
                            linkURL: Self.licenceURL(for: entry.repository)
                        )
                    }
                } else {
                    imageState = .failed(message: error.localizedDescription)
                    if job.waiter == nil {
                        alert = AlertContent(
                            title: "Could not generate \"\(job.prompt)\"",
                            message: error.localizedDescription
                        )
                    }
                }
                imageWasCancelled = false
            }
        } }
    }

    /// The same job, rendered by a swarm node instead of this Mac (#136). The model travels
    /// when the node advertises the same id — `qwen-image-2.1-pruna` renders as that on the
    /// node too — and otherwise the node uses its own default; size, steps and prompt always
    /// do. Progress speaks the one line every swarm tool speaks.
    private func runImageJob(_ job: ImageJob, onNode node: PeerStatus) {
        noteActivity()
        guard let base = URL(string: node.baseURL.trimmingCharacters(in: .whitespaces))
        else {
            let reason = "\(node.name)'s address didn't parse."
            imageState = .failed(message: reason)
            job.waiter?.finish(.failure(ImageRuntimeError.generationFailed(reason)))
            imageEndings.record(RenderEnding(
                jobID: job.id, title: job.modelName,
                outcome: .failure(ImageRuntimeError.generationFailed(reason))
            ))
            currentImageJob = nil
            advanceImageQueue()
            return
        }
        let token = swarmConfig?.bearer(forPeer: node.name)
        let request = NodeImageRequest(
            prompt: job.prompt,
            width: job.configuration.width,
            height: job.configuration.height,
            steps: job.configuration.steps,
            seed: job.seed,
            model: Self.nodeImageModel(for: job.modelID, on: node),
            outputDirectory: settings.resolvedImageOutputDirectory
        )
        let runtime = NodeImageRuntime()
        activeNodeImageRuntime = runtime
        imageState = .starting(stage: "Sending to \(node.name)…")
        imageProgress = nil
        imageWasCancelled = false

        // Built while `self` is the method's own immutable reference — inside the task
        // it becomes a captured weak var, which a @Sendable closure may not touch.
        let nodeName = node.name
        let onProgress: @Sendable (NodeJobProgress) -> Void = { [weak self] progress in
            Task { @MainActor in
                self?.imageState = .starting(
                    stage: progress.line(fallback: "Rendering on \(nodeName)")
                )
            }
        }

        imageTask = PaidLanes.$allowed.withValue(job.paidLanesAllowed) { Task { [weak self] in
            // As on the local path: the caller, if any, is told once on the way out.
            var outcome: Result<QueuedImage, any Error> = .failure(ImageRuntimeError.noImageProduced)
            // Mirrors the local path's defer: clear the machinery and advance the
            // queue, but never touch imageState here — a failure set below must
            // stay visible.
            defer {
                job.waiter?.finish(outcome)
                self?.imageEndings.record(RenderEnding(
                    jobID: job.id, title: job.modelName,
                    outcome: outcome.map { $0.images.first?.image }
                ))
                Task { @MainActor in
                    guard let self else { return }
                    self.imageTask = nil
                    self.activeNodeImageRuntime = nil
                    self.currentImageJob = nil
                    self.advanceImageQueue()
                }
            }
            do {
                let result = try await runtime.generate(
                    request, node: base, token: token, onProgress: onProgress
                )
                guard let self else { return }
                let elapsed = result.elapsed
                let images = result.images.map {
                    ImageResult(image: $0, elapsed: elapsed, peakMemory: nil, stepsPerSecond: 0)
                }
                for image in images {
                    self.generatedImages.insert(image, at: 0)
                }
                self.imageState = .idle
                self.imageProgress = nil
                if !images.isEmpty {
                    outcome = .success(QueuedImage(
                        images: images, node: nodeName, nodeModel: request.model
                    ))
                }
            } catch {
                outcome = .failure(error)
                guard let self else { return }
                let wasCancel = self.imageWasCancelled || error is CancellationError
                    || (error as? VideoRuntimeError).map {
                        if case .cancelled = $0 { true } else { false }
                    } == true
                if wasCancel {
                    self.imageWasCancelled = false
                    self.imageState = .idle
                    self.imageProgress = nil
                    outcome = .failure(QueuedRenderError.stoppedOnMac)
                    return
                }
                self.imageState = .failed(message: error.localizedDescription)
                if job.waiter == nil {
                    self.alert = AlertContent(
                        title: "Could not generate \"\(job.prompt)\" on \(node.name)",
                        message: error.localizedDescription
                    )
                }
            }
        } }
    }

    /// Gated-model guidance that respects what is already done: telling someone to add a
    /// token they already added sends them hunting in the wrong place, so the message
    /// changes depending on whether Settings holds one.
    public func gatedGuidance(for entry: DiffusionEntry) -> String {
        let base = "\(entry.name) is gated on Hugging Face (\(entry.repository)). "
            + "Open the licence page, sign in, and accept or request access."
        if settings.huggingFaceToken.isEmpty {
            return base + " Then add your access token in Settings → Credentials and "
                + "try again."
        }
        return base + " Your access token is already in Settings, so the licence is the "
            + "only missing step — then try again."
    }

    public static func licenceURL(for repository: String) -> URL? {
        URL(string: "https://huggingface.co/\(repository)")
    }

    /// Explains a refusal, naming the loaded language model when that is the thing in the way.
    ///
    /// "Won't fit" is useless on its own when the fix is one button away in another tab.
    func refusalMessage(for entry: DiffusionEntry, plan: DiffusionPlan) -> String {
        var message = "\(entry.name) would peak at \(plan.peak.formatted) during "
            + "\(plan.peakPhase?.name.lowercased() ?? "generation"), against a "
            + "\(plan.budget.formatted) budget."
        let reclaimable = memoryReclaimableByUnloading
        if let loaded = loadedModel, reclaimable > .zero {
            message += " \(loaded.name) is loaded and holding about \(reclaimable.formatted); "
                + "unloading it would give that back."
        } else if let first = plan.remediations.first {
            message += " Try: \(first.title)."
        }
        return message
    }

    /// Free the language model, then generate. One action, because they are one intention.
    public func unloadAndGenerateImage() {
        Task { [weak self] in
            await self?.unload()
            self?.generateImage()
        }
    }

    /// Stops the job in flight and moves on to the next queued one, if any — stopping one job
    /// is not a reason to also give up on the rest of the queue.
    /// Stops the job in flight and moves on to the next queued one, if any — stopping one job is
    /// not a reason to also give up on the rest of the queue.
    ///
    /// Waits for the mflux process to actually exit before starting the next job: `imageTask`,
    /// `activeImageRuntime` and the queue advance all stay untouched here and are cleared by the
    /// running task's own completion once `runtime.cancel()` below has made that happen. Clearing
    /// them immediately instead would let a second process start while the first was still being
    /// torn down — two runs fighting over the same memory budget, which is exactly what the plan
    /// this app shows before every run is trying to prevent.
    public func cancelImage() {
        if let runtime = activeImageRuntime {
            imageWasCancelled = true
            imageTask?.cancel()
            imageState = .starting(stage: "Stopping…")
            Task { await runtime.cancel() }
        } else if let runtime = activeNodeImageRuntime {
            imageWasCancelled = true
            imageTask?.cancel()
            imageState = .starting(stage: "Stopping…")
            Task { await runtime.cancel() }
        }
    }

    // MARK: - 3D generation

    public internal(set) var meshState: RuntimeState = .idle
    /// Every mesh generated this session, newest first. Like images, each is already on disk.
    public internal(set) var meshResults: [MeshResult] = []
    /// Fractional progress when the backend reports one.
    public internal(set) var meshProgress: Double?
    /// The image the composer will generate from.
    public var meshInputImage: URL?
    public var meshConfiguration = MeshConfiguration()

    /// Same capture-at-submit reasoning as `ImageJob`.
    public struct MeshJob: Identifiable {
        public let id = UUID()
        public var image: URL
        public var configuration: MeshConfiguration
        public var modelID: String
        public var modelName: String
        /// Same as `ImageJob.waiter`: set for a control-API call, nil for the composer.
        var waiter: RenderWaiter<MeshResult>?
        /// Same as `ImageJob.paidLanesAllowed`.
        var paidLanesAllowed = PaidLanes.allowed
    }

    public internal(set) var meshQueue: [MeshJob] = []
    public internal(set) var currentMeshJob: MeshJob?
    /// The same for mesh jobs.
    @ObservationIgnored var meshEndings: [RenderEnding] = []

    /// Defaults to Hunyuan mini: it is installed, fast, and greets a first try with a result
    /// in under a minute rather than a 13 GB download.
    public var selectedMeshModel: String = MeshCatalog.hunyuanMini.id {
        didSet {
            guard selectedMeshModel != oldValue,
                  let entry = MeshCatalog.entry(id: selectedMeshModel) else { return }
            meshConfiguration.steps = entry.defaultSteps
        }
    }

    private var meshTask: Task<Void, Never>?
    private var activeMeshRuntime: (any MeshRuntime)?
    private var meshWasCancelled = false
    /// Where the TRELLIS.2 installation check looks for its weights. A test points it at a
    /// folder of its own rather than the owner's Hugging Face cache.
    @ObservationIgnored var trellisHubCache: URL = MeshLocator.defaultHubCache
    /// Stands in for `makeMeshRuntime(for:)` when set. Tests use it to run the mesh queue on a
    /// runtime that renders nothing.
    @ObservationIgnored var meshRuntimeFactory: (@MainActor (MeshEntry) -> (any MeshRuntime)?)?
    /// Bumped to re-run the filesystem install probes.
    public private(set) var meshLibraryVersion = 0

    public var isGeneratingMesh: Bool { meshTask != nil }

    public func refreshMeshInstallations() { meshLibraryVersion += 1 }

    /// Where the 3D engines are: the folder Settings names, or — while it names none — a
    /// `trellis2` folder with an engine in it at the top of the home folder or of a local disk
    /// (`Settings.trellisBaseDirectory(home:disks:)`). Looked for when 3D needs it, not once at
    /// launch, so a disk plugged in later is found; what is found is written into Settings,
    /// where it shows and stays put. With none found, the home folder's `trellis2`, where the
    /// 3D tab then says what is missing.
    public var trellisBaseDirectory: URL {
        if let configured = settings.configuredTrellisBaseDirectory { return configured }
        if let miss = trellisSearchMiss, ContinuousClock.now - miss.at < trellisSearchInterval {
            return miss.fallback
        }
        let roots = trellisSearchRoots()
        guard let found = Settings.trellisBaseDirectory(home: roots.home, disks: roots.disks)
        else {
            let fallback = roots.home.appendingPathComponent("trellis2", isDirectory: true)
            trellisSearchMiss = (.now, fallback)
            return fallback
        }
        trellisSearchMiss = nil
        // Written after the view update that asked, never during it.
        Task { @MainActor [weak self] in
            guard let self, self.settings.configuredTrellisBaseDirectory == nil else { return }
            self.settings.trellisBaseDirectory = found.path
            // Only the app's own settings document is written back. A model handed its
            // settings — a test, a preview — keeps the choice in memory and away from the
            // Keychain that `save()` also writes.
            if self.readsCredentialsFromKeychain { self.settings.save() }
        }
        return found
    }

    static func hunyuanWeightsSlot(for entryID: String) -> String {
        entryID == MeshCatalog.hunyuanTurbo.id ? "shape-large" : "shape-small"
    }

    /// Whether a backend can run right now, and why not when it cannot.
    public func meshInstallation(for entry: MeshEntry) -> MeshInstallation {
        _ = meshLibraryVersion
        let base = trellisBaseDirectory
        switch entry.backend {
        case .trellis:
            return MeshLocator.trellis(base: base, hubCache: trellisHubCache)
        case .hunyuan:
            return MeshLocator.hunyuan(
                base: base, weightsSlot: Self.hunyuanWeightsSlot(for: entry.id)
            )
        case .latoRemote:
            let configured = settings.lato2ServiceURL
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !configured.isEmpty, URL(string: configured) != nil else {
                return MeshInstallation(
                    isInstalled: false,
                    missing: .serviceURL,
                    detail: entry.setupHint
                        ?? "Paste its service address in Settings → 3D toolkit."
                )
            }
            // "Configured" is all this can honestly say — the banner's live probe answers
            // whether the service is actually there. Claiming "connected" from a typed-in
            // URL once sent someone hunting a server that was fine.
            return MeshInstallation(
                isInstalled: true,
                detail: "Will send jobs to \(configured)."
            )
        case .unsupported:
            return MeshInstallation(
                isInstalled: false,
                missing: .unsupported,
                detail: entry.setupHint ?? "Not available yet."
            )
        }
    }

    // MARK: - 3D weights installation

    @Observable
    public final class MeshDownloadTask: Identifiable {
        public let id: String
        public var entry: MeshEntry
        public var progress: ModelDownloader.Progress?
        public var error: String?
        var task: Task<Void, Never>?

        init(entry: MeshEntry) {
            self.id = entry.id
            self.entry = entry
        }
    }

    public private(set) var meshDownloads: [String: MeshDownloadTask] = [:]

    /// The one-click fix when a backend's `missing` is `.weights`.
    public func meshWeightsDownload(for entry: MeshEntry) -> MeshInstaller.Download? {
        let base = trellisBaseDirectory
        switch entry.backend {
        case .trellis:
            return MeshInstaller.Download(
                repository: "microsoft/TRELLIS.2-4B",
                destination: .hubCache,
                expectedSize: entry.weightsSize
            )
        case .hunyuan:
            let slot = Self.hunyuanWeightsSlot(for: entry.id)
            let repository = entry.id == MeshCatalog.hunyuanTurbo.id
                ? "zimengxiong/hunyuan3d-mlx-shape-large"
                : "zimengxiong/hunyuan3d-mlx-shape-small"
            return MeshInstaller.Download(
                repository: repository,
                destination: .localDirectory(
                    base.appendingPathComponent("hunyuan3d-swift/weights/\(slot)")
                ),
                expectedSize: entry.weightsSize
            )
        case .latoRemote, .unsupported:
            return nil
        }
    }

    /// The `hf` CLI rides with MFLUX like image installs do, with the Homebrew copy as a
    /// fallback so 3D downloads still work on a machine without MFLUX.
    private func meshInstaller() -> MeshInstaller? {
        var hf: URL?
        if let mflux = (imageRuntime ?? MFluxRuntime.locate())?.executable {
            hf = DiffusionInstaller.locate(besideMFlux: mflux)
        }
        if hf == nil {
            let brew = URL(fileURLWithPath: "/opt/homebrew/bin/hf")
            if FileManager.default.isExecutableFile(atPath: brew.path) { hf = brew }
        }
        guard let hf else { return nil }
        let token = settings.huggingFaceToken.isEmpty ? nil : settings.huggingFaceToken
        return MeshInstaller(executable: hf, token: token)
    }

    public func installMeshWeights(_ entry: MeshEntry) {
        guard meshDownloads[entry.id] == nil,
              let download = meshWeightsDownload(for: entry) else { return }
        guard let installer = meshInstaller() else {
            alert = AlertContent(
                title: "Cannot download 3D models",
                message: MeshInstaller.InstallError.toolMissing.localizedDescription
            )
            return
        }

        let task = MeshDownloadTask(entry: entry)
        meshDownloads[entry.id] = task

        task.task = Task { [weak self] in
            do {
                try await installer.download(download) { progress in
                    Task { @MainActor in self?.meshDownloads[entry.id]?.progress = progress }
                }
                guard let self else { return }
                self.meshDownloads[entry.id] = nil
                self.refreshMeshInstallations()
            } catch is CancellationError {
                self?.meshDownloads[entry.id] = nil
            } catch {
                self?.meshDownloads[entry.id]?.error = error.localizedDescription
            }
        }
    }

    public func cancelMeshInstall(_ id: String) {
        meshDownloads[id]?.task?.cancel()
        meshDownloads[id] = nil
    }

    // MARK: - Swarm

    // Whether this Mac is reachable by its peers, and where, lives in `SwarmExposure`
    // rather than here: it is more than a flag now — an address, a port, and the reason
    // there is neither.

    /// One peer's last-polled state, for the dashboard's read-only swarm view.
    public struct PeerCapability: Identifiable, Sendable {
        public var id: String
        public var kind: String
        public var ready: Bool
        public var peakGB: Double?
        public var typicalSeconds: Double?
        public var detail: String?
        /// Fields below arrive once a node ships hub #129; absent means "not reported",
        /// never "off".
        public var description: String?
        public var enabled: Bool?
        public var settings: [String: String] = [:]
        public var supportedParameters: [String] = []
        /// Per-job operations the node offers for this lane, such as `cancel`. Absent on
        /// older nodes, which is read as "not offered" — never guessed.
        public var supportedJobActions: [String] = []
    }

    /// One GPU job on a peer, as its queue reports it (hub #128). `running` jobs carry
    /// progress when the node knows it.
    public struct PeerJob: Identifiable, Sendable {
        public var id: String
        public var kind: String
        public var running: Bool
        public var progress: Double?
        public var startedAt: Date?
        public var submittedBy: String?
    }

    /// A peer's chat model as `GET /v1/llm` reports it — the remote twin of this Mac's
    /// own loaded model, controllable from here via `POST /v1/llm/start` and `/stop`.
    public struct PeerLLM: Sendable {
        public var installed: Bool
        public var running: Bool
        public var healthy: Bool
        public var model: String?
        public var uptimeSeconds: Double?
        /// The peer's OpenAI-compatible endpoint, cleaned of any annotation suffix
        /// ("http://…:8081/v1 (tailnet)" arrives with the parenthetical attached).
        public var openAIBase: String?
        public var contextLength: Int?
        /// Which serving engine backs the model ("ninfer", "freetoken", …) — nodes
        /// that offer more than one started advertising it with #133.
        public var engine: String?
        /// Models the peer could serve instead. Empty until nodes ship a list endpoint;
        /// the loaded model then stands alone in the switcher. Nodes list *files* here
        /// ("qwen3_8_27b.ninfer"); `switchableModels` is the same list by model id.
        public var availableModels: [String] = []

        /// What the peer could switch to, by the ids its start route takes: the loaded
        /// model first, then every listed file that is not that model. A one-model node
        /// lists its file and serves its id — one model, not a menu of two.
        public var switchableModels: [String] {
            var ids: [String] = []
            if let model { ids.append(model) }
            for file in availableModels {
                let id = nodeModelID(for: file)
                if !ids.contains(where: { GatewayAPI.modelNamesMatch($0, id) }) {
                    ids.append(id)
                }
            }
            return ids
        }

        /// The model id a node's `POST /v1/llm/start` expects, for a model this Mac may
        /// hold under either spelling.
        ///
        /// Without a `model_file` beside it, the node turns the `model` it is sent into a
        /// file name — dots and dashes to underscores, `.ninfer` appended — so
        /// "qwen3.8-27b" finds qwen3_8_27b.ninfer, and a file name sent as-is looks for
        /// qwen3_8_27b_ninfer.ninfer. It looks only after stopping the model it was
        /// serving, so a wrong spelling here takes the node's chat down for every member
        /// of the swarm. The loaded model goes by the id the node serves it under; any
        /// other file by its name without the extension, which is the id the node gives a
        /// file it starts.
        public func nodeModelID(for name: String) -> String {
            Self.nodeModelID(for: name, serving: model)
        }

        static func nodeModelID(for name: String, serving model: String?) -> String {
            if let model, GatewayAPI.modelNamesMatch(model, name) { return model }
            let suffix = ".ninfer"
            if name.lowercased().hasSuffix(suffix), name.count > suffix.count {
                return String(name.dropLast(suffix.count))
            }
            return name
        }

        /// The listed file a choice stands for, sent beside the id as `model_file`.
        ///
        /// Every node reads `model_file` — an exact name in its models folder — before it
        /// munges `model`, so the file is found whatever the munge would have made of the
        /// id: a hand-placed `llama-3.1-8b.ninfer`, whose dots and dashes the munge turns
        /// into underscores; a file differing from the served id only in case, on a
        /// case-sensitive models folder. Nil when nothing listed is this model — the id
        /// alone then — so a node without a list is asked exactly as before.
        public func listedFile(for name: String) -> String? {
            if availableModels.contains(name) { return name }
            let id = nodeModelID(for: name)
            let munged = id.replacingOccurrences(of: ".", with: "_")
                .replacingOccurrences(of: "-", with: "_")
            // The file this id names on its own, then the one the node's rule reaches,
            // then either in another case, and only then a looser match on letters and
            // digits — which can be two files, so it comes last.
            for exact in ["\(id).ninfer", "\(munged).ninfer"] where availableModels.contains(exact) {
                return exact
            }
            for spelling in ["\(id).ninfer", "\(munged).ninfer"] {
                if let file = availableModels.first(where: {
                    $0.caseInsensitiveCompare(spelling) == .orderedSame
                }) { return file }
            }
            return availableModels.first { GatewayAPI.modelNamesMatch($0, id) }
        }
    }

    public struct PeerStatus: Identifiable, Sendable {
        public var id: String { name }
        public var name: String
        public var baseURL: String
        public var reachable: Bool
        public var platform: String?
        /// "NVIDIA GeForce RTX 3090 Ti" on a CUDA node, "Apple M4 Pro" on a Mac.
        public var hardware: String?
        /// The card or machine's working memory: VRAM on a discrete GPU, unified
        /// memory on a Mac. Used/total tell the real story — a busy 24 GB card and
        /// a free 4 GB one advertise the same headroom.
        public var totalGB: Double?
        public var usedGB: Double?
        public var gpuUtil: Double?
        public var queueDepth: Int?
        public var headroomGB: Double?
        public var capabilities: [PeerCapability] = []
        public var latency: TimeInterval?
        public var llm: PeerLLM?
        public var error: String?
        /// What the GPU is busy with, when the node says (hub #128): "job:<kind>",
        /// "llm", "external", or nil for unreported.
        public var gpuConsumer: String?
        public var runningJob: PeerJob?
        public var pendingJobs: [PeerJob] = []
        /// The node's decision lane, from the top-level `decisions` object in its
        /// `/v1/node`. Nil when the node does not report one.
        public var decisions: PeerDecisionLane?

        public var readyCapabilities: [String] {
            capabilities.filter(\.ready).map(\.id)
        }
    }

    public internal(set) var swarmPeers: [PeerStatus] = []
    public private(set) var isRefreshingSwarm = false
    private var swarmPollTask: Task<Void, Never>?
    /// When the swarm was last polled, so a stale view can be seen for what it is
    /// rather than mistaken for a node that has nothing to offer.
    public private(set) var lastSwarmPoll: Date?
    /// Peers with a start/stop request in flight, and the last brief failure if any.
    public private(set) var peerLLMBusy: Set<String> = []
    public var peerLLMError: String?

    /// The first peer chat model that could answer right now — running on a reachable
    /// node. While one of these exists, "No model loaded" is a false claim.
    public var runningPeerLLM: (peer: PeerStatus, model: String)? {
        for peer in swarmPeers {
            guard peer.reachable, let llm = peer.llm, llm.running,
                  let model = llm.model else { continue }
            return (peer, model)
        }
        return nil
    }

    /// A peer chat model that exists but is not serving — one Start away from useful.
    public var stoppedPeerLLM: (peer: PeerStatus, model: String)? {
        for peer in swarmPeers {
            guard peer.reachable, let llm = peer.llm, llm.installed, !llm.running,
                  let model = llm.model else { continue }
            return (peer, model)
        }
        return nil
    }

    public var swarmConfig: SwarmConfig? { SwarmConfig.load() }

    /// Applies swarm settings live: tears the control server down and brings it back with
    /// the new bind — the handshake file is rewritten, so local MCP clients reconnect on
    /// their next call.
    ///
    /// Restarts queue behind one another rather than racing. Fired off independently, a
    /// toggle flipped twice in a row could run the first call's start after the second
    /// call's stop, leaving a listener — loopback, and the tailnet one — that nothing held.
    public func applySwarmSettings() {
        restartControlServer()
    }

    /// Polls every registry peer's `/v1/node` — the read-only swarm. Parsed leniently:
    /// a peer that renames a field degrades to "reachable, details unknown", not a crash.
    public func refreshSwarm() async {
        // Before the peer guard, not after: exposure rides the same tailnet these peers do,
        // and a Mac with no peers configured yet is exactly the one still being set up —
        // the one whose listener most needs another try after tailscale comes up.
        await SwarmExposure.shared.retry(server: controlServer)
        guard let config = SwarmConfig.load(), !config.peers.isEmpty else {
            swarmPeers = []
            return
        }
        isRefreshingSwarm = true
        defer { isRefreshingSwarm = false }

        var statuses: [PeerStatus] = []
        for peer in config.peers {
            statuses.append(await Self.poll(peer: peer, token: config.bearer(forPeer: peer.name)))
        }
        swarmPeers = statuses.sorted {
            $0.name.localizedCompare($1.name) == .orderedAscending
        }
        lastSwarmPoll = Date()
        reconcileInitialVideoSelection()
        syncSwarmChatProviders()
        // Give this Mac its own per-client identity wherever a node can mint one, so
        // node activity logs name us instead of "swarm (shared token)".
        await ensureOwnClientTokens()
    }

    private nonisolated static func poll(peer: SwarmPeer, token: String?) async -> PeerStatus {
        var status = PeerStatus(name: peer.name, baseURL: peer.baseURL, reachable: false)
        guard let base = URL(string: peer.baseURL) else {
            status.error = "Not a valid URL."
            return status
        }
        var request = URLRequest(url: base.appendingPathComponent("v1/node"))
        request.timeoutInterval = 5
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

        let started = Date()
        let peerPolicy = RemoteURLPolicy.peerHost(base)
        guard let (data, response) = try? await RemoteHTTP.data(
                for: request, policy: peerPolicy, credentialOrigin: base
              ),
              let http = response as? HTTPURLResponse else {
            status.error = "Unreachable."
            return status
        }
        guard (200..<300).contains(http.statusCode) else {
            status.error = "Answered \(http.statusCode)."
            return status
        }
        status.reachable = true
        status.latency = Date().timeIntervalSince(started)

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return status }
        Self.parseNode(json, into: &status)

        // A peer advertising a chat model gets one more question: its live LLM state,
        // which is what the menu bar's remote controls and the harness's model picker
        // both run on.
        if status.capabilities.contains(where: { $0.kind == "llm" }) {
            if let llmJSON = await fetchJSON(
                base.appendingPathComponent("v1/llm"), token: token,
                policy: peerPolicy, credentialOrigin: base
            ) {
                var llm = parseLLM(llmJSON)
                // Proposed but not yet shipped on every node; a 404 just means the one
                // loaded model is the whole list.
                if let listJSON = await fetchJSON(
                    base.appendingPathComponent("v1/llm/models"), token: token,
                    policy: peerPolicy, credentialOrigin: base
                ) {
                    llm.availableModels = parseModelList(listJSON)
                }
                // The status payload says what the node *thinks* it is serving; the
                // engine's own model list is what completions actually accept. The two
                // have disagreed in the wild ("qwen3.8.27b" vs "qwen3.8-27b"), and every
                // chat request 404s until the engine's spelling wins.
                if llm.running, let baseString = llm.openAIBase,
                   let engineBase = peerBackendURL(baseString, relativeTo: base),
                   let served = await fetchJSON(
                       engineBase.appendingPathComponent("models"), token: token,
                       policy: peerPolicy, credentialOrigin: base
                   ) {
                    let ids = parseModelList(served)
                    if let match = ids.first(where: { $0 == llm.model }) ?? ids.first {
                        llm.model = match
                    }
                }
                status.llm = llm
            }
        }
        return status
    }

    private nonisolated static func fetchJSON(
        _ url: URL, token: String?, policy: RemoteURLPolicy, credentialOrigin: URL
    ) async -> [String: Any]? {
        var request = URLRequest(url: url)
        request.timeoutInterval = 5
        if let token { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
        guard let (data, response) = try? await RemoteHTTP.data(
                for: request, policy: policy, credentialOrigin: credentialOrigin
              ),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode)
        else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    /// A peer can publish an engine on another port, but not another machine or scheme.
    nonisolated static func peerBackendURL(_ advertised: String, relativeTo peerBase: URL) -> URL? {
        RemoteURLPolicy.peerHost(peerBase).resolve(advertised, relativeTo: peerBase)
    }

    nonisolated static func parseLLM(_ json: [String: Any]) -> PeerLLM {
        var llm = PeerLLM(
            installed: json["installed"] as? Bool ?? false,
            running: json["running"] as? Bool ?? false,
            healthy: json["healthy"] as? Bool ?? false,
            model: json["model"] as? String,
            uptimeSeconds: number(json["uptime_s"]),
            contextLength: number(json["context_length"]).flatMap {
                $0.rounded() == $0 && (1...1_000_000).contains($0) ? Int($0) : nil
            }
        )
        llm.engine = json["engine"] as? String
        if let api = json["api"] as? [String: Any], let raw = api["openai"] as? String {
            llm.openAIBase = raw.split(separator: " ").first.map(String.init)
        }
        // Nodes have started listing what they have installed right in the status
        // payload; a dedicated models endpoint, when present, overrides this later.
        if let installed = json["installed_models"] as? [String] {
            llm.availableModels = installed
        }
        return llm
    }

    /// Accepts every plausible shape of a model list: `{"models": ["a"]}`,
    /// `{"models": [{"id": "a"}]}`, or `{"data": [{"id": "a"}]}` (the OpenAI dialect).
    nonisolated static func parseModelList(_ json: [String: Any]) -> [String] {
        let entries = json["models"] ?? json["data"]
        if let names = entries as? [String] { return names }
        if let objects = entries as? [[String: Any]] {
            return objects.compactMap { $0["id"] as? String ?? $0["name"] as? String }
        }
        return []
    }

    /// Remotely starts or stops a peer's chat model — the same control the node's own
    /// tray icon offers, reachable from this Mac's menu bar. Failures land briefly in
    /// `peerLLMError`. Passing a model asks for that one; nodes that cannot choose yet
    /// ignore the field and start what they have.
    public func setPeerLLM(
        _ peer: PeerStatus, running: Bool, model: String? = nil,
        contextLength: Int? = nil
    ) async {
        guard let base = URL(string: peer.baseURL.trimmingCharacters(in: .whitespaces))
        else { return }
        peerLLMBusy.insert(peer.name)
        peerLLMError = nil
        defer { peerLLMBusy.remove(peer.name) }

        var request = URLRequest(
            url: base.appendingPathComponent(running ? "v1/llm/start" : "v1/llm/stop")
        )
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        if let token = swarmConfig?.bearer(forPeer: peer.name) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        if model != nil || contextLength != nil {
            var payload: [String: Any] = [:]
            // By id, whatever spelling the caller had: menus list the node's files, and a
            // gateway id can end in one. And the exact file beside it, which the node
            // reads first, so its munge of the id is never what finds the file.
            if let model {
                payload["model"] = PeerLLM.nodeModelID(for: model, serving: peer.llm?.model)
                if let file = peer.llm?.listedFile(for: model) { payload["model_file"] = file }
            }
            // Honored once the node ships hub #127; older nodes ignore the field and
            // start at their own profile — the card shows whatever they actually chose.
            if let contextLength { payload["context_length"] = contextLength }
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        }

        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            peerLLMError = "\(peer.name) didn't answer."
            return
        }
        guard (200..<300).contains(http.statusCode) else {
            peerLLMError = "\(peer.name) answered \(http.statusCode)."
            return
        }
        await refreshSwarm()
    }

    /// Cancels one queued GPU job on a peer (hub #128's per-job endpoint). A node
    /// without it answers 404, which is translated to that exact explanation.
    public func cancelPeerJob(_ peer: PeerStatus, jobID: String) async {
        guard let base = URL(string: peer.baseURL.trimmingCharacters(in: .whitespaces)),
              let url = RemotePathIdentifier.appending(
                jobID, to: base.appendingPathComponent("v1/queue")
              )
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.timeoutInterval = 30
        if let token = swarmConfig?.bearer(forPeer: peer.name) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            peerLLMError = "\(peer.name) didn't answer."
            return
        }
        switch http.statusCode {
        case 200..<300:
            await refreshSwarm()
        case 404:
            peerLLMError = "\(peer.name) can't cancel single jobs yet — that arrives "
                + "with node update #128."
        default:
            peerLLMError = "\(peer.name) answered \(http.statusCode)."
        }
    }

    /// Configures one of a peer's abilities — enable/disable or settings (hub #129).
    public func configurePeerCapability(
        _ peer: PeerStatus, id: String, enabled: Bool? = nil,
        settings: [String: String]? = nil
    ) async {
        guard let base = URL(string: peer.baseURL.trimmingCharacters(in: .whitespaces)),
              let url = RemotePathIdentifier.appending(
                id, to: base.appendingPathComponent("v1/capabilities")
              )
        else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var payload: [String: Any] = [:]
        if let enabled { payload["enabled"] = enabled }
        if let settings { payload["settings"] = settings }
        request.httpBody = try? JSONSerialization.data(withJSONObject: payload)
        if let token = swarmConfig?.bearer(forPeer: peer.name) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            peerLLMError = "\(peer.name) didn't answer."
            return
        }
        switch http.statusCode {
        case 200..<300:
            await refreshSwarm()
        case 404:
            peerLLMError = "\(peer.name) can't configure abilities yet — that arrives "
                + "with node update #129."
        default:
            peerLLMError = "\(peer.name) answered \(http.statusCode)."
        }
    }

    /// Asks a peer to drop its pending GPU jobs — the Swarm page's "Cancel Queue".
    /// The endpoint is new on the node side (hub request #126); until a node ships it,
    /// the 404 is translated into that exact explanation instead of a bare number.
    public func cancelPeerQueue(_ peer: PeerStatus) async {
        guard let base = URL(string: peer.baseURL.trimmingCharacters(in: .whitespaces))
        else { return }
        peerLLMBusy.insert(peer.name)
        defer { peerLLMBusy.remove(peer.name) }

        var request = URLRequest(url: base.appendingPathComponent("v1/queue/cancel"))
        request.httpMethod = "POST"
        request.timeoutInterval = 30
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(
            withJSONObject: ["scope": "pending"]
        )
        if let token = swarmConfig?.bearer(forPeer: peer.name) {
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse else {
            peerLLMError = "\(peer.name) didn't answer."
            return
        }
        switch http.statusCode {
        case 200..<300:
            let cancelled = (try? JSONSerialization.jsonObject(with: data)
                as? [String: Any])?["cancelled"] as? Int
            if let cancelled {
                peerLLMError = "\(peer.name) dropped \(cancelled) queued "
                    + "job\(cancelled == 1 ? "" : "s")."
            }
            await refreshSwarm()
        case 404:
            peerLLMError = "\(peer.name) can't cancel its queue yet — that needs the "
                + "node update tracked as hub request #126."
        default:
            peerLLMError = "\(peer.name) answered \(http.statusCode)."
        }
    }

    /// The lenient half of peer polling, separated from the network so the wire shapes
    /// both platforms actually send — a CUDA node names VRAM fields, a Mac names
    /// unified-memory ones — stay pinned by tests without a server.
    nonisolated static func parseNode(_ json: [String: Any], into status: inout PeerStatus) {
        status.platform = json["platform"] as? String
        if let profile = json["profile"] as? [String: Any] {
            status.hardware = profile["gpu"] as? String ?? profile["chip"] as? String
            status.totalGB = number(profile["vram_mb"]).map { $0 / 1024 }
                ?? number(profile["memory_gb"])
        }
        if let metrics = json["metrics"] as? [String: Any] {
            status.queueDepth = number(metrics["queue_depth"]).map { Int($0) }
            status.gpuUtil = number(metrics["gpu_util_pct"]).map { $0 / 100 }
            status.usedGB = number(metrics["vram_used_mb"]).map { $0 / 1024 }
            if status.usedGB == nil,
               let percent = number(metrics["memory_used_pct"]),
               let total = status.totalGB {
                status.usedGB = total * percent / 100
            }
            status.headroomGB = number(metrics["headroom_gb"])
                ?? number(metrics["vram_free_mb"]).map { $0 / 1024 }
            if status.headroomGB == nil,
               let total = status.totalGB, let used = status.usedGB {
                status.headroomGB = max(0, total - used)
            }
        }
        if let capabilities = json["capabilities"] as? [[String: Any]] {
            status.capabilities = capabilities.compactMap { entry in
                guard let id = entry["id"] as? String else { return nil }
                var settings: [String: String] = [:]
                for (key, value) in entry["settings"] as? [String: Any] ?? [:] {
                    settings[key] = (value as? String) ?? number(value).map {
                        $0 == $0.rounded() ? String(Int($0)) : String($0)
                    } ?? String(describing: value)
                }
                return PeerCapability(
                    id: id,
                    kind: entry["kind"] as? String ?? "",
                    ready: entry["ready"] as? Bool ?? false,
                    peakGB: number(entry["peak_gb"]) ?? number(entry["peak_vram_gb"]),
                    typicalSeconds: number(entry["typical_seconds"]),
                    detail: entry["detail"] as? String,
                    description: entry["description"] as? String,
                    enabled: entry["enabled"] as? Bool,
                    settings: settings,
                    supportedParameters: entry["supported_parameters"] as? [String] ?? [],
                    supportedJobActions: entry["supported_job_actions"] as? [String] ?? []
                )
            }
        }
        // The queue itself (hub #128): what runs, what waits. Absent on older nodes.
        if let queue = json["queue"] as? [String: Any] {
            status.runningJob = (queue["running"] as? [String: Any]).flatMap {
                Self.parseJob($0, running: true)
            }
            status.pendingJobs = (queue["pending"] as? [[String: Any]] ?? [])
                .compactMap { Self.parseJob($0, running: false) }
        }
        status.gpuConsumer = (json["metrics"] as? [String: Any])?["gpu_consumer"] as? String
        status.decisions = (json["decisions"] as? [String: Any]).map(Self.parseDecisions)
    }

    private nonisolated static func parseJob(
        _ json: [String: Any], running: Bool
    ) -> PeerJob? {
        guard let id = (json["id"] as? String) ?? number(json["id"]).map({ String(Int($0)) })
        else { return nil }
        return PeerJob(
            id: id,
            kind: json["kind"] as? String ?? "job",
            running: running,
            progress: number(json["progress"]),
            startedAt: number(json["started_at"]).map(Date.init(timeIntervalSince1970:)),
            submittedBy: json["submitted_by"] as? String
        )
    }

    /// JSON numbers arrive as whatever the decoder felt like — NSNumber, Int, Double —
    /// and a field that parses on one shape and not another is a silent blank on the
    /// dashboard. One door for all of them.
    private nonisolated static func number(_ value: Any?) -> Double? {
        let result: Double?
        switch value {
        case let double as Double: result = double
        case let int as Int: result = Double(int)
        default: result = nil
        }
        guard let result, result.isFinite, abs(result) <= 1_000_000_000_000 else {
            return nil
        }
        return result
    }

    // MARK: - In-app repairs

    /// A fix the app runs itself instead of dictating a Terminal command. If the error
    /// message knows the exact command, the button belongs next to the message.
    @Observable
    public final class RepairJob: Identifiable {
        public let id: String
        public var stage: String = "Starting…"
        public var error: String?
        var task: Task<Void, Never>?
        /// Set by Stop. The job stays listed, saying so, until its process has exited, so the
        /// Install button cannot come back and start a second copy beside the one still dying.
        var stopping = false
        @ObservationIgnored var lastStageUpdate = Date.distantPast

        init(id: String) { self.id = id }
    }

    public private(set) var repairs: [String: RepairJob] = [:]
    /// Where the running repairs' processes are kept for Stop and for quitting. Tests give a
    /// model its own, so stopping everything in one cannot reach another suite's steps.
    @ObservationIgnored var runningRepairs = RepairProcess.Running.shared

    public struct RepairStep: Sendable {
        public var executable: URL
        public var arguments: [String]
        public var currentDirectory: URL?
        /// Shown while this step runs, ahead of the tool's own output.
        public var label: String

        public init(executable: URL, arguments: [String], currentDirectory: URL?, label: String) {
            self.executable = executable
            self.arguments = arguments
            self.currentDirectory = currentDirectory
            self.label = label
        }

        /// A planned install command, labelled the way the progress line reads it.
        init(_ command: PinnedInstall.Command) {
            self.init(
                executable: command.executable, arguments: command.arguments,
                currentDirectory: command.workingDirectory, label: "\(command.label) —"
            )
        }
    }

    /// Shows a plan that could not be made — no Python the locks cover, say — where the
    /// install's own progress and failures appear, before anything has run.
    func failRepair(id: String, message: String) {
        guard repairs[id] == nil else { return }
        let job = RepairJob(id: id)
        job.error = message
        repairs[id] = job
    }

    /// Runs the steps in order, streaming the tool's output into `stage` (throttled — a
    /// compiler emits thousands of lines), and re-probes on success.
    func runRepair(id: String, steps: [RepairStep], onSuccess: @escaping @MainActor () -> Void) {
        guard repairs[id] == nil else { return }
        let job = RepairJob(id: id)
        repairs[id] = job

        let running = runningRepairs
        job.task = Task { [weak self] in
            var completed = 0
            for step in steps {
                if Task.isCancelled { break }
                await MainActor.run { if !job.stopping { job.stage = step.label } }
                let process = RepairProcess(running: running)
                let outcome = await withTaskCancellationHandler {
                    await Self.runProcess(step: step, process: process) { line in
                        Task { @MainActor in
                            guard let self else { return }
                            let job = self.repairs[id]
                            guard let job, !job.stopping,
                                  Date().timeIntervalSince(job.lastStageUpdate) > 0.25
                            else { return }
                            job.lastStageUpdate = Date()
                            job.stage = "\(step.label) \(line)"
                        }
                    }
                } onCancel: {
                    process.stop()
                }
                process.exited()
                if let failure = outcome {
                    // A step Stop killed fails too; that is the stop, not something to show.
                    if Task.isCancelled { break }
                    await MainActor.run { job.error = failure }
                    return
                }
                completed += 1
            }
            // Stopped or not, the step's process has exited by now, so the job can go and the
            // Install button come back.
            await MainActor.run {
                guard let self, self.repairs[id] === job else { return }
                self.repairs[id] = nil
                if completed == steps.count { onSuccess() }
            }
        }
    }

    /// Stops a running repair, or clears a failed one so it can be tried again.
    public func cancelRepair(_ id: String) {
        guard let job = repairs[id] else { return }
        guard job.error == nil, let task = job.task else {
            repairs[id] = nil
            return
        }
        job.stopping = true
        job.stage = "Stopping…"
        task.cancel()
    }

    /// Runs one process to completion off the main actor; returns nil on success or a
    /// human-sized failure message. `process` learns the pid as it starts, which is how Stop
    /// and quitting reach it.
    ///
    /// Done means the output has ended as well as the process. The two are noticed on
    /// different queues, and answering on the exit alone could run ahead of the last read —
    /// dropping the final line, which for a failing step is the one that says why, and
    /// sometimes leaving an empty message. The wait for the end of the output is bounded:
    /// something a step starts can hold the pipe open long after the step has finished.
    nonisolated static func runProcess(
        step: RepairStep, process handle: RepairProcess = RepairProcess(),
        outputGrace: TimeInterval = 2,
        onLine: @Sendable @escaping (String) -> Void
    ) async -> String? {
        await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = step.executable
            process.arguments = step.arguments
            if let cwd = step.currentDirectory { process.currentDirectoryURL = cwd }
            let pipe = Pipe()
            process.standardOutput = pipe
            process.standardError = pipe
            process.standardInput = FileHandle.nullDevice

            let tail = TailBox()
            let outputEnded = DispatchSemaphore(value: 0)
            pipe.fileHandleForReading.readabilityHandler = { handle in
                let data = handle.availableData
                guard !data.isEmpty else {
                    handle.readabilityHandler = nil
                    outputEnded.signal()
                    return
                }
                for line in String(decoding: data, as: UTF8.self)
                    .split(separator: "\n", omittingEmptySubsequences: true)
                {
                    let text = String(line).trimmingCharacters(in: .whitespaces)
                    guard !text.isEmpty else { continue }
                    tail.append(text)
                    onLine(text)
                }
            }
            process.terminationHandler = { finished in
                // Reaped: nothing may signal this pid while the output drains, since the
                // kernel is free to hand it on.
                handle.exited()
                // Off Foundation's queue: the wait below may be a couple of seconds.
                DispatchQueue.global(qos: .utility).async {
                    _ = outputEnded.wait(timeout: .now() + outputGrace)
                    pipe.fileHandleForReading.readabilityHandler = nil
                    if finished.terminationStatus == 0 {
                        continuation.resume(returning: nil)
                    } else {
                        continuation.resume(returning: tail.lastLines(4).joined(separator: "\n"))
                    }
                }
            }
            do {
                try process.run()
                handle.launched(process)
            } catch {
                continuation.resume(returning: error.localizedDescription)
            }
        }
    }

    /// Bounded, lock-guarded tail of a process's output for failure messages.
    private final class TailBox: @unchecked Sendable {
        private var lines: [String] = []
        private let lock = NSLock()
        func append(_ line: String) {
            lock.lock()
            lines.append(line)
            if lines.count > 40 { lines.removeFirst(lines.count - 40) }
            lock.unlock()
        }
        func lastLines(_ count: Int) -> [String] {
            lock.lock()
            defer { lock.unlock() }
            return Array(lines.suffix(count))
        }
    }

    /// The one-time hy3d build, run for the user — xcodebuild because command-line SwiftPM
    /// never compiles mlx-swift's Metal shaders.
    public func buildHy3DEngine() {
        let package = trellisBaseDirectory
            .appendingPathComponent("hunyuan3d-swift")
        runRepair(id: "hy3d-build", steps: [
            RepairStep(
                executable: URL(fileURLWithPath: "/usr/bin/xcodebuild"),
                arguments: [
                    "-scheme", "hy3d", "-configuration", "Release",
                    "-destination", "platform=macOS,arch=arm64",
                    "-derivedDataPath", ".xcbuild", "build",
                ],
                currentDirectory: package,
                label: "Building the engine —"
            ),
        ]) { [weak self] in
            self?.refreshMeshInstallations()
        }
    }

    /// Sets up MFLUX for image generation: a private Python environment plus its hash-locked
    /// packages (`MFluxRuntime.installPlan`). The venv step is instant; the install downloads
    /// a few hundred megabytes.
    public func installMFlux() {
        let steps: [RepairStep]
        do {
            steps = try MFluxRuntime.installPlan(
                basePython: PinnedInstall.basePython(for: PinnedInstall.mfluxPythons)
            ).map(RepairStep.init)
        } catch {
            failRepair(id: "mflux-install", message: error.localizedDescription)
            return
        }
        runRepair(id: "mflux-install", steps: steps) { [weak self] in
            self?.rediscoverRuntimes()
        }
    }

    // MARK: - Image-to-3D chaining

    /// Set while a "describe it" draft from the 3D tab is rendering: the next finished image
    /// becomes the 3D source, so the two tools chain without the user ferrying files.
    public private(set) var routeNextImageToMesh = false
    /// Set while a character's mouth-open drawing is being generated, so the finished
    /// image goes to that character instead of sitting in the gallery.
    public internal(set) var routeNextImageToPersonaMouth: String?

    /// Drafts an image from the composer prompt and routes the result to the 3D tab's
    /// source slot. Same queue and models as the Images tab — one pipeline, two doors.
    public func draftImageForMesh() {
        routeNextImageToMesh = true
        generateImage()
    }

    /// Hands an already-generated image to the 3D tab — the "Make it 3D" button.
    public func makeImage3D(_ image: URL) {
        meshInputImage = image
        selectedTab = .threeD
    }

    // MARK: - Image revision (img2img)

    /// Puts the composer in revision mode: generation starts from this image instead of
    /// noise, and the prompt describes the change. Sticky until ended — iterating on one
    /// image is the whole point — and visible the whole time via the composer banner.
    public func beginImageRevision(from image: URL) {
        imageConfiguration.initImage = image
    }

    public func endImageRevision() {
        imageConfiguration.initImage = nil
    }

    /// Revises the 3D tab's drafted source image in place: img2img from the current draft,
    /// routed back into the source slot. The words describe the change; the composition
    /// survives, which is what keeps the regenerated mesh recognizably the same object.
    public func reviseDraftForMesh() {
        guard let base = meshInputImage else { return }
        imageConfiguration.initImage = base
        draftImageForMesh()
    }

    public func meshPlanner() -> MeshPlanner { MeshPlanner(profile: profile) }

    public func meshPlan(
        for entry: MeshEntry, configuration: MeshConfiguration
    ) -> MeshPlan {
        meshPlanner().plan(
            entry: entry, configuration: configuration,
            otherAppsInUse: memoryUnavailableDuringImage
        )
    }

    /// Set when a mesh had to be written somewhere other than the configured directory.
    public internal(set) var meshOutputWarning: String?

    /// One folder per generation: a mesh is several files, and interleaving two jobs' GLB,
    /// OBJ and textures in one directory would make "which texture goes with which mesh"
    /// a puzzle. Falls back to the temporary directory like images do — and says so, since
    /// a silently relocated result is a result the user cannot find.
    func nextMeshOutputLocation() -> (directory: URL, baseName: String) {
        let baseName = Settings.meshBaseName()
        let root = settings.resolvedMeshOutputDirectory
        do {
            try FileManager.default.createDirectory(
                at: root, withIntermediateDirectories: true
            )
            meshOutputWarning = nil
            return (root.appendingPathComponent(baseName), baseName)
        } catch {
            meshOutputWarning =
                "Could not write to \(root.path) — saving to the temporary folder instead. "
                + "Check the save location in Settings → 3D toolkit."
            return (
                FileManager.default.temporaryDirectory.appendingPathComponent(baseName),
                baseName
            )
        }
    }

    func makeMeshRuntime(for entry: MeshEntry) -> (any MeshRuntime)? {
        if let meshRuntimeFactory { return meshRuntimeFactory(entry) }
        let base = trellisBaseDirectory
        switch entry.backend {
        case .trellis:
            return TrellisRuntime(base: base)
        case .hunyuan:
            return HunyuanRuntime(
                base: base,
                weightsSlot: Self.hunyuanWeightsSlot(for: entry.id),
                modelName: entry.name,
                defaultSteps: entry.defaultSteps ?? 30
            )
        case .latoRemote:
            let configured = settings.lato2ServiceURL
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard let url = URL(string: configured) else { return nil }
            return Lato2Runtime(
                baseURL: url, token: Self.lato2Credential(for: url, in: swarmConfig)
            )
        case .unsupported:
            return nil
        }
    }

    /// The bearer the LATO.2 lane presents: whatever this Mac holds for the swarm peer at
    /// that address — its own per-client token, else the shared one — exactly as the video,
    /// image and chat lanes send it. The service URL is typed separately from the swarm, so
    /// it is matched to a peer by origin; one that matches no peer gets nothing, because
    /// the registry is also the list of places a swarm credential may go.
    nonisolated static func lato2Credential(for url: URL, in config: SwarmConfig?) -> String? {
        guard let config,
              let peer = config.peers.first(where: { peer in
                  URL(string: peer.baseURL.trimmingCharacters(in: .whitespaces))
                      .map { RemoteURLPolicy.sameOrigin($0, url) } ?? false
              })
        else { return nil }
        return config.bearer(forPeer: peer.name)
    }

    /// Queues the composer's current image. Same warn-don't-refuse policy as images.
    public func generateMesh() {
        guard let entry = MeshCatalog.entry(id: selectedMeshModel),
              let image = meshInputImage else { return }

        let plan = meshPlan(for: entry, configuration: meshConfiguration)
        if !plan.verdict.isUsable {
            alert = AlertContent(
                title: "This may not fit in memory",
                message: "\(entry.name) would peak at \(plan.peak.formatted) against a "
                    + "\(plan.budget.formatted) budget. The run is queued anyway — expect "
                    + "swapping and a long wait, or cancel and free memory first."
            )
        }

        meshQueue.append(MeshJob(
            image: image, configuration: meshConfiguration,
            modelID: entry.id, modelName: entry.name
        ))
        advanceMeshQueue()
    }

    /// The mesh twin of `renderQueued(_: ImageJob)`, and for the same reasons: one queue, one
    /// Stop button, one process at a time.
    func renderQueued(_ job: MeshJob) async throws -> MeshResult {
        var job = job
        let waiter = RenderWaiter<MeshResult>()
        job.waiter = waiter
        meshQueue.append(job)
        advanceMeshQueue()
        return try await waiter.wait()
    }

    public func removeQueuedMeshJob(_ id: MeshJob.ID) {
        for job in meshQueue where job.id == id {
            job.waiter?.finish(.failure(QueuedRenderError.removedFromQueue))
        }
        meshQueue.removeAll { $0.id == id }
    }

    private func advanceMeshQueue() {
        guard !isGeneratingMesh, !meshQueue.isEmpty else { return }
        let job = meshQueue.removeFirst()
        currentMeshJob = job
        runMeshJob(job)
    }

    private func runMeshJob(_ job: MeshJob) {
        noteActivity()
        guard let entry = MeshCatalog.entry(id: job.modelID),
              let runtime = makeMeshRuntime(for: entry) else {
            let reason = "No runtime available for \(job.modelName)."
            currentMeshJob = nil
            meshState = .failed(message: reason)
            job.waiter?.finish(.failure(MeshRuntimeError.notInstalled(reason)))
            meshEndings.record(RenderEnding(
                jobID: job.id, title: job.modelName,
                outcome: .failure(MeshRuntimeError.notInstalled(reason))
            ))
            // The next job still gets its turn: a caller queued behind this one is holding a
            // connection, and nothing else would start it until somebody queued another.
            advanceMeshQueue()
            return
        }
        let (directory, baseName) = nextMeshOutputLocation()
        let request = MeshRequest(
            image: job.image, configuration: job.configuration,
            outputDirectory: directory, baseName: baseName
        )

        meshState = .starting(stage: "Starting \(job.modelName)…")
        meshProgress = nil
        meshWasCancelled = false
        activeMeshRuntime = runtime

        // As for images: the job's own caller decides the paid lanes, not the job before it.
        meshTask = PaidLanes.$allowed.withValue(job.paidLanesAllowed) { Task { [weak self] in
            // Told to the caller once, on the way out, as on the image paths.
            var outcome: Result<MeshResult, any Error> = .failure(MeshRuntimeError.noMeshProduced)
            defer {
                job.waiter?.finish(outcome)
                self?.meshEndings.record(RenderEnding(
                    jobID: job.id, title: job.modelName, outcome: outcome.map(\.primaryFile)
                ))
                Task { @MainActor in
                    guard let self else { return }
                    self.meshTask = nil
                    self.activeMeshRuntime = nil
                    self.currentMeshJob = nil
                    self.advanceMeshQueue()
                }
            }
            do {
                for try await event in try await runtime.generate(request) {
                    guard let self else { return }
                    switch event {
                    case .stage(let stage):
                        meshState = .starting(stage: stage)
                        meshProgress = nil
                    case .progress(let fraction):
                        meshProgress = fraction
                    case .finished(let result):
                        meshResults.insert(result, at: 0)
                        meshProgress = nil
                        meshState = .idle
                        outcome = .success(result)
                    }
                }
                // As with images: a stop that ends the stream ends the loop, not in the catch.
                if let self, meshWasCancelled {
                    meshState = .idle
                    meshWasCancelled = false
                    if case .failure = outcome {
                        outcome = .failure(QueuedRenderError.stoppedOnMac)
                    }
                }
            } catch {
                outcome = .failure(error)
                guard let self else { return }
                if meshWasCancelled {
                    meshState = .idle
                    outcome = .failure(QueuedRenderError.stoppedOnMac)
                } else {
                    meshState = .failed(message: error.localizedDescription)
                    // As with images: a caller is told in its answer, not by a dialog here.
                    if job.waiter == nil {
                        alert = AlertContent(
                            title: "Could not generate a 3D model",
                            message: error.localizedDescription
                        )
                    }
                }
                meshWasCancelled = false
            }
        } }
    }

    // MARK: - Recent results on disk

    public struct RecentFile: Identifiable, Equatable, Sendable {
        public var id: String { url.path }
        public var url: URL
        public var date: Date
    }

    /// Images in the output folder, newest first — the session gallery only knows this
    /// launch; the folder knows every launch.
    public func recentImages(limit: Int = 60) -> [RecentFile] {
        let directory = settings.resolvedImageOutputDirectory
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: .skipsHiddenFiles
        )) ?? []
        return urls
            .filter { ["png", "jpg", "jpeg"].contains($0.pathExtension.lowercased()) }
            .map { url in
                RecentFile(
                    url: url,
                    date: (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                        .contentModificationDate ?? .distantPast
                )
            }
            .sorted { $0.date > $1.date }
            .prefix(limit)
            .map { $0 }
    }

    /// Saved meshes rediscovered from the output folder — one generation per subfolder,
    /// reassembled into the same `MeshResult` shape the session gallery uses so the viewer
    /// and the open-externally actions work identically on both.
    public func recentMeshes(limit: Int = 40) -> [MeshResult] {
        let root = settings.resolvedMeshOutputDirectory
        let manager = FileManager.default
        let folders = (try? manager.contentsOfDirectory(
            at: root,
            includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey],
            options: .skipsHiddenFiles
        )) ?? []

        return folders
            .filter { (try? $0.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == true }
            .sorted { lhs, rhs in
                let left = (try? lhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                let right = (try? rhs.resourceValues(forKeys: [.contentModificationDateKey]))?
                    .contentModificationDate ?? .distantPast
                return left > right
            }
            .prefix(limit)
            .compactMap { folder in
                let files = (try? manager.contentsOfDirectory(
                    at: folder, includingPropertiesForKeys: nil, options: .skipsHiddenFiles
                )) ?? []
                let glb = files.first { $0.pathExtension.lowercased() == "glb" }
                let obj = files.first { $0.pathExtension.lowercased() == "obj" }
                guard glb != nil || obj != nil else { return nil }
                return MeshResult(
                    baseName: folder.lastPathComponent,
                    glb: glb,
                    obj: obj,
                    textures: files.filter { $0.pathExtension.lowercased() == "png" },
                    sourceImage: nil,
                    modelName: "",
                    elapsed: 0
                )
            }
    }

    /// What the machine is generating outside the language model, as one status line —
    /// e.g. "Generating image — FLUX.2 klein (4/8)". The Images and 3D pipelines run real
    /// models of their own, so a status surface that says "no model loaded" while a
    /// diffusion model is denoising is lying; every such surface checks this first.
    public var activeGenerationSummary: String? {
        if let job = currentImageJob {
            var line = "Generating image — \(job.modelName)"
            if let progress = imageProgress {
                line += " (\(progress.step)/\(progress.total))"
            }
            return line
        }
        if let job = currentMeshJob {
            var line = "Generating 3D — \(job.modelName)"
            if let progress = meshProgress {
                line += " (\(Int(progress * 100))%)"
            }
            return line
        }
        if isSpeaking {
            return voiceStage.map { "Speaking — \($0)" } ?? "Generating speech"
        }
        if isTranscribing {
            return "Transcribing audio"
        }
        if isGeneratingVideo {
            return videoStage.map { "Generating video — \($0)" } ?? "Generating video"
        }
        return nil
    }

    // MARK: - Voice

    public var selectedVoiceModel = VoiceCatalog.kokoro.id
    public var selectedTranscriber = VoiceCatalog.whisperTurbo.id
    public var voiceText = ""
    public var selectedPresetVoice = "af_heart"
    public var voiceReferenceAudio: URL?
    public var voiceReferenceText = ""

    let voiceRuntime = VoiceRuntime()
    /// Its remote counterpart, used only for entries whose backend is `.cloud`.
    let cloudAudioRuntime: CloudAudioRuntime
    @ObservationIgnored var cloudAudioTask: Task<Void, Never>?
    @ObservationIgnored var cloudAudioJobID: UUID?
    /// The local speech, music or sound-effect job, kept so Cancel stops that job itself.
    @ObservationIgnored var localVoiceTask: Task<Void, Never>?
    /// Which model the Music card composes with — local by default, and only ever a remote
    /// one if someone picked it.
    public var selectedMusicModel = VoiceCatalog.minimaxMusic.id
    public private(set) var isSpeaking = false
    public private(set) var voiceStage: String?

    /// `isSpeaking` and `voiceStage` are `private(set)`, which in Swift means this file and
    /// no other. The remote audio path lives in AppModel+Cloud, so it drives them through
    /// these three seams rather than the properties being opened up to everything.
    func setVoiceStage(_ stage: String?) { voiceStage = stage }

    func beginVoiceJob(stage: String) {
        isSpeaking = true
        voiceStage = stage
        voiceError = nil
    }

    func endVoiceJob() {
        isSpeaking = false
        voiceStage = nil
    }
    public internal(set) var speechResults: [SpeechResult] = []
    public private(set) var isTranscribing = false
    public private(set) var transcriptions: [TranscriptionResult] = []
    public var voiceError: String?

    public func voiceInstallation(for entry: VoiceEntry) -> VoiceInstallation {
        VoiceRuntime.installation(for: entry)
    }

    public func speak() {
        let text = voiceText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSpeaking,
              let entry = voiceEntry(id: selectedVoiceModel) else { return }
        if entry.backend == .cloud {
            speakOnProvider(entry: entry, text: text)
            return
        }

        let request = SpeechRequest(
            entryID: entry.id,
            text: text,
            voice: entry.voices.isEmpty ? nil : selectedPresetVoice,
            referenceAudio: entry.supportsCloning ? voiceReferenceAudio : nil,
            referenceText: voiceReferenceText.isEmpty ? nil : voiceReferenceText,
            hubCache: settings.resolvedEngineCacheDirectory,
            outputDirectory: settings.resolvedVoiceOutputDirectory
        )
        runAudioJob(request)
    }

    public func transcribe(_ audio: URL) {
        guard !isTranscribing else { return }
        isTranscribing = true
        voiceError = nil
        noteActivity()
        let entryID = selectedTranscriber
        Task {
            defer { isTranscribing = false }
            do {
                let result = try await voiceRuntime.transcribe(
                    audio: audio, entryID: entryID,
                    hubCache: settings.resolvedEngineCacheDirectory
                ) { stage in
                    Task { @MainActor in self.voiceStage = stage }
                }
                transcriptions.insert(result, at: 0)
            } catch {
                voiceError = error.localizedDescription
            }
        }
    }

    /// Stops the job the Voice card's Cancel belongs to — the one `isSpeaking` is about —
    /// and nothing else. `VoiceRuntime.cancel()` terminates whichever process that runtime
    /// started last, which can be a transcription running beside the job being cancelled.
    public func cancelVoice() {
        if let cloudAudioTask, let cloudAudioJobID {
            cloudAudioTask.cancel()
            voiceStage = "Stopping…"
            Task { await cloudAudioRuntime.cancel(jobID: cloudAudioJobID) }
            return
        }
        // The runtime's wait loop notices its own task's cancellation and terminates the
        // process that task started.
        localVoiceTask?.cancel()
    }

    // MARK: - Music and sound effects

    public var musicCaption = ""
    public var musicLyrics = ""
    public var musicDuration = 30
    public var sfxText = ""
    public var sfxDuration = 6

    /// One shared runner, one job at a time — deliberately: every generator here loads
    /// a model into the same unified memory, and two at once would swap, not overlap.
    public func composeMusic() {
        let caption = musicCaption.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !caption.isEmpty else { return }
        if let entry = voiceEntry(id: selectedMusicModel), entry.backend == .cloud {
            composeOnProvider(entry: entry, caption: caption)
            return
        }
        runAudioJob(SpeechRequest(
            entryID: VoiceCatalog.minimaxMusic.id,
            text: caption,
            lyrics: musicLyrics,
            durationSeconds: musicDuration,
            hubCache: settings.resolvedEngineCacheDirectory,
            outputDirectory: settings.resolvedVoiceOutputDirectory
        ))
    }

    public func generateSoundEffect() {
        let text = sfxText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        runAudioJob(SpeechRequest(
            entryID: VoiceCatalog.mossSoundEffect.id,
            text: text,
            durationSeconds: sfxDuration,
            hubCache: settings.resolvedEngineCacheDirectory,
            outputDirectory: settings.resolvedVoiceOutputDirectory
        ))
    }

    private func runAudioJob(_ request: SpeechRequest) {
        startLocalVoiceJob {
            try await self.voiceRuntime.speak(request) { stage in
                Task { @MainActor in self.voiceStage = stage }
            }
        }
    }

    /// One local audio job — speech, music or a sound effect — kept in `localVoiceTask` so
    /// the card's Cancel stops exactly this one.
    func startLocalVoiceJob(_ work: @escaping @MainActor () async throws -> SpeechResult) {
        guard !isSpeaking else { return }
        isSpeaking = true
        voiceStage = "Starting"
        voiceError = nil
        noteActivity()
        localVoiceTask = Task {
            defer {
                isSpeaking = false
                voiceStage = nil
                localVoiceTask = nil
            }
            do {
                speechResults.insert(try await work(), at: 0)
            } catch {
                voiceError = error.localizedDescription
            }
        }
    }

    // MARK: - Live transcription

    private let micRecorder = MicRecorder()
    public private(set) var isLiveTranscribing = false
    public private(set) var liveTranscript = ""
    private var liveTask: Task<Void, Never>?

    public func startLiveTranscription() {
        guard !isLiveTranscribing else { return }
        Task {
            guard await micRecorder.requestPermission() else {
                voiceError = "Microphone access was declined — allow Silicon Optimizer "
                    + "under System Settings → Privacy & Security → Microphone."
                return
            }
            do {
                try micRecorder.start()
            } catch {
                voiceError = "The microphone didn't start."
                return
            }
            isLiveTranscribing = true
            liveTranscript = ""
            voiceError = nil
            liveTask = Task { await liveTranscriptionLoop() }
        }
    }

    /// Every few seconds the transcriber gets a complete snapshot of everything said so
    /// far and the display is replaced wholesale. Each pass loads the model fresh — the
    /// price of process-per-call transcription — so "live" here means a few seconds
    /// behind, which the UI says out loud.
    private func liveTranscriptionLoop() async {
        let entryID = selectedTranscriber
        while isLiveTranscribing && !Task.isCancelled {
            try? await Task.sleep(for: .seconds(4))
            guard isLiveTranscribing, micRecorder.recordedSeconds > 1 else { continue }
            let snapshot = FileManager.default.temporaryDirectory
                .appendingPathComponent("live-\(UUID().uuidString.prefix(6)).wav")
            defer { try? FileManager.default.removeItem(at: snapshot) }
            do {
                try micRecorder.writeSnapshot(to: snapshot)
                let result = try await voiceRuntime.transcribe(
                    audio: snapshot, entryID: entryID,
                    hubCache: settings.resolvedEngineCacheDirectory
                ) { _ in }
                if isLiveTranscribing { liveTranscript = result.text }
            } catch {
                // A transient miss keeps the last good transcript on screen.
            }
        }
    }

    /// Stops listening, saves the recording beside the generated audio, and runs one
    /// final full pass so the last words make it into the transcript list.
    public func stopLiveTranscription() {
        guard isLiveTranscribing else { return }
        micRecorder.stop()
        isLiveTranscribing = false
        liveTask?.cancel()
        liveTask = nil
        guard micRecorder.recordedSeconds > 1 else { return }

        let directory = settings.resolvedVoiceOutputDirectory
        let recording = directory.appendingPathComponent(
            VoiceRuntime.outputName().replacingOccurrences(
                of: "silicon-voice", with: "silicon-recording"
            )
        )
        let entryID = selectedTranscriber
        isTranscribing = true
        Task {
            defer { isTranscribing = false }
            do {
                try FileManager.default.createDirectory(
                    at: directory, withIntermediateDirectories: true
                )
                try micRecorder.writeSnapshot(to: recording)
                let result = try await voiceRuntime.transcribe(
                    audio: recording, entryID: entryID,
                    hubCache: settings.resolvedEngineCacheDirectory
                ) { _ in }
                liveTranscript = result.text
                transcriptions.insert(result, at: 0)
            } catch {
                voiceError = error.localizedDescription
            }
        }
    }

    /// One click sets up the shared environment and mlx-audio inside it. The package
    /// list is exactly what a real end-to-end run needed: misaki and its G2P chain for
    /// Kokoro (num2words, spacy and its small English model, phonemizer) plus the
    /// espeakng-loader wheel that carries the espeak library misaki otherwise only
    /// finds via Homebrew — each at a reviewed version and digest
    /// (`VoiceRuntime.toolsInstallPlan`). The spacy model comes by its release URL
    /// because spacy's own downloader shells out to uv and dies outside an activated
    /// environment.
    public func installVoiceTools() {
        let steps: [RepairStep]
        do {
            steps = try VoiceRuntime.toolsInstallPlan(
                basePython: PinnedInstall.basePython(for: PinnedInstall.voicePythons)
            ).map(RepairStep.init)
        } catch {
            failRepair(id: "voice-install", message: error.localizedDescription)
            return
        }
        runRepair(id: "voice-install", steps: steps) { }
    }

    /// LuxTTS pins transformers to the 4.x line while mflux and mlx-audio need 5.x, so
    /// it gets an environment of its own — sharing one quietly breaks whichever family
    /// installed first. Its source, its LinaCodec and its packages are all pinned
    /// (`VoiceRuntime.luxTTSInstallPlan`).
    public func installLuxTTS() {
        let steps: [RepairStep]
        do {
            steps = try VoiceRuntime.luxTTSInstallPlan(
                basePython: PinnedInstall.basePython(for: PinnedInstall.luxTTSPythons),
                git: URL(fileURLWithPath: "/usr/bin/git")
            ).map(RepairStep.init)
        } catch {
            failRepair(id: "luxtts-install", message: error.localizedDescription)
            return
        }
        runRepair(id: "luxtts-install", steps: steps) { }
    }

    // MARK: - Video

    public var selectedVideoModel = VideoCatalog.wan22.id
    public var videoPrompt = ""
    public var videoImage: URL?
    public var videoSeconds = 5
    public var videoResolution = "720p"
    public var videoSampling: VideoSampling = .nodeDefault
    /// 0 = Auto in the composer; the wire and queue use nil for omission.
    public var videoH3Steps = 0
    public var videoBatchMode = false
    public internal(set) var isEnqueuingVideoBatch = false
    public var videoBatchPrompts = ""
    public var videoBatchTitle = ""
    public var videoBatchVariations = 1
    public var videoBatchSeed = ""
    public let videoBatchQueue: VideoBatchQueue
    public internal(set) var activeVideoQueueID: String?
    public internal(set) var videoQueueMessage: String?
    @ObservationIgnored var videoQueueTask: Task<Void, Never>?
    @ObservationIgnored var videoQueueRenderTask: Task<VideoResult, any Error>?
    /// Clips "Clear finished" took out of the queue that `/events` has not read yet. See
    /// `noteClearedVideos`.
    @ObservationIgnored var clearedVideoItems: [VideoQueueItem] = []
    /// Reconcile the historical Wan default once a real model-aware advertisement is
    /// available. Later manual choices, including unavailable ones, remain untouched.
    private var hasReconciledInitialVideoSelection = false

    let videoRuntime: NodeVideoRuntime
    // internal(set), not private(set): the control API renders clips through the same
    // state so a chat-requested clip shows its progress in the Video tab too.
    public internal(set) var isGeneratingVideo = false
    public internal(set) var videoStage: String?
    /// How far into the render the node says it is, when it says. Nil means a spinner,
    /// which is the honest answer for a stage nobody can measure.
    public internal(set) var videoProgress: Double?
    public internal(set) var videoResults: [VideoResult] = []
    public var videoError: String?

    /// A capability serves one catalog entry only. Matching the generic `video` kind
    /// made every model look available as soon as any video runner came online.
    nonisolated static func isReadyVideoCapability(
        _ capability: PeerCapability, for entry: VideoEntry
    ) -> Bool {
        // silicon-node advertises one generic `text-to-video` capability and picks the
        // model from the request's `model` field, so that capability serves every entry
        // its /v1/text-to-video accepts (Wan, both LTX variants). A node that cannot run
        // one of them refuses the submit with a message the app surfaces. Exact ids are
        // for nodes that advertise per model, like the local Phosphene/LTX adapter.
        let modelMatches = capability.id == entry.capabilityID
            || (capability.id == VideoCatalog.genericCapabilityID
                && entry.acceptsGenericTextToVideo)
        return capability.kind == NodeVideoRuntime.capabilityKind
            && modelMatches
            && capability.ready
            && capability.enabled != false
    }

    nonisolated static func videoCapability(
        for entry: VideoEntry, on peer: PeerStatus
    ) -> PeerCapability? {
        peer.capabilities.first { isReadyVideoCapability($0, for: entry) }
    }

    nonisolated static func videoCapableNode(
        for entry: VideoEntry, among peers: [PeerStatus]
    ) -> PeerStatus? {
        peers.first { peer in
            peer.reachable && videoCapability(for: entry, on: peer) != nil
        }
    }

    /// The first reachable node advertising the selected model's exact capability.
    public var videoCapableNode: PeerStatus? {
        guard let entry = VideoCatalog.entry(id: selectedVideoModel) else { return nil }
        return videoCapableNode(for: entry)
    }

    public func videoCapableNode(for entry: VideoEntry) -> PeerStatus? {
        Self.videoCapableNode(for: entry, among: swarmPeers)
    }

    public func videoCapability(
        for entry: VideoEntry, on peer: PeerStatus
    ) -> PeerCapability? {
        Self.videoCapability(for: entry, on: peer)
    }

    private func reconcileInitialVideoSelection() {
        guard !hasReconciledInitialVideoSelection,
              let firstAvailable = VideoCatalog.all.first(where: {
                  Self.videoCapableNode(for: $0, among: swarmPeers) != nil
              })
        else { return }
        hasReconciledInitialVideoSelection = true

        // Only the untouched historical default is eligible for an automatic switch.
        // A user may deliberately select H3 while its large install is still underway.
        guard selectedVideoModel == VideoCatalog.wan22.id,
              Self.videoCapableNode(for: VideoCatalog.wan22, among: swarmPeers) == nil
        else {
            return
        }
        selectedVideoModel = firstAvailable.id
        videoSeconds = firstAvailable.normalizedSeconds(videoSeconds)
    }

    public func generateVideo() {
        let prompt = videoPrompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !prompt.isEmpty else { return }
        guard let entry = VideoCatalog.entry(id: selectedVideoModel) else {
            videoError = "Unknown video model \(selectedVideoModel)."
            return
        }
        let seconds = entry.normalizedSeconds(
            ControlAPI.VideoGenerateRequest.clampedSeconds(videoSeconds)
        )
        videoSeconds = seconds
        if entry.id == "hailuo-h3", videoSampling.h3Turbo != nil,
           videoCapableNode(for: entry) != nil, !supportsH3Sampling {
            videoError = "Update the video node to use per-clip sampling, or choose Renderer default."
            return
        }
        videoError = nil

        let request = VideoRequest(
            entryID: entry.id,
            prompt: prompt,
            image: entry.supportsImageInput ? videoImage : nil,
            seconds: seconds,
            resolution: videoResolution,
            outputDirectory: settings.resolvedVideoOutputDirectory,
            h3Turbo: entry.id == "hailuo-h3" ? videoSampling.h3Turbo : nil,
            h3Steps: composerH3Steps
        )
        do {
            _ = try enqueueSingleVideo(request)
            // Only clear the draft once the queue has durably accepted it.
            videoPrompt = ""
            videoImage = nil
        } catch {
            videoError = error.localizedDescription
        }
    }

    /// Stop local following, not the remote renderer. Retain the receipt for recovery.
    public func cancelVideo(_ requestedID: String? = nil) {
        guard let id = requestedID ?? activeVideoQueueID else { return }
        videoQueueAction("stop_following", id: id)
    }

    // MARK: - Personas

    /// The composer line for the selected character, and whether an exported clip
    /// should burn the line in as a caption.
    public var personaLine = ""
    public var includeCaptions = false
    public internal(set) var isPerforming = false
    public internal(set) var performanceStage: String?
    public var personaError: String?
    /// The OBS Browser Source address, resolved once the control server is listening.
    public internal(set) var overlayURL: URL?
    /// Held while a take plays so its meter can drive the overlay, and so stopping
    /// mid-line is possible.
    var livePlayer: AVAudioPlayer?
    /// Where Vision found the selected character's mouth, so the UI can say whether it
    /// found one at all rather than silently animating the wrong part of the picture.
    public internal(set) var personaGeometry: FaceGeometry?

    // MARK: - Live face camera

    var faceCamRuntime: FaceCamRuntime?
    var faceCamTerminationRegistered = false
    public internal(set) var faceCamState: FaceCamRuntime.State = .idle
    public var faceCamError: String?
    public var availableCameras: [String] = []
    public var selectedCameraIndex = 0
    public var faceCamMirror = true
    public var faceCamMouthMask = true
    public var faceCamOpacity = 1.0

    // MARK: - Face tracking

    var trackerRuntime: TrackerRuntime?
    var trackerTerminationRegistered = false
    public internal(set) var trackerState: TrackerRuntime.State = .idle
    public var trackerError: String?
    public var trackerMirror = true
    public var trackerSmoothing = 0.45
    /// Whether the upper body is tracked as well as the face.
    public var trackBody = false
    /// Whether fingers are tracked — another model per frame, so it is opt-in.
    public var trackHands = false

    // MARK: - Photoreal portrait animation

    var portraitAnimator: PortraitAnimator?
    public internal(set) var portraitAnimationState: PortraitAnimator.State = .idle

    /// Same teardown discipline as `cancelImage()`: state clears when the stream ends.
    public func cancelMesh() {
        guard let runtime = activeMeshRuntime else { return }
        meshWasCancelled = true
        meshTask?.cancel()
        meshState = .starting(stage: "Stopping…")
        Task { await runtime.cancel() }
    }

    /// Automatic updates. Created lazily because instantiating Sparkle starts its scheduler.
    public let updates = UpdateController()

    private var sampler = MetricsSampler()
    private var samplingTask: Task<Void, Never>?
    var controlServer: ControlServer?
    /// The restart in flight, if any. Each restart waits for the one before it, so a burst
    /// of them runs stop-then-start strictly in order and exactly one server is live after
    /// the last.
    private var swarmRestart: Task<Void, Never>?
    /// Where `/events` publishes the files renders finished with. The shared table the
    /// control server serves `/media/{id}` from; a test gives the model one of its own, so
    /// nothing it watches is written into the owner's.
    @ObservationIgnored var eventMediaRegistry: MediaRegistry = .shared
    /// Builds the control server. Tests swap this for one that publishes to a scratch
    /// handshake file and a private device registry, so restarting never touches the user's.
    @ObservationIgnored var makeControlServer: @MainActor (AppModel) -> ControlServer = {
        ControlServer(host: $0)
    }

    // MARK: - Init

    public init(
        videoQueue: VideoBatchQueue? = nil,
        videoRuntime: NodeVideoRuntime = NodeVideoRuntime(),
        cloudAudioRuntime: CloudAudioRuntime = CloudAudioRuntime(),
        settings: Settings? = nil
    ) {
        self.profile = HardwareProbe.detect()
        // Tests and previews inject settings instead of reading the user's Keychain. The
        // ordinary application loads the document here and fetches the credential once it is
        // running: see `loadHuggingFaceToken()`.
        self.readsCredentialsFromKeychain = settings == nil
        // The same line again for the Hugging Face cache: a model built with injected settings
        // gets a scratch hub, so no test can resolve `~/.cache/huggingface` — on some Macs a
        // link into a real model library — and remove an image model from it.
        self.fallbackHuggingFaceHub = settings == nil
            ? HuggingFaceHub.directory(home: nil)
            : FileManager.default.temporaryDirectory
                .appendingPathComponent("silicon-test-hub-\(UUID().uuidString)", isDirectory: true)
        self.settings = settings ?? Settings.load()
        self.videoRuntime = videoRuntime
        self.cloudAudioRuntime = cloudAudioRuntime
        self.videoBatchQueue = videoQueue ?? VideoBatchQueue(
            storeURL: ControlAPI.handshakeURL.deletingLastPathComponent()
                .appendingPathComponent("video-queue.json")
        )
    }

    /// Whether the app has been launched before on this machine. Backed by `UserDefaults` so
    /// the first-run window appears exactly once.
    public var hasLaunchedBefore: Bool {
        get { UserDefaults.standard.bool(forKey: "dev.siliconoptimizer.hasLaunched") }
        set { UserDefaults.standard.set(newValue, forKey: "dev.siliconoptimizer.hasLaunched") }
    }

    private var hasStarted = false

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true
        loadHuggingFaceToken()
        if let remembered = Tab(rawValue: settings.lastTab) { selectedTab = remembered }
        reapAbandonedServers()
        // Before discovery, or a custom llama-server path from Settings is ignored until the
        // Settings window happens to re-run discovery, and the app launches models on
        // whatever build Homebrew or PATH offers instead.
        RuntimeLocator.customPaths = settings.customRuntimePaths
        selector = RuntimeSelector.discover()
        // A PrismML fork fetched before its archive was pinned is no longer run; replace it
        // with the reviewed one (12 MB, digest-checked) so installed ternary models load.
        if PrismRuntime.needsVerifiedRefetch() && !hasPrismTernaryRuntime {
            installPrismRuntime()
        }
        imageRuntime = MFluxRuntime.locate()

        registerServerTermination()
        registerHandshakeCleanup()
        configureJev()
        prepareIdleUnloadNotices()
        beginSampling()
        restartControlServer()
        startGatewayServer()
        startVideoQueueWorker()
        measureStorageIfNeeded()

        Task {
            await refreshLibrary()
            loadConversations()
            if conversations.isEmpty { newConversation() }
        }
        // Keep the swarm view fresh for the whole app, not per view. It used to be
        // polled by whichever screen was open, so a tab left sitting never learned
        // that a node had gained a capability — the Video tab kept saying no node
        // could make video while the node had been advertising it for hours.
        swarmPollTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refreshSwarm()
                try? await Task.sleep(for: .seconds(15))
            }
        }
    }

    // MARK: - Server lifetime

    /// Where the registry mirrors itself between launches, alongside the control handshake.
    static var childProcessStoreURL: URL {
        ControlAPI.handshakeURL
            .deletingLastPathComponent()
            .appendingPathComponent("child-processes.json")
    }

    /// Kills inference servers a previous launch left behind.
    ///
    /// A crash or a force quit runs no termination handler, so the server survives — reparented
    /// to launchd, still holding a model's worth of wired memory and still bound to its port.
    /// The memory is the visible cost; the port is the confusing one, because `harnessPorts()`
    /// finds its configured port occupied, quietly moves to another and *persists* that, so the
    /// number drifts every time it happens.
    ///
    /// Runs before anything allocates a port, so by then the ports are genuinely free.
    private func reapAbandonedServers() {
        let orphans = ChildProcessRegistry.open(at: Self.childProcessStoreURL)
        guard !orphans.isEmpty else { return }
        let killed = ChildProcessRegistry.reap(orphans)
        guard !killed.isEmpty else { return }
        runtimeLog = "Reclaimed \(killed.count) server process(es) left by a previous launch.\n"
            + killed.map { "  pid \($0.pid) — \($0.executablePath)" }.joined(separator: "\n")
    }

    /// Kept alive for as long as the app is: the notification centre holds its delegate
    /// weakly, and a released one silently stops answering the button.
    private var idleNoticeDelegate: IdleUnloadNoticeDelegate?

    private func prepareIdleUnloadNotices() {
        let delegate = IdleUnloadNoticeDelegate { [weak self] in self?.keepModelLoaded() }
        idleNoticeDelegate = delegate
        IdleUnloadNotice.prepare(handler: delegate)
    }

    /// Terminates every child server as the app quits.
    ///
    /// The notification is delivered synchronously and the process exits as soon as the
    /// observers return, so this signals by pid rather than hoping a detached `unload()`
    /// outruns process exit — which it does not, which is why servers were being orphaned.
    private func registerServerTermination() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            ChildProcessRegistry.terminateAll()
            RepairProcess.stopAll()
        }
    }

    /// Stops the control server, if one is up, and starts a fresh one — after any restart
    /// already queued has finished. Launch and `applySwarmSettings()` both come through
    /// here, so a toggle flipped straight after launch waits for the first start too.
    private func restartControlServer() {
        let previous = swarmRestart
        swarmRestart = Task {
            await previous?.value
            await controlServer?.stop()
            await startControlServer()
        }
    }

    /// Returns once every restart queued so far has run. For tests.
    func waitForControlServerRestarts() async {
        await swarmRestart?.value
    }

    /// Publishes the local control API that the MCP bridge talks to, so Claude and ChatGPT can
    /// drive the model this app has loaded rather than starting a second copy of it.
    ///
    /// Returns once the server is listening, or has failed to, and not before: a restart
    /// queued behind this one must stop a server that has actually started, or its listener
    /// outlives the app's reference to it.
    private func startControlServer() async {
        let server = makeControlServer(self)
        controlServer = server
        do {
            // The hard swarm rule lives in the server: exposure without a token
            // silently stays loopback, so a half-configured setup fails safe. So does
            // exposure without a tailnet — there is no interface but the tailscale one.
            let swarm = SwarmConfig.load()
            try await server.start(
                exposeToTailnet: settings.exposeControlOnLAN,
                swarmToken: swarm?.effectiveToken
            )
            await SwarmExposure.shared.refresh(server: server)
        } catch {
            // Not fatal: the app is fully usable without external control.
            libraryError = "Control API unavailable: \(error.localizedDescription)"
        }
    }

    /// The handshake file advertises a live app; make sure a quit does not leave it behind
    /// pointing at a dead port. Registered once at launch: it used to be registered with
    /// every start, so each swarm toggle added another observer.
    private func registerHandshakeCleanup() {
        NotificationCenter.default.addObserver(
            forName: NSApplication.willTerminateNotification, object: nil, queue: .main
        ) { _ in
            try? FileManager.default.removeItem(at: ControlAPI.handshakeURL)
        }
    }

    // MARK: - Metrics sampling

    private func beginSampling() {
        samplingTask?.cancel()
        let sampler = self.sampler
        samplingTask = Task { [weak self] in
            while !Task.isCancelled {
                // Sampling is cheap but not free; do it off the main actor so a slow IORegistry
                // walk can never stutter the UI.
                let sample = await Task.detached(priority: .utility) { sampler.sample() }.value
                guard let self else { return }
                self.ingest(sample)
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func ingest(_ sample: SystemMetrics) {
        metrics = sample
        history.append(sample)
        if history.count > Self.historyLength {
            history.removeFirst(history.count - Self.historyLength)
        }
        probeServerActivity()
        syncWakeAssertion()
        enforceIdleUnload()
    }

    /// Runs the benchmark suite against the loaded model and recalibrates the estimator.
    public func runBenchmark() {
        guard let runtime = activeRuntime, runtimeState.isRunning,
              let loaded = loadedModel, let shape = loaded.shape,
              let configuration = activeConfiguration, benchmarkPhase == nil
        else { return }

        noteActivity()
        let plan = planner().plan(
            shape: shape, quantization: loaded.quantization,
            configuration: configuration, otherAppsInUse: memoryUsedByOtherApps
        )
        // Predict with the *uncalibrated* model, so the benchmark measures the physics rather
        // than grading a previous benchmark's correction.
        let predicted = SpeedEstimator(profile: profile).estimate(
            shape: shape, quantization: loaded.quantization,
            configuration: configuration, plan: plan
        )

        benchmarkPhase = .warmup
        benchmarkReport = nil
        benchmarkFindings = []

        Task {
            defer { benchmarkPhase = nil }
            do {
                let report = try await BenchmarkRunner(runtime: runtime).run(
                    model: loaded, configuration: configuration, predicted: predicted
                ) { phase in
                    Task { @MainActor in self.benchmarkPhase = phase }
                }
                let analyzer = BenchmarkAnalyzer()
                benchmarkReport = report
                benchmarkFindings = analyzer.findings(
                    for: report, configuration: configuration, model: loaded
                )
                // Ground every later estimate in what this Mac actually did.
                settings.speedCalibrations[loaded.catalogID ?? loaded.id] =
                    analyzer.calibration(from: report)
                settings.save()
                // A benchmark is a long generation; do not let it trigger an idle unload.
                noteActivity()
            } catch {
                alert = AlertContent(
                    title: "Benchmark failed", message: error.localizedDescription
                )
            }
        }
    }

    // MARK: - Storage speed

    public private(set) var isMeasuringStorage = false

    /// Measures the library volume's read throughput, once, and caches it.
    ///
    /// This is not cosmetic. Three separate decisions read `ssdReadMBps`: whether to offer
    /// expert streaming at all, how fast a streamed model will generate, and whether to warn
    /// that the volume is too slow for it. With no measurement they all fall back to assuming
    /// a fast internal SSD, so a model library on a slow external disk would be told expert
    /// streaming is a good idea when it is not.
    func measureStorageIfNeeded(force: Bool = false) {
        let volume = Self.volumeIdentifier(for: ModelLibrary.defaultRoot)

        if !force,
           let cached = settings.measuredSSDReadMBps,
           settings.measuredSSDVolumeID == volume {
            profile.ssdReadMBps = cached
            return
        }
        guard !isMeasuringStorage else { return }
        isMeasuringStorage = true

        Task { [weak self] in
            defer { Task { @MainActor in self?.isMeasuringStorage = false } }
            let directory = ModelLibrary.defaultRoot
            try? FileManager.default.createDirectory(
                at: directory, withIntermediateDirectories: true
            )
            // Deliberately small. This runs unprompted on first launch, and a quarter of a
            // gigabyte is enough to separate an internal SSD from a USB enclosure.
            guard let result = try? await StorageBenchmark().run(in: directory, sizeMB: 128)
            else { return }

            guard let self else { return }
            self.profile.ssdReadMBps = result.readMBps
            self.settings.measuredSSDReadMBps = result.readMBps
            self.settings.measuredSSDVolumeID = volume
            self.settings.save()
        }
    }

    /// Identifies the volume a path lives on, so a library moved to another disk is re-measured.
    private static func volumeIdentifier(for url: URL) -> String? {
        var probe = url
        while !FileManager.default.fileExists(atPath: probe.path),
              probe.pathComponents.count > 1 {
            probe = probe.deletingLastPathComponent()
        }
        let values = try? probe.resourceValues(forKeys: [.volumeUUIDStringKey, .volumeNameKey])
        return values?.volumeUUIDString ?? values?.volumeName
    }

    // MARK: - Conversation persistence

    private static var conversationsURL: URL {
        // Overridable so a test run cannot overwrite the owner's own chat history: an
        // `AppModel` built in a test schedules the same debounced save as the real one.
        if let override = ProcessInfo.processInfo.environment["SILICON_CONVERSATIONS_PATH"] {
            return URL(fileURLWithPath: override)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("SiliconOptimizer/conversations.json")
    }

    private var conversationSaveTask: Task<Void, Never>?
    private var isLoadingConversations = false

    private func loadConversations() {
        isLoadingConversations = true
        defer { isLoadingConversations = false }
        guard let data = try? Data(contentsOf: Self.conversationsURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601

        if let archive = try? decoder.decode(ChatArchive.self, from: data) {
            folders = archive.folders
            conversations = archive.conversations
        } else if let legacy = try? decoder.decode([Conversation].self, from: data) {
            // Histories written before folders existed were a bare array. Read them rather
            // than silently starting someone over with an empty sidebar.
            conversations = legacy
        }
        selectedConversationID = conversations.first?.id
    }

    /// Debounced: `conversations` mutates on every streamed token, and writing the whole
    /// transcript to disk that often would peg a core during generation.
    private func scheduleConversationSave() {
        guard !isLoadingConversations else { return }
        conversationSaveTask?.cancel()
        let snapshot = ChatArchive(folders: folders, conversations: conversations)
        conversationSaveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled, self != nil else { return }
            await Self.writeConversations(snapshot)
        }
    }

    private static func writeConversations(_ archive: ChatArchive) async {
        // Resolved on the main actor before hopping off it.
        let url = conversationsURL
        await Task.detached(priority: .background) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            guard let data = try? encoder.encode(archive) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            try? data.write(to: url, options: .atomic)
        }.value
    }

    /// Conversations matching the current search, newest first, pinned handled by the view.
    public func filteredConversations() -> [Conversation] {
        let query = conversationSearch.trimmingCharacters(in: .whitespaces).lowercased()
        guard !query.isEmpty else { return conversations }
        return conversations.filter { conversation in
            if conversation.title.lowercased().contains(query) { return true }
            // Searching message bodies is what makes this useful — titles are just the first
            // line of the opening prompt.
            return conversation.messages.contains { $0.content.lowercased().contains(query) }
        }
    }

    // MARK: - Work in flight

    /// Generations the app is driving that are not the Chat tab's `generationTask` — the MCP
    /// bridge above all, which answers request/response and so never sets one.
    ///
    /// Without this counter those requests are invisible to everything that asks "is anything
    /// running?", and a model would be unloaded, or the Mac allowed to sleep, in the middle of
    /// answering one.
    private var detachedGenerations = 0

    /// Marks a generation as in flight for as long as `body` runs.
    ///
    /// Use this for any generation started from outside the Chat tab. It both holds off the
    /// idle unload and stamps the activity clock at each end, so the interval a long answer
    /// occupies is never mistaken for idleness once it finishes.
    func whileGenerating<T>(_ body: () async throws -> T) async rethrows -> T {
        detachedGenerations += 1
        noteActivity()
        defer {
            detachedGenerations -= 1
            noteActivity()
        }
        return try await body()
    }

    /// Anything that must not be interrupted, whoever started it: the Chat tab, the MCP bridge,
    /// a benchmark, a load still in progress, or a client talking to the server directly.
    ///
    /// `isGenerating` deliberately stays narrower — it drives the Chat tab's own controls — so
    /// every non-UI decision about whether the machine is busy asks this instead.
    var hasWorkInFlight: Bool {
        isGenerating || detachedGenerations > 0 || benchmarkPhase != nil || runtimeState.isBusy
            || serverIsWorking
    }

    // MARK: - Work we cannot see

    /// When the inference server last told us a generation was in flight.
    private var serverLastBusyAt: Date?

    /// Guards against stacking probes on a server too busy to answer the previous one.
    private var serverProbeInFlight = false

    /// How long the server counts as working after it last said so.
    ///
    /// This grace is the point of the whole mechanism. An agent turn in the DeepSeek Harness is
    /// not one long request; it is many, with tool calls, harness-side reasoning and the user
    /// reading in between. Asking "are you busy right now?" lands in one of those gaps as often
    /// as not. Treating a gap as idleness is what unloaded the model mid-conversation.
    ///
    /// It also covers a probe that simply timed out because the server was saturated — the
    /// worst possible moment to conclude that nothing is happening.
    static let serverBusyGrace: TimeInterval = 90

    /// The grace decision on its own, so it can be tested without a server to poll.
    static func serverCountsAsWorking(lastBusyAt: Date?, now: Date) -> Bool {
        guard let lastBusyAt else { return false }
        return now.timeIntervalSince(lastBusyAt) < serverBusyGrace
    }

    /// Whether the inference server is working for somebody, within the grace window.
    private var serverIsWorking: Bool {
        Self.serverCountsAsWorking(lastBusyAt: serverLastBusyAt, now: Date())
    }

    /// Records that the server reported a generation in flight.
    func noteServerBusy(at moment: Date = Date()) {
        serverLastBusyAt = moment
        lastActivityAt = moment
    }

    /// Asks the server whether it is generating, once per metrics tick.
    ///
    /// Clients that speak to the server over HTTP — the harness above all — are invisible to
    /// every app-side signal, so the server is the only witness. It used to be asked once, at
    /// the instant the idle timer happened to fire; asking continuously is what turns a
    /// point-in-time sample into something that can actually protect a long conversation, and
    /// it is what lets a harness generation hold the sleep assertion at all.
    private func probeServerActivity() {
        guard runtimeState.isRunning else {
            serverLastBusyAt = nil
            return
        }
        guard !serverProbeInFlight else { return }
        serverProbeInFlight = true

        Task {
            defer { serverProbeInFlight = false }
            // Only a positive answer counts. A `false` lets the grace window expire on its own,
            // and a `nil` — no /slots on this backend, or no answer in time — must never be
            // read as "idle", which is the mistake this whole path exists to stop making.
            guard await serverBusyVerdict() == true else { return }
            noteServerBusy()
        }
    }

    // MARK: - Idle unload

    /// When the user last did something that needed the model.
    private var lastActivityAt = Date()

    /// Records activity so an idle unload does not fire out from under someone.
    func noteActivity() { lastActivityAt = Date() }

    /// Held while something is running that an idle sleep would destroy.
    private var wakeAssertion: PowerAssertion?

    /// Work that cannot survive the machine sleeping under it.
    ///
    /// Broader than `hasWorkInFlight`, which only governs the language model: an image or mesh
    /// job is minutes of GPU work in a child process and loses just as much to a sleep, and a
    /// video job loses its connection to the node running it. Model downloads are deliberately
    /// absent — those resume.
    ///
    /// Via `hasWorkInFlight` this also covers a generation the harness is driving, which is
    /// the case that matters most: a long agent turn is precisely when nobody is touching the
    /// keyboard, which is precisely what macOS reads as a machine that may as well sleep.
    private var mustStayAwake: Bool {
        hasWorkInFlight || isGeneratingImage || isGeneratingMesh
            || isGeneratingVideo || (!videoBatchQueue.isPaused && videoBatchQueue.pendingCount > 0
                && videoBatchQueue.storageError == nil) || isSpeaking || isTranscribing
    }

    /// Takes or releases the sleep assertion to match what is running.
    ///
    /// Driven from the one-second metrics tick rather than from each call site: converging from
    /// a single place cannot leak an assertion down an error path, and a second of lag is
    /// nothing against macOS's one-minute floor on the idle sleep timer.
    private func syncWakeAssertion() {
        if mustStayAwake, wakeAssertion == nil {
            wakeAssertion = PowerAssertion(reason: "Silicon Optimizer is running a model")
        } else if !mustStayAwake, wakeAssertion != nil {
            wakeAssertion?.release()
            wakeAssertion = nil
        }
    }

    // MARK: - The warning before it

    /// How long before the unload the warning appears.
    ///
    /// Five minutes, unless the whole idle window is short enough that five minutes would mean
    /// warning immediately — then it is half the window, so the warning is always a warning
    /// and never the announcement of something already happening.
    static func warningLead(forIdleMinutes minutes: Int) -> TimeInterval {
        min(5 * 60, Double(minutes) * 60 / 2)
    }

    /// Seconds until the model is unloaded, once that is close enough to say so; nil the rest
    /// of the time. Drives the countdown in the menu bar.
    public var secondsUntilIdleUnload: TimeInterval? {
        guard settings.unloadWhenIdle, loadedModel != nil, !hasWorkInFlight else { return nil }
        let window = Double(settings.idleUnloadMinutes) * 60
        let remaining = window - Date().timeIntervalSince(lastActivityAt)
        guard remaining > 0,
              remaining <= Self.warningLead(forIdleMinutes: settings.idleUnloadMinutes)
        else { return nil }
        return remaining
    }

    /// The model this Mac is about to release. Nil when nothing is close to being unloaded.
    public var modelFacingIdleUnload: InstalledModel? {
        secondsUntilIdleUnload == nil ? nil : loadedModel
    }

    /// Puts the clock back to the start of the idle window.
    ///
    /// The button that calls this says "Keep it loaded", and that is exactly what it does —
    /// it does not switch the setting off, because someone rescuing one model at 11pm has not
    /// decided that models should never be released again.
    public func keepModelLoaded() {
        noteActivity()
        idleWarningShownFor = nil
        IdleUnloadNotice.withdrawWarning()
    }

    /// The activity stamp the current warning belongs to, so one idle stretch produces one
    /// notification rather than one per second.
    private var idleWarningShownFor: Date?

    /// Posts the system notification once per idle stretch.
    ///
    /// A menu-bar app is usually not the front window — often the Mac is not being looked at,
    /// which is the whole reason the model is about to be unloaded — so the countdown in the
    /// popover cannot be the only warning.
    private func announceIdleUnloadIfNeeded() {
        guard let seconds = secondsUntilIdleUnload, let model = loadedModel else {
            // Out of the window: either something happened, or the unload already did.
            if secondsUntilIdleUnload == nil { idleWarningShownFor = nil }
            return
        }
        guard idleWarningShownFor != lastActivityAt else { return }
        idleWarningShownFor = lastActivityAt
        IdleUnloadNotice.post(
            modelName: model.name, minutes: Int((seconds / 60).rounded(.up))
        )
    }

    /// Releases the model after a period of inactivity.
    ///
    /// A loaded model holds tens of gigabytes of wired memory that macOS cannot reclaim on its
    /// own, so leaving one loaded overnight quietly costs the user their whole machine.
    private func enforceIdleUnload() {
        announceIdleUnloadIfNeeded()
        guard settings.unloadWhenIdle, loadedModel != nil, !hasWorkInFlight else { return }
        let idleSeconds = Date().timeIntervalSince(lastActivityAt)
        guard idleSeconds >= Double(settings.idleUnloadMinutes) * 60 else { return }

        Task {
            // One last question after the hops. `probeServerActivity` has already been asking
            // this every second, so a busy server should have refreshed the clock long before
            // now; this catches a generation that started during the wait.
            switch await serverBusyVerdict() {
            case .some(true):
                noteActivity()
                return
            case .none:
                // Could not tell: no /slots on this backend (MLX, mesh peers), or the server
                // was too busy to answer. While the harness is up, killing a possibly-active
                // generation is the worse mistake; without it, this is the same dead server
                // it always was.
                if settings.chatEngine == .harness, case .ready = harnessState {
                    noteActivity()
                    return
                }
            case .some(false):
                break
            }
            // Re-check after the hops: the user may have started generating in the meantime.
            guard !hasWorkInFlight, loadedModel != nil else { return }
            let name = loadedModel?.name
            await unload()
            runtimeState = .idle
            idleWarningShownFor = nil
            if let name { IdleUnloadNotice.postUnloaded(modelName: name) }
        }
        // Reset immediately so the unload is not queued repeatedly while it runs.
        lastActivityAt = Date()
    }

    /// Asks the running server whether a generation is in flight. Returns nil when the
    /// question cannot be answered — an unreachable server, or a backend without `/slots`.
    private func serverBusyVerdict() async -> Bool? {
        // A server still starting or stopping cannot answer, and "cannot answer" is not the
        // same as "free" — mid-load is one of the worst moments to pull a model away.
        guard case .ready(let endpoint) = runtimeState else { return nil }
        var request = URLRequest(url: endpoint.appendingPathComponent("slots"))
        request.timeoutInterval = 3

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200,
              let slots = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]]
        else { return nil }

        return slots.contains { slot in
            // The field has been renamed across llama.cpp versions; accept either spelling.
            if let processing = slot["is_processing"] as? Bool { return processing }
            if let state = slot["state"] as? Int { return state != 0 }
            return false
        }
    }

    /// Wired memory held by everything other than our own model.
    ///
    /// Deliberately wired rather than total used: wired pages cannot be compressed or swapped,
    /// so they are the only ones that genuinely reduce what a model can claim. Charging the
    /// planner for ordinary app memory would make a machine with a browser open look unable to
    /// run anything.
    public var memoryUsedByOtherApps: Bytes {
        let ours = loadedModel != nil ? estimatedResidentBytes : .zero
        return Bytes(max(0, metrics.memoryWired.rawValue - ours.rawValue))
    }

    /// Wired memory that will *still* be held while an image is generated.
    ///
    /// The difference from `memoryUsedByOtherApps` is the loaded language model. Loading a
    /// language model replaces whatever was there, so the planner excludes the current one from
    /// its own budget. Generating an image does not replace anything — llama-server keeps its
    /// weights the whole time — so the loaded model has to be charged against the image.
    ///
    /// Getting this wrong is not a rounding error: a 20 GB model and a 19 GB image run were both
    /// called comfortable on a 38 GB machine, and the machine ran out of memory.
    public var memoryUnavailableDuringImage: Bytes { metrics.memoryWired }

    /// What unloading the current model would give back to an image run.
    public var memoryReclaimableByUnloading: Bytes {
        loadedModel != nil ? estimatedResidentBytes : .zero
    }

    var estimatedResidentBytes: Bytes {
        guard let model = loadedModel, let shape = model.shape,
              let configuration = activeConfiguration else { return .zero }
        return MemoryPlanner(profile: profile)
            .plan(shape: shape, quantization: model.quantization, configuration: configuration)
            .resident
    }

    // MARK: - Library

    /// Applies the configured download destination to the library. Called on every
    /// refresh — the setter is an idempotent actor hop — so a Settings change takes
    /// effect for the very next download without a relaunch.
    public func applyModelLibrarySettings() async {
        await library.setDownloadRoot(settings.resolvedModelLibraryDirectory)
    }

    /// Registers every GGUF found in a folder, so a directory of models from another
    /// machine or an old install becomes loadable in one action instead of one import
    /// panel per file.
    public func adoptModelsFromFolder(_ folder: URL) async {
        let manager = FileManager.default
        let known = Set(installedModels.map(\.primaryFile.path))
        var added = 0
        var skipped = 0
        var failed = 0

        let enumerator = manager.enumerator(
            at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
        )
        while let item = enumerator?.nextObject() as? URL {
            guard item.pathExtension.lowercased() == "gguf",
                  !ModelResolver.isCompanionFile(item.lastPathComponent)
            else { continue }
            // Split models are registered by their head shard only.
            let name = item.lastPathComponent
            if name.contains("-of-"), !name.contains("00001-of-") { continue }
            guard !known.contains(item.path) else {
                skipped += 1
                continue
            }
            do {
                _ = try await library.importExternal(file: item)
                added += 1
            } catch {
                failed += 1
            }
        }
        await refreshLibrary()

        var summary = added == 1 ? "Added 1 model." : "Added \(added) models."
        if skipped > 0 { summary += " \(skipped) already in the library." }
        if failed > 0 { summary += " \(failed) couldn't be read as models." }
        alert = AlertContent(title: "Folder scanned", message: summary)
    }

    public func refreshLibrary() async {
        await applyModelLibrarySettings()
        do {
            try await library.load()
            installedModels = await library.installed
            libraryError = nil
        } catch {
            libraryError = error.localizedDescription
        }
    }

    /// Registers a GGUF file already on disk without copying it — the same path `install()`'s
    /// `saveTo` writes new downloads to, but for a file that already exists wherever it is: moved
    /// there by hand in Finder, or fetched by something other than this app.
    public func importModel(from file: URL, name: String? = nil) async {
        do {
            _ = try await library.importExternal(file: file, name: name)
            await refreshLibrary()
        } catch {
            alert = AlertContent(
                title: "Could not import \(file.lastPathComponent)",
                message: error.localizedDescription
            )
        }
    }

    public func planner() -> MemoryPlanner { MemoryPlanner(profile: profile) }

    public func autoConfigurator() -> AutoConfigurator {
        AutoConfigurator(profile: profile, calibrations: settings.speedCalibrations)
    }

    /// Whether a llama.cpp build with PrismML's ternary kernels is available — the fork the
    /// app fetched, or a main build that carries the types. Stock builds, the bundled one
    /// included, refuse Bonsai's files.
    public var hasPrismTernaryRuntime: Bool {
        selector.available[.llamaCppPrism] != nil
            || selector.available[.llamaCpp]?.hasPrismTernary == true
    }

    // MARK: - PrismML runtime

    /// Progress of fetching PrismML's llama.cpp fork while it runs; nil when idle.
    public struct PrismRuntimeInstall: Sendable {
        public var stage: String
        public var error: String?
    }

    public internal(set) var prismRuntimeInstall: PrismRuntimeInstall?

    /// Fetches PrismML's llama.cpp fork into Application Support and re-probes the
    /// runtimes. Safe to call repeatedly: a fetch in flight is left alone, a failed one
    /// is retried.
    public func installPrismRuntime() {
        if let current = prismRuntimeInstall, current.error == nil { return }
        prismRuntimeInstall = PrismRuntimeInstall(stage: "Preparing reviewed PrismML build")
        Task { [weak self] in
            do {
                _ = try await PrismRuntime.install { progress in
                    Task { @MainActor in
                        self?.prismRuntimeInstall = PrismRuntimeInstall(stage: progress.stage)
                    }
                }
                guard let self else { return }
                self.selector = RuntimeSelector.discover()
                self.prismRuntimeInstall = nil
            } catch {
                self?.prismRuntimeInstall = PrismRuntimeInstall(
                    stage: "Failed", error: error.localizedDescription
                )
            }
        }
    }

    public func plan(
        for entry: ModelEntry, quantization: Quantization, configuration: LoadConfiguration
    ) -> MemoryPlan {
        planner().plan(
            shape: entry.shape, quantization: quantization,
            configuration: configuration, otherAppsInUse: memoryUsedByOtherApps
        )
    }

    public func isInstalled(_ entry: ModelEntry, quantization: Quantization) -> Bool {
        installedModels.contains {
            $0.catalogID == entry.id && $0.quantization == quantization
        }
    }

    // MARK: - Hugging Face search

    public private(set) var remoteResults: [HuggingFaceClient.SearchResult] = []
    public private(set) var isSearchingRemote = false
    public private(set) var remoteSearchError: String?
    /// The query the current results belong to. Nil means nothing has been searched yet, which
    /// is not the same as a search that came back empty — saying "nothing found" before asking
    /// is just wrong.
    public private(set) var completedRemoteQuery: String?

    private var remoteSearchTask: Task<Void, Never>?

    /// Searches Hugging Face for GGUF repositories.
    ///
    /// The bundled catalog is 17 models chosen for Apple Silicon; this is the escape hatch for
    /// everything else. Debounced, because it fires from a text field.
    public func searchHuggingFace(_ query: String) {
        remoteSearchTask?.cancel()
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else {
            remoteResults = []
            isSearchingRemote = false
            remoteSearchError = nil
            completedRemoteQuery = nil
            return
        }

        isSearchingRemote = true
        remoteSearchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled, let self else { return }
            defer { isSearchingRemote = false }
            do {
                let token = await huggingFaceToken()
                let results = try await HuggingFaceClient(token: token).search(query: trimmed)
                guard !Task.isCancelled else { return }
                remoteResults = results
                remoteSearchError = nil
                completedRemoteQuery = trimmed
            } catch {
                guard !Task.isCancelled else { return }
                remoteResults = []
                remoteSearchError = error.localizedDescription
                completedRemoteQuery = trimmed
            }
        }
    }

    /// Builds a catalog entry for a repository the bundled catalog has never seen, so an
    /// arbitrary Hugging Face model flows through exactly the same install, planning and
    /// loading machinery as a curated one.
    public func makeEntry(
        repository: String,
        file: String,
        quantization: Quantization,
        size: Bytes,
        shape: ModelShape
    ) -> ModelEntry {
        let name = (repository.split(separator: "/").last).map(String.init) ?? repository
        return ModelEntry(
            id: "hf:\(repository)",
            name: name,
            author: repository.split(separator: "/").first.map(String.init) ?? "",
            license: "See the model card",
            summary: "From Hugging Face. Architecture read from the file itself.",
            category: shape.isMoE ? .general : .general,
            capabilities: [],
            format: .gguf,
            shape: shape,
            variants: [ModelVariant(
                quantization: quantization, repository: repository,
                filename: file, downloadSize: size
            )],
            rating: 0,
            maxContext: shape.trainingContextLength
        )
    }

    // MARK: - Downloads

    @MainActor
    @Observable
    public final class DownloadTask: Identifiable {
        public let id: String
        public var entry: ModelEntry
        public var quantization: Quantization
        public var progress: ModelDownloader.Progress?
        public var error: String?
        public var isFinished = false
        var task: Task<Void, Never>?

        init(id: String, entry: ModelEntry, quantization: Quantization) {
            self.id = id
            self.entry = entry
            self.quantization = quantization
        }
    }

    /// - Parameter saveTo: A folder to save this model's files under instead of Silicon
    ///   Optimizer's own managed library directory — an external drive, say. The library's index
    ///   still lives where it always does; only these files move. Pass `nil` for the default.
    /// For files with a published digest, a same-named, same-size library file is cloned
    /// into `destination` (an APFS clone: instant, no extra space). The downloader hashes
    /// the clone against the target digest before reuse. Files without a digest cannot be
    /// proven identical, so they are fetched rather than cloned.
    func cloneIdenticalFiles(of resolution: ModelResolver.Resolution, into destination: URL) {
        var wanted = resolution.files
        if let projector = resolution.projector { wanted.append(projector) }
        let candidates = installedModels.flatMap { $0.allFiles + [$0.projectorFile].compactMap { $0 } }
        for file in wanted {
            guard file.sha256 != nil else { continue }
            let name = (file.path as NSString).lastPathComponent
            let target = destination.appendingPathComponent(name)
            guard !FileManager.default.fileExists(atPath: target.path),
                  let source = candidates.first(where: {
                      $0.lastPathComponent == name
                          && ModelLibrary.fileSize($0) == file.size
                  })
            else { continue }
            try? FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            try? FileManager.default.copyItem(at: source, to: target)
        }
    }

    public func install(_ entry: ModelEntry, quantization: Quantization, saveTo: URL? = nil) {
        let key = "\(entry.id)@\(quantization.rawValue)"
        guard downloads[key] == nil else { return }

        // Weights are useless without the runtime that reads them; fetch both at once.
        if entry.needsPrismRuntime && !hasPrismTernaryRuntime { installPrismRuntime() }

        let download = DownloadTask(id: key, entry: entry, quantization: quantization)
        downloads[key] = download

        download.task = Task { [weak self] in
            guard let self else { return }
            let token = await self.huggingFaceToken()
            let client = HuggingFaceClient(token: token)
            let resolver = ModelResolver(client: client)
            let downloader = ModelDownloader(token: token)

            do {
                let resolution = try await resolver.resolve(entry: entry, quantization: quantization)
                let destination = if let saveTo {
                    saveTo.appendingPathComponent(
                        "\(entry.id)/\(quantization.rawValue)", isDirectory: true
                    )
                } else {
                    await self.library.directory(for: entry.id, quantization: quantization)
                }
                // Two catalog entries can ship the same file (Bonsai 2 and its adapter-only
                // twin): clone what an installed sibling already has, so the download that
                // follows verifies it and moves on instead of fetching 6 GB again.
                self.cloneIdenticalFiles(of: resolution, into: destination)
                // The progress callback is @Sendable and fires off-actor, so it must not
                // capture the observable task object directly — only the key.
                let files = try await downloader.download(resolution, to: destination) {
                    [weak self] progress in
                    Task { @MainActor in self?.downloads[key]?.progress = progress }
                }
                let projector = resolution.projector.map { file in
                    destination.appendingPathComponent((file.path as NSString).lastPathComponent)
                }
                var adapter: URL?
                if let lora = resolution.lora {
                    adapter = try await downloader.downloadAdapter(lora, to: destination)
                }
                // The projector is downloaded alongside the weights, so exclude it from the
                // weights list the runtime is handed.
                let weights = files.filter { $0 != projector }
                try Task.checkCancellation()
                _ = try await self.library.register(
                    entry: entry, quantization: quantization,
                    files: weights, projector: projector,
                    lora: adapter, loraScale: resolution.lora?.defaultScale
                )
                download.isFinished = true
                await self.refreshLibrary()
                self.downloads[key] = nil
            } catch is CancellationError {
                self.downloads[key] = nil
            } catch {
                download.error = error.localizedDescription
            }
        }
    }

    public func cancelInstall(_ key: String) {
        downloads[key]?.task?.cancel()
        downloads[key] = nil
    }

    // MARK: - Transfers

    /// Every download in flight, language models and image models alike.
    ///
    /// The places a download *starts* are not the places it can be watched. A catalog row shows
    /// progress underneath itself, which works until the model came from a Hugging Face search:
    /// there is no row for it, the sheet dismisses on tap, and several gigabytes then move with
    /// nothing on screen to say so. The sidebar reads this instead, so a transfer is visible
    /// wherever it was started from and whichever tab you are on.
    public struct ActiveTransfer: Identifiable, Sendable {
        public enum Kind: Sendable { case language, image, mesh }

        public var id: String
        public var name: String
        public var detail: String
        public var progress: ModelDownloader.Progress?
        public var error: String?
        public var kind: Kind
    }

    /// Sorted by name rather than by start time: the list is read at a glance while the numbers
    /// inside it are changing, and rows that reorder under the cursor are worse than rows that
    /// appear in an arbitrary but stable order.
    public var activeTransfers: [ActiveTransfer] {
        let language = downloads.values.map {
            ActiveTransfer(
                id: $0.id, name: $0.entry.name, detail: $0.quantization.rawValue,
                progress: $0.progress, error: $0.error, kind: .language
            )
        }
        let images = imageDownloads.values.map {
            ActiveTransfer(
                id: $0.id, name: $0.entry.name, detail: "Image model",
                progress: $0.progress, error: $0.error, kind: .image
            )
        }
        let meshes = meshDownloads.values.map {
            ActiveTransfer(
                id: $0.id, name: $0.entry.name, detail: "3D model",
                progress: $0.progress, error: $0.error, kind: .mesh
            )
        }
        return (language + images + meshes)
            .sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    /// Combined throughput across every transfer, which is what the machine is actually doing.
    public var transferBytesPerSecond: Double {
        activeTransfers.compactMap(\.progress?.bytesPerSecond).reduce(0, +)
    }

    public func cancelTransfer(_ transfer: ActiveTransfer) {
        switch transfer.kind {
        case .language: cancelInstall(transfer.id)
        case .image: cancelImageInstall(transfer.id)
        case .mesh: cancelMeshInstall(transfer.id)
        }
    }

    public func uninstall(_ model: InstalledModel) {
        Task {
            if loadedModel?.id == model.id { await unload() }
            try? await library.remove(id: model.id)
            await refreshLibrary()
        }
    }

    // MARK: - Loading

    public func load(_ model: InstalledModel, configuration: LoadConfiguration? = nil) {
        Task { await loadAsync(model, configuration: configuration) }
    }

    /// Loads exactly what was unloaded most recently, settings included — the idle timeout is
    /// the common case, but this covers any unload. Silently does nothing if there is nothing
    /// to reload, or if that model has since been removed from the library.
    public func reloadLastModel() {
        guard let lastLoaded, installedModels.contains(where: { $0.id == lastLoaded.model.id })
        else { return }
        load(lastLoaded.model, configuration: lastLoaded.configuration)
    }

    /// Loads a model, and says how that went.
    ///
    /// Three endings, not two. A load that is stopped on purpose — by an unload, or by
    /// another load — did not fail, and it did not succeed either; it used to end with no
    /// word at all, which left `POST /load` quoting whatever the *next* load's progress line
    /// was as this one's failure, and a phone following it with nothing to stop for.
    @discardableResult
    public func loadAsync(
        _ model: InstalledModel, configuration: LoadConfiguration? = nil
    ) async -> LoadOutcome {
        // Claimed before anything is awaited. From here this is the load an unload stops
        // and the one the next load replaces — including while the old runtime is still
        // being stopped for it, which used to be a window in which an unload did nothing
        // and two loads could both go on to start a server.
        let attempt = LoadAttempt(model: model)
        if let previous = loadInProgress {
            interrupt(previous, because: .replaced(byID: model.id, byName: model.name))
        }
        loadInProgress = attempt
        // Whatever stopped this model's last load, this is the answer to it.
        interruptedLoads.removeAll { $0.modelID == model.id }
        defer { if loadInProgress === attempt { loadInProgress = nil } }

        await stopRuntime()
        // Stopped while the old runtime was still being stopped for it: nothing of this
        // load was started, and whatever stopped it has the machine now.
        if let interruption = attempt.interruption { return .interrupted(interruption) }
        noteActivity()

        // Harness chat needs headroom for its system prompt and tools; raise the context when
        // memory allows, whichever path chose the configuration.
        let resolved = harnessContextAdjusted(
            configuration ?? defaultConfiguration(for: model), for: model
        )

        // Held where the `catch` can see it. `let runtime` below is scoped to the `do`, so
        // the name resolved to `self.runtime` down there — and when a second load has
        // replaced this one, that is the *winning* load's runtime: the catch read the
        // winner's log and then set `self.runtime = nil`, leaving a live llama-server with
        // nobody holding it and no way to unload it.
        var started: (any InferenceRuntime)?

        do {
            let selection = try selector.select(model: model, configuration: resolved)
            let runtime = makeRuntime?(selection) ?? selector.makeRuntime(for: selection)
            started = runtime
            self.runtime = runtime

            // Bridge the actor's state changes onto the main actor for SwiftUI — for as long
            // as this is the runtime the app holds. A runtime that has been let go keeps
            // talking: its stop, and a moment later how its interrupted load ended. Applied
            // over the next load, that was one load's ending shown as another's.
            if let llama = runtime as? LlamaCppRuntime {
                await llama.observeState { [weak self] state in
                    Task { @MainActor in self?.apply(state, from: llama) }
                }
            } else if let mlx = runtime as? MLXRuntime {
                await mlx.observeState { [weak self] state in
                    Task { @MainActor in self?.apply(state, from: mlx) }
                }
            }
            // Stopped while the runtime was being wired up: whatever stopped it has already
            // let go of this runtime, and starting it now would load a model nobody holds.
            if let interruption = attempt.interruption {
                if started === self.runtime { self.runtime = nil }
                return .interrupted(interruption)
            }

            try await runtime.start(LoadRequest(
                model: model, configuration: resolved,
                // A stable port rather than an ephemeral one, so the harness's generated
                // provider config keeps pointing at a live server across model switches.
                port: harnessPorts().inference,
                extraArguments: extraArguments,
                chatTemplateFile: sharpTemplate(for: model)
            ))
            if let interruption = attempt.interruption {
                // Stopped before the runtime had a process to end — the moment between
                // `start` being called and the server being launched — so the load carried
                // on. Nobody holds this runtime any more, and a server nobody holds is a
                // model in memory that nothing can unload.
                await runtime.stop()
                if started === self.runtime { self.runtime = nil }
                settleUnloaded(attempt, reported: nil, runtime: runtime.kind)
                return .interrupted(interruption)
            }
            loadedModel = model
            activeConfiguration = resolved
            lastLoaded = nil
            // The harness reads its settings document per request, so telling it the new
            // model's name and true context takes effect from the next message.
            refreshHarnessProviderIfNeeded()
            return .loaded
        } catch {
            // Only if nothing has taken the slot since: clearing it unconditionally threw
            // away the handle to a server that is running perfectly well.
            if started === self.runtime { self.runtime = nil }
            if let interruption = attempt.interruption {
                // Stopped on purpose, so not a failure to show: the load that replaced it
                // owns the screen, and an unload part-way through is the owner getting what
                // they asked for.
                settleUnloaded(
                    attempt, reported: Self.loadFailure(in: error), runtime: started?.kind
                )
                return .interrupted(interruption)
            }
            // Over, and by nobody's hand: it failed. Said before anything below awaits, so a
            // load started while the log is being read does not count as replacing this one.
            if loadInProgress === attempt { loadInProgress = nil }
            if Self.showsFailure(for: error) {
                runtimeState = .failed(message: error.localizedDescription)
                alert = AlertContent(
                    title: "Could not load \(model.name)",
                    message: error.localizedDescription
                )
                if let llama = started as? LlamaCppRuntime {
                    runtimeLog = await llama.serverLog()
                }
            }
            return .failed(error.localizedDescription)
        }
    }

    /// Unloads the model — and, when a load is still under way, stops it and says so.
    public func unload() async {
        if let attempt = loadInProgress { interrupt(attempt, because: .unload) }
        await stopRuntime()
    }

    /// What `unload` does, without the part that ends a load in progress as unloaded:
    /// `loadAsync` stops the old runtime too, and the load it is replacing has already been
    /// marked replaced.
    private func stopRuntime() async {
        guard let runtime else { return }
        if let loadedModel, let activeConfiguration {
            lastLoaded = (loadedModel, activeConfiguration)
        }
        await runtime.stop()
        // Only what this stop stopped: a load started while it was stopping holds a runtime
        // of its own by now, and clearing that would leave its server with nobody to end it.
        guard self.runtime === runtime else { return }
        self.runtime = nil
        loadedModel = nil
        activeConfiguration = nil
        runtimeState = .idle
    }

    /// A runtime's state, if that runtime is still the one the app holds.
    private func apply(_ state: RuntimeState, from source: any InferenceRuntime) {
        guard source === runtime else { return }
        runtimeState = state
    }

    /// Marks a load as stopped on purpose, and publishes that for `/status`.
    private func interrupt(_ attempt: LoadAttempt, because cause: InterruptedLoad.Cause) {
        // The first stop is the one that ended it: an unload followed at once by another
        // load still ended this one by unloading it.
        guard attempt.interruption == nil else { return }
        let interruption = InterruptedLoad(
            modelID: attempt.model.id, modelName: attempt.model.name, cause: cause, at: Date()
        )
        attempt.interruption = interruption
        // The same model asked for again — other settings, a second tap — is that model still
        // being loaded, not a load that ended. An entry would say it was replaced by itself,
        // and the new load clears its model's entry the moment it starts anyway.
        guard !interruption.isReload else { return }
        interruptedLoads.removeAll { $0.modelID == interruption.modelID }
        interruptedLoads.insert(interruption, at: 0)
        if interruptedLoads.count > Self.interruptedLoadsKept {
            interruptedLoads.removeLast(interruptedLoads.count - Self.interruptedLoadsKept)
        }
    }

    /// How many interrupted loads `/status` carries. A few rather than one, so a follower
    /// that missed a status or two still finds its own model when the owner has changed
    /// their mind twice in a row; a few rather than all, because this rides on every status.
    static let interruptedLoadsKept = 4

    /// Says how an unloaded load ended, when nothing has taken the machine since.
    ///
    /// The state line becomes the sentence, and `/status` carries the failure behind it
    /// with reason `cancelled` — which is what a client that predates `interruptedLoads`
    /// already stops following on. It used to happen by accident, when the stopped
    /// runtime's own report arrived a moment after the unload had set the state; a load
    /// the owner had started in that moment had its progress line overwritten by it.
    ///
    /// A load that was replaced says nothing here: the load that replaced it owns the state.
    private func settleUnloaded(
        _ attempt: LoadAttempt, reported: LoadFailure?, runtime kind: RuntimeKind?
    ) {
        guard case .unload = attempt.interruption?.cause, loadInProgress === attempt,
              runtime == nil, let kind
        else { return }
        let failure = reported.flatMap { $0.reason == .cancelled && !$0.wasReplaced ? $0 : nil }
            ?? LoadFailure(
                reason: .cancelled, summary: attempt.interruption?.sentence ?? "",
                runtime: kind, modelID: attempt.model.id
            )
        loadFailures.record(failure)
        runtimeState = .failed(message: failure.summary)
    }

    /// The runtime's own account of a load, when the error carries one.
    static func loadFailure(in error: any Error) -> LoadFailure? {
        guard case .didNotBecomeReady(let failure) = error as? RuntimeError else { return nil }
        return failure
    }

    /// The settings the app would choose for this model on this machine.
    public func defaultConfiguration(
        for model: InstalledModel, contextLength: Int? = nil
    ) -> LoadConfiguration {
        var configuration = recommendedConfiguration(for: model)
        if let contextLength { configuration.contextLength = contextLength }
        // Resolve memory-sensitive defaults against the context that will actually be loaded,
        // not a smaller window the recommendation search may have chosen first.
        return autoConfigurator().adjustedRuntimeDefaults(
            configuration, quantization: model.quantization
        )
    }

    private func recommendedConfiguration(for model: InstalledModel) -> LoadConfiguration {
        guard let shape = model.shape else {
            return LoadConfiguration(threads: profile.performanceCores)
        }
        if let catalogID = model.catalogID, let entry = ModelCatalog.entry(id: catalogID),
           let recommendation = autoConfigurator().best(
               for: entry, otherAppsInUse: memoryUsedByOtherApps, requireInteractive: false
           ), recommendation.quantization == model.quantization {
            return recommendation.configuration
        }

        // Fall back to walking the context ladder directly for imported models the catalog has
        // never heard of. Same ceiling as catalog models (AutoConfigurator's 131K): stopping at
        // 32K left a small imported coder at a quarter of the window it could easily afford.
        let planner = planner()
        for context in [131_072, 65_536, 32_768, 16_384, 8192, 4096] {
            let candidate = LoadConfiguration(
                contextLength: min(context, shape.trainingContextLength),
                kvCachePrecision: .f16, flashAttention: true,
                threads: profile.performanceCores
            )
            let plan = planner.plan(
                shape: shape, quantization: model.quantization,
                configuration: candidate, otherAppsInUse: memoryUsedByOtherApps
            )
            if plan.verdict == .comfortable { return candidate }
        }
        return LoadConfiguration(
            contextLength: 4096, kvCachePrecision: .q8_0, flashAttention: true,
            threads: profile.performanceCores
        )
    }

    public func rediscoverRuntimes() {
        RuntimeLocator.customPaths = settings.customRuntimePaths
        selector = RuntimeSelector.discover()
        imageRuntime = MFluxRuntime.locate()
    }

    /// The sharp chat template, when it is switched on, downloaded, and the model is
    /// one it was written for. Nil in every other case — silently rendering a Qwen
    /// template over some other family would be a quality regression nobody could see.
    public func sharpTemplate(for model: InstalledModel) -> URL? {
        guard settings.useSharpChatTemplate, SharpTemplate.isDownloaded,
              SharpTemplate.suits(modelName: model.name, identifier: model.catalogID)
        else { return nil }
        return SharpTemplate.localURL
    }

    /// The exact command the app would run for the current model, shown in Advanced mode so a
    /// power user can reproduce or report it.
    public var currentLaunchCommand: String? {
        guard let model = loadedModel, let configuration = activeConfiguration,
              let installation = selector.available[.llamaCpp], model.format == .gguf
        else { return nil }
        return LlamaArguments(
            model: model, configuration: configuration, port: 8080,
            installation: installation, extraArguments: extraArguments,
            chatTemplateFile: sharpTemplate(for: model)
        ).displayCommand(executable: installation.executable)
    }

    // MARK: - Chat

    public var selectedConversation: Conversation? {
        get { conversations.first { $0.id == selectedConversationID } }
        set {
            guard let newValue, let index = conversations.firstIndex(where: { $0.id == newValue.id })
            else { return }
            conversations[index] = newValue
        }
    }

    public func newConversation() {
        let conversation = Conversation()
        conversations.insert(conversation, at: 0)
        selectedConversationID = conversation.id
    }

    // MARK: - Folders

    @discardableResult
    public func createFolder(named name: String) -> ConversationFolder {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = ConversationFolder(name: trimmed.isEmpty ? "New Folder" : trimmed)
        folders.append(folder)
        return folder
    }

    public func renameFolder(_ id: ConversationFolder.ID, to name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let index = folders.firstIndex(where: { $0.id == id })
        else { return }
        folders[index].name = trimmed
    }

    /// Removes a folder without removing what is in it — the conversations become unfiled.
    /// Deleting a container should never destroy the contents the user actually cares about.
    public func deleteFolder(_ id: ConversationFolder.ID) {
        for index in conversations.indices where conversations[index].folderID == id {
            conversations[index].folderID = nil
        }
        folders.removeAll { $0.id == id }
    }

    public func move(_ conversation: Conversation.ID, to folder: ConversationFolder.ID?) {
        guard let index = conversations.firstIndex(where: { $0.id == conversation }) else { return }
        conversations[index].folderID = folder
    }

    /// Conversations in a folder, or unfiled ones when `folder` is nil. Pinned conversations are
    /// excluded because they are listed separately at the top.
    public func conversations(in folder: ConversationFolder.ID?) -> [Conversation] {
        filteredConversations().filter { !$0.isPinned && $0.folderID == folder }
    }

    /// Folders worth drawing. While searching, a folder with no matches is hidden rather than
    /// left as an empty heading.
    public func visibleFolders() -> [ConversationFolder] {
        guard !conversationSearch.trimmingCharacters(in: .whitespaces).isEmpty else { return folders }
        return folders.filter { !conversations(in: $0.id).isEmpty }
    }

    public func deleteConversation(_ id: Conversation.ID) {
        conversations.removeAll { $0.id == id }
        if selectedConversationID == id { selectedConversationID = conversations.first?.id }
    }

    private var generationTask: Task<Void, Never>?
    /// Which `send` holds `generationTask`. A stopped answer winds down a moment after Stop,
    /// when the next answer may already hold the handle, so each clears only its own.
    @ObservationIgnored private var currentGeneration: UUID?

    public var isGenerating: Bool { generationTask != nil }

    public func send(_ text: String, images: [String] = []) {
        guard let runtime, runtimeState.isRunning else {
            let remote = runningPeerLLM.map {
                " Or switch Chat to the harness (Settings → Chat) to use \($0.model), "
                + "which is running on \($0.peer.name) right now."
            } ?? ""
            alert = AlertContent(
                title: "No model loaded",
                message: "Load a model from the Models tab before starting a conversation."
                    + remote
            )
            return
        }
        send(text, images: images, to: runtime)
    }

    /// `send` once a model is known to be loaded: apart so the tests can answer from a runtime
    /// of their own.
    func send(_ text: String, images: [String], to runtime: any InferenceRuntime) {
        // One answer at a time. A second — Return pressed again mid-answer — took the first's
        // handle, so Stop could no longer stop it and both wrote into the same thread.
        guard generationTask == nil,
              let index = conversations.firstIndex(where: { $0.id == selectedConversationID })
        else { return }
        noteActivity()

        conversations[index].messages.append(
            ChatMessage(role: .user, content: text, images: images)
        )
        let reply = ChatMessage(role: .assistant, content: "")
        conversations[index].messages.append(reply)
        let replyID = reply.id

        if conversations[index].title == Conversation.untitled {
            conversations[index].title = String(text.prefix(60))
        }

        let request = ChatRequest(
            messages: conversations[index].messages.dropLast().map { $0 },
            temperature: settings.temperature,
            topP: settings.topP,
            maxTokens: settings.maxTokens > 0 ? settings.maxTokens : nil,
            reasoningEffort: settings.reasoningEffort.isEmpty ? nil : settings.reasoningEffort
        )

        // Registered so the buddy routes can tell a busy thread from a free one: a phone
        // posting into the conversation this is answering would carry a half-written reply
        // as context. See `AppModel+Buddy`.
        let answering = conversations[index].id
        let generation = UUID()
        currentGeneration = generation
        BuddyGenerations.shared.begin(answering)
        generationTask = Task { [weak self] in
            defer {
                Task { @MainActor in
                    BuddyGenerations.shared.end(answering)
                    if self?.currentGeneration == generation { self?.generationTask = nil }
                }
            }
            do {
                let stream = try await runtime.chat(request)
                for try await event in stream {
                    guard let self else { return }
                    switch event {
                    case .token(let token):
                        self.append(token, to: replyID, in: answering, reasoning: false)
                    case .reasoningToken(let token):
                        self.append(token, to: replyID, in: answering, reasoning: true)
                    case .finished(let metrics):
                        self.lastGeneration = metrics
                    }
                }
            } catch is CancellationError {
                // Stopping mid-stream is a normal user action, not an error.
            } catch {
                guard let self else { return }
                self.append(
                    "\n\n_Generation failed: \(error.localizedDescription)_",
                    to: replyID, in: answering, reasoning: false
                )
            }
        }
    }

    public func stopGenerating() {
        generationTask?.cancel()
        generationTask = nil
    }

    public func regenerate() {
        guard generationTask == nil,
              let index = conversations.firstIndex(where: { $0.id == selectedConversationID }),
              let lastUser = conversations[index].messages.last(where: { $0.role == .user })
        else { return }

        // Drop the previous answer and everything after the prompt we are re-running.
        if let userIndex = conversations[index].messages.firstIndex(where: { $0.id == lastUser.id }) {
            conversations[index].messages.removeSubrange(userIndex...)
        }
        send(lastUser.content, images: lastUser.images)
    }
}

/// A saved conversation.
public struct Conversation: Identifiable, Hashable, Codable, Sendable {
    public static let untitled = "New Conversation"

    public var id = UUID()
    public var title = Conversation.untitled
    public var messages: [ChatMessage] = []
    public var isPinned = false
    public var createdAt = Date()
    /// Folder this belongs to, or nil for unfiled.
    public var folderID: ConversationFolder.ID?

    public init() {}
}

/// A user-created group of conversations.
public struct ConversationFolder: Identifiable, Hashable, Codable, Sendable {
    public var id = UUID()
    public var name: String
    public var createdAt = Date()

    public init(name: String) { self.name = name }
}

/// What gets written to disk.
///
/// Versioned as a record rather than a bare array so folders could be added without orphaning
/// anyone's existing history — see `loadConversations` for the migration.
struct ChatArchive: Codable {
    var folders: [ConversationFolder] = []
    var conversations: [Conversation] = []
}
