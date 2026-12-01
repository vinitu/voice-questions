import AVFoundation
import CoreMedia
import Speech
import SwiftUI
import VoiceQuestionsCore

/// Throwaway field-debug log for the speech chain (step-3 tuning); writes to
/// /tmp so nothing user-related is stored in the checkout.
package let speechDebugLog = SpeechDebugLog()

package final class SpeechDebugLog: @unchecked Sendable {
    private let lock = NSLock()
    package func line(_ text: String) {
        lock.lock()
        defer { lock.unlock() }
        let stamped = "[\(Date().formatted(.dateTime.hour().minute().second()))] \(text)\n"
        let url = URL(fileURLWithPath: "/tmp/vq-speech-debug.log")
        if !FileManager.default.fileExists(atPath: url.path) {
            FileManager.default.createFile(atPath: url.path, contents: nil)
        }
        if let handle = FileHandle(forWritingAtPath: url.path) {
            handle.seekToEndOfFile()
            handle.write(Data(stamped.utf8))
            handle.closeFile()
        }
    }
}

// Speech capture for the interview: device selection, input meter, elapsed
// time, per-question local audio for playback, and transcription through
// DictationTranscriber (primary) with an SFSpeechRecognizer on-device fallback
// transcribing the same recorded file. Every capture is bound to a question id
// and a recording id; see the view model for the late-result rule.

struct SpeechDevice: Identifiable, Equatable {
    let uid: String
    let name: String
    let isDefault: Bool
    var id: String { uid }
}

package enum SpeechPhase: Equatable {
    case idle
    case starting
    case recording(elapsed: Int)
    case transcribing
    case done(engine: String)
    case failed(reason: String)

    package var isBusy: Bool {
        if case .starting = self { return true }
        if case .recording = self { return true }
        if case .transcribing = self { return true }
        return false
    }

    package var isRecording: Bool {
        if case .recording = self { return true }
        return false
    }
}

/// Latches a Space press that arrives while microphone startup is awaiting
/// permission or preparing the speech pipeline.
package struct StartupStopQueue {
    private var pending = false

    package mutating func enqueue() { pending = true }

    package mutating func consume() -> Bool {
        defer { pending = false }
        return pending
    }

    package mutating func clear() { pending = false }
}

package enum CaptureFailureRoute: Equatable {
    case finishLiveRun
    case failStartup
    case ignore
}

package func captureFailureRoute(
    phase: SpeechPhase, hasActiveRun: Bool
) -> CaptureFailureRoute {
    if phase.isRecording && hasActiveRun { return .finishLiveRun }
    if case .starting = phase, !hasActiveRun { return .failStartup }
    return .ignore
}

enum SpeechFailure: Error {
    case permissionDenied
    case deviceUnavailable
    case unsupportedFormat
    case silent
    case engineError(String)

    var message: String {
        switch self {
        case .permissionDenied:
            return "Доступ к микрофону не выдан. Нажмите на поле ответа, чтобы ввести текст."
        case .deviceUnavailable:
            return "Микрофон недоступен. Нажмите на поле ответа, чтобы ввести текст."
        case .unsupportedFormat:
            return "Микрофон не поддерживает запись. Нажмите на поле ответа, чтобы ввести текст."
        case .silent:
            return "Речь не распознана (тишина или шум). Нажмите Space, чтобы записать заново, или на поле ответа, чтобы ввести текст."
        case .engineError(let detail):
            return "Распознавание не удалось: \(detail). Повторите запись пробелом или нажмите на поле ответа, чтобы ввести текст."
        }
    }
}

struct CaptureToken: Equatable {
    let questionID: String
    let recordingID: Int
}

final class PCMFormatError: Error, CustomStringConvertible {
    let formatID: FourCharCode
    var description: String { "audio format id \(formatID)" }
    init(formatID: FourCharCode) { self.formatID = formatID }
}

// MARK: - capture session

/// Wraps AVCaptureSession for one microphone and forwards PCM buffers. PCM
/// sources only; non-PCM sources surface `.unsupportedFormat`.
/// ONE capture session per controller, reused across questions: creating a
/// fresh AVCaptureSession for the same device made every recording after the
/// first deliver silence. configure() rebinds a changed device; run()/stop()
/// just start and stop the flow of buffers.
final class MicCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private var deviceInput: AVCaptureDeviceInput?
    private var audioOutput: AVCaptureAudioDataOutput?
    private var outputConfigured = false
    private let delegateQueue = DispatchQueue(label: "voicequestions.capture")
    var onBuffer: (@Sendable (AVAudioPCMBuffer, AVAudioFormat) -> Void)?
    var onError: (@Sendable (Error) -> Void)?
    private let queue = DispatchQueue(label: "voicequestions.capture")

    func configure(device: AVCaptureDevice) throws {
        speechDebugLog.line("capture configure device=\(device.localizedName)")
        if let current = deviceInput, current.device.uniqueID == device.uniqueID,
           outputConfigured, audioOutput != nil {
            return // already bound to this device with a live output
        }
        session.beginConfiguration()
        defer {
            session.commitConfiguration()
            speechDebugLog.line("capture configured: inputs=\(session.inputs.count) outputs=\(session.outputs.count)")
        }
        session.sessionPreset = .high
        let input: AVCaptureDeviceInput
        do {
            input = try AVCaptureDeviceInput(device: device)
        } catch {
            throw SpeechFailure.deviceUnavailable
        }
        if let current = deviceInput {
            session.removeInput(current)
        }
        deviceInput = input
        guard session.canAddInput(input) else { throw SpeechFailure.deviceUnavailable }
        session.addInput(input)

        // THE output: without it buffers never flow. Added exactly once and
        // kept across rebinds.
        if audioOutput == nil || !outputConfigured {
            let output = AVCaptureAudioDataOutput()
            guard session.canAddOutput(output) else { throw SpeechFailure.deviceUnavailable }
            output.setSampleBufferDelegate(self, queue: delegateQueue)
            session.addOutput(output)
            if let existing = audioOutput { session.removeOutput(existing) }
            audioOutput = output
            outputConfigured = true
        }
    }

    func run() throws {
        guard deviceInput != nil, outputConfigured else {
            throw SpeechFailure.deviceUnavailable
        }
        guard !session.isRunning else { return }
        session.startRunning()
        speechDebugLog.line("capture session running")
    }

    func stop() {
        if session.isRunning { session.stopRunning() }
    }

    func captureOutput(
        _ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard let description = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description)
        else { return }
        guard asbd.pointee.mFormatID == kAudioFormatLinearPCM else {
            onError?(PCMFormatError(formatID: asbd.pointee.mFormatID))
            return
        }
        guard let format = AVAudioFormat(streamDescription: asbd) else { return }
        let frameCount = AVAudioFrameCount(CMSampleBufferGetNumSamples(sampleBuffer))
        guard frameCount > 0,
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount)
        else { return }
        buffer.frameLength = frameCount
        guard CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sampleBuffer, at: 0, frameCount: Int32(frameCount),
            into: buffer.mutableAudioBufferList) == noErr
        else { return }
        onBuffer?(buffer, format)
    }
}

// MARK: - dictation pipeline

/// Analyzer + DictationTranscriber(longDictation) fed converted buffers, as
/// validated in the prototype (see docs/prototype-evidence.md). All mutable
/// state is set up before the capture starts; afterwards the pipeline only
/// receives buffers and is finished once.
final class DictationPipeline: @unchecked Sendable {
    private let module: DictationTranscriber
    private let analyzer: SpeechAnalyzer
    private let inputSource: AsyncStream<AnalyzerInput>.Continuation
    private var resultsTask: Task<ResultSummary, Error>?
    /// Latest non-final transcript (empty for presets that report none).
    private let volatileBox = VolatileBox()

    struct ResultSummary: Sendable {
        var text = ""
        var finalCount = 0
        var lastFinalArrival: Date?
    }

    let bestFormat: AVAudioFormat

    init(locale: Locale) async throws {
        module = DictationTranscriber(locale: locale, preset: .longDictation)
        analyzer = SpeechAnalyzer(modules: [module])
        guard let best = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module]) else {
            throw SpeechFailure.engineError("no best-available format")
        }
        bestFormat = best
        try await analyzer.prepareToAnalyze(in: best, withProgressReadyHandler: nil)
        let (stream, source) = AsyncStream<AnalyzerInput>.makeStream(
            of: AnalyzerInput.self, bufferingPolicy: .unbounded)
        inputSource = source
        try await analyzer.start(inputSequence: stream)
        speechDebugLog.line("pipeline ready, format \(best.description)")
        let module = self.module
        let volatileBox = self.volatileBox
        resultsTask = Task { () -> ResultSummary in
            var summary = ResultSummary()
            for try await result in module.results {
                if result.isFinal {
                    summary.text += " \(result.text)"
                    summary.finalCount += 1
                    summary.lastFinalArrival = Date()
                } else {
                    volatileBox.text = "\(result.text)"
                }
            }
            return summary
        }
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        inputSource.yield(AnalyzerInput(buffer: buffer))
    }

    /// The newest partial text, cleaned; empty when the preset reports none.
    func currentVolatile() -> String {
        volatileBox.text
    }

    /// Finalizes and waits for the last final result. `timeout` guards against
    /// a wedged model.
    func finish(timeoutSeconds: Double = 15) async -> ResultSummary {
        inputSource.finish()
        do {
            try await analyzer.finalizeAndFinishThroughEndOfInput()
        } catch {
            speechDebugLog.line("finalize failed: \(error)")
            return ResultSummary()
        }
        guard let resultsTask else { return ResultSummary() }
        let summary = await withTimeoutOrDefault(
            seconds: timeoutSeconds, default: ResultSummary()) {
            (try? await resultsTask.value) ?? ResultSummary()
        }
        speechDebugLog.line("dictation finish: finals=\(summary.finalCount) len=\(summary.text.count)")
        return summary
    }
}

/// Thread-safe box for the newest partial transcript.
final class VolatileBox: @unchecked Sendable {
    private let lock = NSLock()
    private var storage = ""
    var text: String {
        get { lock.lock(); defer { lock.unlock() }; return storage }
        set { lock.lock(); storage = newValue; lock.unlock() }
    }
}

/// SFSpeechRecognizer on-device transcription of the saved audio file; the
/// fallback when the dictation pipeline yields nothing.
private enum FileFallback {
    static func transcribe(fileURL: URL, timeoutSeconds: Double = 60) async -> String? {
        speechDebugLog.line("fallback file: \(fileURL.lastPathComponent)")
        // No requestAuthorization here on purpose: on-device recognition does
        // not need it (the prototype measured 10/10 without it), and the TCC
        // prompt path aborts the process when the launcher was a terminal.
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")),
              recognizer.isAvailable
        else {
            speechDebugLog.line("fallback: recognizer unavailable")
            return nil
        }
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = true

        let outcome = await withTimeoutOrDefault(
            seconds: timeoutSeconds, default: nil
        ) { @MainActor in
            await withCheckedContinuation { (continuation: CheckedContinuation<String?, Never>) in
                _ = recognizer.recognitionTask(with: request) { result, error in
                    if let result, result.isFinal {
                        let text = result.bestTranscription.formattedString
                        speechDebugLog.line("fallback final len=\(text.count)")
                        continuation.resume(returning: text)
                    } else if let error {
                        speechDebugLog.line("fallback error: \(error) domain=\(String(describing: (error as NSError?)?.domain))")
                        continuation.resume(returning: nil)
                    } else if result == nil {
                        speechDebugLog.line("fallback nil result, no error")
                        continuation.resume(returning: nil)
                    }
                }
            }
        }
        return outcome as String?? ?? nil
    }
}

/// Races an async operation against a timeout; falls back to `default`.
private func withTimeoutOrDefault<T: Sendable>(
    seconds: Double, default defaultValue: T, _ operation: @escaping @Sendable () async -> T
) async -> T {
    await withTaskGroup(of: T.self) { group in
        group.addTask { await operation() }
        group.addTask {
            do { try await Task.sleep(for: .seconds(seconds)) } catch {}
            return defaultValue
        }
        let first = await group.next() ?? defaultValue
        group.cancelAll()
        return first
    }
}


// MARK: - recording run

/// One recording lifecycle, off the main actor: capture -> meter -> file ->
/// pipeline. Created per question recording; a newer token always wins over a
/// late finish.
final class RecordingRun: @unchecked Sendable {
    struct Outcome: Sendable {
        let token: CaptureToken
        let text: String
        let engine: String
        let audioURL: URL
    }

    let token: CaptureToken
    private(set) var active = false
    private var pipeline: DictationPipeline?
    private var analyzerFormat: AVAudioFormat?
    private var converter: AVAudioConverter?
    private var audioFile: AVAudioFile?
    private(set) var audioURL: URL
    private var fileOpened = false
    var onLevel: (@Sendable (Double) -> Void)?

    init(token: CaptureToken, audioURL: URL) {
        self.token = token
        self.audioURL = audioURL
    }

    /// The run goes live: buffers from the SHARED capture start flowing here.
    func start(pipeline: DictationPipeline?) {
        if let pipeline {
            self.pipeline = pipeline
            analyzerFormat = pipeline.bestFormat
        }
        active = true
    }

    /// Stops the flow of buffers into this run without finishing it.
    func stop() {
        active = false
    }

    /// Live partial transcript from the dictation pipeline, if any.
    func currentVolatile() -> String {
        pipeline?.currentVolatile() ?? ""
    }

    /// Returns the recognized text through the dictation pipeline, or through
    /// the file fallback, or an empty string when nothing was recognized.
    func finish() async -> (text: String, engine: String) {
        active = false
        speechDebugLog.line("run finish for \(token.questionID)")
        var text = ""
        var engine = "DictationTranscriber"
        if let pipeline {
            let summary = await pipeline.finish(timeoutSeconds: 15)
            text = summary.text
        } else {
            speechDebugLog.line("pipeline was nil at finish")
        }
        if TranscriptCleaner.clean(text).isEmpty, FileManager.default.fileExists(atPath: audioURL.path) {
            if let fallback = await FileFallback.transcribe(fileURL: audioURL) {
                text = fallback
                engine = "SFSpeechRecognizer"
            } else {
                speechDebugLog.line("fallback returned nothing")
            }
        }
        if text.isEmpty {
            speechDebugLog.line("finish produced NO text for \(token.questionID)")
        }
        return (text, engine)
    }

    func handle(buffer: AVAudioPCMBuffer, format: AVAudioFormat) {
        let level = SpeechMeter.rms(of: buffer)
        let clamped = min(max(level * 4, 0), 1)
        onLevel?(clamped)

        if !fileOpened {
            fileOpened = true
            audioFile = try? AVAudioFile(
                forWriting: audioURL, settings: format.settings,
                commonFormat: format.commonFormat, interleaved: format.isInterleaved)
            speechDebugLog.line("audio file open: \(audioURL.lastPathComponent)")
        }
        try? audioFile?.write(from: buffer)

        guard let pipeline, let analyzerFormat else { return }
        if converter == nil, format != analyzerFormat {
            converter = AVAudioConverter(from: format, to: analyzerFormat)
        }
        if let converter {
            for piece in AudioConverters.convert(
                buffer: buffer, format: format, to: analyzerFormat, using: converter) {
                pipeline.feed(piece)
            }
        } else if format == analyzerFormat {
            pipeline.feed(buffer)
        }
    }
}

// MARK: - controller

@MainActor
package protocol SpeechCapturing: AnyObject {
    var phase: SpeechPhase { get }
    var persistedDeviceUID: String? { get set }
    var recordingQuestionID: String? { get }
    var onTranscript: ((_ questionID: String, _ rawText: String, _ engine: String) -> Void)? { get set }
    var onStateChange: ((_ phase: SpeechPhase) -> Void)? { get set }
    func refreshDevices()
    func startRecording(questionID: String)
    func requestStopForCurrentAttempt()
    func stopRecording()
    func cancelRecording()
    func endRunCleanup()
}

/// Main-actor controller for the interview: device list and selection, the
/// current recording, elapsed time and the meter. One controller per session.
@MainActor
final class SpeechCaptureController: ObservableObject, SpeechCapturing {
    @Published private(set) var devices: [SpeechDevice] = []
    @Published private(set) var selectedDeviceUID: String?
    @Published package private(set) var phase: SpeechPhase = .idle {
        didSet { onStateChange?(phase) }
    }
    @Published private(set) var meterLevel: Double = 0
    @Published private(set) var lastElapsed: Int = 0
    /// uid kept across resumes; nil = system default.
    package var persistedDeviceUID: String?

    package var onTranscript: ((_ questionID: String, _ rawText: String, _ engine: String) -> Void)?
    package var onStateChange: ((_ phase: SpeechPhase) -> Void)?

    private var run: RecordingRun?
    /// One shared capture for the whole interview: a fresh AVCaptureSession
    /// per question made every recording after the first deliver silence.
    private let capture = MicCapture()
    private var configuredDeviceUID: String?
    /// A prepared dictation pipeline kept for the next recording, so a Space
    /// press starts instantly instead of paying the model warm-up.
    private var warmPipeline: DictationPipeline?
    private var warmingPipeline = false
    private var elapsedTimer: Timer?
    private var startedAt: Date?
    private var recorderID = 0
    private var micPermissionGranted = false
    /// Set while the launch task is between the space press and the engine
    /// start; blocks re-entrant starts (the repeat key presses that otherwise
    /// spawned parallel recordings and permission prompts).
    private var launchingRecording = false
    private var launchAttemptID: UUID?
    /// Question whose recording is live, for the sidebar mic icon.
    @Published package private(set) var recordingQuestionID: String?
    /// Latest volatile transcript text, if the module reports any.
    @Published private(set) var liveVolatile: String = ""

    private let store: SessionStore
    private let sessionID: UUID
    private let locale = Locale(identifier: "ru-RU")

    init(store: SessionStore, sessionID: UUID) {
        self.store = store
        self.sessionID = sessionID
        refreshDevices()
    }

    // MARK: devices

    package func refreshDevices() {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
        let defaultDevice = AVCaptureDevice.default(for: .audio)
        devices = found.map { device in
            SpeechDevice(
                uid: device.uniqueID, name: device.localizedName,
                isDefault: device.uniqueID == defaultDevice?.uniqueID)
        }
        let resolved = resolveDeviceUID(
            stored: persistedDeviceUID,
            availableDevices: devices.map { ($0.uid, $0.name, $0.isDefault) })
        selectedDeviceUID = resolved?.uid ?? defaultDevice?.uniqueID
    }

    func select(deviceUID: String) {
        guard !phase.isBusy else { return }
        guard devices.contains(where: { $0.uid == deviceUID }) else { return }
        selectedDeviceUID = deviceUID
        let defaultUID = AVCaptureDevice.default(for: .audio)?.uniqueID
        persistedDeviceUID = deviceUID == defaultUID ? nil : deviceUID
        persistDeviceSelection()
    }

    private func persistDeviceSelection() {
        guard var draft = try? store.loadDraft(sessionID) else { return }
        draft.inputDeviceUID = persistedDeviceUID
        try? store.saveDraft(draft)
    }

    private func selectedDevice() -> AVCaptureDevice? {
        if let uid = selectedDeviceUID,
           let device = AVCaptureDevice.DiscoverySession(
               deviceTypes: [.microphone], mediaType: .audio, position: .unspecified)
               .devices.first(where: { $0.uniqueID == uid }) {
            return device
        }
        return AVCaptureDevice.default(for: .audio)
    }

    // MARK: recording lifecycle

    /// A new recording can start whenever nothing is running.
    var canRecord: Bool { !phase.isBusy && !launchingRecording && run == nil }

    package func startRecording(questionID: String) {
        speechDebugLog.line("start recording attempt for \(questionID): phase=\(String(describing: phase)) busy=\(phase.isBusy)")
        guard canRecord else { return }
        launchingRecording = true
        let attemptID = UUID()
        launchAttemptID = attemptID
        queuedStopForLaunch.clear()
        phase = .starting
        recordingQuestionID = questionID
        Task { await beginRecording(questionID: questionID, attemptID: attemptID) }
    }

    /// Queued when Space presses again while the launch is still starting.
    private var queuedStopForLaunch = StartupStopQueue()

    /// A Space press during the asynchronous startup queues the stop.
    package func requestStopForCurrentAttempt() {
        guard launchingRecording, case .starting = phase else {
            speechDebugLog.line("queued stop ignored: nothing launching")
            return
        }
        queuedStopForLaunch.enqueue()
        speechDebugLog.line("stop queued for the starting attempt")
    }

    private func beginRecording(questionID: String, attemptID: UUID) async {
        defer {
            if launchAttemptID == attemptID {
                launchAttemptID = nil
                launchingRecording = false
                if case .starting = phase {
                    queuedStopForLaunch.clear()
                    phase = .failed(reason: SpeechFailure.engineError("запуск не состоялся").message)
                    recordingQuestionID = nil
                }
            }
        }
        if !micPermissionGranted {
            let granted = await AVCaptureDevice.requestAccess(for: .audio)
            guard launchAttemptID == attemptID else { return }
            micPermissionGranted = granted
        }
        guard launchAttemptID == attemptID else { return }
        guard micPermissionGranted else {
            phase = .failed(reason: SpeechFailure.permissionDenied.message)
            return
        }
        guard let device = selectedDevice() else {
            phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
            return
        }

        // A pipeline warmed right after the previous recording starts serving
        // this press instantly; otherwise prepare one here (slower).
        let pipeline: DictationPipeline?
        if let warm = warmPipeline {
            warmPipeline = nil
            pipeline = warm
        } else {
            do {
                pipeline = try await DictationPipeline(locale: locale)
            } catch {
                pipeline = nil // file fallback still records and transcribes
            }
        }
        guard launchAttemptID == attemptID else { return }

        recorderID += 1
        let token = CaptureToken(questionID: questionID, recordingID: recorderID)
        let directory = store.sessionDirectory(sessionID).appendingPathComponent("audio")
        try? AtomicFile.ensureDirectory(directory)
        let url = directory.appendingPathComponent("\(questionID)-\(recorderID).caf")

        let newRun = RecordingRun(token: token, audioURL: url)
        newRun.onLevel = { [weak self] level in
            Task { @MainActor [weak self] in self?.meterLevel = level }
        }
        do {
            // Bind the shared capture to the selected device (rebinds only on
            // a device change) and start the buffer flow.
            speechDebugLog.line("configure shared capture for \(device.localizedName)")
            try capture.configure(device: device)
            configuredDeviceUID = device.uniqueID
            capture.onBuffer = { [weak newRun] buffer, format in
                newRun?.handle(buffer: buffer, format: format)
            }
            capture.onError = { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.failCurrentRun(reason: SpeechFailure.unsupportedFormat.message)
                }
            }
            try capture.run()
        } catch {
            phase = .failed(reason: SpeechFailure.deviceUnavailable.message)
            return
        }
        newRun.start(pipeline: pipeline)
        run = newRun
        startedAt = Date()
        lastElapsed = 0
        phase = .recording(elapsed: 0)
        startElapsedTimer()
        if queuedStopForLaunch.consume() {
            stopRecording()
        }
    }

    package func stopRecording() {
        guard case .recording = phase, let current = run else { return }
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        meterLevel = 0
        phase = .transcribing
        Task {
            let outcome = await current.finish()
            await MainActor.run {
                guard self.run === current else { return }
                // The finished run must release its slot, or every later
                // start dies in the single-writer guard.
                self.run = nil
                self.recordingQuestionID = nil
                self.liveVolatile = ""
                self.onTranscript?(current.token.questionID, outcome.text, outcome.engine)
                if TranscriptCleaner.clean(outcome.text).isEmpty {
                    self.phase = .failed(reason: SpeechFailure.silent.message)
                } else {
                    self.phase = .done(engine: outcome.engine)
                }
                self.ensureWarmPipeline()
            }
        }
    }

    /// Stops and releases a live run after the capture layer reports a format
    /// or device error. Keep the controller busy until the speech pipeline has
    /// finished so Space cannot start a second run over the first one.
    private func failCurrentRun(reason: String) {
        switch captureFailureRoute(phase: phase, hasActiveRun: run != nil) {
        case .ignore:
            return
        case .failStartup:
            queuedStopForLaunch.clear()
            launchAttemptID = nil
            launchingRecording = false
            capture.stop()
            phase = .failed(reason: reason)
            recordingQuestionID = nil
        case .finishLiveRun:
            guard let current = run else { return }
            finishFailedRun(current, reason: reason)
        }
    }

    private func finishFailedRun(_ current: RecordingRun, reason: String) {
        current.stop()
        capture.stop()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        meterLevel = 0
        phase = .transcribing
        Task {
            _ = await current.finish()
            await MainActor.run {
                guard self.run === current else { return }
                self.run = nil
                self.recordingQuestionID = nil
                self.liveVolatile = ""
                self.phase = .failed(reason: reason)
                self.ensureWarmPipeline()
            }
        }
    }

    /// Abort without a transcript; the draft stays as it was.
    package func cancelRecording() {
        queuedStopForLaunch.clear()
        guard let current = run else {
            launchAttemptID = nil
            launchingRecording = false
            phase = .idle
            recordingQuestionID = nil
            liveVolatile = ""
            return
        }
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        meterLevel = 0
        Task {
            _ = await current.finish()
            await MainActor.run {
                self.run = nil
                self.phase = .idle
                self.recordingQuestionID = nil
                self.liveVolatile = ""
            }
        }
    }

    package func endRunCleanup() {
        if case .recording = phase {
            run?.stop()
        }
        capture.stop()
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        meterLevel = 0
    }

    /// Called when the session window opens.
    func warmUp() {
        ensureWarmPipeline()
    }

    /// Prepares a dictation pipeline in the background so the next Space
    /// press starts recording with zero warm-up delay.
    private func ensureWarmPipeline() {
        guard warmPipeline == nil, !warmingPipeline else { return }
        warmingPipeline = true
        Task {
            let pipeline = try? await DictationPipeline(locale: locale)
            await MainActor.run {
                warmPipeline = pipeline
                warmingPipeline = false
            }
        }
    }

    private func startElapsedTimer() {
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let startedAt = self.startedAt else { return }
                let seconds = Int(Date().timeIntervalSince(startedAt))
                self.lastElapsed = seconds
                if case .recording = self.phase {
                    self.phase = .recording(elapsed: seconds)
                    if let run = self.run {
                        self.liveVolatile = Self.cleanVolatile(run.currentVolatile())
                    }
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        elapsedTimer = timer
    }

    static func cleanVolatile(_ raw: String) -> String {
        TranscriptCleaner.clean(raw)
    }
}

// MARK: - metering and conversion

/// Level metering for both float and int16 buffers.
enum SpeechMeter {
    static func rms(of buffer: AVAudioPCMBuffer) -> Double {
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return 0 }
        switch buffer.format.commonFormat {
        case .pcmFormatFloat32:
            guard let channel = buffer.floatChannelData?[0] else { return 0 }
            var square = 0.0
            for frame in 0..<frames {
                let sample = Double(channel[frame])
                square += sample * sample
            }
            return (square / Double(frames)).squareRoot()
        case .pcmFormatInt16:
            guard let base = buffer.int16ChannelData?[0] else { return 0 }
            var square = 0.0
            for frame in 0..<frames {
                let sample = Double(base[frame]) / 32768.0
                square += sample * sample
            }
            return (square / Double(frames)).squareRoot()
        default:
            return 0
        }
    }
}

/// Reference-cell box for the one-shot converter input block. AVAudioConverter
/// invokes the block synchronously, so the box safely carries the non-Sendable
/// input buffer without capturing it directly in the @Sendable closure.
final class OnceBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var done = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

/// Buffer-by-buffer conversion into the analyzer format, mirroring the
/// prototype's converter.
enum AudioConverters {
    static func convert(
        buffer: AVAudioPCMBuffer, format source: AVAudioFormat,
        to target: AVAudioFormat, using converter: AVAudioConverter
    ) -> [AVAudioPCMBuffer] {
        if source == target { return [buffer] }
        let ratio = Double(target.sampleRate) / Double(source.sampleRate)
        let capacity = AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 2048
        guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else {
            return []
        }
        let box = OnceBox(buffer: buffer)
        _ = converter.convert(to: output, error: nil) { _, status in
            if box.done {
                status.pointee = .noDataNow
                return nil
            }
            box.done = true
            status.pointee = .haveData
            return box.buffer
        }
        return output.frameLength > 0 ? [output] : []
    }
}
