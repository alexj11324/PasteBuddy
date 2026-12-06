import AppKit

struct NewPinboardCreation {
    let name: String
    let colorHex: String
}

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
    static func run() -> NewPinboardCreation? {
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 240, height: 24))
        nameField.placeholderString = NSLocalizedString("label.name", comment: "")

        let colorWell = NSColorWell(frame: NSRect(x: 0, y: 0, width: 32, height: 24))
        colorWell.color = NSColor(pasteBuddyHex: "#7C9A92") ?? .systemGreen
        colorWell.setAccessibilityLabel(NSLocalizedString("label.color", comment: ""))

        let accessoryView = NSStackView(views: [nameField, colorWell])
        accessoryView.orientation = .horizontal
        accessoryView.spacing = 8
        accessoryView.alignment = .centerY
        accessoryView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            accessoryView.widthAnchor.constraint(equalToConstant: 280),
            accessoryView.heightAnchor.constraint(equalToConstant: 28),
            colorWell.widthAnchor.constraint(equalToConstant: 32)
        ])

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = NSLocalizedString("label.new_pinboard", comment: "")
        alert.informativeText = NSLocalizedString("message.new_pinboard_name_help", comment: "")
        alert.accessoryView = accessoryView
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
        guard !name.isEmpty else { return nil }
        return NewPinboardCreation(name: name, colorHex: colorWell.color.pasteBuddyHexString)
    }
}

private extension NSColor {
    convenience init?(pasteBuddyHex hex: String) {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 6, let int = Int(value, radix: 16) else { return nil }
        self.init(
            red: CGFloat((int >> 16) & 0xFF) / 255,
            green: CGFloat((int >> 8) & 0xFF) / 255,
            blue: CGFloat(int & 0xFF) / 255,
            alpha: 1
        )
    }

    var pasteBuddyHexString: String {
        guard let color = usingColorSpace(.sRGB) else { return "#7C9A92" }
        let red = Int((color.redComponent * 255).rounded())
        let green = Int((color.greenComponent * 255).rounded())
        let blue = Int((color.blueComponent * 255).rounded())
        return String(format: "#%02X%02X%02X", red, green, blue)
    }
}
