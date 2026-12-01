import AppKit
import Foundation

package enum InterviewKeyboardAction: Equatable {
    case forward
    case consume
    case space
    case moveUp
    case moveDown
    case acceptOrSubmit
    case finishEditing
    case cancelQuestion
}

/// Pure routing policy so navigation, key-down, repeats, modifiers and editor
/// focus can be tested without synthesizing AppKit events or opening a window.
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
    if keyCode == 53, !isTextEditor { // Escape outside the editor cancels the question
        if hasModifiers { return .forward }
        if !isKeyDown || isAutoRepeat { return .consume }
        return .cancelQuestion
    }
    if isTextEditor || hasModifiers { return .forward }
    if keyCode == 126 || keyCode == 125 { // Up / Down; repeat is useful in lists
        return isKeyDown ? (keyCode == 126 ? .moveUp : .moveDown) : .forward
    }
    if keyCode == 36 || keyCode == 76 { // Return / keypad Enter
        if !isKeyDown || isAutoRepeat { return .consume }
        return .acceptOrSubmit
    }
    return .forward
}

package func interviewHasChordModifiers(_ modifiers: NSEvent.ModifierFlags) -> Bool {
    let chordModifiers: NSEvent.ModifierFlags = [.command, .control, .option, .shift]
    return !modifiers.intersection(chordModifiers).isEmpty
}

/// Window-level keyboard routing. Up/Down move through questions and the
/// submit row; Space toggles capture, or sends the batch from the submit row; Enter
/// accepts a draft; Escape cancels the question. Text editors keep their ordinary
/// Space/arrow/Enter behavior, and Escape there only leaves editing.
@MainActor
package protocol KeyboardRouting: AnyObject {
    var onSpace: (() -> Void)? { get set }
    var onUp: (() -> Void)? { get set }
    var onDown: (() -> Void)? { get set }
    var onEnter: (() -> Void)? { get set }
    var onEscape: (() -> Void)? { get set }
    var onCancel: (() -> Void)? { get set }
    func install()
    func remove()
}

@MainActor
package final class KeyboardRouter: KeyboardRouting {
    private var monitor: Any?

    package var onSpace: (() -> Void)?
    package var onUp: (() -> Void)?
    package var onDown: (() -> Void)?
    package var onEnter: (() -> Void)?
    package var onEscape: (() -> Void)?
    package var onCancel: (() -> Void)?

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
        case .moveUp:
            onUp?()
            return nil
        case .moveDown:
            onDown?()
            return nil
        case .acceptOrSubmit:
            onEnter?()
            return nil
        case .finishEditing:
            onEscape?()
            return nil
        case .cancelQuestion:
            onCancel?()
            return nil
        }
    }
}
