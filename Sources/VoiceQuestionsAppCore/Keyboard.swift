import AppKit
import Foundation

package enum InterviewKeyboardAction: Equatable {
    case forward
    case consume
    case space
    case finishEditing
}

/// Pure routing policy so key-down, repeats, modifiers and editor focus can be
/// tested without synthesizing AppKit events or opening a window.
package func interviewKeyboardAction(
    keyCode: Int,
    isKeyDown: Bool,
    isAutoRepeat: Bool,
    isTextEditor: Bool,
    hasModifiers: Bool
) -> InterviewKeyboardAction {
    if keyCode == 49 { // Space
        if isTextEditor || hasModifiers { return .forward }
        if !isKeyDown || isAutoRepeat { return .consume }
        return .space
    }
    if keyCode == 53, isKeyDown, isTextEditor { // Escape ends editing only
        return .finishEditing
    }
    return .forward
}

package func interviewHasChordModifiers(_ modifiers: NSEvent.ModifierFlags) -> Bool {
    let chordModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    return !modifiers.intersection(chordModifiers).isEmpty
}

/// Window-level keyboard routing for the space-only interview. Space key-down
/// triggers one action, repeats are ignored, and Space in the text editor is
/// passed through as ordinary input. Escape only ends deliberate text editing.
@MainActor
package protocol KeyboardRouting: AnyObject {
    var onSpace: (() -> Void)? { get set }
    var onEscape: (() -> Void)? { get set }
    func install()
    func remove()
}

@MainActor
package final class KeyboardRouter: KeyboardRouting {
    private var monitor: Any?

    package var onSpace: (() -> Void)?
    package var onEscape: (() -> Void)?

    package func install() {
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(
            matching: [.keyDown, .keyUp]) { [weak self] event in
            self?.route(event) ?? event
        }
    }

    package func remove() {
        if let current = monitor {
            NSEvent.removeMonitor(current)
        }
        monitor = nil
    }

    private func route(_ event: NSEvent) -> NSEvent? {
        guard NSApp.keyWindow != nil else { return event }
        let inText = NSApp.keyWindow?.firstResponder is NSTextView
        let hasChordModifiers = interviewHasChordModifiers(event.modifierFlags)
        let action = interviewKeyboardAction(
            keyCode: Int(event.keyCode),
            isKeyDown: event.type == .keyDown,
            isAutoRepeat: event.isARepeat,
            isTextEditor: inText,
            hasModifiers: hasChordModifiers)

        switch action {
        case .forward:
            return event
        case .consume:
            return nil
        case .space:
            onSpace?()
            return nil
        case .finishEditing:
            onEscape?()
            return nil
        }
    }
}
