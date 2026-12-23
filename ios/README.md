# Book Haven for iOS

This directory is the first native iOS milestone for Book Haven.

The desktop app currently couples the UI to Electron, Node.js, DuckDB, and aria2c. iOS needs a native client and an explicit service boundary instead of trying to embed those desktop processes. The native starter now includes:

- SwiftUI tabs for Library, Search, and Settings.
- Book detail navigation.
- A `CatalogRepository` boundary with a bundled JSON implementation.
- Saved-book persistence using `UserDefaults`.

## Open in Xcode

Create a new **iOS App** target in Xcode named `BookHaven`, choose SwiftUI and Swift, then add the files in `ios/BookHaven/` to the target. Add `Resources/books.json` to the app target.

Recommended deployment target: iOS 17.0.

## Next port milestones

1. Add an API-backed implementation of `CatalogRepository` and select it at app startup.
2. Add a local persistence layer using SwiftData for saved books and collections.
3. Add a download coordinator using `URLSessionDownloadTask`; keep torrent resolution/download service-side.
4. Add authentication and offline sync once the service contract is defined.

