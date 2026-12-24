# Book Haven for iOS

This directory is the first native iOS milestone for Book Haven.

The desktop app currently couples the UI to Electron, Node.js, DuckDB, and aria2c. iOS needs a native client and an explicit service boundary instead of trying to embed those desktop processes. The native starter now includes:

- SwiftUI tabs for Library, Search, and Settings.
- Book detail navigation.
- A source-neutral JSON manifest importer. It accepts an array or an object containing `books`, `items`, `records`, `releases`, or `torrents`; each row can provide title/display name, authors, language, format, torrent hash, magnet link or URL, file path, size, index, and collection/group.
- Saved-book persistence using `UserDefaults`.
- Collection filtering and a persisted local download queue with enqueue, pause, resume, and remove controls.

The queue now includes a native transfer engine for user-provided `.torrent` URLs and magnet links: it supports HTTP(S) and UDP trackers, compact peer discovery, peer fallback, single- and multi-file torrents, piece requests, SHA-1 verification, progress, and local Documents-folder output. MSE/PE-encrypted peers remain unsupported and fail with a clear queue error; the engine does not silently downgrade or bypass peer verification. Only use manifests and files you own or are authorized to access.

## Open in Xcode

The repository includes `project.yml` for XcodeGen. Open the generated `BookHaven.xcodeproj` locally with Xcode, or run `xcodegen generate --spec project.yml` on macOS.

Recommended deployment target: iOS 17.0.

## Next port milestones

1. Replace the in-memory catalog array with SwiftData for large local indexes.
2. Add MSE/PE peer encryption with explicit user-visible security state.
3. Add destination selection and file-provider export for completed files.
4. Add authentication and offline sync once the service contract is defined.

## GitHub IPA builds

The `iOS IPA` workflow runs on GitHub's macOS runner for pushes to `main` and `ios/initial-port`, manual dispatches, and `v*` tags. Each run uploads `BookHaven-iOS-unsigned` as an Actions artifact. A version tag also publishes the IPA to a GitHub Release.

The current artifact is intentionally unsigned because Apple signing certificates and provisioning profiles must remain private. It is suitable for inspection; physical-device installation requires a later signing step with repository secrets.

