#if canImport(UIKit)
import UIKit

/// Native iOS `UIKeyInput` & hardware-keyboard responder for terminal text entry.
///
/// Disables autocorrection, autocapitalization, smart quotes/dashes, and spell checking,
/// attaches `TerminalKeyboardAccessoryView` as `inputAccessoryView`, and translates both
/// software keyboard input and Bluetooth/Magic Keyboard `UIPress` events through `TerminalInputEncoder`.
@MainActor
public final class TerminalInputView: UIView, UIKeyInput, UITextInputTraits {
    public let accessoryBar = TerminalKeyboardAccessoryView()

    public var onKey: ((TerminalKey, TerminalKeyModifiers) -> Void)?
    public var onText: ((String, TerminalKeyModifiers) -> Void)?
    public var onCopyRequested: (() -> Void)?
    public var onPasteRequested: (() -> Void)?

    // MARK: - UITextInputTraits

    public var autocorrectionType: UITextAutocorrectionType = .no
    public var autocapitalizationType: UITextAutocapitalizationType = .none
    public var spellCheckingType: UITextSpellCheckingType = .no
    public var smartQuotesType: UITextSmartQuotesType = .no
    public var smartDashesType: UITextSmartDashesType = .no
    public var smartInsertDeleteType: UITextSmartInsertDeleteType = .no
    public var keyboardType: UIKeyboardType = .asciiCapable
    public var keyboardAppearance: UIKeyboardAppearance = .dark
    public var returnKeyType: UIReturnKeyType = .default

    public override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isUserInteractionEnabled = false
        wireAccessoryBar()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    public override var canBecomeFirstResponder: Bool { true }

    public override var inputAccessoryView: UIView? {
        accessoryBar
    }

    // MARK: - UIKeyInput

    /// Always true so the backspace key remains enabled on iOS software keyboards.
    public var hasText: Bool { true }

    public func insertText(_ text: String) {
        let mods = accessoryBar.consumeOneShotModifiers()
        if text == "\n" || text == "\r" {
            onKey?(.enter, mods)
            return
        }
        onText?(text, mods)
    }

    public func deleteBackward() {
        let mods = accessoryBar.consumeOneShotModifiers()
        onKey?(.backspace, mods)
    }

    // MARK: - Hardware Keyboard Support

    public override func pressesBegan(_ presses: Set<UIPress>, with event: UIPressesEvent?) {
        var handledAny = false
        for press in presses {
            guard let key = press.key else { continue }
            if handleHardwareKey(key) {
                handledAny = true
            }
        }
        if !handledAny {
            super.pressesBegan(presses, with: event)
        }
    }

    private func handleHardwareKey(_ uiKey: UIKey) -> Bool {
        var mods = accessoryBar.consumeOneShotModifiers()
        if uiKey.modifierFlags.contains(.control) { mods.insert(.control) }
        if uiKey.modifierFlags.contains(.alternate) { mods.insert(.alt) }
        if uiKey.modifierFlags.contains(.shift) { mods.insert(.shift) }

        // Cmd+C / Cmd+V clipboard shortcuts on hardware keyboards.
        if uiKey.modifierFlags.contains(.command) {
            if uiKey.charactersIgnoringModifiers.lowercased() == "c" {
                onCopyRequested?()
                return true
            }
            if uiKey.charactersIgnoringModifiers.lowercased() == "v" {
                onPasteRequested?()
                return true
            }
            return false
        }

        switch uiKey.keyCode {
        case .keyboardEscape:
            onKey?(.escape, mods)
            return true
        case .keyboardTab:
            onKey?(mods.contains(.shift) ? .backTab : .tab, mods)
            return true
        case .keyboardReturnOrEnter, .keypadEnter:
            onKey?(.enter, mods)
            return true
        case .keyboardDeleteOrBackspace:
            onKey?(.backspace, mods)
            return true
        case .keyboardDeleteForward:
            onKey?(.delete, mods)
            return true
        case .keyboardUpArrow:
            onKey?(.up, mods)
            return true
        case .keyboardDownArrow:
            onKey?(.down, mods)
            return true
        case .keyboardLeftArrow:
            onKey?(.left, mods)
            return true
        case .keyboardRightArrow:
            onKey?(.right, mods)
            return true
        case .keyboardHome:
            onKey?(.home, mods)
            return true
        case .keyboardEnd:
            onKey?(.end, mods)
            return true
        case .keyboardPageUp:
            onKey?(.pageUp, mods)
            return true
        case .keyboardPageDown:
            onKey?(.pageDown, mods)
            return true
        case .keyboardInsert:
            onKey?(.insert, mods)
            return true
        case .keyboardF1:  onKey?(.function(1), mods); return true
        case .keyboardF2:  onKey?(.function(2), mods); return true
        case .keyboardF3:  onKey?(.function(3), mods); return true
        case .keyboardF4:  onKey?(.function(4), mods); return true
        case .keyboardF5:  onKey?(.function(5), mods); return true
        case .keyboardF6:  onKey?(.function(6), mods); return true
        case .keyboardF7:  onKey?(.function(7), mods); return true
        case .keyboardF8:  onKey?(.function(8), mods); return true
        case .keyboardF9:  onKey?(.function(9), mods); return true
        case .keyboardF10: onKey?(.function(10), mods); return true
        case .keyboardF11: onKey?(.function(11), mods); return true
        case .keyboardF12: onKey?(.function(12), mods); return true
        default:
            // Intercept Ctrl+key / Alt+key directly on hardware keyboard because UIKeyInput
            // does not invoke insertText for control-modified key combinations.
            if mods.contains(.control) || mods.contains(.alt) {
                let raw = uiKey.charactersIgnoringModifiers
                if !raw.isEmpty {
                    onText?(raw, mods)
                    return true
                }
            }
            return false
        }
    }

    private func wireAccessoryBar() {
        accessoryBar.onKey = { [weak self] key, mods in
            self?.onKey?(key, mods)
        }
        accessoryBar.onCopy = { [weak self] in
            self?.onCopyRequested?()
        }
        accessoryBar.onPaste = { [weak self] in
            self?.onPasteRequested?()
        }
        accessoryBar.onDismissKeyboard = { [weak self] in
            self?.resignFirstResponder()
        }
    }
}
#endif
