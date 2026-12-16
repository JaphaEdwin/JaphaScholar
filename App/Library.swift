import SwiftUI
import AVFoundation
import Speech
import Translation
import UniformTypeIdentifiers

struct Segment: Codable, Identifiable {
    var id = UUID()
    var start: Double
    var end: Double
    var french: String
    var english: String = ""
}
struct Lecture: Identifiable, Codable {
    var id = UUID()
    var title: String
    var subject: String
    var date = Date()
    var audio: String? = nil
    var segments: [Segment] = []
    var transcriptComplete = false
    var translationComplete = false
    var notes = ""
    var reviewed: Set<UUID> = []
}
enum ScholarError: LocalizedError {
    case unavailable(String), timeout
    var errorDescription: String? {
        switch self { case .unavailable(let s): return s; case .timeout: return "Speech recognition timed out. Your audio and completed segments are safe." }
    }
}
final class SpeechResult: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<String, Error>?
    init(_ c: CheckedContinuation<String, Error>) { continuation = c }
    func finish(_ value: Result<String, Error>) {
        lock.lock(); let c = continuation; continuation = nil; lock.unlock()
        c?.resume(with: value)
    }
}
@MainActor final class Library: NSObject, ObservableObject, AVAudioRecorderDelegate {
    @Published private(set) var items: [Lecture] = []
    @Published var message = ""
    @Published var busy = false
    @Published var progress = ""
    @Published var activeID: UUID?
    @Published var elapsed: TimeInterval = 0
    @Published var playingID: UUID?
    @Published var level: Float = 0
    @Published var storageHealthy = true
    private var recorder: AVAudioRecorder?
    private var player: AVAudioPlayer?
    private var timer: Timer?
    private var speechTask: SFSpeechRecognitionTask?
    private var cancelRequested = false
    private var observers: [NSObjectProtocol] = []
    private let fm = FileManager.default
    private var folder: URL { fm.urls(for: .documentDirectory, in: .userDomainMask)[0] }
    private var index: URL { folder.appendingPathComponent("lectures.json") }
    private var backup: URL { folder.appendingPathComponent("lectures-backup.json") }
    override init() {
        super.init()
        load()
        let nc = NotificationCenter.default
        observers.append(nc.addObserver(forName: AVAudioSession.interruptionNotification, object: nil, queue: .main) { [weak self] note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.began.rawValue {
                Task { @MainActor in
                    guard let self, self.activeID != nil else { return }
                    self.stop(); self.message = "Recording interrupted. The captured audio was retained. Start a new lecture segment to continue."
                }
            }
        })
        observers.append(nc.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.activeID != nil else { return }
                self.stop(); self.message = "Audio services reset. Check the saved recording before continuing."
            }
        })
    }
    private func load() {
        let exists = fm.fileExists(atPath: index.path)
        if let data = try? Data(contentsOf: index), let decoded = try? JSONDecoder().decode([Lecture].self, from: data) { items = decoded }
        else if let data = try? Data(contentsOf: backup), let decoded = try? JSONDecoder().decode([Lecture].self, from: data) { items = decoded; message = "Recovered the previous library backup." }
        else if exists || fm.fileExists(atPath: backup.path) { storageHealthy = false; message = "Library index cannot be read. Writes disabled to protect your files. Export recordings from Files." }
        let known = Set(items.compactMap(\.audio))
        let files = (try? fm.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        for file in files where ["m4a","wav","mp3","caf","aac","aiff","mp4","flac"].contains(file.pathExtension.lowercased()) && !known.contains(file.lastPathComponent) {
            items.append(Lecture(title: "Recovered recording", subject: "Recovery", audio: file.lastPathComponent))
        }
        if storageHealthy { _ = persist() }
    }
    @discardableResult private func persist() -> Bool {
        guard storageHealthy else { return false }
        do {
            let data = try JSONEncoder().encode(items)
            if let old = try? Data(contentsOf: index), (try? JSONDecoder().decode([Lecture].self, from: old)) != nil { try old.write(to: backup, options: .atomic) }
            try data.write(to: index, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            return true
        } catch { message = "Could not save library: " + error.localizedDescription; return false }
    }
    func item(_ id: UUID) -> Lecture? { items.first { $0.id == id } }
    func edit(_ id: UUID, _ change: (inout Lecture) -> Void) {
        guard storageHealthy, let i = items.firstIndex(where: { $0.id == id }) else { return }
        change(&items[i]); _ = persist()
    }
    func add(title: String, subject: String) -> UUID? {
        guard storageHealthy else { return nil }
        let x = Lecture(title: title.isEmpty ? "Untitled lecture" : title, subject: subject)
        items.insert(x, at: 0)
        guard persist() else { items.removeAll { $0.id == x.id }; return nil }
        return x.id
    }
    func audioURL(_ id: UUID) -> URL? {
        guard let name = item(id)?.audio else { return nil }
        return folder.appendingPathComponent(name)
    }
    func start(_ id: UUID) async {
        guard storageHealthy, activeID == nil, !busy, item(id)?.audio == nil else { return }
        guard await AVAudioApplication.requestRecordPermission() else { message = "Allow microphone access in Settings."; return }
        guard activeID == nil, !busy, item(id)?.audio == nil else { return }
        do {
            let capacity = try folder.resourceValues(forKeys: [.volumeAvailableCapacityForImportantUsageKey]).volumeAvailableCapacityForImportantUsage
            if let capacity, capacity < 100_000_000 { throw ScholarError.unavailable("Free at least 100 MB before recording.") }
            player?.stop(); playingID = nil
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.record, mode: .default); try session.setActive(true)
            // PCM WAV is larger, but a well-supported source for later segment extraction.
            let name = id.uuidString + ".wav"
            let url = folder.appendingPathComponent(name)
            guard !fm.fileExists(atPath: url.path) else { throw ScholarError.unavailable("An existing recording is present; create a new lecture.") }
            let r = try AVAudioRecorder(url: url, settings: [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000, AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false])
            r.delegate = self; r.isMeteringEnabled = true
            guard r.prepareToRecord() else { throw ScholarError.unavailable("Unable to prepare recorder.") }
            try? fm.setAttributes([.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication], ofItemAtPath: url.path)
            edit(id) { $0.audio = name }
            guard r.record() else { throw ScholarError.unavailable("Recording could not start. Inspect saved file or create a new lecture.") }
            recorder = r; activeID = id; elapsed = 0
            timer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in
                    guard let self, let r = self.recorder else { return }
                    guard r.isRecording else { self.stop(); self.message = "Recording stopped unexpectedly. Check saved audio."; return }
                    r.updateMeters(); self.elapsed = r.currentTime
                    self.level = max(0, min(1, (r.averagePower(forChannel: 0) + 60) / 60))
                }
            }
        } catch { try? AVAudioSession.sharedInstance().setActive(false); message = error.localizedDescription }
    }
    func stop() {
        timer?.invalidate(); timer = nil
        recorder?.stop(); recorder = nil; activeID = nil; level = 0
        try? AVAudioSession.sharedInstance().setActive(false)
        _ = persist()
    }
    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: Error?) {
        let text = error?.localizedDescription ?? "Unknown audio error"
        Task { @MainActor [weak self] in self?.stop(); self?.message = "Recording error. Check retained audio: " + text }
    }
    func importAudio(_ url: URL, id: UUID) {
        guard storageHealthy, !busy, activeID == nil, item(id)?.audio == nil else { return }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let name = id.uuidString + "." + (url.pathExtension.isEmpty ? "m4a" : url.pathExtension.lowercased())
            let dest = folder.appendingPathComponent(name)
            try fm.copyItem(at: url, to: dest)
            edit(id) { $0.audio = name }
        } catch { message = "Import failed: " + error.localizedDescription }
    }
    func play(_ id: UUID, at seconds: Double = 0) {
        guard activeID == nil, let url = audioURL(id) else { return }
        do {
            player?.stop(); try AVAudioSession.sharedInstance().setCategory(.playback)
            try AVAudioSession.sharedInstance().setActive(true)
            let p = try AVAudioPlayer(contentsOf: url); p.currentTime = min(seconds,p.duration); p.play()
            player = p; playingID = id
        } catch { message = "Playback failed: " + error.localizedDescription }
    }
    func pause() { player?.pause(); playingID = nil }
    func cancel() { cancelRequested = true; speechTask?.cancel() }
    private func checkCancel() throws { if cancelRequested || Task.isCancelled { throw CancellationError() } }
    // Export independent 45-second files. Keep original immutable.
    private func segmentFile(_ asset: AVURLAsset, start: Double, length: Double) async throws -> URL {
        let url = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".m4a")
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else { throw ScholarError.unavailable("Audio cannot be segmented.") }
        exporter.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600), duration: CMTime(seconds: length, preferredTimescale: 600))
        do { try await exporter.export(to: url, as: .m4a); return url }
        catch { try? fm.removeItem(at: url); throw error }
    }
    private func recognize(_ url: URL, with recognizer: SFSpeechRecognizer) async throws -> String {
        defer { speechTask = nil }
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true; request.shouldReportPartialResults = false
        return try await withCheckedThrowingContinuation { c in
            let once = SpeechResult(c)
            let task = recognizer.recognitionTask(with: request) { result, error in
                if let error { once.finish(.failure(error)) }
                else if let result, result.isFinal { once.finish(.success(result.bestTranscription.formattedString)) }
            }
            speechTask = task
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(90))
                once.finish(.failure(ScholarError.timeout)); task.cancel()
            }
        }
    }
    func transcribe(_ id: UUID) async {
        guard storageHealthy, !busy, activeID == nil, let url = audioURL(id), let lecture = item(id) else { return }
        busy = true; cancelRequested = false
        defer { busy = false; progress = ""; speechTask = nil }
        do {
            let authorization = await withCheckedContinuation { (c: CheckedContinuation<SFSpeechRecognizerAuthorizationStatus,Never>) in SFSpeechRecognizer.requestAuthorization { c.resume(returning: $0) } }
            guard authorization == .authorized else { throw ScholarError.unavailable("Enable speech recognition in Settings.") }
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "fr-FR")), recognizer.supportsOnDeviceRecognition else { throw ScholarError.unavailable("Offline French speech recognition unavailable on this device. Original audio is safe.") }
            let asset = AVURLAsset(url: url)
            let duration = try await asset.load(.duration).seconds
            guard duration.isFinite, duration > 0 else { throw ScholarError.unavailable("Recording has no readable duration.") }
            var offset = lecture.segments.last?.end ?? 0
            while offset < duration - 0.01 {
                try checkCancel()
                let length = min(45, duration - offset)
                progress = "Transcribing " + String(Int(offset / 60)) + " / " + String(Int(ceil(duration / 60))) + " min"
                let chunk = try await segmentFile(asset, start: offset, length: length)
                defer { try? fm.removeItem(at: chunk) }
                try checkCancel()
                let text = try await recognize(chunk, with: recognizer)
                try checkCancel()
                edit(id) { $0.segments.append(Segment(start: offset, end: offset + length, french: text)); $0.translationComplete = false }
                offset += length
            }
            edit(id) { $0.transcriptComplete = true }
        } catch is CancellationError { message = "Processing paused. Completed segments are saved." }
        catch { message = "Transcription stopped. Audio and completed segments retained. " + error.localizedDescription }
    }
    func translate(_ id: UUID) async {
        guard storageHealthy, !busy, activeID == nil, let lecture = item(id), !lecture.segments.isEmpty else { return }
        busy = true; cancelRequested = false
        defer { busy = false; progress = "" }
        do {
            let engine = TranslationSession(installedSource: Locale.Language(identifier: "fr"), target: Locale.Language(identifier: "en"))
            for (i, segment) in lecture.segments.enumerated() where segment.english.isEmpty && !segment.french.isEmpty {
                try checkCancel(); progress = "Translating " + String(i+1) + " / " + String(lecture.segments.count)
                let output = try await engine.translate(segment.french)
                try checkCancel()
                edit(id) { x in if let j = x.segments.firstIndex(where: { $0.id == segment.id }) { x.segments[j].english = output.targetText } }
            }
            edit(id) { $0.translationComplete = $0.segments.allSatisfy { $0.french.isEmpty || !$0.english.isEmpty } }
        } catch is CancellationError { message = "Translation paused. Completed segments are saved." }
        catch { message = "Offline translation stopped. Download French and English in Apple Translate. Completed segments retained. " + error.localizedDescription }
    }
    func exportText(_ id: UUID) -> String {
        guard let x = item(id) else { return "" }
        return x.title + "\n" + x.subject + "\n\n" + x.segments.map { s in
            "[\(Int(s.start/60))m \(Int(s.start)%60)s]\nFR: \(s.french)\nEN: \(s.english)"
        }.joined(separator: "\n\n") + "\n\nPERSONAL NOTES\n" + x.notes
    }
}
