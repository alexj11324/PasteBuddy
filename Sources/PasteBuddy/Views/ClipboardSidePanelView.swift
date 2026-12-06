import AppKit
import PasteBuddyCore
import SwiftUI

private enum ClipboardSidePanelMetrics {
    static let rowHeight: CGFloat = 60
    static let thumbnailSize: CGFloat = 34
    static let previewMaxWidth: CGFloat = 640
    static let sourceAppSuggestionWidth: CGFloat = 220
}

private struct ClipboardSidePanelQueryState: Equatable {
    let dataRevision: Int
    let queryRevision: Int
    let scope: PasteScope
    let searchQuery: String
    let contentTypeFilter: ClipboardContentType?
    let sourceAppFilter: String?
    let deviceFilter: String?
    let dateFilter: ClipboardDateFilter
    let pasteStackRevision: Int
}

private enum SidePanelCollectionDropTarget {
    case history
    case smartCategory(SmartPinboardCategory)
    case pinboard(UUID)
}

struct ClipboardSidePanelView: View {
    @Environment(\.openSettings) private var openSettings
    @Bindable var store: PasteBuddyStore
    @Binding var isPinned: Bool
    let directPasteItem: @MainActor (ClipboardItem, PasteFormat) async -> DirectPasteResult
    let directPasteItems: @MainActor ([ClipboardItem], PasteFormat) async -> DirectPasteResult
    let reloadClipboardHistory: @MainActor () async -> Void
    let onDismiss: () -> Void
    let onDismissImmediately: () -> Void

    @FocusState private var isSearchFocused: Bool
    @FocusState private var isListFocused: Bool
    @State private var sideScope: PasteScope = .history
    @State private var paging = ClipboardPanelPagingState<ClipboardItem, ClipboardSidePanelQueryState>()
    @State private var sidePageTask: Task<Void, Never>?
    @State private var isLoadingSidePage = false
    @State private var interaction = ShelfInteractionModel()
    @State private var preparedPreview: ClipboardPreparedPreview?
    @State private var previewRequestID: UUID?
    @State private var pinnedState: Bool?
    @State private var timestampReference = Date()
    @State private var isFiltersHovered = false
    @State private var isMoreActionsHovered = false
    @State private var showsUndoDeleteBanner = false
    @State private var undoBannerHideTask: Task<Void, Never>?
    var body: some View {
        VStack(spacing: 0) {
            toolbar
            Divider().opacity(0.32)
            itemList
        }
        .padding(.top, 14)
        .padding(.horizontal, 14)
        .padding(.bottom, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .pasteBuddyBottomSheetSurface(cornerRadius: 28, showsStroke: false)
        .background(Color.clear)
        .onAppear {
            sideScope = store.selectedScope
            refreshSideItems()
            Task { @MainActor in
                await Task.yield()
                setSearchFocused(false)
            }
        }
        .onDisappear {
            sidePageTask?.cancel()
            sidePageTask = nil
            paging.trimToInitialPage()
            dismissPreparedPreview()
            dismissUndoDeleteBanner()
        }
        .onChange(of: queryState) {
            refreshSideItems()
        }
        .onChange(of: store.searchQuery) {
            dismissPreparedPreview()
        }
        .onExitCommand(perform: handleExitCommand)
        .focusable(true)
        .focusEffectDisabled()
        .focused($isListFocused)
        .onCopyCommand {
            copyCommandItemProviders()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyCopyPanelSelection)) { _ in
            copySelectedItems()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyPastePanelSelection)) { _ in
            pasteSelected(format: store.defaultPasteFormat)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyCyclePanelPinboard)) { notification in
            guard let direction = notification.object as? PinboardCycleDirection else { return }
            cyclePinboard(direction)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyPanelArrowKey)) { notification in
            guard let request = notification.object as? ClipboardPanelArrowKeyRequest else { return }
            handlePanelArrowKey(request)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyPanelPreviewKey)) { notification in
            guard let request = notification.object as? ClipboardPanelPreviewKeyRequest,
                  !isSearchFocused else { return }
            toggleSelectedItemPreview()
            request.markHandled()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyPanelDeleteKey)) { notification in
            guard let request = notification.object as? ClipboardPanelDeleteKeyRequest,
                  !isSearchFocused,
                  interaction.previewedID == nil,
                  deleteSelectedItems() else { return }
            request.markHandled()
        }
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyPanelUndoDelete)) { notification in
            guard let request = notification.object as? ClipboardPanelUndoKeyRequest,
                  !isSearchFocused,
                  interaction.previewedID == nil,
                  store.canUndoDelete else { return }
            undoLastDeletion()
            request.markHandled()
        }
        .onPasteBuddyOpenSettingsCommand(perform: openSettingsFromPanel)
        .onReceive(NotificationCenter.default.publisher(for: .pasteBuddyPanelQuickPaste)) { notification in
            guard let request = notification.object as? ClipboardPanelQuickPasteRequest,
                  ClipboardPanelHistoryAvailability.allowsActions(
                      scope: sideScope,
                      errorMessage: store.historyQueryErrorMessage
                  ),
                  let item = store.quickPasteItem(
                      atOneBasedIndex: request.oneBasedIndex,
                      in: sideScope
                  ) else { return }
            request.markHandled()
            pasteItem(item, format: request.format)
        }
        .onKeyPress(phases: .down) { keyPress in
            handleKeyPress(keyPress)
        }
        .task {
            await HistoryCardTimestampTicker.run {
                timestampReference = $0
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(localized("label.pastebuddy_clipboard_shelf"))
    }

    private var toolbar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    setPinned(!effectivePinned)
                } label: {
                    ShelfToolbarCircleIcon(systemName: effectivePinned ? "pin.fill" : "pin")
                }
                .buttonStyle(.plain)
                .labelStyle(.iconOnly)
                .help(localized("action.pin"))
                .accessibilityLabel(localized("action.pin"))

                searchControl
                    .layoutPriority(1)

                ClipboardPanelFiltersMenu(store: store)
                    .labelStyle(.iconOnly)
                    .buttonStyle(.plain)
                    .frame(width: 42, height: 38)
                    .background {
                        Circle()
                            .fill(Color.primary.opacity(isFiltersHovered ? 0.12 : 0.055))
                            .frame(width: 34, height: 34)
                    }
                    .overlay {
                        Circle()
                            .strokeBorder(.primary.opacity(isFiltersHovered ? 0.14 : 0.075), lineWidth: 1)
                            .frame(width: 34, height: 34)
                    }
                    .contentShape(Circle())
                    .onHover { isFiltersHovered = $0 }

                Menu {
                    Button {
                        reloadHistory()
                    } label: {
                        Label("action.reload_clipboard_history", systemImage: "arrow.clockwise")
                    }

                    Button {
                        store.toggleCapturePaused()
                    } label: {
                        Label(
                            localized(store.isCapturePaused ? "action.resume_capture" : "action.pause_capture"),
                            systemImage: store.isCapturePaused ? "play.fill" : "pause.fill"
                        )
                    }
                    .keyboardShortcut("t", modifiers: [.command])

                    Button {
                        undoLastDeletion()
                    } label: {
                        Label("action.undo_delete", systemImage: "arrow.uturn.backward")
                    }
                    .keyboardShortcut("z", modifiers: [.command])
                    .disabled(!store.canUndoDelete)

                    Divider()

                    Button {
                        openSettingsFromPanel()
                    } label: {
                        Label("action.open_settings", systemImage: "gearshape")
                    }
                    .keyboardShortcut(",", modifiers: [.command])
                } label: {
                    Label("label.more_actions", systemImage: "ellipsis")
                }
                .labelStyle(.iconOnly)
                .buttonStyle(.plain)
                .frame(width: 42, height: 38)
                .background {
                    Circle()
                        .fill(Color.primary.opacity(isMoreActionsHovered ? 0.12 : 0.055))
                        .frame(width: 34, height: 34)
                }
                .overlay {
                    Circle()
                        .strokeBorder(.primary.opacity(isMoreActionsHovered ? 0.14 : 0.075), lineWidth: 1)
                        .frame(width: 34, height: 34)
                }
                .contentShape(Circle())
                .onHover { isMoreActionsHovered = $0 }
                .help(localized("label.more_actions"))
                .accessibilityLabel(localized("label.more_actions"))
            }

            quickFilterStrip

            if store.isCapturePaused || !visibleActiveFilterSummaries.isEmpty {
                activeFilterStrip
                    .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var searchControl: some View {
        HStack(spacing: 7) {
            if let sourceAppFilter = store.sourceAppFilter {
                ClipboardSourceAppFilterToken(appName: sourceAppFilter) {
                    store.clearSourceAppFilter()
                    refreshSideItems()
                    setSearchFocused(true)
                }
            }

            Image(systemName: "magnifyingglass")
                .font(.system(size: 14, weight: .medium))
                .foregroundStyle(isSearchFocused ? .primary : .secondary)

            TextField("", text: $store.searchQuery, prompt: Text(localized("label.search_or_app")))
                .textFieldStyle(.plain)
                .font(.system(size: 13, weight: .regular))
                .focused($isSearchFocused)
                .onTapGesture {
                    setSearchFocused(true)
                }
                .accessibilityIdentifier("clipboard-side-panel-search-field")
                .accessibilityLabel(localized("label.search_or_app"))

            if hasSearchText {
                Button {
                    store.searchQuery = ""
                    setSearchFocused(true)
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help(localized("action.clear_search"))
                .accessibilityLabel(localized("action.clear_search"))
            }

        }
        .padding(.leading, 12)
        .padding(.trailing, hasSearchText ? 8 : 12)
        .frame(height: 36)
        .contentShape(Capsule())
        .onTapGesture {
            setSearchFocused(true)
        }
        .pasteBuddyNativeGlass()
        .overlay {
            Capsule()
                .strokeBorder(Color.primary.opacity(isSearchFocused ? 0.28 : 0.16), lineWidth: 1)
        }
        .background {
            SourceAppSuggestionPanelPresenter(
                isPresented: shouldShowSourceAppSuggestions,
                appNames: sourceAppSuggestions,
                query: store.searchQuery,
                width: ClipboardSidePanelMetrics.sourceAppSuggestionWidth,
                onSelect: { appName in
                    store.applySourceAppSuggestion(appName)
                    refreshSideItems()
                },
                onDismiss: {
                    setSearchFocused(false)
                }
            )
        }
    }

    private var visibleActiveFilterSummaries: [ClipboardFilterDescriptor] {
        store.activeFilterSummaries.filter { descriptor in
            if descriptor.kind == .sourceApp, store.sourceAppFilter != nil {
                return false
            }
            if descriptor.kind == .contentType,
               let selectedSmartCategory,
               descriptor.value == selectedSmartCategory.matchedContentType.rawValue {
                return false
            }
            return true
        }
    }

    private var selectedSmartCategory: SmartPinboardCategory? {
        guard case .pinboard(let pinboardID) = sideScope else { return nil }
        return SmartPinboardCategory.allCases.first {
            store.smartPinboard(for: $0)?.id == pinboardID
        }
    }

    private var activeFilterStrip: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 6) {
                if store.isCapturePaused {
                    Label("label.capture_paused", systemImage: "pause.fill")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 4)
                        .background(Color.orange.opacity(0.14), in: Capsule())
                        .accessibilityLabel(Text("label.capture_paused"))
                }

                if !visibleActiveFilterSummaries.isEmpty {
                    Image(systemName: "line.3.horizontal.decrease.circle")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityLabel(Text("label.active_clipboard_filters"))
                }

                ForEach(visibleActiveFilterSummaries) { descriptor in
                    Button {
                        clearFilter(descriptor)
                    } label: {
                        Label(descriptor.title, systemImage: "xmark.circle.fill")
                            .font(.caption2.weight(.medium))
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(.quaternary, in: Capsule())
                    .help(localized("action.remove_clipboard_filter"))
                }
            }
            .padding(.horizontal, 2)
        }
        .scrollIndicators(.never, axes: .horizontal)
        .frame(height: 22)
    }

    private var quickFilterStrip: some View {
        let collectionOrder = store.collectionOrder.filter { $0 != .pasteStack }
        return HStack(spacing: 6) {
            ClipboardCollectionStrip(
                items: collectionOrder.compactMap {
                    collectionStripItem(for: $0, in: collectionOrder)
                },
                style: .sidePanel,
                accessibilityLabel: localized("label.clipboard_collections"),
                onReorder: reorderCollection
            )

            Button {
                createNamedPinboard()
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 14, weight: .semibold))
                    .frame(width: 26, height: 26)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .labelStyle(.iconOnly)
            .keyboardShortcut("n", modifiers: [.command, .shift])
            .help(localized("label.new_pinboard"))
            .accessibilityLabel(localized("label.new_pinboard"))
        }
        .padding(.vertical, 1)
    }

    private func collectionStripItem(
        for collection: ClipboardCollectionID,
        in collectionOrder: [ClipboardCollectionID]
    ) -> ClipboardCollectionStripItem? {
        let canMoveLeft = collectionOrder.first != collection
        let canMoveRight = collectionOrder.last != collection
        let moveLeft = { moveCollection(collection, in: collectionOrder, by: -1) }
        let moveRight = { moveCollection(collection, in: collectionOrder, by: 1) }

        switch collection {
        case .history:
            return ClipboardCollectionStripItem(
                id: collection,
                title: localized("label.all"),
                colorHex: nil,
                isSelected: sideScope == .history,
                onDropPayloads: { dropItems($0, into: .history) },
                canMoveLeft: canMoveLeft,
                canMoveRight: canMoveRight,
                onMoveLeft: moveLeft,
                onMoveRight: moveRight,
                action: { setSideScope(.history) }
            )
        case .pasteStack:
            return nil
        case .smart(let category):
            return ClipboardCollectionStripItem(
                id: collection,
                title: localized(category.displayName),
                colorHex: nil,
                isSelected: isSmartCategorySelected(category),
                onDropPayloads: { dropItems($0, into: .smartCategory(category)) },
                canMoveLeft: canMoveLeft,
                canMoveRight: canMoveRight,
                onMoveLeft: moveLeft,
                onMoveRight: moveRight,
                action: { selectSmartCategory(category) }
            )
        case .pinboard(let id):
            guard let pinboard = store.userPinboards.first(where: { $0.id == id }) else {
                return nil
            }
            return ClipboardCollectionStripItem(
                id: collection,
                title: pinboard.name,
                colorHex: pinboard.colorHex,
                isSelected: sideScope == .pinboard(pinboard.id),
                onDropPayloads: { dropItems($0, into: .pinboard(pinboard.id)) },
                canMoveLeft: canMoveLeft,
                canMoveRight: canMoveRight,
                onMoveLeft: moveLeft,
                onMoveRight: moveRight,
                action: { setSideScope(.pinboard(pinboard.id)) },
                contextActions: [
                    ClipboardCollectionStripContextAction(
                        title: localized("label.edit_pinboard"),
                        isDestructive: false,
                        action: { PinboardManagementActions.editPinboard(pinboard, store: store) }
                    ),
                    ClipboardCollectionStripContextAction(
                        title: localized("action.delete_pinboard"),
                        isDestructive: true,
                        action: {
                            PinboardManagementActions.confirmDeletePinboard(pinboard, store: store) {
                                if sideScope == .pinboard(pinboard.id) {
                                    setSideScope(.history)
                                }
                            }
                        }
                    )
                ]
            )
        }
    }

    private func createNamedPinboard() {
        guard let creation = NewPinboardNamePrompt.run() else { return }
        let pinboard = store.createPinboard(named: creation.name, colorHex: creation.colorHex)
        setSideScope(.pinboard(pinboard.id))
    }

    private func openSettingsFromPanel() {
        store.clearRequestedSettingsDestination()
        onDismissImmediately()
        openSettings()
        NSApp.activate(ignoringOtherApps: true)
    }

    private var itemList: some View {
        VStack(spacing: 6) {
            if isLoadingSidePage, sideScope != .pasteStack, renderedItems.isEmpty {
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .accessibilityLabel(localized("label.clipboard"))
                    .accessibilityValue(localized("state.connecting"))
            } else if renderedItems.isEmpty, store.isHistoryQueryTransitioning, sideScope != .pasteStack {
                ProgressView()
                    .controlSize(.large)
                    .frame(maxWidth: .infinity, minHeight: 280)
                    .accessibilityLabel(localized("label.clipboard"))
                    .accessibilityValue(localized("state.connecting"))
            } else if renderedItems.isEmpty {
                ContentUnavailableView(
                    emptyTitle,
                    systemImage: emptySystemImage,
                    description: Text(emptyDescription)
                )
                .frame(maxWidth: .infinity, minHeight: 280)
            } else {
                SwiftUIShelfCollection(
                    items: renderedItems,
                    selectedIDs: interaction.selectedIDs,
                    primarySelectedID: interaction.primarySelectedID,
                    itemSize: CGSize(width: 324, height: ClipboardSidePanelMetrics.rowHeight),
                    spacing: 6,
                    direction: .vertical,
                    previewedID: interaction.previewedID,
                    previewArrowEdge: .trailing,
                    onPreviewDismiss: { id in
                        dismissPreparedPreview(for: id)
                    },
                    isSelectable: { _ in true },
                    content: { item, isSelected in
                        ClipboardSidePanelListRow(
                            item: item,
                            imageDataProvider: store.imageData,
                            linkMetadataProvider: { item in
                                await store.enrichLinkPreviewMetadataIfNeeded(for: item)
                            },
                            isSelected: isSelected,
                            timestampReference: timestampReference,
                            defaultPasteFormat: store.defaultPasteFormat,
                            onPaste: { format in
                                pasteItem(item, format: format)
                            },
                            onCopy: { format in
                                copyItem(item, format: format)
                            },
                            onPin: { pinboardID in
                                store.pinItem(item.id, to: pinboardID)
                            },
                            onUnpin: { pinboardID in
                                store.removeItem(item.id, fromPinboard: pinboardID)
                            },
                            onScreenPin: {
                                Task { @MainActor in
                                    ScreenPinController.shared.pin(
                                        await store.hydratedItem(for: item)
                                    )
                                }
                            },
                            onRename: {
                                renameItem(item)
                            },
                            onEdit: {
                                editTextItem(item)
                            },
                            onDelete: {
                                deleteItem(item)
                            },
                            pinboards: store.userPinboards
                        )
                        .frame(width: 324, height: ClipboardSidePanelMetrics.rowHeight)
                    },
                    previewContent: { item in
                        guard let preparedPreview,
                              preparedPreview.item.id == item.id else {
                            return AnyView(EmptyView())
                        }
                        return AnyView(
                            ShelfExpandedPreview(
                                preparedPreview: preparedPreview,
                                maxWidth: ClipboardSidePanelMetrics.previewMaxWidth,
                                onDismiss: {
                                    dismissPreparedPreview()
                                },
                                onMove: moveSelection,
                                onTextInput: beginSearch
                            )
                        )
                    },
                    dragItemProvider: { item in
                        PinboardItemDragPayload.itemProvider(
                            for: item,
                            hydrate: store.hydratedItem
                        )
                    },
                    onSelect: { id in
                        guard let item = renderedItems.first(where: { $0.id == id }) else { return }
                        selectItem(item)
                    },
                    onDoubleClick: { id in
                        guard let item = renderedItems.first(where: { $0.id == id }) else { return }
                        pasteItem(item, format: store.defaultPasteFormat)
                    },
                    onLastItemAppear: {
                        loadNextSidePage()
                    }
                )
            }

        }
        .padding(.vertical, 10)
        .overlay(alignment: .bottom) {
            if showsUndoDeleteBanner {
                ClipboardUndoDeleteBanner(
                    onUndo: undoLastDeletion,
                    onDismiss: dismissUndoDeleteBanner
                )
                .padding(.bottom, 6)
                .transition(.opacity.combined(with: .move(edge: .bottom)))
            }
        }
    }

    private var queryState: ClipboardSidePanelQueryState {
        ClipboardSidePanelQueryState(
            dataRevision: store.dataRevision,
            queryRevision: store.queryRevision,
            scope: sideScope,
            searchQuery: store.searchQuery,
            contentTypeFilter: store.contentTypeFilter,
            sourceAppFilter: store.sourceAppFilter,
            deviceFilter: store.deviceFilter,
            dateFilter: store.dateFilter,
            pasteStackRevision: store.pasteStackItems.count
        )
    }

    private var renderedItems: [ClipboardItem] {
        ClipboardPanelHistoryAvailability.visibleItems(
            paging.items,
            scope: sideScope,
            errorMessage: store.historyQueryErrorMessage
        )
    }

    private var selectedItemsInDisplayOrder: [ClipboardItem] {
        let ids = interaction.selectedIDs
        guard !ids.isEmpty else {
            return interaction.primarySelectedID.flatMap { id in renderedItems.first { $0.id == id } }.map { [$0] } ?? []
        }
        return renderedItems.filter { ids.contains($0.id) }
    }

    private var effectivePinned: Bool {
        pinnedState ?? isPinned
    }

    private func setPinned(_ value: Bool) {
        pinnedState = value
        isPinned = value
    }

    private var hasSearchText: Bool {
        !store.searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var sourceAppSuggestions: [String] {
        store.sourceAppSuggestions(matching: store.searchQuery, limit: 3)
    }

    private var shouldShowSourceAppSuggestions: Bool {
        isSearchFocused
            && hasSearchText
            && !sourceAppSuggestions.isEmpty
    }

    private var emptyTitle: String {
        if sideScope != .pasteStack, let error = store.historyQueryErrorMessage {
            return error
        }
        if sideScope == .pasteStack {
            return localized("action.paste_stack_is_empty")
        }
        if isEmptyBecauseOfSearchOrFilters {
            return localized("label.no_matching_items")
        }
        if let category = currentSmartCategory {
            return localized("format.empty_smart_collection_title", localized(category.displayName))
        }
        if case .pinboard = sideScope {
            return localized("label.pinboard_is_empty")
        }
        return localized("label.no_clipboard_items")
    }

    private var emptySystemImage: String {
        if sideScope != .pasteStack, store.historyQueryErrorMessage != nil {
            return "exclamationmark.triangle"
        }
        if sideScope == .pasteStack {
            return "tray"
        }
        if isEmptyBecauseOfSearchOrFilters {
            return "magnifyingglass"
        }
        if let category = currentSmartCategory {
            return category.systemImageName
        }
        if case .pinboard = sideScope {
            return "pin"
        }
        return "doc.on.clipboard"
    }

    private var emptyDescription: String {
        if sideScope != .pasteStack, store.historyQueryErrorMessage != nil {
            return ""
        }
        if sideScope == .pasteStack {
            return store.isPasteStackActive ? localized("message.new_copies_will_appear_here") : localized("message.start_collecting_copied_items")
        }
        if isEmptyBecauseOfSearchOrFilters {
            return localized("message.no_matching_items_try_another_search_or_clear_filters")
        }
        if currentSmartCategory != nil {
            return localized("message.copy_matching_content_or_drag_items_here")
        }
        if case .pinboard = sideScope {
            return localized("message.pin_items_or_drag_them_here")
        }
        return localized("message.copy_text_links_images_or_files_to")
    }

    private var isEmptyBecauseOfSearchOrFilters: Bool {
        hasSearchText || store.hasActiveFilters
    }

    private var currentSmartCategory: SmartPinboardCategory? {
        guard case .pinboard(let id) = sideScope else { return nil }
        return SmartPinboardCategory.allCases.first { category in
            store.smartPinboard(for: category)?.id == id
        }
    }

    private func refreshSideItems() {
        let queryID = queryState
        sidePageTask?.cancel()
        isLoadingSidePage = sideScope != .pasteStack
        sidePageTask = Task { @MainActor in
            do {
                let result = try await store.filteredItemsPageAndCount(
                    for: sideScope,
                    offset: 0,
                    limit: ClipboardPanelHistoryLoadingPolicy.initialPageSize
                )
                guard !Task.isCancelled, queryID == queryState else { return }
                isLoadingSidePage = false
                paging.reset(
                    with: result.items,
                    totalCount: result.totalCount,
                    queryID: queryID
                )
                interaction.replaceItems(
                    result.items,
                    storeSelectedIDs: store.selectedItemIDs,
                    storePrimarySelectedID: store.selectedItemID
                )
            } catch {
                guard !Task.isCancelled, queryID == queryState else { return }
                isLoadingSidePage = false
                paging.reset(with: [], totalCount: 0, queryID: queryID)
                interaction.replaceItems([])
                store.recordHistoryQueryError(error)
            }
            sidePageTask = nil
        }
    }

    private func loadNextSidePage() {
        guard !isLoadingSidePage, paging.canLoadMore else { return }
        let queryID = queryState
        guard let request = paging.nextPageRequest(for: queryID) else { return }
        let totalCount = paging.totalCount
        isLoadingSidePage = true
        sidePageTask = Task { @MainActor in
            do {
                let page = try await store.filteredItemsPageAsync(
                    for: sideScope,
                    offset: request.offset,
                    limit: request.limit
                )
                guard !Task.isCancelled, queryID == queryState else { return }
                isLoadingSidePage = false
                guard !page.isEmpty else { return }
                guard paging.append(
                    page,
                    totalCount: totalCount,
                    for: request,
                    currentQueryID: queryState
                ) else { return }
                interaction.replaceItems(
                    paging.items,
                    storeSelectedIDs: store.selectedItemIDs,
                    storePrimarySelectedID: store.selectedItemID
                )
            } catch {
                guard !Task.isCancelled, queryID == queryState else { return }
                isLoadingSidePage = false
                paging.reset(with: [], totalCount: 0, queryID: queryID)
                interaction.replaceItems([])
                store.recordHistoryQueryError(error)
            }
            sidePageTask = nil
        }
    }

    private func setSideScope(_ scope: PasteScope) {
        if sideScope != scope {
            dismissPreparedPreview()
            sideScope = scope
        }
    }

    private func cyclePinboard(_ direction: PinboardCycleDirection) {
        guard let destination = PinboardCycleSelection.destination(
            from: sideScope,
            pinboardIDs: store.userPinboards.map(\.id),
            direction: direction
        ) else { return }
        setSideScope(destination)
    }

    private func isSmartCategorySelected(_ category: SmartPinboardCategory) -> Bool {
        guard let pinboard = store.smartPinboard(for: category) else { return false }
        return sideScope == .pinboard(pinboard.id)
    }

    private func selectSmartCategory(_ category: SmartPinboardCategory) {
        let pinboard = store.syncSmartPinboard(for: category)
        setSideScope(.pinboard(pinboard.id))
    }

    private func reorderCollection(
        _ source: ClipboardCollectionID,
        relativeTo target: ClipboardCollectionID,
        afterTarget: Bool
    ) -> Bool {
        store.moveCollection(source, relativeTo: target, afterTarget: afterTarget)
    }

    private func moveCollection(
        _ collection: ClipboardCollectionID,
        in visibleOrder: [ClipboardCollectionID],
        by offset: Int
    ) {
        guard let sourceIndex = visibleOrder.firstIndex(of: collection) else { return }
        let destinationIndex = sourceIndex + offset
        guard visibleOrder.indices.contains(destinationIndex) else { return }
        _ = store.moveCollection(
            collection,
            relativeTo: visibleOrder[destinationIndex],
            afterTarget: offset > 0
        )
    }

    private func dropItems(
        _ payloads: [PinboardItemDragPayload],
        into target: SidePanelCollectionDropTarget
    ) -> Bool {
        let ids = droppedItemIDs(from: payloads)
        guard !ids.isEmpty else { return false }

        switch target {
        case .history:
            setSideScope(.history)
            return true
        case .smartCategory(let category):
            guard ids.contains(where: { id in
                store.item(withID: id).map(category.matches) == true
            }) else {
                return false
            }
            selectSmartCategory(category)
            return true
        case .pinboard(let pinboardID):
            store.pinItems(ids, to: pinboardID)
            setSideScope(.pinboard(pinboardID))
            return true
        }
    }

    private func clearFilter(_ descriptor: ClipboardFilterDescriptor) {
        dismissPreparedPreview()
        switch descriptor.kind {
        case .contentType:
            store.contentTypeFilter = nil
        case .sourceApp:
            store.sourceAppFilter = nil
        case .device:
            store.deviceFilter = nil
        case .date:
            store.dateFilter = .any
        }
        refreshSideItems()
    }

    private func droppedItemIDs(from payloads: [PinboardItemDragPayload]) -> [UUID] {
        var seen = Set<UUID>()
        return payloads.flatMap(\.ids).filter { seen.insert($0).inserted }
    }

    private func selectItem(_ item: ClipboardItem) {
        PasteBuddyMotion.performInstantSelection {
            interaction.select(item.id)
        }
        store.selectSingleItem(item.id)
        setSearchFocused(false)
    }

    private func selectSingleItem(_ id: UUID?, keepsPreviewOpen: Bool = false) {
        PasteBuddyMotion.performInstantSelection {
            interaction.selectSingle(id, keepsPreviewOpen: keepsPreviewOpen)
        }
        store.selectSingleItem(id)
    }

    private func setSearchFocused(_ isFocused: Bool) {
        isSearchFocused = isFocused
        isListFocused = !isFocused
    }

    private func moveSelection(_ direction: MoveCommandDirection) {
        switch direction {
        case .up, .left:
            selectOffset(-1)
        case .down, .right:
            selectOffset(1)
        @unknown default:
            break
        }
    }

    private func selectOffset(_ offset: Int) {
        let items = renderedItems
        guard !items.isEmpty else { return }
        let keepsPreviewOpen = interaction.previewedID != nil
        let currentID = interaction.primarySelectedID ?? interaction.selectedIDs.first
        let currentIndex = currentID.flatMap { id in items.firstIndex { $0.id == id } } ?? 0
        let nextIndex = min(max(currentIndex + offset, items.startIndex), items.index(before: items.endIndex))
        let nextItem = items[nextIndex]
        selectSingleItem(nextItem.id)
        if keepsPreviewOpen {
            prepareAndPresentPreview(for: nextItem)
        }
    }

    private func selectAllRenderedItems() {
        let items = fullyLoadedItemsForKeyboardSelection()
        let ids = Set(items.map(\.id))
        interaction.setSelectedIDs(ids)
        store.setSelectedItemIDs(
            ids,
            primaryID: items.first?.id,
            in: sideScope
        )
    }

    private func selectBoundaryItem(first: Bool) {
        let items = fullyLoadedItemsForKeyboardSelection()
        guard let item = first ? items.first : items.last else { return }
        selectSingleItem(item.id)
    }

    private func fullyLoadedItemsForKeyboardSelection() -> [ClipboardItem] {
        let items = store.filteredItems(for: sideScope)
        sidePageTask?.cancel()
        sidePageTask = nil
        isLoadingSidePage = false
        paging.reset(with: items, totalCount: items.count, queryID: queryState)
        interaction.replaceItems(
            items,
            storeSelectedIDs: store.selectedItemIDs,
            storePrimarySelectedID: store.selectedItemID
        )
        return items
    }

    private func openSelectedItem() -> Bool {
        guard let selectedID = interaction.primarySelectedID,
              let item = selectedItemsInDisplayOrder.first(where: { $0.id == selectedID }) ?? store.item(withID: selectedID),
              let url = item.openableURL else { return false }
        NSWorkspace.shared.open(url)
        return true
    }

    private var activeSelectedItem: ClipboardItem? {
        guard let selectedID = interaction.primarySelectedID else { return nil }
        return selectedItemsInDisplayOrder.first(where: { $0.id == selectedID }) ?? store.item(withID: selectedID)
    }

    private func renameActiveItem() {
        guard let item = activeSelectedItem else { return }
        renameItem(item)
    }

    private func renameItem(_ item: ClipboardItem) {
        guard let title = ClipboardItemTextPrompt.renameItem(currentTitle: item.title) else { return }
        store.renameItem(item.id, to: title)
    }

    @discardableResult
    private func editActiveTextItem() -> Bool {
        guard let item = activeSelectedItem, item.contentType == .text else { return false }
        editTextItem(item)
        return true
    }

    private func editTextItem(_ item: ClipboardItem) {
        guard item.contentType == .text,
              let text = ClipboardItemTextPrompt.editTextItem(currentText: item.payload.text ?? "") else { return }
        store.updateTextItem(item.id, to: text)
    }

    private func createTextItem() {
        guard let text = ClipboardItemTextPrompt.newTextItem() else { return }
        store.selectedScope = .history
        sideScope = .history
        let item = ClipboardItem(
            sourceAppName: "PasteBuddy",
            deviceName: PasteBuddyStore.defaultDeviceName,
            contentType: .text,
            title: text.singleLinePreview,
            payload: ClipboardPayload(text: text)
        )
        store.addCapturedItem(item)
    }

    private func handleKeyPress(_ keyPress: KeyPress) -> KeyPress.Result {
        let modifiers = keyPress.modifiers

        if keyPress.key == .space, modifiers.isEmpty, !isSearchFocused {
            toggleSelectedItemPreview()
            return .handled
        }

        if keyPress.key == .return {
            if modifiers.isEmpty {
                pasteSelected(format: store.defaultPasteFormat)
                return .handled
            }
            if modifiers == .shift {
                pasteSelected(format: .plainText)
                return .handled
            }
        }

        if modifiers == .command, !isSearchFocused {
            switch keyPress.characters.lowercased() {
            case "a":
                selectAllRenderedItems()
                return .handled
            case "o":
                if openSelectedItem() {
                    return .handled
                }
            case "r":
                renameActiveItem()
                return .handled
            case "e":
                if editActiveTextItem() {
                    return .handled
                }
            case "n":
                createTextItem()
                return .handled
            default:
                break
            }

            if keyPress.key == .upArrow {
                selectBoundaryItem(first: true)
                return .handled
            }
            if keyPress.key == .downArrow {
                selectBoundaryItem(first: false)
                return .handled
            }
        }

        if modifiers == .command, keyPress.characters.lowercased() == "f" {
            setSearchFocused(true)
            return .handled
        }


        if ClipboardPanelSearchInput.accepts(modifiers), !isSearchFocused, beginSearch(with: keyPress.characters) {
            return .handled
        }

        return .ignored
    }

    private func handlePanelArrowKey(_ request: ClipboardPanelArrowKeyRequest) {
        guard !isSearchFocused, interaction.previewedID == nil else { return }
        if let boundary = request.command.boundary {
            selectBoundaryItem(first: boundary == .first)
            request.markHandled()
            return
        }
        if request.command.extendsSelection {
            interaction.extendSelection(by: request.command.offset)
            store.setSelectedItemIDs(
                interaction.selectedIDs,
                primaryID: interaction.primarySelectedID,
                in: sideScope
            )
        } else {
            selectOffset(request.command.offset)
        }
        request.markHandled()
    }

    private func beginSearch(with characters: String) -> Bool {
        guard ClipboardPanelSearchInput.accepts(characters) else { return false }
        dismissPreparedPreview()
        store.searchQuery += characters
        setSearchFocused(true)
        return true
    }

    private func toggleSelectedItemPreview() {
        guard let item = selectedItemsInDisplayOrder.first else { return }
        setSearchFocused(false)
        if interaction.previewedID == item.id {
            dismissPreparedPreview()
        } else {
            selectSingleItem(item.id)
            prepareAndPresentPreview(for: item)
        }
    }

    private func prepareAndPresentPreview(for item: ClipboardItem) {
        dismissPreparedPreview()
        let requestID = UUID()
        previewRequestID = requestID
        Task { @MainActor in
            let prepared = await ClipboardPreparedPreview.prepare(
                item: item,
                hydrateItem: store.hydratedItem
            )
            guard !Task.isCancelled,
                  prepared.canPresent(
                    requestID: requestID,
                    currentRequestID: previewRequestID,
                    selectedItemID: interaction.primarySelectedID
                  ) else { return }
            preparedPreview = prepared
            interaction.presentPreview(for: item.id)
        }
    }

    private func dismissPreparedPreview(for id: UUID? = nil) {
        guard id == nil || interaction.previewedID == id else { return }
        interaction.dismissPreview(for: id)
        previewRequestID = nil
        preparedPreview = nil
    }

    private func copyCommandItemProviders() -> [NSItemProvider] {
        ClipboardPanelCopyCoordinator.itemProviders(
            for: selectedItemsInDisplayOrder,
            sourceWindow: NSApp.keyWindow
        ) { item in
            await store.hydratedItem(for: item)
        }
    }

    private func deleteItem(_ item: ClipboardItem) {
        dismissPreparedPreview()
        store.removeItems([item.id])
        presentUndoDeleteBanner()
    }

    private func deleteSelectedItems() -> Bool {
        let items = selectedItemsInDisplayOrder
        guard !items.isEmpty else { return false }
        dismissPreparedPreview()
        store.removeItems(items.map(\.id))
        presentUndoDeleteBanner()
        return true
    }

    private func undoLastDeletion() {
        store.undoLastDeletion()
        dismissUndoDeleteBanner()
    }

    private func presentUndoDeleteBanner() {
        undoBannerHideTask?.cancel()
        showsUndoDeleteBanner = true
        undoBannerHideTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(10))
            guard !Task.isCancelled else { return }
            showsUndoDeleteBanner = false
        }
    }

    private func dismissUndoDeleteBanner() {
        undoBannerHideTask?.cancel()
        undoBannerHideTask = nil
        showsUndoDeleteBanner = false
    }

    private func reloadHistory() {
        Task { @MainActor in
            await reloadClipboardHistory()
            refreshSideItems()
        }
    }

    private func pasteSelected(format: PasteFormat) {
        let items = selectedItemsInDisplayOrder
        guard !items.isEmpty else { return }
        let shouldDismissBeforePaste = !effectivePinned
        let request = ClipboardPanelPasteGate.begin()
        Task { @MainActor in
            let result: DirectPasteResult? = await ClipboardShelfDirectPasteCoordinator.runAfterImmediateDismissal(
                dismissBeforePaste: shouldDismissBeforePaste,
                dismiss: onDismissImmediately
            ) {
                let hydratedItems = await store.hydratedItems(for: items)
                guard ClipboardPanelPasteGate.shouldPaste(request) else { return nil }
                return await directPasteItems(hydratedItems, format)
            }
            if let result {
                store.recordDirectPasteResult(result)
            }
        }
    }

    private func pasteItem(_ item: ClipboardItem, format: PasteFormat) {
        selectSingleItem(item.id)
        let shouldDismissBeforePaste = !effectivePinned
        let request = ClipboardPanelPasteGate.begin()
        Task { @MainActor in
            let result: DirectPasteResult? = await ClipboardShelfDirectPasteCoordinator.runAfterImmediateDismissal(
                dismissBeforePaste: shouldDismissBeforePaste,
                dismiss: onDismissImmediately
            ) {
                let hydratedItem = await store.hydratedItem(for: item)
                guard ClipboardPanelPasteGate.shouldPaste(request) else { return nil }
                return await directPasteItem(hydratedItem, format)
            }
            if let result {
                store.recordDirectPasteResult(result)
            }
        }
    }

    private func copyItem(_ item: ClipboardItem, format: PasteFormat) {
        let sourceWindow = NSApp.keyWindow
        Task { @MainActor in
            let hydratedItem = await store.hydratedItem(for: item)
            ClipboardPanelCopyCoordinator.copy(
                hydratedItem,
                format: format,
                sourceWindow: sourceWindow
            )
        }
    }

    private func copySelectedItems() {
        let items = selectedItemsInDisplayOrder
        guard !items.isEmpty else { return }
        let sourceWindow = NSApp.keyWindow
        let request = ClipboardPanelCopyGate.begin()
        Task { @MainActor in
            let hydratedItems = await store.hydratedItems(for: items)
            guard ClipboardPanelCopyGate.shouldWrite(request) else { return }
            ClipboardPanelCopyCoordinator.copy(hydratedItems, sourceWindow: sourceWindow)
        }
    }

    private func handleExitCommand() {
        if isSearchFocused {
            if store.sourceAppFilter != nil {
                store.clearSourceAppFilter()
                refreshSideItems()
                setSearchFocused(true)
                return
            }
            if !store.searchQuery.isEmpty {
                store.searchQuery = ""
                refreshSideItems()
            }
            setSearchFocused(false)
            return
        }
        if interaction.previewedID != nil {
            dismissPreparedPreview()
            return
        }
        onDismiss()
    }

    private func localized(_ key: String) -> String {
        NSLocalizedString(key, comment: "")
    }

    private func localized(_ key: String, _ arguments: CVarArg...) -> String {
        String(
            format: NSLocalizedString(key, comment: ""),
            locale: Locale.current,
            arguments: arguments
        )
    }

}

private struct ClipboardSidePanelListRow: View {
    let item: ClipboardItem
    let imageDataProvider: @MainActor (ClipboardItem) async -> Data?
    let linkMetadataProvider: @MainActor (ClipboardItem) async -> Void
    let isSelected: Bool
    let timestampReference: Date
    let defaultPasteFormat: PasteFormat
    let onPaste: (PasteFormat) -> Void
    let onCopy: (PasteFormat) -> Void
    let onPin: (UUID) -> Void
    let onUnpin: (UUID) -> Void
    let onScreenPin: () -> Void
    let onRename: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void
    let pinboards: [Pinboard]

    @State private var isHovered = false

    var body: some View {
        let formatter = HistoryCardTimestampFormatter(
            now: { timestampReference }
        )
        let timestamp = HistoryCardTimestampAdapter.presentation(
            for: item.createdAt,
            formatter: formatter
        )

        HStack(spacing: 10) {
            SourceApplicationIconBadge(item: item, size: ClipboardSidePanelMetrics.thumbnailSize)
                .frame(width: ClipboardSidePanelMetrics.thumbnailSize, height: ClipboardSidePanelMetrics.thumbnailSize)

            ClipboardSidePanelContentPreview(
                item: item,
                imageDataProvider: imageDataProvider,
                linkMetadataProvider: linkMetadataProvider
            )

            Spacer(minLength: 8)

            Text(timestamp.visibleText)
                .font(.system(size: 11, weight: .regular))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .layoutPriority(1)

            Menu {
                rowActionMenu
            } label: {
                Label("label.item_actions", systemImage: "ellipsis.circle")
                    .labelStyle(.iconOnly)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Circle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel(NSLocalizedString("label.item_actions", comment: ""))
        }
        .padding(.horizontal, 10)
        .frame(height: ClipboardSidePanelMetrics.rowHeight)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.1) : Color.primary.opacity(isHovered ? 0.045 : 0))
        }
        .overlay {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isSelected ? Color.accentColor.opacity(0.1) : Color.clear, lineWidth: 1)
        }
        .onHover { isHovered = $0 }
        .contextMenu {
            rowActionMenu
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("clipboard-side-panel-row-\(item.id.uuidString)")
        .accessibilityLabel(
            "\(item.title), \(NSLocalizedString(item.presentationContentType.displayName, comment: "")), \(timestamp.accessibilityText)"
        )
        .accessibilityValue(NSLocalizedString(isSelected ? "state.selected" : "label.not_selected", comment: ""))
        .accessibilityHint(NSLocalizedString("message.press_space_to_preview_press_return_to", comment: ""))
    }

    @ViewBuilder
    private var rowActionMenu: some View {
        Button("action.paste") {
            onPaste(defaultPasteFormat)
        }
        Button("action.paste_as_plain_text") {
            onPaste(.plainText)
        }
        Button("action.copy") {
            onCopy(.original)
        }
        Button("action.copy_as_plain_text") {
            onCopy(.plainText)
        }
        if let url = item.openableURL {
            Button("action.open") {
                NSWorkspace.shared.open(url)
            }
        }
        Divider()
        Button("action.rename") {
            onRename()
        }
        if item.contentType == .text {
            Button("action.edit") {
                onEdit()
            }
        }
        Divider()
        Button("action.pin_to_screen") {
            onScreenPin()
        }
        Menu("action.pin") {
            ForEach(pinboards) { pinboard in
                let isPinned = pinboard.itemIDs.contains(item.id)
                Button {
                    if isPinned {
                        onUnpin(pinboard.id)
                    } else {
                        onPin(pinboard.id)
                    }
                } label: {
                    Label {
                        Text(pinboard.name)
                    } icon: {
                        if isPinned {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        }
        Button("action.delete", role: .destructive) {
            onDelete()
        }
    }
}

private struct ClipboardSidePanelContentPreview: View {
    let item: ClipboardItem
    let imageDataProvider: @MainActor (ClipboardItem) async -> Data?
    let linkMetadataProvider: @MainActor (ClipboardItem) async -> Void

    var body: some View {
        if item.presentationContentType == .image, item.payload.hasImageAsset {
            ClipboardSidePanelImagePreview(item: item, imageDataProvider: imageDataProvider)
        } else {
            HStack(spacing: 10) {
                if item.presentationContentType == .url, item.visualPreview.prefersImageThumbnail {
                    ClipboardSidePanelImagePreview(item: item, imageDataProvider: imageDataProvider)
                }
                Text(primaryText)
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .task(id: item.id) {
                guard item.presentationContentType == .url,
                      !item.visualPreview.prefersImageThumbnail else { return }
                await linkMetadataProvider(item)
            }
        }
    }

    private var primaryText: String {
        (item.presentationContentType == .url ? nonEmpty(item.visualPreview.headline) : nil)
            ?? nonEmpty(item.visualPreview.body)
            ?? nonEmpty(item.summary)
            ?? NSLocalizedString(item.presentationContentType.displayName, comment: "")
    }

    private func nonEmpty(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

private struct ClipboardSidePanelImagePreview: View {
    let item: ClipboardItem
    let imageDataProvider: @MainActor (ClipboardItem) async -> Data?

    var body: some View {
        let previewSize = ClipboardImageCache.fittedDisplaySize(
            for: ClipboardImageCache.imageSize(for: item),
            within: CGSize(width: 58, height: 40)
        )

        ClipboardImageThumbnailView(
            item: item,
            imageDataProvider: imageDataProvider,
            tint: item.presentationContentType.shelfTint,
            contentMode: .fit,
            placeholderIconSize: 18
        )
        .frame(width: previewSize.width, height: previewSize.height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(.primary.opacity(0.08), lineWidth: 1)
        }
    }
}
