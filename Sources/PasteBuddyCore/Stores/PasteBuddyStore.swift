import CryptoKit
import Foundation
import Observation

@MainActor
@Observable
public final class PasteBuddyStore {
    public var snapshot: PasteBuddySnapshot {
        didSet { bumpDataRevision() }
    }
    public var selectedScope: PasteScope {
        didSet { bumpQueryRevision() }
    }
    public var selectedItemID: UUID?
    public var selectedItemIDs: Set<UUID>
    public var searchQuery: String {
        didSet { bumpQueryRevision() }
    }
    public var lastErrorMessage: String?
    public private(set) var historyQueryErrorMessage: String?
    public var isPasteStackActive: Bool {
        didSet { bumpQueryRevision() }
    }
    public var pasteStackItems: [ClipboardItem] {
        didSet { bumpQueryRevision() }
    }
    public var pasteStackDirection: PasteStackDirection {
        didSet { bumpQueryRevision() }
    }
    public var contentTypeFilter: ClipboardContentType? {
        didSet { bumpQueryRevision() }
    }
    public var sourceAppFilter: String? {
        didSet { bumpQueryRevision() }
    }
    public var deviceFilter: String? {
        didSet { bumpQueryRevision() }
    }
    public var dateFilter: ClipboardDateFilter {
        didSet { bumpQueryRevision() }
    }
    public var lastDeletedItem: DeletedClipboardItem?
    public var lastDeletedItems: [DeletedClipboardItem]
    private var lastDeletionPasteStackItems: [ClipboardItem]
    public var lastDirectPasteResult: DirectPasteResult?
    public var requestedSettingsDestination: MacSettingsDestination?
    public var historyUnlockedAt: Date? {
        didSet { bumpQueryRevision() }
    }
    public private(set) var presentationRevision: Int
    public private(set) var dataRevision: Int
    public private(set) var queryRevision: Int
    public private(set) var repositorySyncedDataRevision: Int?
    public var isHistoryQueryTransitioning: Bool {
        clipboardRepository != nil
            && isRepositorySyncInFlight
            && repositorySyncedDataRevision != dataRevision
    }

    private var diskStore: EncryptedSnapshotStore?
    private let historyUnlockAuthenticator: any HistoryUnlockAuthenticating
    @ObservationIgnored private let persistenceActor: SnapshotPersistenceActor?
    @ObservationIgnored private let clipboardRepository: ClipboardItemRepository?
    @ObservationIgnored private let repositorySyncActor: ClipboardRepositorySyncActor?
    @ObservationIgnored private let defaultPersistenceInitializationErrorMessage: String?
    @ObservationIgnored private var presentationCache = PasteBuddyPresentationCache()
    @ObservationIgnored private var pendingSaveTask: Task<Void, Never>?
    @ObservationIgnored private var isRepositorySyncInFlight = false
    @ObservationIgnored private var repositoryNeedsBootstrap: Bool
    @ObservationIgnored private var repositoryUsesBoundedHistoryCache = false
    @ObservationIgnored private var repositoryWriteFailed = false
    @ObservationIgnored private var pendingRepositoryItemIDs: Set<UUID> = []
    @ObservationIgnored private let saveDebounceNanoseconds: UInt64?
    @ObservationIgnored private var dedupeIndex: [PasteBuddyDedupeKey: UUID] = [:]
    @ObservationIgnored private var linkPreviewMetadataRequests: Set<UUID> = []
    @ObservationIgnored private var completedLinkPreviewMetadataRequests: Set<UUID> = []
    /// Fired after link-preview enrichment persists richer metadata, so hosts
    /// can forward the upgraded item to peers that cannot fetch it themselves.
    @ObservationIgnored public var onLinkPreviewMetadataEnriched: (@MainActor (ClipboardItem) -> Void)?
    @ObservationIgnored public var onShortcutConfigurationChanged: (@MainActor (ShortcutConfiguration) -> Void)?
    @ObservationIgnored public var onScreenSharingVisibilityChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onMCPServerConfigurationChanged: (@MainActor (Bool) -> Void)?
    @ObservationIgnored public var onMCPAccessRevoked: (@MainActor () -> Void)?
    @ObservationIgnored var beforeRepositorySyncCommitForTesting: (() -> Void)?

    private static let initialHistoryCacheLimit = 80
    private static let maxHistoryCacheLimit = 2_000
    private static let defaultHistoryPageLimit = 100
    private static let defaultSaveDebounceNanoseconds: UInt64 = 350_000_000

    public nonisolated static var defaultDeviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "This Mac"
        #else
        "This Device"
        #endif
    }

    private func bumpPresentationRevision() {
        presentationRevision &+= 1
    }

    private func bumpDataRevision() {
        dataRevision &+= 1
        bumpPresentationRevision()
    }

    private func bumpQueryRevision() {
        queryRevision &+= 1
        historyQueryErrorMessage = nil
        bumpPresentationRevision()
    }

    public init(
        diskStore: EncryptedSnapshotStore? = nil,
        clipboardRepository: ClipboardItemRepository? = nil,
        saveDebounceNanoseconds: UInt64? = nil,
        historyUnlockAuthenticator: any HistoryUnlockAuthenticating = SystemHistoryUnlockAuthenticator()
    ) {
        let usesDefaultDiskStore = diskStore == nil
        var defaultPersistenceInitializationErrorMessage: String?
        let resolvedDiskStore: EncryptedSnapshotStore?
        if let diskStore {
            resolvedDiskStore = diskStore
        } else {
            do {
                resolvedDiskStore = try EncryptedSnapshotStore.defaultStore(storageMode: .standard)
            } catch {
                defaultPersistenceInitializationErrorMessage = error.localizedDescription
                resolvedDiskStore = nil
            }
        }
        let resolvedClipboardRepository: ClipboardItemRepository?
        if let clipboardRepository {
            resolvedClipboardRepository = clipboardRepository
        } else if diskStore == nil {
            do {
                resolvedClipboardRepository = ClipboardItemRepository(
                    database: try PasteBuddyDatabase(fileURL: PasteBuddyDatabase.defaultDatabaseURL())
                )
            } catch {
                defaultPersistenceInitializationErrorMessage = error.localizedDescription
                resolvedClipboardRepository = nil
            }
        } else {
            resolvedClipboardRepository = nil
        }
        var initialSnapshot = PasteBuddySnapshot()
        initialSnapshot.security.storageMode = resolvedDiskStore?.storageMode ?? .standard
        self.diskStore = resolvedDiskStore
        self.historyUnlockAuthenticator = historyUnlockAuthenticator
        self.persistenceActor = resolvedDiskStore.map(SnapshotPersistenceActor.init(diskStore:))
        self.clipboardRepository = resolvedClipboardRepository
        self.repositorySyncActor = resolvedClipboardRepository.map(ClipboardRepositorySyncActor.init(repository:))
        self.defaultPersistenceInitializationErrorMessage = defaultPersistenceInitializationErrorMessage
        self.repositoryNeedsBootstrap = resolvedClipboardRepository != nil
        self.saveDebounceNanoseconds = saveDebounceNanoseconds ?? (usesDefaultDiskStore ? Self.defaultSaveDebounceNanoseconds : nil)
        self.snapshot = initialSnapshot
        self.selectedScope = .history
        self.selectedItemID = nil
        self.selectedItemIDs = []
        self.searchQuery = ""
        self.historyQueryErrorMessage = nil
        self.isPasteStackActive = false
        self.pasteStackItems = []
        self.pasteStackDirection = .topToBottom
        self.contentTypeFilter = nil
        self.sourceAppFilter = nil
        self.deviceFilter = nil
        self.dateFilter = .any
        self.lastDeletedItem = nil
        self.lastDeletedItems = []
        self.lastDeletionPasteStackItems = []
        self.lastDirectPasteResult = nil
        self.requestedSettingsDestination = nil
        self.historyUnlockedAt = nil
        self.presentationRevision = 0
        self.dataRevision = 0
        self.queryRevision = 0
        self.repositorySyncedDataRevision = nil
    }

    public func load() {
        if let defaultPersistenceInitializationErrorMessage {
            historyQueryErrorMessage = defaultPersistenceInitializationErrorMessage
            lastErrorMessage = defaultPersistenceInitializationErrorMessage
            return
        }
        guard let diskStore else { return }
        do {
            let repositoryHasStoredSnapshot = try clipboardRepository?.hasStoredSnapshot() == true
            pendingRepositoryItemIDs.removeAll()
            var recoveredSettingsBehavior = false
            var loadedSnapshot: PasteBuddySnapshot
            if repositoryHasStoredSnapshot, let clipboardRepository {
                var repositorySnapshot = try clipboardRepository.exportSnapshot(
                    hydrateAssets: false,
                    itemLimit: Self.initialHistoryCacheLimit
                )
                if try !clipboardRepository.hasStoredSettingsBehaviorMetadata() {
                    repositorySnapshot.settingsBehavior = try diskStore.load().settingsBehavior
                    recoveredSettingsBehavior = true
                }
                loadedSnapshot = repositorySnapshot
            } else {
                loadedSnapshot = try diskStore.load()
            }
            if !repositoryHasStoredSnapshot,
               Self.needsExternalAssetHydration(loadedSnapshot),
               let clipboardRepository {
                let repositorySnapshot = try clipboardRepository.exportSnapshot(hydrateAssets: false)
                if !repositorySnapshot.items.isEmpty || loadedSnapshot.items.isEmpty {
                    loadedSnapshot = repositorySnapshot
                }
            }
            snapshot = loadedSnapshot
            let didMigrateSnapshot = snapshot.migrateIfNeeded()
            let repairedShortcutConfiguration = repairLoadedShortcutConfigurationIfNeeded()
            if let loadedStorageMode = diskStore.lastLoadedStorageMode {
                snapshot.security.storageMode = loadedStorageMode
                diskStore.storageMode = loadedStorageMode
            } else {
                diskStore.storageMode = snapshot.security.storageMode
            }
            if snapshot.security.requiresBiometricUnlock {
                lockHistory()
            } else {
                historyUnlockedAt = Date()
            }
            if !repositoryHasStoredSnapshot {
                refreshDerivedDocumentsIfNeeded()
            }
            rebuildDedupeIndex()
            if clipboardRepository != nil {
                if repositoryHasStoredSnapshot {
                    if recoveredSettingsBehavior, let clipboardRepository {
                        try clipboardRepository.saveMetadata(from: snapshot)
                    }
                    repositoryNeedsBootstrap = false
                    repositoryUsesBoundedHistoryCache = true
                    markClipboardRepositorySynced(to: dataRevision)
                } else {
                    if syncClipboardRepositoryFromSnapshot() {
                        boundHistoryCacheIfNeeded()
                        markClipboardRepositorySynced(to: dataRevision)
                    }
                }
            }
            let filteredIDs = Set(filteredItems.map(\.id))
            let preservedSelectedIDs = selectedItemIDs.filter { filteredIDs.contains($0) }
            if !preservedSelectedIDs.isEmpty {
                selectedItemIDs = preservedSelectedIDs
                selectedItemID = preservedSelectedIDs.first
            } else {
                selectedItemID = filteredItems.first?.id
                selectedItemIDs = selectedItemID.map { [$0] } ?? []
            }
            if repairedShortcutConfiguration || didMigrateSnapshot {
                save()
            }
        } catch {
            historyQueryErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
        }
    }

    public func loadAsync() async {
        if let defaultPersistenceInitializationErrorMessage {
            historyQueryErrorMessage = defaultPersistenceInitializationErrorMessage
            lastErrorMessage = defaultPersistenceInitializationErrorMessage
            return
        }
        guard let persistenceActor else { return }
        do {
            let repositoryHasStoredSnapshot = try await repositorySyncActor?.hasStoredSnapshot() == true
            pendingRepositoryItemIDs.removeAll()
            var recoveredSettingsBehavior = false
            let result: SnapshotPersistenceLoadResult
            if repositoryHasStoredSnapshot, let repositorySyncActor {
                var repositorySnapshot = try await repositorySyncActor.exportSnapshot(
                    hydrateAssets: false,
                    itemLimit: Self.initialHistoryCacheLimit
                )
                if try await !repositorySyncActor.hasStoredSettingsBehaviorMetadata() {
                    repositorySnapshot.settingsBehavior = try await persistenceActor.load().snapshot.settingsBehavior
                    recoveredSettingsBehavior = true
                }
                result = SnapshotPersistenceLoadResult(
                    snapshot: repositorySnapshot,
                    loadedStorageMode: repositorySnapshot.security.storageMode
                )
            } else {
                result = try await persistenceActor.load()
            }
            var loadedSnapshot = result.snapshot
            if !repositoryHasStoredSnapshot,
               Self.needsExternalAssetHydration(loadedSnapshot),
               let repositorySyncActor {
                let repositorySnapshot = try await repositorySyncActor.exportSnapshot(hydrateAssets: false)
                if !repositorySnapshot.items.isEmpty || loadedSnapshot.items.isEmpty {
                    loadedSnapshot = repositorySnapshot
                }
            }
            snapshot = loadedSnapshot
            let didMigrateSnapshot = snapshot.migrateIfNeeded()
            let repairedShortcutConfiguration = repairLoadedShortcutConfigurationIfNeeded()
            if let loadedStorageMode = result.loadedStorageMode {
                snapshot.security.storageMode = loadedStorageMode
                diskStore?.storageMode = loadedStorageMode
            } else {
                diskStore?.storageMode = snapshot.security.storageMode
            }
            if snapshot.security.requiresBiometricUnlock {
                lockHistory()
            } else {
                historyUnlockedAt = Date()
            }
            if !repositoryHasStoredSnapshot {
                refreshDerivedDocumentsIfNeeded()
            }
            rebuildDedupeIndex()
            if let repositorySyncActor {
                if repositoryHasStoredSnapshot {
                    if recoveredSettingsBehavior {
                        try await repositorySyncActor.saveMetadata(from: snapshot)
                    }
                    repositoryNeedsBootstrap = false
                    repositoryUsesBoundedHistoryCache = true
                    markClipboardRepositorySynced(to: dataRevision)
                } else {
                    let snapshotToSync = snapshot
                    let dataRevisionToSync = dataRevision
                    isRepositorySyncInFlight = true
                    _ = try await repositorySyncActor.synchronize(with: snapshotToSync)
                    beforeRepositorySyncCommitForTesting?()
                    guard dataRevision == dataRevisionToSync else {
                        isRepositorySyncInFlight = false
                        return
                    }
                    repositoryNeedsBootstrap = false
                    repositoryUsesBoundedHistoryCache = true
                    boundHistoryCacheIfNeeded()
                    markClipboardRepositorySynced(to: dataRevision)
                }
            }
            selectedItemID = filteredItems.first?.id
            selectedItemIDs = selectedItemID.map { [$0] } ?? []
            if repairedShortcutConfiguration || didMigrateSnapshot {
                save()
            }
        } catch {
            isRepositorySyncInFlight = false
            if repositorySyncActor != nil {
                repositorySyncedDataRevision = nil
                repositoryWriteFailed = true
                historyQueryErrorMessage = error.localizedDescription
            }
            lastErrorMessage = error.localizedDescription
        }
    }

    public func save() {
        guard let saveDebounceNanoseconds else {
            saveImmediately()
            return
        }
        scheduleSave(delayNanoseconds: saveDebounceNanoseconds)
    }

    @discardableResult
    private func repairLoadedShortcutConfigurationIfNeeded() -> Bool {
        let binding = snapshot.shortcuts.showHidePanel
        guard binding.isEnabled,
              (!binding.isValidShowHidePanelShortcut
                  || binding.effectivePhysicalKeyCode == nil) else {
            return false
        }
        snapshot.shortcuts.showHidePanel = ShortcutConfiguration().showHidePanel
        return true
    }

    private func saveAndFlush() {
        guard saveDebounceNanoseconds != nil else {
            saveImmediately()
            return
        }
        scheduleSave(delayNanoseconds: 0)
    }

    private func savePinboardMembershipsImmediately(
        _ pinboards: [Pinboard],
        repositorySupportsTargetedUpdate: Bool
    ) {
        guard let saveDebounceNanoseconds else {
            saveImmediately()
            return
        }
        scheduleSave(
            delayNanoseconds: 0,
            pinboardsToUpsert: repositorySupportsTargetedUpdate ? pinboards : nil,
            persistenceDelayNanoseconds: saveDebounceNanoseconds
        )
    }

    public func flushPendingSave() async {
        guard defaultPersistenceInitializationErrorMessage == nil,
              let persistenceActor else {
            historyQueryErrorMessage = defaultPersistenceInitializationErrorMessage
            lastErrorMessage = defaultPersistenceInitializationErrorMessage
            return
        }
        pendingSaveTask?.cancel()
        pendingSaveTask = nil
        let snapshotToSave = snapshot
        let dataRevisionToSync = dataRevision
        let hasRepository = repositorySyncActor != nil || clipboardRepository != nil
        let needsRepositoryBootstrap = repositoryNeedsBootstrap
        isRepositorySyncInFlight = repositorySyncActor != nil
        do {
            if let repositorySyncActor {
                if repositoryWriteFailed {
                    throw PasteBuddyDatabaseError.repositoryOutOfSync
                }
                if needsRepositoryBootstrap {
                    _ = try await repositorySyncActor.synchronize(with: snapshotToSave)
                } else {
                    try await repositorySyncActor.synchronizePinboards(with: snapshotToSave.pinboards)
                    try await repositorySyncActor.saveMetadata(from: snapshotToSave)
                }
                beforeRepositorySyncCommitForTesting?()
                guard dataRevision == dataRevisionToSync else {
                    isRepositorySyncInFlight = false
                    return
                }
                if needsRepositoryBootstrap {
                    repositoryNeedsBootstrap = false
                    repositoryUsesBoundedHistoryCache = true
                    boundHistoryCacheIfNeeded()
                }
                pendingRepositoryItemIDs.removeAll()
                repositoryWriteFailed = false
                markClipboardRepositorySynced(to: dataRevision)
            }
            let snapshotToPersist = snapshot
            let persistenceDataRevision = dataRevision
            let snapshotForDisk = await Task.detached(priority: .utility) {
                Self.externalizedSnapshotForDiskPersistence(snapshotToPersist, hasRepository: hasRepository)
            }.value
            try await persistenceActor.save(snapshotForDisk, storageMode: snapshotToPersist.security.storageMode)
            guard dataRevision == persistenceDataRevision else { return }
            diskStore?.storageMode = snapshotToPersist.security.storageMode
        } catch {
            isRepositorySyncInFlight = false
            if repositorySyncActor != nil {
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
            }
            lastErrorMessage = error.localizedDescription
        }
    }

    private func saveImmediately() {
        guard defaultPersistenceInitializationErrorMessage == nil,
              let diskStore else {
            historyQueryErrorMessage = defaultPersistenceInitializationErrorMessage
            lastErrorMessage = defaultPersistenceInitializationErrorMessage
            return
        }
        let snapshotToSave = snapshot
        let hasRepository = repositorySyncActor != nil || clipboardRepository != nil
        do {
            if let clipboardRepository {
                if repositoryWriteFailed {
                    throw PasteBuddyDatabaseError.repositoryOutOfSync
                }
                if repositoryNeedsBootstrap {
                    _ = try clipboardRepository.synchronize(with: snapshotToSave)
                    repositoryNeedsBootstrap = false
                    repositoryUsesBoundedHistoryCache = true
                    boundHistoryCacheIfNeeded()
                } else {
                    try clipboardRepository.synchronizePinboards(with: snapshotToSave.pinboards)
                    try clipboardRepository.saveMetadata(from: snapshotToSave)
                }
                pendingRepositoryItemIDs.removeAll()
                repositoryWriteFailed = false
                markClipboardRepositorySynced(to: dataRevision)
            }
            let snapshotToPersist = Self.externalizedSnapshotForDiskPersistence(
                snapshot,
                hasRepository: hasRepository
            )
            diskStore.storageMode = snapshotToSave.security.storageMode
            try diskStore.save(snapshotToPersist)
        } catch {
            NSLog("PasteBuddy snapshot save failed: %@", error.localizedDescription)
            if clipboardRepository != nil {
                repositoryWriteFailed = true
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
            }
            lastErrorMessage = error.localizedDescription
        }
    }

    private func scheduleSave(
        delayNanoseconds: UInt64,
        pinboardsToUpsert: [Pinboard]? = nil,
        persistenceDelayNanoseconds: UInt64 = 0
    ) {
        guard defaultPersistenceInitializationErrorMessage == nil,
              let persistenceActor else {
            lastErrorMessage = defaultPersistenceInitializationErrorMessage
            return
        }
        let snapshotToSave = snapshot
        let dataRevisionToSync = dataRevision
        let hasRepository = repositorySyncActor != nil || clipboardRepository != nil
        let needsRepositoryBootstrap = repositoryNeedsBootstrap
        pendingSaveTask?.cancel()
        isRepositorySyncInFlight = repositorySyncActor != nil
        historyQueryErrorMessage = nil
        pendingSaveTask = Task { [persistenceActor, repositorySyncActor] in
            if delayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: delayNanoseconds)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            do {
                if let repositorySyncActor {
                    if self.repositoryWriteFailed {
                        throw PasteBuddyDatabaseError.repositoryOutOfSync
                    }
                    if let pinboardsToUpsert {
                        try await repositorySyncActor.upsertPinboardMemberships(pinboardsToUpsert)
                        try await repositorySyncActor.saveMetadata(from: snapshotToSave)
                    } else if needsRepositoryBootstrap {
                        _ = try await repositorySyncActor.synchronize(with: snapshotToSave)
                    } else {
                        try await repositorySyncActor.synchronizePinboards(with: snapshotToSave.pinboards)
                        try await repositorySyncActor.saveMetadata(from: snapshotToSave)
                    }
                    self.beforeRepositorySyncCommitForTesting?()
                    guard !Task.isCancelled else { return }
                    guard self.dataRevision == dataRevisionToSync else { return }
                    if needsRepositoryBootstrap {
                        self.repositoryNeedsBootstrap = false
                        self.repositoryUsesBoundedHistoryCache = true
                        self.boundHistoryCacheIfNeeded()
                    }
                    self.pendingRepositoryItemIDs.removeAll()
                    self.repositoryWriteFailed = false
                    self.markClipboardRepositorySynced(to: self.dataRevision)
                }
            } catch {
                guard !Task.isCancelled else { return }
                self.isRepositorySyncInFlight = false
                self.repositorySyncedDataRevision = nil
                self.repositoryWriteFailed = true
                self.historyQueryErrorMessage = error.localizedDescription
                self.pendingSaveTask = nil
                self.lastErrorMessage = error.localizedDescription
                return
            }
            if persistenceDelayNanoseconds > 0 {
                do {
                    try await Task.sleep(nanoseconds: persistenceDelayNanoseconds)
                } catch {
                    return
                }
            }
            guard !Task.isCancelled else { return }
            // Externalizing large payloads (asset hashing + search-document refresh)
            // stays off the immediate repository-update path. The persistence delay
            // lets rapid pin operations coalesce before this detached work begins.
            let snapshotForPersistence = self.snapshot
            let persistenceDataRevision = self.dataRevision
            let snapshotToPersist = await Task.detached(priority: .utility) {
                Self.externalizedSnapshotForDiskPersistence(snapshotForPersistence, hasRepository: hasRepository)
            }.value
            guard !Task.isCancelled else { return }
            do {
                try await persistenceActor.save(snapshotToPersist, storageMode: snapshotToSave.security.storageMode)
                guard self.dataRevision == persistenceDataRevision else { return }
                self.pendingSaveTask = nil
                self.diskStore?.storageMode = snapshotForPersistence.security.storageMode
                self.lastErrorMessage = nil
            } catch {
                guard !Task.isCancelled else { return }
                self.pendingSaveTask = nil
                self.lastErrorMessage = error.localizedDescription
            }
        }
    }

    public var filteredItems: [ClipboardItem] {
        let cacheKey = filteredItemsCacheKey()
        if presentationCache.filteredItemsKey == cacheKey {
            return presentationCache.filteredItems
        }

        let items = makeFilteredItems(scope: selectedScope, isHistoryAccessLocked: cacheKey.isHistoryAccessLocked)
        presentationCache.filteredItemsKey = cacheKey
        presentationCache.filteredItems = items
        return items
    }

    public var filteredItemsSnapshot: [ClipboardItem] {
        filteredItems
    }

    public func filteredItems(for scope: PasteScope) -> [ClipboardItem] {
        if scope == selectedScope {
            return filteredItems
        }
        return makeFilteredItems(scope: scope, isHistoryAccessLocked: isHistoryAccessLocked)
    }

    public func filteredItemsPage(
        for scope: PasteScope,
        offset: Int,
        limit: Int = 100
    ) -> [ClipboardItem] {
        guard !isHistoryAccessLocked else { return [] }
        let offset = max(offset, 0)
        let limit = max(limit, 1)

        switch scope {
        case .history:
            if let databaseItems = databaseFilteredItems(
                pinboardID: nil,
                offset: offset,
                limit: limit
            ) {
                return databaseItems
            }
            return Array(
                historyItemsInPageOrder(filtered(snapshot.items))
                    .dropFirst(offset)
                    .prefix(limit)
            )
        case .pasteStack:
            return Array(filtered(pasteStackItemsInPasteOrder).dropFirst(offset).prefix(limit))
        case .pinboard(let id):
            if let databaseItems = databaseFilteredItems(
                pinboardID: id,
                offset: offset,
                limit: limit
            ) {
                return databaseItems
            }
            guard let pinboard = snapshot.pinboards.first(where: { $0.id == id }) else {
                return []
            }
            let itemByID = cachedItemByID()
            let items = filtered(pinboard.itemIDs.compactMap { itemByID[$0] })
            return Array(items.dropFirst(offset).prefix(limit))
        }
    }

    public func filteredItemsPageAndCount(
        for scope: PasteScope,
        offset: Int,
        limit: Int
    ) async throws -> ClipboardItemPageAndCount {
        guard !isHistoryAccessLocked else {
            return ClipboardItemPageAndCount(items: [], totalCount: 0)
        }

        if scope == .pasteStack || clipboardRepository == nil {
            return ClipboardItemPageAndCount(
                items: filteredItemsPage(for: scope, offset: offset, limit: limit),
                totalCount: filteredItemCount(for: scope)
            )
        }

        guard isClipboardRepositoryReadyForHistoryQuery else {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }
        guard let repositorySyncActor else {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }

        guard let request = repositoryPageRequest(for: scope, offset: offset, limit: limit) else {
            return ClipboardItemPageAndCount(items: [], totalCount: 0)
        }
        return try await repositorySyncActor.fetchPageAndCount(request)
    }

    public func filteredItemsPageAsync(
        for scope: PasteScope,
        offset: Int,
        limit: Int
    ) async throws -> [ClipboardItem] {
        guard !isHistoryAccessLocked else { return [] }

        if scope == .pasteStack || clipboardRepository == nil {
            return filteredItemsPage(for: scope, offset: offset, limit: limit)
        }

        guard isClipboardRepositoryReadyForHistoryQuery else {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }
        guard let repositorySyncActor,
              let request = repositoryPageRequest(for: scope, offset: offset, limit: limit) else {
            return []
        }
        return try await repositorySyncActor.fetchPage(request)
    }

    public func recordHistoryQueryError(_ error: any Error) {
        let message = error.localizedDescription
        guard !message.isEmpty else { return }
        historyQueryErrorMessage = message
        lastErrorMessage = message
    }

    public func filteredItemCount(for scope: PasteScope) -> Int {
        guard !isHistoryAccessLocked else { return 0 }
        return makeFilteredItemCount(scope: scope, isHistoryAccessLocked: isHistoryAccessLocked)
    }

    public var mainListItemsSnapshot: [ClipboardItem] {
        let cacheKey = mainListItemsCacheKey()
        if presentationCache.mainListItemsKey == cacheKey {
            return presentationCache.mainListItems
        }

        let items = makeMainListItems(isHistoryAccessLocked: cacheKey.isHistoryAccessLocked)
        presentationCache.mainListItemsKey = cacheKey
        presentationCache.mainListItems = items
        return items
    }

    private func makeFilteredItems(scope: PasteScope, isHistoryAccessLocked: Bool) -> [ClipboardItem] {
        guard !isHistoryAccessLocked else { return [] }
        let scopedItems: [ClipboardItem]
        switch scope {
        case .history:
            if let databaseItems = databaseFilteredItems(
                pinboardID: nil,
                offset: 0,
                limit: Self.defaultHistoryPageLimit
            ) {
                return databaseItems
            }
            scopedItems = snapshot.items
            return historyItemsInPageOrder(filtered(scopedItems))
        case .pasteStack:
            return filtered(pasteStackItemsInPasteOrder)
        case .pinboard(let id):
            if let databaseItems = databaseFilteredItems(
                pinboardID: id,
                offset: 0,
                limit: Self.defaultHistoryPageLimit
            ) {
                return databaseItems
            }
            guard let pinboard = snapshot.pinboards.first(where: { $0.id == id }) else {
                return []
            }
            let itemByID = cachedItemByID()
            scopedItems = pinboard.itemIDs.compactMap { itemByID[$0] }
            return filtered(scopedItems)
        }
    }

    private func makeFilteredItemCount(scope: PasteScope, isHistoryAccessLocked: Bool) -> Int {
        guard !isHistoryAccessLocked else { return 0 }
        let filters = resolvedSearchFilters()
        guard !filters.isImpossible else { return 0 }
        let normalizedQuery = ClipboardItem.normalizedSearchQuery(filters.textQuery)

        func matches(_ item: ClipboardItem) -> Bool {
            item.matchesNormalizedSearchQuery(normalizedQuery)
                && matchesStructuredFilters(item, sourceAppName: filters.sourceAppName)
        }

        switch scope {
        case .history:
            if clipboardRepository != nil {
                return databaseFilteredItemCount(pinboardID: nil) ?? 0
            }
            return snapshot.items.reduce(0) { count, item in
                count + (matches(item) ? 1 : 0)
            }
        case .pasteStack:
            return pasteStackItemsInPasteOrder.reduce(0) { count, item in
                count + (matches(item) ? 1 : 0)
            }
        case .pinboard(let id):
            if clipboardRepository != nil {
                return databaseFilteredItemCount(pinboardID: id) ?? 0
            }
            guard let pinboard = snapshot.pinboards.first(where: { $0.id == id }) else {
                return 0
            }
            let itemByID = cachedItemByID()
            return pinboard.itemIDs.reduce(0) { count, itemID in
                guard let item = itemByID[itemID] else { return count }
                return count + (matches(item) ? 1 : 0)
            }
        }
    }

    private func makeMainListItems(isHistoryAccessLocked: Bool) -> [ClipboardItem] {
        guard !isHistoryAccessLocked else { return [] }
        switch selectedScope {
        case .history:
            guard isClipboardRepositoryReadyForHistoryQuery else { return [] }
            // Unlike `filteredItems` (a small windowed page for lightweight list rendering),
            // the main list must stay a stable, complete view of history: callers resolve
            // selection (`setSelectedItemIDs`, `selectedItemsInDisplayOrder`) against it, so an
            // item outside the small window must still be reachable.
            if let databaseItems = databaseFilteredItems(
                pinboardID: nil,
                offset: 0,
                limit: Self.maxHistoryCacheLimit
            ) {
                return databaseItems
            }
            return filtered(snapshot.items).sorted { $0.createdAt > $1.createdAt }
        case .pasteStack:
            return filtered(pasteStackItemsInPasteOrder)
        case .pinboard(let id):
            guard isClipboardRepositoryReadyForHistoryQuery else { return [] }
            if let databaseItems = databaseFilteredItems(
                pinboardID: id,
                offset: 0,
                limit: Self.maxHistoryCacheLimit
            ) {
                return databaseItems
            }
            guard let pinboard = snapshot.pinboards.first(where: { $0.id == id }) else {
                return []
            }
            let itemByID = cachedItemByID()
            let scopedItems = pinboard.itemIDs.compactMap { itemByID[$0] }
            return filtered(scopedItems)
        }
    }

    public var selectedItem: ClipboardItem? {
        guard !isHistoryAccessLocked else { return nil }
        let preferredID = selectedItemID ?? selectedItemIDs.first
        guard let preferredID else { return filteredItems.first }
        if let pasteStackItem = pasteStackItems.first(where: { $0.id == preferredID }) {
            return pasteStackItem
        }
        guard isClipboardRepositoryReadyForHistoryQuery else { return nil }
        return item(withID: preferredID)
    }

    public func hydratedItem(for item: ClipboardItem) async -> ClipboardItem {
        do {
            return try await hydratedItemForTransfer(item)
        } catch {
            lastErrorMessage = error.localizedDescription
            return item
        }
    }

    public func hydratedItemForTransfer(_ item: ClipboardItem) async throws -> ClipboardItem {
        let needsImageData = item.payload.imageData == nil && item.payload.imageAssetID != nil
        let needsRTFData = item.payload.rtfData == nil && item.payload.rtfAssetID != nil
        guard needsImageData || needsRTFData else {
            return item
        }
        if let snapshotItem = snapshot.items.first(where: { $0.id == item.id }) {
            let snapshotHasNeededImageData = !needsImageData || snapshotItem.payload.imageData != nil
            let snapshotHasNeededRTFData = !needsRTFData || snapshotItem.payload.rtfData != nil
            if snapshotHasNeededImageData && snapshotHasNeededRTFData {
                return snapshotItem
            }
        }
        guard let repositorySyncActor else {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }
        let hydrated = try await repositorySyncActor.hydrateAssets(for: item)
        if needsImageData && hydrated.payload.imageData == nil {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }
        if needsRTFData && hydrated.payload.rtfData == nil {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }
        return hydrated
    }

    public func item(withID itemID: UUID, hydrateAssets: Bool = false) -> ClipboardItem? {
        if let clipboardRepository {
            guard isClipboardRepositoryReadyForHistoryQuery else { return nil }
            do {
                guard let item = try clipboardRepository.item(id: itemID, hydrateAssets: hydrateAssets) else {
                    return nil
                }
                return item
            } catch {
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return nil
            }
        }
        return snapshot.items.first(where: { $0.id == itemID })
    }

    public func items(withIDs itemIDs: [UUID], hydrateAssets: Bool = false) -> [ClipboardItem] {
        guard !itemIDs.isEmpty else { return [] }
        if let clipboardRepository {
            guard isClipboardRepositoryReadyForHistoryQuery else { return [] }
            do {
                return try clipboardRepository.items(ids: itemIDs, hydrateAssets: hydrateAssets)
            } catch {
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return []
            }
        }
        let requestedIDs = Set(itemIDs)
        return snapshot.items.filter { requestedIDs.contains($0.id) }
    }

    public func searchHistoryItems(matching query: String, limit: Int = 25) -> [ClipboardItem] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, !isHistoryAccessLocked else { return [] }

        if let clipboardRepository {
            guard isClipboardRepositoryReadyForHistoryQuery else { return [] }
            let parts = PasteBuddySearchQueryParts.parse(trimmed)
            let sourceAppName: String?
            if let mention = parts.sourceAppMention {
                guard let resolved = resolveSourceAppName(mention) else { return [] }
                sourceAppName = resolved
            } else {
                sourceAppName = nil
            }
            do {
                return try clipboardRepository.fetchPage(ClipboardItemPageRequest(
                    searchQuery: parts.textQuery,
                    sourceAppName: sourceAppName,
                    excludedItemIDs: pendingRepositoryItemIDs,
                    limit: min(max(limit, 1), 500)
                ))
            } catch {
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return []
            }
        }

        let normalizedQuery = ClipboardItem.normalizedSearchQuery(trimmed)
        return snapshot.items
            .filter { $0.matchesNormalizedSearchQuery(normalizedQuery) }
            .sorted { $0.createdAt > $1.createdAt }
            .prefix(max(limit, 0))
            .map { $0 }
    }

    public func hydratedItems(for items: [ClipboardItem]) async -> [ClipboardItem] {
        var hydrated: [ClipboardItem] = []
        hydrated.reserveCapacity(items.count)
        for item in items {
            hydrated.append(await hydratedItem(for: item))
        }
        return hydrated
    }

    public func imageData(for item: ClipboardItem) async -> Data? {
        let currentItem = snapshot.items.first(where: { $0.id == item.id }) ?? item
        if let imageData = currentItem.payload.imageData {
            return imageData
        }
        guard let repositorySyncActor else {
            return nil
        }
        do {
            return try await repositorySyncActor.imageData(for: currentItem)
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func portableSnapshot() async throws -> PasteBuddySnapshot {
        if let repositorySyncActor {
            guard isClipboardRepositoryReadyForHistoryQuery else {
                throw PasteBuddyDatabaseError.repositoryOutOfSync
            }
            let repositorySnapshot = try await repositorySyncActor.exportSnapshot(hydrateAssets: true)
            var portable = snapshot
            portable.items = repositorySnapshot.items
            return portable
        }

        var portable = snapshot
        let needsHydration = portable.items.contains { item in
            (item.payload.imageData == nil && item.payload.imageAssetID != nil)
                || (item.payload.rtfData == nil && item.payload.rtfAssetID != nil)
        }
        guard needsHydration else {
            return portable
        }
        guard let repositorySyncActor else {
            throw PasteBuddyDatabaseError.repositoryOutOfSync
        }
        let hydratedItems = try await repositorySyncActor.hydrateAssets(for: portable.items)
        for (original, hydrated) in zip(portable.items, hydratedItems) {
            if original.payload.imageData == nil,
               original.payload.imageAssetID != nil,
               hydrated.payload.imageData == nil {
                throw PasteBuddyDatabaseError.repositoryOutOfSync
            }
            if original.payload.rtfData == nil,
               original.payload.rtfAssetID != nil,
               hydrated.payload.rtfData == nil {
                throw PasteBuddyDatabaseError.repositoryOutOfSync
            }
        }
        portable.items = hydratedItems
        return portable
    }

    public var selectedItemsInDisplayOrder: [ClipboardItem] {
        let cacheKey = selectedItemsCacheKey()
        if presentationCache.selectedItemsKey == cacheKey {
            return presentationCache.selectedItemsInDisplayOrder
        }

        let selected = selectedItemIDs
        let items: [ClipboardItem]
        if selected.isEmpty {
            items = selectedItem.map { [$0] } ?? []
        } else {
            let visibleItems = mainListItemsSnapshot.filter { selected.contains($0.id) }
            let visibleIDs = Set(visibleItems.map(\.id))
            let missingItems = self.items(withIDs: Array(selected.subtracting(visibleIDs)))
            items = visibleItems + missingItems.sorted { lhs, rhs in
                if lhs.createdAt != rhs.createdAt {
                    return lhs.createdAt > rhs.createdAt
                }
                return lhs.id.uuidString < rhs.id.uuidString
            }
        }
        presentationCache.selectedItemsKey = cacheKey
        presentationCache.selectedItemsInDisplayOrder = items
        return items
    }

    public var hasMultipleSelectedItems: Bool {
        selectedItemsInDisplayOrder.count > 1
    }

    public var selectedPasteOrderPreview: PasteOrderPreview? {
        let items = selectedItemsInDisplayOrder
        guard items.count > 1 else { return nil }
        return PasteOrderPreview(items: items)
    }

    public func setSelectedItemIDs(
        _ ids: Set<UUID>,
        primaryID: UUID? = nil,
        in scope: PasteScope? = nil
    ) {
        let items = scope.map { filteredItems(for: $0) } ?? mainListItemsSnapshot
        let resolvedPrimaryID = primaryID.flatMap { candidate in
            items.contains(where: { $0.id == candidate }) && ids.contains(candidate) ? candidate : nil
        } ?? items.first(where: { ids.contains($0.id) })?.id
        guard selectedItemIDs != ids || selectedItemID != resolvedPrimaryID else { return }
        selectedItemIDs = ids
        selectedItemID = resolvedPrimaryID
    }

    public func selectSingleItem(_ id: UUID?) {
        let ids = id.map { Set([$0]) } ?? []
        guard selectedItemID != id || selectedItemIDs != ids else { return }
        selectedItemID = id
        selectedItemIDs = ids
    }

    public var pasteStackItemsInPasteOrder: [ClipboardItem] {
        switch pasteStackDirection {
        case .topToBottom:
            pasteStackItems
        case .bottomToTop:
            pasteStackItems.reversed()
        }
    }

    public var pasteStackPreview: PasteStackPreview? {
        guard !pasteStackItems.isEmpty else { return nil }
        return PasteStackPreview(
            itemsInPasteOrder: pasteStackItemsInPasteOrder,
            direction: pasteStackDirection,
            isCollecting: isPasteStackActive
        )
    }

    public var availableSourceApps: [String] {
        availableFilterValues().sourceApps
    }

    public var availableDevices: [String] {
        availableFilterValues().devices
    }

    public var userPinboards: [Pinboard] {
        snapshot.pinboards.filter { !SmartPinboardCategory.isSmartPinboardName($0.name) }
    }

    public var collectionOrder: [ClipboardCollectionID] {
        let canonicalOrder: [ClipboardCollectionID] = [
            .history,
            .pasteStack
        ] + SmartPinboardCategory.allCases.map(ClipboardCollectionID.smart)
            + userPinboards.map { .pinboard($0.id) }
        let validCollections = Set(canonicalOrder)
        var seen: Set<ClipboardCollectionID> = []
        let savedOrder = (snapshot.general.collectionOrder ?? []).filter {
            validCollections.contains($0) && seen.insert($0).inserted
        }
        return savedOrder + canonicalOrder.filter { seen.insert($0).inserted }
    }

    @discardableResult
    public func moveCollection(
        _ source: ClipboardCollectionID,
        relativeTo target: ClipboardCollectionID,
        afterTarget: Bool
    ) -> Bool {
        guard source != target else { return false }
        var order = collectionOrder
        guard let sourceIndex = order.firstIndex(of: source) else { return false }
        let previousOrder = order
        order.remove(at: sourceIndex)
        guard let targetIndex = order.firstIndex(of: target) else { return false }
        order.insert(source, at: targetIndex + (afterTarget ? 1 : 0))
        guard order != previousOrder else { return false }
        snapshot.general.collectionOrder = order
        save()
        return true
    }

    @discardableResult
    public func moveCollection(_ collection: ClipboardCollectionID, by offset: Int) -> Bool {
        guard offset != 0 else { return false }
        let order = collectionOrder
        guard let sourceIndex = order.firstIndex(of: collection) else { return false }
        let (destinationIndex, overflow) = sourceIndex.addingReportingOverflow(offset)
        guard !overflow, order.indices.contains(destinationIndex) else { return false }
        return moveCollection(
            collection,
            relativeTo: order[destinationIndex],
            afterTarget: offset > 0
        )
    }

    public var hasActiveFilters: Bool {
        contentTypeFilter != nil || sourceAppFilter != nil || deviceFilter != nil || dateFilter != .any
    }

    public var activeFilterSummaries: [ClipboardFilterDescriptor] {
        var summaries: [ClipboardFilterDescriptor] = []
        if let contentTypeFilter {
            summaries.append(filterDescriptor(for: contentTypeFilter))
        }
        if let sourceAppFilter {
            summaries.append(filterDescriptor(kind: .sourceApp, value: sourceAppFilter))
        }
        if let deviceFilter {
            summaries.append(filterDescriptor(kind: .device, value: deviceFilter))
        }
        if dateFilter != .any {
            summaries.append(filterDescriptor(for: dateFilter))
        }
        return summaries
    }

    public var filterSuggestions: [ClipboardFilterDescriptor] {
        filterSuggestions(matching: searchQuery)
    }

    public var canReorderCurrentPinboard: Bool {
        guard case .pinboard(let pinboardID) = selectedScope,
              !isSmartPinboard(pinboardID) else { return false }
        return !hasActiveFilters && searchQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    public var canUndoDelete: Bool {
        lastDeletedItem != nil || !lastDeletedItems.isEmpty
    }

    public var syncReadiness: SyncReadiness {
        snapshot.sync.readiness
    }

    public var cloudSyncPreflightReport: CloudSyncPreflightReport {
        let key = PasteBuddyReportCacheKey(dataRevision: dataRevision)
        if presentationCache.cloudSyncPreflightReportKey == key,
           let report = presentationCache.cloudSyncPreflightReport {
            return report
        }
        let report = CloudSyncPreflightReport(configuration: snapshot.sync)
        presentationCache.cloudSyncPreflightReportKey = key
        presentationCache.cloudSyncPreflightReport = report
        return report
    }

    public var mobileGuidanceReport: MobileIntegrationGuidanceReport {
        let key = PasteBuddyReportCacheKey(dataRevision: dataRevision)
        if presentationCache.mobileGuidanceReportKey == key,
           let report = presentationCache.mobileGuidanceReport {
            return report
        }
        let report = snapshot.mobile.guidanceReport
        presentationCache.mobileGuidanceReportKey = key
        presentationCache.mobileGuidanceReport = report
        return report
    }

    public var privacyPostureReport: PrivacyPostureReport {
        let key = PasteBuddyReportCacheKey(dataRevision: dataRevision, timeBucket: Int(Date().timeIntervalSinceReferenceDate / 60))
        if presentationCache.privacyPostureReportKey == key,
           let report = presentationCache.privacyPostureReport {
            return report
        }
        let report = snapshot.privacyPostureReport()
        presentationCache.privacyPostureReportKey = key
        presentationCache.privacyPostureReport = report
        return report
    }

    public var macMenuBarStatus: MacMenuBarStatus {
        snapshot.macMenuBarStatus()
    }

    public var accessibilityLocalizationQualityReport: AccessibilityLocalizationQualityReport {
        let key = PasteBuddyReportCacheKey(dataRevision: dataRevision)
        if presentationCache.accessibilityLocalizationQualityReportKey == key,
           let report = presentationCache.accessibilityLocalizationQualityReport {
            return report
        }
        let report = snapshot.accessibilityLocalizationQualityReport()
        presentationCache.accessibilityLocalizationQualityReportKey = key
        presentationCache.accessibilityLocalizationQualityReport = report
        return report
    }

    public var defaultPasteFormat: PasteFormat {
        snapshot.paste.alwaysPasteAsPlainText ? .plainText : .original
    }

    public var hasFullProductAccess: Bool {
        snapshot.entitlement.hasFullAccess()
    }

    public var hasBYOKAccess: Bool { snapshot.entitlement.hasBYOKAccess() }
    public var hasCloudAIAccess: Bool { snapshot.entitlement.hasCloudAccess() }

    public var isHistoryAccessLocked: Bool {
        guard snapshot.security.requiresBiometricUnlock else { return false }
        guard let historyUnlockedAt else { return true }
        return Date().timeIntervalSince(historyUnlockedAt) > snapshot.security.biometricGracePeriodSeconds
    }

    public var historyAccessStatusLine: String {
        guard snapshot.security.requiresBiometricUnlock else {
            return "History lock is off"
        }
        return isHistoryAccessLocked ? "History locked until Touch ID unlock" : "History unlocked"
    }

    @discardableResult
    public func unlockHistoryWithTouchID(reason: String = "Unlock PasteBuddy clipboard history") async -> Bool {
        do {
            let didAuthenticate = try await historyUnlockAuthenticator.authenticate(reason: reason)
            if didAuthenticate {
                historyUnlockedAt = Date()
                lastErrorMessage = nil
                selectedItemID = filteredItems.first?.id
                selectedItemIDs = selectedItemID.map { [$0] } ?? []
            }
            return didAuthenticate
        } catch {
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    public func lockHistory() {
        historyUnlockedAt = nil
        selectedItemID = nil
        selectedItemIDs = []
    }

    public func markHistoryUnlockedForTesting(at date: Date = Date()) {
        historyUnlockedAt = date
    }

    public func quickPasteItem(atOneBasedIndex index: Int, in scope: PasteScope? = nil) -> ClipboardItem? {
        guard (1...9).contains(index) else { return nil }
        let items = scope.map { filteredItems(for: $0) } ?? filteredItems
        let zeroBasedIndex = index - 1
        guard items.indices.contains(zeroBasedIndex) else { return nil }
        return items[zeroBasedIndex]
    }

    public func smartPinboard(for category: SmartPinboardCategory) -> Pinboard? {
        snapshot.pinboards.first { $0.name == category.pinboardName }
    }

    public func smartPinboardItemCount(for category: SmartPinboardCategory) -> Int {
        smartPinboardItemIDs(for: category).count
    }

    public func smartPinboardItems(for category: SmartPinboardCategory, in scope: PasteScope = .history) -> [ClipboardItem] {
        filteredItems(for: scope).filter(category.matches)
    }

    @discardableResult
    public func syncSmartPinboard(for category: SmartPinboardCategory) -> Pinboard {
        removeObsoleteSmartPinboards()
        let pinboards = upsertSmartPinboards(categories: [category], createMissing: true)
        save()
        return pinboards[0]
    }

    @discardableResult
    public func syncSmartPinboards() -> [Pinboard] {
        removeObsoleteSmartPinboards()
        let pinboards = upsertSmartPinboards(categories: SmartPinboardCategory.allCases, createMissing: true)
        save()
        return pinboards
    }

    public var isCapturePaused: Bool {
        snapshot.privacy.isCaptureCurrentlyPaused()
    }

    public var activeCapturePauseUntil: Date? {
        snapshot.privacy.activePauseUntil()
    }

    public var storageUsageBytes: Int {
        storageUsageReport.estimatedBytes
    }

    public var storageUsageReport: StorageUsageReport {
        let cacheKey = PasteBuddyReportCacheKey(dataRevision: dataRevision)
        if presentationCache.storageUsageReportKey == cacheKey,
           let report = presentationCache.storageUsageReport {
            return report
        }
        let pinnedItemIDs = userPinnedItemIDs()
        if let clipboardRepository,
           repositorySyncedDataRevision == dataRevision,
           let report = try? clipboardRepository.storageUsageReport(
               maxStorageBytes: snapshot.storage.maxStorageBytes,
               pinnedItemIDs: pinnedItemIDs
           ) {
            presentationCache.storageUsageReportKey = cacheKey
            presentationCache.storageUsageReport = report
            return report
        }
        let pinnedItems = snapshot.items.filter { pinnedItemIDs.contains($0.id) }
        let unpinnedItems = snapshot.items.filter { !pinnedItemIDs.contains($0.id) }
        let pinnedBytes = pinnedItems.reduce(0) { $0 + Self.estimatedStorageBytes(for: $1) }
        let unpinnedBytes = unpinnedItems.reduce(0) { $0 + Self.estimatedStorageBytes(for: $1) }
        let report = StorageUsageReport(
            itemCount: snapshot.items.count,
            pinnedItemCount: pinnedItems.count,
            unpinnedItemCount: unpinnedItems.count,
            estimatedBytes: pinnedBytes + unpinnedBytes,
            pinnedEstimatedBytes: pinnedBytes,
            unpinnedEstimatedBytes: unpinnedBytes,
            maxStorageBytes: snapshot.storage.maxStorageBytes
        )
        presentationCache.storageUsageReportKey = cacheKey
        presentationCache.storageUsageReport = report
        return report
    }

    public func clearFilters() {
        contentTypeFilter = nil
        sourceAppFilter = nil
        deviceFilter = nil
        dateFilter = .any
    }

    public func clearFilter(_ kind: ClipboardFilterKind) {
        switch kind {
        case .contentType:
            contentTypeFilter = nil
        case .sourceApp:
            clearSourceAppFilter()
        case .device:
            deviceFilter = nil
        case .date:
            dateFilter = .any
        }
    }

    public func applyFilterSuggestion(_ suggestion: ClipboardFilterDescriptor) {
        searchQuery = ""
        switch suggestion.kind {
        case .contentType:
            contentTypeFilter = ClipboardContentType(rawValue: suggestion.value)
        case .sourceApp:
            setSourceAppFilter(suggestion.value)
        case .device:
            deviceFilter = suggestion.value
        case .date:
            dateFilter = ClipboardDateFilter(rawValue: suggestion.value) ?? .any
        }
        selectSingleItem(filteredItems.first?.id)
    }

    public func filterSuggestions(matching query: String, limit: Int = 8) -> [ClipboardFilterDescriptor] {
        let normalizedQuery = Self.normalizedSuggestionQuery(query)
        let allSuggestions = availableFilterSuggestions()
        let filteredSuggestions: [ClipboardFilterDescriptor]
        if normalizedQuery.isEmpty {
            filteredSuggestions = allSuggestions
        } else {
            filteredSuggestions = allSuggestions.filter {
                $0.title.lowercased().contains(normalizedQuery)
                    || $0.subtitle.lowercased().contains(normalizedQuery)
                    || $0.kind.displayName.lowercased().contains(normalizedQuery)
                    || stableFilterSuggestionText(for: $0).lowercased().contains(normalizedQuery)
            }
        }
        return Array(filteredSuggestions.prefix(max(limit, 0)))
    }

    public func sourceAppSuggestions(matching query: String, limit: Int = 6) -> [String] {
        let normalizedQuery = Self.normalizedAppSuggestionQuery(query)
        guard !normalizedQuery.isEmpty else { return [] }

        let matches = availableSourceApps.compactMap { appName -> (name: String, rank: Int)? in
            let normalizedName = Self.normalizedAppMention(appName)
            guard !normalizedName.isEmpty else { return nil }
            if normalizedName == normalizedQuery {
                return (appName, 0)
            }
            if normalizedName.hasPrefix(normalizedQuery) {
                return (appName, 1)
            }
            if normalizedName.contains(normalizedQuery) {
                return (appName, 2)
            }
            return nil
        }

        return Array(matches
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank {
                    return lhs.rank < rhs.rank
                }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            .map(\.name)
            .prefix(max(limit, 0)))
    }

    public func applySourceAppSuggestion(_ appName: String) {
        let queryParts = PasteBuddySearchQueryParts.parse(searchQuery)
        searchQuery = queryParts.sourceAppMention == nil ? "" : queryParts.textQuery
        setSourceAppFilter(appName)
    }

    public func clearSourceAppFilter() {
        setSourceAppFilter(nil)
    }

    public func setSourceAppFilter(_ appName: String?) {
        let queryParts = PasteBuddySearchQueryParts.parse(searchQuery)
        if queryParts.sourceAppMention != nil {
            searchQuery = queryParts.textQuery
        }
        sourceAppFilter = appName
        selectSingleItem(filteredItems.first?.id)
    }

    @discardableResult
    public func addCapturedItem(_ item: ClipboardItem) -> ClipboardItem {
        let storedItem: ClipboardItem
        var preparedItem = item
        preparedItem.refreshSearchDocument()
        if clipboardRepository != nil {
            storedItem = addCapturedItemToRepository(preparedItem)
        } else {
            if dedupeIndex.count != snapshot.items.count {
                rebuildDedupeIndex()
            }
            let newDeduplicationKey = Self.deduplicationKey(for: preparedItem)
            if let existingID = dedupeIndex[newDeduplicationKey],
               let existingIndex = snapshot.items.firstIndex(where: { $0.id == existingID }) {
                snapshot.items[existingIndex].updatedAt = Date()
                adoptRicherLinkPreviewMetadata(from: preparedItem, at: existingIndex)
                snapshot.items[existingIndex].refreshSearchDocument()
                snapshot.items.move(fromOffsets: IndexSet(integer: existingIndex), toOffset: 0)
                storedItem = snapshot.items[0]
            } else {
                snapshot.items.insert(preparedItem, at: 0)
                storedItem = preparedItem
            }
            dedupeIndex[Self.deduplicationKey(for: preparedItem)] = storedItem.id
        }
        if isPasteStackActive {
            appendToPasteStack(storedItem)
        }
        selectSingleItem(storedItem.id)
        pruneHistory()
        save()
        return storedItem
    }

    @discardableResult
    public func addManualItem(_ item: ClipboardItem) -> ClipboardItem {
        var preparedItem = item
        preparedItem.refreshSearchDocument()
        if let clipboardRepository {
            do {
                try clipboardRepository.upsertItem(preparedItem)
                repositoryNeedsBootstrap = false
                repositoryUsesBoundedHistoryCache = true
                repositoryWriteFailed = false
            } catch {
                repositoryWriteFailed = true
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
            }
        } else {
            snapshot.items.insert(preparedItem, at: 0)
            dedupeIndex[Self.deduplicationKey(for: preparedItem)] = preparedItem.id
        }
        rememberHistoryItem(preparedItem, moveToFront: true)
        registerTargetedRepositoryWrite(for: preparedItem.id)
        selectSingleItem(preparedItem.id)
        pruneHistory()
        save()
        return preparedItem
    }

    private func addCapturedItemToRepository(_ item: ClipboardItem) -> ClipboardItem {
        guard let clipboardRepository else { return item }
        do {
            let repositoryItem = try clipboardRepository.insertOrTouchItem(item)
            var storedItem = repositoryItem
            if repositoryItem.id == item.id {
                storedItem = item
            } else if let cacheIndex = snapshot.items.firstIndex(where: { $0.id == repositoryItem.id }) {
                var cachedItem = snapshot.items[cacheIndex]
                cachedItem.updatedAt = Date()
                _ = adoptRicherLinkPreviewMetadata(from: item, into: &cachedItem)
                cachedItem.refreshSearchDocument()
                try clipboardRepository.upsertItem(cachedItem)
                storedItem = cachedItem
            } else {
                _ = adoptRicherLinkPreviewMetadata(from: item, into: &storedItem)
                storedItem.refreshSearchDocument()
                if storedItem != repositoryItem {
                    try clipboardRepository.upsertItem(storedItem)
                }
            }
            rememberHistoryItem(storedItem, moveToFront: true)
            repositoryNeedsBootstrap = false
            repositoryUsesBoundedHistoryCache = true
            repositoryWriteFailed = false
            registerTargetedRepositoryWrite(for: storedItem.id)
            return storedItem
        } catch {
            repositoryWriteFailed = true
            repositorySyncedDataRevision = nil
            historyQueryErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
            rememberHistoryItem(item, moveToFront: true)
            return item
        }
    }

    @discardableResult
    public func addSyncedItem(_ item: ClipboardItem) -> ClipboardItem? {
        let decision = snapshot.privacy.captureDecision(
            for: item,
            sourceApplicationName: item.sourceAppName,
            sourceBundleIdentifier: item.sourceBundleIdentifier,
            includePause: true
        )
        guard decision.isAllowed else { return nil }
        return addCapturedItem(item)
    }

    /// Duplicate captures of the same link arrive both locally (re-copy) and
    /// from sync peers re-sending an enriched copy. Deduplication keeps the
    /// existing item, so richer link metadata must be merged in explicitly —
    /// and only ever upgraded, never cleared by a barer duplicate.
    /// `deduplicationHash` ignores every field touched here, so the dedupe
    /// index stays valid without a rebuild.
    private func adoptRicherLinkPreviewMetadata(from incoming: ClipboardItem, at index: Int) {
        _ = adoptRicherLinkPreviewMetadata(from: incoming, into: &snapshot.items[index])
    }

    @discardableResult
    private func adoptRicherLinkPreviewMetadata(
        from incoming: ClipboardItem,
        into existing: inout ClipboardItem
    ) -> Bool {
        guard incoming.presentationContentType == .url,
              existing.presentationContentType == .url,
              !existing.payload.hasImageAsset,
              incoming.payload.hasImageAsset else {
            return false
        }
        existing.title = incoming.title
        existing.payload.imageData = incoming.payload.imageData
        existing.payload.imageByteCount = incoming.payload.imageByteCount
        existing.payload.imageAssetID = incoming.payload.imageAssetID
        return true
    }

    public func updateOCRText(_ text: String, for itemID: UUID) {
        guard var item = item(withID: itemID) else { return }
        item.payload.ocrText = text
        item.ocrState = .completed(Date())
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        refreshExistingSmartPinboards()
        save()
    }

    public func markOCRPending(for itemID: UUID) {
        guard var item = item(withID: itemID) else { return }
        item.payload.ocrText = nil
        item.ocrState = .pending(Date())
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        refreshExistingSmartPinboards()
        save()
    }

    public func markOCRFailed(_ message: String, for itemID: UUID) {
        guard var item = item(withID: itemID) else { return }
        item.ocrState = .failed(Date(), message)
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        refreshExistingSmartPinboards()
        save()
    }

    public func enrichLinkPreviewMetadataIfNeeded(for item: ClipboardItem) async {
        guard snapshot.settingsBehavior.generateLinkPreviews,
              snapshot.privacy.captureImages,
              item.presentationContentType == .url,
              !item.payload.hasImageAsset,
              let urlString = item.payload.presentationURLString,
              !completedLinkPreviewMetadataRequests.contains(item.id),
              !linkPreviewMetadataRequests.contains(item.id) else {
            return
        }

        linkPreviewMetadataRequests.insert(item.id)
        defer {
            linkPreviewMetadataRequests.remove(item.id)
            completedLinkPreviewMetadataRequests.insert(item.id)
        }

        guard let metadata = await ClipboardLinkMetadataFetcher.fetch(for: urlString),
              snapshot.settingsBehavior.generateLinkPreviews,
              metadata.title != nil || metadata.imageData != nil else {
            return
        }

        if saveDebounceNanoseconds == nil {
            load()
        }
        guard var currentItem = self.item(withID: item.id),
              currentItem.payload.presentationURLString == urlString,
              !currentItem.payload.hasImageAsset else {
            return
        }

        var didChange = false
        if let title = metadata.title,
           currentItem.title != title,
           Self.isAutomaticallyGeneratedLinkTitle(currentItem.title, urlString: urlString) {
            currentItem.title = title
            didChange = true
        }
        var didAdoptImage = false
        if let imageData = metadata.imageData {
            currentItem.payload.imageData = imageData
            currentItem.payload.imageByteCount = imageData.count
            didAdoptImage = true
            didChange = true
        }
        guard didChange else { return }
        currentItem.updatedAt = Date()
        currentItem.refreshSearchDocument()
        guard persistHistoryItem(currentItem) else { return }
        refreshExistingSmartPinboards()
        save()
        if didAdoptImage {
            onLinkPreviewMetadataEnriched?(currentItem)
        }
    }

    private static func isAutomaticallyGeneratedLinkTitle(_ title: String, urlString: String) -> Bool {
        let current = normalizedLinkTitleKey(title)
        if current.isEmpty { return true }
        let fullURL = normalizedLinkTitleKey(urlString)
        let host = URL(string: urlString)?.host(percentEncoded: false).map(normalizedLinkTitleKey) ?? ""
        return current == fullURL || current == host
    }

    private static func normalizedLinkTitleKey(_ value: String) -> String {
        var result = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let schemeRange = result.range(of: #"^https?://"#, options: .regularExpression) {
            result.removeSubrange(schemeRange)
        }
        if result.hasPrefix("www.") {
            result.removeFirst(4)
        }
        while result.hasSuffix("/") {
            result.removeLast()
        }
        return result
    }

    @discardableResult
    public func createPinboard(named name: String = "New Pinboard", colorHex: String = "#7C9A92") -> Pinboard {
        let pinboard = Pinboard(
            name: Self.userPinboardName(for: name, fallback: "New Pinboard"),
            colorHex: colorHex
        )
        snapshot.pinboards.append(pinboard)
        selectedScope = .pinboard(pinboard.id)
        snapshot.general.collectionOrder = collectionOrder
        save()
        return pinboard
    }

    public func deletePinboard(_ id: UUID) {
        snapshot.pinboards.removeAll { $0.id == id }
        if selectedScope == .pinboard(id) {
            selectedScope = .history
        }
        snapshot.general.collectionOrder = collectionOrder
        save()
    }

    public func renamePinboard(_ id: UUID, to name: String) {
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == id }) else { return }
        guard !isSmartPinboard(at: pinboardIndex) else {
            refreshExistingSmartPinboards()
            save()
            return
        }
        snapshot.pinboards[pinboardIndex].name = Self.userPinboardName(for: name, fallback: snapshot.pinboards[pinboardIndex].name)
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        save()
    }

    public func updatePinboardColor(_ id: UUID, to colorHex: String) {
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == id }) else { return }
        guard !isSmartPinboard(at: pinboardIndex) else {
            refreshExistingSmartPinboards()
            save()
            return
        }
        let normalized = Self.normalizedColorHex(colorHex)
        guard !normalized.isEmpty else { return }
        snapshot.pinboards[pinboardIndex].colorHex = normalized
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        save()
    }

    public func movePinboards(fromOffsets offsets: IndexSet, toOffset offset: Int) {
        snapshot.pinboards.move(fromOffsets: offsets, toOffset: offset)
        let now = Date()
        for index in snapshot.pinboards.indices {
            snapshot.pinboards[index].updatedAt = now
        }
        save()
    }

    public func moveUserPinboards(fromOffsets offsets: IndexSet, toOffset offset: Int) {
        var reorderedUserIDs = userPinboards.map(\.id)
        guard !reorderedUserIDs.isEmpty else { return }
        reorderedUserIDs.move(fromOffsets: offsets, toOffset: offset)

        let pinboardsByID = Dictionary(uniqueKeysWithValues: snapshot.pinboards.map { ($0.id, $0) })
        var reorderedUsers = reorderedUserIDs.compactMap { pinboardsByID[$0] }
        guard reorderedUsers.count == reorderedUserIDs.count else { return }

        let now = Date()
        for index in snapshot.pinboards.indices where !isSmartPinboard(at: index) {
            guard !reorderedUsers.isEmpty else { break }
            var pinboard = reorderedUsers.removeFirst()
            pinboard.updatedAt = now
            snapshot.pinboards[index] = pinboard
        }
        save()
    }

    public func pinSelectedItem(to pinboardID: UUID) {
        guard let selectedItemID else { return }
        pinItem(selectedItemID, to: pinboardID)
    }

    public func pinItem(_ itemID: UUID, to pinboardID: UUID) {
        pinItems([itemID], to: pinboardID)
    }

    public func pinItems(_ itemIDs: [UUID], to pinboardID: UUID) {
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        if isSmartPinboard(at: pinboardIndex) {
            refreshExistingSmartPinboards()
            save()
            return
        }
        let repositorySupportsTargetedUpdate = repositorySyncedDataRevision == dataRevision
            && !isRepositorySyncInFlight
        var seenItemIDs = Set<UUID>()
        var pinnedItemIDs: [UUID] = []
        for itemID in itemIDs where item(withID: itemID) != nil {
            if seenItemIDs.insert(itemID).inserted {
                pinnedItemIDs.append(itemID)
            }
        }
        guard !pinnedItemIDs.isEmpty else { return }

        snapshot.pinboards[pinboardIndex].itemIDs.removeAll { seenItemIDs.contains($0) }
        snapshot.pinboards[pinboardIndex].itemIDs.insert(contentsOf: pinnedItemIDs, at: 0)
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        savePinboardMembershipsImmediately(
            [snapshot.pinboards[pinboardIndex]],
            repositorySupportsTargetedUpdate: repositorySupportsTargetedUpdate
        )
    }

    public func removeItem(_ itemID: UUID, fromPinboard pinboardID: UUID) {
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        guard !isSmartPinboard(at: pinboardIndex) else {
            refreshExistingSmartPinboards()
            save()
            return
        }
        let originalCount = snapshot.pinboards[pinboardIndex].itemIDs.count
        snapshot.pinboards[pinboardIndex].itemIDs.removeAll { $0 == itemID }
        guard snapshot.pinboards[pinboardIndex].itemIDs.count != originalCount else { return }
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        if selectedScope == .pinboard(pinboardID), selectedItemID == itemID {
            selectSingleItem(filteredItems.first?.id)
        }
        save()
    }

    public func movePinboardItem(_ itemID: UUID, from sourcePinboardID: UUID, to destinationPinboardID: UUID) {
        guard item(withID: itemID) != nil else { return }
        guard let sourceIndex = snapshot.pinboards.firstIndex(where: { $0.id == sourcePinboardID }) else { return }
        guard let destinationIndex = snapshot.pinboards.firstIndex(where: { $0.id == destinationPinboardID }) else { return }
        guard !isSmartPinboard(at: sourceIndex), !isSmartPinboard(at: destinationIndex) else {
            refreshExistingSmartPinboards()
            save()
            return
        }

        snapshot.pinboards[sourceIndex].itemIDs.removeAll { $0 == itemID }
        if !snapshot.pinboards[destinationIndex].itemIDs.contains(itemID) {
            snapshot.pinboards[destinationIndex].itemIDs.insert(itemID, at: 0)
        }
        let now = Date()
        snapshot.pinboards[sourceIndex].updatedAt = now
        snapshot.pinboards[destinationIndex].updatedAt = now
        if selectedScope == .pinboard(sourcePinboardID), selectedItemID == itemID {
            selectSingleItem(filteredItems.first?.id)
        }
        save()
    }

    public func moveItems(inPinboard pinboardID: UUID, fromOffsets offsets: IndexSet, toOffset offset: Int) {
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        guard !isSmartPinboard(at: pinboardIndex) else {
            refreshExistingSmartPinboards()
            save()
            return
        }
        snapshot.pinboards[pinboardIndex].itemIDs.move(fromOffsets: offsets, toOffset: offset)
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        save()
    }

    public func removeItem(_ id: UUID) {
        removeItems([id])
    }

    public func removeSelectedItems() {
        removeItems(selectedItemsInDisplayOrder.map(\.id))
    }

    public func removeItems(_ ids: [UUID]) {
        var seen: Set<UUID> = []
        let orderedIDs = ids.filter { id in
            guard !seen.contains(id) else { return false }
            seen.insert(id)
            return true
        }
        let deletedItems = orderedIDs.compactMap { id -> DeletedClipboardItem? in
            guard let item = item(withID: id) else { return nil }
            let pinboardIDs = snapshot.pinboards
                .filter { !SmartPinboardCategory.isSmartPinboardName($0.name) }
                .filter { $0.itemIDs.contains(id) }
                .map(\.id)
            return DeletedClipboardItem(
                item: item,
                pinboardIDs: pinboardIDs,
                pasteStackIndex: pasteStackItems.firstIndex(where: { $0.id == id })
            )
        }
        guard !deletedItems.isEmpty else { return }

        let deletedIDs = Set(deletedItems.map(\.item.id))
        guard deleteHistoryItemsFromRepository(Array(deletedIDs)) else { return }
        lastDeletedItem = deletedItems.first
        lastDeletedItems = deletedItems
        lastDeletionPasteStackItems = pasteStackItems
        snapshot.items.removeAll { deletedIDs.contains($0.id) }
        pasteStackItems.removeAll { deletedIDs.contains($0.id) }
        for index in snapshot.pinboards.indices {
            snapshot.pinboards[index].itemIDs.removeAll { deletedIDs.contains($0) }
        }
        selectedItemIDs.subtract(deletedIDs)
        if selectedItemID.map(deletedIDs.contains) == true {
            selectSingleItem(filteredItems.first?.id)
        }
        if clipboardRepository != nil {
            markClipboardRepositorySynced(to: dataRevision)
        }
        refreshExistingSmartPinboards()
        save()
    }

    public func undoLastDeletion() {
        let deletedItems = lastDeletedItems.isEmpty ? lastDeletedItem.map { [$0] } ?? [] : lastDeletedItems
        guard !deletedItems.isEmpty else { return }

        if let clipboardRepository {
            do {
                for deletedItem in deletedItems {
                    try clipboardRepository.upsertItem(deletedItem.item)
                }
            } catch {
                repositoryWriteFailed = true
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return
            }
        }

        for deletedItem in deletedItems.reversed() {
            if !snapshot.items.contains(where: { $0.id == deletedItem.item.id }) {
                snapshot.items.insert(deletedItem.item, at: 0)
            }
            for pinboardID in deletedItem.pinboardIDs {
                guard let index = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { continue }
                if !snapshot.pinboards[index].itemIDs.contains(deletedItem.item.id) {
                    snapshot.pinboards[index].itemIDs.insert(deletedItem.item.id, at: 0)
                    snapshot.pinboards[index].updatedAt = Date()
                }
            }
            if let pasteStackIndex = deletedItem.pasteStackIndex,
               !pasteStackItems.contains(where: { $0.id == deletedItem.item.id }) {
                pasteStackItems.insert(deletedItem.item, at: min(pasteStackIndex, pasteStackItems.count))
            }
        }

        if !lastDeletionPasteStackItems.isEmpty {
            let originalIDs = lastDeletionPasteStackItems.map(\.id)
            let orderedExistingItems = lastDeletionPasteStackItems.compactMap { originalItem in
                pasteStackItems.first(where: { $0.id == originalItem.id })
            }
            let newItems = pasteStackItems.filter { !originalIDs.contains($0.id) }
            pasteStackItems = orderedExistingItems + newItems
        }

        let restoredSelectionID = deletedItems.first?.item.id
        self.lastDeletedItem = nil
        self.lastDeletedItems = []
        lastDeletionPasteStackItems = []
        selectSingleItem(restoredSelectionID)
        if clipboardRepository != nil {
            repositoryNeedsBootstrap = false
            repositoryUsesBoundedHistoryCache = true
            repositoryWriteFailed = false
            markClipboardRepositorySynced(to: dataRevision)
        }
        refreshExistingSmartPinboards()
        save()
    }

    public func recordDirectPasteResult(_ result: DirectPasteResult) {
        lastDirectPasteResult = result
    }

    public func clearDirectPasteResult() {
        lastDirectPasteResult = nil
    }

    public func requestSettingsDestination(_ destination: MacSettingsDestination) {
        requestedSettingsDestination = destination
    }

    public func clearRequestedSettingsDestination() {
        requestedSettingsDestination = nil
    }

    public func setPasteDestination(_ destination: PasteDestination) {
        snapshot.settingsBehavior.pasteDestination = destination
        saveAndFlush()
    }

    public func setSoundEffectsEnabled(_ isEnabled: Bool) {
        snapshot.settingsBehavior.soundEffectsEnabled = isEnabled
        saveAndFlush()
    }

    public func setShowDuringScreenSharing(_ isEnabled: Bool) {
        snapshot.settingsBehavior.showDuringScreenSharing = isEnabled
        onScreenSharingVisibilityChanged?(isEnabled)
        saveAndFlush()
    }

    public func setGenerateLinkPreviews(_ isEnabled: Bool) {
        snapshot.settingsBehavior.generateLinkPreviews = isEnabled
        if isEnabled {
            completedLinkPreviewMetadataRequests.removeAll()
        } else {
            linkPreviewMetadataRequests.removeAll()
        }
        saveAndFlush()
    }

    public func setIgnoreTransientContent(_ isEnabled: Bool) {
        snapshot.settingsBehavior.ignoreTransientContent = isEnabled
        saveAndFlush()
    }

    public func setIgnoreConcealedContent(_ isEnabled: Bool) {
        snapshot.settingsBehavior.ignoreConcealedContent = isEnabled
        saveAndFlush()
    }

    public func setIgnoreAutoGeneratedContent(_ isEnabled: Bool) {
        snapshot.settingsBehavior.ignoreAutoGeneratedContent = isEnabled
        saveAndFlush()
    }

    /// Whether any of the `org.nspasteboard.*` "do not save this" markers is honored.
    /// Settings presents the three as one switch, because the distinction between a
    /// concealed, transient, and auto-generated marker is a pasteboard-protocol detail
    /// rather than something a user chooses between.
    public var skipsMarkedTemporaryContent: Bool {
        snapshot.settingsBehavior.ignoreConcealedContent
            || snapshot.settingsBehavior.ignoreTransientContent
            || snapshot.settingsBehavior.ignoreAutoGeneratedContent
    }

    public func setSkipsMarkedTemporaryContent(_ isEnabled: Bool) {
        snapshot.settingsBehavior.ignoreConcealedContent = isEnabled
        snapshot.settingsBehavior.ignoreTransientContent = isEnabled
        snapshot.settingsBehavior.ignoreAutoGeneratedContent = isEnabled
        saveAndFlush()
    }

    public func setIgnoreWhitespaceOnlyContent(_ isEnabled: Bool) {
        snapshot.settingsBehavior.ignoreWhitespaceOnlyContent = isEnabled
        saveAndFlush()
    }

    public func setConvertLargeExcelContentToPlainText(_ isEnabled: Bool) {
        snapshot.settingsBehavior.convertLargeExcelContentToPlainText = isEnabled
        saveAndFlush()
    }

    public func setMaximumClipboardSizeMegabytes(_ value: Double) {
        snapshot.settingsBehavior.maximumClipboardSizeMegabytes = value.isFinite ? max(0, value) : 0
        saveAndFlush()
    }

    public func toggleCapturePaused() {
        if isCapturePaused {
            resumeCapture()
        } else {
            pauseCaptureIndefinitely()
        }
    }

    public func pauseCaptureIndefinitely() {
        snapshot.privacy.isCapturePaused = true
        snapshot.privacy.capturePauseUntil = nil
        saveAndFlush()
    }

    public func pauseCapture(for interval: TimeInterval, now: Date = Date()) {
        snapshot.privacy.isCapturePaused = false
        snapshot.privacy.capturePauseUntil = now.addingTimeInterval(max(0, interval))
        saveAndFlush()
    }

    public func resumeCapture() {
        snapshot.privacy.isCapturePaused = false
        snapshot.privacy.capturePauseUntil = nil
        saveAndFlush()
    }

    public func toggleOCR() {
        snapshot.privacy.runLocalOCRAfterImageCapture.toggle()
        saveAndFlush()
    }

    public func toggleTextCapture() {
        snapshot.privacy.captureText.toggle()
        saveAndFlush()
    }

    public func toggleURLCapture() {
        snapshot.privacy.captureURLs.toggle()
        saveAndFlush()
    }

    public func toggleFileCapture() {
        snapshot.privacy.captureFiles.toggle()
        saveAndFlush()
    }

    public func toggleImageCapture() {
        snapshot.privacy.captureImages.toggle()
        saveAndFlush()
    }

    public func toggleSensitiveTextBlocking() {
        snapshot.privacy.blockLikelySensitiveText.toggle()
        saveAndFlush()
    }

    public func excludeCurrentApplication(named appName: String, bundleIdentifier: String? = nil) {
        excludeApplication(named: appName, bundleIdentifier: bundleIdentifier)
    }

    public func excludeApplication(named appName: String, bundleIdentifier: String? = nil) {
        let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedBundleIdentifier = bundleIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines)
        var changed = false
        if !trimmed.isEmpty {
            changed = snapshot.privacy.excludedApplicationNames.insert(trimmed).inserted || changed
        }
        if let trimmedBundleIdentifier, !trimmedBundleIdentifier.isEmpty {
            changed = snapshot.privacy.excludedBundleIdentifiers.insert(trimmedBundleIdentifier).inserted || changed
        }
        if changed {
            saveAndFlush()
        }
    }

    public func removeExcludedApplication(_ appName: String) {
        snapshot.privacy.excludedApplicationNames.remove(appName)
        saveAndFlush()
    }

    public func removeExcludedBundleIdentifier(_ bundleIdentifier: String) {
        snapshot.privacy.excludedBundleIdentifiers.remove(bundleIdentifier)
        saveAndFlush()
    }

    @discardableResult
    public func addCaptureRule(
        name: String? = nil,
        condition: CaptureRuleCondition,
        pattern: String,
        contentTypes: Set<ClipboardContentType> = []
    ) -> CaptureRule? {
        let trimmedPattern = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPattern.isEmpty else { return nil }
        let rule = CaptureRule(
            name: name,
            condition: condition,
            pattern: trimmedPattern,
            contentTypes: contentTypes
        )
        snapshot.privacy.customCaptureRules.append(rule)
        saveAndFlush()
        return rule
    }

    public func updateCaptureRule(
        _ id: UUID,
        name: String? = nil,
        condition: CaptureRuleCondition? = nil,
        pattern: String? = nil,
        contentTypes: Set<ClipboardContentType>? = nil
    ) {
        guard let index = snapshot.privacy.customCaptureRules.firstIndex(where: { $0.id == id }) else { return }
        if let name {
            let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
            snapshot.privacy.customCaptureRules[index].name = trimmed.isEmpty
                ? snapshot.privacy.customCaptureRules[index].condition.displayName
                : trimmed
        }
        if let condition {
            snapshot.privacy.customCaptureRules[index].condition = condition
        }
        if let pattern {
            let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return }
            snapshot.privacy.customCaptureRules[index].pattern = trimmed
        }
        if let contentTypes {
            snapshot.privacy.customCaptureRules[index].contentTypes = contentTypes
        }
        snapshot.privacy.customCaptureRules[index].updatedAt = Date()
        saveAndFlush()
    }

    public func setCaptureRule(_ id: UUID, enabled isEnabled: Bool) {
        guard let index = snapshot.privacy.customCaptureRules.firstIndex(where: { $0.id == id }) else { return }
        snapshot.privacy.customCaptureRules[index].isEnabled = isEnabled
        snapshot.privacy.customCaptureRules[index].updatedAt = Date()
        saveAndFlush()
    }

    public func removeCaptureRule(_ id: UUID) {
        snapshot.privacy.customCaptureRules.removeAll { $0.id == id }
        saveAndFlush()
    }

    public func setAlwaysPasteAsPlainText(_ isEnabled: Bool) {
        snapshot.paste.alwaysPasteAsPlainText = isEnabled
        save()
    }

    public func setLaunchAtLoginEnabled(_ isEnabled: Bool, applySystemRegistration: Bool = true) {
        if applySystemRegistration {
            do {
                try LaunchAtLoginService.setEnabled(isEnabled)
            } catch {
                lastErrorMessage = error.localizedDescription
                return
            }
        }

        snapshot.general.launchAtLoginEnabled = isEnabled
        save()
    }

    public func setIOSPastePermissionState(_ state: IOSPastePermissionState, guidanceShownAt date: Date? = nil) {
        snapshot.mobile.pastePermissionState = state
        if let date {
            snapshot.mobile.lastPermissionGuidanceAt = date
        }
        save()
    }

    public func setKeyboardExtensionEnabled(_ isEnabled: Bool, fullAccess: Bool? = nil) {
        snapshot.mobile.isKeyboardExtensionEnabled = isEnabled
        if let fullAccess {
            snapshot.mobile.hasKeyboardFullAccess = fullAccess
        }
        if !isEnabled {
            snapshot.mobile.hasKeyboardFullAccess = false
        }
        save()
    }

    public func setShareExtensionEnabled(_ isEnabled: Bool) {
        snapshot.mobile.isShareExtensionEnabled = isEnabled
        save()
    }

    public func setActionExtensionEnabled(_ isEnabled: Bool) {
        snapshot.mobile.isActionExtensionEnabled = isEnabled
        save()
    }

    public func setPreferredMobileSharePinboard(_ pinboardID: UUID?) {
        guard let pinboardID else {
            snapshot.mobile.preferredSharePinboardID = nil
            save()
            return
        }
        guard snapshot.pinboards.contains(where: { $0.id == pinboardID }) else { return }
        snapshot.mobile.preferredSharePinboardID = pinboardID
        save()
    }

    public func markEntitlementExpired(at date: Date = Date()) {
        snapshot.entitlement.status = .expired
        snapshot.entitlement.expiresAt = date
        save()
    }

    public func markRestorePurchasesStarted(at date: Date = Date()) {
        snapshot.entitlement.restoreState = .inProgress(date)
        save()
    }

    public func markRestorePurchasesRestored(at date: Date = Date()) {
        snapshot.entitlement.restoreState = .restored(date)
        if snapshot.entitlement.plan == .free {
            snapshot.entitlement.unlocksAllDevicesForAccount = true
        }
        save()
    }

    public func markRestorePurchasesFailed(_ message: String, at date: Date = Date()) {
        let trimmed = message.trimmingCharacters(in: .whitespacesAndNewlines)
        snapshot.entitlement.restoreState = .failed(date, trimmed.isEmpty ? "Restore did not return an active entitlement." : trimmed)
        save()
    }

    @discardableResult
    public func purchasePersonalPlan(
        _ plan: ProductAccessPlan,
        using provider: any StoreEntitlementProviding,
        productConfiguration: StoreProductConfiguration = StoreProductConfiguration()
    ) async -> StorePurchaseOutcome? {
        do {
            let outcome = try await provider.purchase(
                plan: plan,
                configuration: productConfiguration
            )
            switch outcome {
            case .purchased(let entitlement):
                snapshot.entitlement = entitlement
                lastErrorMessage = nil
                save()
            case .pending:
                lastErrorMessage = "Purchase is pending App Store approval."
            case .userCancelled:
                lastErrorMessage = nil
            }
            return outcome
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func restorePurchases(
        using provider: any StoreEntitlementProviding,
        productConfiguration: StoreProductConfiguration = StoreProductConfiguration(),
        at date: Date = Date()
    ) async -> EntitlementConfiguration? {
        markRestorePurchasesStarted(at: date)
        do {
            guard let entitlement = try await provider.restorePurchases(
                configuration: productConfiguration,
                restoredAt: date
            ) else {
                markRestorePurchasesFailed("Restore did not return an active entitlement.", at: date)
                lastErrorMessage = "Restore did not return an active entitlement."
                return nil
            }

            snapshot.entitlement = entitlement
            snapshot.entitlement.restoreState = .restored(date)
            lastErrorMessage = nil
            save()
            return snapshot.entitlement
        } catch {
            markRestorePurchasesFailed(error.localizedDescription, at: date)
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func applyStoreEntitlementUpdate(_ update: StoreEntitlementUpdate) {
        applyStoreEntitlement(update.entitlement)
    }

    public func applyStoreEntitlement(_ entitlement: EntitlementConfiguration) {
        snapshot.entitlement = entitlement
        switch entitlement.status {
        case .active:
            lastErrorMessage = nil
        case .revoked:
            lastErrorMessage = "App Store entitlement was revoked."
        case .expired:
            lastErrorMessage = "App Store entitlement expired."
        case .billingRetry:
            lastErrorMessage = "App Store billing retry is required."
        case .inactive, .trialing, .canceled:
            lastErrorMessage = nil
        }
        save()
    }

    public func reconcileCurrentStoreEntitlement(_ entitlement: EntitlementConfiguration?) {
        if let entitlement {
            applyStoreEntitlement(entitlement)
        } else if snapshot.entitlement.plan.isPersonalPaidPlan {
            snapshot.entitlement = EntitlementConfiguration(
                restoreState: snapshot.entitlement.restoreState
            )
            lastErrorMessage = nil
            save()
        }
    }

    public func recordStoreTransactionUpdateError(_ error: any Error) {
        lastErrorMessage = error.localizedDescription
    }

    public func configureTeamPlan(
        teamName: String,
        seatCount: Int,
        assignedSeatCount: Int,
        pricePerSeatCents: Int,
        billingCurrencyCode: String = "USD",
        singleInvoiceEnabled: Bool = true,
        managedDistributionEnabled: Bool = true,
        adminEmailAddress: String? = nil,
        now: Date = Date()
    ) {
        let trimmedName = teamName.trimmingCharacters(in: .whitespacesAndNewlines)
        let team = TeamPlanConfiguration(
            teamName: trimmedName.isEmpty ? "Team Workspace" : trimmedName,
            seatCount: seatCount,
            assignedSeatCount: assignedSeatCount,
            pricePerSeatCents: pricePerSeatCents,
            billingCurrencyCode: billingCurrencyCode,
            singleInvoiceEnabled: singleInvoiceEnabled,
            managedDistributionEnabled: managedDistributionEnabled,
            adminEmailAddress: adminEmailAddress,
            updatedAt: now
        )

        snapshot.entitlement = EntitlementConfiguration(
            plan: .team,
            status: .active,
            purchasedAt: snapshot.entitlement.purchasedAt ?? now,
            isFamilySharingEnabled: false,
            unlocksAllDevicesForAccount: true,
            restoreState: snapshot.entitlement.restoreState,
            team: team
        )
        save()
    }

    public func updateTeamSeatAssignment(_ assignedSeatCount: Int, now: Date = Date()) {
        guard var team = snapshot.entitlement.team else { return }
        team.assignedSeatCount = TeamPlanConfiguration.clampAssignedSeats(
            assignedSeatCount,
            seatCount: team.seatCount
        )
        team.updatedAt = now
        snapshot.entitlement.team = team
        save()
    }

    public func setQuickPasteShortcutsEnabled(_ isEnabled: Bool) {
        snapshot.shortcuts.isQuickPasteEnabled = isEnabled
        onShortcutConfigurationChanged?(snapshot.shortcuts)
        save()
    }

    @discardableResult
    public func setShortcutBinding(
        _ action: ShortcutAction,
        key: String?,
        modifiers: [ShortcutModifier],
        keyCode: UInt16? = nil
    ) -> Bool {
        let binding = ShortcutBinding(key: key, modifiers: modifiers, keyCode: keyCode)
        guard binding.isEnabled,
              binding.isValidUserShortcut,
              !binding.conflictsWithFixedProductShortcut,
              action != .showHidePanel || binding.isValidShowHidePanelShortcut,
              !bindingConflictsWithQuickPaste(binding),
              !ShortcutAction.allCases.contains(where: {
                  $0 != action
                      && action.sharesShortcutScope(with: $0)
                      && binding.conflicts(with: snapshot.shortcuts.binding(for: $0))
              }) else {
            return false
        }
        snapshot.shortcuts.setBinding(binding, for: action)
        onShortcutConfigurationChanged?(snapshot.shortcuts)
        save()
        return true
    }

    public func clearShortcutBinding(_ action: ShortcutAction) {
        snapshot.shortcuts.setBinding(
            ShortcutBinding(key: nil, modifiers: snapshot.shortcuts.binding(for: action).modifiers),
            for: action
        )
        onShortcutConfigurationChanged?(snapshot.shortcuts)
        save()
    }

    @discardableResult
    public func setQuickPasteModifiers(_ modifiers: [ShortcutModifier], plainText: Bool = false) -> Bool {
        let normalized = ShortcutBinding.normalizedModifiers(modifiers)
        let other = plainText
            ? snapshot.shortcuts.quickPasteModifiers
            : snapshot.shortcuts.plainTextQuickPasteModifiers
        guard normalized.contains(.command) || normalized.contains(.control),
              normalized != other,
              !ShortcutAction.allCases.contains(where: { action in
                  let binding = snapshot.shortcuts.binding(for: action)
                  return binding.key.flatMap(Int.init).map({ (1...9).contains($0) }) == true
                      && ShortcutBinding.normalizedModifiers(binding.modifiers) == normalized
              }) else { return false }
        if plainText {
            snapshot.shortcuts.plainTextQuickPasteModifiers = normalized
        } else {
            snapshot.shortcuts.quickPasteModifiers = normalized
        }
        onShortcutConfigurationChanged?(snapshot.shortcuts)
        save()
        return true
    }

    private func bindingConflictsWithQuickPaste(_ binding: ShortcutBinding) -> Bool {
        guard binding.key.flatMap(Int.init).map({ (1...9).contains($0) }) == true else { return false }
        let modifiers = ShortcutBinding.normalizedModifiers(binding.modifiers)
        return modifiers == snapshot.shortcuts.quickPasteModifiers
            || modifiers == snapshot.shortcuts.plainTextQuickPasteModifiers
    }

    public func resetShortcutConfiguration() {
        snapshot.shortcuts = ShortcutConfiguration()
        onShortcutConfigurationChanged?(snapshot.shortcuts)
        save()
    }

    public func setMCPServerEnabled(_ isEnabled: Bool) {
        snapshot.mcp.isServerEnabled = isEnabled
        if isEnabled {
            snapshot.mcp.enabledTools = MCPToolName.defaultEnabledTools
        }
        save()
        onMCPServerConfigurationChanged?(isEnabled)
    }

    public func setMCPTool(_ tool: MCPToolName, enabled isEnabled: Bool) {
        if isEnabled {
            snapshot.mcp.enabledTools.insert(tool)
        } else {
            snapshot.mcp.enabledTools.remove(tool)
        }
        save()
    }

    public func recordMCPAccess(_ entry: MCPAccessLogEntry) {
        snapshot.mcp.accessLog.insert(entry, at: 0)
        if snapshot.mcp.accessLog.count > MCPConfiguration.maxAccessLogEntries {
            snapshot.mcp.accessLog = Array(snapshot.mcp.accessLog.prefix(MCPConfiguration.maxAccessLogEntries))
        }
        save()
    }

    public func clearMCPAccessLog() {
        snapshot.mcp.accessLog.removeAll()
        save()
    }

    public func revokeMCPAccess(at date: Date = Date()) {
        snapshot.mcp.isServerEnabled = false
        snapshot.mcp.enabledTools = []
        snapshot.mcp.lastAccessRevokedAt = date
        save()
        onMCPServerConfigurationChanged?(false)
        onMCPAccessRevoked?()
    }

    public func updateRetentionDays(_ value: Int) {
        snapshot.storage.retentionDays = StorageConfiguration.clampRetentionDays(value)
        pruneHistory()
        save()
    }

    public func updateMaxStorageBytes(_ value: Int) {
        snapshot.storage.maxStorageBytes = StorageConfiguration.clampMaxStorageBytes(value)
        pruneHistory()
        save()
    }

    public func setHistoryEncryptionEnabled(_ isEnabled: Bool) {
        snapshot.security.storageMode = isEnabled ? .encrypted : .standard
        diskStore?.storageMode = snapshot.security.storageMode
        save()
    }

    public func setBiometricHistoryLockEnabled(_ isEnabled: Bool) {
        snapshot.security.requiresBiometricUnlock = isEnabled
        if isEnabled {
            lockHistory()
        } else {
            historyUnlockedAt = Date()
        }
        saveAndFlush()
    }

    public func updateBiometricGracePeriodSeconds(_ value: TimeInterval) {
        snapshot.security.biometricGracePeriodSeconds = max(0, value)
        saveAndFlush()
    }

    public func clearUnpinnedHistory() {
        clearHistory(includePinned: false)
    }

    public func clearAllHistoryIncludingPinnedItems() {
        clearHistory(includePinned: true)
    }

    public func clearHistory(includePinned: Bool) {
        if let clipboardRepository {
            let needsBootstrap = repositoryNeedsBootstrap
            let pinnedItemIDs = userPinnedItemIDs()
            do {
                let allItemIDs = try clipboardRepository.itemIDs()
                let deletedItemIDs = includePinned
                    ? allItemIDs
                    : allItemIDs.filter { !pinnedItemIDs.contains($0) }
                try clipboardRepository.deleteItems(deletedItemIDs)
            } catch {
                repositoryWriteFailed = true
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return
            }

            if includePinned {
                snapshot.items.removeAll()
                dedupeIndex.removeAll()
                pasteStackItems.removeAll()
                for index in snapshot.pinboards.indices {
                    snapshot.pinboards[index].itemIDs.removeAll()
                    snapshot.pinboards[index].updatedAt = Date()
                }
                selectSingleItem(nil)
            } else {
                snapshot.items.removeAll { !pinnedItemIDs.contains($0.id) }
                rebuildDedupeIndex()
                for index in snapshot.pinboards.indices {
                    snapshot.pinboards[index].itemIDs.removeAll { !pinnedItemIDs.contains($0) }
                }
                let remainingIDs = Set(snapshot.items.map(\.id))
                pasteStackItems.removeAll { item in
                    !remainingIDs.contains(item.id)
                }
                selectSingleItem(filteredItems.first?.id)
                refreshExistingSmartPinboards()
            }
            repositoryWriteFailed = false
            if needsBootstrap {
                repositorySyncedDataRevision = nil
            } else {
                repositoryNeedsBootstrap = false
                repositoryUsesBoundedHistoryCache = true
                markClipboardRepositorySynced(to: dataRevision)
            }
            saveAndFlush()
            return
        }

        if includePinned {
            snapshot.items.removeAll()
            dedupeIndex.removeAll()
            pasteStackItems.removeAll()
            for index in snapshot.pinboards.indices {
                snapshot.pinboards[index].itemIDs.removeAll()
                snapshot.pinboards[index].updatedAt = Date()
            }
            selectSingleItem(nil)
            saveAndFlush()
            return
        }

        let pinnedItemIDs = userPinnedItemIDs()
        snapshot.items.removeAll { !pinnedItemIDs.contains($0.id) }
        rebuildDedupeIndex()
        let remainingIDs = Set(snapshot.items.map(\.id))
        pasteStackItems.removeAll { item in
            !remainingIDs.contains(item.id)
        }
        selectSingleItem(filteredItems.first?.id)
        refreshExistingSmartPinboards()
        saveAndFlush()
    }

    public func configureCloudKitSync(
        containerIdentifier: String,
        keyHierarchyVersion: Int = 1,
        capabilityConfigured: Bool = false
    ) {
        let trimmedContainer = containerIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedContainer.isEmpty else {
            lastErrorMessage = "CloudKit sync requires a container identifier."
            return
        }
        guard keyHierarchyVersion > 0 else {
            lastErrorMessage = "CloudKit sync requires an end-to-end encryption key hierarchy."
            return
        }

        snapshot.sync.provider = .cloudKit
        snapshot.sync.isCloudSyncEnabled = true
        snapshot.sync.cloudKitContainerIdentifier = trimmedContainer
        snapshot.sync.keyHierarchyVersion = keyHierarchyVersion
        snapshot.sync.isCloudKitCapabilityConfigured = capabilityConfigured
        if snapshot.sync.readiness.canAttemptCloudSync {
            lastErrorMessage = nil
        } else {
            lastErrorMessage = snapshot.sync.readiness.detail
        }
        save()
    }

    public func disableCloudSync() {
        snapshot.sync = SyncConfiguration()
        save()
    }

    public func setSharedPinboardsEnabled(_ isEnabled: Bool) {
        guard isEnabled else {
            snapshot.sync.isSharedPinboardsEnabled = false
            for index in snapshot.pinboards.indices {
                snapshot.pinboards[index].sharing = nil
                snapshot.pinboards[index].updatedAt = Date()
            }
            save()
            return
        }
        guard snapshot.sync.readiness.canAttemptCloudSync else {
            snapshot.sync.isSharedPinboardsEnabled = false
            lastErrorMessage = "Shared pinboards require configured CloudKit sync and end-to-end encryption."
            save()
            return
        }
        snapshot.sync.isSharedPinboardsEnabled = true
        save()
    }

    public func importCloudSyncPackage(
        _ package: CloudSyncUploadPackage,
        importer: CloudSyncPackageImporter = CloudSyncPackageImporter()
    ) {
        do {
            let result = try importer.importPackage(package, into: snapshot)
            snapshot = result.snapshot
            lastErrorMessage = nil
            selectSingleItem(filteredItems.first?.id)
            save()
        } catch {
            lastErrorMessage = error.localizedDescription
        }
    }

    @discardableResult
    public func uploadCloudSyncSnapshot(
        using service: CloudKitSyncService
    ) async -> CloudSyncUploadResult? {
        do {
            let result = try await service.upload(try await portableSnapshot())
            snapshot.sync.lastSyncAt = result.package.createdAt
            snapshot.sync.lastImportedPackageID = result.package.id
            snapshot.sync.lastSyncStatusMessage = "Encrypted CloudKit sync uploaded."
            lastErrorMessage = nil
            save()
            return result
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func importLatestCloudSyncSnapshot(
        using service: CloudKitSyncService
    ) async -> CloudSyncDownloadResult? {
        let expectedSync = snapshot.sync
        do {
            guard let result = try await service.downloadLatest(into: snapshot) else {
                guard snapshot.sync.isCloudSyncEnabled,
                      snapshot.sync.lastImportedPackageID == nil,
                      snapshot.sync.lastSyncStatusMessage != "No encrypted CloudKit records found." else {
                    return nil
                }
                snapshot.sync.lastSyncStatusMessage = "No encrypted CloudKit records found."
                lastErrorMessage = nil
                save()
                return nil
            }
            guard snapshot.sync.isCloudSyncEnabled,
                  snapshot.sync.cloudKitContainerIdentifier == expectedSync.cloudKitContainerIdentifier,
                  snapshot.sync.keyHierarchyVersion == expectedSync.keyHierarchyVersion,
                  snapshot.sync.isCloudKitCapabilityConfigured == expectedSync.isCloudKitCapabilityConfigured else {
                return nil
            }
            snapshot = result.snapshot
            lastErrorMessage = nil
            selectSingleItem(filteredItems.first?.id)
            save()
            return result
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func markCloudSyncCompleted(at date: Date = Date()) {
        guard snapshot.sync.readiness.canAttemptCloudSync else { return }
        snapshot.sync.lastSyncAt = date
        snapshot.sync.lastSyncStatusMessage = "Encrypted CloudKit sync completed."
        save()
    }

    @discardableResult
    public func sharePinboard(
        _ pinboardID: UUID,
        ownerDisplayName: String = PasteBuddyStore.defaultDeviceName,
        accessMode: PinboardShareAccessMode = .invitationOnly,
        defaultPermission: PinboardSharePermission = .readOnly,
        linkToken: String? = nil
    ) -> String? {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return nil
        }
        guard let index = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return nil }

        let issuedToken = accessMode == .linkAccess ? (linkToken ?? Self.generateShareLinkToken()) : nil
        snapshot.pinboards[index].sharing = PinboardSharingState(
            ownerDisplayName: ownerDisplayName,
            accessMode: accessMode,
            defaultPermission: defaultPermission,
            participants: snapshot.pinboards[index].sharing?.participants ?? [],
            shareLinkTokenHash: issuedToken.map(Self.hashShareLinkToken),
            keyExchange: snapshot.pinboards[index].sharing?.keyExchange
        )
        snapshot.pinboards[index].updatedAt = Date()
        save()
        return issuedToken
    }

    @discardableResult
    public func sharePinboardWithKeyExchange(
        _ pinboardID: UUID,
        ownerIdentity: PinboardShareIdentity,
        ownerDisplayName: String = PasteBuddyStore.defaultDeviceName,
        accessMode: PinboardShareAccessMode = .invitationOnly,
        defaultPermission: PinboardSharePermission = .readOnly,
        keyExchangeService: PinboardShareKeyExchangeService = PinboardShareKeyExchangeService()
    ) -> PinboardKeyExchangeState? {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return nil
        }
        guard let index = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return nil }

        do {
            let setup = try keyExchangeService.setupOwnerKeyExchange(ownerIdentity: ownerIdentity)
            snapshot.pinboards[index].sharing = PinboardSharingState(
                ownerDisplayName: ownerDisplayName,
                accessMode: accessMode,
                defaultPermission: defaultPermission,
                participants: snapshot.pinboards[index].sharing?.participants ?? [],
                shareLinkTokenHash: snapshot.pinboards[index].sharing?.shareLinkTokenHash,
                keyExchange: setup.state
            )
            snapshot.pinboards[index].updatedAt = Date()
            lastErrorMessage = nil
            save()
            return setup.state
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func stopSharingPinboard(_ pinboardID: UUID) {
        guard let index = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        snapshot.pinboards[index].sharing = nil
        snapshot.pinboards[index].updatedAt = Date()
        save()
    }

    @discardableResult
    public func inviteParticipant(
        to pinboardID: UUID,
        displayName: String,
        emailAddress: String? = nil,
        permission: PinboardSharePermission = .readOnly
    ) -> PinboardParticipant? {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return nil
        }
        guard let index = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return nil }
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        if snapshot.pinboards[index].sharing == nil {
            snapshot.pinboards[index].sharing = PinboardSharingState(ownerDisplayName: Self.defaultDeviceName)
        }

        let participant = PinboardParticipant(
            displayName: trimmedName,
            emailAddress: emailAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
            permission: permission
        )
        snapshot.pinboards[index].sharing?.participants.append(participant)
        snapshot.pinboards[index].sharing?.updatedAt = Date()
        snapshot.pinboards[index].updatedAt = Date()
        save()
        return participant
    }

    @discardableResult
    public func inviteParticipantWithKeyExchange(
        to pinboardID: UUID,
        displayName: String,
        participantPublicKeyData: Data,
        ownerIdentity: PinboardShareIdentity,
        emailAddress: String? = nil,
        permission: PinboardSharePermission = .readOnly,
        keyExchangeService: PinboardShareKeyExchangeService = PinboardShareKeyExchangeService()
    ) -> PinboardParticipant? {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return nil
        }
        guard let index = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return nil }
        let trimmedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return nil }
        guard let keyExchange = snapshot.pinboards[index].sharing?.keyExchange else {
            lastErrorMessage = PinboardShareKeyExchangeError.missingKeyExchange.localizedDescription
            return nil
        }

        do {
            let boardKey = try keyExchangeService.unwrapOwnerBoardKey(
                from: keyExchange,
                ownerIdentity: ownerIdentity
            )
            let wrappedBoardKey = try keyExchangeService.wrapBoardKey(
                boardKey,
                recipientPublicKeyData: participantPublicKeyData
            )
            let participant = PinboardParticipant(
                displayName: trimmedName,
                emailAddress: emailAddress?.trimmingCharacters(in: .whitespacesAndNewlines),
                permission: permission,
                keyAgreementPublicKeyData: participantPublicKeyData,
                wrappedBoardKey: wrappedBoardKey,
                boardKeyFingerprint: keyExchange.boardKeyFingerprint
            )
            snapshot.pinboards[index].sharing?.participants.append(participant)
            snapshot.pinboards[index].sharing?.updatedAt = Date()
            snapshot.pinboards[index].updatedAt = Date()
            lastErrorMessage = nil
            save()
            return participant
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func makePinboardInvitationPackage(
        pinboardID: UUID,
        participantID: UUID,
        ownerIdentity: PinboardShareIdentity,
        ownerDisplayName: String = PasteBuddyStore.defaultDeviceName,
        createdAt: Date = Date(),
        expiresAt: Date? = nil,
        invitationService: PinboardShareInvitationService = PinboardShareInvitationService()
    ) -> PinboardShareInvitationPackage? {
        guard let pinboard = snapshot.pinboards.first(where: { $0.id == pinboardID }),
              let sharing = pinboard.sharing,
              let keyExchange = sharing.keyExchange,
              let participant = sharing.participants.first(where: { $0.id == participantID }) else {
            return nil
        }
        guard let participantPublicKeyData = participant.keyAgreementPublicKeyData else {
            lastErrorMessage = PinboardShareKeyExchangeError.invalidPublicKey.localizedDescription
            return nil
        }

        do {
            let recipientIdentity = try invitationService.publicIdentity(
                displayName: participant.displayName,
                publicKeyData: participantPublicKeyData,
                createdAt: createdAt
            )
            lastErrorMessage = nil
            return try invitationService.makeInvitationPackage(
                pinboardID: pinboardID,
                participantID: participantID,
                permission: participant.permission,
                ownerIdentity: ownerIdentity,
                ownerDisplayName: ownerDisplayName,
                recipientIdentity: recipientIdentity,
                keyExchange: keyExchange,
                createdAt: createdAt,
                expiresAt: expiresAt
            )
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func acceptPinboardInvitationPackage(
        _ package: PinboardShareInvitationPackage,
        recipientIdentity: PinboardShareIdentity,
        acceptedAt: Date = Date(),
        invitationService: PinboardShareInvitationService = PinboardShareInvitationService()
    ) -> Data? {
        do {
            let boardKey = try invitationService.acceptInvitation(
                package,
                recipientIdentity: recipientIdentity,
                now: acceptedAt
            )
            var shouldSave = false
            if let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == package.pinboardID }),
               let participantIndex = snapshot.pinboards[pinboardIndex].sharing?.participants.firstIndex(where: { $0.id == package.participantID }) {
                snapshot.pinboards[pinboardIndex].sharing?.participants[participantIndex].acceptedAt = acceptedAt
                snapshot.pinboards[pinboardIndex].sharing?.updatedAt = acceptedAt
                snapshot.pinboards[pinboardIndex].updatedAt = acceptedAt
                shouldSave = true
            }
            if let inboxIndex = snapshot.pinboardInvitationInbox.entries.firstIndex(where: { $0.id == package.id }) {
                snapshot.pinboardInvitationInbox.entries[inboxIndex].status = .accepted
                snapshot.pinboardInvitationInbox.entries[inboxIndex].statusUpdatedAt = acceptedAt
                snapshot.pinboardInvitationInbox.entries[inboxIndex].lastErrorMessage = nil
                shouldSave = true
            }
            if shouldSave {
                save()
            }
            lastErrorMessage = nil
            return boardKey
        } catch {
            markPinboardInvitationPackageFailed(package.id, error: error, at: acceptedAt)
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    @discardableResult
    public func savePendingPinboardInvitationPackages(
        _ packages: [PinboardShareInvitationPackage],
        receivedAt: Date = Date()
    ) -> [PinboardInvitationInboxEntry] {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return []
        }
        guard !packages.isEmpty else { return [] }

        var savedEntries: [PinboardInvitationInboxEntry] = []
        for package in packages {
            if let index = snapshot.pinboardInvitationInbox.entries.firstIndex(where: { $0.id == package.id }) {
                if snapshot.pinboardInvitationInbox.entries[index].status == .pending {
                    snapshot.pinboardInvitationInbox.entries[index].package = package
                    snapshot.pinboardInvitationInbox.entries[index].receivedAt = receivedAt
                    snapshot.pinboardInvitationInbox.entries[index].lastErrorMessage = nil
                }
                savedEntries.append(snapshot.pinboardInvitationInbox.entries[index])
            } else {
                let entry = PinboardInvitationInboxEntry(
                    package: package,
                    receivedAt: receivedAt
                )
                snapshot.pinboardInvitationInbox.entries.append(entry)
                savedEntries.append(entry)
            }
        }

        snapshot.pinboardInvitationInbox.entries.sort { $0.receivedAt > $1.receivedAt }
        lastErrorMessage = nil
        save()
        return savedEntries
    }

    @discardableResult
    public func markPinboardInvitationStatus(
        invitationID: UUID,
        status: PinboardInvitationInboxStatus,
        message: String? = nil,
        updatedAt: Date = Date()
    ) -> PinboardInvitationInboxEntry? {
        guard let index = snapshot.pinboardInvitationInbox.entries.firstIndex(where: { $0.id == invitationID }) else {
            return nil
        }
        snapshot.pinboardInvitationInbox.entries[index].status = status
        snapshot.pinboardInvitationInbox.entries[index].statusUpdatedAt = updatedAt
        snapshot.pinboardInvitationInbox.entries[index].lastErrorMessage = message
        save()
        return snapshot.pinboardInvitationInbox.entries[index]
    }

    @discardableResult
    public func acceptPendingPinboardInvitation(
        invitationID: UUID,
        recipientIdentity: PinboardShareIdentity,
        acceptedAt: Date = Date(),
        invitationService: PinboardShareInvitationService = PinboardShareInvitationService()
    ) -> Data? {
        guard let entry = snapshot.pinboardInvitationInbox.entries.first(where: { $0.id == invitationID }) else {
            return nil
        }
        return acceptPinboardInvitationPackage(
            entry.package,
            recipientIdentity: recipientIdentity,
            acceptedAt: acceptedAt,
            invitationService: invitationService
        )
    }

    private func markPinboardInvitationPackageFailed(
        _ invitationID: UUID,
        error: any Error,
        at date: Date
    ) {
        guard let index = snapshot.pinboardInvitationInbox.entries.firstIndex(where: { $0.id == invitationID }) else {
            return
        }
        if let invitationError = error as? PinboardShareInvitationError, invitationError == .expiredInvitation {
            snapshot.pinboardInvitationInbox.entries[index].status = .expired
        } else {
            snapshot.pinboardInvitationInbox.entries[index].status = .rejected
        }
        snapshot.pinboardInvitationInbox.entries[index].statusUpdatedAt = date
        snapshot.pinboardInvitationInbox.entries[index].lastErrorMessage = error.localizedDescription
        save()
    }

    @discardableResult
    public func acceptParticipantKeyExchange(
        pinboardID: UUID,
        participantID: UUID,
        participantIdentity: PinboardShareIdentity,
        acceptedAt: Date = Date(),
        keyExchangeService: PinboardShareKeyExchangeService = PinboardShareKeyExchangeService()
    ) -> Data? {
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }),
              let participantIndex = snapshot.pinboards[pinboardIndex].sharing?.participants.firstIndex(where: { $0.id == participantID }),
              let participant = snapshot.pinboards[pinboardIndex].sharing?.participants[participantIndex] else {
            return nil
        }
        guard let wrappedBoardKey = participant.wrappedBoardKey else {
            lastErrorMessage = PinboardShareKeyExchangeError.missingWrappedBoardKey.localizedDescription
            return nil
        }
        guard let fingerprint = participant.boardKeyFingerprint else {
            lastErrorMessage = PinboardShareKeyExchangeError.missingKeyExchange.localizedDescription
            return nil
        }

        do {
            let boardKey = try keyExchangeService.unwrapBoardKey(
                wrappedBoardKey,
                recipientIdentity: participantIdentity
            )
            try keyExchangeService.validateBoardKey(boardKey, fingerprint: fingerprint)
            snapshot.pinboards[pinboardIndex].sharing?.participants[participantIndex].acceptedAt = acceptedAt
            snapshot.pinboards[pinboardIndex].sharing?.updatedAt = acceptedAt
            snapshot.pinboards[pinboardIndex].updatedAt = acceptedAt
            lastErrorMessage = nil
            save()
            return boardKey
        } catch {
            lastErrorMessage = error.localizedDescription
            return nil
        }
    }

    public func updateParticipantPermission(
        pinboardID: UUID,
        participantID: UUID,
        permission: PinboardSharePermission
    ) {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return
        }
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }),
              let participantIndex = snapshot.pinboards[pinboardIndex].sharing?.participants.firstIndex(where: { $0.id == participantID }) else {
            return
        }

        snapshot.pinboards[pinboardIndex].sharing?.participants[participantIndex].permission = permission
        snapshot.pinboards[pinboardIndex].sharing?.updatedAt = Date()
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        save()
    }

    public func removeParticipant(pinboardID: UUID, participantID: UUID) {
        guard canManageSharedPinboards else {
            lastErrorMessage = "Shared pinboards require configured CloudKit sync, end-to-end encryption, and explicit sharing opt-in."
            return
        }
        guard let pinboardIndex = snapshot.pinboards.firstIndex(where: { $0.id == pinboardID }) else { return }
        snapshot.pinboards[pinboardIndex].sharing?.participants.removeAll { $0.id == participantID }
        snapshot.pinboards[pinboardIndex].sharing?.updatedAt = Date()
        snapshot.pinboards[pinboardIndex].updatedAt = Date()
        save()
    }

    public var canManageSharedPinboards: Bool {
        snapshot.sync.isSharedPinboardsEnabled && snapshot.sync.readiness.canAttemptCloudSync
    }

    private static func generateShareLinkToken() -> String {
        UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
    }

    private static func hashShareLinkToken(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    public func renameSelectedItem(to title: String) {
        guard let selectedItemID else { return }
        renameItem(selectedItemID, to: title)
    }

    public func renameItem(_ itemID: UUID, to title: String) {
        guard var item = item(withID: itemID) else { return }
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        item.title = trimmed
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        save()
    }

    public func setLabels(_ labels: [String], for itemID: UUID) {
        guard var item = item(withID: itemID) else { return }
        item.labels = ClipboardItem.normalizedLabels(labels)
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        save()
    }

    public func addLabel(_ label: String, to itemID: UUID) {
        guard let item = item(withID: itemID) else { return }
        setLabels(item.labels + [label], for: itemID)
    }

    public func removeLabel(_ label: String, from itemID: UUID) {
        guard let item = item(withID: itemID) else { return }
        let key = label.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
        setLabels(item.labels.filter {
            $0.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) != key
        }, for: itemID)
    }

    public func setReuseCategory(_ category: ClipboardReuseCategory, for itemID: UUID) {
        guard var item = item(withID: itemID) else { return }
        item.reuseCategory = category
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        save()
    }

    public func updateSelectedTextItem(to text: String) {
        guard let selectedItemID else { return }
        updateTextItem(selectedItemID, to: text)
    }

    public func updateTextItem(_ itemID: UUID, to text: String) {
        guard var item = item(withID: itemID) else { return }
        guard item.contentType == .text else { return }
        guard item.payload.text != text else { return }
        let previousURLStrings = item.payload.allURLStrings
        item.payload.text = text
        item.payload.htmlString = nil
        item.payload.rtfData = nil
        item.payload.rtfAssetID = nil
        item.payload.rtfByteCount = nil
        if previousURLStrings != item.payload.allURLStrings {
            item.payload.imageData = nil
            item.payload.imageAssetID = nil
            item.payload.imageByteCount = nil
            completedLinkPreviewMetadataRequests.remove(itemID)
        }
        item.updatedAt = Date()
        item.refreshSearchDocument()
        guard persistHistoryItem(item) else { return }
        save()
    }

    public func togglePasteStack() {
        isPasteStackActive.toggle()
        selectedScope = .pasteStack
    }

    public func startPasteStack() {
        isPasteStackActive = true
        selectedScope = .pasteStack
    }

    public func stopPasteStack() {
        isPasteStackActive = false
    }

    public func clearPasteStack() {
        pasteStackItems.removeAll()
        if selectedScope == .pasteStack {
            selectSingleItem(nil)
        }
    }

    public func reversePasteStackDirection() {
        pasteStackDirection = pasteStackDirection == .topToBottom ? .bottomToTop : .topToBottom
    }

    public func removeStackItem(_ id: UUID) {
        pasteStackItems.removeAll { $0.id == id }
        selectedItemIDs.remove(id)
        if selectedItemID == id {
            selectSingleItem(filteredItems.first?.id)
        }
    }

    public var nextPasteStackItem: ClipboardItem? {
        guard !pasteStackItems.isEmpty else { return nil }
        switch pasteStackDirection {
        case .topToBottom:
            return pasteStackItems.first
        case .bottomToTop:
            return pasteStackItems.last
        }
    }

    @discardableResult
    public func commitNextPasteStackItem(id expectedID: UUID) -> ClipboardItem? {
        guard nextPasteStackItem?.id == expectedID else { return nil }
        let item: ClipboardItem
        switch pasteStackDirection {
        case .topToBottom:
            item = pasteStackItems.removeFirst()
        case .bottomToTop:
            item = pasteStackItems.removeLast()
        }
        if selectedScope == .pasteStack {
            selectSingleItem(filteredItems.first?.id)
        }
        return item
    }

    public func pasteNextStackItem() -> ClipboardItem? {
        guard let item = nextPasteStackItem else { return nil }
        return commitNextPasteStackItem(id: item.id)
    }

    @discardableResult
    public func addItemsToPasteStack(_ itemIDs: [UUID]) -> Bool {
        var seenItemIDs = Set<UUID>()
        var didAddItem = false
        for itemID in itemIDs where seenItemIDs.insert(itemID).inserted {
            guard let item = item(withID: itemID) else { continue }
            appendToPasteStack(item)
            didAddItem = true
        }
        return didAddItem
    }

    private func appendToPasteStack(_ item: ClipboardItem) {
        pasteStackItems.removeAll { $0.id == item.id }
        pasteStackItems.append(item)
    }

    private func syncPasteStackItem(_ item: ClipboardItem) {
        for stackIndex in pasteStackItems.indices where pasteStackItems[stackIndex].id == item.id {
            pasteStackItems[stackIndex] = item
        }
    }

    @discardableResult
    private func persistHistoryItem(_ item: ClipboardItem) -> Bool {
        if let clipboardRepository {
            do {
                try clipboardRepository.upsertItem(item)
            } catch {
                repositoryWriteFailed = true
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return false
            }
        }

        rememberHistoryItem(item)
        syncPasteStackItem(item)
        if clipboardRepository != nil {
            repositoryNeedsBootstrap = false
            repositoryUsesBoundedHistoryCache = true
            repositoryWriteFailed = false
            registerTargetedRepositoryWrite(for: item.id)
        }
        return true
    }

    private func registerTargetedRepositoryWrite(for itemID: UUID) {
        guard clipboardRepository != nil else { return }
        if saveDebounceNanoseconds != nil {
            pendingRepositoryItemIDs.insert(itemID)
            isRepositorySyncInFlight = true
        } else {
            markClipboardRepositorySynced(to: dataRevision)
        }
    }

    private func rememberHistoryItem(_ item: ClipboardItem, moveToFront: Bool = false) {
        if let index = snapshot.items.firstIndex(where: { $0.id == item.id }) {
            snapshot.items[index] = item
            if moveToFront, index != 0 {
                snapshot.items.move(fromOffsets: IndexSet(integer: index), toOffset: 0)
            }
        } else {
            snapshot.items.insert(item, at: 0)
        }
        if repositoryUsesBoundedHistoryCache {
            boundHistoryCacheIfNeeded()
        }
        rebuildDedupeIndex()
    }

    private func refreshDerivedDocumentsIfNeeded() {
        var changed = false
        for index in snapshot.items.indices {
            let currentDocument = snapshot.items[index].searchDocument
            snapshot.items[index].refreshSearchDocument()
            if snapshot.items[index].searchDocument != currentDocument {
                changed = true
            }
        }
        if changed {
            presentationCache = PasteBuddyPresentationCache()
        }
    }

    private func rebuildDedupeIndex() {
        var nextIndex: [PasteBuddyDedupeKey: UUID] = [:]
        for item in snapshot.items {
            nextIndex[Self.deduplicationKey(for: item), default: item.id] = item.id
        }
        dedupeIndex = nextIndex
    }

    private func pruneHistory(now: Date = Date()) {
        if let clipboardRepository {
            let pinnedItemIDs = userPinnedItemIDs()
            let maxStorageBytes = StorageConfiguration.clampMaxStorageBytes(snapshot.storage.maxStorageBytes)
            let cutoff = snapshot.storage.retentionDays > 0
                ? Calendar.current.date(byAdding: .day, value: -snapshot.storage.retentionDays, to: now)
                : nil
            let deletedIDs: [UUID]
            do {
                deletedIDs = try clipboardRepository.pruneItems(
                    retentionCutoff: cutoff,
                    maxStorageBytes: maxStorageBytes,
                    keepingItemIDs: pinnedItemIDs
                )
            } catch {
                repositoryWriteFailed = true
                repositorySyncedDataRevision = nil
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
                return
            }

            guard !deletedIDs.isEmpty else { return }
            let deletedItemIDs = Set(deletedIDs)
            snapshot.items.removeAll { deletedItemIDs.contains($0.id) }
            pasteStackItems.removeAll { deletedItemIDs.contains($0.id) }
            for index in snapshot.pinboards.indices {
                snapshot.pinboards[index].itemIDs.removeAll { deletedItemIDs.contains($0) }
            }
            selectedItemIDs.subtract(deletedItemIDs)
            if selectedItemID.map(deletedItemIDs.contains) == true {
                selectSingleItem(nil)
            }
            rebuildDedupeIndex()
            repositoryNeedsBootstrap = false
            repositoryUsesBoundedHistoryCache = true
            repositoryWriteFailed = false
            markClipboardRepositorySynced(to: dataRevision)
            refreshExistingSmartPinboards()
            return
        }

        let previousItemCount = snapshot.items.count
        let pinnedItemIDs = userPinnedItemIDs()
        let maxStorageBytes = StorageConfiguration.clampMaxStorageBytes(snapshot.storage.maxStorageBytes)
        let cutoff = snapshot.storage.retentionDays > 0
            ? Calendar.current.date(byAdding: .day, value: -snapshot.storage.retentionDays, to: now)
            : nil

        snapshot.items = snapshot.items.filter { item in
            if pinnedItemIDs.contains(item.id) {
                return true
            }
            if let cutoff, max(item.createdAt, item.updatedAt) < cutoff {
                return false
            }
            return true
        }

        var estimatedBytes = snapshot.items.reduce(0) { total, item in
            total + Self.estimatedStorageBytes(for: item)
        }
        if estimatedBytes > maxStorageBytes {
            for index in snapshot.items.indices.reversed() {
                guard !pinnedItemIDs.contains(snapshot.items[index].id) else { continue }
                estimatedBytes -= Self.estimatedStorageBytes(for: snapshot.items[index])
                snapshot.items.remove(at: index)
                if estimatedBytes <= maxStorageBytes {
                    break
                }
            }
        }

        let remainingIDs = Set(snapshot.items.map(\.id))
        pasteStackItems.removeAll { stackItem in
            !remainingIDs.contains(stackItem.id)
        }
        if let selectedItemID, !remainingIDs.contains(selectedItemID) {
            selectSingleItem(filteredItems.first?.id)
        } else {
            let pasteStackIDs = Set(pasteStackItems.map(\.id))
            selectedItemIDs = Set(selectedItemIDs.filter { id in
                remainingIDs.contains(id) || pasteStackIDs.contains(id)
            })
        }
        refreshExistingSmartPinboards()
        if snapshot.items.count != previousItemCount {
            rebuildDedupeIndex()
        }
    }

    private static func estimatedStorageBytes(for item: ClipboardItem) -> Int {
        item.searchDocument.storageBytes
    }

    private static func deduplicationKey(for item: ClipboardItem) -> PasteBuddyDedupeKey {
        PasteBuddyDedupeKey(contentType: item.contentType, hash: item.searchDocument.dedupeHash)
    }

    nonisolated private static func externalizedSnapshotForDiskPersistence(
        _ source: PasteBuddySnapshot,
        hasRepository: Bool
    ) -> PasteBuddySnapshot {
        guard hasRepository else {
            return source
        }
        var snapshot = source
        for index in snapshot.items.indices {
            snapshot.items[index].payload = Self.externalizedPayload(snapshot.items[index].payload)
            snapshot.items[index].refreshSearchDocument()
        }
        return snapshot
    }

    nonisolated private static func externalizedPayload(_ payload: ClipboardPayload) -> ClipboardPayload {
        var externalized = payload
        if let rtfData = payload.rtfData, !rtfData.isEmpty {
            externalized.rtfAssetID = sha256Hex(rtfData)
            externalized.rtfByteCount = rtfData.count
            externalized.rtfData = nil
        }
        if let imageData = payload.imageData, !imageData.isEmpty {
            externalized.imageAssetID = sha256Hex(imageData)
            externalized.imageByteCount = imageData.count
            externalized.imageData = nil
        }
        return externalized
    }

    private static func needsExternalAssetHydration(_ snapshot: PasteBuddySnapshot) -> Bool {
        snapshot.items.contains { item in
            (item.payload.imageData == nil && item.payload.imageAssetID != nil)
                || (item.payload.rtfData == nil && item.payload.rtfAssetID != nil)
        }
    }

    nonisolated private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func boundHistoryCacheIfNeeded() {
        guard repositoryUsesBoundedHistoryCache,
              snapshot.items.count > Self.maxHistoryCacheLimit else {
            return
        }
        snapshot.items = Array(snapshot.items.prefix(Self.maxHistoryCacheLimit))
        rebuildDedupeIndex()
    }

    @discardableResult
    private func deleteHistoryItemsFromRepository(_ itemIDs: [UUID]) -> Bool {
        guard let clipboardRepository else { return true }
        do {
            try clipboardRepository.deleteItems(itemIDs)
            repositoryWriteFailed = false
            return true
        } catch {
            repositoryWriteFailed = true
            repositorySyncedDataRevision = nil
            historyQueryErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    @discardableResult
    private func syncClipboardRepositoryFromSnapshot() -> Bool {
        guard let clipboardRepository else { return true }
        isRepositorySyncInFlight = true
        do {
            _ = try clipboardRepository.synchronize(with: snapshot)
            repositoryNeedsBootstrap = false
            repositoryUsesBoundedHistoryCache = true
            repositoryWriteFailed = false
            markClipboardRepositorySynced(to: dataRevision)
            return true
        } catch {
            isRepositorySyncInFlight = false
            repositorySyncedDataRevision = nil
            repositoryWriteFailed = true
            historyQueryErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
            return false
        }
    }

    private func markClipboardRepositorySynced(to revision: Int) {
        let readinessChanged = repositorySyncedDataRevision != revision
        isRepositorySyncInFlight = false
        repositorySyncedDataRevision = revision
        historyQueryErrorMessage = nil
        presentationCache = PasteBuddyPresentationCache()
        if readinessChanged {
            bumpQueryRevision()
        }
    }

    private var isClipboardRepositoryReadyForHistoryQuery: Bool {
        guard clipboardRepository != nil else { return true }
        guard repositorySyncedDataRevision == dataRevision else {
            // Keep serving the last coherent SQLite revision while a known
            // synchronization is in flight. A settled mismatch still fails closed.
            guard !isHistoryQueryTransitioning else { return true }
            let message = PasteBuddyDatabaseError.repositoryOutOfSync.localizedDescription
            historyQueryErrorMessage = message
            lastErrorMessage = message
            return false
        }
        return true
    }

    private func databaseFilteredItems(
        pinboardID: UUID?,
        offset: Int,
        limit: Int
    ) -> [ClipboardItem]? {
        guard let clipboardRepository else {
            return nil
        }
        guard isClipboardRepositoryReadyForHistoryQuery else { return [] }
        guard let request = databasePageRequest(
            pinboardID: pinboardID,
            offset: offset,
            limit: limit
        ) else {
            return []
        }
        do {
            let items = try clipboardRepository.fetchPage(request)
            return items
        } catch {
            historyQueryErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
            return []
        }
    }

    private func databaseFilteredItemCount(pinboardID: UUID?) -> Int? {
        guard let clipboardRepository else {
            return nil
        }
        guard isClipboardRepositoryReadyForHistoryQuery else { return 0 }
        guard let request = databasePageRequest(
            pinboardID: pinboardID,
            offset: 0,
            limit: 1
        ) else {
            return 0
        }
        do {
            let count = try clipboardRepository.filteredItemCount(request)
            return count
        } catch {
            historyQueryErrorMessage = error.localizedDescription
            lastErrorMessage = error.localizedDescription
            return 0
        }
    }

    private func databasePageRequest(
        pinboardID: UUID?,
        offset: Int,
        limit: Int
    ) -> ClipboardItemPageRequest? {
        let filters = resolvedSearchFilters()
        guard !filters.isImpossible else { return nil }
        return ClipboardItemPageRequest(
            searchQuery: filters.textQuery,
            contentType: contentTypeFilter,
            sourceAppName: filters.sourceAppName,
            deviceName: deviceFilter,
            dateFilter: dateFilter,
            pinboardID: pinboardID,
            excludedItemIDs: pendingRepositoryItemIDs,
            limit: limit,
            offset: offset
        )
    }

    private func repositoryPageRequest(
        for scope: PasteScope,
        offset: Int,
        limit: Int
    ) -> ClipboardItemPageRequest? {
        let pinboardID: UUID?
        switch scope {
        case .history, .pasteStack:
            pinboardID = nil
        case .pinboard(let id):
            pinboardID = id
        }
        return databasePageRequest(
            pinboardID: pinboardID,
            offset: offset,
            limit: limit
        )
    }

    private func filteredItemsCacheKey() -> PasteBuddyFilteredItemsCacheKey {
        PasteBuddyFilteredItemsCacheKey(
            dataRevision: dataRevision,
            queryRevision: queryRevision,
            isHistoryAccessLocked: isHistoryAccessLocked,
            dateFilterTimeBucket: dateFilterTimeBucket()
        )
    }

    private func mainListItemsCacheKey() -> PasteBuddyFilteredItemsCacheKey {
        PasteBuddyFilteredItemsCacheKey(
            dataRevision: dataRevision,
            queryRevision: queryRevision,
            isHistoryAccessLocked: isHistoryAccessLocked,
            dateFilterTimeBucket: dateFilterTimeBucket()
        )
    }

    private func cachedItemByID() -> [UUID: ClipboardItem] {
        let key = PasteBuddyReportCacheKey(dataRevision: dataRevision)
        if presentationCache.itemByIDKey == key {
            return presentationCache.itemByID
        }
        let index = Dictionary(uniqueKeysWithValues: snapshot.items.map { ($0.id, $0) })
        presentationCache.itemByIDKey = key
        presentationCache.itemByID = index
        return index
    }

    private func selectedItemsCacheKey() -> PasteBuddySelectedItemsCacheKey {
        PasteBuddySelectedItemsCacheKey(
            filteredItemsKey: filteredItemsCacheKey(),
            selectedItemID: selectedItemID,
            selectedItemIDs: selectedItemIDs
        )
    }

    private func availableFilterValues() -> PasteBuddyAvailableFilterValues {
        let cacheKey = PasteBuddyAvailableFilterValuesCacheKey(
            dataRevision: dataRevision,
            queryRevision: queryRevision,
            isHistoryAccessLocked: isHistoryAccessLocked
        )
        if presentationCache.availableFilterValuesKey == cacheKey {
            return presentationCache.availableFilterValues
        }

        guard !cacheKey.isHistoryAccessLocked else {
            let values = PasteBuddyAvailableFilterValues()
            presentationCache.availableFilterValuesKey = cacheKey
            presentationCache.availableFilterValues = values
            return values
        }

        var sourceApps = Set<String>()
        var devices = Set<String>()
        if let clipboardRepository,
           isClipboardRepositoryReadyForHistoryQuery {
            do {
                sourceApps.formUnion(try clipboardRepository.availableSourceApps())
                devices.formUnion(try clipboardRepository.availableDevices())
            } catch {
                historyQueryErrorMessage = error.localizedDescription
                lastErrorMessage = error.localizedDescription
            }
        } else if clipboardRepository == nil {
            for item in snapshot.items {
                insertNonEmpty(item.sourceAppName, into: &sourceApps)
                insertNonEmpty(item.deviceName, into: &devices)
            }
        }
        for item in pasteStackItems {
            insertNonEmpty(item.sourceAppName, into: &sourceApps)
            insertNonEmpty(item.deviceName, into: &devices)
        }

        let values = PasteBuddyAvailableFilterValues(
            sourceApps: sourceApps.sorted(),
            devices: devices.sorted()
        )
        presentationCache.availableFilterValuesKey = cacheKey
        presentationCache.availableFilterValues = values
        return values
    }

    private func dateFilterTimeBucket() -> Int? {
        switch dateFilter {
        case .any:
            return nil
        case .today:
            let startOfDay = Calendar.current.startOfDay(for: Date())
            return Int(startOfDay.timeIntervalSinceReferenceDate / 60)
        case .last7Days:
            return Int(Date().timeIntervalSinceReferenceDate / 60)
        }
    }

    private func insertNonEmpty(_ value: String, into values: inout Set<String>) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        values.insert(trimmed)
    }

    private func filtered(_ items: [ClipboardItem]) -> [ClipboardItem] {
        let filters = resolvedSearchFilters()
        guard !filters.isImpossible else { return [] }
        let normalizedQuery = ClipboardItem.normalizedSearchQuery(filters.textQuery)
        return items.filter { item in
            item.matchesNormalizedSearchQuery(normalizedQuery)
                && matchesStructuredFilters(item, sourceAppName: filters.sourceAppName)
        }
    }

    private func historyItemsInPageOrder(_ items: [ClipboardItem]) -> [ClipboardItem] {
        let snapshotOrder = Dictionary(
            uniqueKeysWithValues: snapshot.items.enumerated().map { ($0.element.id, $0.offset) }
        )
        return items.sorted { lhs, rhs in
            if lhs.createdAt != rhs.createdAt {
                return lhs.createdAt > rhs.createdAt
            }
            let lhsOrder = snapshotOrder[lhs.id] ?? .max
            let rhsOrder = snapshotOrder[rhs.id] ?? .max
            if lhsOrder != rhsOrder {
                return lhsOrder < rhsOrder
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }
    }

    private func matchesStructuredFilters(_ item: ClipboardItem, sourceAppName: String? = nil) -> Bool {
        if let contentTypeFilter, !item.effectiveContentTypes.contains(contentTypeFilter) {
            return false
        }
        if let sourceAppName = sourceAppName ?? sourceAppFilter, item.sourceAppName != sourceAppName {
            return false
        }
        if let deviceFilter, item.deviceName != deviceFilter {
            return false
        }
        if !dateFilter.contains(item.createdAt) {
            return false
        }
        return true
    }

    private func resolvedSearchFilters() -> PasteBuddyResolvedSearchFilters {
        let parts = PasteBuddySearchQueryParts.parse(searchQuery)
        let mentionedSourceApp = parts.sourceAppMention.flatMap(resolveSourceAppName)
        let mentionHasNoMatch = parts.sourceAppMention != nil && mentionedSourceApp == nil
        if mentionHasNoMatch {
            return PasteBuddyResolvedSearchFilters(textQuery: parts.textQuery, sourceAppName: nil, isImpossible: true)
        }

        if let sourceAppFilter, let mentionedSourceApp, sourceAppFilter != mentionedSourceApp {
            return PasteBuddyResolvedSearchFilters(textQuery: parts.textQuery, sourceAppName: nil, isImpossible: true)
        }

        return PasteBuddyResolvedSearchFilters(
            textQuery: parts.textQuery,
            sourceAppName: sourceAppFilter ?? mentionedSourceApp,
            isImpossible: false
        )
    }

    private func resolveSourceAppName(_ mention: String) -> String? {
        let normalizedMention = Self.normalizedAppMention(mention)
        guard !normalizedMention.isEmpty else { return nil }

        let sourceApps = availableSourceApps
        return sourceApps.first { Self.normalizedAppMention($0) == normalizedMention }
            ?? sourceApps.first { Self.normalizedAppMention($0).hasPrefix(normalizedMention) }
            ?? sourceApps.first { Self.normalizedAppMention($0).contains(normalizedMention) }
    }

    private func stableFilterSuggestionText(for suggestion: ClipboardFilterDescriptor) -> String {
        let valueName: String
        switch suggestion.kind {
        case .contentType:
            valueName = ClipboardContentType(rawValue: suggestion.value)?.stableName ?? suggestion.value
        case .date:
            valueName = ClipboardDateFilter(rawValue: suggestion.value)?.stableName ?? suggestion.value
        case .sourceApp, .device:
            valueName = suggestion.value
        }
        return "\(suggestion.kind.stableName) \(valueName)"
    }

    private func availableFilterSuggestions() -> [ClipboardFilterDescriptor] {
        let cacheKey = PasteBuddyFilterSuggestionsCacheKey(
            dataRevision: dataRevision,
            queryRevision: queryRevision,
            isHistoryAccessLocked: isHistoryAccessLocked
        )
        if presentationCache.filterSuggestionsKey == cacheKey {
            return presentationCache.filterSuggestions
        }

        let contentTypeSuggestions = ClipboardContentType.allCases
            .filter { $0 != contentTypeFilter }
            .map(filterDescriptor(for:))
        let sourceAppSuggestions = availableSourceApps
            .filter { $0 != sourceAppFilter }
            .map { filterDescriptor(kind: .sourceApp, value: $0) }
        let deviceSuggestions = availableDevices
            .filter { $0 != deviceFilter }
            .map { filterDescriptor(kind: .device, value: $0) }
        let dateSuggestions = ClipboardDateFilter.allCases
            .filter { $0 != .any && $0 != dateFilter }
            .map(filterDescriptor(for:))

        let suggestions = contentTypeSuggestions
            + sourceAppSuggestions
            + deviceSuggestions
            + dateSuggestions
        presentationCache.filterSuggestionsKey = cacheKey
        presentationCache.filterSuggestions = suggestions
        return suggestions
    }

    private func filterDescriptor(for contentType: ClipboardContentType) -> ClipboardFilterDescriptor {
        ClipboardFilterDescriptor(
            kind: .contentType,
            value: contentType.rawValue,
            title: "\(ClipboardFilterKind.contentType.displayName): \(contentType.displayName)",
            subtitle: "Filter clipboard items by content type"
        )
    }

    private func filterDescriptor(for dateFilter: ClipboardDateFilter) -> ClipboardFilterDescriptor {
        ClipboardFilterDescriptor(
            kind: .date,
            value: dateFilter.rawValue,
            title: "\(ClipboardFilterKind.date.displayName): \(dateFilter.displayName)",
            subtitle: "Filter clipboard items by copied date"
        )
    }

    private func filterDescriptor(kind: ClipboardFilterKind, value: String) -> ClipboardFilterDescriptor {
        let subtitle: String
        switch kind {
        case .contentType:
            subtitle = "Filter clipboard items by content type"
        case .sourceApp:
            subtitle = "Filter clipboard items by source app"
        case .device:
            subtitle = "Filter clipboard items by device"
        case .date:
            subtitle = "Filter clipboard items by copied date"
        }

        return ClipboardFilterDescriptor(
            kind: kind,
            value: value,
            title: "\(kind.displayName): \(value)",
            subtitle: subtitle
        )
    }

    private static func normalizedColorHex(_ colorHex: String) -> String {
        let raw = colorHex
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "#"))
            .uppercased()
        guard raw.count == 6, Int(raw, radix: 16) != nil else {
            return ""
        }
        return "#\(raw)"
    }

    private static func normalizedSuggestionQuery(_ query: String) -> String {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else {
            return trimmed.lowercased()
        }
        return String(trimmed.dropFirst()).lowercased()
    }

    private static func normalizedAppSuggestionQuery(_ query: String) -> String {
        let parts = PasteBuddySearchQueryParts.parse(query)
        if let mention = parts.sourceAppMention {
            return normalizedAppMention(mention)
        }
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("@") else {
            return normalizedAppMention(trimmed)
        }
        return normalizedAppMention(String(trimmed.dropFirst()))
    }

    private static func normalizedAppMention(_ value: String) -> String {
        value
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init)
            .joined()
            .lowercased()
    }

    private func isSmartPinboard(_ id: UUID) -> Bool {
        guard let index = snapshot.pinboards.firstIndex(where: { $0.id == id }) else { return false }
        return isSmartPinboard(at: index)
    }

    private func isSmartPinboard(at index: Int) -> Bool {
        snapshot.pinboards.indices.contains(index)
            && SmartPinboardCategory.isSmartPinboardName(snapshot.pinboards[index].name)
    }

    private static func userPinboardName(for name: String, fallback: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolved = trimmed.isEmpty ? fallback : trimmed
        guard SmartPinboardCategory.isSmartPinboardName(resolved) else { return resolved }
        return "\(resolved) Pinboard"
    }

    @discardableResult
    private func refreshExistingSmartPinboards(now: Date = Date()) -> Bool {
        let removedObsolete = removeObsoleteSmartPinboards()
        let categories = snapshot.pinboards.compactMap { SmartPinboardCategory.category(forPinboardName: $0.name) }
        guard !categories.isEmpty else { return removedObsolete }
        _ = upsertSmartPinboards(categories: categories, createMissing: false, now: now)
        return true
    }

    @discardableResult
    private func removeObsoleteSmartPinboards() -> Bool {
        let oldCount = snapshot.pinboards.count
        snapshot.pinboards.removeAll { pinboard in
            SmartPinboardCategory.obsoletePinboardNames.contains(
                pinboard.name.trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }
        return snapshot.pinboards.count != oldCount
    }

    @discardableResult
    private func upsertSmartPinboards(
        categories: [SmartPinboardCategory],
        createMissing: Bool,
        now: Date = Date()
    ) -> [Pinboard] {
        var result: [Pinboard] = []
        for category in categories {
            let itemIDs = smartPinboardItemIDs(for: category)
            if let index = snapshot.pinboards.firstIndex(where: { $0.name == category.pinboardName }) {
                if snapshot.pinboards[index].itemIDs != itemIDs
                    || snapshot.pinboards[index].colorHex != category.colorHex {
                    snapshot.pinboards[index].itemIDs = itemIDs
                    snapshot.pinboards[index].colorHex = category.colorHex
                    snapshot.pinboards[index].updatedAt = now
                }
                result.append(snapshot.pinboards[index])
            } else if createMissing {
                let pinboard = Pinboard(
                    name: category.pinboardName,
                    colorHex: category.colorHex,
                    itemIDs: itemIDs,
                    createdAt: now,
                    updatedAt: now
                )
                snapshot.pinboards.append(pinboard)
                result.append(pinboard)
            }
        }
        return result
    }

    private func smartPinboardItemIDs(for category: SmartPinboardCategory) -> [UUID] {
        if let clipboardRepository,
           isClipboardRepositoryReadyForHistoryQuery,
           let itemIDs = try? clipboardRepository.itemIDs(for: category) {
            return itemIDs
        }
        return snapshot.items
            .filter(category.matches)
            .map(\.id)
    }

    private func userPinnedItemIDs() -> Set<UUID> {
        Set(userPinboards.flatMap(\.itemIDs))
    }
}

private struct PasteBuddySearchQueryParts: Equatable {
    var textQuery: String
    var sourceAppMention: String?

    static func parse(_ query: String) -> PasteBuddySearchQueryParts {
        let tokens = query.split(whereSeparator: { $0.isWhitespace })
        var textTokens: [String] = []
        var sourceAppMention: String?

        for token in tokens {
            let value = String(token)
            guard sourceAppMention == nil, value.hasPrefix("@") else {
                textTokens.append(value)
                continue
            }

            let mention = String(value.dropFirst())
                .trimmingCharacters(in: .punctuationCharacters)
            if !mention.isEmpty {
                sourceAppMention = mention
            }
        }

        return PasteBuddySearchQueryParts(
            textQuery: textTokens.joined(separator: " "),
            sourceAppMention: sourceAppMention
        )
    }
}

private struct PasteBuddyResolvedSearchFilters {
    var textQuery: String
    var sourceAppName: String?
    var isImpossible: Bool
}

private struct PasteBuddyPresentationCache {
    var mainListItemsKey: PasteBuddyFilteredItemsCacheKey?
    var mainListItems: [ClipboardItem] = []
    var filteredItemsKey: PasteBuddyFilteredItemsCacheKey?
    var filteredItems: [ClipboardItem] = []
    var selectedItemsKey: PasteBuddySelectedItemsCacheKey?
    var selectedItemsInDisplayOrder: [ClipboardItem] = []
    var availableFilterValuesKey: PasteBuddyAvailableFilterValuesCacheKey?
    var availableFilterValues = PasteBuddyAvailableFilterValues()
    var filterSuggestionsKey: PasteBuddyFilterSuggestionsCacheKey?
    var filterSuggestions: [ClipboardFilterDescriptor] = []
    var itemByIDKey: PasteBuddyReportCacheKey?
    var itemByID: [UUID: ClipboardItem] = [:]
    var storageUsageReportKey: PasteBuddyReportCacheKey?
    var storageUsageReport: StorageUsageReport?
    var cloudSyncPreflightReportKey: PasteBuddyReportCacheKey?
    var cloudSyncPreflightReport: CloudSyncPreflightReport?
    var mobileGuidanceReportKey: PasteBuddyReportCacheKey?
    var mobileGuidanceReport: MobileIntegrationGuidanceReport?
    var privacyPostureReportKey: PasteBuddyReportCacheKey?
    var privacyPostureReport: PrivacyPostureReport?
    var accessibilityLocalizationQualityReportKey: PasteBuddyReportCacheKey?
    var accessibilityLocalizationQualityReport: AccessibilityLocalizationQualityReport?
}

private struct PasteBuddyFilteredItemsCacheKey: Equatable {
    var dataRevision: Int
    var queryRevision: Int
    var isHistoryAccessLocked: Bool
    var dateFilterTimeBucket: Int?
}

private struct PasteBuddySelectedItemsCacheKey: Equatable {
    var filteredItemsKey: PasteBuddyFilteredItemsCacheKey
    var selectedItemID: UUID?
    var selectedItemIDs: Set<UUID>
}

private struct PasteBuddyAvailableFilterValuesCacheKey: Equatable {
    var dataRevision: Int
    var queryRevision: Int
    var isHistoryAccessLocked: Bool
}

private struct PasteBuddyFilterSuggestionsCacheKey: Equatable {
    var dataRevision: Int
    var queryRevision: Int
    var isHistoryAccessLocked: Bool
}

private struct PasteBuddyReportCacheKey: Equatable {
    var dataRevision: Int
    var timeBucket: Int?

    init(dataRevision: Int, timeBucket: Int? = nil) {
        self.dataRevision = dataRevision
        self.timeBucket = timeBucket
    }
}

private struct PasteBuddyAvailableFilterValues {
    var sourceApps: [String] = []
    var devices: [String] = []
}

private struct PasteBuddyDedupeKey: Hashable {
    var contentType: ClipboardContentType
    var hash: String
}

public struct DeletedClipboardItem: Equatable, Sendable {
    public var item: ClipboardItem
    public var pinboardIDs: [UUID]
    public var pasteStackIndex: Int?

    public init(item: ClipboardItem, pinboardIDs: [UUID], pasteStackIndex: Int? = nil) {
        self.item = item
        self.pinboardIDs = pinboardIDs
        self.pasteStackIndex = pasteStackIndex
    }
}

extension Array {
    fileprivate mutating func move(fromOffsets offsets: IndexSet, toOffset offset: Int) {
        let movingValues = offsets.map { self[$0] }
        remove(atOffsets: offsets)
        let insertionOffset = offset - offsets.filter { $0 < offset }.count
        insert(contentsOf: movingValues, at: insertionOffset)
    }

    fileprivate mutating func remove(atOffsets offsets: IndexSet) {
        for offset in offsets.sorted(by: >) {
            remove(at: offset)
        }
    }
}
