import Foundation
import Observation
import Security
import SiliconRuntime

/// The Google Gemini API key, in the Keychain and nowhere else: not in the studio's saved
/// state, not in a request URL, not in a message.
enum GeminiCredential {
    private static let service = "dev.siliconoptimizer.credentials"
    private static let account = "google-gemini-api-key"

    private static var query: [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    static func read() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let key = String(data: data, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty
        else { return nil }
        return key
    }

    /// Attribute-only, so it never prompts.
    static var isSet: Bool {
        var request = query
        request[kSecReturnAttributes as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        return SecItemCopyMatching(request as CFDictionary, &result) == errSecSuccess
    }

    /// Stores the key; an empty string removes it.
    static func write(_ rawValue: String) -> Bool {
        let key = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if key.isEmpty {
            let status = SecItemDelete(query as CFDictionary)
            return status == errSecSuccess || status == errSecItemNotFound
        }
        let data = Data(key.utf8)
        let status = SecItemUpdate(query as CFDictionary, [kSecValueData as String: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = query
        item[kSecValueData as String] = data
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}

/// Where the key comes from. The app uses the Keychain; tests and previews use memory and
/// never reach the user's Keychain.
struct GeminiKeyStore: Sendable {
    var read: @Sendable () -> String?
    var isSet: @Sendable () -> Bool
    var write: @Sendable (String) -> Bool

    static let keychain = GeminiKeyStore(
        read: { GeminiCredential.read() },
        isSet: { GeminiCredential.isSet },
        write: { GeminiCredential.write($0) }
    )

    static func memory(_ initial: String? = nil) -> GeminiKeyStore {
        let box = MemoryKey(initial)
        return GeminiKeyStore(
            read: { box.value },
            isSet: { box.value != nil },
            write: { text in
                let key = text.trimmingCharacters(in: .whitespacesAndNewlines)
                box.value = key.isEmpty ? nil : key
                return true
            }
        )
    }

    private final class MemoryKey: @unchecked Sendable {
        private let lock = NSLock()
        private var stored: String?
        init(_ value: String?) { stored = value }
        var value: String? {
            get { lock.withLock { stored } }
            set { lock.withLock { stored = newValue } }
        }
    }
}

/// A generation Google has answered and the app has not finished saving. Holds no key.
struct GeminiVideoPending: Codable, Sendable, Equatable {
    var receipt: GeminiVideoReceipt
    var outputDirectory: URL
    var prompt: String
    var seconds: Int
    var resolution: GeminiVideoResolution
}

struct GeminiVideoSavedClip: Codable, Sendable, Identifiable, Equatable {
    var id: String
    var file: URL
    var prompt: String
    var seconds: Int
    var resolution: GeminiVideoResolution
    var usage: GeminiVideoUsage?
    var completedAt: Date
}

struct GeminiVideoStudioSnapshot: Codable, Sendable {
    var enabled = false
    var pending: GeminiVideoPending?
    var history: [GeminiVideoSavedClip] = []
    var uncertainSubmission = false
}

actor GeminiVideoStudioStore {
    let url: URL?

    init(url: URL?) { self.url = url }

    static var applicationURL: URL {
        let root = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support")
        return root.appendingPathComponent("SiliconOptimizer/GeminiVideo/studio.json")
    }

    func load() throws -> GeminiVideoStudioSnapshot? {
        guard let url, FileManager.default.fileExists(atPath: url.path) else { return nil }
        let info = try url.resourceValues(forKeys: [.fileSizeKey])
        guard (info.fileSize ?? 0) <= 8 * 1_024 * 1_024 else { throw CocoaError(.fileReadTooLarge) }
        return try JSONDecoder().decode(GeminiVideoStudioSnapshot.self, from: Data(contentsOf: url))
    }

    func save(_ state: GeminiVideoStudioSnapshot) throws {
        guard let url else { return }
        let manager = FileManager.default
        try manager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(state).write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
}

/// Closure dependencies keep the state tests away from Google and the network.
struct GeminiVideoStudioClient: Sendable {
    var create: @Sendable (GeminiVideoRequest, String) async throws -> GeminiVideoCreated
    var save: @Sendable (
        GeminiVideoReceipt, Data?, String, URL, @escaping @Sendable (String) -> Void
    ) async throws -> URL

    static func live(runtime: GeminiVideoRuntime = GeminiVideoRuntime()) -> Self {
        .init(
            create: { try await runtime.create($0, apiKey: $1) },
            save: { receipt, inline, key, directory, progress in
                try await runtime.save(receipt, inlineVideo: inline, apiKey: key,
                                       outputDirectory: directory, onProgress: progress)
            }
        )
    }
}

/// Gemini Omni Flash in the Video tab: off until the owner adds a key and switches it on,
/// an estimate confirmed before every paid request, and a saved receipt so a finished
/// video is never paid for twice because its download failed.
@MainActor
@Observable
final class GeminiVideoStudio {
    var prompt = ""
    var seconds = 8
    var resolution: GeminiVideoResolution = .p720
    var aspectRatio: GeminiVideoAspectRatio = .landscape
    var firstFrame: URL?
    var lastFrame: URL?
    var selectedClip: URL?
    var error: String?

    private(set) var enabled = false
    private(set) var hasKey: Bool
    private(set) var isRestored = false
    private(set) var isRestoring = false
    private(set) var isBusy = false
    private(set) var pending: GeminiVideoPending?
    private(set) var history: [GeminiVideoSavedClip] = []
    private(set) var uncertainSubmission = false
    private(set) var stage: String?
    private(set) var startedAt: Date?
    /// Set while the owner is being asked to confirm the charge; the card shows the dialog.
    private(set) var awaitingConfirmation: GeminiVideoEstimate?

    @ObservationIgnored private let client: GeminiVideoStudioClient
    @ObservationIgnored private let store: GeminiVideoStudioStore
    @ObservationIgnored private let keys: GeminiKeyStore
    @ObservationIgnored private(set) var work: Task<Void, Never>?

    init(storageURL: URL? = nil, client: GeminiVideoStudioClient = .live(),
         keys: GeminiKeyStore = .memory()) {
        store = GeminiVideoStudioStore(url: storageURL)
        self.client = client
        self.keys = keys
        hasKey = keys.isSet()
    }

    var request: GeminiVideoRequest {
        GeminiVideoRequest(prompt: prompt, seconds: seconds, resolution: resolution,
                           aspectRatio: aspectRatio, firstFrame: firstFrame,
                           lastFrame: firstFrame == nil ? nil : lastFrame)
    }

    var estimate: GeminiVideoEstimate { request.estimate }

    var isReady: Bool { isRestored && enabled && hasKey }

    var canGenerate: Bool {
        isReady && !isBusy && pending == nil && !uncertainSubmission
            && awaitingConfirmation == nil && (try? request.validate()) != nil
    }

    var displayedClip: URL? { selectedClip ?? history.first?.file }

    func restore() async {
        guard !isRestored, !isRestoring else { return }
        isRestoring = true
        defer { isRestoring = false }
        hasKey = keys.isSet()
        do {
            if let saved = try await store.load() {
                enabled = saved.enabled
                pending = saved.pending
                history = saved.history
                uncertainSubmission = saved.uncertainSubmission
            }
            isRestored = true
        } catch {
            self.error = "Could not read the saved Gemini video state: \(error.localizedDescription)"
        }
    }

    /// Saves or replaces the key; an empty string removes it. Removing the key also turns
    /// the provider off, so adding one later still needs an explicit switch-on.
    @discardableResult
    func setKey(_ text: String) async -> Bool {
        let stored = keys.write(text)
        hasKey = keys.isSet()
        if !hasKey && enabled {
            enabled = false
            try? await persist()
        }
        return stored
    }

    func setEnabled(_ on: Bool) async {
        guard isRestored else { return }
        enabled = on && hasKey
        do { try await persist() } catch {
            self.error = "Could not save the setting: \(error.localizedDescription)"
        }
    }

    /// First step of a generation: validate, then ask. Nothing is sent from here.
    func requestGeneration() {
        guard canGenerate else { return }
        do {
            try request.validate()
            error = nil
            awaitingConfirmation = estimate
        } catch {
            self.error = error.localizedDescription
        }
    }

    func cancelConfirmation() { awaitingConfirmation = nil }

    /// The owner said yes to the estimate they were shown.
    func confirmGeneration(outputDirectory: URL) {
        guard awaitingConfirmation != nil else { return }
        awaitingConfirmation = nil
        guard canGenerate else { return }
        let frozen = request
        work = Task { await self.generate(frozen, outputDirectory: outputDirectory) }
    }

    /// Stops waiting on this Mac. Google may still finish and bill the request, which is
    /// why a stopped create is recorded as an unknown outcome rather than a cancellation.
    func stopWaiting() { work?.cancel() }

    private func generate(_ frozen: GeminiVideoRequest, outputDirectory: URL) async {
        guard let key = keys.read() else {
            error = GeminiVideoError.missingKey.localizedDescription
            hasKey = keys.isSet()
            return
        }
        isBusy = true
        startedAt = Date()
        error = nil
        stage = "Generating with Google. This usually takes a minute or more; there is no "
            + "progress to show until Google answers."
        defer { isBusy = false; startedAt = nil }
        do {
            let created = try await client.create(frozen, key)
            pending = GeminiVideoPending(
                receipt: created.receipt, outputDirectory: outputDirectory,
                prompt: frozen.prompt, seconds: frozen.seconds, resolution: frozen.resolution
            )
            do { try await persist() } catch {
                self.error = "The video was generated, but its receipt could not be saved: "
                    + error.localizedDescription
            }
            await savePending(inline: created.inlineVideo, key: key)
        } catch let failure as GeminiVideoError {
            stage = nil
            if case .outcomeUnknown = failure {
                uncertainSubmission = true
                try? await persist()
            }
            error = failure.localizedDescription
        } catch {
            stage = nil
            self.error = error.localizedDescription
        }
    }

    /// Fetches the saved result again. Never generates.
    func resume() async {
        guard isRestored, !isBusy, pending != nil else { return }
        guard let key = keys.read() else {
            error = GeminiVideoError.missingKey.localizedDescription
            return
        }
        isBusy = true
        error = nil
        defer { isBusy = false }
        await savePending(inline: nil, key: key)
    }

    private func savePending(inline: Data?, key: String) async {
        guard let saved = pending else { return }
        stage = "Saving the video…"
        do {
            let file = try await client.save(saved.receipt, inline, key, saved.outputDirectory) { [weak self] message in
                Task { @MainActor in
                    guard self?.pending?.receipt == saved.receipt else { return }
                    self?.stage = message
                }
            }
            guard pending?.receipt == saved.receipt else { return }
            let clip = GeminiVideoSavedClip(
                id: saved.receipt.interactionID, file: file, prompt: saved.prompt,
                seconds: saved.seconds, resolution: saved.resolution,
                usage: saved.receipt.usage, completedAt: Date()
            )
            history.removeAll { $0.id == clip.id }
            history.insert(clip, at: 0)
            history = Array(history.prefix(60))
            selectedClip = file
            pending = nil
            stage = "Video saved"
            do { try await persist() } catch {
                self.error = "The video was saved, but its history could not be: "
                    + error.localizedDescription
            }
        } catch is CancellationError {
            stage = nil
            error = "Stopped saving. The result is kept: Download again fetches it without "
                + "generating a new video."
        } catch {
            stage = nil
            self.error = "\(error.localizedDescription) The result is kept: Download again "
                + "fetches it without generating a new video."
        }
    }

    func acknowledgeUnknownOutcome() async {
        guard isRestored else { return }
        uncertainSubmission = false
        error = nil
        try? await persist()
    }

    /// Drops a kept result the owner has given up on. Google's copy is untouched.
    func forgetPending() async {
        guard isRestored, !isBusy else { return }
        pending = nil
        stage = nil
        error = nil
        try? await persist()
    }

    private func persist() async throws {
        guard isRestored else {
            throw GeminiVideoError.invalidRequest("The saved Gemini video state has not loaded yet.")
        }
        try await store.save(.init(enabled: enabled, pending: pending, history: history,
                                   uncertainSubmission: uncertainSubmission))
    }
}
