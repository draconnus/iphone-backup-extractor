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

## Sync Hidden Items

Open the backup and choose **Sync Hidden Items…** on the summary, then
**Check Hidden Items**. The status above the scrolling details shows progress
and the final result even when there are no matches. If prompted, allow Full
Photos access. Review the counts and choose
**Hide All Matches… → Hide All Matches**. This separate action never imports,
unhides or changes favourites. **Hiding may sync through iCloud Photos.**
To undo it, use Photos. Cancellation does not undo submitted changes.

Requires supported backup `Photos.sqlite` metadata (`ZHIDDEN = 1`), a valid
local comparison snapshot and completed receipts for this library. It never
starts a Deep scan. Only recorded targets are checked, not untracked copies.
Missing, ambiguous, inaccessible or changed matches are skipped. A locked
Hidden album may prevent verification even after a successful write. Check
Photos if the result is unconfirmed. Rendered edits count separately only
when the backup mutation path and an independent receipt identify them.

**CAT07A only:** If the manifest has no catalogue digest, Check opens a
read-only suggestion list directly. Expand **No verified Mac match** to see
unselectable candidates, even without a cache. SQLite consistency does **not** authenticate hidden
flags. Check local filenames carefully and tick each exact match you want
hidden. Nothing starts selected. Choose **Hide N Items… → Hide Selected Items**
or **Hide All Matches…** for every eligible visible match in the current review,
including unchecked rows, never the entire library. Cancel keeps your selections.
Confirm the count and possible iCloud sync. No suggestions are used for
favourites or import. Empty, unsupported or mismatched digests remain blocked.

Choose **Copy Diagnostic** after a failure to copy the stage and a safe
reason code. For unavailable hidden matches, the sheet distinguishes one
global blocker (cache, library history or permission) from per-item counts
for receipts, backup verification and local Photos originals. A cache miss
alone is not a failure. No scan or download is started to fill gaps.
If a media digest field is genuinely absent, Hidden Items reads the complete
local original and compares its SHA-256 with a scoped receipt and the current
Mac original. Both Live Photo components must match. Renders require their
own receipt. This does not authenticate the catalogue. Empty, malformed or
mismatched digests and incomplete files remain ineligible.
Digest errors also include the available type, length and
catalogue checks. Share only that text, not the local review rows.
Hidden checks accept one verified
catalogue up to 1 GiB in supported CameraRoll, Media or Home domain locations.
Missing digests, ambiguous tables, unknown flags and WAL or rollback journals
are not guessed away. Never delete sidecars to force a check.

`CAT07A` means absent, `CAT07B` empty, `CAT07C` unsupported length and
`CAT07D` malformed or unsupported type. `CAT11D` means the decrypted bytes
did not match. The catalogue reader verifies the manifest SHA-1 as 20 raw
bytes or its exact hexadecimal or padded Base64 encoding. A different length
does not establish another algorithm. Share the message, never the digest.

After CAT07A, **Copy Diagnostic** distinguishes empty or nonregular files,
block alignment (`CAT11A`), shorter or longer than allowed (`CAT11S/L`),
read failure or early EOF (`CAT11R/T`), decryption setup, update, finalization
or output length (`CAT11C/U/B/O`), and SQLite header, page layout or consistency
(`CAT12`, `CAT12P`, `CAT17I`). For `CAT11S` and `CAT11L` only, the sheet and
copied diagnostic show the encrypted Photos.sqlite byte count, the manifest's
declared size and exactly how many bytes shorter or longer the file is.
The comparison uses the declared size directly, without subtracting padding.
On `CAT11S`, Check also decrypts the available blocks in memory and reports
SQLite header recognition, page size, declared and available full pages, and
the read-only `integrity_check` outcome. For WAL mode it checks an immutable
temporary copy of the main file only, without editing the header. The result
may be stale. A separate line reports whether the manifest lists a matching
WAL file; WAL mode alone does not imply one exists. A listed WAL still blocks
review. Incomplete layouts show why the check was not run. Even `ok` does not authenticate a catalogue
or clear the size mismatch.

**Optional CAT11S recovery:** Only for an absent digest, a complete WAL-mode
main file with matching page counts, no listed sidecars, a supported schema
and a successful integrity check, choose **Review Recovery Suggestions**.
These flags may be stale. Nothing is preselected. Check each local filename,
select only exact matches you recognize, then choose **Hide N Items… → Hide
Selected Items**, or use **Hide All Matches…** to confirm all eligible matches
in this review. Hiding may sync via iCloud. The app rechecks the snapshot,
receipts and originals before writing. Recovery never imports or sets favourites.
Use a completed local copy; never trim, pad or repair the backup in place.

## Save a diagnostic report

In **Sync to Photos**, run Quick or Deep preflight. When preflight, import
or favourite marking finishes, stops, fails or is cancelled, choose **Save
Diagnostic Report…** at the top of the scrollable area (Command-S). Choose
a new `.json` filename in a private local folder. Save before closing the
sheet or running preflight again. There is no automatic upload.

The JSON separates preflight from the subsequent action. It includes software
versions, mode, outcome, counts, issue codes, timings and up to five slow
imports by position, not name. Missing fields mean unavailable or inapplicable;
zero means none observed. Staging bytes and Photos callback bytes are cumulative,
not file sizes. History counts can include repeat updates. Review before sharing.
**Do not share `Report.txt` from a media export**: it contains private names.

## Quick or Deep

**Let an active import finish and quit the previous app before switching builds.**
Keep the existing sync database in place. The first preflight adds a cache
under the same exclusive lock, without replacing completed or pending receipts.
An older build can still use the receipts but won't use the cache.

**Deep** (default) reads the selected backup media and available local Photos
originals again, bypassing both comparison caches. It refreshes the local
database without clearing receipts or downloading media. Run it once on this
version, after changing libraries, or when the library has changed independently.

**Quick** checks duplicates against the last Deep database and recorded imports
only. It does not scan Photos, read Photos originals or recheck library content
during import. **Untracked items already in Photos can be duplicated. Removed
items can still be recorded and skipped.** A recorded match is not evidence of
current availability. A missing, invalid or expired baseline requires Deep;
Quick never silently switches to a library scan. Changing modes discards the plan.

Quick skips staging known matches with reliable filesystem generations and
source digests. It reads unknown or changed backup items to compare full hashes.
Both modes hold pending or uncertain imports, check Live pairs, verify source
bytes before writing and verify new additions and album membership. Neither
changes hidden status. New favourites and problem-file export work in both.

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
- Duplicate checks compare original bytes, not visual similarity. A Deep
  preflight can read the entire locally available library. Renamed cloud-only
  copies, re-encodes and concurrent library changes can evade detection.
  Avoid other imports or library switching while syncing.
- The sync sheet keeps the title and main actions visible. Scroll the middle
  to review the full plan or issues. During Deep import, the app keeps its
  verified preflight index and tracks confirmed additions. When PhotoKit
  reports metadata-only updates, it can keep comparing against those
  identities without reading media again. If more than 64 updates in one
  history check lack clear evidence, the batch stops before another write.
  Let Photos finish updating, then preflight again.
- For Deep targeted checks, a different first
  64 KiB rules out a match; a matching prefix requires a full comparison.
  Later candidates are checked against deferred changes too. Outside additions
  or removals, matching or ambiguous components, album changes and unavailable change
  history stop the import with a reason. Check Photos before preflighting again.
  At batch end the app checks album membership and recent history without
  another media scan. A warning about unverified updates does not undo
  confirmed additions. Review Photos and run preflight again.
- During import, **Item** measures time on the backup file. **Recheck**
  measures time comparing updated Photos assets, not reading that backup
  file. Counts and bytes accumulate across resources and passes for this
  item. More changes can raise the total. A large, progressing check can
  take minutes. If Photos keeps changing, let it settle and preflight again.
  After 15 seconds without progress the sheet shows what to do. A video
  metadata read idle for 60 seconds skips that item before submission;
  a stalled Photos comparison stops the batch rather than risk duplicates.
  Slow reads that keep delivering data can take longer. Cancel requests a
  stop; synchronous system calls may need to return first. If Photos is
  committing or verifying, **keep the app open and do not retry**. The
  current write must settle before another can start. After interruption,
  check Photos, then preflight again. Confirmed additions remain. Failed or
  unverified writes need review; unresolved journal entries are excluded, not
  automatically retried. Do not delete the journal to force a retry.

Real PhotoKit permission, import and iCloud behavior are not validated by the
synthetic suite. See [Privacy](PRIVACY.md), [Design](DESIGN.md),
[Contributing](CONTRIBUTING.md) and [License](LICENSE).
