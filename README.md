# iPhone Backup Extractor

<img src="Archive.svg" width="128" height="128" alt="Blue archive folder holding photographs of a mountain sunset">

**v0.1.0-beta | macOS | source only | MIT**

Browse and recover photos and videos from encrypted iPhone backups. Photos
is the only supported category.

## Why?

Importing photos manually from an iPhone can be buggy. If you don’t use iCloud Photos, you can import them from a local Finder backup instead.

| Light | Dark |
| :---: | :---: |
| [![Photos recovery summary for a sample iPhone backup in light mode](docs/backup-overview-light.png)](docs/backup-overview-light.png?raw=true) | [![Photos recovery summary for a sample iPhone backup in dark mode](docs/backup-overview-dark.png)](docs/backup-overview-dark.png?raw=true) |

Open a copied Finder backup with its known password to preview stills or
export a small sample before importing.
The original backup is read-only. This is not a password recovery tool or a
complete device restore. Use only backups you are authorized to open.

**Start with a sample.** Keep independent backups of the source and Photos
library. Direct sync writes to the **System Photo Library** and can propagate
through iCloud Photos. The app cannot undo imports.

## Build

Use macOS 14 or later with recent Apple Command Line Tools or Xcode (Swift 6,
macOS 15 SDK or newer recommended). No package downloads or developer account
are required. Clone [iPhone Backup Extractor](https://github.com/draconnus/iphone-backup-extractor)
and build it in a fresh checkout:

```sh
git clone https://github.com/draconnus/iphone-backup-extractor.git
cd iphone-backup-extractor
sh test.sh
sh build.sh
```

The build generates the app icon from `Archive.svg` using macOS `sips` and
`iconutil`. Open `build/iPhone Backup Extractor.app` in Finder. The build targets the
current CPU and uses local ad-hoc signing, not a notarized distribution
certificate. Never rebuild over a running copy. The tests generate their own
encrypted fixtures and use a mock library, not your photos or backups.

## Choose a destination

1. Copy the **whole** finished backup to a private local folder outside cloud
   sync. Click **Choose Backup** (Command-O) and select the folder containing
   `Manifest.plist` and `Manifest.db`.
   Enter the password only in the app. The summary counts manifest records,
   not verified media. Browse Photos loads still previews on demand.
2. **Folder sample:** choose Export Sample and a local destination outside
   the backup. Read `Report.txt` and check resolution, playback and edits.
   For a separate library, quit Photos, hold Option while opening it, choose
   Create New, then File > Import. Import Originals together and Edits
   separately. Do not designate the new library as the System Photo Library.
   Folder export is a sample, not a bulk export.
3. **Optional direct sync:** check the System Photo Library and iCloud settings.
   Choose Sync to Photos, decide whether to include renders, then Allow Access
   & Preflight. Full Photos access is needed to compare local originals.
   Opening another library with Option does **not** redirect PhotoKit.
   Review issues and the proposed additions to **Recovered iPhone Media**.
   Confirm First 5, verify them in Photos, then preflight again. Check they
   are no longer offered before confirming All ready. Already-present assets
   are not moved into the album, modified or deleted.

## Limits and recovery

- Only modern two-stage encrypted Finder backups with a standalone manifest
  up to 512 MiB and recognized DCIM and edit paths are supported. Files absent
  from the copy (including iCloud-only originals) cannot be recovered.
  No downloads, app attachments, album restoration or edit reconstruction.
- Preview/sample files must be under 512 MiB. Sync accepts up to 8 GiB per
  resource. Leave room for up to 16 GiB of temporary plaintext for a pair,
  plus Photos storage and working space. **Space is not reserved or guaranteed.**
  A full disk can leave partial exports or an uncertain import. Check free
  space on both volumes before starting.
- Live candidates in the sample are filename-based. Sync requires matching
  embedded IDs for same-stem still/movie pairs. Ambiguous groups are held
  for review. Renders are separate assets. Missing capture dates may fall
  back to file dates; timezone-less EXIF uses local time.
- Duplicate checks compare original bytes, not visual similarity. Every
  preflight can read the entire locally available library. Renamed cloud-only
  copies, re-encodes and concurrent library changes can evade detection.
  Avoid other imports or library switching while syncing.
- Cancel between items; the current transaction may finish. After interruption,
  check Photos, then preflight again. Confirmed additions remain. Failed or
  unverified writes need review; unresolved journal entries are excluded, not
  automatically retried. Do not delete the journal to force a retry.

Real PhotoKit permission, import and iCloud behavior are not validated by the
synthetic suite. See [Privacy](PRIVACY.md), [Design](DESIGN.md),
[Contributing](CONTRIBUTING.md) and [License](LICENSE).
