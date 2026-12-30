# Privacy and local storage

The app has no analytics, upload service or remote account. Use local,
non-synced folders and an encrypted Mac volume. macOS, Photos, backup tools
and cloud sync services operate independently of the app.

- The password is entered in a secure field. The app does not save or log it.
  Derived keys, manifest data and previews are processed in memory. Closing
  the backup releases app references, not a guarantee of secure memory erasure.
- Samples are **unencrypted** and retain original metadata, including possible
  location data. Reports can contain personal filenames and relative paths.
  Partial samples may remain after an error. Protect or remove these yourself.
- Only direct sync asks for Full Photos access, on explicit preflight. It
  reads available originals, including accessible hidden and burst items,
  to compare content locally. Network retrieval is disabled for resource
  requests. Photos itself can sync imports and albums to iCloud and other
  devices. Review or revoke access in System Settings > Privacy & Security >
  Photos when finished.
- Preflight and import stage plaintext under
  `~/Library/Application Support/local.photoextractor.macos/SyncStage/`.
  The app requests backup exclusion and removes each item's directory after
  use. An abrupt exit or cleanup failure may leave plaintext until the next
  preflight. Do not inspect, move or remove staging during an import.
- `sync.sqlite` in the same application support folder (beside `SyncStage`)
  retains content hashes and local Photos identifiers across runs. Treat it
  and its SQLite sidecars as private. Removing it loses interruption history.
  Deleting the app does not remove exports, Photos additions or this folder.

Never post backup files, passwords, media, screenshots, reports, logs, local
paths, device identifiers, hashes or database contents to issues or chats.
Use generated examples only. See [Contributing](CONTRIBUTING.md).
