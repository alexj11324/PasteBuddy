import AppKit

@MainActor
private final class PinboardNameFieldDelegate: NSObject, NSTextFieldDelegate {
    weak var saveButton: NSButton?

    func controlTextDidChange(_ notification: Notification) {
        guard let field = notification.object as? NSTextField else { return }
        saveButton?.isEnabled = !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

enum NewPinboardNamePrompt {
    @MainActor
    static func run() -> String? {
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        nameField.placeholderString = NSLocalizedString("label.name", comment: "")

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("label.new_pinboard", comment: "")
        alert.informativeText = NSLocalizedString("message.new_pinboard_name_help", comment: "")
        alert.accessoryView = nameField
        alert.window.identifier = NSUserInterfaceItemIdentifier(ClipboardShelfWindowIdentifiers.modalDialog)
        let saveButton = alert.addButton(withTitle: NSLocalizedString("action.save", comment: ""))
        saveButton.isEnabled = false
        alert.addButton(withTitle: NSLocalizedString("action.cancel", comment: ""))
        alert.window.initialFirstResponder = nameField

        let delegate = PinboardNameFieldDelegate()
        delegate.saveButton = saveButton
        nameField.delegate = delegate

        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return nil }

        let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        return name.isEmpty ? nil : name
    }
}
