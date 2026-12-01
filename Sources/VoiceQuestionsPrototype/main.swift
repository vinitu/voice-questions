import AVFoundation
import Foundation
import Speech

// Prototype harness for implementation-plan step 1: enumerate input devices,
// check and install Russian speech assets, and measure stop-to-text latency
// for natural answers captured from the microphone. Synthetic data only; the
// harness prints measurements and never submits answers anywhere.

let usage = """
Usage: voice-questions-prototype <command>

Commands:
  list-devices                       Print named input devices with the default marked.
  sfrs-check                         Print SFSpeechRecognizer ru-RU support and on-device flag.
  sfrs-capture [--seconds <n>] [--question <text>]
                                     Same measurement with the fallback engine.
  assets [--module <m>] [--install]  Print ru-RU support and asset status for the module,
                                     optionally download and install the assets.
  capture [--module <m>] [--seconds <n>] [--device <name>] [--question <text>]
                                     Record one answer from the microphone, transcribe it
                                     offline and print one JSON line with the measurement.
                                     The module defaults to dictation.

Modules: dictation (DictationTranscriber, shortDictation preset), transcriber
(SpeechTranscriber, transcription preset). JSON goes to stdout; prompts go to stderr.
"""

enum DictationPreset: String, Sendable {
    case short = "short"
    case long = "long"
    case progressive = "progressive"
}

enum ProtoModule: String, Sendable {
    case dictation
    case transcriber

    var typeName: String {
        switch self {
        case .dictation: return "DictationTranscriber"
        case .transcriber: return "SpeechTranscriber"
        }
    }
}

func makeModule(_ name: ProtoModule, locale: Locale, preset: DictationPreset = .short) throws -> any SpeechModule {
    switch name {
    case .dictation:
        switch preset {
        case .short: return DictationTranscriber(locale: locale, preset: .shortDictation)
        case .long: return DictationTranscriber(locale: locale, preset: .longDictation)
        case .progressive: return DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
        }
    case .transcriber:
        return SpeechTranscriber(locale: locale, preset: .transcription)
    }
}

// MARK: - helpers

func exitUsage(_ message: String) -> Never {
    let text = "\(message)\n\n\(usage)"
    FileHandle.standardError.write(Data(text.utf8))
    exit(EX_USAGE)
}

func stderrPrint(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

func jsonLine(_ payload: [String: String]) {
    if let data = try? JSONSerialization.data(
        withJSONObject: payload, options: [.sortedKeys]) {
        print(String(data: data, encoding: .utf8) ?? "{}")
    }
}

func argValue(_ name: String, in arguments: [String]) -> String? {
    guard let index = arguments.firstIndex(of: name), index + 1 < arguments.count else {
        return nil
    }
    return arguments[index + 1]
}

// MARK: - list-devices

func listDevices() -> Never {
    let inputs = AVCaptureDevice.DiscoverySession(
        deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
    guard let defaultInput = AVCaptureDevice.default(for: .audio) else {
        stderrPrint("No default audio input device")
        exit(EX_UNAVAILABLE)
    }
    print("macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    print("Default input: \(defaultInput.localizedName) (\(defaultInput.uniqueID))")
    for device in inputs {
        let mark = device.uniqueID == defaultInput.uniqueID ? " [default]" : ""
        print("Input: \(device.localizedName)\(mark) (\(device.uniqueID))")
    }
    exit(0)
}

// MARK: - assets

func assetCheck(moduleName: ProtoModule, install: Bool) async -> Never {
    let locale = Locale(identifier: "ru-RU")
    let supported: Locale?
    let ruInstalled: Bool
    switch moduleName {
    case .dictation:
        supported = await DictationTranscriber.supportedLocale(equivalentTo: locale)
        ruInstalled = await DictationTranscriber.installedLocales.contains {
            $0.identifier == locale.identifier
        }
    case .transcriber:
        supported = await SpeechTranscriber.supportedLocale(equivalentTo: locale)
        ruInstalled = await SpeechTranscriber.installedLocales.contains {
            $0.identifier == locale.identifier
        }
    }

    jsonLine([
        "command": "assets",
        "installed_locales_contains_ru": String(ruInstalled),
        "module": moduleName.typeName,
        "ru_supported": String(supported != nil),
    ])

    var status = await AssetInventory.status(forModules: [makeModuleUnchecked(moduleName, locale: locale)])
    if install, status != .installed {
        do {
            let request = try await AssetInventory.assetInstallationRequest(
                supporting: [makeModuleUnchecked(moduleName, locale: locale)])
            if let request {
                stderrPrint("Downloading and installing assets (a system dialog may appear)…")
                try await request.downloadAndInstall()
                status = await AssetInventory.status(
                    forModules: [makeModuleUnchecked(moduleName, locale: locale)])
            } else {
                stderrPrint("No installation request needed; assets are already present.")
            }
        } catch {
            stderrPrint("Asset install failed: \(error)")
            exit(EX_IOERR)
        }
    }
    jsonLine([
        "command": "assets-status",
        "asset_status": String(describing: status),
        "module": moduleName.typeName,
    ])
    exit(status == .installed ? 0 : EX_UNAVAILABLE)
}

/// Same as makeModule; a convenience wrapper so assetCheck stays async-throw-free.
private func makeModuleUnchecked(_ name: ProtoModule, locale: Locale) -> any SpeechModule {
    switch name {
    case .dictation:
        return DictationTranscriber(locale: locale, preset: .shortDictation)
    case .transcriber:
        return SpeechTranscriber(locale: locale, preset: .transcription)
    }
}

// MARK: - capture


/// Tiny completion box used by the SFSpeechRecognizer result callback.
final class ActorBox: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    var onCancel: (() -> Void)?

    func signal() { semaphore.signal() }

    func wait() {
        let _ = semaphore.wait(timeout: .now() + 120)
    }
}

final class ConversionProbe: @unchecked Sendable {
    static let shared = ConversionProbe()
    private let lock = NSLock()
    private var emitted = 0
    private var zeroFrames = 0
    private var first = [Int]()
    private var partials = 0

    func partial() {
        lock.lock()
        partials += 1
        lock.unlock()
    }

    func frame(_ n: Int) {
        lock.lock()
        emitted += 1
        if n == 0 { zeroFrames += 1 }
        if first.count < 5 { first.append(n) }
        lock.unlock()
    }

    var report: String {
        lock.lock()
        defer { lock.unlock() }
        return "buffers=\(emitted), zero=\(zeroFrames), partials=\(partials), first=\(first)"
    }
}

final class Meter: @unchecked Sendable {
    private let lock = NSLock()
    private var sum = 0.0
    private var count = 0

    func observe(_ buffer: AVAudioPCMBuffer) {
        guard buffer.format.commonFormat == .pcmFormatFloat32,
              let channel = buffer.floatChannelData?[0] else { return }
        let frames = Int(buffer.frameLength)
        guard frames > 0 else { return }
        var square = 0.0
        for frame in 0..<frames {
            let sample = Double(channel[frame])
            square += sample * sample
        }
        lock.lock()
        sum += (square / Double(frames)).squareRoot() * Double(frames)
        count += frames
        lock.unlock()
    }

    var averageRMS: Double {
        lock.lock()
        defer { lock.unlock() }
        return count > 0 ? sum / Double(count) : 0
    }
}

struct ResultSummary: Sendable {
    var text = ""
    var finalCount = 0
    var lastFinalArrival: Date?
    var volatileText: String?
}


/// AVAudioConverter calls its input block synchronously. Keep the non-Sendable
/// buffer and one-shot state in a reference cell instead of capturing them in
/// the @Sendable block directly.
private final class ConverterInputBox: @unchecked Sendable {
    let buffer: AVAudioPCMBuffer
    var consumed = false

    init(buffer: AVAudioPCMBuffer) {
        self.buffer = buffer
    }
}

/// Converts one PCM buffer with `converter` into the analyzer format. One
/// output buffer per input frame is enough for a measurement harness with
/// fixed 2048-frame taps and an oversized output capacity.
private func convertBuffer(
    _ input: AVAudioPCMBuffer, with converter: AVAudioConverter, to format: AVAudioFormat
) -> [AVAudioPCMBuffer] {
    let ratio = Double(format.sampleRate) / Double(input.format.sampleRate)
    let capacity = AVAudioFrameCount(Double(input.frameLength) * ratio) + 2048
    guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity) else {
        return []
    }
    let box = ConverterInputBox(buffer: input)
    _ = converter.convert(to: output, error: nil) { _, status in
        if box.consumed {
            status.pointee = .noDataNow
            return nil
        }
        box.consumed = true
        status.pointee = .haveData
        return box.buffer
    }
    return [output]
}

/// One capture: record `seconds` from the microphone, finish the analyzer and
/// measure the time from the stop call to the last final transcript arrival.
func capture<Module: SpeechModule>(
    module: Module, textOf: @escaping @Sendable (Module.Result) -> String,
    seconds: Double, device: AVCaptureDevice, question: String
) async -> Never {
    let analyzer = SpeechAnalyzer(modules: [module])
    do {
        let bestFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
        guard let bestFormat else {
            stderrPrint("No best-available audio format.")
            exit(EX_UNAVAILABLE)
        }
        try await analyzer.prepareToAnalyze(in: bestFormat, withProgressReadyHandler: nil)

        let meter = Meter()
        let (inputStream, inputSource) = AsyncStream<AnalyzerInput>.makeStream(
            of: AnalyzerInput.self, bufferingPolicy: .unbounded)

        let resultsTask = Task { () -> ResultSummary in
            var summary = ResultSummary()
            var volatileText = ""
            for try await result in module.results {
                if result.isFinal {
                    summary.text += " \(textOf(result))"
                    summary.finalCount += 1
                    summary.lastFinalArrival = Date()
                } else {
                    ConversionProbe.shared.partial()
                    volatileText = "\(textOf(result))"
                }
            }
            summary.volatileText = volatileText
            return summary
        }

        let engine = AVAudioEngine()
        // The tap must use the hardware format of the input node; the analyzer
        // may require something else, so convert buffer by buffer.
        let tapFormat = engine.inputNode.outputFormat(forBus: 0)
        let converter: AVAudioConverter?
        if tapFormat != bestFormat {
            converter = AVAudioConverter(from: tapFormat, to: bestFormat)
        } else {
            converter = nil
        }
        stderrPrint("tapFormat: \(tapFormat.description); analyzerFormat: \(bestFormat.description); converter: \(converter != nil)")
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: tapFormat) {
            buffer, _ in
            meter.observe(buffer)
            if let converter {
                for converted in convertBuffer(buffer, with: converter, to: bestFormat) {
                    ConversionProbe.shared.frame(Int(converted.frameLength))
                    inputSource.yield(AnalyzerInput(buffer: converted))
                }
            } else {
                ConversionProbe.shared.frame(Int(buffer.frameLength))
                inputSource.yield(AnalyzerInput(buffer: buffer))
            }
        }

        try await analyzer.start(inputSequence: inputStream)
        try engine.start()

        stderrPrint("ГОВОРИТЕ СЕЙЧАС (\(Int(seconds)) сек): \(question)")
        try await Task.sleep(for: .seconds(seconds))
        let stop = Date()
        inputSource.finish()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try await analyzer.finalizeAndFinishThroughEndOfInput()
        let summary = try await resultsTask.value

        let stopToText = summary.lastFinalArrival.map { Int($0.timeIntervalSince(stop) * 1000) }
        jsonLine([
            "api": "SpeechAnalyzer+\(String(describing: type(of: module)))",
            "audio_seconds": String(format: "%.1f", seconds),
            "average_rms": String(format: "%.5f", meter.averageRMS),
            "device": device.localizedName,
            "final_results": String(summary.finalCount),
            "locale": "ru-RU",
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
            "question": question,
            "stop_to_text_ms": stopToText.map(String.init) ?? "n/a",
            "transcript": summary.text.trimmingCharacters(in: .whitespaces),
            "transcript_words": String(summary.text.split(separator: " ").count),
            "volatile_text": (summary.volatileText ?? "").trimmingCharacters(in: .whitespaces),
        ])
        stderrPrint(ConversionProbe.shared.report)
        exit(0)
    } catch {
        stderrPrint("Capture failed: \(error)")
        exit(EX_SOFTWARE)
    }
}


/// Lock-guarded collector for the SFSpeechRecognizer callback results. The
/// first final result (or an error) marks the collector finished and fires the
/// waiting continuation exactly once.
final class SFRSCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var summary = ResultSummary()
    private var failure: String?
    private var finished = false
    private var completionHandler: (@Sendable () -> Void)?

    func waitUntilFinished() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            lock.lock()
            if finished {
                lock.unlock()
                continuation.resume()
                return
            }
            completionHandler = { continuation.resume() }
            lock.unlock()
        }
    }

    private func markFinishedAndFire() {
        lock.lock()
        if finished {
            lock.unlock()
            return
        }
        finished = true
        let handler = completionHandler
        completionHandler = nil
        lock.unlock()
        handler?()
    }

    func addFinal(_ text: String, at date: Date) {
        lock.lock()
        summary.text += " \(text)"
        summary.finalCount += 1
        summary.lastFinalArrival = date
        lock.unlock()
        markFinishedAndFire()
    }

    func fail(_ message: String) {
        lock.lock()
        failure = message
        lock.unlock()
        markFinishedAndFire()
    }

    func snapshot() -> (summary: ResultSummary, failure: String?) {
        lock.lock()
        defer { lock.unlock() }
        return (summary, failure)
    }
}

/// SFSpeechRecognizer capture: the fallback engine from the plan, forced to
/// on-device recognition, with the same stop-to-text measurement.
func captureSFRS(seconds: Double, device: AVCaptureDevice?, question: String) async -> Never {
    guard let device else {
        stderrPrint("No audio input device.")
        exit(EX_UNAVAILABLE)
    }
    await runCaptureSFRS(seconds: seconds, device: device, question: question)
    unreachableAfterExit()
}

/// `runCaptureSFRS` ends in exit() on every path; this is never called.
private func unreachableAfterExit() -> Never {
    exit(EX_SOFTWARE)
}

private func runCaptureSFRS(seconds: Double, device: AVCaptureDevice, question: String) async {
    do {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "ru-RU")) else {
            stderrPrint("SFSpeechRecognizer ru-RU unavailable.")
            exit(EX_UNAVAILABLE)
        }
        guard recognizer.isAvailable else {
            stderrPrint("SFSpeechRecognizer is not available right now.")
            exit(EX_UNAVAILABLE)
        }
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = false
        request.requiresOnDeviceRecognition = true

        let meter = Meter()
        let collector = SFRSCollector()
        let engine = AVAudioEngine()
        let inputFormat = engine.inputNode.outputFormat(forBus: 0)
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: inputFormat) {
            buffer, _ in
            meter.observe(buffer)
            request.append(buffer)
        }

        let task = recognizer.recognitionTask(with: request) { result, error in
            if let result, result.isFinal {
                collector.addFinal(result.bestTranscription.formattedString, at: Date())
            } else if error != nil {
                collector.fail(String(describing: error))
            }
        }
        defer { task.cancel() }

        try engine.start()
        stderrPrint("ГОВОРИТЕ СЕЙЧАС (\(Int(seconds)) сек): \(question)")
        try await Task.sleep(for: .seconds(seconds))
        let stop = Date()
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        request.endAudio()

        await collector.waitUntilFinished()
        let snapshot = collector.snapshot()
        if let failure = snapshot.failure {
            stderrPrint("Recognition error: \(failure)")
            exit(EX_SOFTWARE)
        }
        let summary = snapshot.summary

        let stopToText = summary.lastFinalArrival.map { Int($0.timeIntervalSince(stop) * 1000) }
        jsonLine([
            "api": "SFSpeechRecognizer+onDevice",
            "audio_seconds": String(format: "%.1f", seconds),
            "average_rms": String(format: "%.5f", meter.averageRMS),
            "device": device.localizedName,
            "final_results": String(summary.finalCount),
            "locale": "ru-RU",
            "macos": ProcessInfo.processInfo.operatingSystemVersionString,
            "question": question,
            "stop_to_text_ms": stopToText.map(String.init) ?? "n/a",
            "transcript": summary.text.trimmingCharacters(in: .whitespaces),
            "transcript_words": String(summary.text.split(separator: " ").count),
        ])
        exit(0)
    } catch {
        stderrPrint("SFRS capture failed: \(error)")
        exit(EX_SOFTWARE)
    }
}

// MARK: - dispatch

func sfrsCheck() async -> Never {
    let locale = Locale(identifier: "ru-RU")
    guard let recognizer = SFSpeechRecognizer(locale: locale) else {
        stderrPrint("SFSpeechRecognizer for ru-RU is nil (locale not supported).")
        exit(EX_UNAVAILABLE)
    }
    let supported = recognizer.supportsOnDeviceRecognition
    jsonLine([
        "api": "SFSpeechRecognizer",
        "locale": "ru-RU",
        "on_device": String(supported),
        "available": String(recognizer.isAvailable),
    ])
    exit(supported ? 0 : EX_UNAVAILABLE)
}

let arguments = Array(CommandLine.arguments.dropFirst())

func dictationModule(preset: DictationPreset, locale: Locale) -> DictationTranscriber {
    switch preset {
    case .short: return DictationTranscriber(locale: locale, preset: .shortDictation)
    case .long: return DictationTranscriber(locale: locale, preset: .longDictation)
    case .progressive: return DictationTranscriber(locale: locale, preset: .progressiveShortDictation)
    }
}

func captureWithPermission(_ arguments: [String]) async -> Never {
    let granted = await AVCaptureDevice.requestAccess(for: .audio)
    guard granted else {
        stderrPrint("Microphone access denied.")
        exit(EX_NOPERM)
    }
    guard let moduleName = ProtoModule(
        rawValue: argValue("--module", in: arguments) ?? "dictation") else {
        exitUsage("Unknown --module.")
    }
    var seconds = 10.0
    if let raw = argValue("--seconds", in: arguments), let parsed = Double(raw), parsed > 0 {
        seconds = parsed
    }
    var device = AVCaptureDevice.default(for: .audio)
    if let query = argValue("--device", in: arguments), !query.isEmpty {
        let found = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.microphone], mediaType: .audio, position: .unspecified).devices
            .first { $0.localizedName == query }
        guard let found else {
            stderrPrint("Device '\(query)' not found.")
            exit(EX_NOINPUT)
        }
        device = found
    }
    guard let device else {
        stderrPrint("No audio input device.")
        exit(EX_UNAVAILABLE)
    }
    let locale = Locale(identifier: "ru-RU")
    let preset = DictationPreset(rawValue: argValue("--preset", in: arguments) ?? "short") ?? .short
    switch moduleName {
    case .dictation:
        await capture(
            module: dictationModule(preset: preset, locale: locale),
            textOf: { "\($0.text)" },
            seconds: seconds, device: device,
            question: argValue("--question", in: arguments) ?? "Ответ теста")
    case .transcriber:
        await capture(
            module: SpeechTranscriber(locale: locale, preset: .transcription),
            textOf: { "\($0.text)" },
            seconds: seconds, device: device,
            question: argValue("--question", in: arguments) ?? "Ответ теста")
    }
}

switch arguments.first {
case "list-devices":
    listDevices()
case "sfrs-check":
    await sfrsCheck()
case "sfrs-capture":
    let sfrsSeconds = Double(argValue("--seconds", in: arguments) ?? "") ?? 10.0
    await captureSFRS(
        seconds: sfrsSeconds,
        device: AVCaptureDevice.default(for: .audio),
        question: argValue("--question", in: arguments) ?? "Ответ теста")
case "assets":
    guard let moduleName = ProtoModule(
        rawValue: argValue("--module", in: arguments) ?? "dictation") else {
        exitUsage("Unknown --module.")
    }
    await assetCheck(moduleName: moduleName, install: arguments.contains("--install"))
case "capture":
    await captureWithPermission(arguments)
case "--help", "-h", nil:
    print(usage)
default:
    exitUsage("Unknown command '\(arguments.first!)'.")
}
