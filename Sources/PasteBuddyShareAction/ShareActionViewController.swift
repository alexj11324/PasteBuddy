import PasteBuddyCore
import PasteBuddyMobile
import UIKit

@MainActor
final class ShareActionViewController: UIViewController {
    private let titleLabel = UILabel()
    private let messageLabel = UILabel()
    private let activityIndicator = UIActivityIndicatorView(style: .medium)
    private let destinationLabel = UILabel()
    private let pinboardButton = UIButton(type: .system)
    private let saveButton = UIButton(type: .system)
    private let cancelButton = UIButton(type: .system)
    private let doneButton = UIButton(type: .system)
    private let retryButton = UIButton(type: .system)
    private var store: PasteBuddyStore?
    private var preparedInputs: [SharedContentInput]?
    private var pinboards: [Pinboard] = []
    private var selectedPinboardID: UUID?

    private var source: SharedContentSource {
        if Bundle.main.bundleIdentifier?.localizedCaseInsensitiveContains("Action") == true {
            .actionExtension
        } else {
            .shareExtension
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        configureView()
        if source == .shareExtension {
            Task { await prepareSharedContent() }
        } else {
            Task { await importSharedContent() }
        }
    }

    private func configureView() {
        view.backgroundColor = .systemBackground

        titleLabel.text = source == .shareExtension ? localized("action.save_to_pastebuddy") : localized("action.copy_to_pastebuddy")
        titleLabel.font = .preferredFont(forTextStyle: .title2)
        titleLabel.adjustsFontForContentSizeCategory = true

        messageLabel.text = localized("message.preparing_shared_content")
        messageLabel.font = .preferredFont(forTextStyle: .body)
        messageLabel.adjustsFontForContentSizeCategory = true
        messageLabel.numberOfLines = 0
        messageLabel.textColor = .secondaryLabel

        destinationLabel.text = localized("label.destination")
        destinationLabel.font = .preferredFont(forTextStyle: .subheadline)
        destinationLabel.textColor = .secondaryLabel

        pinboardButton.contentHorizontalAlignment = .leading
        pinboardButton.showsMenuAsPrimaryAction = true
        pinboardButton.isHidden = true
        destinationLabel.isHidden = true

        saveButton.setTitle(localized("action.save"), for: .normal)
        saveButton.addTarget(self, action: #selector(savePreparedContent), for: .touchUpInside)
        saveButton.isHidden = true

        cancelButton.setTitle(localized("action.cancel"), for: .normal)
        cancelButton.addTarget(self, action: #selector(cancel), for: .touchUpInside)
        cancelButton.isHidden = true

        doneButton.setTitle(localized("action.done"), for: .normal)
        doneButton.addTarget(self, action: #selector(done), for: .touchUpInside)
        doneButton.isHidden = true

        retryButton.setTitle(localized("action.retry"), for: .normal)
        retryButton.addTarget(self, action: #selector(retry), for: .touchUpInside)
        retryButton.isHidden = true

        let destinationStack = UIStackView(arrangedSubviews: [destinationLabel, pinboardButton])
        destinationStack.axis = .vertical
        destinationStack.spacing = 8

        let buttonStack = UIStackView(arrangedSubviews: [cancelButton, retryButton, saveButton, doneButton])
        buttonStack.axis = .horizontal
        buttonStack.alignment = .center
        buttonStack.distribution = .equalSpacing
        buttonStack.spacing = 14

        let stack = UIStackView(arrangedSubviews: [
            titleLabel,
            activityIndicator,
            messageLabel,
            destinationStack,
            buttonStack
        ])
        stack.axis = .vertical
        stack.alignment = .fill
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false

        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.layoutMarginsGuide.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: view.layoutMarginsGuide.trailingAnchor),
            stack.centerYAnchor.constraint(equalTo: view.centerYAnchor)
        ])
    }

    private func providersFromExtensionContext() -> [NSItemProvider] {
        guard let inputItems = extensionContext?.inputItems as? [NSExtensionItem] else {
            return []
        }
        return inputItems.flatMap { $0.attachments ?? [] }
    }

    private func makeStore() -> PasteBuddyStore {
        if let store { return store }
        let resolvedStore = MobileStoreFactory.makeStore()
        resolvedStore.load()
        switch source {
        case .shareExtension:
            resolvedStore.setShareExtensionEnabled(true)
        case .actionExtension:
            resolvedStore.setActionExtensionEnabled(true)
        default:
            break
        }
        store = resolvedStore
        return resolvedStore
    }

    private func prepareSharedContent() async {
        retryButton.isHidden = true
        activityIndicator.startAnimating()
        messageLabel.text = localized("message.preparing_shared_content")

        let providers = providersFromExtensionContext()
        guard !providers.isEmpty else {
            showPreparationFailure(MobileItemProviderAdapterError.emptyProviders.localizedDescription)
            return
        }

        let resolvedStore = makeStore()
        do {
            let inputs = try await MobileItemProviderAdapter.supportedInputs(
                from: providers,
                configuration: MobileItemProviderImportConfiguration(source: source)
            )
            preparedInputs = inputs
            pinboards = resolvedStore.snapshot.pinboards
            let preferredPinboardID = resolvedStore.snapshot.mobile.preferredSharePinboardID
            selectedPinboardID = pinboards.contains(where: { $0.id == preferredPinboardID }) ? preferredPinboardID : nil
            showReadyToSave(count: inputs.count)
        } catch {
            showPreparationFailure(error.localizedDescription)
        }
    }

    private func showReadyToSave(count: Int) {
        activityIndicator.stopAnimating()
        retryButton.isHidden = true
        messageLabel.textColor = .secondaryLabel
        messageLabel.text = PasteBuddyLocalization.format(
            count == 1 ? "mobile.share_action.ready_to_save_one" : "mobile.share_action.ready_to_save",
            defaultValue: count == 1 ? "Ready to save %d item." : "Ready to save %d items.",
            count
        )
        destinationLabel.isHidden = false
        pinboardButton.isHidden = false
        saveButton.isHidden = false
        cancelButton.isHidden = false
        doneButton.isHidden = true
        updatePinboardButton()
    }

    private func updatePinboardButton() {
        let historyTitle = localized("label.history_only")
        let selectedTitle = selectedPinboardID
            .flatMap { id in pinboards.first(where: { $0.id == id })?.name }
            ?? historyTitle
        pinboardButton.setTitle(selectedTitle, for: .normal)

        let historyAction = UIAction(
            title: historyTitle,
            state: selectedPinboardID == nil ? .on : .off
        ) { [weak self] _ in
            self?.selectedPinboardID = nil
            self?.updatePinboardButton()
        }
        let pinboardActions = pinboards.map { pinboard in
            UIAction(
                title: pinboard.name,
                state: selectedPinboardID == pinboard.id ? .on : .off
            ) { [weak self] _ in
                self?.selectedPinboardID = pinboard.id
                self?.updatePinboardButton()
            }
        }
        pinboardButton.menu = UIMenu(children: [historyAction] + pinboardActions)
    }

    @objc private func savePreparedContent() {
        guard let store, let preparedInputs else { return }
        store.load()
        saveButton.isEnabled = false
        pinboardButton.isEnabled = false
        activityIndicator.startAnimating()
        messageLabel.text = localized("message.saving_shared_content_to_history")

        do {
            let service = SharedContentImportService()
            let importedItems = try preparedInputs.map { input in
                var mutableInput = input
                mutableInput.preferredPinboardID = selectedPinboardID
                return try service.importContent(mutableInput, into: store)
            }
            let result = MobileShareActionImportResult(
                importedItems: importedItems,
                targetPinboardID: selectedPinboardID,
                source: source
            )
            showSuccess(result.statusMessage)
        } catch {
            saveButton.isEnabled = true
            pinboardButton.isEnabled = true
            showFailure(error.localizedDescription)
        }
    }

    private func importSharedContent() async {
        retryButton.isHidden = true
        activityIndicator.startAnimating()
        messageLabel.text = localized("message.saving_shared_content_to_history")

        let providers = providersFromExtensionContext()
        guard !providers.isEmpty else {
            showFailure(MobileItemProviderAdapterError.emptyProviders.localizedDescription)
            return
        }

        let resolvedStore = makeStore()
        do {
            let result = try await MobileShareActionExtensionService.importSupportedContent(
                from: providers,
                into: resolvedStore,
                configuration: MobileItemProviderImportConfiguration(source: source)
            )
            showSuccess(result.statusMessage)
        } catch {
            showFailure(error.localizedDescription)
        }
    }

    private func showSuccess(_ message: String) {
        activityIndicator.stopAnimating()
        retryButton.isHidden = true
        saveButton.isHidden = true
        cancelButton.isHidden = true
        destinationLabel.isHidden = true
        pinboardButton.isHidden = true
        doneButton.isHidden = false
        messageLabel.textColor = .secondaryLabel
        messageLabel.text = message
    }

    private func showPreparationFailure(_ message: String) {
        showFailure(message)
        cancelButton.isHidden = false
    }

    private func showFailure(_ message: String) {
        activityIndicator.stopAnimating()
        retryButton.isHidden = false
        cancelButton.isHidden = false
        messageLabel.textColor = .systemRed
        messageLabel.text = message
    }

    @objc private func done() {
        extensionContext?.completeRequest(returningItems: nil)
    }

    @objc private func cancel() {
        extensionContext?.cancelRequest(withError: NSError(domain: NSCocoaErrorDomain, code: NSUserCancelledError))
    }

    @objc private func retry() {
        if source == .shareExtension {
            if preparedInputs == nil {
                Task { await prepareSharedContent() }
            } else {
                savePreparedContent()
            }
        } else {
            Task { await importSharedContent() }
        }
    }

    private func localized(_ key: String) -> String {
        NSLocalizedString(key, comment: "")
    }
}
