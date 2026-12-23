import SwiftUI

@main
struct BookHavenApp: App {
    @StateObject private var catalog = CatalogStore()

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(catalog)
        }
    }
}

