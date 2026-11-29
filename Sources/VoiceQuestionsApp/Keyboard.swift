import AppKit
import Foundation

/// Window-level keyboard routing for the interview:
/// - Arrow keys move between questions while the text editor is not focused
///   (inside the editor they keep moving the caret). ⌘↑/⌘↓ navigate even from
///   inside the editor.
/// - Holding Space starts a recording; releasing it stops and transcribes.
///   With the editor focused, Space keeps typing spaces.
@MainActor
final class KeyboardRouter {
    private var monitor: Any?
    private var spaceHeld = false

    var onArrow: ((_ direction: Direction) -> Void)?
    var onSpaceDown: (() -> Void)?
    var onSpaceUp: (() -> Void)?

    enum Direction { case up, down }

    func install() {
        guard monitor == nil else { return }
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
            if event.type == .keyDown {
                if inText { return event } // typing spaces stays typing
                spaceHeld = true
                onSpaceDown?()
                return nil // the press never lands in the UI
            }
            // keyUp
            if spaceHeld {
                spaceHeld = false
                onSpaceUp?()
                return nil
            }
            return event
        }

        guard event.type == .keyDown else { return event }
        let modifiers = event.modifierFlags
            .intersection(.deviceIndependentFlagsMask)
            .subtracting(.numericPad)
        let hasCommand = modifiers.contains(.command)
        let onlyPlain = modifiers.subtracting(.function).isEmpty

        if event.keyCode == 125, !inText || hasCommand { // ↓
            onArrow?(.down)
            return nil
        }
        if event.keyCode == 126, !inText || hasCommand { // ↑
            onArrow?(.up)
            return nil
        }
        if !onlyPlain, !hasCommand { return event }
        return event
    }
}
