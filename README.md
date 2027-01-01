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
   Choose Sync to Photos, select **Deep** for the first run, decide whether
   to include renders, then Allow Access & Preflight. Both modes require Full
   Photos access for the System Photo Library.
   Opening another library with Option does **not** redirect PhotoKit.
   Review issues and the proposed additions to **Recovered iPhone Media**.
   Confirm First 5, verify them in Photos, then preflight again. Check they
   are no longer offered before confirming All ready. Already-present assets
   are not moved into the album, modified or deleted by import.

### Inspect problem files

After preflight or import, choose **Export Problem Files…**, even when zero
items are ready. The folder picker starts at Desktop. Choose a private local
folder instead if Desktop syncs to iCloud. Each run creates a separate
**unencrypted** Problem Files folder with numbered copies and `Report.txt`.
The report distinguishes unreadable formats, incomplete pairs, missing records
and skipped matches. A skipped item isn't necessarily broken. Available parts
are saved independently, without conversion, only after the backup length and
digest pass. Missing originals, absent renders, unknown entries and failed
checks are reported, not reconstructed. This does not change Photos.

### Favourites

Preflight looks for a standalone, digest-verified `Media/PhotoData/Photos.sqlite`
under 512 MiB. Supported `ZASSET` or `ZGENERICASSET` rows must have a unique
DCIM directory and filename and an explicit `ZFAVORITE` value of 0 or 1.
Missing, unsupported, ambiguous or incomplete data means **unknown**, not
unfavourited. New originals carry known favourites when you confirm import;
separate renders don't inherit them.

For existing items (including prior imports), use **Deep**, expand **Review existing matches**
and separately confirm **Mark as Favourites…**. This works with zero additions.
The app rechecks local original bytes on both sides, including both Live
components. Duplicate, unavailable, alternate, changed or pending matches may
be excluded. Library changes can require another preflight. Nothing is unmarked.
**iCloud Photos may sync favourites to other devices.** Preflight again before
performing another action that writes to Photos.


Real PhotoKit permission, import and iCloud behavior are not validated by the
synthetic suite. See [Privacy](PRIVACY.md), [Design](DESIGN.md),
[Contributing](CONTRIBUTING.md) and [License](LICENSE).
