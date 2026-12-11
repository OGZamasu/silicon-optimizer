import Foundation
import SiliconRuntime
import Testing
@testable import SiliconUI

private actor GeminiStudioFake {
    enum Failure: Error { case offline }
    private(set) var creates: [GeminiVideoRequest] = []
    private(set) var saves = 0
    var createFailure: GeminiVideoError?
    var saveFailuresRemaining = 0

    func failCreate(_ error: GeminiVideoError?) { createFailure = error }
    func failNextSave() { saveFailuresRemaining = 1 }

    func create(_ request: GeminiVideoRequest, key: String) throws -> GeminiVideoCreated {
        creates.append(request)
        if let createFailure { throw createFailure }
        return GeminiVideoCreated(
            receipt: GeminiVideoReceipt(
                interactionID: "v1_test\(creates.count)", fileID: "file-\(creates.count)",
                usage: GeminiVideoUsage(videoOutputTokens: 46_336)
            ),
            inlineVideo: nil
        )
    }

    func save(_ receipt: GeminiVideoReceipt, directory: URL) throws -> URL {
        saves += 1
        if saveFailuresRemaining > 0 {
            saveFailuresRemaining -= 1
            throw Failure.offline
        }
        return directory.appendingPathComponent("Gemini-\(receipt.interactionID).mp4")
    }

    nonisolated var client: GeminiVideoStudioClient {
        .init(
            create: { try await self.create($0, key: $1) },
            save: { receipt, _, _, directory, _ in try await self.save(receipt, directory: directory) }
        )
    }
}

private let secret = "AIzaStudioSecret_0123456789abcdef"

@MainActor
@Suite("Gemini video studio", .serialized)
struct GeminiVideoStudioTests {
    private func storage() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("gemini-studio-\(UUID().uuidString)/studio.json")
    }

    private func ready(_ fake: GeminiStudioFake, storage: URL? = nil) async -> GeminiVideoStudio {
        let studio = GeminiVideoStudio(storageURL: storage, client: fake.client, keys: .memory(secret))
        await studio.restore()
        await studio.setEnabled(true)
        studio.prompt = "A fox in snow"
        return studio
    }

    @Test func itStaysOffUntilAKeyIsSavedAndItIsSwitchedOn() async {
        let studio = GeminiVideoStudio(client: GeminiStudioFake().client, keys: .memory())
        await studio.restore()
        studio.prompt = "A fox"
        await studio.setEnabled(true)
        #expect(!studio.enabled, "no key, so the switch does not stick")
        #expect(!studio.canGenerate)

        await studio.setKey(secret)
        #expect(studio.hasKey)
        #expect(!studio.enabled, "saving a key does not switch it on")
        await studio.setEnabled(true)
        #expect(studio.canGenerate)

        await studio.setKey("")
        #expect(!studio.hasKey)
        #expect(!studio.enabled, "removing the key switches it off")
    }

    @Test func nothingIsSentUntilTheEstimateIsConfirmed() async throws {
        let fake = GeminiStudioFake()
        let studio = await ready(fake)
        studio.seconds = 10
        studio.resolution = .p720

        studio.requestGeneration()
        #expect(studio.awaitingConfirmation?.formatted == "$0.70")
        #expect(await fake.creates.isEmpty)
        studio.cancelConfirmation()
        #expect(studio.awaitingConfirmation == nil)
        #expect(await fake.creates.isEmpty)

        studio.requestGeneration()
        studio.confirmGeneration(outputDirectory: FileManager.default.temporaryDirectory)
        await studio.work?.value
        #expect(await fake.creates.count == 1)
        #expect(studio.history.first?.id == "v1_test1")
        #expect(studio.pending == nil)
    }

    /// A failed download keeps the receipt; trying again fetches, it never generates.
    @Test func aFailedSaveKeepsTheReceiptAndRetryingNeverPaysAgain() async throws {
        let fake = GeminiStudioFake()
        let url = storage()
        let studio = await ready(fake, storage: url)
        await fake.failNextSave()

        studio.requestGeneration()
        studio.confirmGeneration(outputDirectory: FileManager.default.temporaryDirectory)
        await studio.work?.value
        #expect(studio.pending?.receipt.interactionID == "v1_test1")
        #expect(studio.error?.contains("Download again") == true)

        let saved = try String(contentsOf: url, encoding: .utf8)
        #expect(saved.contains("v1_test1"), "the receipt is on disk before the download")
        #expect(!saved.contains(secret), "the key is never written to the studio's file")

        let reopened = GeminiVideoStudio(storageURL: url, client: fake.client, keys: .memory(secret))
        await reopened.restore()
        #expect(reopened.pending?.receipt.fileID == "file-1")
        await reopened.resume()
        #expect(reopened.pending == nil)
        #expect(reopened.history.first?.id == "v1_test1")
        #expect(await fake.creates.count == 1, "resuming never generates again")
        #expect(await fake.saves == 2)
    }

    @Test func anUnknownOutcomeBlocksTheNextRequestUntilAcknowledged() async throws {
        let fake = GeminiStudioFake()
        let studio = await ready(fake)
        await fake.failCreate(.outcomeUnknown("Connection lost."))

        studio.requestGeneration()
        studio.confirmGeneration(outputDirectory: FileManager.default.temporaryDirectory)
        await studio.work?.value
        #expect(studio.uncertainSubmission)
        #expect(!studio.canGenerate)
        #expect(studio.error?.contains("Google AI Studio") == true)

        await fake.failCreate(nil)
        await studio.acknowledgeUnknownOutcome()
        #expect(studio.canGenerate)
    }

    @Test func aRefusedRequestIsReportedAndCanBeFixedAndRetried() async throws {
        let fake = GeminiStudioFake()
        let studio = await ready(fake)
        await fake.failCreate(.billing("Google said: Billing is disabled."))

        studio.requestGeneration()
        studio.confirmGeneration(outputDirectory: FileManager.default.temporaryDirectory)
        await studio.work?.value
        #expect(!studio.uncertainSubmission, "a refusal is a known outcome")
        #expect(studio.error?.contains("no free tier") == true)
        #expect(studio.canGenerate)
    }

    @Test func aLastFrameIsDroppedWithItsFirstFrame() {
        let studio = GeminiVideoStudio(client: GeminiStudioFake().client, keys: .memory(secret))
        studio.prompt = "x"
        studio.lastFrame = URL(fileURLWithPath: "/tmp/last.png")
        #expect(studio.request.lastFrame == nil, "a last frame without a first is never sent")
    }
}
