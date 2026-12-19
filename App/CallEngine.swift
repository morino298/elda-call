import AVFoundation
import HaasCoreML
import IrodoriTTSV5
import SwiftUI

/// Phase 1 call engine: Haas (ears) and Irodori V5 (voice) in one process.
/// While listening, each committed phrase is spoken back in Elda's voice
/// (on-device echo). The relay to Elda herself arrives in Phase 2.
@MainActor
final class CallEngine: ObservableObject {
    struct Line: Identifiable {
        let id = UUID()
        let speaker: String  // "あなた" or "エルダ"
        let text: String
    }

    @Published private(set) var status = "準備中…"
    @Published private(set) var modelReady = false
    @Published private(set) var downloading = false
    @Published private(set) var referenceReady = false
    @Published private(set) var haasReady = false
    @Published private(set) var listening = false
    @Published private(set) var speaking = false
    @Published private(set) var level: Float = 0
    @Published private(set) var lines: [Line] = []
    @Published var alertText: String?

    var ready: Bool { modelReady && referenceReady && haasReady }

    // Irodori (voice)
    private let store: IrodoriV5ModelStore
    private let library: IrodoriV5ReferenceLibrary
    private let clipDirectory: URL
    private var engine: IrodoriV5Engine?
    private var selectedReference: IrodoriV5Reference?
    private var player: AVAudioPlayer?
    private var echoChain: Task<Void, Never>?
    private var warmed = false

    // Haas (ears)
    private var asr: HaasTranscriber?
    private let microphone = LiveMicrophone()
    private var live: LiveSession?
    private var pumpTask: Task<Void, Never>?
    private var handledPhrases = 0

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let root = support.appendingPathComponent("EldaCall", isDirectory: true)
        store = IrodoriV5ModelStore(directory: root.appendingPathComponent("Downloads", isDirectory: true))
        library = IrodoriV5ReferenceLibrary(root: root.appendingPathComponent("References", isDirectory: true))
        let cache = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        clipDirectory = cache.appendingPathComponent("EldaCall", isDirectory: true)
        microphone.onLevel = { [weak self] value in
            Task { @MainActor in self?.level = value }
        }
    }

    // MARK: - Setup

    func start() async {
        makeEngineIfPossible()
        if let items = try? library.list() {
            let saved = UserDefaults.standard.string(forKey: "eldaCallReferenceID")
            selectedReference = items.first { $0.id.uuidString == saved } ?? items.first
            referenceReady = selectedReference != nil
        }
        await loadHaas()
        updateStatus()
        if ready { warmUp() }
    }

    private func updateStatus() {
        if listening {
            status = speaking ? "声を生成中…" : "聞き取り中…話しかけてください"
        } else if !modelReady {
            status = "音声モデルをダウンロードしてください"
        } else if !referenceReady {
            status = "参照音声（エルダの声）を登録してください"
        } else if !haasReady {
            status = "聞き取りモデルを読み込み中…"
        } else {
            status = "準備完了"
        }
    }

    private func makeEngineIfPossible() {
        guard engine == nil, let installed = store.installed(.int8) else { return }
        engine = IrodoriV5Engine(modelDirectory: installed.directory, referenceLibrary: library)
        modelReady = true
    }

    func downloadModel() {
        guard !downloading, !modelReady else { return }
        downloading = true
        status = "音声モデルをダウンロード中…"
        Task {
            defer {
                downloading = false
                updateStatus()
            }
            do {
                _ = try await store.install(.int8) { [weak self] progress in
                    let mb = Double(progress.receivedBytes) / 1_000_000
                    Task { @MainActor in
                        self?.status = String(format: "音声モデルをダウンロード中… %.0f MB", mb)
                    }
                }
                makeEngineIfPossible()
                if ready { warmUp() }
            } catch {
                alertText = error.localizedDescription
            }
        }
    }

    /// Registers the reference voice picked in Files (option C: the voice
    /// material is never bundled with the app or the repository).
    func importReference(_ url: URL) {
        guard let engine else {
            alertText = "先に音声モデルをダウンロードしてください"
            return
        }
        Task {
            do {
                let scoped = url.startAccessingSecurityScopedResource()
                defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                let (item, _) = try await engine.importReference(from: url)
                selectedReference = item
                referenceReady = true
                UserDefaults.standard.set(item.id.uuidString, forKey: "eldaCallReferenceID")
                updateStatus()
                if ready { warmUp() }
            } catch {
                alertText = error.localizedDescription
            }
        }
    }

    private func loadHaas() async {
        guard asr == nil else { return }
        guard let dir = Bundle.main.url(forResource: "Haas-coreml", withExtension: nil) else {
            alertText = "Haas モデルがアプリに見つかりません"
            return
        }
        do {
            let loaded = try await Task.detached(priority: .userInitiated) {
                try await HaasTranscriber.load(directory: dir, computeUnits: .cpuAndNeuralEngine)
            }.value
            try await Task.detached(priority: .userInitiated) {
                try await loaded.prepare(streaming: true)
            }.value
            asr = loaded
            haasReady = true
        } catch {
            alertText = error.localizedDescription
        }
    }

    /// Warms the TTS session with the selected reference so the first real
    /// reply does not pay the model-load cost.
    private func warmUp() {
        guard !warmed, let engine, let reference = selectedReference else { return }
        warmed = true
        let request = IrodoriV5Request(
            text: "こんにちは。", style: "", seed: 11,
            referenceURL: library.url(for: reference))
        Task { _ = try? await engine.preloadFirstSegment(request) { _ in } }
    }

    // MARK: - Listening

    func toggleListening() {
        if listening { stopListening() } else { startListening() }
    }

    private func startListening() {
        guard ready, let asr, !listening else { return }
        Task {
            let granted = await AVAudioApplication.requestRecordPermission()
            guard granted else {
                alertText = "マイクの許可が必要です"
                return
            }
            do {
                let session = AVAudioSession.sharedInstance()
                try session.setCategory(.playAndRecord, mode: .spokenAudio, options: [.defaultToSpeaker])
                try session.setActive(true)
                let live = try LiveSession(
                    transcriber: asr, method: .stream,
                    phrases: PhraseConfig(pauseSeconds: 1.4))
                self.live = live
                handledPhrases = 0
                try microphone.start(sampleRate: live.sampleRate)
                listening = true
                updateStatus()
                startPump()
            } catch {
                alertText = error.localizedDescription
            }
        }
    }

    private func stopListening() {
        pumpTask?.cancel()
        pumpTask = nil
        microphone.stop()
        listening = false
        let live = self.live
        self.live = nil
        Task { _ = try? await live?.flush() }
        updateStatus()
    }

    private func startPump() {
        pumpTask?.cancel()
        pumpTask = Task { [weak self] in
            var offset = 0
            while !Task.isCancelled {
                guard let self, let live = self.live else { return }
                if self.speaking {
                    // While Elda's voice is playing, drop the mic audio so the
                    // app does not hear and repeat itself.
                    offset = self.microphone.sampleCount
                } else {
                    let new = self.microphone.audioSince(offset)
                    if !new.isEmpty {
                        offset += new.count
                        try? live.push(new)
                    }
                    while (try? await live.step()) == true {}
                    let phrases = live.phrases
                    if phrases.count > self.handledPhrases {
                        let fresh = phrases[self.handledPhrases...]
                        self.handledPhrases = phrases.count
                        for phrase in fresh {
                            let text = phrase.text.trimmingCharacters(in: .whitespacesAndNewlines)
                            guard !text.isEmpty else { continue }
                            self.lines.append(Line(speaker: "あなた", text: text))
                            self.enqueueEcho(text)
                        }
                    }
                }
                try? await Task.sleep(for: .milliseconds(80))
            }
        }
    }

    // MARK: - Speaking (echo)

    private func enqueueEcho(_ text: String) {
        let previous = echoChain
        echoChain = Task { [weak self] in
            await previous?.value
            await self?.speak(text)
        }
    }

    private func speak(_ text: String) async {
        guard let engine, let reference = selectedReference else { return }
        speaking = true
        updateStatus()
        defer {
            speaking = false
            updateStatus()
        }
        do {
            let request = IrodoriV5Request(
                text: text, style: "", seed: 11,
                referenceURL: library.url(for: reference))
            let result = try await engine.synthesize(request)
            try FileManager.default.createDirectory(at: clipDirectory, withIntermediateDirectories: true)
            let url = clipDirectory.appendingPathComponent("echo-\(UUID().uuidString).wav")
            try result.writeWAV(to: url)
            lines.append(Line(speaker: "エルダ", text: text))
            let audio = try AVAudioPlayer(contentsOf: url)
            player = audio
            audio.play()
            while audio.isPlaying {
                try await Task.sleep(for: .milliseconds(100))
            }
        } catch {
            alertText = error.localizedDescription
        }
    }
}
