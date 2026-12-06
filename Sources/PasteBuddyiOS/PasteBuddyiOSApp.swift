import PasteBuddyCore
import PasteBuddyMobile
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

@main
struct PasteBuddyiOSApp: App {
    @Environment(\.scenePhase) private var scenePhase
    @State private var store: PasteBuddyStore
    @State private var irohSync: IrohClipboardSyncService
    @State private var lastPasteboardChangeCount = 0

    init() {
        let resolvedStore = MobileStoreFactory.makeStore()
        resolvedStore.load()
        _store = State(initialValue: resolvedStore)
        _irohSync = State(initialValue: MobileStoreFactory.makeIrohSyncService())
    }

    var body: some Scene {
        WindowGroup {
            MobileClipboardBrowserView(
                store: store,
                irohSync: PasteBuddyFeatureAvailability.irohClipboardSync ? irohSync : nil
            )
                .task {
                    captureForegroundClipboard()
                    guard PasteBuddyFeatureAvailability.irohClipboardSync else { return }
                    irohSync.onItemReceived = { [store] item in
                        guard let storedItem = store.addSyncedItem(item) else { return }
                        MobilePasteboardWriter.copy(storedItem)
                    }
                    await irohSync.start()
                }
                .onChange(of: scenePhase) { _, phase in
                    guard phase == .active else { return }
                    captureForegroundClipboard()
                }
        }
    }

    private func captureForegroundClipboard() {
        #if canImport(UIKit)
        let changeCount = UIPasteboard.general.changeCount
        guard changeCount != lastPasteboardChangeCount else { return }
        lastPasteboardChangeCount = changeCount
        guard let item = MobilePasteboardWriter.currentClipboardItem() else { return }
        _ = store.addCapturedItem(item)
        #endif
    }
}
