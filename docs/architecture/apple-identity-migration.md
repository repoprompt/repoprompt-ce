# Apple Identity Migration

RepoPrompt CE cannot treat a Developer ID and bundle-identifier replacement as an ordinary in-place
Sparkle update. The migration must preserve the legacy signing anchor long enough to prepare secure
storage, then use a notarized transition installer to cross the application identity boundary.

## Fixed identities

| Phase | Bundle identifier | Team identifier |
| --- | --- | --- |
| Legacy and preparer | `com.pvncher.repoprompt.ce` | `648A27MST5` |
| Successor | `com.repoprompt.ce` | `69N6K965SF` |

The existing Sparkle EdDSA key and the Stable and Tip feed URLs remain unchanged. Each channel may
contain multiple update items during the transition; this does not require extra feeds. The application
and installer identity labels are policy data in `Scripts/apple_identity_policy.json`; protected
workflows use `Scripts/stable_rollout.py packaging-context` and do not require duplicated GitHub
Actions identity-name variables.

## Tip rehearsal

The checked-in Tip declaration is the controlled `P → T → S` rehearsal:

- **P (preparer)** is a legacy-identity ZIP with `legacy-preparer` migration phase and no
  predecessors. It carries the successor-signed anchor needed to prove the future identity, but its
  application, profile, and notary credentials remain legacy-selected.
- **T (transition)** is a successor-identity, successor-Installer-signed and notarized `.pkg`. Its
  appcast retains P as the immediately older top-level item.
- **S (successor)** is a successor-identity ZIP/DMG. Its appcast retains both T and P as top-level
  items and supplies the normal rollback window.

All three roles use the same Tip feed and `appcast.xml`; the rollout manifest is the same
`identity-rollout.json` asset name. No sibling feed or Sparkle key is introduced. A successful `CI`
run for protected `main` automatically continues into the complete `Publish Tip` pipeline for the
exact passing commit, regardless of the checked-in rollout role. A role changes the artifact and
identity policy; it never suppresses publication or produces a successful no-publication run.

Manual dispatch is a recovery path and takes no operator-supplied release inputs. The checked-in
declaration on protected `main` supplies the rollout role and identity policy. There is no
operator-supplied commit field. GitHub's selected `main` SHA is the candidate, and setup
requires that SHA, the workflow definition, the release-tooling checkout, and freshly fetched
protected `origin/main` to be the same commit.

Automatic and manual runs use separate single-entry rolling queues without cancelling in-flight
release work, and publication remains serialized across both lanes. Before any draft mutation and
again immediately before publication, the publisher
rechecks protected `main`, validates the authenticated public Tip appcast/manifest, enforces the
monotonic `P → T → S` state machine while allowing newer same-role P and S builds with exact
retained manifest bytes (T is one-shot; see [One-time transition](#one-time-transition)), and verifies retained enclosure size/SHA-256 from immutable release assets.
For T and S, setup and publication also require the greatest Stable build to remain strictly below
P's retained Tip build, unless Stable retains exactly the same authenticated P through the shared
ladder described below; otherwise an unprepared later Stable build could satisfy T's Sparkle floor.
Draft creation, asset upload, and publication are reconciled by observation after ambiguous network
outcomes; existing bytes are never overwritten. A completed release is then audited anonymously,
asset by asset, before it is accepted as the latest Tip release.

## Tip history is not a migration ladder

The separate signed `tip-history.json` catalog is a manual-reinstall archive, not an expansion of
`appcast.xml` or its P → T → S predecessor authority. It reuses the existing Sparkle key with a
history-only signature domain and leaves appcast rendering, feed URLs and Apple migration policy
unchanged. Application catalog records bind to the exact rollout enclosure and final signed app
manifest; T/package records have no history download action because their installer is upgrade-only.

History acquisition must remain within the running official signing identity. Legacy/P → S requires
the normal Check for Updates transition path; S → legacy/P is blocked in history even though
maintainer-guided bridge recovery may be possible. The two bundle IDs have distinct defaults domains.
Same-identity history writes no channel, automatic-check, pin/hold or migration preferences and makes
no data-format compatibility or credential-migration promise. Admission/seed source audits must
establish committed-bridge activation and passive-only update behavior; archive presence is not proof.

Pipeline wiring is inactive until the separately reviewed admission/UI floors, activation tag,
29-seed provenance/barrier audit and retention contract are provided. The known source floor candidate
does not supply those remaining audits. See [the activation and recovery runbook](../releasing.md#tip-history-signing-activation-and-retention).
An activated pipeline fails closed on missing catalogs rather than restarting a chain. Retaining a
migration predecessor does not authorize arbitrary rollback or prove archive retention settings.

## Release ladder

1. Ship a legacy-signed preparer (`P`) through the existing Sparkle path.
2. Before mutating bridge records, `P` writes a `preparing` journal to a dedicated Keychain service
   using the same validated dual-identity ACL as the bridge. The journal contains a random attempt
   identifier and the exact closed account catalog, allowing the successor to discover the committed
   bridge without relying on mutable preferences.
3. `P` copies every present account in the frozen version-2 migration catalog from the current
   Developer ID Keychain service into a bridge service whose name includes that attempt identifier.
   Service and account are generic-password primary-key attributes, so an orphaned earlier attempt
   cannot collide with a later attempt. New records use create-only writes so an unproven
   pre-existing ACL cannot be retained.
4. Each new bridge item receives a classic macOS Keychain ACL derived from the running legacy-signed
   executable and an embedded executable signed for the successor identity. Before creating that ACL,
   runtime code validates both executables against their exact identifiers, Team IDs, and Developer ID
   certificate requirements.
5. `P` reads back every copied value byte-for-byte. It never deletes or rewrites source items. If an
   attempt is interrupted, the next launch resumes the same journal: the source remains authoritative,
   changed source values are recopied, and attempt-scoped bridge values whose source disappeared are
   removed.
6. Only after every source and bridge value matches does `P` create and verify a committed bridge
   manifest, commit the dual-identity Keychain journal, and select the bridge as the canonical backend.
7. Later launches authenticate the journal and bridge manifest by inspecting their decrypt ACLs and
   requiring exactly the legacy and successor designated requirements before accepting the JSON.
   Later builds validate that ACL, reconstruct a fresh access object from the same exact code
   requirements, validate the reconstructed ACL, and use it for each new bridge item. They never reuse
   the manifest's persisted `SecAccess` object. The version-2 catalog remains frozen; accounts added to
   the app later are created in the already-authoritative bridge.
8. If any read needs interaction, validation or read-back fails, or either manifest cannot be persisted,
   the old secure-storage service remains canonical and Sparkle is paused. Settings surfaces distinguish
   a locked Keychain, cancelled access, authentication failure, and generic verification failure, then
   provide the corresponding relaunch guidance.
9. After the bridge has been proven under both real signing identities, publish a notarized transition
   package (`T`) that installs the successor app. Feeds must keep `P` and `T` available long enough for
   slow-upgrading clients; use Sparkle item eligibility/version constraints instead of new feeds.
10. Publish `T` exactly once per channel, then only successor (`S`) application updates. See
    [One-time transition](#one-time-transition).

## Successor installs without a bridge

The successor resolves the authenticated journal and bridge first. With phase `disabled`, an
absent journal, and no legacy footprint visible in the classic Keychain search list, the app
uses its own `com.repoprompt.ce.developer-id.keychain.v1` service. This lets users with empty
RepoPrompt CE Keychains save credentials and permissions. Startup checks service attributes
without requesting password data. The legacy canonical service, the official V2 service, the
journal service, and any attempt-scoped bridge entries all require migration recovery. A
preparing journal or an error inspecting Keychain state also blocks standalone storage.

Standalone entries require a decrypt ACL containing only the successor Developer ID
requirement. A read, update, or deletion targets the item whose ACL was checked. If a save
finds no item, it attempts an atomic add. A concurrent insertion cannot turn that add into an
update. Deletion verifies that no matching item remains, without reading or removing a
replacement. The migration bridge continues to require both Developer ID identities.

The previous official preparer copies from the V2 service. For older canonical credentials,
review **Legacy secure storage repair** in the previous official app’s Settings and import
the intended entries before returning to the successor. When a journal or bridge entry is
visible but the journal cannot be resolved, contact support before running the preparer.
Starting another migration from V2 could leave newer bridge values behind.

This check covers the current classic Keychain search list. It cannot establish the history of
an account or inspect a disconnected Keychain. If a committed bridge and standalone successor
credentials are both visible at launch, the app pauses storage and update installation for
support-assisted recovery. It leaves both sets of credentials in place. Use the preparer-first
path for legacy upgrades and keep the Keychains containing existing RepoPrompt CE items in the
search list during migration.

## Packaging contract

`REPOPROMPT_IDENTITY_MIGRATION_PHASE` is `disabled` by default. A protected preparer build sets it to
`legacy-preparer` for both staging and validation. The protected signing step must also provide
`REPOPROMPT_IDENTITY_MIGRATION_ANCHOR`, pointing to a regular executable already signed with identifier
`com.repoprompt.ce` and Team ID `69N6K965SF`.

`Scripts/sign_staged_release.sh` validates the exact successor Developer ID requirement before copying
the anchor into `Contents/Resources/IdentityMigration/RepoPromptIdentityAnchor`, then validates the
embedded copy again. It does not re-sign the anchor with the legacy certificate. The outer legacy app
signature then seals the embedded file as a resource.

The protected release job builds a universal anchor from `Scripts/identity_migration_anchor.c` in the
trusted control-plane checkout. The minimal executable is never launched; it avoids embedding a second
copy of the main app binary while still giving Security.framework a successor-signed designated
requirement on both supported architectures.

The transition packaging evidence chain is: validate the successor-signed app, build and
Installer-sign the final PKG, submit that PKG once, print the accepted Apple submission ID, staple the
PKG, then validate its ticket, package structure, and byte-identical app payload. Package mode does
not create a temporary app notarization ZIP or separately staple the embedded app. Application mode
continues to notarize/staple the app through a temporary ZIP and separately notarize/staple its DMG.
Failed or non-accepted submissions with an Apple ID automatically emit the corresponding
`notarytool log`.

The Tip workflow performs the rehearsal under the protected `tip-release` environment. Its cheap
role-aware credential preflight runs before the secret-free build and checks the policy projection plus
the role-selected application P12/password, provisioning profile, and notarytool private key/key ID/
issuer. The transition role additionally requires the successor Installer P12/password. The preparer
role separately requires the successor application P12/password only to create and verify the embedded
successor anchor. After every P12 import, the signing job verifies that the policy-derived identity is
present and usable in the ephemeral keychain before any `codesign` or `productbuild` call.

## Rollout gates and next operator action

The checked-in declaration is the rollout authorization boundary. Review and merge P first, inspect
its automatically published signed/notarized ZIP and retained `identity-rollout.json`, then update the
declaration with P's exact manifest digest before merging T. After T is verified, update the
declaration with both exact predecessor digests before merging S. Successful protected-main CI
automatically publishes each reviewed role; no second dispatch approval is required.

### Tip transition activation (2026-11-16)

The published replacement P is `tip-1e1d9fe4bbc6`, build `43.24.43`. Its original
`identity-rollout.json` SHA-256 is
`03153738c5b09ecffa6a56841e5fc2f9113ebd54a4ed8306e48d6df171770de4`.
Stable also delivers these unchanged P bytes through
`stable-adopt-tip-1e1d9fe4bbc6-stable-delivery-v1`. The Tip declaration now pins this P,
removes the completed historical reset authority, and selects the normal schema-1 T chain.
Stable's declaration and repository-wide `version.env` remain unchanged.

This is an explicitly accepted-risk activation, **not a passed runtime migration proof**.
Run `43814742800` passed staging and Eric signing but Apple rejected notarization with HTTP 403
for a missing/expired agreement. T selects Samuel's Application, Installer, provisioning profile,
and notarization credentials; it does not require another Eric build or submission. Existing P must
remain available byte-for-byte. Phase `disabled` is the transition role's expected phase (successor identity), not
permission to discard the committed bridge or skip P.

Merging this declaration and completing qualifying protected-main CI can automatically publish T;
there is no separate dispatch approval. Require Samuel's credential preflight, PKG signing,
accepted notarization/stapling, packaged smoke, compatibility, and live-ladder gates to pass.
Current Samuel notarization access and end-to-end credential continuity remain unproven until
actually exercised. A skipped-P manual installation is not a supported shortcut: retain the P-first
Sparkle ladder, and treat blocked credential access as a recovery case rather than a successful
migration. Keep the original P and recovery assets; do not automatically advance S or Stable T.

The workflow capability for T is explicit and deterministic: after a reviewed transition declaration
reaches protected `main` and CI passes, GitHub selects and publishes that exact commit automatically.
The normal release gate is completion of the runtime proof below, including a reviewed
recovery story for a lost committed P journal and a policy that distinguishes a fresh successor
installation from a client that skipped the preparer/transition bridge. S also requires a later
declaration change containing both T's and P's exact manifest digests.

### One-time transition

`T` is the one-time identity crossing: a privileged, successor-signed `.pkg` installed by the macOS
Installer with administrator authorization. Its only Sparkle floor (`minimumUpdateVersion`) is the
retained P build, so **every** client at or above P, including clients that already run the
successor identity, is eligible for any T item. Sparkle then prefers the greatest eligible build.
Between 2026-11-18 and 2026-11-21 the Tip declaration stayed at `transition`. The progression gate
also admitted "newer same-role builds" for T. So each protected-main push published another T
(at least thirteen T packages, from `tip-d202e8add969`, build `43.24.69`, onward), and every Tip update re-ran the
authorized package install on already-migrated Macs. The app-side migration markers persisted
correctly; the defect was the release ladder re-offering the crossing.

The ladder now enforces:

- `stable_rollout.py` rejects live `T` → newer `T` on Tip and Stable. A live T may only advance to
  `S` (or be republished byte-identically under the same tag). `S` → `S` keeps rolling with the
  same retained T and P, so every later release is a successor ZIP application update.
- The schema-2 Tip `resetAuthority` (live T → replacement P) is retired. A replacement P has no
  floor, so it would offer a legacy-identity ZIP to migrated clients and start a second P → T cycle.
  A schema-2 Tip declaration now fails closed.
- `validate-live-tip-progression --declaration` requires the candidate to match the checked-in
  declaration's role, identity, migration phase and eligibility profile.
- The client is a second fence: once the running bundle identifier is the successor identity,
  `SparkleUpdateFeedDelegate.bestValidUpdate(in:for:)` and the passive appcast check never select a
  `package`/`interactive-package` item (`IdentityTransitionUpdatePolicy`).
- Both checked-in declarations are `successor`. Stable retains `v1.10.0` and the Tip-origin P.
  Tip pins the exact P and a minimum T. At feed generation, it authenticates the latest published
  Tip manifest and appcast, then uses that T or the exact T already retained by a published S.
  `S` items carry the selected T's build as their floor.

A Tip run admitted before cutover can publish a newer T using its pinned tooling. The first S
retains that T if GitHub already served it when the feed was generated. If live T moves after
generation, the final publication check rejects the stale candidate. A fresh run resolves the
new history without another source change.

Known consequences of the already-published duplicate T items:

- A Tip client still on an earlier duplicate T build (below the pinned T's build) is below the S
  floor. It takes the retained T package once more, then only S ZIPs. A Stable v1.10.0 (build
  `44`) client that switches to Tip is in the same position. Lowering S's floor globally is unsafe,
  because the floor cannot see the running identity. Those users can skip the extra package by
  installing the current official successor ZIP from the Tip release page once.
- Installer payloads are root-owned. After T, `/Applications/RepoPrompt CE.app` is `root:wheel`
  `755`, so Sparkle's `SPUSystemNeedsAuthorizationAccessForBundlePath` still requires
  administrator authorization for later ZIP updates. Those updates are fast application replacements,
  not the slow PKG. Sparkle preserves the old bundle's owner, so this persists until ownership is
  restored once, for example
  `sudo chown -R "$(id -un)":admin "/Applications/RepoPrompt CE.app"`, or the app is reinstalled
  from a downloaded ZIP. Automating that repair is a separate privileged-UX decision.

## Dormant Stable capability and archived-P handoff

Capability code alone does not activate either channel. The checked-in channel declarations
remain the activation authority. Stable schema 2 explicitly acknowledges
`runtimeMigrationProof: "unverified-accepted-risk"`; it is an accepted-risk release lane, **not** a
successful runtime-proof result. The normal proof requirements below remain outstanding. A maintainer
must review that risk again in the activation PR, including recovery and fresh-install policy.

The no-new-Eric path adopts the *unchanged* Tip preparer through Stable. It does not rebuild, resign,
renotarize, relabel the binary, or overwrite Stable v1.9.0. Stable mirrors the exact ZIP bytes in
`stable-adopt-tip-<sha>-stable-delivery-v1`. Delivery must use the Stable repository because the
shipped client's update-result channel rule infers channel from the enclosure URL. The original
metadata-only `stable-adopt-tip-<sha>` remains immutable and readable, but its Tip URL cannot be
used for repaired Stable delivery. Only that historical → deterministic mirror same-build repair
is admitted, with every origin field identical; no reverse move or arbitrary same-build rewrite.
The Stable manifest carries the original Tip manifest SHA-256, tag, build, source commit,
artifact-manifest binding, size and signature. Cross-channel guards compare the validated original
bridge identity, not the transport URL. Native Stable T/S retain this Stable-delivered P projection.
An adopted preparer cannot become a general-purpose cross-channel artifact import.
Only the oldest P may originate in Tip; Stable T/S must be native Stable releases.

`Scripts/stable_rollout.py` owns declaration admission, deterministic adoption generation/validation,
Stable progression, and the cross-channel guard. The guard admits Stable at/above Tip's P only with an
authenticated Stable manifest/appcast pair retaining **exactly the same P**. Tip must lead Stable's
role (P before T before S); higher unprepared legacy Stable builds still fail closed. Both publishers
reobserve the other feed before publication, and all three publication jobs share
`rollout-publication` concurrency. Live observations require authenticated GitHub release metadata and
size/SHA-256 agreement for each downloaded asset (historical assets without an API digest are fetched
through their authenticated API asset identity and size-checked); anonymous mutable feed XML is not
handoff authority.

Stable adoption's workflow has no signing, notarization, or Sparkle-private-key secrets. It verifies
P's original signature, stapled ticket, embedded Samuel anchor, binary metadata, and artifact-manifest
binding, then runs helper/packaged smokes without inherited secrets and older-macOS compatibility.
The publication job independently reverifies the pinned bytes and current ladder under the protected
`release` environment. A draft with different bytes is not overwritten. These checks do **not** run
the credential migration or prove its runtime success.

Retention is now cross-channel: once Stable adopts P, **never prune or edit that Tip release, the
historical Stable adoption, or the Stable delivery mirror and their assets**, even after Tip advances.
Both channels' T/S retain the same Tip-origin P and its exact manifest digest; Stable delivery also
depends on the immutable mirror URL. Keep P/T recovery assets and Eric's material for the supported rollback window.
See [the activation runbook](../releasing.md#no-new-eric-activation-runbook).

## Required proof gate

Do not exercise the bridge against a maintainer's login Keychain. The final go/no-go proof must run in
an isolated macOS CI runner or disposable VM/account with a disposable Keychain and synthetic values
for the full account catalog. It must demonstrate:

- the legacy app can create, read, and update bridge items without authorization UI;
- the successor app can read and update the same items without authorization UI;
- interrupted writes resume from the dual-identity Keychain journal without losing a newer source value;
- a lost journal starts a collision-free attempt even when orphaned bridge records remain;
- forged journal or bridge-manifest ACLs fail closed and are never propagated to new credentials;
- inaccessible records, forged or missing manifests, invalid runtime anchors, and unknown phase values
  fail closed;
- a locked Keychain pauses updates visibly and a later unlocked relaunch retries successfully;
- originals remain intact after preparation and after a failed transition;
- rollback to the preparer can still read the bridge for the supported rollback window; and
- the preparer, transition package, and successor artifacts pass signature, notarization, and
  Sparkle EdDSA verification.

Certificate files, passwords, temporary Keychains, and synthetic credential values must remain in the
isolated environment and must never be committed, logged, or copied into a developer's login Keychain.

## Rollback

Before the transition package is published, rollback is simply removal of the eligible transition
item: clients remain on the legacy app, source Keychain items remain untouched, and a successfully
prepared client can continue using the bridge. After the successor is published, keep the preparer
and its signing material available until the supported migration window closes.

## Credential deletion recovery (-25244)

Older preparer builds used executable filenames (`RepoPrompt` and
`RepoPromptIdentityAnchor`) as the descriptions of requirement-based trusted
applications. Apple's classic `SecItemDelete` password guard compares those
basenames with the caller's app name, independently of code-signing authorization.
A migrated item can therefore pass the exact signing-requirement validation yet
fail deletion with `errSecInvalidOwnerEdit` (-25244). See
[issue #1663](https://github.com/repoprompt/repoprompt-ce/issues/1663) and
[Apple's legacy deletion guard](https://github.com/apple-oss-distributions/Security/blob/main/OSX/libsecurity_keychain/lib/SecItem.cpp).

New preparer ACLs describe the app bundle for both identities; the successor's
embedded anchor remains its code-validation input. Neither designated requirement
changes. Existing items are not rewritten. An **interactive** delete that fails
with -25244 can recover by revalidating the exact held item's decrypt ACL and
calling `SecKeychainItemDelete` on that reference. Keychain authorization still
applies. The app then performs a reference-only absence check before reporting
success. It never follows a replacement item with another delete, reads a secret,
changes an ACL, or falls back to a different service/account.

Noninteractive operations do **not** use this recovery API because it cannot
suppress authentication UI per call. In particular, deletion during reconciliation
of an unfinished migration can still fail with -25244 and leave migration paused.
Renamed app bundles can also hit the name guard; authenticated interactive deletion
uses the same bounded recovery path.

If the current official CE app still cannot delete the credential:

1. Open **Keychain Access** and inspect only the affected password item's metadata.
   Match its **Account** and **Where** (service) fields. For Z.ai, the account is
   `ZAIAPI`; the GLM compatible backend shares this credential. A committed bridge
   service starts with `com.repoprompt.ce.identity-migration.keychain.v1.` followed
   by its attempt UUID. Do not reveal or export the password.
2. Delete only that credential in the active bridge, using normal macOS
   authorization. If multiple attempts exist and you cannot identify the active
   bridge, stop and contact support rather than guessing or deleting all matches.
3. Return to CE and retry the provider's Delete action to refresh provider state.
   Re-enter a replacement key only if wanted. Failure or cancellation does not
   clear the app's provider settings.

**Never** delete the bridge manifest account
`RepoPromptIdentityMigrationBridgeManifestV2`, any item in the journal service
`com.pvncher.repoprompt.ce.identity-migration.state.v2`, or unrelated credentials.
Do not reset the login Keychain, add trusted applications, or choose “allow all
applications.” Removing migration metadata can make the committed bridge
unavailable and is not a credential-deletion repair.

Fake-client tests cover the fallback gates, exact-reference targeting, ACL rejection,
cancellation, replacement races, absence confirmation, and sanitized UI errors. They
do not establish behavior under the official Developer ID identities on the
reporter's macOS version; that signed-build check remains a release-validation
boundary.
