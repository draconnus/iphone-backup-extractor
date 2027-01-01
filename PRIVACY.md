# Privacy and local storage

The app has no analytics, upload service or remote account. Use local,
non-synced folders and an encrypted Mac volume. macOS, Photos, backup tools
and cloud sync services operate independently of the app.

- The password is entered in a secure field. The app does not save or log it.
  Derived keys, manifest data and previews are processed in memory. Closing
  the backup releases app references, not a guarantee of secure memory erasure.
- Samples and problem-file exports are **unencrypted** and retain metadata, including possible
  location data. Reports can contain personal filenames and relative paths.
  Desktop may sync to iCloud. Partial exports may remain after cancellation
  or an error. Protect or remove these yourself.
- Preflight reads the backup's Photos.sqlite in memory when supported. Only
  original paths and favourite flags are used for matching. The app does not
  store that database or favourite flags in its comparison cache or receipts.
- **Sync Hidden Items** also requires Full Photos access on explicit check.
  It processes hidden flags in memory and fetches recorded targets only.
  With CAT07A, Check opens a read-only review displaying local filenames for individual
  selection; these names are not copied into diagnostics. A source cache miss may require
  temporary private staging of that candidate. No hidden list is saved.
  For CAT11S and CAT11L, **Copy Diagnostic** includes the encrypted catalogue
  size, manifest size and directional difference in bytes, but no paths or keys.
  CAT11S adds decryption and SQLite status, page size and page counts. The
  diagnostic uses a temporary in-memory buffer (1 GiB limit), cleared after
  the check. WAL-mode checks also make a private, backup-excluded plaintext
  copy of the main file in local temporary storage. The app opens it read-only
  and removes it after checking or cancellation. A crash during the check
  can leave temporary data; deletion is not secure erasure.
  Diagnostics report matching WAL record presence, not paths or row contents.
  Optional CAT11S recovery reads unverified hidden suggestions only after
  opt-in. Review and confirmation repeat the protected snapshot check.
  The snapshot fingerprint stays in memory and is not copied into diagnostics.
  Hidden matching diagnostics include counts by fixed reason, source cache
  hits and misses, and targeted lookup counts, never filenames or asset IDs.
  When media digests are absent, Hidden Items hashes the complete candidate
  components using private staging and repeats verification before hiding.
  Computed hashes are not included in the copied diagnostic.
  Confirmed hiding may propagate via iCloud Photos.
- Direct sync asks for Full Photos access on explicit preflight. Deep
  reads available originals, including accessible hidden and burst items,
  to compare content locally. Network retrieval is disabled for resource
  requests. Photos itself can sync imports, albums and favourite changes to iCloud and other
  devices. Review or revoke access in System Settings > Privacy & Security >
  Photos when finished.
- Preflight, import, favourite checks and problem-file export stage plaintext under
  `~/Library/Application Support/local.photoextractor.macos/SyncStage/`.
  The app requests backup exclusion and removes each item's directory after
  use. An abrupt exit or cleanup failure may leave plaintext until the next
  preflight. Do not inspect, move or remove staging during an import.
- `sync.sqlite` in the same application support folder (beside `SyncStage`)
  retains content hashes and local Photos identifiers across runs. Treat it
  and its SQLite sidecars as private. Removing it loses interruption history.
  Deleting the app does not remove exports, Photos additions or this folder.
- Quick checks duplicates only against the local database. It checks library
  scope, authorization and the destination, and verifies its own additions
  without reading Photos media. Neither mode changes hidden status.
- The same database caches comparison data from Deep and verified backup
  mappings from subsequent checks. It includes a random baseline identifier,
  receipt bindings, hashed component and uncertain-match exclusions,
  original and alternate hashes, media kind, hashed asset and source-version
  keys, a date-fallback flag and an opaque PhotoKit change token. These fingerprints can link
  matching content across scans. The cache does not store media, passwords,
  decryption keys, filenames, paths, capture dates or location data. Replacing
  a snapshot is not secure erasure. Do not delete receipts to clear the cache.

- The latest diagnostic summary stays in memory while the sync sheet is open.
  Only **Save Diagnostic Report…** writes its unencrypted JSON. It contains
  numeric software versions, operation codes, counts, elapsed times, byte
  totals, thresholds and slow item positions. It excludes names, paths, media
  dates, identifiers, hashes, credentials and raw errors. These totals can
  still reveal library size and usage patterns. Review before sharing, and
  avoid cloud-synced save locations. The app never sends it anywhere.

Never post backup files, passwords, media, screenshots, media export reports, logs, local
paths, device identifiers, hashes or database contents to issues or chats.
Use generated examples only. See [Contributing](CONTRIBUTING.md).
