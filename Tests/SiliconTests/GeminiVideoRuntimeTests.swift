import Foundation
import Testing
@testable import SiliconRuntime

private struct GeminiReply: Sendable {
    var status = 200
    var data: Data
    var headers: [String: String] = ["Content-Type": "application/json"]

    init(_ value: [String: Any], status: Int = 200) {
        self.status = status
        self.data = try! JSONSerialization.data(withJSONObject: value)
    }
    init(data: Data, status: Int = 200, headers: [String: String]) {
        self.data = data; self.status = status; self.headers = headers
    }
}

private final class GeminiHTTPState: @unchecked Sendable {
    static let shared = GeminiHTTPState()
    private let lock = NSLock()
    private var requests: [URLRequest] = []
    private var responder: @Sendable (URLRequest) throws -> GeminiReply = { _ in .init([:]) }

    func reset(_ responder: @escaping @Sendable (URLRequest) throws -> GeminiReply) {
        lock.withLock { requests = []; self.responder = responder }
    }
    func reply(_ request: URLRequest) throws -> GeminiReply {
        let responder = lock.withLock { requests.append(request); return self.responder }
        return try responder(request)
    }
    var seen: [URLRequest] { lock.withLock { requests } }
}

private final class GeminiHTTPStub: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let reply = try GeminiHTTPState.shared.reply(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: reply.status, httpVersion: "HTTP/1.1",
                headerFields: reply.headers
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: reply.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}

private final class PublicDownloads: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func record(_ url: URL) { lock.withLock { urls.append(url) } }
    var seen: [URL] { lock.withLock { urls } }
}

/// A minimal MP4: an `ftyp` box is all the runtime checks.
private let mp4 = Data([0, 0, 0, 0x18]) + Data("ftypisom".utf8) + Data(repeating: 0, count: 64)
private let key = "AIzaTestKey_0123456789abcdefghij"

@Suite("Gemini Omni Flash video transport", .serialized, .timeLimit(.minutes(2)))
struct GeminiVideoRuntimeTests {
    private var state: GeminiHTTPState { .shared }

    private func runtime(_ downloads: PublicDownloads = PublicDownloads()) -> GeminiVideoRuntime {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [GeminiHTTPStub.self]
        return GeminiVideoRuntime(
            session: URLSession(configuration: configuration),
            pollInterval: .milliseconds(1), fileDeadline: .seconds(5),
            publicDownload: { remote, destination, _ in
                downloads.record(remote)
                try mp4.write(to: destination)
                return destination
            }
        )
    }

    private func directory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-video-tests-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private static func body(_ request: URLRequest) throws -> [String: Any] {
        var data = request.httpBody
        if data == nil, let stream = request.httpBodyStream {
            stream.open()
            defer { stream.close() }
            var buffer = [UInt8](repeating: 0, count: 65_536)
            data = Data()
            while stream.hasBytesAvailable {
                let count = stream.read(&buffer, maxLength: buffer.count)
                if count <= 0 { break }
                data?.append(contentsOf: buffer.prefix(count))
            }
        }
        let bytes = try #require(data)
        return try #require(JSONSerialization.jsonObject(with: bytes) as? [String: Any])
    }

    /// The interaction shape on Google's Omni guide, URI delivery.
    private static func completed(uri: String) -> [String: Any] {
        [
            "id": "v1_abc123", "object": "interaction", "status": "completed",
            "model": "gemini-omni-1.2-flash",
            "steps": [
                ["type": "user_input", "content": [["type": "text", "text": "A fox"]]],
                ["type": "thought", "summary": [["type": "text", "text": "Planning"]]],
                ["type": "model_output", "content": [
                    ["type": "video", "mime_type": "video/mp4", "uri": uri],
                ]],
            ],
            "usage": [
                "total_input_tokens": 12, "total_output_tokens": 46_500,
                "output_tokens_by_modality": [["modality": "video", "tokens": 46_336]],
            ],
        ]
    }

    // MARK: Request

    @Test func aTextRequestSendsTheDocumentedBodyWithTheKeyInAHeader() async throws {
        state.reset { _ in .init(Self.completed(uri: "files/abc-123")) }
        let request = GeminiVideoRequest(prompt: "A fox in snow", seconds: 10,
                                         resolution: .p720, aspectRatio: .portrait)
        let created = try await runtime().create(request, apiKey: key)

        let sent = try #require(state.seen.first)
        #expect(sent.httpMethod == "POST")
        #expect(sent.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
        #expect(sent.value(forHTTPHeaderField: "x-goog-api-key") == key)
        #expect(sent.url?.query == nil, "the key never goes in the URL")
        let body = try Self.body(sent)
        #expect(body["model"] as? String == "gemini-omni-1.2-flash")
        #expect(body["input"] as? String == "A fox in snow")
        #expect(body["store"] as? Bool == true)
        let format = try #require(body["response_format"] as? [String: Any])
        #expect(format["type"] as? String == "video")
        #expect(format["delivery"] as? String == "uri")
        #expect(format["duration"] as? String == "10s")
        #expect(format["resolution"] as? String == "720p")
        #expect(format["aspect_ratio"] as? String == "9:16")

        #expect(created.receipt.interactionID == "v1_abc123")
        #expect(created.receipt.fileID == "abc-123")
        #expect(created.receipt.usage?.videoOutputTokens == 46_336)
    }

    @Test func framesGoFirstInOrderWithTheirRolesSaidInWords() throws {
        let folder = try directory()
        let first = folder.appendingPathComponent("first.png")
        let last = folder.appendingPathComponent("last.jpg")
        try Data([1, 2, 3]).write(to: first)
        try Data([4, 5, 6]).write(to: last)
        let data = try GeminiVideoRuntime.createBody(GeminiVideoRequest(
            prompt: "Walk forward", seconds: 6, firstFrame: first, lastFrame: last
        ))
        let body = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        let input = try #require(body["input"] as? [[String: Any]])
        #expect(input.count == 3)
        #expect(input[0]["type"] as? String == "image")
        #expect(input[0]["mime_type"] as? String == "image/png")
        #expect(input[0]["data"] as? String == Data([1, 2, 3]).base64EncodedString())
        #expect(input[1]["mime_type"] as? String == "image/jpeg")
        let text = try #require(input[2]["text"] as? String)
        #expect(text.contains("first image") && text.contains("second image"))
        #expect(text.hasSuffix("Walk forward"))
    }

    @Test func requestsOutsideGooglesLimitsAreRefusedBeforeAnythingIsSent() throws {
        let frame = URL(fileURLWithPath: "/tmp/frame.png")
        #expect(throws: GeminiVideoError.self) { try GeminiVideoRequest(prompt: "  ").validate() }
        #expect(throws: GeminiVideoError.self) { try GeminiVideoRequest(prompt: "x", seconds: 2).validate() }
        #expect(throws: GeminiVideoError.self) { try GeminiVideoRequest(prompt: "x", seconds: 16).validate() }
        #expect(throws: GeminiVideoError.self) {
            try GeminiVideoRequest(prompt: "x", seconds: 5, lastFrame: frame).validate()
        }
        #expect(throws: GeminiVideoError.self) {
            try GeminiVideoRequest(prompt: "x", seconds: 12, firstFrame: frame, lastFrame: frame).validate()
        }
        try GeminiVideoRequest(prompt: "x", seconds: 15).validate()
        try GeminiVideoRequest(prompt: "x", seconds: 10, firstFrame: frame, lastFrame: frame).validate()
    }

    @Test func theEstimateUsesGooglesTokenRates() {
        let ten720 = GeminiVideoRequest(prompt: "x", seconds: 10, resolution: .p720).estimate
        #expect(ten720.videoOutputTokens == 57_920)
        #expect(abs(ten720.usd - 0.695_04) < 0.000_001)
        #expect(ten720.formatted == "$0.70")
        #expect(GeminiVideoRequest(prompt: "x", seconds: 15, resolution: .k4).estimate.formatted == "$3.13")
        #expect(GeminiVideoRequest(prompt: "x", seconds: 3, resolution: .p360).estimate.formatted == "$0.07")
    }

    // MARK: Fetch

    @Test func aFileIsWaitedForThenDownloadedWithTheKey() async throws {
        let polls = PublicDownloads()
        state.reset { request in
            let path = request.url?.path ?? ""
            if path == "/v1beta/files/abc-123" {
                polls.record(request.url!)
                return .init(["name": "files/abc-123", "state": polls.seen.count < 3 ? "PROCESSING" : "ACTIVE"])
            }
            if path == "/v1beta/files/abc-123:download" {
                return .init(data: mp4, headers: ["Content-Type": "video/mp4"])
            }
            return .init(["error": ["code": "not_found", "message": "no"]], status: 404)
        }
        let folder = try directory()
        let receipt = GeminiVideoReceipt(interactionID: "v1_abc123", fileID: "abc-123", usage: nil)
        let file = try await runtime().save(receipt, apiKey: key, outputDirectory: folder) { _ in }

        #expect(file.lastPathComponent == "Gemini-v1_abc123.mp4")
        #expect(try Data(contentsOf: file) == mp4)
        #expect(polls.seen.count == 3)
        let download = try #require(state.seen.last { $0.url?.path.hasSuffix(":download") == true })
        #expect(download.url?.query == "alt=media")
        #expect(download.value(forHTTPHeaderField: "x-goog-api-key") == key)
    }

    /// A download that redirects to another host is followed without the key.
    @Test func aCrossOriginRedirectIsFetchedWithoutTheKey() async throws {
        let signed = "https://video-downloads.storage.example.com/abc?sig=1"
        state.reset { request in
            switch request.url?.path ?? "" {
            case "/v1beta/files/abc-123": return .init(["state": "ACTIVE"])
            case "/v1beta/files/abc-123:download":
                return .init(data: Data(), status: 302, headers: ["Location": signed])
            default: return .init([:], status: 500)
            }
        }
        let downloads = PublicDownloads()
        let receipt = GeminiVideoReceipt(interactionID: "v1_abc123", fileID: "abc-123", usage: nil)
        let file = try await runtime(downloads).save(receipt, apiKey: key, outputDirectory: try directory()) { _ in }

        #expect(try Data(contentsOf: file) == mp4)
        #expect(downloads.seen == [URL(string: signed)!])
        #expect(!state.seen.contains { $0.url?.host == "video-downloads.storage.example.com" },
                "the keyed session never connects to the other host")
    }

    /// Files last 48 hours; a stored interaction longer. A missing file falls back to
    /// reading the interaction, which Google returns with the video inline.
    @Test func aMissingFileFallsBackToTheStoredInteraction() async throws {
        state.reset { request in
            switch request.url?.path ?? "" {
            case "/v1beta/files/abc-123": return .init(["error": ["code": "not_found"]], status: 404)
            case "/v1beta/interactions/v1_abc123":
                return .init(["id": "v1_abc123", "status": "completed", "steps": [
                    ["type": "model_output", "content": [
                        ["type": "video", "mime_type": "video/mp4", "data": mp4.base64EncodedString()],
                    ]],
                ]])
            default: return .init([:], status: 500)
            }
        }
        let receipt = GeminiVideoReceipt(interactionID: "v1_abc123", fileID: "abc-123", usage: nil)
        let file = try await runtime().save(receipt, apiKey: key, outputDirectory: try directory()) { _ in }
        #expect(try Data(contentsOf: file) == mp4)
        #expect(!state.seen.contains { $0.httpMethod == "POST" }, "nothing is generated again")
    }

    @Test func inlineVideoInTheCreateAnswerIsWrittenDirectly() async throws {
        state.reset { _ in
            .init(["id": "v1_inline", "status": "completed", "steps": [
                ["type": "model_output", "content": [
                    ["type": "video", "mime_type": "video/mp4", "data": mp4.base64EncodedString()],
                ]],
            ]])
        }
        let runtime = runtime()
        let created = try await runtime.create(GeminiVideoRequest(prompt: "x"), apiKey: key)
        #expect(created.receipt.fileID == nil)
        let file = try await runtime.save(created.receipt, inlineVideo: created.inlineVideo,
                                          apiKey: key, outputDirectory: try directory()) { _ in }
        #expect(try Data(contentsOf: file) == mp4)
    }

    // MARK: Failures

    @Test func failuresBecomeDistinctMessagesAndNeverShowTheKey() async throws {
        let cases: [(Int, [String: Any], (GeminiVideoError) -> Bool)] = [
            (401, ["error": ["code": "authentication", "message": "bad key \(key)"]],
             { if case .keyRejected = $0 { true } else { false } }),
            (400, ["error": ["code": 400, "status": "INVALID_ARGUMENT", "message": "API key not valid.",
                             "details": [["reason": "API_KEY_INVALID"]]]],
             { if case .keyRejected = $0 { true } else { false } }),
            (400, ["error": ["code": "failed_precondition", "message": "Billing is disabled."]],
             { if case .billing = $0 { true } else { false } }),
            (403, ["error": ["code": "permission_denied", "message": "Project needs billing changes."]],
             { if case .billing = $0 { true } else { false } }),
            (404, ["error": ["code": "model_not_found", "message": "The specified model was not found."]],
             { if case .modelUnavailable = $0 { true } else { false } }),
            (429, ["error": ["code": "quota_exceeded", "message": "Daily quota."]],
             { if case .rateLimited = $0 { true } else { false } }),
            (500, ["error": ["code": "api_error", "message": "Oops"]],
             { if case .outcomeUnknown = $0 { true } else { false } }),
        ]
        for (status, body, matches) in cases {
            let encoded = try JSONSerialization.data(withJSONObject: body)
            state.reset { _ in .init(data: encoded, status: status, headers: ["Content-Type": "application/json"]) }
            do {
                _ = try await runtime().create(GeminiVideoRequest(prompt: "x"), apiKey: key)
                Issue.record("HTTP \(status) did not fail")
            } catch let error as GeminiVideoError {
                #expect(matches(error), "HTTP \(status) became \(error)")
                #expect(!(error.errorDescription ?? "").contains(key))
            }
        }
    }

    @Test func aCompletedInteractionWithoutAVideoIsReportedAsBlocked() async throws {
        state.reset { _ in
            .init(["id": "v1_empty", "status": "completed", "steps": [
                ["type": "model_output", "content": [["type": "text", "text": "I can't make that."]]],
            ], "usage": ["total_output_tokens": 0]])
        }
        await #expect(throws: GeminiVideoError.blocked("")) {
            _ = try await runtime().create(GeminiVideoRequest(prompt: "x"), apiKey: key)
        }
    }

    @Test func aLostConnectionDuringCreateIsAnUnknownOutcome() async throws {
        state.reset { _ in throw URLError(.networkConnectionLost) }
        do {
            _ = try await runtime().create(GeminiVideoRequest(prompt: "x"), apiKey: key)
            Issue.record("a lost connection did not fail")
        } catch let error as GeminiVideoError {
            guard case .outcomeUnknown = error else {
                Issue.record("became \(error)")
                return
            }
        }
        #expect(state.seen.filter { $0.httpMethod == "POST" }.count == 1, "never retried")
    }

    @Test func anUnreadableSuccessIsAnUnknownOutcomeNotAFailure() async throws {
        state.reset { _ in .init(data: Data("<html>oops</html>".utf8), headers: ["Content-Type": "text/html"]) }
        do {
            _ = try await runtime().create(GeminiVideoRequest(prompt: "x"), apiKey: key)
            Issue.record("an unreadable answer did not fail")
        } catch let error as GeminiVideoError {
            guard case .outcomeUnknown = error else { Issue.record("became \(error)"); return }
        }
    }

    @Test func anUnusableFileLinkFallsBackToReadingTheResultBack() async throws {
        state.reset { request in
            if request.httpMethod == "POST" {
                return .init(["id": "v1_odd", "status": "completed", "steps": [
                    ["type": "model_output", "content": [["type": "video", "uri": "gs://bucket/clip.mp4"]]],
                ]])
            }
            if request.url?.path == "/v1beta/interactions/v1_odd" {
                return .init(["id": "v1_odd", "steps": [["type": "model_output", "content": [
                    ["type": "video", "data": mp4.base64EncodedString()],
                ]]]])
            }
            return .init([:], status: 500)
        }
        let runtime = runtime()
        let created = try await runtime.create(GeminiVideoRequest(prompt: "x"), apiKey: key)
        #expect(created.receipt.fileID == nil)
        let file = try await runtime.save(created.receipt, apiKey: key, outputDirectory: try directory()) { _ in }
        #expect(try Data(contentsOf: file) == mp4)
        #expect(state.seen.filter { $0.httpMethod == "POST" }.count == 1)
    }

    @Test func fileIDsAreReadFromEveryFormGoogleShows() {
        #expect(GeminiVideoRuntime.fileID(fromURI: "files/abc-123") == "abc-123")
        #expect(GeminiVideoRuntime.fileID(
            fromURI: "https://generativelanguage.googleapis.com/v1beta/files/abc-123:download?alt=media"
        ) == "abc-123")
        #expect(GeminiVideoRuntime.fileID(fromURI: "https://example.com/v1beta/files/x_y") == "x_y")
        #expect(GeminiVideoRuntime.fileID(fromURI: "https://example.com/video.mp4") == nil)
        #expect(!GeminiVideoRuntime.isSafeFileID("../secrets"))
        #expect(!GeminiVideoRuntime.isSafeFileID("abc:download?x"))
    }

    @Test func keysAreRedactedFromAnyText() {
        let text = "failed for \(key) at https://x/?key=\(key)&alt=media AIzaSyOtherKeyOtherKeyOther12345"
        let clean = GeminiVideoRuntime.redacted(text, key: key)
        #expect(!clean.contains(key))
        #expect(!clean.contains("AIzaSyOther"))
    }
}
