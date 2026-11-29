import AppKit
import Foundation

/// Window-level keyboard routing for the space-only interview: every
/// unmodified Space keyDown goes to the interview state machine (auto-repeat
/// ignored, key-up never acts), Escape only leaves text editing. Attached and
/// removed with the interview window.
@MainActor
final class KeyboardRouter {
    enum Direction { case up, down }

    private var monitor: Any?

    var onSpace: (() -> Void)?
    var onEscape: (() -> Void)?
    var onArrow: ((Direction) -> Void)?

    func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.route(event) ?? event
        }
    }

    func remove() {
        if let current = monitor {
            NSEvent.removeMonitor(current)
        }
        monitor = nil
    }

    private func route(_ event: NSEvent) -> NSEvent? {
        guard NSApp.keyWindow != nil else { return event }
        let responder = NSApp.keyWindow?.firstResponder
        let inText = responder is NSTextView

        if event.keyCode == 49 { // space
            if event.type == .keyUp { return nil } // never acts
            if inText { return event } // typing spaces stays typing
            guard !event.isARepeat else { return nil }
            onSpace?()
            return nil
        }

        if event.type == .keyDown, event.keyCode == 53 { // escape leaves editing
            if inText {
                onEscape?()
                return nil
            }
            return event
        }

        if event.type == .keyDown {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
                .subtracting(.numericPad)
            if !inText || modifiers.contains(.command) {
                if event.keyCode == 125 { onArrow?(.down); return nil }
                if event.keyCode == 126 { onArrow?(.up); return nil }
            }
        }

        return event
    }
}
