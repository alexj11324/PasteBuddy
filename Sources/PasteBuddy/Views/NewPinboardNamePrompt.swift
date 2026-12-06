import AppKit
import PasteBuddyCore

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

@MainActor
private final class PinboardColorPalette: NSObject {
    private static let defaultColors = [
        "#FF3B30", "#FF9500", "#FFCC00", "#34C759",
        "#0A84FF", "#5E5CE6", "#BF5AF2", "#8E8E93"
    ]

    private let colors: [String]
    private(set) var selectedHex: String
    private var buttons: [String: NSButton] = [:]

    init(selectedHex: String = "#0A84FF") {
        let normalized = Self.normalizedHex(selectedHex) ?? "#0A84FF"
        self.selectedHex = normalized
        var colors = Self.defaultColors
        if !colors.contains(normalized) {
            colors.insert(normalized, at: 0)
        }
        self.colors = colors
    }

    private static func normalizedHex(_ hex: String) -> String? {
        let value = hex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased()
        guard value.count == 6, Int(value, radix: 16) != nil else { return nil }
        return "#\(value)"
    }

    var view: NSView {
        let row = NSStackView()
        row.orientation = .horizontal
        row.spacing = 9
        row.alignment = .centerY
        for hex in colors {
            let button = NSButton(frame: NSRect(x: 0, y: 0, width: 22, height: 22))
            button.isBordered = false
            button.image = Self.image(hex: hex, selected: hex == selectedHex)
            button.target = self
            button.action = #selector(selectColor(_:))
            button.setAccessibilityLabel(NSLocalizedString("label.color", comment: ""))
            button.setAccessibilityValue(hex)
            buttons[hex] = button
            row.addArrangedSubview(button)
        }
        return row
    }

    @objc
    private func selectColor(_ sender: NSButton) {
        guard let (hex, _) = buttons.first(where: { $0.value == sender }) else { return }
        selectedHex = hex
        for (candidateHex, button) in buttons {
            button.image = Self.image(hex: candidateHex, selected: candidateHex == selectedHex)
        }
    }

    private static func image(hex: String, selected: Bool) -> NSImage {
        let size = NSSize(width: 22, height: 22)
        let image = NSImage(size: size)
        image.lockFocus()
        let color = NSColor(pasteBuddyHex: hex) ?? .systemBlue
        color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 2, y: 2, width: 18, height: 18)).fill()
        if selected {
            NSColor.white.withAlphaComponent(0.95).setStroke()
            let ring = NSBezierPath(ovalIn: NSRect(x: 3, y: 3, width: 16, height: 16))
            ring.lineWidth = 1.4
            ring.stroke()
            let checkmark = NSBezierPath()
            checkmark.move(to: NSPoint(x: 7, y: 11))
            checkmark.line(to: NSPoint(x: 10, y: 14))
            checkmark.line(to: NSPoint(x: 15.5, y: 8))
            checkmark.lineWidth = 2
            checkmark.lineCapStyle = .round
            checkmark.lineJoinStyle = .round
            checkmark.stroke()
        }
        image.unlockFocus()
        return image
    }
}

enum NewPinboardNamePrompt {
    @MainActor
    static func run(
        title: String = NSLocalizedString("label.new_pinboard", comment: ""),
        message: String = NSLocalizedString("message.new_pinboard_name_help", comment: ""),
        initialName: String = "",
        initialColorHex: String = "#0A84FF"
    ) -> NewPinboardCreation? {
        let nameField = NSTextField(frame: NSRect(x: 0, y: 0, width: 280, height: 24))
        nameField.placeholderString = NSLocalizedString("label.name", comment: "")
        nameField.stringValue = initialName

        let colorLabel = NSTextField(labelWithString: NSLocalizedString("label.color", comment: ""))
        colorLabel.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
        colorLabel.textColor = .secondaryLabelColor

        let palette = PinboardColorPalette(selectedHex: initialColorHex)
        let accessoryView = NSStackView(views: [nameField, colorLabel, palette.view])
        accessoryView.orientation = .vertical
        accessoryView.spacing = 7
        accessoryView.alignment = .leading
        accessoryView.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            accessoryView.widthAnchor.constraint(equalToConstant: 280),
            nameField.widthAnchor.constraint(equalToConstant: 280)
        ])

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = title
        alert.informativeText = message
        alert.accessoryView = accessoryView
        alert.window.identifier = NSUserInterfaceItemIdentifier(ClipboardShelfWindowIdentifiers.modalDialog)
        let saveButton = alert.addButton(withTitle: NSLocalizedString("action.save", comment: ""))
        saveButton.isEnabled = !initialName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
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
        return NewPinboardCreation(name: name, colorHex: palette.selectedHex)
    }
}

@MainActor
enum PinboardManagementActions {
    static func editPinboard(_ pinboard: Pinboard, store: PasteBuddyStore) {
        guard let creation = NewPinboardNamePrompt.run(
            title: NSLocalizedString("label.edit_pinboard", comment: ""),
            message: NSLocalizedString("message.edit_pinboard_name_help", comment: ""),
            initialName: pinboard.name,
            initialColorHex: pinboard.colorHex
        ) else { return }
        if creation.name != pinboard.name {
            store.renamePinboard(pinboard.id, to: creation.name)
        }
        if creation.colorHex.uppercased() != pinboard.colorHex.uppercased() {
            store.updatePinboardColor(pinboard.id, to: creation.colorHex)
        }
    }

    static func confirmDeletePinboard(
        _ pinboard: Pinboard,
        store: PasteBuddyStore,
        resetScopeIfNeeded: () -> Void
    ) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = NSLocalizedString("action.delete_pinboard", comment: "")
        alert.informativeText = String(
            format: NSLocalizedString("format.delete_pinboard_confirmation", comment: ""),
            locale: Locale.current,
            pinboard.name
        )
        alert.window.identifier = NSUserInterfaceItemIdentifier(ClipboardShelfWindowIdentifiers.modalDialog)
        let deleteButton = alert.addButton(withTitle: NSLocalizedString("action.delete", comment: ""))
        deleteButton.hasDestructiveAction = true
        let cancelButton = alert.addButton(withTitle: NSLocalizedString("action.cancel", comment: ""))
        cancelButton.keyEquivalent = "\r"
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        store.deletePinboard(pinboard.id)
        resetScopeIfNeeded()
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
}
