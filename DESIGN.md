# iPhone Backup Extractor

Open a local backup, then review Photos, the only supported category.
The window toolbar closes the backup. Browsing and sync stay in sheets
so the summary remains the starting point for each action.

## Decisions

1. Recover Photos library originals (photos, videos and both components of
   Live Photos) plus edited versions where available. Keep edits separate
   so they never replace originals. Exclude app-only attachments from v1.
2. If only edit instructions exist, export just the original and flag the
   unavailable edited version in the report. Do not export the instructions
   or try to recreate edits.
3. Keep the password, backup and recovered media out of agent sessions.
   Develop with synthetic fixtures. The owner runs real exports locally.
4. Milestone 1: inventory the backup and offer an optional sample export.
   The owner can check full-resolution files locally before a bulk export.
5. Build a native Swift macOS app using only Apple SDKs and system libraries.
   Launch from Finder and complete every step in the UI. No CLI needed.
   Stop and discuss blockers rather than adding any external dependency.
6. Sample one of each available type: still, video, Live Photo and edited
   item. Include related originals and both Live Photo components.
7. After opening a backup, show a recovery summary with a Browse Photos
   action. Do not wait for thumbnail generation to display the summary.
8. Export to a folder first. Quit Photos, hold Option while launching Photos,
   choose Create New and use File > Import in that separate library. Do not
   designate it as the System Photo Library. Folder export never uses PhotoKit.
9. Direct sync is a separate, explicit option for the **System Photo Library
   only**. It does not target an Option-opened non-system library. Photos may
   propagate additions via iCloud. Never delete, update or reorganize existing
   assets. No automatic/background sync, library switching or iCloud downloads.

## Recovery summary

Show device and backup date, original media counts, estimated export size,
and items needing attention. Distinguish files listed in the inventory from
files actually verified. Count a Live Photo once; edits are not new photos.
Offer Browse Photos and Export Sample without requiring a full export.

## Sample layout and verification

Use a new private sample directory with numbered item folders in Originals
and Edits. Keep paired files together. Verify decrypted size, the manifest
SHA-1 digest when present, and byte-for-byte readback. The report distinguishes
missing renders and verification failures. This does not prove media decodes
or Photos recognizes a Live Photo; the owner checks both before bulk work.

## Direct sync

- After opening the copy, choose Sync to Photos, optionally include renders,
  then Allow Access & Preflight. Full read/write authorization is required
  to check existing assets. Denied, restricted, limited or revoked access
  blocks sync, not folder export. No Photos changes until explicit confirmation.
- Preflight scans visible-to-PhotoKit originals (including accessible hidden
  and burst assets) with network access disabled. Compare SHA-256 of original
  bytes or the ordered pair of hashes. Existing matches stay where they are.
  Hold partial matches, unreadable name/date matches and unresolved prior
  imports for review. Unavailable assets with different names and dates,
  re-encoded copies, hidden content not exposed by Photos and concurrent edits
  cannot be reliably deduplicated. A scan can take time even for First 5.
- Recognized DCIM and mutation paths only; standalone Manifest.db up to
  512 MiB. Sample/preview files must be below 512 MiB. Sync streams up to
  8 GiB per resource in 1 MiB chunks. Metadata/index memory scales with
  item count. One private staging directory per item, up to 16 GiB for a
  pair, plus Photos storage. Clean after success, error or cancellation;
  after abrupt termination, stale staging is removed at next preflight.
- Files are not re-encoded. Use original filenames and EXIF/QuickTime dates,
  then backup file dates if known. EXIF without offset uses local time.
  Same-stem original or render still/movie pairs require matching embedded
  Apple and QuickTime content UUIDs. Mixed ambiguous groups are held back.
  Same-type siblings are separate assets. Rendered edits are independent
  assets, not Photos edit histories. Instruction-only edits are reported.
- Review ready items, counts and issues; choose First 5 or All ready, then
  confirm. Add only new items to **Recovered iPhone Media**, creating that
  regular album on first insertion if absent. Ambiguous albums, changed
  sources or detected outside insertions/deletions invalidate the plan.
  PhotoKit cannot atomically exclude other apps changing the library.
- Recheck source hashes, record intent in the exclusive local SQLite journal
  (`~/Library/Application Support/local.photoextractor.macos/sync.sqlite`),
  submit one asset plus album membership per transaction, then verify asset,
  membership and Live subtype. Journal stores hashes and Photos IDs, not
  passwords or media. Cancellation lets the current commit finish. Run
  preflight again to resume or retry rejected items. Never assume a missing
  or interrupted receipt means a write did not occur; unresolved cases stay
  excluded for manual review. No rollback or automatic retry.

## Private owner verification

Use the signed app under `build/` after quitting the earlier version yourself.
Check the System Photo Library and iCloud settings first. Try First 5, verify
the album, dates, resolution, playback and pairing, then preflight again
and confirm those items are no longer ready before choosing All ready.
`sh test.sh` uses only generated files and a mock Photos store. It does not
request permission or exercise a real library or PhotoKit transaction.
