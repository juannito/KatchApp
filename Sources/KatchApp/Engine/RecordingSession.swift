import AppKit
import AVFoundation
import FluidAudio
import Foundation
import SwiftUI

@MainActor
final class RecordingSession: ObservableObject {
    enum Status: Equatable {
        case idle
        case recording
        case paused
        case finishing
        case analyzing
        /// Offline transcription of an audio file; `progress` is 0…1.
        case importing(progress: Double)
    }

    @Published var status: Status = .idle
    @Published var segments: [TranscriptSegment] = []
    @Published var speakerNames: [Int: String] = [:]
    @Published var speakerMicFraction: [Int: Double] = [:]
    @Published var elapsed: TimeInterval = 0
    @Published var micLevel: Float = 0
    @Published var sysLevel: Float = 0
    @Published var vadProbability: Float = 0
    @Published var message: String?
    @Published var sessionFolder: URL?
    @Published var micEnabled = true
    @Published var systemAudioEnabled = true
    /// Mute (space bar) silences the mic without stopping capture.
    @Published var micMuted = false { didSet { mixBus?.micMuted = micMuted } }
    /// Streaming ASR: words heard but not yet committed.
    @Published var partialText = ""
    /// Prepared questions: a draft while idle (kept between launches), checked live while recording.
    @Published var questions: [MeetingQuestion] = RecordingSession.loadQuestionDraft() {
        didSet { Self.saveQuestionDraft(questions) }
    }
    /// Only a recording carries the questions into its document; an imported file does not.
    private var sessionHasQuestions = false
    private static let questionsDefaultsKey = "questionsDraft"
    static let systemAudioDefaultsKey = "captureSystemAudio"
    private var pausedAt: Date?
    private var pausedTotal: TimeInterval = 0
    /// Set after `stop()`: the UI shows the save sheet.
    @Published var pendingSave: SessionDocument?
    /// Voice-recognition suggestions per speaker slot (live while recording, refined on stop).
    @Published var speakerSuggestions: [Int: ContactMatch] = [:]
    /// Contacts confirmed during the recording (slot -> contact id); prefilled in the save sheet.
    @Published var liveLinks: [Int: String] = [:]
    private var liveEmbeddings: [Int: [Float]] = [:]
    /// Set when a capture permission is missing; the UI offers a shortcut to System Settings.
    @Published var permissionHelp: PermissionKind?

    enum PermissionKind {
        case microphone, systemAudio

        var settingsURL: URL {
            switch self {
            case .microphone:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")!
            case .systemAudio:
                return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture")!
            }
        }
    }

    func openPermissionSettings() {
        guard let kind = permissionHelp else { return }
        NSWorkspace.shared.open(kind.settingsURL)
    }

    private var models: LoadedModels?
    private weak var store: SessionStore?
    private weak var contacts: ContactStore?
    private weak var meetingApps: MeetingAppRegistry?
    @Published private(set) var platformName: String?
    private var platformTimer: Timer?
    private let refiner = SpeakerRefiner()
    static let refineDefaultsKey = "refineSpeakersOnStop"
    var refineOnStop: Bool { UserDefaults.standard.object(forKey: Self.refineDefaultsKey) as? Bool ?? true }
    private var engine: TranscriptionEngine?
    private var mic: MicCapture?
    private var tap: SystemAudioTap?
    private var mixBus: MixBus?
    private var wav: WavWriter?
    private var chunkContinuation: AsyncStream<MixedChunk>.Continuation?
    private var feederTask: Task<Void, Never>?
    private var eventTask: Task<Void, Never>?
    private var timer: Timer?
    private var startedAt = Date()
    private var document: SessionDocument?

    var isRecording: Bool { status == .recording || status == .paused }
    var isPaused: Bool { status == .paused }
    var isImporting: Bool {
        if case .importing = status { return true }
        return false
    }
    /// The live view accepts a dropped/chosen audio file only in this state.
    var canImport: Bool { status == .idle && segments.isEmpty && models != nil }
    var speakerSlots: [Int] { Set(segments.compactMap(\.speaker)).sorted() }
    var voiceRecognitionAvailable: Bool { models?.fingerprinter != nil }

    private var modelWaiters: [CheckedContinuation<LoadedModels?, Never>] = []

    /// Wires the stores in before the models finish loading, so recording can start right away.
    func attachServices(store: SessionStore, contacts: ContactStore, meetingApps: MeetingAppRegistry) {
        self.store = store
        self.contacts = contacts
        self.meetingApps = meetingApps
    }

    func attach(models: LoadedModels, store: SessionStore, contacts: ContactStore, meetingApps: MeetingAppRegistry) {
        attachServices(store: store, contacts: contacts, meetingApps: meetingApps)
        let isNew = self.models == nil
        self.models = models
        let waiters = modelWaiters
        modelWaiters = []
        for w in waiters { w.resume(returning: models) }
        if message == Self.loadingNotice { message = nil }
        if isNew, refineOnStop {
            Task.detached(priority: .utility) { [refiner] in await refiner.preload() }
        }
    }

    /// Detaches the current models (the user is switching speech model).
    func detachModels() { models = nil }

    /// The model load failed: recordings waiting for it keep their audio but get no transcript.
    func modelsFailed() {
        let waiters = modelWaiters
        modelWaiters = []
        for w in waiters { w.resume(returning: nil) }
    }

    /// Returns the loaded models, suspending until `attach(models:)` delivers them (nil if loading failed).
    private func awaitModels() async -> LoadedModels? {
        if let models { return models }
        return await withCheckedContinuation { modelWaiters.append($0) }
    }

    private static var loadingNotice: String { L("Models are still loading: recording now, the transcript will appear when they are ready.") }

    /// Recording can begin while models are still loading; transcription catches up afterwards.
    var modelsPending: Bool { isRecording && models == nil }
    var modelsReady: Bool { models != nil }

    /// Looks for a meeting app with audio and tags the session with it (first hit wins).
    private func detectPlatform() {
        guard var doc = document, doc.platform == nil, let meetingApps else { return }
        let processes = AudioProcesses.list()
        meetingApps.noteSeen(processes)
        guard let app = meetingApps.meetingProcesses(in: processes).first(where: { $0.isRunningInput || $0.isRunningOutput })
        else { return }
        doc.platform = app.bundleID
        doc.platformName = meetingApps.name(for: app.bundleID, fallback: app.name)
        document = doc
        platformName = doc.platformName
        AppLog.write("platform: \(app.bundleID) (\(doc.platformName ?? ""))")
    }

    // MARK: - Start

    func start() async {
        guard status == .idle, let store else { return }
        guard micEnabled || systemAudioEnabled else {
            message = L("Enable at least one audio source.")
            return
        }
        systemAudioEnabled = UserDefaults.standard.object(forKey: Self.systemAudioDefaultsKey) as? Bool ?? true
        micEnabled = true
        micMuted = false
        pausedAt = nil
        pausedTotal = 0
        message = nil
        permissionHelp = nil
        pendingSave = nil
        speakerSuggestions = [:]
        liveLinks = [:]
        liveEmbeddings = [:]
        segments = []
        speakerNames = [:]
        speakerMicFraction = [:]
        elapsed = 0
        startedAt = Date()
        sessionHasQuestions = true
        uncheckQuestions()

        if micEnabled {
            let ok = await MicCapture.requestPermission()
            if !ok {
                message = L("No microphone permission. Enable it in System Settings > Privacy & Security > Microphone.")
                permissionHelp = .microphone
                AppLog.write("microphone permission denied (status: \(AVCaptureDevice.authorizationStatus(for: .audio).rawValue))")
                return
            }
        }

        let folder: URL
        do {
            folder = try store.makeSessionFolder(date: startedAt)
            sessionFolder = folder
            wav = try WavWriter(url: folder.appendingPathComponent(SessionStore.audioFile))
        } catch {
            message = L("Could not create the session folder: %@", error.localizedDescription)
            return
        }

        document = SessionDocument(
            id: UUID(), startedAt: startedAt, endedAt: nil, micEnabled: micEnabled,
            systemAudioEnabled: systemAudioEnabled, speakerNames: [:], speakerMicFraction: [:], segments: [])
        platformName = nil

        // Which processes to tap: the meeting app(s) if present (and the setting says so), else everything.
        var tapProcesses: [AudioObjectID] = []
        if let meetingApps {
            let processes = AudioProcesses.list()
            meetingApps.noteSeen(processes)
            let meeting = meetingApps.meetingProcesses(in: processes)
            if meetingApps.captureMode == .meetingApp, !meeting.isEmpty {
                tapProcesses = meeting.map(\.objectID)
                AppLog.write("tapping only: \(meeting.map(\.bundleID))")
            }
        }
        detectPlatform()

        // The engine is built by the feeder once the models are available (immediately when they
        // already are). Audio queues up in the unbounded stream meanwhile and the WAV is written
        // as it arrives, so nothing said while the models load is lost.
        let (stream, continuation) = AsyncStream<MixedChunk>.makeStream(bufferingPolicy: .unbounded)
        chunkContinuation = continuation
        if models == nil {
            AppLog.write("recording while models load; transcription will catch up")
            message = Self.loadingNotice
        }
        feederTask = Task { [weak self] in
            guard let self else { return }
            guard let models = await self.awaitModels() else {
                // No transcription possible: keep draining so the buffer does not grow; the WAV is
                // already being written from the capture callback.
                for await _ in stream {}
                return
            }
            let engine = TranscriptionEngine(models: models)
            self.engine = engine
            self.eventTask = Task { [weak self] in
                for await event in engine.events { self?.handle(event) }
            }
            await Task.detached(priority: .userInitiated) {
                for await chunk in stream { await engine.push(chunk) }
                await engine.finish()
            }.value
        }

        let bus = MixBus(micEnabled: micEnabled, sysEnabled: systemAudioEnabled)
        let output: (MixedChunk) -> Void = { [weak self] chunk in
            guard let self else { return }
            // While paused, capture keeps running but nothing is written or transcribed.
            if self.pauseFlag.isPaused {
                Task { @MainActor in self.updateLevels(chunk) }
                return
            }
            self.wav?.write(chunk.samples)
            self.chunkContinuation?.yield(chunk)
            Task { @MainActor in self.updateLevels(chunk) }
        }
        bus.output = output
        mixBus = bus

        var started = false
        if systemAudioEnabled {
            let tap = SystemAudioTap(processes: tapProcesses) { [weak self] samples in self?.mixBus?.pushSys(samples) }
            do {
                try tap.start()
                self.tap = tap
                started = true
            } catch {
                AppLog.write("system audio tap failed: \(error.localizedDescription)")
                message = error.localizedDescription
                permissionHelp = .systemAudio
                if !micEnabled {
                    cleanupCapture()
                    return
                }
                systemAudioEnabled = false
                let micOnly = MixBus(micEnabled: true, sysEnabled: false)
                micOnly.output = output
                mixBus = micOnly
            }
        }
        if micEnabled {
            let mic = MicCapture()
            do {
                try mic.start { [weak self] samples in self?.mixBus?.pushMic(samples) }
                self.mic = mic
                started = true
            } catch {
                AppLog.write("mic capture failed: \(error.localizedDescription)")
                message = error.localizedDescription
                if !started {
                    cleanupCapture()
                    return
                }
            }
        }
        guard started else { return }

        status = .recording
        AppLog.write("recording started (mic: \(micEnabled), system: \(systemAudioEnabled)) -> \(folder.path)")
        platformTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.detectPlatform() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self, self.status == .recording else { return }
                self.elapsed = Date().timeIntervalSince(self.startedAt) - self.pausedTotal
                if Int(self.elapsed) % 30 == 0 { self.autosave() }
            }
        }
    }

    // MARK: - Pause / mute

    private final class PauseFlag: @unchecked Sendable {
        private let lock = NSLock()
        private var value = false
        var isPaused: Bool {
            get { lock.lock(); defer { lock.unlock() }; return value }
            set { lock.lock(); value = newValue; lock.unlock() }
        }
    }
    private let pauseFlag = PauseFlag()

    func pause() {
        guard status == .recording else { return }
        pauseFlag.isPaused = true
        pausedAt = Date()
        status = .paused
        AppLog.write("recording paused at \(TimeFormat.clock(elapsed))")
    }

    func resume() {
        guard status == .paused else { return }
        if let p = pausedAt { pausedTotal += Date().timeIntervalSince(p) }
        pausedAt = nil
        pauseFlag.isPaused = false
        status = .recording
        AppLog.write("recording resumed")
    }

    func togglePause() {
        if status == .paused { resume() } else { pause() }
    }

    func toggleMute() {
        guard isRecording else { return }
        micMuted.toggle()
        AppLog.write(micMuted ? "mic muted" : "mic unmuted")
    }

    // MARK: - Stop

    func stop() async {
        guard status == .recording || status == .paused else { return }
        pauseFlag.isPaused = false
        status = .finishing
        timer?.invalidate()
        timer = nil
        platformTimer?.invalidate()
        platformTimer = nil
        mic?.stop()
        tap?.stop()
        chunkContinuation?.finish()
        await feederTask?.value
        await eventTask?.value
        guard let engine else {
            // Models never loaded: the audio is intact, so keep it as a session without transcript.
            await wav?.finish()
            var doc = currentDocument()
            doc.endedAt = Date()
            document = doc
            autosave()
            AppLog.write("recording stopped without models: audio kept in \(sessionFolder?.lastPathComponent ?? "?")")
            cleanupCapture()
            store?.reload()
            clearLiveState()
            status = .idle
            message = L("The speech models could not be loaded. The audio was saved without a transcript.")
            return
        }
        await finishSession(engine: engine, log: "recording stopped:")
    }

    // MARK: - Import

    /// Runs an audio file through the live pipeline (offline, faster than real time) and ends
    /// exactly like a recording: save sheet, speaker refinement and voice embeddings.
    func importAudio(url: URL) async {
        guard status == .idle, let models, let store else { return }
        let fileName = url.lastPathComponent
        message = nil
        permissionHelp = nil
        pendingSave = nil
        speakerSuggestions = [:]
        liveLinks = [:]
        liveEmbeddings = [:]
        segments = []
        speakerNames = [:]
        speakerMicFraction = [:]
        sessionHasQuestions = false
        elapsed = 0
        startedAt = Date()
        status = .importing(progress: 0)
        AppLog.write("import started: \(fileName)")

        // Decode off the main actor: a long file takes a while to resample.
        let samples: [Float]
        do {
            samples = try await Task.detached(priority: .userInitiated) {
                try AudioConverter().resampleAudioFile(url)
            }.value
        } catch {
            AppLog.write("import failed to decode \(fileName): \(error)")
            message = L("Could not read the audio file: %@", error.localizedDescription)
            status = .idle
            return
        }

        let folder: URL
        do {
            folder = try store.makeSessionFolder(date: startedAt)
            sessionFolder = folder
            wav = try WavWriter(url: folder.appendingPathComponent(SessionStore.audioFile))
        } catch {
            message = L("Could not create the session folder: %@", error.localizedDescription)
            status = .idle
            return
        }

        var doc = SessionDocument(
            id: UUID(), startedAt: startedAt, endedAt: nil, micEnabled: false,
            systemAudioEnabled: true, speakerNames: [:], speakerMicFraction: [:], segments: [])
        doc.title = url.deletingPathExtension().lastPathComponent
        document = doc
        platformName = nil

        let engine = TranscriptionEngine(models: models)
        self.engine = engine
        eventTask = Task { [weak self] in
            for await event in engine.events {
                self?.handle(event)
            }
        }

        await feed(samples, to: engine)
        await engine.finish()
        await eventTask?.value
        await finishSession(engine: engine, log: "import finished (\(fileName)):")
    }

    /// Pushes decoded 16 kHz samples through the engine one mix frame at a time, writing the audio
    /// to `wav` (when set) and updating the progress. Shared by import and re-transcription.
    private func feed(_ samples: [Float], to engine: TranscriptionEngine) async {
        let total = samples.count
        let frame = MixBus.frame
        let sampleRate = 16000
        var i = 0
        var nextProgress = 0
        while i < total {
            let end = min(total, i + frame)
            let slice = Array(samples[i..<end])
            wav?.write(slice)
            var chunk = slice
            if chunk.count < frame { chunk.append(contentsOf: [Float](repeating: 0, count: frame - chunk.count)) }
            var energy: Float = 0
            for v in chunk { energy += v * v }
            let rms = (energy / Float(frame)).squareRoot()
            await engine.push(MixedChunk(samples: chunk, micRMS: 0, sysRMS: rms))
            i = end
            if i >= nextProgress {
                nextProgress += sampleRate
                elapsed = Double(i) / Double(sampleRate)
                status = .importing(progress: total > 0 ? Double(i) / Double(total) : 1)
            }
        }
        elapsed = Double(total) / Double(sampleRate)
        status = .importing(progress: 1)
    }

    /// Transcribes the audio of an existing session again with the current speech model and
    /// replaces its transcript. The previous transcript.json / transcript.md are kept as
    /// `transcript.<backupTag>.json/.md`. Runs in a scratch folder so nothing in the session is
    /// touched until the new transcript is complete. Title, project, platform, questions and the
    /// speaker names/contacts are kept when the speaker count did not change.
    func retranscribe(folder: URL, backupTag: String) async -> Bool {
        guard status == .idle, let models, let store else { return false }
        guard let original = SessionStore.readDocument(at: folder) else {
            AppLog.write("retranscribe: no transcript in \(folder.path)")
            return false
        }
        let audioURL = folder.appendingPathComponent(SessionStore.audioFile)
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("katchapp-retranscribe-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: scratch) }
        do {
            try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
            try FileManager.default.createSymbolicLink(at: scratch.appendingPathComponent(SessionStore.audioFile), withDestinationURL: audioURL)
        } catch {
            AppLog.write("retranscribe: scratch folder failed: \(error)")
            return false
        }
        let samples: [Float]
        do {
            samples = try await Task.detached(priority: .userInitiated) { try AudioConverter().resampleAudioFile(audioURL) }.value
        } catch {
            AppLog.write("retranscribe: cannot read audio: \(error)")
            return false
        }

        message = nil
        pendingSave = nil
        speakerSuggestions = [:]
        liveLinks = [:]
        liveEmbeddings = [:]
        segments = []
        speakerNames = [:]
        speakerMicFraction = [:]
        sessionHasQuestions = false
        elapsed = 0
        startedAt = original.startedAt
        status = .importing(progress: 0)
        sessionFolder = scratch
        wav = nil
        document = SessionDocument(
            id: original.id, startedAt: original.startedAt, endedAt: nil, micEnabled: original.micEnabled,
            systemAudioEnabled: original.systemAudioEnabled, speakerNames: [:], speakerMicFraction: [:], segments: [])
        AppLog.write("retranscribe started: \(folder.lastPathComponent)")

        let engine = TranscriptionEngine(models: models)
        self.engine = engine
        eventTask = Task { [weak self] in
            for await event in engine.events { self?.handle(event) }
        }
        await feed(samples, to: engine)
        await engine.finish()
        await eventTask?.value
        await finishSession(engine: engine, log: "retranscribe finished (\(folder.lastPathComponent)):")
        guard let fresh = pendingSave else { clearLiveState(); return false }

        let oldSlots = Set(original.segments.compactMap { $0.speaker })
        let newSlots = Set(fresh.segments.compactMap { $0.speaker })
        var result = original
        result.segments = fresh.segments
        result.speakerEmbeddings = fresh.speakerEmbeddings
        result.speakerMicFraction = fresh.speakerMicFraction
        result.endedAt = original.endedAt
        if oldSlots != newSlots {
            AppLog.write("retranscribe: speakers changed \(oldSlots.sorted()) -> \(newSlots.sorted()), names and contacts dropped")
            result.speakerNames = [:]
            result.speakerContacts = [:]
        }
        do {
            for ext in ["json", "md"] {
                let src = folder.appendingPathComponent("transcript.\(ext)")
                let dst = folder.appendingPathComponent("transcript.\(backupTag).\(ext)")
                if FileManager.default.fileExists(atPath: src.path), !FileManager.default.fileExists(atPath: dst.path) {
                    try FileManager.default.copyItem(at: src, to: dst)
                }
            }
            try SessionStore.write(result, to: folder)
        } catch {
            AppLog.write("retranscribe: could not write result: \(error)")
            pendingSave = nil
            clearLiveState()
            return false
        }
        pendingSave = nil
        clearLiveState()
        store.reload()
        AppLog.write("retranscribe saved: \(folder.lastPathComponent) \(result.segments.count) segments")
        return true
    }

    /// Shared tail of `stop()` and `importAudio(url:)`: the engine has been finished and its
    /// events drained. Persists the session, refines speakers, computes embeddings and hands
    /// the document to the save sheet.
    private func finishSession(engine: TranscriptionEngine, log: String) async {
        let ranges = await engine.exclusiveSpeechRanges()
        await wav?.finish()
        cleanupCapture()

        var doc = currentDocument()
        doc.endedAt = Date()
        document = doc
        autosave()
        AppLog.write("\(log) \(segments.count) segments, \(speakerSlots.count) speakers")

        status = .analyzing
        if refineOnStop, !segments.isEmpty {
            let live = await engine.diarizationProbabilities()
            let audioURL = folder(for: sessionFolder)
            if let audio = try? AudioConverter().resampleAudioFile(audioURL) {
                do {
                    let r = try await refiner.refine(
                        audio: audio, segments: segments, liveProbs: live.probs, liveFrames: live.frames, numSpeakers: live.numSpeakers)
                    segments = r.segments
                    doc.segments = segments
                    autosave()
                } catch {
                    AppLog.write("speaker refinement failed: \(error)")
                }
            }
        }
        var embeddings = await computeEmbeddings(ranges: ranges)
        for (slot, e) in liveEmbeddings where embeddings[slot] == nil { embeddings[slot] = e }
        doc.speakerEmbeddings = embeddings
        document = doc
        var suggestions = speakerSuggestions
        if let contacts {
            for (slot, emb) in doc.speakerEmbeddings where liveLinks[slot] == nil {
                if let m = contacts.bestMatch(for: emb) { suggestions[slot] = m }
            }
        }
        speakerSuggestions = suggestions
        status = .idle
        pendingSave = doc
    }

    private func folder(for sessionFolder: URL?) -> URL {
        (sessionFolder ?? URL(fileURLWithPath: "/dev/null")).appendingPathComponent(SessionStore.audioFile)
    }

    private func computeEmbeddings(ranges: [Int: [TimeRange]]) async -> [Int: [Float]] {
        guard let fp = models?.fingerprinter, let folder = sessionFolder else { return [:] }
        let audioURL = folder.appendingPathComponent(SessionStore.audioFile)
        guard let audio = try? AudioConverter().resampleAudioFile(audioURL) else { return [:] }
        var out: [Int: [Float]] = [:]
        for slot in speakerSlots {
            guard let r = ranges[slot], !r.isEmpty else { continue }
            do {
                if let e = try await fp.embed(sessionAudio: audio, ranges: r) { out[slot] = e }
            } catch {
                AppLog.write("embedding failed for speaker \(slot): \(error)")
            }
        }
        AppLog.write("voice embeddings: \(out.count)/\(speakerSlots.count) speakers")
        return out
    }

    /// User confirmed the save sheet.
    func confirmSave(title: String, project: String?, links: [Int: String]) {
        guard var doc = pendingSave, var folder = sessionFolder, let store else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        doc.title = trimmed.isEmpty ? nil : trimmed
        doc.segments = segments
        doc.speakerNames = speakerNames
        doc.speakerMicFraction = speakerMicFraction
        doc.speakerContacts = links
        doc.project = project
        for (slot, cid) in links {
            if let e = doc.speakerEmbeddings[slot] { contacts?.enroll(cid, embedding: e) }
        }
        if let moved = store.move(sessionFolder: folder, toProject: project) {
            folder = moved
            sessionFolder = moved
        }
        document = doc
        store.save(doc, to: folder)
        if let project { UserDefaults.standard.set(project, forKey: "lastProject") } else {
            UserDefaults.standard.removeObject(forKey: "lastProject")
        }
        AppLog.write("session saved: \(folder.lastPathComponent) title=\(doc.displayTitle) project=\(project ?? "-") links=\(links.count)")
        pendingSave = nil
        // The questions now live in the saved session; the next meeting starts with a clean list.
        if !doc.questions.isEmpty { questions = [] }
        clearLiveState()
    }

    /// Creates a contact for a speaker slot, seeded with its voice embedding.
    func createContact(named name: String, forSlot slot: Int) -> String? {
        guard let contacts else { return nil }
        let c = contacts.create(name: name, embedding: pendingSave?.speakerEmbeddings[slot])
        return c.id
    }

    /// User discarded the recording: the folder (audio + transcript) goes to the Trash.
    func discard() {
        if let folder = sessionFolder {
            try? FileManager.default.trashItem(at: folder, resultingItemURL: nil)
            AppLog.write("session discarded: \(folder.lastPathComponent)")
        }
        store?.reload()
        pendingSave = nil
        uncheckQuestions()
        clearLiveState()
    }

    /// Back to an empty "New meeting" view (after save or discard).
    private func clearLiveState() {
        speakerSuggestions = [:]
        liveLinks = [:]
        liveEmbeddings = [:]
        sessionFolder = nil
        document = nil
        segments = []
        speakerNames = [:]
        speakerMicFraction = [:]
        platformName = nil
        partialText = ""
        elapsed = 0
        message = nil
    }

    private func cleanupCapture() {
        mic = nil
        tap = nil
        mixBus = nil
        chunkContinuation = nil
        feederTask = nil
        eventTask = nil
        wav = nil
        engine = nil
    }

    // MARK: - Events

    private func handle(_ event: TranscriptionEngine.Event) {
        switch event {
        case .transcribed(let seg):
            segments.append(seg)
        case .attributed(let id, let replacement):
            if let idx = segments.firstIndex(where: { $0.id == id }) {
                segments.replaceSubrange(idx...idx, with: replacement)
            } else {
                segments.append(contentsOf: replacement)
            }
        case .partial(let text):
            partialText = text
        case .speakerMicFraction(let fractions):
            for (k, v) in fractions { speakerMicFraction[k] = v }
        case .speakerEmbedding(let slot, let embedding):
            liveEmbeddings[slot] = embedding
            guard liveLinks[slot] == nil, let contacts else { return }
            if let m = contacts.bestMatch(for: embedding), !liveLinks.values.contains(m.contactID) {
                speakerSuggestions[slot] = m
            } else {
                speakerSuggestions[slot] = nil
            }
        case .vad(let p):
            vadProbability = p
        case .warning(let text):
            AppLog.write("warning: \(text)")
            message = text
        }
    }

    private func updateLevels(_ chunk: MixedChunk) {
        micLevel = max(chunk.micRMS * 6, micLevel * 0.7)
        sysLevel = max(chunk.sysRMS * 6, sysLevel * 0.7)
    }

    // MARK: - Speakers

    func rename(speaker slot: Int, to name: String) {
        speakerNames[slot] = name
        if pendingSave == nil { autosave() }
    }

    func displayName(for slot: Int?) -> String {
        if let slot, let cid = liveLinks[slot], let c = contacts?.contact(cid) { return c.name }
        return SpeakerLabel.name(for: slot, names: speakerNames)
    }

    /// Accept a live suggestion (or any contact) for a speaker while recording.
    func linkLive(slot: Int, to contactID: String?) {
        if let contactID {
            liveLinks[slot] = contactID
            speakerSuggestions[slot] = nil
        } else {
            liveLinks[slot] = nil
        }
    }

    /// Names with live contact links applied (for the live transcript).
    var liveNames: [Int: String] {
        var names = speakerNames
        for (slot, cid) in liveLinks {
            if let c = contacts?.contact(cid) { names[slot] = c.name }
        }
        return names
    }

    // MARK: - Persistence

    private func currentDocument() -> SessionDocument {
        var doc = document ?? SessionDocument(
            id: UUID(), startedAt: startedAt, endedAt: nil, micEnabled: micEnabled,
            systemAudioEnabled: systemAudioEnabled, speakerNames: [:], speakerMicFraction: [:], segments: [])
        doc.segments = segments
        doc.speakerNames = speakerNames
        doc.speakerMicFraction = speakerMicFraction
        doc.questions = sessionHasQuestions ? questions : []
        return doc
    }

    // MARK: - Questions

    private static func loadQuestionDraft() -> [MeetingQuestion] {
        UserDefaults.standard.data(forKey: questionsDefaultsKey)
            .flatMap { try? JSONDecoder().decode([MeetingQuestion].self, from: $0) } ?? []
    }

    private static func saveQuestionDraft(_ questions: [MeetingQuestion]) {
        if let data = try? JSONEncoder().encode(questions) {
            UserDefaults.standard.set(data, forKey: questionsDefaultsKey)
        }
    }

    var canCheckQuestions: Bool { status == .recording || status == .paused }

    func addQuestions(from text: String) {
        questions.append(contentsOf: MeetingQuestion.parse(text).map { MeetingQuestion(text: $0) })
    }

    func removeQuestion(_ id: UUID) {
        questions.removeAll { $0.id == id }
    }

    /// Marks or unmarks a question; the mark keeps the recording time, the same clock as the transcript.
    func toggleQuestion(_ id: UUID) {
        guard canCheckQuestions, let i = questions.firstIndex(where: { $0.id == id }) else { return }
        questions[i].checkedAt = questions[i].checkedAt == nil ? elapsed : nil
    }

    private func uncheckQuestions() {
        for i in questions.indices { questions[i].checkedAt = nil }
    }

    /// Writes the current state to disk (crash safety); does not touch the history list.
    private func autosave() {
        guard document != nil, let folder = sessionFolder else { return }
        let doc = currentDocument()
        document = doc
        do {
            try SessionStore.write(doc, to: folder)
        } catch {
            message = L("Could not save: %@", error.localizedDescription)
        }
    }

    func revealSessionFolder() {
        let url = sessionFolder ?? store?.rootURL ?? SessionStore.defaultRoot()
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func copyTranscript() {
        let doc = currentDocument()
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(doc.markdown(), forType: .string)
    }
}
