import SwiftUI

@main
struct BookHavenApp: App {
    @StateObject private var catalog = CatalogStore()
    @StateObject private var downloads = DownloadQueueStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(catalog)
                .environmentObject(downloads)
        }
    }
}

