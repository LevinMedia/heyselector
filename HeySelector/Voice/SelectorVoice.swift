import AVFoundation
import SwiftUI

/// How fast the selector talks, set in Settings. Its voice is OpenAI's (see `OpenAIVoice`).
enum SelectorVoice {
    /// Playback speed for replies and updates, and for the instant acknowledgements.
    static let speechSpeedKey = "voiceSpeechSpeed"
    static let acknowledgementSpeedKey = "voiceAcknowledgementSpeed"
    static let defaultSpeechSpeed = 1.0
    static let defaultAcknowledgementSpeed = 1.0

    static var speechSpeed: Float {
        Float(UserDefaults.standard.object(forKey: speechSpeedKey) as? Double ?? defaultSpeechSpeed)
    }

    static var acknowledgementSpeed: Float {
        Float(UserDefaults.standard.object(forKey: acknowledgementSpeedKey) as? Double ?? defaultAcknowledgementSpeed)
    }
}

/// Settings → Voice: the OpenAI key, which OpenAI voice, and how fast it talks.
struct VoiceSettingsView: View {
    @AppStorage(SelectorVoice.speechSpeedKey) private var speechSpeed = SelectorVoice.defaultSpeechSpeed
    @AppStorage(SelectorVoice.acknowledgementSpeedKey) private var acknowledgementSpeed = SelectorVoice.defaultAcknowledgementSpeed
    @AppStorage(OpenAIVoice.voiceKey) private var openAIVoice = OpenAIVoice.defaultVoice
    @State private var preview = VoicePreview()
    @State private var keyDraft = ""
    @State private var editingKey = false
    private var openAI: OpenAIVoice { OpenAIVoice.shared }

    private static let sample = "Here's a crate for you. Late-night records, warm and a little dusty."

    var body: some View {
        List {
            Section {
                keyRows
            } header: {
                Text("OpenAI voice")
            } footer: {
                Text("HeySelector speaks with OpenAI's voices using your own OpenAI API key, billed to your OpenAI account (about 1.5\u{00A2} per minute of speech). The key stays in this iPhone's Keychain. Without a key, voice mode still listens and shows replies on screen.")
            }
            if openAI.hasKey {
                Section("Voices") {
                    ForEach(OpenAIVoice.voices, id: \.self) { id in
                        HStack {
                            Button { choose(id) } label: {
                                HStack {
                                    Text(id.capitalized)
                                    if id == OpenAIVoice.voices[0] || id == OpenAIVoice.voices[1] {
                                        Text("Recommended").font(.caption).foregroundStyle(.secondary)
                                    }
                                    Spacer()
                                    if id == openAIVoice { Image(systemName: "checkmark").foregroundStyle(Theme.gold) }
                                }
                                .contentShape(Rectangle())
                            }
                            .tint(.primary)
                            Button { play(Self.sample, voice: id, speed: speechSpeed) } label: {
                                Image(systemName: "play.circle")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Play \(id.capitalized)")
                        }
                    }
                }
                Section {
                    speedRow("Replies", value: $speechSpeed) { play(Self.sample, voice: openAIVoice, speed: speechSpeed) }
                    speedRow("Acknowledgements", value: $acknowledgementSpeed) {
                        play(Affirmation.next(), voice: openAIVoice, speed: acknowledgementSpeed)
                    }
                } header: {
                    Text("Speed")
                } footer: {
                    Text("Acknowledgements are the quick \u{201C}Got it\u{201D} lines it says the moment you stop talking.")
                }
            }
        }
        .navigationTitle("Voice")
        .onDisappear { preview.stop() }
    }

    // MARK: Key

    @ViewBuilder private var keyRows: some View {
        if openAI.hasKey && !editingKey {
            LabeledContent("API key", value: openAI.maskedKey ?? "")
            keyStatus
            Button("Replace key") {
                keyDraft = ""
                editingKey = true
            }
            Button("Remove key", role: .destructive) { openAI.remove() }
        } else {
            SecureField("Paste your OpenAI API key", text: $keyDraft)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            keyStatus
            HStack {
                Button("Save key") {
                    let draft = keyDraft
                    Task {
                        await openAI.save(draft)
                        if openAI.status == .working {
                            keyDraft = ""
                            editingKey = false
                        }
                    }
                }
                .disabled(keyDraft.trimmingCharacters(in: .whitespaces).isEmpty || openAI.status == .checking)
                if editingKey {
                    Spacer()
                    Button("Cancel") {
                        keyDraft = ""
                        editingKey = false
                    }
                    .buttonStyle(.borderless)
                }
            }
            Link("Get a key at platform.openai.com", destination: URL(string: "https://platform.openai.com/api-keys")!)
        }
    }

    @ViewBuilder private var keyStatus: some View {
        switch openAI.status {
        case .none:
            EmptyView()
        case .checking:
            LabeledContent("Checking the key…") { ProgressView() }
        case .working:
            Label("Working", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
        case .problem(let message):
            Label(message, systemImage: "exclamationmark.triangle.fill").foregroundStyle(.orange)
        }
    }

    // MARK: Voices and speed

    private func speedRow(_ title: String, value: Binding<Double>, play: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                Spacer()
                Text(String(format: "%.2f\u{00D7}", value.wrappedValue)).monospacedDigit().foregroundStyle(.secondary)
                Button(action: play) { Image(systemName: "play.circle") }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Play a sample")
            }
            Slider(value: value, in: 0.7...1.2, step: 0.02)
        }
    }

    /// Picks a voice, saves its acknowledgements and cues in the background, and plays a sample.
    private func choose(_ id: String) {
        openAIVoice = id
        openAI.warmLines()
        play(Self.sample, voice: id, speed: speechSpeed)
    }

    private func play(_ text: String, voice: String, speed: Double) {
        guard let key = openAI.usableKey else { return }
        preview.play(text, voice: voice, key: key, speed: Float(speed))
    }
}

/// Plays a voice sample in Settings, on its own little audio engine. Each voice's sample is saved
/// after the first play, so previewing again costs nothing.
@MainActor
final class VoicePreview {
    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let stretch = AVAudioUnitTimePitch()
    private var task: Task<Void, Never>?
    private let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)!

    func play(_ text: String, voice: String, key: String, speed: Float) {
        stop()
        let folder = OpenAIVoice.linesFolder(voice)
        task = Task { [weak self] in
            if let ready = VoiceLines.cached(text, in: folder) {
                self?.start(ready, speed: speed)
                return
            }
            do {
                let samples = try await OpenAIVoice.render(text, voice: voice, key: key)
                VoiceLines.store(samples, text, in: folder)
                guard !Task.isCancelled else { return }
                self?.start(samples, speed: speed)
            } catch {
                OpenAIVoice.shared.report(error)
            }
        }
    }

    private func start(_ samples: [Float], speed: Float) {
        guard !samples.isEmpty,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(samples.count))
        else { return }
        buffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { buffer.floatChannelData?[0].update(from: $0.baseAddress!, count: samples.count) }
        if !engine.attachedNodes.contains(player) {
            engine.attach(player)
            engine.attach(stretch)
            engine.connect(player, to: stretch, format: format)
            engine.connect(stretch, to: engine.mainMixerNode, format: format)
        }
        stretch.rate = speed
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .default)
        try? AVAudioSession.sharedInstance().setActive(true)
        if !engine.isRunning { try? engine.start() }
        player.scheduleBuffer(buffer, completionHandler: nil)
        player.play()
    }

    func stop() {
        task?.cancel()
        task = nil
        player.stop()
    }
}
