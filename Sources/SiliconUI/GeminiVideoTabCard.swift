import AppKit
import SiliconRuntime
import SwiftUI
import UniformTypeIdentifiers

/// Gemini Omni Flash, Google's hosted video model, with the owner's own Gemini API key.
///
/// The one video option here that costs money per clip and sends the prompt off the Mac,
/// so it says both up front, stays off until a key is saved and the switch is turned on,
/// and shows the estimate in a confirmation before every request.
struct GeminiVideoTabCard: View {
    @Environment(AppModel.self) private var app
    @State private var isExpanded = true
    @State private var keyDraft = ""
    @State private var keyFailed = false

    private var studio: GeminiVideoStudio { app.geminiVideoStudio }

    var body: some View {
        @Bindable var studio = studio
        CollapsibleCard(title: "Google Gemini video", systemImage: "cloud", badge: badge,
                        isExpanded: $isExpanded) {
            VStack(alignment: .leading, spacing: 12) {
                Text("Optional and paid. Generates video with sound through Google's Gemini Omni "
                     + "Flash, using your own Gemini API key. Your prompt and any frames are sent "
                     + "to Google, and each clip is billed to the key's project. Gemini Omni Flash "
                     + "has no free tier.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                keyRow
                Toggle("Use Gemini Omni Flash for video", isOn: Binding(
                    get: { studio.enabled },
                    set: { on in Task { await studio.setEnabled(on) } }
                ))
                .disabled(!studio.isRestored || !studio.hasKey || studio.isBusy)

                if studio.isReady {
                    composer(studio)
                }
                status(studio)

                if let file = studio.displayedClip {
                    Divider()
                    ClipPlayer(url: file)
                        .frame(height: 210)
                        .clipShape(.rect(cornerRadius: 8))
                    HStack {
                        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([file]) }
                        Button("Open video") { NSWorkspace.shared.open(file) }
                    }
                    .controlSize(.small)
                }
                if !studio.history.isEmpty {
                    history(studio)
                }
            }
        }
        .task { await studio.restore() }
        .confirmationDialog(
            "Send this to Google?",
            isPresented: Binding(
                get: { studio.awaitingConfirmation != nil },
                set: { if !$0 { studio.cancelConfirmation() } }
            ),
            presenting: studio.awaitingConfirmation
        ) { estimate in
            Button("Generate for about \(estimate.formatted)") {
                studio.confirmGeneration(outputDirectory: app.settings.resolvedVideoOutputDirectory)
            }
            Button("Cancel", role: .cancel) { studio.cancelConfirmation() }
        } message: { estimate in
            Text("\(studio.seconds) seconds at \(studio.resolution.displayName), "
                 + "\(studio.aspectRatio.rawValue). Google bills about \(estimate.formatted) "
                 + "for the video (\(estimate.videoOutputTokens.formatted()) output tokens at "
                 + "$12 per million), plus a little for the prompt, frames and the model's "
                 + "short text. It is billed even if you stop waiting.")
        }
    }

    private var badge: String {
        if studio.isBusy { return "generating" }
        if studio.pending != nil { return "saved result" }
        if !studio.hasKey { return "add key" }
        return studio.enabled ? "on" : "off"
    }

    @ViewBuilder
    private var keyRow: some View {
        HStack {
            SecureField(studio.hasKey ? "Key saved. Paste a new one to replace it"
                                      : "Gemini API key", text: $keyDraft)
                .textFieldStyle(.roundedBorder)
            Button(studio.hasKey && keyDraft.isEmpty ? "Remove" : "Save") {
                let text = keyDraft
                keyDraft = ""
                Task { keyFailed = !(await studio.setKey(text)) }
            }
            .disabled(studio.isBusy || (!studio.hasKey && keyDraft.trimmingCharacters(in: .whitespaces).isEmpty))
        }
        .controlSize(.small)
        if keyFailed {
            Text("The Keychain refused to store the key.").font(.caption).foregroundStyle(.red)
        }
        Link("Get a key in Google AI Studio", destination: URL(string: "https://aistudio.google.com/apikey")!)
            .font(.caption)
    }

    @ViewBuilder
    private func composer(_ studio: GeminiVideoStudio) -> some View {
        @Bindable var studio = studio
        Divider()
        TextField("Describe the scene, the motion and the sound", text: $studio.prompt, axis: .vertical)
            .lineLimit(3...8)
            .padding(8)
            .background(.background.secondary, in: .rect(cornerRadius: 7))
            .disabled(studio.isBusy)
        Picker("Shape", selection: $studio.aspectRatio) {
            ForEach(GeminiVideoAspectRatio.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        .disabled(studio.isBusy)
        Picker("Resolution", selection: $studio.resolution) {
            ForEach(GeminiVideoResolution.allCases, id: \.self) { Text($0.displayName).tag($0) }
        }
        .disabled(studio.isBusy)
        Stepper("Length: \(studio.seconds) s", value: $studio.seconds,
                in: studio.lastFrame == nil ? GeminiVideoRequest.durations
                                            : GeminiVideoRequest.interpolationDurations)
            .disabled(studio.isBusy)
        framePicker("First frame", value: studio.firstFrame) {
            studio.firstFrame = $0
            if $0 == nil { studio.lastFrame = nil }
        }
        if studio.firstFrame != nil {
            framePicker("Last frame", value: studio.lastFrame) {
                studio.lastFrame = $0
                if $0 != nil { studio.seconds = min(studio.seconds, 10) }
            }
        }
        Text("About \(studio.estimate.formatted) for this clip: Google bills "
             + "\(studio.resolution.outputTokensPerSecond.formatted()) video tokens a second at "
             + "\(studio.resolution.displayName), at $12 per million.")
            .font(.caption).foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)

        if studio.uncertainSubmission {
            Label("Check your usage in Google AI Studio before sending another request: the last "
                  + "one may have been generated and billed.", systemImage: "exclamationmark.triangle")
                .font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Button("I checked my usage") { Task { await studio.acknowledgeUnknownOutcome() } }
                .controlSize(.small)
        } else if studio.pending == nil {
            Button("Generate video…") { studio.requestGeneration() }
                .buttonStyle(.borderedProminent)
                .disabled(!studio.canGenerate)
        }
    }

    @ViewBuilder
    private func status(_ studio: GeminiVideoStudio) -> some View {
        if let pending = studio.pending, !studio.isBusy {
            Text("Google finished this clip but it has not been saved here yet. Download again "
                 + "fetches it without generating or paying again.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Download again") { Task { await studio.resume() } }
                Button("Forget it") { Task { await studio.forgetPending() } }
                    .buttonStyle(.link)
            }
            .controlSize(.small)
            .help(pending.prompt)
        }
        if let stage = studio.stage {
            HStack(alignment: .firstTextBaseline) {
                if studio.isBusy { ProgressView().controlSize(.small) }
                VStack(alignment: .leading, spacing: 2) {
                    Text(stage).font(.caption).foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let started = studio.startedAt {
                        TimelineView(.periodic(from: started, by: 1)) { context in
                            Text("\(Int(context.date.timeIntervalSince(started))) s")
                                .font(.caption2.monospacedDigit()).foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer()
                if studio.isBusy && studio.pending == nil {
                    Button("Stop waiting") { studio.stopWaiting() }
                        .controlSize(.small)
                        .help("Stops waiting here. Google may still finish and bill the clip.")
                }
            }
        }
        if let error = studio.error {
            Text(error).font(.caption).foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
    }

    private func history(_ studio: GeminiVideoStudio) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Saved Gemini clips").font(.caption).foregroundStyle(.secondary)
            ForEach(studio.history.prefix(10)) { clip in
                Button {
                    studio.selectedClip = clip.file
                } label: {
                    HStack {
                        Image(systemName: "play.rectangle")
                        Text(clip.prompt).lineLimit(1)
                        Spacer()
                        if let cost = clip.usage?.videoUSD {
                            Text(String(format: "$%.2f", cost)).font(.caption2).foregroundStyle(.secondary)
                        }
                        Text(clip.completedAt, style: .date).font(.caption2).foregroundStyle(.secondary)
                    }
                }
                .buttonStyle(.plain)
                .help(clip.file.path)
            }
        }
    }

    private func framePicker(_ title: String, value: URL?, set: @escaping (URL?) -> Void) -> some View {
        HStack {
            Button(value == nil ? "Add \(title.lowercased())" : title) {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.png, .jpeg, .webP, .heic, .heif, .gif, .bmp, .tiff]
                panel.allowsMultipleSelection = false
                panel.canChooseDirectories = false
                if panel.runModal() == .OK { set(panel.url) }
            }
            .disabled(studio.isBusy)
            if let value {
                Text(value.lastPathComponent).font(.caption).lineLimit(1).truncationMode(.middle)
                Button("Remove", systemImage: "xmark") { set(nil) }
                    .labelStyle(.iconOnly).disabled(studio.isBusy)
            }
        }
        .controlSize(.small)
    }
}
