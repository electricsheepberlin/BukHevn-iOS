# Book Haven for iOS

This directory is the first native iOS milestone for Book Haven.

The desktop app currently couples the UI to Electron, Node.js, DuckDB, and aria2c. iOS needs a native client and an explicit service boundary instead of trying to embed those desktop processes. The native starter now includes:

- SwiftUI tabs for Library, Search, and Settings.
- Book detail navigation.
- A `CatalogRepository` boundary with a bundled JSON implementation.
- Saved-book persistence using `UserDefaults`.

## Open in Xcode

The repository includes `project.yml` for XcodeGen. Open the generated `BookHaven.xcodeproj` locally with Xcode, or run `xcodegen generate --spec project.yml` on macOS.

Recommended deployment target: iOS 17.0.

## Next port milestones

1. Add an API-backed implementation of `CatalogRepository` and select it at app startup.
2. Add a local persistence layer using SwiftData for saved books and collections.
3. Add a download coordinator using `URLSessionDownloadTask`; keep torrent resolution/download service-side.
4. Add authentication and offline sync once the service contract is defined.

## GitHub IPA builds

The `iOS IPA` workflow runs on GitHub's macOS runner for pushes to `main` and `ios/initial-port`, manual dispatches, and `v*` tags. Each run uploads `BookHaven-iOS-unsigned` as an Actions artifact. A version tag also publishes the IPA to a GitHub Release.

The current artifact is intentionally unsigned because Apple signing certificates and provisioning profiles must remain private. It is suitable for inspection; physical-device installation requires a later signing step with repository secrets.

