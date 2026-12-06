import CoreTransferable
import PasteBuddyCore
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if canImport(AppKit)
import AppKit
#endif
import UniformTypeIdentifiers
#if os(iOS) && canImport(VisionKit)
import VisionKit
#endif

public struct MobileClipboardBrowserView: View {
    @Bindable private var store: PasteBuddyStore
    private let irohSync: IrohClipboardSyncService?
    @State private var sharingRoute: MobilePinboardSharingRoute?
    @State private var previewRoute: MobilePreviewRoute?
    @State private var renameRoute: MobileItemActionRoute?
    @State private var editRoute: MobileItemActionRoute?
    @State private var showsUndoDeleteBanner = false
    @State private var pinboardEditorRoute: MobilePinboardEditorRoute?
    @State private var showsNewTextEditor = false
    @State private var isSearchPresented = false
    @State private var isSelectingItems = false
    @State private var batchSelectedItemIDs: Set<UUID> = []
    @State private var deletedItemCount = 1
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    public init(store: PasteBuddyStore, irohSync: IrohClipboardSyncService? = nil) {
        self.store = store
        self.irohSync = PasteBuddyFeatureAvailability.irohClipboardSync ? irohSync : nil
    }

    public var body: some View {
        NavigationSplitView {
            List(selection: scopeBinding) {
                Section("label.library") {
                    Label("label.history", systemImage: "clock.arrow.circlepath")
                        .tag(PasteScope.history)
                    Label("action.paste_stack", systemImage: "tray")
                        .tag(PasteScope.pasteStack)
                }

                Section {
                    ForEach(store.userPinboards) { pinboard in
                        pinboardLabel(pinboard)
                            .contextMenu {
                                Button {
                                    pinboardEditorRoute = MobilePinboardEditorRoute(id: UUID(), pinboardID: pinboard.id)
                                } label: {
                                    Label("action.rename", systemImage: "pencil")
                                }

                                Button(role: .destructive) {
                                    store.deletePinboard(pinboard.id)
                                } label: {
                                    Label("action.delete", systemImage: "trash")
                                }
                            }
                    }
                    .onMove { offsets, destination in
                        store.load()
                        store.moveUserPinboards(fromOffsets: offsets, toOffset: destination)
                    }

                    Button {
                        pinboardEditorRoute = MobilePinboardEditorRoute(id: UUID(), pinboardID: nil)
                    } label: {
                        Label("label.new_pinboard", systemImage: "plus")
                    }
                } header: {
                    HStack {
                        Text("label.pinboards")
                        Spacer()
                        #if os(iOS)
                        EditButton()
                        #endif
                    }
                }

                Section("label.setup") {
                    if let irohSync {
                        NavigationLink {
                            MobileIrohClipboardSyncView(store: store, irohSync: irohSync)
                                .navigationTitle("label.iroh_clipboard_sync")
                        } label: {
                            Label("label.iroh_clipboard_sync", systemImage: irohSync.connectionState.isConnected ? "bolt.horizontal.circle.fill" : "bolt.horizontal.circle")
                        }
                    }

                    NavigationLink {
                        MobileOnboardingGuidanceView(report: store.mobileGuidanceReport)
                            .navigationTitle("label.mobile_setup")
                    } label: {
                        Label("label.mobile_setup", systemImage: store.mobileGuidanceReport.needsUserAction ? "exclamationmark.circle" : "checkmark.circle")
                    }
                    Text(store.mobileGuidanceReport.summary)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("brand.pastebuddy")
        } content: {
            VStack(spacing: 0) {
                if usesCompactTimeline {
                    compactSelectionHeader
                }
                if !usesCompactTimeline || isSearchPresented || !store.searchQuery.isEmpty {
                    MobileCompactSearchBar(
                        query: $store.searchQuery,
                        isPresented: $isSearchPresented,
                        showsCancel: usesCompactTimeline,
                        filterSummaries: usesCompactTimeline ? store.activeFilterSummaries : [],
                        onClearFilter: { kind in store.clearFilter(kind) }
                    )
                }
                if usesCompactTimeline && isSearchPresented {
                    MobileFilterSuggestionRow(store: store)
                }
                if !usesCompactTimeline || (!isSearchPresented && store.searchQuery.isEmpty) {
                    MobileActiveFilterBar(store: store)
                }

                Group {
                    if usesCompactTimeline {
                        MobileClipboardTimelineGrid(
                            items: store.filteredItems,
                            selectedItemID: store.selectedItemID,
                            pinboards: store.snapshot.pinboards,
                            selectedScope: store.selectedScope,
                            isSelectionMode: isSelectingItems,
                            batchSelectedItemIDs: batchSelectedItemIDs,
                            imageDataProvider: store.imageData,
                            linkMetadataProvider: { item in
                                await store.enrichLinkPreviewMetadataIfNeeded(for: item)
                            },
                            onSelect: { item in
                                if isSelectingItems {
                                    toggleBatchSelection(item)
                                } else {
                                    store.selectSingleItem(item.id)
                                }
                            },
                            onPreview: { item in
                                previewRoute = MobilePreviewRoute(id: item.id)
                            },
                            onCopy: { item, format in
                                MobilePasteboardWriter.copy(item, format: format)
                            },
                            onRename: { item in
                                renameRoute = MobileItemActionRoute(id: item.id)
                            },
                            onEdit: { item in
                                editRoute = MobileItemActionRoute(id: item.id)
                            },
                            onPin: { item, pinboardID in
                                store.pinItem(item.id, to: pinboardID)
                            },
                            onUnpin: { item, pinboardID in
                                store.removeItem(item.id, fromPinboard: pinboardID)
                            },
                            onDelete: deleteItem
                        )
                    } else {
                        List(store.filteredItems, selection: itemSelectionBinding) { item in
                    MobileClipboardItemRow(item: item)
                        .tag(Optional(item.id))
                        .draggable(MobilePinboardItemDragPayload(ids: [item.id]))
                        .contextMenu {
                            Button {
                                previewRoute = MobilePreviewRoute(id: item.id)
                            } label: {
                                Label("label.preview", systemImage: "rectangle.expand.vertical")
                            }

                            Button {
                                MobilePasteboardWriter.copy(item)
                            } label: {
                                Label("action.copy", systemImage: "doc.on.doc")
                            }

                            Button {
                                MobilePasteboardWriter.copy(item, format: .plainText)
                            } label: {
                                Label("action.copy_plain_text", systemImage: "textformat")
                            }

                            Button {
                                renameRoute = MobileItemActionRoute(id: item.id)
                            } label: {
                                Label("action.rename", systemImage: "pencil")
                            }

                            if item.contentType == .text {
                                Button {
                                    editRoute = MobileItemActionRoute(id: item.id)
                                } label: {
                                    Label("action.edit", systemImage: "square.and.pencil")
                                }
                            }

                            if !store.snapshot.pinboards.isEmpty {
                                Divider()
                                Menu {
                                    ForEach(store.snapshot.pinboards) { pinboard in
                                        Button(pinboard.name) {
                                            store.pinItem(item.id, to: pinboard.id)
                                        }
                                    }
                                } label: {
                                    Label("action.pin_to_pinboard", systemImage: "pin")
                                }
                            }

                            if case .pinboard(let pinboardID) = store.selectedScope {
                                Button(role: .destructive) {
                                    store.removeItem(item.id, fromPinboard: pinboardID)
                                } label: {
                                    Label("action.remove_from_pinboard", systemImage: "pin.slash")
                                }
                            }

                            Divider()
                            Button(role: .destructive) {
                                deleteItem(item)
                            } label: {
                                Label("action.delete", systemImage: "trash")
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                deleteItem(item)
                            } label: {
                                Label("action.delete", systemImage: "trash")
                            }

                            Button {
                                MobilePasteboardWriter.copy(item)
                            } label: {
                                Label("action.copy", systemImage: "doc.on.doc")
                            }
                        }
                }
                    }
                }
                .overlay(alignment: .bottom) {
                    if showsUndoDeleteBanner, store.canUndoDelete {
                        HStack(spacing: 10) {
                            Text(deletedItemCount == 1
                                 ? String(localized: "message.clipboard_item_deleted")
                                 : String(format: NSLocalizedString("format.clipboard_items_deleted", comment: ""), deletedItemCount))
                                .lineLimit(1)
                            Button("action.undo_delete") {
                                store.undoLastDeletion()
                                showsUndoDeleteBanner = false
                            }
                            .foregroundStyle(Color.accentColor)
                        }
                        .font(.caption.weight(.medium))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 9)
                        .background(.regularMaterial, in: Capsule())
                        .shadow(radius: 4, y: 2)
                        .padding(.bottom, 8)
                    }
                }
            }
            .safeAreaInset(edge: .bottom) {
                if usesCompactTimeline {
                    if isSelectingItems {
                        compactBatchActionToolbar
                    } else {
                        compactBottomToolbar
                    }
                }
            }
            .navigationTitle(usesCompactTimeline ? "" : navigationTitle)
            .onChange(of: usesCompactTimeline) { _, isCompact in
                if isCompact && !store.searchQuery.isEmpty {
                    isSearchPresented = true
                }
            }
            .onChange(of: store.filteredItems.map(\.id)) { _, visibleItemIDs in
                batchSelectedItemIDs.formIntersection(visibleItemIDs)
            }
            #if canImport(UIKit)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItemGroup {
                    if usesCompactTimeline {
                        Menu {
                            Menu("label.filters") {
                                Picker("label.type", selection: $store.contentTypeFilter) {
                                    Text("label.any_type").tag(nil as ClipboardContentType?)
                                    ForEach(ClipboardContentType.allCases) { type in
                                        Text(type.displayName).tag(Optional(type))
                                    }
                                }
                                Picker("label.date", selection: $store.dateFilter) {
                                    ForEach(ClipboardDateFilter.allCases) { filter in
                                        Text(filter.displayName).tag(filter)
                                    }
                                }
                                Picker("label.source_app", selection: $store.sourceAppFilter) {
                                    Text("label.any_app").tag(nil as String?)
                                    ForEach(store.availableSourceApps, id: \.self) { app in
                                        Text(app).tag(Optional(app))
                                    }
                                }
                                Picker("label.device", selection: $store.deviceFilter) {
                                    Text("label.any_device").tag(nil as String?)
                                    ForEach(store.availableDevices, id: \.self) { device in
                                        Text(device).tag(Optional(device))
                                    }
                                }
                                Button("action.clear_filters") {
                                    store.clearFilters()
                                }
                                .disabled(!store.hasActiveFilters)
                            }
                            if let selectedItem {
                                Button {
                                    previewRoute = MobilePreviewRoute(id: selectedItem.id)
                                } label: {
                                    Label("label.full_screen_preview", systemImage: "rectangle.expand.vertical")
                                }
                            }
                            if case .pinboard(let pinboardID) = store.selectedScope {
                                Button {
                                    sharingRoute = MobilePinboardSharingRoute(id: pinboardID)
                                } label: {
                                    Label("action.share_pinboard", systemImage: "person.2.badge.plus")
                                }
                            }
                        } label: {
                            Label("label.more_actions", systemImage: "ellipsis.circle")
                        }
                    } else {
                        Menu {
                        Picker("label.type", selection: $store.contentTypeFilter) {
                            Text("label.any_type").tag(nil as ClipboardContentType?)
                            ForEach(ClipboardContentType.allCases) { type in
                                Text(type.displayName).tag(Optional(type))
                            }
                        }
                        Picker("label.date", selection: $store.dateFilter) {
                            ForEach(ClipboardDateFilter.allCases) { filter in
                                Text(filter.displayName).tag(filter)
                            }
                        }
                        Button("action.clear_filters") {
                            store.clearFilters()
                        }
                        .disabled(!store.hasActiveFilters)

                        Picker("label.source_app", selection: $store.sourceAppFilter) {
                            Text("label.any_app").tag(nil as String?)
                            ForEach(store.availableSourceApps, id: \.self) { app in
                                Text(app).tag(Optional(app))
                            }
                        }

                        Picker("label.device", selection: $store.deviceFilter) {
                            Text("label.any_device").tag(nil as String?)
                            ForEach(store.availableDevices, id: \.self) { device in
                                Text(device).tag(Optional(device))
                            }
                        }
                    } label: {
                        Label("label.filters", systemImage: "line.3.horizontal.decrease.circle")
                    }

                    Button {
                        addCurrentClipboard()
                    } label: {
                        Label("action.add_current_clipboard", systemImage: "plus.rectangle.on.rectangle")
                    }

                    if let selectedItem {
                        Button {
                            previewRoute = MobilePreviewRoute(id: selectedItem.id)
                        } label: {
                            Label("label.full_screen_preview", systemImage: "rectangle.expand.vertical")
                        }
                    }

                    if case .pinboard(let pinboardID) = store.selectedScope {
                        Button {
                            sharingRoute = MobilePinboardSharingRoute(id: pinboardID)
                        } label: {
                            Label("action.share_pinboard", systemImage: "person.2.badge.plus")
                        }
                    }
                    }
                }
            }
        } detail: {
            if let selectedItem {
                MobileClipboardItemDetailView(item: selectedItem, imageDataProvider: store.imageData)
            } else {
                ContentUnavailableView("label.select_an_item", systemImage: "doc.on.clipboard")
            }
        }
        .sheet(item: $sharingRoute) { route in
            MobilePinboardSharingView(store: store, pinboardID: route.id)
        }
        .sheet(item: $renameRoute) { route in
            if let item = clipboardItem(for: route.id) {
                MobileRenameItemView(item: item) { title in
                    store.renameItem(item.id, to: title)
                }
            }
        }
        .sheet(item: $editRoute) { route in
            if let item = clipboardItem(for: route.id) {
                MobileEditTextItemView(item: item) { text in
                    store.updateTextItem(item.id, to: text)
                }
            }
        }
        .sheet(item: $pinboardEditorRoute) { route in
            MobilePinboardEditorView(
                pinboard: route.pinboardID.flatMap { id in
                    store.userPinboards.first { $0.id == id }
                }
            ) { name, colorHex in
                if let pinboardID = route.pinboardID {
                    guard name != nil || colorHex != nil else { return }
                    store.load()
                    if let name {
                        store.renamePinboard(pinboardID, to: name)
                    }
                    if let colorHex {
                        store.updatePinboardColor(pinboardID, to: colorHex)
                    }
                } else if let name, let colorHex {
                    _ = store.createPinboard(named: name, colorHex: colorHex)
                }
            }
        }
        .sheet(isPresented: $showsNewTextEditor) {
            MobileNewTextItemView { text in
                createTextItem(text)
            }
        }
        .mobilePreviewPresentation(
            previewRoute: $previewRoute,
            itemProvider: clipboardItem,
            imageDataProvider: store.imageData
        )
    }

    private var compactSelectionHeader: some View {
        HStack {
            if isSelectingItems {
                Text(String(format: NSLocalizedString("format.selected", comment: ""), batchSelectedItemIDs.count))
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button(isSelectingItems ? String(localized: "action.done") : String(localized: "action.select")) {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isSelectingItems.toggle()
                    if !isSelectingItems {
                        batchSelectedItemIDs.removeAll()
                    }
                }
            }
            .font(.subheadline.weight(.medium))
        }
        .padding(.horizontal, 20)
        .padding(.top, 4)
        .padding(.bottom, 2)
    }

    private var compactBatchActionToolbar: some View {
        HStack(spacing: 14) {
            Menu {
                ForEach(store.userPinboards) { pinboard in
                    Button {
                        pinBatchSelection(to: pinboard.id)
                    } label: {
                        Label {
                            Text(pinboard.name)
                        } icon: {
                            pinboardMenuImage(isSelected: false, color: pinboard.mobileColor)
                        }
                    }
                }
            } label: {
                Label("action.pin", systemImage: "pin")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(.regularMaterial, in: Capsule())
            }
            .disabled(batchSelectedItemIDs.isEmpty || store.userPinboards.isEmpty)
            .accessibilityLabel(Text("action.pin_selected_to"))

            Button(role: .destructive) {
                deleteBatchSelection()
            } label: {
                Label("action.delete", systemImage: "trash")
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 18)
                    .padding(.vertical, 11)
                    .background(.regularMaterial, in: Capsule())
            }
            .disabled(batchSelectedItemIDs.isEmpty)
            .accessibilityLabel(Text("action.delete_selected"))
        }
        .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
        .padding(.bottom, 4)
    }

    private func toggleBatchSelection(_ item: ClipboardItem) {
        if batchSelectedItemIDs.contains(item.id) {
            batchSelectedItemIDs.remove(item.id)
        } else {
            batchSelectedItemIDs.insert(item.id)
        }
    }

    private func pinBatchSelection(to pinboardID: UUID) {
        let orderedItemIDs = store.filteredItems.map(\.id).filter(batchSelectedItemIDs.contains)
        store.pinItems(orderedItemIDs, to: pinboardID)
        batchSelectedItemIDs.removeAll()
        isSelectingItems = false
    }

    private func deleteBatchSelection() {
        deletedItemCount = batchSelectedItemIDs.count
        store.removeItems(Array(batchSelectedItemIDs))
        batchSelectedItemIDs.removeAll()
        isSelectingItems = false
        showsUndoDeleteBanner = true
    }

    private var usesCompactTimeline: Bool {
        horizontalSizeClass == .compact
    }

    private var compactBottomToolbar: some View {
        HStack {
            Button {
                isSearchPresented = true
            } label: {
                Image(systemName: "magnifyingglass")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            }
            .accessibilityLabel(Text("label.search"))

            Spacer()

            Menu {
                Button {
                    store.selectedScope = .history
                } label: {
                    Label("label.history", systemImage: store.selectedScope == .history ? "checkmark" : "clock.arrow.circlepath")
                }
                Button {
                    store.selectedScope = .pasteStack
                } label: {
                    Label("action.paste_stack", systemImage: store.selectedScope == .pasteStack ? "checkmark" : "tray")
                }
                if !store.userPinboards.isEmpty {
                    Divider()
                    ForEach(store.userPinboards) { pinboard in
                        Button {
                            store.selectedScope = .pinboard(pinboard.id)
                        } label: {
                            Label {
                                Text(pinboard.name)
                            } icon: {
                                pinboardMenuImage(
                                    isSelected: store.selectedScope == .pinboard(pinboard.id),
                                    color: pinboard.mobileColor
                                )
                            }
                        }
                    }
                }
                Divider()
                Button {
                    pinboardEditorRoute = MobilePinboardEditorRoute(id: UUID(), pinboardID: nil)
                } label: {
                    Label("label.new_pinboard", systemImage: "plus")
                }
            } label: {
                HStack(spacing: 7) {
                    if let selectedPinboard {
                        Circle()
                            .fill(selectedPinboard.mobileColor)
                            .frame(width: 9, height: 9)
                    } else {
                        Image(systemName: scopeToolbarIcon)
                            .font(.subheadline)
                    }
                    Text(navigationTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)
                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .padding(.horizontal, 15)
                .padding(.vertical, 10)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            }

            Spacer()

            Menu {
                Button {
                    addCurrentClipboard()
                } label: {
                    Label("action.add_current_clipboard", systemImage: "plus.rectangle.on.rectangle")
                }
                Button {
                    showsNewTextEditor = true
                } label: {
                    Label("label.new_text_item", systemImage: "square.and.pencil")
                }
            } label: {
                Image(systemName: "plus")
                    .font(.headline.weight(.semibold))
                    .frame(width: 44, height: 44)
                    .background(.regularMaterial, in: Circle())
                    .shadow(color: .black.opacity(0.12), radius: 8, y: 3)
            }
            .accessibilityLabel(Text("action.add_item_or_pinboard"))
        }
        .padding(.horizontal, 28)
        .padding(.bottom, 4)
    }

    private var selectedPinboard: Pinboard? {
        guard case .pinboard(let id) = store.selectedScope else { return nil }
        return store.snapshot.pinboards.first { $0.id == id }
    }

    private var scopeToolbarIcon: String {
        switch store.selectedScope {
        case .history:
            "clock.arrow.circlepath"
        case .pasteStack:
            "tray"
        case .pinboard:
            "pin"
        }
    }

    private func addCurrentClipboard() {
        if let item = MobilePasteboardWriter.currentClipboardItem() {
            store.addCapturedItem(item)
        }
    }

    private func createTextItem(_ text: String) {
        store.selectedScope = .history
        let item = ClipboardItem(
            sourceAppName: "PasteBuddy",
            deviceName: PasteBuddyStore.defaultDeviceName,
            contentType: .text,
            title: text.singleLinePreview,
            payload: ClipboardPayload(text: text)
        )
        store.addManualItem(item)
    }

    private func deleteItem(_ item: ClipboardItem) {
        deletedItemCount = 1
        store.removeItem(item.id)
        showsUndoDeleteBanner = true
    }

    private func pinboardLabel(_ pinboard: Pinboard) -> some View {
        Label {
            Text(pinboard.name)
        } icon: {
            Circle()
                .fill(pinboard.mobileColor)
                .frame(width: 10, height: 10)
        }
            .tag(PasteScope.pinboard(pinboard.id))
            .dropDestination(for: MobilePinboardItemDragPayload.self) { payloads, _ in
                let itemIDs = payloads.flatMap(\.ids)
                guard !itemIDs.isEmpty else { return false }
                store.pinItems(itemIDs, to: pinboard.id)
                return true
            }
    }

    private var navigationTitle: String {
        switch store.selectedScope {
        case .history:
            "History"
        case .pasteStack:
            "Paste Stack"
        case .pinboard(let id):
            store.snapshot.pinboards.first(where: { $0.id == id })?.name ?? "Pinboard"
        }
    }

    private var scopeBinding: Binding<PasteScope?> {
        Binding(
            get: { store.selectedScope },
            set: { newValue in
                if let newValue {
                    store.selectedScope = newValue
                }
            }
        )
    }

    private var itemSelectionBinding: Binding<UUID?> {
        Binding(
            get: { selectedItem?.id },
            set: { newID in
                store.selectSingleItem(newID)
            }
        )
    }

    private var selectedItem: ClipboardItem? {
        store.selectedItemID.flatMap { id in
            store.filteredItems.first { $0.id == id }
        }
    }

    private func clipboardItem(for id: UUID) -> ClipboardItem? {
        store.filteredItems.first { $0.id == id }
            ?? store.pasteStackItems.first { $0.id == id }
            ?? store.item(withID: id)
    }
}

private struct MobilePinboardSharingRoute: Identifiable {
    let id: UUID
}

private struct MobilePreviewRoute: Identifiable {
    let id: UUID
}

private struct MobileItemActionRoute: Identifiable {
    let id: UUID
}

private struct MobilePinboardEditorRoute: Identifiable {
    let id: UUID
    let pinboardID: UUID?
}

private struct MobilePinboardEditorView: View {
    let pinboard: Pinboard?
    let onSave: (String?, String?) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name: String
    @State private var colorHex: String

    private let colorPalette = [
        (hex: "#FF3B30", labelKey: "label.color_red"),
        (hex: "#FF9500", labelKey: "label.color_orange"),
        (hex: "#FFCC00", labelKey: "label.color_yellow"),
        (hex: "#34C759", labelKey: "label.color_green"),
        (hex: "#0A84FF", labelKey: "label.color_blue"),
        (hex: "#5E5CE6", labelKey: "label.color_indigo"),
        (hex: "#BF5AF2", labelKey: "label.color_purple"),
        (hex: "#8E8E93", labelKey: "label.color_gray")
    ]

    init(pinboard: Pinboard?, onSave: @escaping (String?, String?) -> Void) {
        self.pinboard = pinboard
        self.onSave = onSave
        _name = State(initialValue: pinboard?.name ?? "")
        _colorHex = State(initialValue: pinboard?.colorHex ?? "#0A84FF")
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("label.name", text: $name)
                Section("label.color") {
                    HStack(spacing: 12) {
                        ForEach(colorPalette, id: \.hex) { choice in
                            Button {
                                colorHex = choice.hex
                            } label: {
                                Circle()
                                    .fill(Color(mobileHex: choice.hex) ?? .blue)
                                    .frame(width: 26, height: 26)
                                    .overlay {
                                        if colorHex.caseInsensitiveCompare(choice.hex) == .orderedSame {
                                            Image(systemName: "checkmark")
                                                .font(.caption2.weight(.bold))
                                                .foregroundStyle(.white)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(Text(LocalizedStringKey(choice.labelKey)))
                            .accessibilityValue(Text(LocalizedStringKey(colorHex.caseInsensitiveCompare(choice.hex) == .orderedSame ? "state.selected" : "label.not_selected")))
                        }
                    }
                    .padding(.vertical, 4)
                }
            }
            .navigationTitle(pinboard == nil ? "label.new_pinboard" : "action.rename")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.save") {
                        let editedName = pinboard == nil || name != pinboard?.name ? name : nil
                        let editedColorHex = pinboard == nil || colorHex != pinboard?.colorHex ? colorHex : nil
                        onSave(editedName, editedColorHex)
                        dismiss()
                    }
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct MobileRenameItemView: View {
    let item: ClipboardItem
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var title: String

    init(item: ClipboardItem, onSave: @escaping (String) -> Void) {
        self.item = item
        self.onSave = onSave
        _title = State(initialValue: item.title)
    }

    var body: some View {
        NavigationStack {
            Form {
                TextField("action.rename", text: $title)
            }
            .navigationTitle("action.rename")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("action.cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("action.save") {
                        onSave(title)
                        dismiss()
                    }
                    .disabled(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct MobileEditTextItemView: View {
    let item: ClipboardItem
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String

    init(item: ClipboardItem, onSave: @escaping (String) -> Void) {
        self.item = item
        self.onSave = onSave
        _text = State(initialValue: ClipboardPlainTextRenderer.plainText(for: item))
    }

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .frame(minHeight: 240)
                .padding()
                .navigationTitle("action.edit")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("action.cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("action.save") {
                            onSave(text)
                            dismiss()
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
    }
}

private struct MobileIrohClipboardSyncView: View {
    @Bindable var store: PasteBuddyStore
    @Bindable var irohSync: IrohClipboardSyncService
    @State private var isShowingPairingScanner = false
    @State private var pairingStatusMessage: String?

    var body: some View {
        Form {
            Section("label.this_device") {
                Text(irohSync.endpointId.isEmpty ? NSLocalizedString("state.binding", comment: "") : irohSync.endpointId)
                    .font(.caption.monospaced())
                    .textSelection(.enabled)
            }

            Section("label.pair_this_mac") {
                #if os(iOS) && canImport(VisionKit)
                Button("action.scan_pairing_qr") {
                    isShowingPairingScanner = true
                }
                .disabled(!IrohPairingScannerView.isAvailable)
                #endif

                Text("message.scan_pairing_qr_from_mac")
                    .foregroundStyle(.secondary)

                if let pairingStatusMessage {
                    Text(pairingStatusMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }

            Section("label.peer_endpoint_id") {
                TextField("label.peer_endpoint_id", text: $irohSync.peerEndpointId)
                    .font(.system(.caption, design: .monospaced))

                Button("action.connect") {
                    Task { await irohSync.connectToPeer() }
                }
                .disabled(irohSync.peerEndpointId.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }

            Section("label.actions") {
                Button("action.sync_current_clipboard") {
                    if let item = MobilePasteboardWriter.currentClipboardItem() {
                        let storedItem = store.addCapturedItem(item)
                        Task { await irohSync.send(storedItem) }
                    }
                }
                .disabled(!irohSync.connectionState.isConnected)

                if let selectedItem = store.selectedItem {
                    Button("action.send_selected_item") {
                        Task { await irohSync.send(selectedItem) }
                    }
                    .disabled(!irohSync.connectionState.isConnected)
                }
            }

            Section("label.status") {
                Text(statusText)
                if let lastReceivedTitle = irohSync.lastReceivedTitle {
                    Text(String(format: NSLocalizedString("format.last_received_item", comment: ""), lastReceivedTitle))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .task { await irohSync.start() }
        #if os(iOS) && canImport(VisionKit)
        .sheet(isPresented: $isShowingPairingScanner) {
            IrohPairingScannerView { code in
                isShowingPairingScanner = false
                applyPairingCode(code)
            }
        }
        #endif
    }

    private var statusText: String {
        switch irohSync.connectionState {
        case .idle:
            NSLocalizedString("state.off", comment: "")
        case .binding:
            NSLocalizedString("state.binding", comment: "")
        case .ready:
            NSLocalizedString("state.ready", comment: "")
        case .connecting:
            NSLocalizedString("state.connecting", comment: "")
        case .connected(let peerShortId):
            String(format: NSLocalizedString("format.connected_to_peer", comment: ""), peerShortId)
        case .failed(let message):
            message
        }
    }

    private func applyPairingCode(_ code: String) {
        do {
            try irohSync.applyPairingCode(code)
            pairingStatusMessage = NSLocalizedString("message.pairing_qr_saved", comment: "")
            Task { await irohSync.connectToPeer() }
        } catch {
            pairingStatusMessage = error.localizedDescription
        }
    }
}

#if os(iOS) && canImport(VisionKit)
private struct IrohPairingScannerView: UIViewControllerRepresentable {
    static var isAvailable: Bool {
        DataScannerViewController.isSupported && DataScannerViewController.isAvailable
    }

    let onCode: (String) -> Void

    func makeUIViewController(context: Context) -> DataScannerViewController {
        let controller = DataScannerViewController(
            recognizedDataTypes: [.barcode(symbologies: [.qr])],
            qualityLevel: .balanced,
            recognizesMultipleItems: false,
            isHighFrameRateTrackingEnabled: false,
            isPinchToZoomEnabled: true,
            isGuidanceEnabled: true,
            isHighlightingEnabled: true
        )
        controller.delegate = context.coordinator
        try? controller.startScanning()
        return controller
    }

    func updateUIViewController(_ uiViewController: DataScannerViewController, context: Context) {}

    static func dismantleUIViewController(_ uiViewController: DataScannerViewController, coordinator: Coordinator) {
        uiViewController.stopScanning()
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(onCode: onCode)
    }

    final class Coordinator: NSObject, DataScannerViewControllerDelegate {
        private let onCode: (String) -> Void
        private var hasMatchedCode = false

        init(onCode: @escaping (String) -> Void) {
            self.onCode = onCode
        }

        func dataScanner(
            _ dataScanner: DataScannerViewController,
            didAdd addedItems: [RecognizedItem],
            allItems: [RecognizedItem]
        ) {
            handle(addedItems.first)
        }

        func dataScanner(_ dataScanner: DataScannerViewController, didTapOn item: RecognizedItem) {
            handle(item)
        }

        private func handle(_ item: RecognizedItem?) {
            guard !hasMatchedCode,
                  case .barcode(let barcode) = item,
                  let payload = barcode.payloadStringValue else { return }
            hasMatchedCode = true
            onCode(payload)
        }
    }
}
#endif

private extension View {
    @ViewBuilder
    func mobilePreviewPresentation(
        previewRoute: Binding<MobilePreviewRoute?>,
        itemProvider: @escaping (UUID) -> ClipboardItem?,
        imageDataProvider: (@MainActor (ClipboardItem) async -> Data?)? = nil
    ) -> some View {
        #if os(iOS)
        fullScreenCover(item: previewRoute) { route in
            if let item = itemProvider(route.id) {
                MobilePreviewNavigation(
                    item: item,
                    previewRoute: previewRoute,
                    imageDataProvider: imageDataProvider
                )
            } else {
                Color.clear
                    .task { previewRoute.wrappedValue = nil }
            }
        }
        #else
        sheet(item: previewRoute) { route in
            if let item = itemProvider(route.id) {
                MobilePreviewNavigation(
                    item: item,
                    previewRoute: previewRoute,
                    imageDataProvider: imageDataProvider
                )
            } else {
                Color.clear
                    .task { previewRoute.wrappedValue = nil }
            }
        }
        #endif
    }
}

private struct MobilePreviewNavigation: View {
    let item: ClipboardItem
    @Binding var previewRoute: MobilePreviewRoute?
    let imageDataProvider: (@MainActor (ClipboardItem) async -> Data?)?

    var body: some View {
        NavigationStack {
            MobileClipboardItemDetailView(
                item: item,
                isFullScreen: true,
                imageDataProvider: imageDataProvider
            )
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("action.done") {
                            previewRoute = nil
                        }
                    }
                }
        }
    }
}

private struct MobileFilterSuggestionRow: View {
    @Bindable var store: PasteBuddyStore

    var body: some View {
        let suggestions = store.filterSuggestions(matching: store.searchQuery, limit: 12)
        if !suggestions.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(suggestions) { suggestion in
                        Button {
                            store.applyFilterSuggestion(suggestion)
                            store.searchQuery = ""
                        } label: {
                            Label(filterSuggestionTitle(for: suggestion), systemImage: suggestion.systemImageName)
                                .font(.caption.weight(.medium))
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(.regularMaterial, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 4)
            }
        }
    }

    private func filterSuggestionTitle(for suggestion: ClipboardFilterDescriptor) -> String {
        switch suggestion.kind {
        case .contentType:
            ClipboardContentType(rawValue: suggestion.value)?.displayName ?? suggestion.value
        case .date:
            ClipboardDateFilter(rawValue: suggestion.value)?.displayName ?? suggestion.value
        case .sourceApp, .device:
            suggestion.value
        }
    }
}

private struct MobileActiveFilterBar: View {
    @Bindable var store: PasteBuddyStore

    var body: some View {
        if !store.activeFilterSummaries.isEmpty {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(store.activeFilterSummaries) { summary in
                        Button {
                            store.clearFilter(summary.kind)
                        } label: {
                            Label(summary.title, systemImage: "xmark.circle.fill")
                                .labelStyle(.titleAndIcon)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(String(format: NSLocalizedString("format.remove", comment: ""), summary.title))
                    }
                }
                .padding(.horizontal)
                .padding(.vertical, 8)
            }
            .background(.bar)
            .accessibilityElement(children: .contain)
            .accessibilityLabel("label.active_clipboard_filters")
        }
    }
}

private struct MobileCompactSearchBar: View {
    @Binding var query: String
    @Binding var isPresented: Bool
    let showsCancel: Bool
    let filterSummaries: [ClipboardFilterDescriptor]
    let onClearFilter: (ClipboardFilterKind) -> Void

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
            ForEach(filterSummaries) { summary in
                searchFilterToken(summary)
            }
            TextField("label.search_clipboard", text: $query)
                #if canImport(UIKit)
                .textInputAutocapitalization(.never)
                #endif
                .autocorrectionDisabled()
            if !query.isEmpty {
                Button {
                    query = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .accessibilityLabel("action.clear_search")
            }
            if showsCancel {
                Button("action.cancel") {
                    query = ""
                    isPresented = false
                }
                .font(.subheadline)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .padding(.horizontal, 16)
        .padding(.top, 6)
        .padding(.bottom, 4)
    }

    private func searchFilterToken(_ summary: ClipboardFilterDescriptor) -> some View {
        HStack(spacing: 4) {
            Text(compactFilterTitle(for: summary))
                .font(.caption.weight(.medium))
                .lineLimit(1)
                .truncationMode(.middle)
            Button {
                onClearFilter(summary.kind)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .accessibilityLabel(String(format: NSLocalizedString("format.remove", comment: ""), compactFilterTitle(for: summary)))
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.secondary.opacity(0.14), in: Capsule())
        .accessibilityLabel(Text(compactFilterTitle(for: summary)))
    }

    private func compactFilterTitle(for summary: ClipboardFilterDescriptor) -> String {
        switch summary.kind {
        case .contentType:
            ClipboardContentType(rawValue: summary.value)?.displayName ?? summary.value
        case .date:
            ClipboardDateFilter(rawValue: summary.value)?.displayName ?? summary.value
        case .sourceApp, .device:
            summary.value
        }
    }
}

private struct MobileClipboardTimelineGrid: View {
    let items: [ClipboardItem]
    let selectedItemID: UUID?
    let pinboards: [Pinboard]
    let selectedScope: PasteScope
    let isSelectionMode: Bool
    let batchSelectedItemIDs: Set<UUID>
    let imageDataProvider: @MainActor (ClipboardItem) async -> Data?
    let linkMetadataProvider: @MainActor (ClipboardItem) async -> Void
    let onSelect: (ClipboardItem) -> Void
    let onPreview: (ClipboardItem) -> Void
    let onCopy: (ClipboardItem, PasteFormat) -> Void
    let onRename: (ClipboardItem) -> Void
    let onEdit: (ClipboardItem) -> Void
    let onPin: (ClipboardItem, UUID) -> Void
    let onUnpin: (ClipboardItem, UUID) -> Void
    let onDelete: (ClipboardItem) -> Void

    private let orderedGridColumns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        ScrollView {
            Group {
                if selectedScope == .pasteStack {
                    LazyVGrid(columns: orderedGridColumns, spacing: 12) {
                        ForEach(items) { item in
                            timelineCard(item)
                        }
                    }
                } else {
                    HStack(alignment: .top, spacing: 12) {
                        masonryColumn(items: columnItems(even: true))
                        masonryColumn(items: columnItems(even: false))
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 6)
            .padding(.bottom, 84)
        }
        .scrollIndicators(.hidden)
        .background(timelineBackground.ignoresSafeArea())
    }

    private func columnItems(even: Bool) -> [ClipboardItem] {
        items.enumerated().compactMap { index, item in
            (index % 2 == 0) == even ? item : nil
        }
    }

    private var timelineBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.secondary.opacity(0.06)
        #endif
    }

    @ViewBuilder
    private func masonryColumn(items columnItems: [ClipboardItem]) -> some View {
        LazyVStack(spacing: 12) {
            ForEach(columnItems) { item in
                timelineCard(item)
            }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func timelineCard(_ item: ClipboardItem) -> some View {
        Group {
            if isSelectionMode {
                Button {
                    onSelect(item)
                } label: {
                    MobileClipboardTimelineCard(
                        item: item,
                        isSelected: batchSelectedItemIDs.contains(item.id),
                        showsSelectionBadge: true,
                        imageDataProvider: imageDataProvider,
                        linkMetadataProvider: linkMetadataProvider
                    )
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(batchSelectedItemIDs.contains(item.id) ? .isSelected : [])
            } else {
                NavigationLink {
                    MobileClipboardItemDetailView(item: item, imageDataProvider: imageDataProvider)
                } label: {
                    MobileClipboardTimelineCard(
                        item: item,
                        isSelected: false,
                        showsSelectionBadge: false,
                        imageDataProvider: imageDataProvider,
                        linkMetadataProvider: linkMetadataProvider
                    )
                }
                .buttonStyle(.plain)
                .simultaneousGesture(TapGesture().onEnded {
                    onSelect(item)
                })
            }
        }
        .contextMenu {
            if !isSelectionMode {
            Button {
                onPreview(item)
            } label: {
                Label("label.preview", systemImage: "rectangle.expand.vertical")
            }
            Button {
                onCopy(item, .original)
            } label: {
                Label("action.copy", systemImage: "doc.on.doc")
            }
            Button {
                onCopy(item, .plainText)
            } label: {
                Label("action.copy_plain_text", systemImage: "textformat")
            }
            Button {
                onRename(item)
            } label: {
                Label("action.rename", systemImage: "pencil")
            }
            if item.contentType == .text {
                Button {
                    onEdit(item)
                } label: {
                    Label("action.edit", systemImage: "square.and.pencil")
                }
            }
            if !pinboards.isEmpty {
                Divider()
                Menu {
                    ForEach(pinboards) { pinboard in
                        let isPinned = pinboard.itemIDs.contains(item.id)
                        Button {
                            if isPinned {
                                onUnpin(item, pinboard.id)
                            } else {
                                onPin(item, pinboard.id)
                            }
                        } label: {
                            Label {
                                Text(pinboard.name)
                            } icon: {
                                pinboardMenuImage(isSelected: isPinned, color: pinboard.mobileColor)
                            }
                        }
                    }
                } label: {
                    Label("action.pin_to_pinboard", systemImage: "pin")
                }
            }
            if case .pinboard(let pinboardID) = selectedScope {
                Button(role: .destructive) {
                    onUnpin(item, pinboardID)
                } label: {
                    Label("action.remove_from_pinboard", systemImage: "pin.slash")
                }
            }
            Divider()
            Button(role: .destructive) {
                onDelete(item)
            } label: {
                Label("action.delete", systemImage: "trash")
            }
            }
        }
    }
}



private func pinboardMenuImage(isSelected: Bool, color: Color) -> Image {
    #if canImport(UIKit)
    let size = CGSize(width: 18, height: 18)
    let image = UIGraphicsImageRenderer(size: size).image { _ in
        UIColor(color).setFill()
        UIBezierPath(ovalIn: CGRect(origin: .zero, size: size)).fill()
        if isSelected,
           let checkmark = UIImage(systemName: "checkmark")?
            .withConfiguration(UIImage.SymbolConfiguration(pointSize: 9, weight: .bold))
            .withTintColor(.white, renderingMode: .alwaysOriginal) {
            let rect = CGRect(
                x: (size.width - checkmark.size.width) / 2,
                y: (size.height - checkmark.size.height) / 2,
                width: checkmark.size.width,
                height: checkmark.size.height
            )
            checkmark.draw(in: rect)
        }
    }
    return Image(uiImage: image)
    #else
    return Image(systemName: isSelected ? "checkmark.circle.fill" : "circle.fill")
    #endif
}

private extension Pinboard {
    var mobileColor: Color {
        Color(mobileHex: colorHex) ?? .blue
    }
}

private extension Color {
    init?(mobileHex: String) {
        let value = mobileHex.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 6, let int = Int(value, radix: 16) else { return nil }
        self.init(
            red: Double((int >> 16) & 0xFF) / 255,
            green: Double((int >> 8) & 0xFF) / 255,
            blue: Double(int & 0xFF) / 255
        )
    }
}

private struct MobileTimelineImage: View {
    let data: Data

    var body: some View {
        #if canImport(UIKit)
        if let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: 96)
        }
        #elseif canImport(AppKit)
        if let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .scaledToFill()
                .frame(maxWidth: .infinity, maxHeight: 96)
        }
        #endif
    }
}

private struct MobileClipboardTimelineCard: View {
    let item: ClipboardItem
    let isSelected: Bool
    let showsSelectionBadge: Bool
    let imageDataProvider: @MainActor (ClipboardItem) async -> Data?
    let linkMetadataProvider: @MainActor (ClipboardItem) async -> Void
    @State private var imageData: Data?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 5) {
                Text(item.contentType.displayName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(relativeTimestamp)
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                Spacer()
                if !showsSelectionBadge {
                    Image(systemName: iconName)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 18, height: 18)
                        .background(typeColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
            }
            .padding(.horizontal, 10)
            .padding(.top, 8)
            .padding(.bottom, 6)

            if let imageData {
                MobileTimelineImage(data: imageData)
                    .frame(height: 92)
                    .clipped()

                if item.presentationContentType == .url {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.title)
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        if let linkDisplayURL {
                            Text(linkDisplayURL)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.top, 6)
                }
            } else if item.presentationContentType == .url {
                VStack(alignment: .leading, spacing: 3) {
                    Text(linkFallbackTitle)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(2)
                    if let linkDisplayURL, linkDisplayURL != linkFallbackTitle {
                        Text(linkDisplayURL)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
            } else {
                timelineContentText
                    .foregroundStyle(.primary)
                    .lineLimit(6)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
            }

            Spacer(minLength: 6)

            if item.sourceAppName != "PasteBuddy", item.presentationContentType != .url {
                Text(item.sourceAppName)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 9)
            } else {
                Color.clear.frame(height: 4)
            }
        }
        .frame(maxWidth: .infinity, alignment: .top)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(Color.accentColor.opacity(isSelected ? 0.65 : 0), lineWidth: 2)
        }
        .shadow(color: .black.opacity(0.06), radius: 5, y: 2)
        .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(alignment: .topTrailing) {
            if showsSelectionBadge {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.headline)
                    .foregroundStyle(isSelected ? Color.accentColor : Color.white)
                    .background(Circle().fill(isSelected ? Color.white : Color.black.opacity(0.28)))
                    .padding(6)
            }
        }
        .accessibilityLabel(item.title)
        .task(id: item.id) {
            if item.presentationContentType == .url {
                await linkMetadataProvider(item)
            }
            let shouldLoadImage = item.presentationContentType == .image
                || item.visualPreview.prefersImageThumbnail
                || item.presentationContentType == .url
            guard shouldLoadImage else { return }
            imageData = await imageDataProvider(item)
        }
    }

    private var timelineContentText: Text {
        let payloadText = item.payload.text.flatMap { $0.isEmpty ? nil : $0 }
        let content = payloadText ?? (item.summary.isEmpty ? item.title : item.summary)
        let lines = content.split(separator: "\n", omittingEmptySubsequences: false)
        guard let firstLine = lines.first, lines.count > 1 else {
            return Text(content).font(.subheadline.weight(.semibold))
        }
        let remainder = lines.dropFirst().joined(separator: "\n")
        return Text(String(firstLine)).font(.subheadline.weight(.semibold))
            + Text("\n" + remainder).font(.caption)
    }

    private var linkFallbackTitle: String {
        guard let urlString = item.payload.presentationURLString,
              item.title.isEmpty || item.title == urlString,
              let url = URL(string: urlString),
              let host = url.host() else {
            return item.title.isEmpty ? (linkDisplayURL ?? item.summary) : item.title
        }
        let displayHost = host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
        guard let pageSlug = url.path.split(separator: "/").last else {
            return displayHost
        }
        let decodedSlug = String(pageSlug).removingPercentEncoding ?? String(pageSlug)
        let words = decodedSlug
            .replacingOccurrences(of: "-", with: " ")
            .replacingOccurrences(of: "_", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return displayHost }
        return words.prefix(1).uppercased() + words.dropFirst()
    }

    private var linkDisplayURL: String? {
        guard let urlString = item.payload.presentationURLString,
              let url = URL(string: urlString),
              let host = url.host() else {
            return item.payload.presentationURLString
        }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    private var cardBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
        #else
        Color.secondary.opacity(0.08)
        #endif
    }

    private var relativeTimestamp: String {
        let interval = max(0, Date().timeIntervalSince(item.createdAt))
        if interval < 60 { return "now" }
        if interval < 3_600 { return "\(Int(interval / 60))m" }
        if interval < 86_400 { return "\(Int(interval / 3_600))h" }
        return "\(Int(interval / 86_400))d"
    }

    private var typeColor: Color {
        switch item.contentType {
        case .text: .orange
        case .url: .green
        case .image: .blue
        case .file: .indigo
        case .mixed: .purple
        }
    }

    private var iconName: String {
        switch item.contentType {
        case .text: "text.alignleft"
        case .url: "link"
        case .image: "photo"
        case .file: "doc"
        case .mixed: "square.stack.3d.up"
        }
    }
}

private struct MobileNewTextItemView: View {
    let onSave: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text = ""

    var body: some View {
        NavigationStack {
            TextEditor(text: $text)
                .frame(minHeight: 240)
                .padding()
                .navigationTitle("label.new_text_item")
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("action.cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("action.create") {
                            onSave(text)
                            dismiss()
                        }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
        }
    }
}

private struct MobileClipboardItemRow: View {
    let item: ClipboardItem

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(item.title)
                    .font(.headline)
                    .lineLimit(1)
                Text(item.summary)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                Label(item.reuseCategory.displayName, systemImage: item.reuseCategory.systemImageName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                if !item.labels.isEmpty {
                    Text(item.labels.joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Text(item.sourceAppName)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        } icon: {
            Image(systemName: iconName)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(item.sourceAppName)
    }

    private var accessibilityTitle: String {
        let labels = item.labels.isEmpty ? "" : ", labels: \(item.labels.joined(separator: ", "))"
        return "\(item.title), \(item.contentType.displayName), \(item.reuseCategory.displayName)\(labels)"
    }

    private var iconName: String {
        switch item.contentType {
        case .text: "text.alignleft"
        case .url: "link"
        case .image: "photo"
        case .file: "doc"
        case .mixed: "square.stack.3d.up"
        }
    }
}

private struct MobileClipboardItemDetailView: View {
    let item: ClipboardItem
    var isFullScreen = false
    let imageDataProvider: (@MainActor (ClipboardItem) async -> Data?)?
    @State private var imageData: Data?

    init(
        item: ClipboardItem,
        isFullScreen: Bool = false,
        imageDataProvider: (@MainActor (ClipboardItem) async -> Data?)? = nil
    ) {
        self.item = item
        self.isFullScreen = isFullScreen
        self.imageDataProvider = imageDataProvider
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(item.title)
                    .font(isFullScreen ? .largeTitle.bold() : .title2.bold())
                    .lineLimit(3)

                if let imageData {
                    MobileDetailImage(data: imageData)
                } else {
                    MobileVisualPreviewSummary(item: item)
                }

                Text(ClipboardPlainTextRenderer.plainText(for: item))
                    .font(.body)
                    .textSelection(.enabled)

                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                    GridRow {
                        Text("label.type")
                            .foregroundStyle(.secondary)
                        Text(item.contentType.displayName)
                    }
                    GridRow {
                        Text("label.source")
                            .foregroundStyle(.secondary)
                        Text(item.sourceAppName)
                    }
                    GridRow {
                        Text("label.device")
                            .foregroundStyle(.secondary)
                        Text(item.deviceName)
                    }
                    GridRow {
                        Text("label.category")
                            .foregroundStyle(.secondary)
                        Text(item.reuseCategory.displayName)
                    }
                    if !item.labels.isEmpty {
                        GridRow {
                            Text("label.labels")
                                .foregroundStyle(.secondary)
                            Text(item.labels.joined(separator: ", "))
                        }
                    }
                }
                .font(.callout)

                HStack(spacing: 12) {
                    Button {
                        MobilePasteboardWriter.copy(item)
                    } label: {
                        Label("action.copy", systemImage: "doc.on.doc")
                    }

                    Button {
                        MobilePasteboardWriter.copy(item, format: .plainText)
                    } label: {
                        Label("label.plain_text", systemImage: "textformat")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding()
        }
        .navigationTitle("label.preview")
        .task(id: item.id) {
            imageData = nil
            guard let imageDataProvider else { return }
            let shouldLoadImage = item.presentationContentType == .image
                || item.visualPreview.prefersImageThumbnail
                || item.presentationContentType == .url
            guard shouldLoadImage else { return }
            imageData = await imageDataProvider(item)
        }
    }
}

private struct MobileDetailImage: View {
    let data: Data

    var body: some View {
        #if canImport(UIKit)
        if let image = UIImage(data: data) {
            Image(uiImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 360)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        #elseif canImport(AppKit)
        if let image = NSImage(data: data) {
            Image(nsImage: image)
                .resizable()
                .scaledToFit()
                .frame(maxWidth: .infinity, maxHeight: 360)
                .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
        #endif
    }
}

private struct MobileVisualPreviewSummary: View {
    let item: ClipboardItem

    var body: some View {
        let preview = item.visualPreview
        VStack(alignment: .leading, spacing: 6) {
            Label(NSLocalizedString(preview.badgeText, comment: ""), systemImage: preview.systemImageName)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Text(preview.headline)
                .font(.headline)
            Text(preview.body)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
            if let detail = preview.detail {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.tertiary)
            }
        }
    }
}
