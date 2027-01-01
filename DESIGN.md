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
   propagate additions and favourites via iCloud. Import never changes existing
   assets. No automatic/background sync, library switching or iCloud downloads.

## Inspection and favourites

Keep issue-to-file associations in memory. Export only associated validated
media records, not entire groups for missing edits or library errors. Stage each
component separately under the lock. Require a manifest digest before copying
to an exclusive file in a new private directory; verify SHA-256 on readback.

Read the optional backup catalogue in a query-only in-memory SQLite connection.
Reject WAL/journal sidecars, conflicting tables or duplicate paths. Join exact
DCIM paths to manifest-validated IDs, never stems or dates. Live items use
the still row only when no separate movie row conflicts. Positive flags set
the creation request. A separate single-use confirmation for existing assets
requires unique complete evidence, no conflicting receipt, fresh offline
rechecks of all ordered components and clean persistent history. Submit only
`isFavorite = true`, await the transaction and verify the flags. Never write
import receipts for this operation. A concurrent change after the final check
cannot be excluded by PhotoKit.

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
- Deep scans visible-to-PhotoKit originals (including accessible hidden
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

## Quick and Deep preflight

Under the existing directory lock, add `preflight_v1` without altering
`imports`. Publish one checksummed snapshot with its scan-start cursor in
one SQLite statement after validation. Cancellation before publication
leaves the previous snapshot usable. Receipts are separate durable writes;
a cache miss, reset or rollback to an older build never clears them.

Deep starts with empty comparisons on both sides and enumerates the current
authorized library. Save complete ordered identities, component exclusions,
uncertain content hashes and a fresh generation with the library-bound token.
Bind verified writes to that generation in `scoped_imports_v1` in the same
transaction as receipt completion. Pending intent remains a separate durable
write. Older receipts need a matching asset fingerprint from Deep to count as
verified. Conflicting and pending receipts block component overlaps in Quick.

Quick validates the token at batch boundaries without enumerating changes.
It uses local records only, retaining the Deep generation and cursor. It
neither starts the change observer nor runs candidate or final library scans.
Authorization, destination checks, source verification and verification of
each write still apply. Missing or expired scope requires explicit Deep.
Neither mode writes hidden status. Only Deep permits existing-match favourites.

During Deep review reject outside
insertions and deletions during review. Before publishing preflight, fully
recheck changed originals against the index. During import, pair persistent
updates with one-use live change details (`assetContentChanged == false`,
same asset and media type/subtypes) and require complete baseline hashes.
Missing, late or repeated evidence requires targeted comparisons; more than
64 uncertain IDs in one fetch stop the batch before another write. Never
advance the stored preflight cursor during import. Final Deep reconciliation checks
confirmed IDs in the destination album and remaining history without media
requests, reporting incomplete checks separately from write receipts.

For targeted checks compare the original, Live components and alternates
against all staged parts.
If the first 64 KiB differs from every candidate prefix, cancel the offline
read and retain the prefix hash and asset ID in memory. Short originals
and matching prefixes require full hashes. Revisit deferred IDs for later
matching prefixes, and check later candidates against all newly verified
component hashes. Never publish partial evidence to the persistent cache.
An overlap, missing baseline, changed layout or failed comparison stops
before recording intent. Confirmed insertions join the baseline.
Coalesce repeated asset IDs within each history fetch and resume from the
last change actually consumed. A later update to the same asset requires
fresh verification. Count checks, resources and bytes across passes for
one candidate, separately from its staging time. Allow three reread passes
and require a clean follow-up; elapsed time alone never fails a progressing
batch. Missing evidence,
unavailable history, continuous changes or a changed album stop the batch.
Only complete ordered sets count as verified originals. Individual verified
components can block an overlapping import, not establish a complete pair.
Cached identities count for duplicate checks, not local readability.
Read at most four assets concurrently and merge in enumeration order in
windows of 64. Throttle scan progress to 100 ms plus stage boundaries.

Source keys bind the backup scope, edit role and ordered manifest records
to persistent file generations on specific volumes and inodes. Check versions
around staging. Quick can skip staging recorded matches with reliable versions;
all other candidates are staged, including those with changed source evidence.
Always stage and verify hashes, pairing and date before submitting a write.

## Standalone hidden sync

Only a genuinely absent catalogue digest opens suggestions directly on Check.
Candidates lacking scoped receipts remain read-only and cannot be selected.
Check SQLite integrity in memory; consistency is not authenticity. Bind choices
to single-use review row IDs. Before submitting a selected batch, recheck the
manifest and catalogue snapshots, staged source identities, receipts and current
Photos originals. This path supplies neither favourites nor import decisions.
Hide All Matches freezes the current review's eligible set for a separate
counted confirmation without changing individual checkbox state.

CAT11S never passes ordinary catalogue validation. For genuinely absent
digests only, bind a separate recovery offer to the complete decrypted WAL-mode
main file (including any padding). Check schema on the same immutable connection
after integrity_check. Read hidden rows only after opt-in and repeat validation
on each confirmed batch. Never promote recovery data to verified flags.

Missing media digests are distinct from missing catalogue digests. Only a
genuinely absent media field permits uncached full SHA-256 comparison with
scoped receipts and targeted Photos originals. Repeat staging on selection;
do not create a reusable source version or change import validation.

Read only explicit integer hidden rows and aggregate unknown counts from
the verified catalogue. Stream its decryption into memory (1 GiB maximum);
verify length and SHA-1 before SQLite access. Accept only allowlisted domains
and PhotoData locations. Normalize known mobile DCIM prefixes before testing
uniqueness. Reject duplicate paths and ambiguous groups. Use
version-bound backup identities or verify only the indicated components.
Require a completed receipt bound to the library snapshot and a targeted
offline comparison of all originals. A separately receipted mutation render
needs its own comparison. Before each batch of at most 32, check scope, read
visible targets again and reject intervening target changes. Submit only
`isHidden = true`. Await writes and count only observable hidden results;
stop on an uncertain batch. No scan, automatic retry or hidden-state journal.

## Diagnostic summaries

Collect task-local counters and monotonic phase durations, retaining only
the five slowest import positions. Capture the recorder explicitly for
PhotoKit callbacks. Encode a separate allowlisted value, not UI state,
receipts, errors or log strings. The preflight snapshot survives into the
action report. Reconciliation errors are separate from submission failures.
JSON is generated only on request; a crash cannot produce a report.

## Import waits

Track each item's phase in memory. The sheet samples it once a second,
independently of PhotoKit callbacks. The 60-second inactivity timer applies
only to cancellable video metadata and offline Photos resource reads. Data
chunks and completed metadata steps reset it. A single completion gate
ignores late results. Synchronous filesystem, ImageIO and PhotoKit fetches
are not forcibly interrupted. Only isolated format/metadata failures before
submission and definite rejections permit continuing the batch.

The write and membership check run serially outside parent cancellation.
Keep the lock, pending intent and staging directory through their return.
Never time out or retry an outstanding transaction. An ambiguous result
stops the batch with the pending receipt intact.

## Private owner verification

Use the signed app under `build/` after quitting the earlier version yourself.
Check the System Photo Library and iCloud settings first. Try First 5, verify
the album, dates, resolution, playback and pairing, then preflight again
and confirm those items are no longer ready before choosing All ready.
`sh test.sh` uses only generated files and a mock Photos store. It does not
request permission or exercise a real library or PhotoKit transaction.
