# Book Haven for iOS

This directory is the first native iOS milestone for Book Haven.

The desktop app currently couples the UI to Electron, Node.js, DuckDB, and aria2c. iOS needs a native client and an explicit service boundary instead of trying to embed those desktop processes. The starter app below provides that boundary with a local catalog store, so the UI can be built independently of the eventual catalog/download service.

## Open in Xcode

Create a new **iOS App** target in Xcode named `BookHaven`, choose SwiftUI and Swift, then replace the generated source files with the files in `ios/BookHaven/`. Add `Resources/books.json` to the app target.

Recommended deployment target: iOS 17.0.

## Next port milestones

1. Replace `CatalogStore.loadLocalCatalog()` with an API-backed repository.
2. Add a local persistence layer using SwiftData for saved books and collections.
3. Add a download coordinator using `URLSessionDownloadTask`; keep torrent resolution/download service-side.
4. Add authentication and offline sync once the service contract is defined.

