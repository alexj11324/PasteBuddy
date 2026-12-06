import AppKit
import PasteBuddyCore
import SwiftUI
import UniformTypeIdentifiers

struct ClipboardCollectionStripContextAction {
    let title: String
    let isDestructive: Bool
    let action: () -> Void
}

struct ClipboardCollectionStripItem {
    let id: ClipboardCollectionID
    let title: String
    let colorHex: String?
    let isSelected: Bool
    let onDropPayloads: (([PinboardItemDragPayload]) -> Bool)?
    let canMoveLeft: Bool
    let canMoveRight: Bool
    let onMoveLeft: () -> Void
    let onMoveRight: () -> Void
    let action: () -> Void
    var contextActions: [ClipboardCollectionStripContextAction] = []

    var reorderID: String { id.id }
}

struct ClipboardCollectionReorderDestination: Equatable {
    let target: ClipboardCollectionID
    let afterTarget: Bool
}

struct ClipboardCollectionIndexMove: Equatable {
    let source: Int
    let destination: Int
}

enum ClipboardCollectionIndexMoveResolver {
    static func move(
        from oldOrder: [ClipboardCollectionID],
        to newOrder: [ClipboardCollectionID]
    ) -> ClipboardCollectionIndexMove? {
        guard oldOrder.count == newOrder.count, oldOrder != newOrder else { return nil }

        for source in oldOrder.indices {
            var remaining = oldOrder
            let moved = remaining.remove(at: source)
            for destination in 0...remaining.count {
                var candidate = remaining
                candidate.insert(moved, at: destination)
                if candidate == newOrder {
                    return ClipboardCollectionIndexMove(
                        source: source,
                        destination: destination
                    )
                }
            }
        }
        return nil
    }
}


@MainActor
enum ClipboardCollectionDropPayloadDecoder {
    static let pasteboardType = NSPasteboard.PasteboardType(
        UTType.pasteBuddyPinboardItemIDs.identifier
    )
    static let jsonPasteboardType = NSPasteboard.PasteboardType(UTType.json.identifier)
    static let pasteboardTypes = [pasteboardType, jsonPasteboardType]

    static func pasteboardCanDecodePayloads(_ pasteboard: NSPasteboard) -> Bool {
        guard let types = pasteboard.types else { return false }
        return types.contains { pasteboardTypes.contains($0) }
    }

    static func payloads(from pasteboard: NSPasteboard) -> [PinboardItemDragPayload] {
        for type in pasteboardTypes {
            let itemRepresentations = pasteboard.pasteboardItems?.compactMap {
                $0.data(forType: type)
            } ?? []
            let decoded = payloads(
                itemRepresentations: itemRepresentations,
                pasteboardRepresentation: pasteboard.data(forType: type)
            )
            if !decoded.isEmpty {
                return decoded
            }
        }
        return activeInProcessPayloadFallback()
    }

    private static func activeInProcessPayloadFallback() -> [PinboardItemDragPayload] {
        guard let payload = PinboardItemDragPayload.activeInProcessPayload else { return [] }
        return [payload]
    }

    static func payloads(
        itemRepresentations: [Data],
        pasteboardRepresentation: Data?
    ) -> [PinboardItemDragPayload] {
        let itemPayloads = itemRepresentations.compactMap {
            try? JSONDecoder().decode(PinboardItemDragPayload.self, from: $0)
        }
        if !itemPayloads.isEmpty {
            return itemPayloads
        }
        guard let pasteboardRepresentation,
              let payload = try? JSONDecoder().decode(
                PinboardItemDragPayload.self,
                from: pasteboardRepresentation
              ) else {
            return []
        }
        return [payload]
    }
}

enum ClipboardCollectionNativeReorderingPolicy {
    static let environmentVariable = "PASTEBUDDY_ENABLE_SWIFTUI_CATEGORY_REORDERING"

    static func isEnabled(
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment[environmentVariable] == "1"
    }
}

enum ClipboardCollectionReorderResolver {
    static func destination(
        for source: ClipboardCollectionID,
        in order: [ClipboardCollectionID],
        proposedIndex: Int
    ) -> ClipboardCollectionReorderDestination? {
        guard order.contains(source) else { return nil }
        if proposedIndex >= order.count {
            guard let target = order.last(where: { $0 != source }) else { return nil }
            return ClipboardCollectionReorderDestination(target: target, afterTarget: true)
        }
        let proposedTarget = order[proposedIndex]
        guard proposedTarget != source else { return nil }
        return ClipboardCollectionReorderDestination(
            target: proposedTarget,
            afterTarget: false
        )
    }

    /// Converts an NSCollectionView `.before` drop index into the final item index
    /// after the dragged source is removed from its current slot.
    static func provisionalDestination(
        sourceIndex: Int,
        proposedIndex: Int
    ) -> Int? {
        guard sourceIndex >= 0 else { return nil }
        if proposedIndex == sourceIndex || proposedIndex == sourceIndex + 1 {
            return nil
        }
        if proposedIndex > sourceIndex {
            return proposedIndex - 1
        }
        return proposedIndex
    }

    static func commitDestination(
        source: ClipboardCollectionID,
        in newOrder: [ClipboardCollectionID]
    ) -> ClipboardCollectionReorderDestination? {
        guard let sourceIndex = newOrder.firstIndex(of: source) else { return nil }
        if sourceIndex + 1 < newOrder.count {
            return ClipboardCollectionReorderDestination(
                target: newOrder[sourceIndex + 1],
                afterTarget: false
            )
        }
        guard sourceIndex > 0 else { return nil }
        return ClipboardCollectionReorderDestination(
            target: newOrder[sourceIndex - 1],
            afterTarget: true
        )
    }
}

enum ClipboardCollectionStripStyle {
    case shelf
    case sidePanel

    var height: CGFloat {
        switch self {
        case .shelf: 38
        case .sidePanel: 28
        }
    }

    var horizontalPadding: CGFloat {
        switch self {
        case .shelf: 11
        case .sidePanel: 8
        }
    }

    var controlSize: ControlSize {
        switch self {
        case .shelf: .regular
        case .sidePanel: .small
        }
    }

    var font: NSFont {
        switch self {
        case .shelf:
            .systemFont(ofSize: NSFont.systemFontSize, weight: .medium)
        case .sidePanel:
            .systemFont(ofSize: 12, weight: .semibold)
        }
    }

    func itemWidth(for title: String, colorHex: String? = nil) -> CGFloat {
        let textWidth = ceil((title as NSString).size(withAttributes: [.font: font]).width)
        let dotWidth = colorHex == nil ? 0 : dotSize + 5
        return max(height, textWidth + horizontalPadding * 2 + dotWidth)
    }

    var dotSize: CGFloat {
        switch self {
        case .shelf: 8
        case .sidePanel: 7
        }
    }
}

struct ClipboardCollectionStrip: View {
    let items: [ClipboardCollectionStripItem]
    let style: ClipboardCollectionStripStyle
    let accessibilityLabel: String
    let onReorder: (ClipboardCollectionID, ClipboardCollectionID, Bool) -> Bool

    @ViewBuilder
    var body: some View {
#if compiler(>=6.4)
        if #available(macOS 27.0, *), ClipboardCollectionNativeReorderingPolicy.isEnabled() {
            SwiftUIClipboardCollectionStrip(
                items: items,
                style: style,
                onReorder: onReorder
            )
            .frame(maxWidth: .infinity, minHeight: style.height, maxHeight: style.height)
            .accessibilityElement(children: .contain)
            .accessibilityLabel(accessibilityLabel)
        } else {
            appKitStrip
        }
#else
        appKitStrip
#endif
    }

    private var appKitStrip: some View {
        AppKitClipboardCollectionStrip(
            items: items,
            style: style,
            onReorder: onReorder
        )
        .frame(maxWidth: .infinity, minHeight: style.height, maxHeight: style.height)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(accessibilityLabel)
    }
}

// macOS 27 reordering symbols are not present in the Xcode 26 SDK.
#if compiler(>=6.4)
@available(macOS 27.0, *)
private struct SwiftUIClipboardCollectionStrip: View {
    let items: [ClipboardCollectionStripItem]
    let style: ClipboardCollectionStripStyle
    let onReorder: (ClipboardCollectionID, ClipboardCollectionID, Bool) -> Bool

    var body: some View {
        ScrollView(.horizontal) {
            HStack(spacing: 8) {
                ForEach(items, id: \.reorderID) { item in
                    SwiftUIClipboardCollectionButton(item: item, style: style)
                }
                .reorderable()
            }
            .reorderContainer(
                for: ClipboardCollectionStripItem.self,
                itemID: \.reorderID
            ) { difference in
                apply(difference)
            }
        }
        .scrollIndicators(.never, axes: .horizontal)
    }

    private func apply(
        _ difference: ReorderDifference<
            String,
            ReorderableSingleCollectionIdentifier
        >
    ) {
        guard difference.sources.count == 1,
              let sourceReorderID = difference.sources.first,
              let source = items.first(where: { $0.reorderID == sourceReorderID })?.id else { return }
        let proposedIndex: Int
        switch difference.destination.position {
        case .before(let targetReorderID):
            guard let targetIndex = items.firstIndex(where: { $0.reorderID == targetReorderID }) else { return }
            proposedIndex = targetIndex
        case .end:
            proposedIndex = items.endIndex
        }
        guard let destination = ClipboardCollectionReorderResolver.destination(
            for: source,
            in: items.map(\.id),
            proposedIndex: proposedIndex
        ) else { return }
        _ = onReorder(source, destination.target, destination.afterTarget)
    }
}

@available(macOS 27.0, *)
private struct SwiftUIClipboardCollectionButton: View {
    let item: ClipboardCollectionStripItem
    let style: ClipboardCollectionStripStyle
    @State private var isDropTargeted = false

    @ViewBuilder
    var body: some View {
        if item.onDropPayloads != nil {
            styledButton
                .dropDestination(for: PinboardItemDragPayload.self) { payloads, _ in
                    acceptDrop(payloads)
                } isTargeted: { isDropTargeted = $0 }
        } else {
            styledButton
        }
    }

    @ViewBuilder
    private var styledButton: some View {
        if item.isSelected || isDropTargeted {
            buttonWithContextMenu
                .buttonStyle(.glassProminent)
        } else {
            buttonWithContextMenu
                .buttonStyle(.glass)
        }
    }

    @ViewBuilder
    private var buttonWithContextMenu: some View {
        if item.contextActions.isEmpty {
            button
        } else {
            button
                .contextMenu {
                    ForEach(Array(item.contextActions.enumerated()), id: \.offset) { indexedAction in
                        let contextAction = indexedAction.element
                        if contextAction.isDestructive {
                            Button(contextAction.title, role: .destructive, action: contextAction.action)
                        } else {
                            Button(contextAction.title, action: contextAction.action)
                        }
                    }
                }
        }
    }

    @ViewBuilder
    private var button: some View {
        let accessibleBase = Button(item.title, action: item.action)
            .controlSize(style.controlSize)
            .lineLimit(1)
            .accessibilityIdentifier("clipboard-collection-\(item.id.id)")
            .accessibilityValue(
                item.isSelected
                    ? Text("state.selected")
                    : Text("label.not_selected")
            )

        if item.canMoveLeft && item.canMoveRight {
            accessibleBase
                .accessibilityAction(named: Text("action.move_left"), item.onMoveLeft)
                .accessibilityAction(named: Text("action.move_right"), item.onMoveRight)
        } else if item.canMoveLeft {
            accessibleBase.accessibilityAction(named: Text("action.move_left"), item.onMoveLeft)
        } else if item.canMoveRight {
            accessibleBase.accessibilityAction(named: Text("action.move_right"), item.onMoveRight)
        } else {
            accessibleBase
        }
    }

    private func acceptDrop(_ payloads: [PinboardItemDragPayload]) -> Bool {
        guard let onDropPayloads = item.onDropPayloads else { return false }
        return onDropPayloads(payloads)
    }
}
#endif

private struct ClipboardCollectionChipLabel: View {
    let title: String
    let isSelected: Bool
    let isDropTargeted: Bool
    let style: ClipboardCollectionStripStyle

    let colorHex: String?

    var body: some View {
        HStack(spacing: 5) {
            if let colorHex, let color = Color(hex: colorHex) {
                Circle()
                    .fill(color)
                    .frame(width: style.dotSize, height: style.dotSize)
            }
            Text(title)
                .font(font)
                .foregroundStyle(foregroundStyle)
                .lineLimit(1)
        }
        .padding(.horizontal, style.horizontalPadding)
        .frame(height: style.height)
            .background {
                if isSelected || isDropTargeted {
                    Capsule()
                        .fill(Color(nsColor: .controlBackgroundColor))
                        .background(.regularMaterial, in: Capsule())
                }
            }
            .clipShape(Capsule())
            .contentShape(Capsule())
            .allowsHitTesting(false)
    }

    private var font: Font {
        switch style {
        case .shelf: .callout.weight(.medium)
        case .sidePanel: .system(size: 12, weight: .semibold)
        }
    }

    private var foregroundStyle: Color {
        switch style {
        case .shelf:
            .primary
        case .sidePanel:
            isSelected ? .primary : .primary.opacity(0.72)
        }
    }
}

private struct AppKitClipboardCollectionStrip: NSViewRepresentable {
    let items: [ClipboardCollectionStripItem]
    let style: ClipboardCollectionStripStyle
    let onReorder: (ClipboardCollectionID, ClipboardCollectionID, Bool) -> Bool

    func makeCoordinator() -> Coordinator {
        Coordinator(items: items, style: style, onReorder: onReorder)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let layout = NSCollectionViewFlowLayout()
        layout.scrollDirection = .horizontal
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets()

        let collectionView = ClipboardCollectionView()
        collectionView.collectionViewLayout = layout
        collectionView.dataSource = context.coordinator
        collectionView.delegate = context.coordinator
        collectionView.isSelectable = true
        collectionView.allowsEmptySelection = true
        collectionView.backgroundColors = [.clear]
        collectionView.register(
            ClipboardCollectionViewItem.self,
            forItemWithIdentifier: ClipboardCollectionViewItem.reuseIdentifier
        )
        collectionView.registerForDraggedTypes(
            [Coordinator.reorderPasteboardType] + ClipboardCollectionDropPayloadDecoder.pasteboardTypes
        )
        collectionView.setDraggingSourceOperationMask(.move, forLocal: true)
        collectionView.onDraggingExited = { [weak coordinator = context.coordinator] in
            coordinator?.handleDraggingExited()
        }
        collectionView.onDraggingEnded = { [weak coordinator = context.coordinator] in
            coordinator?.handleDraggingEnded()
        }
        context.coordinator.collectionView = collectionView

        let scrollView = ClipboardCollectionScrollView()
        scrollView.drawsBackground = false
        scrollView.borderType = .noBorder
        scrollView.scrollerStyle = .overlay
        scrollView.autohidesScrollers = true
        scrollView.hasHorizontalScroller = false
        scrollView.horizontalScroller = nil
        scrollView.hasVerticalScroller = false
        scrollView.horizontalScrollElasticity = .automatic
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = collectionView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.update(items: items, style: style, onReorder: onReorder)
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegateFlowLayout {
        static let reorderPasteboardType = NSPasteboard.PasteboardType(
            "app.pastebuddy.clipboard-collection-id"
        )

        weak var collectionView: NSCollectionView?
        private var items: [ClipboardCollectionStripItem]
        private var committedItems: [ClipboardCollectionStripItem]
        private var style: ClipboardCollectionStripStyle
        private var onReorder: (ClipboardCollectionID, ClipboardCollectionID, Bool) -> Bool
        private var dropTargetID: ClipboardCollectionID?
        private var isReorderDragActive = false
        private var didAcceptReorderDrag = false
        private var hasAlignedSelectedItem = false
        private var dragReleaseTimer: Timer?

        init(
            items: [ClipboardCollectionStripItem],
            style: ClipboardCollectionStripStyle,
            onReorder: @escaping (ClipboardCollectionID, ClipboardCollectionID, Bool) -> Bool
        ) {
            self.items = items
            self.committedItems = items
            self.style = style
            self.onReorder = onReorder
            super.init()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePanelPointerDidEnd),
                name: .pasteBuddyPanelPointerDidEnd,
                object: nil
            )
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handlePinboardDragDidStart),
                name: .pasteBuddyPinboardDragDidStart,
                object: nil
            )
        }

        deinit {
            NotificationCenter.default.removeObserver(self)
        }

        @objc
        private func handlePinboardDragDidStart() {
            dragReleaseTimer?.invalidate()
            dragReleaseTimer = Timer.scheduledTimer(
                timeInterval: 0.05,
                target: self,
                selector: #selector(handleDragReleaseTimer),
                userInfo: nil,
                repeats: true
            )
        }

        @objc
        private func handleDragReleaseTimer() {
            guard (NSEvent.pressedMouseButtons & (1 << 0)) == 0 else { return }
            dragReleaseTimer?.invalidate()
            dragReleaseTimer = nil
            finishInProcessPinboardDrag()
        }

        @objc
        private func handlePanelPointerDidEnd() {
            finishInProcessPinboardDrag()
        }

        private func finishInProcessPinboardDrag() {
            guard let payload = PinboardItemDragPayload.activeInProcessPayload else { return }
            PinboardItemDragPayload.activeInProcessPayload = nil
            guard let collectionView,
                  let window = collectionView.window else { return }
            let windowPoint = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            let point = collectionView.convert(windowPoint, from: nil)
            for (index, item) in items.enumerated() where item.onDropPayloads != nil {
                let indexPath = IndexPath(item: index, section: 0)
                guard let frame = collectionView.layoutAttributesForItem(at: indexPath)?.frame else { continue }
                guard frame.contains(point) else { continue }
                _ = item.onDropPayloads?([payload])
                return
            }
        }

        func update(
            items: [ClipboardCollectionStripItem],
            style: ClipboardCollectionStripStyle,
            onReorder: @escaping (ClipboardCollectionID, ClipboardCollectionID, Bool) -> Bool
        ) {
            let previousSelectedID = self.items.first(where: \.isSelected)?.id
            self.style = style
            self.onReorder = onReorder

            if isReorderDragActive {
                // Keep the live provisional order owned by the drag session. Only refresh
                // chip metadata and the committed baseline for a later revert/commit.
                committedItems = replacingMetadata(in: committedItems, with: items)
                self.items = replacingMetadata(in: self.items, with: items)
                if let collectionView {
                    reconfigureVisibleItems(in: collectionView)
                }
                return
            }

            let oldSnapshot = self.items.map(ItemSnapshot.init)
            let newSnapshot = items.map(ItemSnapshot.init)
            let indexMove = ClipboardCollectionIndexMoveResolver.move(
                from: self.items.map(\.id),
                to: items.map(\.id)
            )
            let isPureReorder = oldSnapshot.count == newSnapshot.count
                && oldSnapshot.allSatisfy(newSnapshot.contains)
            committedItems = items
            self.items = items
            let selectedIDChanged = previousSelectedID != items.first(where: \.isSelected)?.id
            scrollSelectedItemIntoViewIfNeeded(force: selectedIDChanged)
            guard let collectionView else { return }
            guard oldSnapshot != newSnapshot else {
                reconfigureVisibleItems(in: collectionView)
                return
            }
            // Accessibility move left/right and other non-drag order changes still animate here.
            if isPureReorder, let indexMove {
                animateMove(indexMove, in: collectionView)
                return
            }
            reloadPreservingScroll(in: collectionView)
        }

        private func scrollSelectedItemIntoViewIfNeeded(force: Bool = false) {
            guard force || !hasAlignedSelectedItem else { return }
            DispatchQueue.main.async { [weak self, weak collectionView] in
                guard let self,
                      let collectionView,
                      let selectedIndex = self.items.firstIndex(where: \.isSelected) else { return }
                collectionView.layoutSubtreeIfNeeded()
                let indexPath = IndexPath(item: selectedIndex, section: 0)
                guard collectionView.layoutAttributesForItem(at: indexPath) != nil else { return }
                collectionView.scrollToItems(
                    at: [indexPath],
                    scrollPosition: .nearestHorizontalEdge
                )
                self.hasAlignedSelectedItem = true
            }
        }

        private func dropConfiguration(
            for model: ClipboardCollectionStripItem
        ) -> ClipboardCollectionItemDropConfiguration? {
            guard let onDropPayloads = model.onDropPayloads else { return nil }
            return ClipboardCollectionItemDropConfiguration(
                validate: { draggingInfo in
                    ClipboardCollectionDropPayloadDecoder.pasteboardCanDecodePayloads(
                        draggingInfo.draggingPasteboard
                    )
                },
                accept: { draggingInfo in
                    let payloads = ClipboardCollectionDropPayloadDecoder.payloads(
                        from: draggingInfo.draggingPasteboard
                    )
                    return !payloads.isEmpty && onDropPayloads(payloads)
                },
                setTargeted: { [weak self] targeted in
                    guard let self else { return }
                    if targeted {
                        self.setDropTarget(model.id)
                    } else if self.dropTargetID == model.id {
                        self.setDropTarget(nil)
                    }
                }
            )
        }

        private func reconfigureVisibleItems(in collectionView: NSCollectionView) {
            for case let item as ClipboardCollectionViewItem in collectionView.visibleItems() {
                guard let indexPath = collectionView.indexPath(for: item),
                      items.indices.contains(indexPath.item) else { continue }
                let model = items[indexPath.item]
                item.configure(
                    model: model,
                    style: style,
                    isDropTargeted: dropTargetID == model.id,
                    dropConfiguration: dropConfiguration(for: model)
                )
            }
        }

        func numberOfSections(in collectionView: NSCollectionView) -> Int { 1 }

        func collectionView(
            _ collectionView: NSCollectionView,
            numberOfItemsInSection section: Int
        ) -> Int {
            items.count
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            itemForRepresentedObjectAt indexPath: IndexPath
        ) -> NSCollectionViewItem {
            guard let item = collectionView.makeItem(
                withIdentifier: ClipboardCollectionViewItem.reuseIdentifier,
                for: indexPath
            ) as? ClipboardCollectionViewItem else {
                return NSCollectionViewItem()
            }
            let model = items[indexPath.item]
            item.configure(
                model: model,
                style: style,
                isDropTargeted: dropTargetID == model.id,
                dropConfiguration: dropConfiguration(for: model)
            )
            return item
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            layout collectionViewLayout: NSCollectionViewLayout,
            sizeForItemAt indexPath: IndexPath
        ) -> NSSize {
            let model = items[indexPath.item]
            return NSSize(width: style.itemWidth(for: model.title, colorHex: model.colorHex), height: style.height)
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            pasteboardWriterForItemAt indexPath: IndexPath
        ) -> NSPasteboardWriting? {
            guard items.indices.contains(indexPath.item) else { return nil }
            let writer = NSPasteboardItem()
            writer.setString(items[indexPath.item].id.id, forType: Self.reorderPasteboardType)
            return writer
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            validateDrop draggingInfo: NSDraggingInfo,
            proposedIndexPath proposedDropIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
            dropOperation proposedDropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>
        ) -> NSDragOperation {
            if let source = sourceCollectionID(from: draggingInfo.draggingPasteboard) {
                proposedDropOperation.pointee = .before
                clearDropTarget()
                beginReorderDragIfNeeded()
                applyProvisionalReorder(
                    source: source,
                    proposedIndex: (proposedDropIndexPath.pointee as IndexPath).item
                )
                return .move
            }

            revertProvisionalReorderIfNeeded()
            guard let target = externalDropTarget(
                proposedDropIndexPath.pointee as IndexPath
            ), target.onDropPayloads != nil else {
                clearDropTarget()
                return []
            }
            proposedDropOperation.pointee = .on
            setDropTarget(target.id)
            return .copy
        }

        func collectionView(
            _ collectionView: NSCollectionView,
            acceptDrop draggingInfo: NSDraggingInfo,
            indexPath: IndexPath,
            dropOperation: NSCollectionView.DropOperation
        ) -> Bool {
            defer { clearDropTarget() }
            if let source = sourceCollectionID(from: draggingInfo.draggingPasteboard) {
                // Live validateDrop already moved chips to the target slots. Commit that
                // provisional order from the drag session instead of re-deriving from
                // indexPath against the already-mutated array (which would no-op).
                beginReorderDragIfNeeded()
                if items.map(\.id) == committedItems.map(\.id) {
                    applyProvisionalReorder(source: source, proposedIndex: indexPath.item)
                }
                if items.map(\.id) == committedItems.map(\.id) {
                    didAcceptReorderDrag = true
                    return true
                }
                guard let destination = ClipboardCollectionReorderResolver.commitDestination(
                    source: source,
                    in: items.map(\.id)
                ) else {
                    revertProvisionalReorderIfNeeded()
                    return false
                }
                let succeeded = onReorder(source, destination.target, destination.afterTarget)
                if succeeded {
                    didAcceptReorderDrag = true
                    committedItems = items
                } else {
                    revertProvisionalReorderIfNeeded()
                }
                return succeeded
            }

            guard dropOperation == .on,
                  let target = externalDropTarget(indexPath),
                  let onDropPayloads = target.onDropPayloads else {
                return false
            }
            let payloads = ClipboardCollectionDropPayloadDecoder.payloads(
                from: draggingInfo.draggingPasteboard
            )
            return !payloads.isEmpty && onDropPayloads(payloads)
        }

        func handleDraggingExited() {
            clearDropTarget()
        }

        func handleDraggingEnded() {
            clearDropTarget()
            if isReorderDragActive, !didAcceptReorderDrag {
                revertProvisionalReorderIfNeeded()
            }
            isReorderDragActive = false
            didAcceptReorderDrag = false
        }

        func clearDropTarget() {
            setDropTarget(nil)
        }

        private func beginReorderDragIfNeeded() {
            guard !isReorderDragActive else { return }
            isReorderDragActive = true
            didAcceptReorderDrag = false
            committedItems = items
        }

        private func applyProvisionalReorder(
            source: ClipboardCollectionID,
            proposedIndex: Int
        ) {
            guard let collectionView,
                  let sourceIndex = items.firstIndex(where: { $0.id == source }),
                  let destination = ClipboardCollectionReorderResolver.provisionalDestination(
                    sourceIndex: sourceIndex,
                    proposedIndex: proposedIndex
                  ),
                  items.indices.contains(destination) else { return }

            var reordered = items
            let moved = reordered.remove(at: sourceIndex)
            reordered.insert(moved, at: destination)
            guard let indexMove = ClipboardCollectionIndexMoveResolver.move(
                from: items.map(\.id),
                to: reordered.map(\.id)
            ) else { return }

            items = reordered
            animateMove(indexMove, in: collectionView)
        }

        private func revertProvisionalReorderIfNeeded() {
            guard isReorderDragActive, !didAcceptReorderDrag else { return }
            guard items.map(\.id) != committedItems.map(\.id) else {
                items = committedItems
                return
            }
            let previousIDs = items.map(\.id)
            let committedIDs = committedItems.map(\.id)
            items = committedItems
            guard let collectionView else { return }
            if let indexMove = ClipboardCollectionIndexMoveResolver.move(
                from: previousIDs,
                to: committedIDs
            ) {
                animateMove(indexMove, in: collectionView)
            } else {
                reloadPreservingScroll(in: collectionView)
            }
        }

        private func animateMove(
            _ indexMove: ClipboardCollectionIndexMove,
            in collectionView: NSCollectionView
        ) {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.22
                context.allowsImplicitAnimation = true
                collectionView.performBatchUpdates({
                    collectionView.moveItem(
                        at: IndexPath(item: indexMove.source, section: 0),
                        to: IndexPath(item: indexMove.destination, section: 0)
                    )
                }, completionHandler: { [weak self, weak collectionView] _ in
                    guard let self, let collectionView else { return }
                    self.reconfigureVisibleItems(in: collectionView)
                })
            }
        }

        private func reloadPreservingScroll(in collectionView: NSCollectionView) {
            let scrollView = collectionView.enclosingScrollView
            let visibleOrigin = scrollView?.contentView.bounds.origin
            collectionView.reloadData()
            if let scrollView, let visibleOrigin {
                scrollView.contentView.scroll(to: visibleOrigin)
                scrollView.reflectScrolledClipView(scrollView.contentView)
            }
        }

        private func replacingMetadata(
            in current: [ClipboardCollectionStripItem],
            with incoming: [ClipboardCollectionStripItem]
        ) -> [ClipboardCollectionStripItem] {
            let incomingByID = Dictionary(uniqueKeysWithValues: incoming.map { ($0.id, $0) })
            return current.compactMap { incomingByID[$0.id] }
        }

        private func setDropTarget(_ id: ClipboardCollectionID?) {
            guard dropTargetID != id else { return }
            let changedIDs = [dropTargetID, id].compactMap { $0 }
            dropTargetID = id
            guard let collectionView else { return }
            let indexPaths = Set(changedIDs.compactMap { changedID in
                items.firstIndex(where: { $0.id == changedID }).map {
                    IndexPath(item: $0, section: 0)
                }
            })
            collectionView.reloadItems(at: indexPaths)
        }

        private func sourceCollectionID(from pasteboard: NSPasteboard) -> ClipboardCollectionID? {
            guard let identifier = pasteboard.string(forType: Self.reorderPasteboardType) else {
                return nil
            }
            return items.first(where: { $0.id.id == identifier })?.id
                ?? committedItems.first(where: { $0.id.id == identifier })?.id
        }

        private func externalDropTarget(
            _ indexPath: IndexPath
        ) -> ClipboardCollectionStripItem? {
            guard !items.isEmpty else { return nil }
            return items[min(indexPath.item, items.index(before: items.endIndex))]
        }
    }
}

@MainActor
private final class ClipboardCollectionScrollView: NSScrollView {
    override var hasHorizontalScroller: Bool {
        get { false }
        set {}
    }

    override var horizontalScroller: NSScroller? {
        get { nil }
        set {}
    }

    override func flashScrollers() {}
}

private struct ClipboardCollectionItemDropConfiguration {
    let validate: (NSDraggingInfo) -> Bool
    let accept: (NSDraggingInfo) -> Bool
    let setTargeted: (Bool) -> Void
}

private struct ItemSnapshot: Equatable {
    let id: ClipboardCollectionID
    let title: String
    let isSelected: Bool
    let acceptsDrop: Bool

    init(_ item: ClipboardCollectionStripItem) {
        id = item.id
        title = item.title
        isSelected = item.isSelected
        acceptsDrop = item.onDropPayloads != nil
    }
}

@MainActor
private final class ClipboardCollectionView: NSCollectionView {
    var onDraggingExited: (() -> Void)?
    var onDraggingEnded: (() -> Void)?

    override func draggingExited(_ sender: NSDraggingInfo?) {
        super.draggingExited(sender)
        onDraggingExited?()
    }

    override func draggingEnded(_ sender: NSDraggingInfo) {
        super.draggingEnded(sender)
        onDraggingEnded?()
    }
}

@MainActor
private final class ClipboardCollectionViewItem: NSCollectionViewItem {
    static let reuseIdentifier = NSUserInterfaceItemIdentifier("ClipboardCollectionViewItem")

    private var hostingView: NSHostingView<ClipboardCollectionChipLabel>?

    override func loadView() {
        view = ClipboardCollectionItemView()
        view.wantsLayer = true
        view.layer?.backgroundColor = NSColor.clear.cgColor
    }

    func configure(
        model: ClipboardCollectionStripItem,
        style: ClipboardCollectionStripStyle,
        isDropTargeted: Bool,
        dropConfiguration: ClipboardCollectionItemDropConfiguration?
    ) {
        let itemView = view as? ClipboardCollectionItemView
        itemView?.activation = model.action
        itemView?.dropConfiguration = dropConfiguration
        itemView?.contextActions = model.contextActions
        let rootView = ClipboardCollectionChipLabel(
            title: model.title,
            isSelected: model.isSelected,
            isDropTargeted: isDropTargeted,
            style: style,
            colorHex: model.colorHex
        )
        if let hostingView {
            hostingView.rootView = rootView
        } else {
            let hostingView = ClipboardCollectionLabelHostingView(rootView: rootView)
            hostingView.translatesAutoresizingMaskIntoConstraints = false
            hostingView.sizingOptions = []
            hostingView.wantsLayer = true
            hostingView.layer?.backgroundColor = NSColor.clear.cgColor
            view.addSubview(hostingView)
            NSLayoutConstraint.activate([
                hostingView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
                hostingView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
                hostingView.topAnchor.constraint(equalTo: view.topAnchor),
                hostingView.bottomAnchor.constraint(equalTo: view.bottomAnchor),
            ])
            self.hostingView = hostingView
        }

        view.setAccessibilityElement(true)
        view.setAccessibilityRole(.button)
        view.setAccessibilityLabel(model.title)
        view.setAccessibilityValue(
            model.isSelected
                ? NSLocalizedString("state.selected", comment: "")
                : NSLocalizedString("label.not_selected", comment: "")
        )
        var actions: [NSAccessibilityCustomAction] = []
        if model.canMoveLeft {
            actions.append(NSAccessibilityCustomAction(
                name: NSLocalizedString("action.move_left", comment: ""),
                handler: {
                    model.onMoveLeft()
                    return true
                }
            ))
        }
        if model.canMoveRight {
            actions.append(NSAccessibilityCustomAction(
                name: NSLocalizedString("action.move_right", comment: ""),
                handler: {
                    model.onMoveRight()
                    return true
                }
            ))
        }
        for contextAction in model.contextActions {
            actions.append(NSAccessibilityCustomAction(
                name: contextAction.title,
                handler: {
                    contextAction.action()
                    return true
                }
            ))
        }
        view.setAccessibilityCustomActions(actions)
    }
}

@MainActor
private final class ClipboardCollectionItemView: NSView {
    var activation: (() -> Void)?
    var dropConfiguration: ClipboardCollectionItemDropConfiguration?
    var contextActions: [ClipboardCollectionStripContextAction] = []

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        installClickRecognizer()
        registerForDraggedTypes(ClipboardCollectionDropPayloadDecoder.pasteboardTypes)
    }

    required init?(coder: NSCoder) {
        super.init(coder: coder)
        installClickRecognizer()
        registerForDraggedTypes(ClipboardCollectionDropPayloadDecoder.pasteboardTypes)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        return dragOperation(for: sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragOperation(for: sender)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        dropConfiguration?.setTargeted(false)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { dropConfiguration?.setTargeted(false) }
        return dropConfiguration?.accept(sender) == true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        dropConfiguration?.setTargeted(false)
    }

    private func dragOperation(for sender: NSDraggingInfo) -> NSDragOperation {
        guard dropConfiguration?.validate(sender) == true else {
            dropConfiguration?.setTargeted(false)
            return []
        }
        dropConfiguration?.setTargeted(true)
        return .copy
    }

    private func installClickRecognizer() {
        let recognizer = NSClickGestureRecognizer(
            target: self,
            action: #selector(activateFromClick)
        )
        recognizer.delaysPrimaryMouseButtonEvents = false
        addGestureRecognizer(recognizer)
    }

    @objc
    private func activateFromClick(_ recognizer: NSClickGestureRecognizer) {
        guard recognizer.state == .ended else { return }
        activation?()
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        guard !contextActions.isEmpty else { return super.menu(for: event) }
        let menu = NSMenu()
        for contextAction in contextActions {
            let item = ClipboardCollectionMenuItem(
                title: contextAction.title,
                action: #selector(performContextAction(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.actionHandler = contextAction.action
            if contextAction.isDestructive {
                item.attributedTitle = NSAttributedString(
                    string: contextAction.title,
                    attributes: [.foregroundColor: NSColor.systemRed]
                )
            }
            menu.addItem(item)
        }
        return menu
    }

    @objc
    private func performContextAction(_ sender: NSMenuItem) {
        guard let item = sender as? ClipboardCollectionMenuItem else { return }
        item.actionHandler?()
    }

    override func accessibilityPerformPress() -> Bool {
        guard let activation else { return false }
        activation()
        return true
    }
}

private final class ClipboardCollectionMenuItem: NSMenuItem {
    var actionHandler: (() -> Void)?
}

@MainActor
private final class ClipboardCollectionLabelHostingView:
    NSHostingView<ClipboardCollectionChipLabel>
{
    override func hitTest(_ point: NSPoint) -> NSView? {
        nil
    }
}
