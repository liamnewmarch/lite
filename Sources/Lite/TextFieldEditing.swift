import AppKit

/// Standard text editing keys for Lite's own text fields (the find bar, the command palette),
/// whatever the menus and key bindings say.
///
/// Cmd chords normally reach a text field through the menus (Edit › Select All sends
/// `selectAll:` to the first responder). Lite's menus don't have every editing item (no Cut,
/// no Undo), and a `[keybind]` takes its shortcut off the menu: with `'cmd+a' = 'key:ctrl+a'`
/// or `'cmd+left' = 'next-tab'`, Cmd-A did nothing in the find field and Cmd-Left switched
/// tabs. The view holding the field calls `performKeyEquivalent` from its own override, which
/// AppKit runs before the menus, so editing works as in any macOS text field.
@MainActor
enum TextFieldEditing {
    /// Handles a Cmd chord meant for `field` while it's being edited. False otherwise (the
    /// menus and bindings then get it: Cmd-F, Cmd-G, Esc and the rest keep working).
    static func performKeyEquivalent(_ event: NSEvent, in field: NSTextField) -> Bool {
        guard let editor = field.currentEditor() as? NSTextView,
              field.window?.firstResponder === editor else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        guard mods.contains(.command), !mods.contains(.control), !mods.contains(.option),
              let key = event.charactersIgnoringModifiers?.lowercased().unicodeScalars.first else { return false }
        let shift = mods.contains(.shift)
        let action: Selector
        switch Int(key.value) {
        case Int(Character("a").asciiValue!) where !shift: action = #selector(NSText.selectAll(_:))
        case Int(Character("c").asciiValue!) where !shift: action = #selector(NSText.copy(_:))
        case Int(Character("v").asciiValue!) where !shift: action = #selector(NSText.paste(_:))
        case Int(Character("x").asciiValue!) where !shift: action = #selector(NSText.cut(_:))
        case Int(Character("z").asciiValue!):
            // The field editor records undo once `allowsUndo` is on (see `prepare`).
            guard let undo = editor.undoManager else { return false }
            if shift { if undo.canRedo { undo.redo() } } else if undo.canUndo { undo.undo() }
            // Undo changes the text without telling the field's delegate (the find bar didn't
            // search again); this sends the same notification typing does.
            editor.didChangeText()
            return true
        case NSLeftArrowFunctionKey:
            action = shift ? #selector(NSResponder.moveToBeginningOfLineAndModifySelection(_:))
                           : #selector(NSResponder.moveToBeginningOfLine(_:))
        case NSRightArrowFunctionKey:
            action = shift ? #selector(NSResponder.moveToEndOfLineAndModifySelection(_:))
                           : #selector(NSResponder.moveToEndOfLine(_:))
        case NSUpArrowFunctionKey:
            action = shift ? #selector(NSResponder.moveToBeginningOfDocumentAndModifySelection(_:))
                           : #selector(NSResponder.moveToBeginningOfDocument(_:))
        case NSDownArrowFunctionKey:
            action = shift ? #selector(NSResponder.moveToEndOfDocumentAndModifySelection(_:))
                           : #selector(NSResponder.moveToEndOfDocument(_:))
        case 0x7F where !shift: action = #selector(NSResponder.deleteToBeginningOfLine(_:)) // Cmd-Backspace
        case NSDeleteFunctionKey where !shift: action = #selector(NSResponder.deleteToEndOfLine(_:)) // Cmd-Fn-Delete
        default: return false
        }
        NSApp.sendAction(action, to: editor, from: field)
        return true
    }

    /// Home / End (Fn-Left / Fn-Right): in a text view they scroll to the start or end of the
    /// document, which does nothing in a one-line field. Move the cursor there instead. For a
    /// field delegate's `control(_:textView:doCommandBy:)`; true if handled.
    static func doCommand(_ selector: Selector, in textView: NSTextView) -> Bool {
        switch selector {
        case #selector(NSResponder.scrollToBeginningOfDocument(_:)):
            textView.moveToBeginningOfLine(nil)
        case #selector(NSResponder.scrollToEndOfDocument(_:)):
            textView.moveToEndOfLine(nil)
        default:
            return false
        }
        return true
    }

    /// Call once the field is being edited: turns on undo in the window's shared field editor.
    static func prepare(_ field: NSTextField) {
        (field.currentEditor() as? NSTextView)?.allowsUndo = true
    }
}
