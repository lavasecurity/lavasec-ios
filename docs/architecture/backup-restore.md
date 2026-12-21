# Encrypted backup files

Settings offers Export Backup and Import Backup. The app authorizes both actions
locally. It has no Lava sign-in, backup service, upload queue or remote lookup.
The Files destination is the user's choice. A third-party file provider may sync
the encrypted document or need a connection to retrieve it.

## Export and unlock

Each export uses a fresh content key and a new eight-word recovery phrase.
The user must acknowledge saving the phrase. An optional passkey adds a second
way to unwrap the same key. Registration uses a distinct random handle to avoid
replacing a credential used by an earlier file. A separate assertion must return
the matching credential and a PRF result before export can proceed.

`PortableBackupFile` authenticates the version 2 header and key slots with
the AES-GCM payload. The file includes salts and an optional passkey credential
identifier. It excludes the phrase, passkey secret and PRF result. Inputs are
bounded to 8 MiB. The app writes only ciphertext to a protected temporary file,
then removes it when the picker returns. Cancellation allows a retry.

The passkey provider handles credential availability and synchronization.
Keep the associated domain for `lavasecurity.app`. A locally available file
and its original phrase suffice for offline import, even if passkey access is
unavailable. Keep the phrase separate from the file. Android portable v1 and
legacy remote envelopes require separate migration.

## Review and apply

`BackupRestorePlan` in AppServices owns resolver validation, the effective restored pair
and its before/after review. It normalizes the whole library and projects its active filter
into the configuration. `FilterReplacementSummary` in Kit reuses `FilterConfigurationDiff`
for filter changes, including custom source definitions replaced under an existing ID.
Custom names resolve from the reviewed filter, and changed accepted-content versions get
a separate notice because they can change which cached rules are usable.

`BackupController` authorizes a single confirmation for the prepared review.
Unlocking or closing a review never replaces settings. The hub reports a distinct
outcome if the reviewed configuration and library were durably written but the
filtering artifacts could not be published. The UI must retain that result even
when the app was temporarily covered during the write.

Every restore method follows this boundary. Changed DNS settings require a separate
acknowledgement. Invalid primary/fallback endpoints, including dormant saved values, are
refused using the interactive resolver validator. Selected custom DNS is refused on Free;
restore does not substitute another resolver to satisfy the tier. Protection state, device
entitlement, chaining preferences, QA settings and the current persistence generation stay
local. A backup protection hint cannot start or stop the VPN or replace this device's saved intent.

The review labels protection as belonging to this iPhone and shows effective and saved DNS
settings, all recording preferences, earned Lava Guard unlocks, active filter and library
changes. The library comparison preserves numbered filter order, including reorder-only
changes that affect which non-active filters fit the current tier. Added and removed domain
rules are listed separately, so an added exception
cannot disappear among unchanged entries. Confirmation checks the in-memory pair and on-disk
configuration generation. The shared writer repeats the generation fence under its lock,
so an extension commit cannot be overwritten between review and persistence.

File metadata cannot prove who created the backup. Review the effective
changes before accepting them. `BackupRestorePlanTests` covers validation,
stale confirmation and the write fence. Device acceptance includes Files,
VoiceOver, passkey recovery and VPN behavior.

## Import replacement

Shared imports use `ShareableFilterConfiguration.replacementSummary(for:)` and the same
`FilterReplacementSummary` to review removed/added blocklists, blocked domains and custom
source definitions. Allowed exceptions and DNS settings remain local. Selecting any
replacement target opens the review before authentication or mutation; active replacement
also carries removal counts into the existing destructive confirmation. After authentication,
the app rechecks the target and reconciled subset and requires a fresh review if either changed.
The existing active/inactive persistence and current-active-target guards remain the writers.
The unused onboarding-only direct-replacement mode has been removed.

## Upgrades

After protected data becomes available, retire obsolete login sessions.
Preserve prior encrypted snapshots and recovery material. Release depends on
a separate migration window for users with remote-only data. Backend retirement
and deletion require separate approval.
