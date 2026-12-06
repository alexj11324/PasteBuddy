import AppKit
import PasteBuddyCore

@MainActor
private final class ClipboardTextPromptDelegate: NSObject, NSTextFieldDelegate, NSTextViewDelegate {
    weak var saveButton: NSButton?

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        updateEnabled(text: field.stringValue)
    }

    func textDidChange(_ notification: Notification) {
        guard let textView = notification.object as? NSTextView else { return }
        updateEnabled(text: textView.string)
    }

    private func updateEnabled(text: String) {
        saveButton?.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

enum ClipboardItemTextPrompt {
    @MainActor
    static func renameItem(currentTitle: String) -> String? {
        let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.stringValue = currentTitle
        field.placeholderString = NSLocalizedString("label.name", comment: "")

        guard let result = runSingleLinePrompt(
            title: NSLocalizedString("label.rename_item", comment: ""),
            message: NSLocalizedString("message.rename_item_help", comment: ""),
            field: field,
            saveTitle: NSLocalizedString("action.save", comment: "")
        ) else { return nil }
        return result.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }

    @MainActor
    static func editTextItem(currentText: String) -> String? {
        runMultilinePrompt(
            title: NSLocalizedString("label.edit_item", comment: ""),
            message: NSLocalizedString("message.edit_text_item_help", comment: ""),
            initialText: currentText,
            saveTitle: NSLocalizedString("action.save", comment: "")
        )
    }

    @MainActor
    static func newTextItem() -> String? {
        runMultilinePrompt(
            title: NSLocalizedString("label.new_text_item", comment: ""),
            message: NSLocalizedString("message.new_text_item_help", comment: ""),
            initialText: "",
            saveTitle: NSLocalizedString("action.create", comment: "")
        )
    }

    @MainActor
    private static func runSingleLinePrompt(
        title: String,
        message: String,
        field: NSTextField,
        saveTitle: String
    ) -> String? {
        let alert = makeAlert(title: title, message: message, accessoryView: field)
        let saveButton = alert.addButton(withTitle: saveTitle)
        saveButton.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.addButton(withTitle: NSLocalizedString("action.cancel", comment: ""))
        alert.window.initialFirstResponder = field

        let delegate = ClipboardTextPromptDelegate()
        delegate.saveButton = saveButton
        field.delegate = delegate

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return field.stringValue
    }

    @MainActor
    private static func runMultilinePrompt(
        title: String,
        message: String,
        initialText: String,
        saveTitle: String
    ) -> String? {
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        scrollView.hasVerticalScroller = true
        scrollView.borderType = .bezelBorder

        let textView = NSTextView(frame: NSRect(x: 0, y: 0, width: 420, height: 180))
        textView.string = initialText
        textView.font = .systemFont(ofSize: 13)
        textView.isRichText = false
        textView.usesFindBar = true
        textView.isVerticallyResizable = true
        textView.textContainer?.widthTracksTextView = true
        scrollView.documentView = textView

        let alert = makeAlert(title: title, message: message, accessoryView: scrollView)
        let saveButton = alert.addButton(withTitle: saveTitle)
        saveButton.isEnabled = !initialText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        alert.addButton(withTitle: NSLocalizedString("action.cancel", comment: ""))
        alert.window.initialFirstResponder = textView

        let delegate = ClipboardTextPromptDelegate()
        delegate.saveButton = saveButton
        textView.delegate = delegate

        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return nil }
        return textView.string.nilIfEmpty
    }

    @MainActor
    private static func makeAlert(title: String, message: String, accessoryView: NSView) -> NSAlert {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = accessoryView
        alert.window.identifier = NSUserInterfaceItemIdentifier(ClipboardShelfWindowIdentifiers.modalDialog)
        return alert
    }
}

private extension String {
    var nilIfEmpty: String? {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : self
    }
}
