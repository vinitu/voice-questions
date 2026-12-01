import AppKit
import Foundation

package enum InterviewKeyboardAction: Equatable {
    case forward
    case consume
    case space
    case moveUp
    case moveDown
    case acceptOrSubmit
    /// Escape inside the answer editor: restores an edited answer, or cancels the question.
    case escapeInEditor
    case cancelQuestion
    /// Shift+Return in the editor inserts a line break.
    case insertNewline
    /// A printable key with no editor focused: start typing the answer.
    case startTyping
}

/// Pure routing policy so navigation, key-down, repeats, modifiers and editor
/// focus can be tested without synthesizing AppKit events or opening a window.
///
/// `hasModifiers` is true for any of Command, Control, Option and Shift.
/// `hasShiftOnly` is true when Shift is held without Command, Control or Option.
/// `isPrintable` is true for a character key that types text (shift allowed).
package func interviewKeyboardAction(
    keyCode: Int,
    isKeyDown: Bool,
    isAutoRepeat: Bool,
    isTextEditor: Bool,
    hasModifiers: Bool,
    hasShiftOnly: Bool = false,
    isPrintable: Bool = false
) -> InterviewKeyboardAction {
    if keyCode == 49 { // Space
        if isTextEditor || hasModifiers { return .forward }
        if !isKeyDown || isAutoRepeat { return .consume }
        return .space
    }
    if keyCode == 53 { // Escape
        if hasModifiers { return .forward }
        if !isKeyDown || isAutoRepeat { return .consume }
        return isTextEditor ? .escapeInEditor : .cancelQuestion
    }
    if keyCode == 36 || keyCode == 76, isTextEditor { // Return / keypad Enter in the editor
        if hasShiftOnly {
            return isKeyDown && !isAutoRepeat ? .insertNewline : .consume
        }
        if hasModifiers { return .forward }
        if !isKeyDown || isAutoRepeat { return .consume }
        return .acceptOrSubmit
    }
    if !isTextEditor, isPrintable { // typing starts the answer, no click needed
        return isKeyDown ? .startTyping : .forward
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

/// Whether a key event types a character: no Command, Control or Option (Shift is
/// fine for capitals) and a real character, not a function or control key.
package func interviewIsPrintable(
    charactersIgnoringModifiers: String?, modifiers: NSEvent.ModifierFlags
) -> Bool {
    let blocked: NSEvent.ModifierFlags = [.command, .control, .option]
    guard modifiers.intersection(blocked).isEmpty,
          let scalar = charactersIgnoringModifiers?.unicodeScalars.first else { return false }
    let value = scalar.value
    return value > 0x20 && value != 0x7F && !(0xF700...0xF8FF).contains(value)
}

/// Window-level keyboard routing. Up/Down move through questions and the
/// submit row; Space toggles capture, or sends the batch from the submit row; Enter
/// accepts typed text (and, in the editor, the answer being typed); Escape cancels
/// the question. A printable key starts typing the answer without a click; in the
/// editor Space types a space and Shift+Return inserts a line break. Control+Return is
/// left to macOS, which opens a contextual menu for it.
@MainActor
package protocol KeyboardRouting: AnyObject {
    var onSpace: (() -> Void)? { get set }
    var onUp: (() -> Void)? { get set }
    var onDown: (() -> Void)? { get set }
    var onEnter: (() -> Void)? { get set }
    /// Escape inside the answer editor.
    var onEscape: (() -> Void)? { get set }
    /// Escape outside the editor.
    var onCancel: (() -> Void)? { get set }
    /// A printable key outside the editor. Return true when typing started, so the key
    /// goes to the answer editor; false to swallow it.
    var onStartTyping: (() -> Bool)? { get set }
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
    package var onStartTyping: (() -> Bool)?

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
        guard let window = NSApp.keyWindow else { return event }
        let inText = window.firstResponder is NSTextView
        let flags = event.modifierFlags
        let hasChordModifiers = interviewHasChordModifiers(flags)
        let shiftOnly = flags.contains(.shift)
            && !flags.contains(.command) && !flags.contains(.control) && !flags.contains(.option)
        let action = interviewKeyboardAction(
            keyCode: Int(event.keyCode),
            isKeyDown: event.type == .keyDown,
            isAutoRepeat: event.isARepeat,
            isTextEditor: inText,
            hasModifiers: hasChordModifiers,
            hasShiftOnly: shiftOnly,
            isPrintable: interviewIsPrintable(
                charactersIgnoringModifiers: event.charactersIgnoringModifiers,
                modifiers: flags))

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
        case .escapeInEditor:
            onEscape?()
            return nil
        case .cancelQuestion:
            onCancel?()
            return nil
        case .insertNewline:
            (window.firstResponder as? NSTextView)?.insertText(
                "\n", replacementRange: (window.firstResponder as? NSTextView)?.selectedRange()
                    ?? NSRange(location: 0, length: 0))
            return nil
        case .startTyping:
            guard onStartTyping?() == true else { return nil }
            // The answer editor takes the focus now, with the caret at the end, and then
            // receives this very key press.
            if let textView = Self.answerEditor(in: window) {
                window.makeFirstResponder(textView)
                let end = (textView.string as NSString).length
                textView.setSelectedRange(NSRange(location: end, length: 0))
            }
            return event
        }
    }

    private static func answerEditor(in window: NSWindow) -> NSTextView? {
        func search(_ view: NSView) -> NSTextView? {
            if let textView = view as? NSTextView, textView.isEditable { return textView }
            for subview in view.subviews {
                if let found = search(subview) { return found }
            }
            return nil
        }
        return window.contentView.flatMap(search)
    }
}
