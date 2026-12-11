import Foundation

// Gemini Omni Flash video over the Gemini API's Interactions endpoint, with the owner's own
// Google API key.
//
// This is the cloud video fallback issue #129 asked for. The issue named Veo 3.1 Lite
// (`veo-3.1-lite-generate-preview`), but Google shut Veo 3.1 Preview down on the Gemini API
// on October 22, 2026 and names `gemini-omni-1.2-flash` as the replacement, so that is
// the model used here. Everything below follows the REST shapes on Google's Omni guide
// (aistudio.google.com/docs/omni) and the Interactions API reference.
//
// The shape differs from Veo's in one way that matters: there is no long-running operation
// to save and poll. A create request is held open until the video exists and its answer
// carries the interaction id. So a create whose answer is lost has an unknown outcome
// (Google may have generated, and billed, it) and is never retried automatically. Once an
// answer has arrived, the id is a receipt: the file can be fetched again, or the stored
// interaction read back, without generating a second time.

public enum GeminiVideoResolution: String, CaseIterable, Codable, Sendable {
    case p360 = "360p"
    case p720 = "720p"
    case p1080 = "1080p"
    case k4 = "4k"

    /// Billed video output tokens for each second of video, as Google's pricing note
    /// for Gemini Omni 1.2 Flash states them.
    public var outputTokensPerSecond: Int {
        switch self {
        case .p360: 1_931
        case .p720: 5_792
        case .p1080: 8_688
        case .k4: 17_376
        }
    }

    public var displayName: String {
        switch self {
        case .p360: "360p"
        case .p720: "720p"
        case .p1080: "1080p (upscaled)"
        case .k4: "4K (upscaled)"
        }
    }
}

public enum GeminiVideoAspectRatio: String, CaseIterable, Codable, Sendable {
    case landscape = "16:9"
    case portrait = "9:16"

    public var displayName: String {
        switch self {
        case .landscape: "16:9 landscape"
        case .portrait: "9:16 portrait"
        }
    }
}

public struct GeminiVideoRequest: Sendable, Equatable {
    public static let model = "gemini-omni-1.2-flash"
    public static let durations = 3...15
    /// Google caps first-and-last-frame interpolation at ten seconds.
    public static let interpolationDurations = 3...10
    static let maximumPromptBytes = 64 * 1_024
    static let maximumFrameBytes = 20 * 1_024 * 1_024
    static let frameTypes = [
        "png": "image/png", "jpg": "image/jpeg", "jpeg": "image/jpeg", "webp": "image/webp",
        "heic": "image/heic", "heif": "image/heif", "gif": "image/gif", "bmp": "image/bmp",
        "tif": "image/tiff", "tiff": "image/tiff",
    ]

    public var prompt: String
    public var seconds: Int
    public var resolution: GeminiVideoResolution
    public var aspectRatio: GeminiVideoAspectRatio
    public var firstFrame: URL?
    public var lastFrame: URL?

    public init(
        prompt: String, seconds: Int = 8, resolution: GeminiVideoResolution = .p720,
        aspectRatio: GeminiVideoAspectRatio = .landscape, firstFrame: URL? = nil,
        lastFrame: URL? = nil
    ) {
        self.prompt = prompt
        self.seconds = seconds
        self.resolution = resolution
        self.aspectRatio = aspectRatio
        self.firstFrame = firstFrame
        self.lastFrame = lastFrame
    }

    public func validate() throws {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              prompt.utf8.count <= Self.maximumPromptBytes else {
            throw GeminiVideoError.invalidRequest(
                "Describe the video, at most 64 KiB of text. Gemini Omni Flash also writes the "
                + "audio from this description."
            )
        }
        guard Self.durations.contains(seconds) else {
            throw GeminiVideoError.invalidRequest("Choose a length from 3 to 15 seconds.")
        }
        if lastFrame != nil {
            guard firstFrame != nil else {
                throw GeminiVideoError.invalidRequest("A last frame needs a first frame as well.")
            }
            guard Self.interpolationDurations.contains(seconds) else {
                throw GeminiVideoError.invalidRequest(
                    "With a first and a last frame, Google allows 3 to 10 seconds."
                )
            }
        }
    }

    /// What it should cost before it is sent. Google bills video output at $12 per million
    /// tokens and states a fixed token rate per second for each resolution; the prompt,
    /// any frames, and the model's short text and thinking output add a little on top.
    public var estimate: GeminiVideoEstimate {
        GeminiVideoEstimate(videoOutputTokens: resolution.outputTokensPerSecond * seconds)
    }
}

public struct GeminiVideoEstimate: Sendable, Equatable {
    public static let videoOutputUSDPerMillionTokens = 12.0

    public var videoOutputTokens: Int
    public var usd: Double {
        Double(videoOutputTokens) * Self.videoOutputUSDPerMillionTokens / 1_000_000
    }

    public init(videoOutputTokens: Int) { self.videoOutputTokens = videoOutputTokens }

    /// "$0.70": cents, rounded up so the figure shown is never below the estimate.
    public var formatted: String {
        String(format: "$%.2f", (usd * 100).rounded(.up) / 100)
    }
}

/// What Google reported a finished interaction used.
public struct GeminiVideoUsage: Codable, Sendable, Equatable {
    public var inputTokens: Int?
    public var outputTokens: Int?
    public var videoOutputTokens: Int?

    public init(inputTokens: Int? = nil, outputTokens: Int? = nil, videoOutputTokens: Int? = nil) {
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.videoOutputTokens = videoOutputTokens
    }

    /// The video part of the charge, which is almost all of it.
    public var videoUSD: Double? {
        videoOutputTokens.map {
            Double($0) * GeminiVideoEstimate.videoOutputUSDPerMillionTokens / 1_000_000
        }
    }
}

/// Saved the moment Google answers a create, before anything is downloaded. Holds no key.
public struct GeminiVideoReceipt: Codable, Sendable, Equatable {
    public var interactionID: String
    public var fileID: String?
    public var usage: GeminiVideoUsage?
    public var submittedAt: Date

    public init(interactionID: String, fileID: String?, usage: GeminiVideoUsage?,
                submittedAt: Date = Date()) {
        self.interactionID = interactionID
        self.fileID = fileID
        self.usage = usage
        self.submittedAt = submittedAt
    }
}

/// A create that came back. When Google sent the video inline it is here; otherwise the
/// receipt's file id says where to fetch it.
public struct GeminiVideoCreated: Sendable {
    public var receipt: GeminiVideoReceipt
    public var inlineVideo: Data?

    public init(receipt: GeminiVideoReceipt, inlineVideo: Data?) {
        self.receipt = receipt
        self.inlineVideo = inlineVideo
    }
}

public enum GeminiVideoError: LocalizedError, Sendable, Equatable {
    case invalidRequest(String)
    case missingKey
    case keyRejected(String)
    case billing(String)
    case modelUnavailable(String)
    case rateLimited(String)
    case blocked(String)
    case rejected(String)
    /// The create was sent and its answer never arrived. Google may have generated and
    /// billed the video, so the app does not send it again by itself.
    case outcomeUnknown(String)
    case server(String)
    case invalidOutput(String)

    public var errorDescription: String? {
        switch self {
        case .invalidRequest(let message), .rejected(let message), .server(let message),
             .invalidOutput(let message):
            message
        case .missingKey:
            "Add a Google Gemini API key first."
        case .keyRejected(let detail):
            "Google did not accept this API key. Check it in Google AI Studio, or replace "
            + "it here. \(detail)"
        case .billing(let detail):
            "Google refused the request for billing or access reasons. Gemini Omni Flash has "
            + "no free tier: the key's project needs paid-tier billing or prepaid credit. "
            + "\(detail)"
        case .modelUnavailable(let detail):
            "Gemini Omni Flash (\(GeminiVideoRequest.model)) is not available to this key's "
            + "project. \(detail)"
        case .rateLimited(let detail):
            "Google's rate limit or daily quota for this project was reached. Wait, or check "
            + "the limits in Google AI Studio, before trying again. \(detail)"
        case .blocked(let detail):
            "Google finished without a video. Its safety filters can block a prompt, a frame "
            + "or the generated video. Change the request before trying again. \(detail)"
        case .outcomeUnknown(let detail):
            "The connection ended before Google answered, so the app cannot tell whether the "
            + "video was generated and billed. Check your usage in Google AI Studio before "
            + "sending another request. \(detail)"
        }
    }
}

public actor GeminiVideoRuntime {
    public static let base = URL(string: "https://generativelanguage.googleapis.com")!
    static let keyHeader = "x-goog-api-key"
    static let maximumVideoBytes: Int64 = 2 * 1_024 * 1_024 * 1_024
    /// An interaction read back with its video inline, as base64.
    static let maximumInlineResponseBytes = 768 * 1_024 * 1_024
    /// Google's own Omni scripts hold a create open for 600 seconds and suggest up to
    /// 1,200 for long 4K clips; there is nothing to read while the video is being made.
    static let createTimeout: TimeInterval = 1_200

    public typealias PublicDownload = @Sendable (
        _ remote: URL, _ destination: URL, _ maximumBytes: Int64
    ) async throws -> URL

    private let session: URLSession
    private let pollInterval: Duration
    private let fileDeadline: Duration
    private let publicDownload: PublicDownload

    public init(
        session: URLSession? = nil,
        pollInterval: Duration = .seconds(5),
        fileDeadline: Duration = .seconds(600),
        publicDownload: PublicDownload? = nil
    ) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = Self.createTimeout
        configuration.timeoutIntervalForResource = Self.createTimeout + 300
        self.session = session ?? URLSession(configuration: configuration)
        self.pollInterval = pollInterval
        self.fileDeadline = fileDeadline
        // A file on another host is fetched without the key: it is the signed URL Google
        // redirected to, and the public transfer checks the address it actually connects to.
        self.publicDownload = publicDownload ?? { remote, destination, maximumBytes in
            try await PublicHTTPSArtifactTransfer.download(
                from: remote, to: destination, maximumBytes: maximumBytes,
                budget: RemoteByteBudget(limit: maximumBytes), timeout: 900
            )
        }
    }

    // MARK: Create

    /// Sends one paid generation and waits for Google's answer. Never retried here.
    public func create(_ request: GeminiVideoRequest, apiKey: String) async throws -> GeminiVideoCreated {
        try request.validate()
        let key = try Self.checkedKey(apiKey)
        var urlRequest = URLRequest(url: Self.base.appendingPathComponent("v1beta/interactions"))
        urlRequest.httpMethod = "POST"
        urlRequest.timeoutInterval = Self.createTimeout
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(key, forHTTPHeaderField: Self.keyHeader)
        urlRequest.httpBody = try Self.createBody(request)
        try Task.checkCancellation()

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await RemoteHTTP.data(
                for: urlRequest, session: session, policy: .sameOrigin(Self.base),
                credentialOrigin: Self.base, successLimit: Self.maximumInlineResponseBytes
            )
        } catch is CancellationError {
            throw GeminiVideoError.outcomeUnknown("The wait was stopped on this Mac.")
        } catch let error as URLError where error.code == .cancelled {
            throw GeminiVideoError.outcomeUnknown("The wait was stopped on this Mac.")
        } catch {
            throw GeminiVideoError.outcomeUnknown(Self.redacted(error.localizedDescription, key: key))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        guard (200..<300).contains(status) else {
            throw Self.failure(status: status, body: data, key: key, creating: true)
        }
        return try Self.parseCreated(data, key: key)
    }

    static func createBody(_ request: GeminiVideoRequest) throws -> Data {
        try request.validate()
        let format: [String: Any] = [
            "type": "video",
            "delivery": "uri",
            "aspect_ratio": request.aspectRatio.rawValue,
            "resolution": request.resolution.rawValue,
            "duration": "\(request.seconds)s",
        ]
        var body: [String: Any] = [
            "model": GeminiVideoRequest.model,
            "response_format": format,
            // URI delivery needs a stored interaction, and a stored one can be read back if
            // the file download fails.
            "store": true,
        ]
        if let first = request.firstFrame {
            var content: [[String: Any]] = [try frameBlock(first)]
            var lead = "Start the video from the first image."
            if let last = request.lastFrame {
                content.append(try frameBlock(last))
                lead = "Start the video from the first image and end it on the second image."
            }
            // Google binds frames to their roles by order and plain language, not by tags.
            content.append(["type": "text", "text": lead + "\n\n" + request.prompt])
            body["input"] = content
        } else {
            body["input"] = request.prompt
        }
        return try JSONSerialization.data(withJSONObject: body, options: [.sortedKeys])
    }

    static func frameBlock(_ file: URL) throws -> [String: Any] {
        guard file.isFileURL, let type = GeminiVideoRequest.frameTypes[file.pathExtension.lowercased()],
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size > 0, size <= GeminiVideoRequest.maximumFrameBytes else {
            throw GeminiVideoError.invalidRequest(
                "Frames must be PNG, JPEG, WebP, HEIC, GIF, BMP or TIFF images of at most 20 MiB."
            )
        }
        let bytes = try Data(contentsOf: file, options: .mappedIfSafe)
        guard bytes.count <= GeminiVideoRequest.maximumFrameBytes else {
            throw GeminiVideoError.invalidRequest("A frame is larger than 20 MiB.")
        }
        return ["type": "image", "mime_type": type, "data": bytes.base64EncodedString()]
    }

    // MARK: Fetch

    /// Saves the video a create produced, or a saved receipt's video, without generating
    /// anything: the inline bytes if Google sent them, else the stored file, else the
    /// stored interaction read back.
    public func save(
        _ receipt: GeminiVideoReceipt, inlineVideo: Data? = nil, apiKey: String,
        outputDirectory: URL, onProgress: @escaping @Sendable (String) -> Void
    ) async throws -> URL {
        let key = try Self.checkedKey(apiKey)
        let target = outputDirectory.appendingPathComponent(Self.filename(for: receipt))
        if let inlineVideo {
            return try Self.write(inlineVideo, to: target)
        }
        if let fileID = receipt.fileID {
            do {
                onProgress("Waiting for Google to finish the file…")
                try await waitUntilActive(fileID, key: key)
                onProgress("Downloading the video…")
                return try await download(fileID, to: target, key: key)
            } catch is CancellationError {
                throw CancellationError()
            } catch let error as GeminiVideoError {
                // A file that is gone or failed still has its interaction behind it. Key,
                // billing and quota failures would fail the same way there, so they stop here.
                guard case .server = error else { throw error }
                onProgress("Reading the stored result back from Google…")
            } catch {
                onProgress("Reading the stored result back from Google…")
            }
        }
        return try await readBack(receipt.interactionID, to: target, key: key)
    }

    private func waitUntilActive(_ fileID: String, key: String) async throws {
        let url = try Self.fileURL(fileID)
        let clock = ContinuousClock()
        let deadline = clock.now + fileDeadline
        var failures = 0
        while true {
            try Task.checkCancellation()
            let (data, status) = try await get(url, key: key, limit: RemoteHTTP.controlResponseLimit)
            if (200..<300).contains(status) {
                failures = 0
                let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                let file = (object?["file"] as? [String: Any]) ?? object
                switch file?["state"] as? String {
                case "ACTIVE": return
                case "FAILED":
                    throw GeminiVideoError.server("Google marked the generated file as failed.")
                default: break
                }
            } else if status == 404 {
                throw GeminiVideoError.server("Google no longer has the generated file.")
            } else if status == 429 || status >= 500 {
                failures += 1
                if failures >= 5 {
                    throw GeminiVideoError.server(
                        "Google kept failing while the file was checked (HTTP \(status))."
                    )
                }
            } else {
                throw Self.failure(status: status, body: data, key: key, creating: false)
            }
            guard clock.now < deadline else {
                throw GeminiVideoError.server("Google did not finish the file in time.")
            }
            try await Task.sleep(for: pollInterval)
        }
    }

    /// The key goes only to the Gemini API host. If the download redirects anywhere else
    /// (a signed storage URL), that hop is fetched without the key.
    private func download(_ fileID: String, to target: URL, key: String) async throws -> URL {
        let url = try Self.downloadURL(fileID)
        var probe = URLRequest(url: url)
        probe.timeoutInterval = 60
        probe.setValue(key, forHTTPHeaderField: Self.keyHeader)
        let (bytes, response) = try await session.bytes(for: probe, delegate: NoRedirects())
        let status = (response as? HTTPURLResponse)?.statusCode ?? 502
        let file: URL
        switch status {
        case 200..<300:
            bytes.task.cancel()
            file = try await RemoteArtifactTransfer.download(
                from: url, policy: .sameOrigin(Self.base), credentialOrigin: Self.base,
                apiKeyHeader: (Self.keyHeader, key), to: target,
                maximumBytes: Self.maximumVideoBytes,
                budget: RemoteByteBudget(limit: Self.maximumVideoBytes), timeout: 900,
                allowedContentTypes: ["video/mp4", "application/octet-stream"],
                sessionConfiguration: session.configuration
            )
        case 301, 302, 303, 307, 308:
            bytes.task.cancel()
            guard let location = (response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Location"),
                  let next = URL(string: location, relativeTo: url)?.absoluteURL,
                  next.scheme?.lowercased() == "https"
            else { throw GeminiVideoError.server("Google redirected the download somewhere unusable.") }
            if RemoteURLPolicy.sameOrigin(Self.base, next) {
                file = try await RemoteArtifactTransfer.download(
                    from: next, policy: .sameOrigin(Self.base), credentialOrigin: Self.base,
                    apiKeyHeader: (Self.keyHeader, key), to: target,
                    maximumBytes: Self.maximumVideoBytes,
                    budget: RemoteByteBudget(limit: Self.maximumVideoBytes), timeout: 900,
                    allowedContentTypes: ["video/mp4", "application/octet-stream"],
                    sessionConfiguration: session.configuration
                )
            } else {
                file = try await publicDownload(next, target, Self.maximumVideoBytes)
            }
        case 404:
            bytes.task.cancel()
            throw GeminiVideoError.server("Google no longer has the generated file.")
        default:
            var body = Data()
            for try await byte in bytes {
                guard body.count < RemoteHTTP.errorResponseLimit else { break }
                body.append(byte)
            }
            throw Self.failure(status: status, body: body, key: key, creating: false)
        }
        do { try Self.validateMP4(file) } catch {
            try? FileManager.default.removeItem(at: file)
            throw error
        }
        return file
    }

    /// `GET /v1beta/interactions/{id}`: Google returns the video inline here even when the
    /// create asked for URI delivery.
    private func readBack(_ interactionID: String, to target: URL, key: String) async throws -> URL {
        guard let url = RemotePathIdentifier.appending(
            interactionID, to: Self.base.appendingPathComponent("v1beta/interactions")
        ) else { throw GeminiVideoError.invalidOutput("The saved Gemini receipt is invalid.") }
        let (data, status) = try await get(url, key: key, limit: Self.maximumInlineResponseBytes)
        guard (200..<300).contains(status) else {
            if status == 404 {
                throw GeminiVideoError.server(
                    "Google no longer has this result. Stored results are kept for a limited time."
                )
            }
            throw Self.failure(status: status, body: data, key: key, creating: false)
        }
        let created = try Self.parseCreated(data, key: key)
        guard let video = created.inlineVideo else {
            throw GeminiVideoError.server("Google's stored result did not include the video.")
        }
        return try Self.write(video, to: target)
    }

    private func get(_ url: URL, key: String, limit: Int) async throws -> (Data, Int) {
        var request = URLRequest(url: url)
        request.timeoutInterval = 120
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue(key, forHTTPHeaderField: Self.keyHeader)
        do {
            let (data, response) = try await RemoteHTTP.data(
                for: request, session: session, policy: .sameOrigin(Self.base),
                credentialOrigin: Self.base, successLimit: limit
            )
            return (data, (response as? HTTPURLResponse)?.statusCode ?? 502)
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as URLError where error.code == .cancelled {
            throw CancellationError()
        } catch {
            throw GeminiVideoError.server(Self.redacted(error.localizedDescription, key: key))
        }
    }

    // MARK: Parsing

    static func parseCreated(_ data: Data, key: String) throws -> GeminiVideoCreated {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let id = root["id"] as? String,
              RemotePathIdentifier.appending(id, to: base) != nil else {
            // Google answered, so it may well have generated and billed the clip, but
            // there is no id to fetch it by: the same position as a lost answer.
            throw GeminiVideoError.outcomeUnknown(
                "Google's answer could not be read as a finished request."
            )
        }
        let usage = parseUsage(root["usage"] as? [String: Any])
        let status = root["status"] as? String
        let errorText = (root["errors"] as? [[String: Any]] ?? [])
            .compactMap { $0["message"] as? String }
            .joined(separator: " ")

        if let status, ["failed", "cancelled", "incomplete"].contains(status), findVideo(root) == nil {
            let detail = redacted(errorText.isEmpty ? "Status: \(status)." : errorText, key: key)
            throw status == "failed" ? GeminiVideoError.blocked(detail)
                : GeminiVideoError.server("Google ended the generation early. \(detail)")
        }
        guard let video = findVideo(root) else {
            throw GeminiVideoError.blocked(redacted(errorText, key: key))
        }
        if let encoded = video["data"] as? String {
            guard let bytes = Data(base64Encoded: encoded, options: .ignoreUnknownCharacters),
                  !bytes.isEmpty else {
                throw GeminiVideoError.invalidOutput("Google's inline video could not be decoded.")
            }
            return GeminiVideoCreated(
                receipt: GeminiVideoReceipt(interactionID: id, fileID: nil, usage: usage),
                inlineVideo: bytes
            )
        }
        // No usable file id: the stored interaction is read back instead (`save` falls
        // through to it), rather than calling a finished, billed clip a failure.
        let fileID = (video["uri"] as? String).flatMap(fileID(fromURI:))
        return GeminiVideoCreated(
            receipt: GeminiVideoReceipt(interactionID: id, fileID: fileID, usage: usage),
            inlineVideo: nil
        )
    }

    /// The first video content in the model's output. Tolerant of the step shapes Google's
    /// guide and its API reference disagree on; never indexes a fixed position.
    static func findVideo(_ root: [String: Any]) -> [String: Any]? {
        for step in root["steps"] as? [[String: Any]] ?? [] {
            if let kind = step["type"] as? String, kind != "model_output" { continue }
            for item in step["content"] as? [[String: Any]] ?? [] where item["type"] as? String == "video" {
                return item
            }
        }
        // `output_video` is the SDKs' convenience field; accept it if it ever appears.
        return root["output_video"] as? [String: Any]
    }

    static func parseUsage(_ usage: [String: Any]?) -> GeminiVideoUsage? {
        guard let usage else { return nil }
        let video = (usage["output_tokens_by_modality"] as? [[String: Any]] ?? [])
            .first { ($0["modality"] as? String)?.lowercased() == "video" }?["tokens"] as? Int
        return GeminiVideoUsage(
            inputTokens: usage["total_input_tokens"] as? Int,
            outputTokens: usage["total_output_tokens"] as? Int,
            videoOutputTokens: video
        )
    }

    /// Google shows the file three ways: `files/abc-123`, a full `…/files/abc-123:download`
    /// URL, and a URI ending in the id. Ids may contain dashes. Only the id is kept; the
    /// URL the key is sent to is always built here, never taken from the response.
    static func fileID(fromURI uri: String) -> String? {
        guard let range = uri.range(of: "files/", options: .backwards) else { return nil }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let id = String(uri[range.upperBound...].unicodeScalars
            .prefix { allowed.contains($0) && $0.isASCII }
            .map(Character.init))
        return isSafeFileID(id) ? id : nil
    }

    /// Ids are checked again when they come back from a saved receipt, not only when
    /// they are first parsed: the URL the key is sent to is built from them.
    static func isSafeFileID(_ id: String) -> Bool {
        !id.isEmpty && id.utf8.count <= RemotePathIdentifier.maximumBytes
            && id.unicodeScalars.allSatisfy {
                $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_")
            }
    }

    static func fileURL(_ fileID: String) throws -> URL {
        guard isSafeFileID(fileID), let url = RemotePathIdentifier.appending(
            fileID, to: base.appendingPathComponent("v1beta/files")
        ) else { throw GeminiVideoError.invalidOutput("The saved Gemini file id is invalid.") }
        return url
    }

    static func downloadURL(_ fileID: String) throws -> URL {
        _ = try fileURL(fileID)
        guard let url = URL(string: base.absoluteString + "/v1beta/files/\(fileID):download?alt=media")
        else { throw GeminiVideoError.invalidOutput("The saved Gemini file id is invalid.") }
        return url
    }

    static func filename(for receipt: GeminiVideoReceipt) -> String {
        let safe = receipt.interactionID.unicodeScalars
            .filter { $0.isASCII && (CharacterSet.alphanumerics.contains($0) || $0 == "-" || $0 == "_") }
            .prefix(64)
        let name = String(String.UnicodeScalarView(safe))
        return "Gemini-\(name.isEmpty ? UUID().uuidString : name).mp4"
    }

    // MARK: Errors

    /// Google's Interactions errors are `{"error": {"code": "snake_case", "message"}}`; older
    /// Gemini endpoints answer `{"error": {"code": 400, "status": "INVALID_ARGUMENT",
    /// "details": [{"reason": "API_KEY_INVALID"}]}}`. Both are read.
    static func failure(status: Int, body: Data, key: String, creating: Bool) -> GeminiVideoError {
        let root = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let error = root?["error"] as? [String: Any]
        let code = ((error?["code"] as? String) ?? (error?["status"] as? String) ?? "").lowercased()
        let reasons = (error?["details"] as? [[String: Any]] ?? []).compactMap { $0["reason"] as? String }
        let message = redacted(
            (error?["message"] as? String).map { "Google said: \($0)" } ?? "HTTP \(status).", key: key
        )

        if creating && (status >= 500 || status == 408 || status == 499) {
            return .outcomeUnknown(message)
        }
        // A wrong, expired, leaked or blocked key has come back as 401, as 400 with
        // API_KEY_INVALID, and as 403 with only the message saying so.
        let lowered = message.lowercased()
        let saysKeyIsBad = lowered.contains("api key")
            && ["invalid", "not valid", "expired", "leaked", "blocked"].contains { lowered.contains($0) }
        if status == 401 || code == "authentication" || reasons.contains("API_KEY_INVALID")
            || saysKeyIsBad {
            return .keyRejected(message)
        }
        if status == 402 || status == 403 || code == "payment_required"
            || code == "failed_precondition" {
            return .billing(message)
        }
        if status == 404 || code == "not_found" || code == "model_not_found" {
            return .modelUnavailable(message)
        }
        if status == 429 || code.contains("rate_limit") || code.contains("quota")
            || code == "too_many_requests" || code == "resource_exhausted" {
            return .rateLimited(message)
        }
        let blockedCodes = [
            "safety", "recitation", "language", "prohibited_content", "spii", "blocklist",
            "image_safety", "image_prohibited_content", "image_recitation", "image_other",
            "content_blocked",
        ]
        if blockedCodes.contains(code) { return .blocked(message) }
        if status >= 500 { return .server("Google had a problem (HTTP \(status)). \(message)") }
        return .rejected("Google rejected the request (HTTP \(status)). \(message)")
    }

    /// Nothing that looks like the key leaves this type in a message.
    static func redacted(_ text: String, key: String) -> String {
        var text = text
        if !key.isEmpty { text = text.replacingOccurrences(of: key, with: "[key]") }
        for pattern in [#"key=[^&\s"']+"#, #"AIza[0-9A-Za-z_\-]{20,}"#] {
            text = text.replacingOccurrences(of: pattern, with: "[key]", options: .regularExpression)
        }
        return String(text.prefix(600))
    }

    static func checkedKey(_ apiKey: String) throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty, key.utf8.count <= 512,
              key.unicodeScalars.allSatisfy({ $0.isASCII && $0.value > 32 && $0.value < 127 })
        else { throw GeminiVideoError.missingKey }
        return key
    }

    // MARK: Files

    private static func write(_ video: Data, to target: URL) throws -> URL {
        let manager = FileManager.default
        try manager.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        guard video.count > 12, String(data: video[4..<8], encoding: .ascii) == "ftyp" else {
            throw GeminiVideoError.invalidOutput("Google's video is not an MP4 file.")
        }
        try video.write(to: target, options: .atomic)
        return target
    }

    static func validateMP4(_ file: URL) throws {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        let header = try handle.read(upToCount: 12) ?? Data()
        guard header.count == 12, String(data: header[4..<8], encoding: .ascii) == "ftyp" else {
            throw GeminiVideoError.invalidOutput("The downloaded file is not an MP4 video.")
        }
    }
}

/// Hands a redirect back unfollowed, so the runtime decides who gets the key.
private final class NoRedirects: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
