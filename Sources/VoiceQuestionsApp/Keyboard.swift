import AppKit
import Foundation

/// Window-level keyboard routing for the interview:
/// - Arrow keys move between questions while the text editor is not focused
///   (inside the editor they keep moving the caret). ⌘↑/⌘↓ navigate even from
///   inside the editor.
/// - A single Space press toggles the microphone on the active question; with
///   the editor focused, Space keeps typing spaces.
/// - Escape marks the active question as skipped and moves on.
@MainActor
final class KeyboardRouter {
    private var monitor: Any?

    var onArrow: ((_ direction: Direction) -> Void)?
    var onSpace: (() -> Void)?
    var onEscape: (() -> Void)?
    var onReturn: (() -> Void)?

    enum Direction { case up, down }

    func install() {
        guard monitor == nil else { return }
        let info = Bundle.main.infoDictionary
        speechDebugLog.line("""
        window router installed; bundlePath=\(Bundle.main.bundlePath) \
        id=\(Bundle.main.bundleIdentifier ?? "nil") \
        micKey=\(info?["NSMicrophoneUsageDescription"] != nil) \
        speechKey=\(info?["NSSpeechRecognitionUsageDescription"] != nil)
        """)
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.route(event) ?? event
        }
    }

    func remove() {
        if let monitor {
            NSEvent.removeMonitor(monitor)
            self.monitor = nil
        }
    }

    private func route(_ event: NSEvent) -> NSEvent? {
        guard let window = NSApp.keyWindow, window.firstResponder != nil else { return event }
        let responder = window.firstResponder
        let inText = responder is NSTextView

        if event.keyCode == 49 { // space
            guard event.type != .keyDown || !event.isARepeat else { return nil }
            if event.type == .keyUp {
                // A typing space returns its keyUp as usual; a toggle space
                // never lets keyUp through (it would land in a focused view).
                let routed = inText
                speechDebugLog.line("space keyUp: \(routed ? "passed (editor focused)" : "swallowed")")
                return routed ? event : nil
            }
            if inText {
                speechDebugLog.line("space keyDown: passed (editor focused)")
                return event
            }
            speechDebugLog.line("space keyDown: consumed → toggle")
            onSpace?()
            return nil
        }

        if event.type == .keyDown, event.keyCode == 53 { // escape
            onEscape?()
            return nil
        }

        if event.type == .keyDown, event.keyCode == 36 { // return
            let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if mods.contains(.command) {
                // ⌘↩ sends the whole batch to the agent, from anywhere.
                onReturn?()
                return nil
            }
            return event // a plain return keeps editing behaviour
        }

        guard event.type == .keyDown else { return event }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.numericPad)
        let hasCommand = modifiers.contains(.command)

        if event.keyCode == 125, !inText || hasCommand { // ↓
            onArrow?(.down)
            return nil
        }
        if event.keyCode == 126, !inText || hasCommand { // ↑
            onArrow?(.up)
            return nil
        }
        return event
    }
}
