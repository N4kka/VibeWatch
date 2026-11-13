# Notification inbox implementation plan

Status: design accepted in 28 decisions on 2026-11-13; implementation handoff
explicitly authorized by the user. Implementation owner: `notification-system`.
After implementation, the coordinating agent performs Ponytail review. Final
push is gated on manual testing and user approval. Production deployment is
not authorized by this document.

## Read first

- `AGENTS.md`
- `docs/notification-inbox-design.md`: decisions, visual contract, data model and
  regression matrix.
- `docs/adr/0001-separate-notification-inbox.md`
- `docs/adr/0002-account-inbox-preferences.md`
- `GLOSSARY.md`, `NOTIFICATIONS.md`, `ANALYTICS.md`

The design, glossary and ADRs intentionally remain gitignored local documents.
Include them explicitly when handing off outside this checkout. Do not force-add
them. This plan is the tracked implementation entry point.

## Accepted scope

Build a free, account-scoped inbox for all nine existing notification types.
Place a bell at the top left of ProfileView, opposite Edit. Show unread count
on the bell (hidden at zero, 99+ maximum display) and an orange dot on profile
entry avatars in all tabs. Anonymous users get a sign-in invitation.

- Inbox access does not depend on push permission or push caps.
- Title/social switches affect push delivery; reminder switches also control
  future inbox reminder generation. Import completion always appears.
- Likes form one group per post/account-local day, counting distinct active
  members. New distinct likes resurface read groups; dismissed groups remain
  hidden for that bucket. Unlike/re-like does not produce duplicate attention.
- Every eligible comment has a card and an exact comment target. Follows retain
  existing repeated-follow protection.
- Individual taps acknowledge the observed version. Entering/scrolling does
  not mark read. Online mark-all covers a fixed server snapshot, including
  unloaded rows; offline it acknowledges only synchronized items/versions.
  Later events remain unread.
- Swipe deletes only from the inbox, with native accessible actions and the
  existing ToastCenter confirmation; no Undo.
- History lasts 90 days, including unread items. Account activation is the
  first compatible app launch, not first inbox opening. Earlier recoverable
  history starts read.
- Persist generic cached content and read/dismiss operations offline. Social
  identity/previews are hydrated online and never persisted by the inbox.
- Inbox settings are authoritative per account; legacy delivery preference
  writes cannot overwrite them.
- Follower -> stable public profile; title/continue-watching -> media detail;
  streak -> gamification progress; import -> import result when identifiable.
  These destinations preserve inbox return where applicable.
- Like/comment -> dismiss own profile, select Social, present the existing post
  detail, opening and locating the comment when applicable. Closing returns to
  Social. Wiring the detail's currently inert like button is included.
- Digest push -> inbox without bulk read. Single push -> corresponding target
  and represented version only. Preserve older-client/web payload behavior.
- Avatar/bell count is unread; the iOS app-icon badge still resets on app open.
- All 20 languages, accessible text sizes, VoiceOver and reduced motion.

Visual contract: existing dark/orange theme and system font; 20 pt rounded
cards; 16 pt page margins; 44 pt avatars; actor/event badge on social cards,
optional right poster; one left poster for title updates; two-line comment
preview. Unread border/dot, Today / Last 7 days / Earlier sections, hidden empty
sections, mark-all hidden at zero. Large text removes secondary artwork and
moves mark-all below the heading. Use existing back control and ToastCenter.

## Architecture and invariants

Keep `notifications` as delivery queue. Add `notification_inbox`,
`notification_inbox_like_members` and `notification_inbox_accounts`.
Dedicated authenticated RPCs handle inbox access/mutations; do not splice inbox
operations into `apply_mutations`.

Publish per-account revisions while holding that account state's row lock.
Read acknowledgements reference observed attention revisions; online mark-all
uses a commit-safe account watermark. A naked sequence or device timestamp is
not sufficient. Offline mark-all stores known IDs/versions and replays bounded
acknowledgement batches, never a generic mark-all command on reconnect.

Separate attention revisions from presentation/state changes. Unlike, read and
dismiss updates must synchronize without becoming new unread events. Preserve
zero-member groups and dismissed group membership until expiry. New-day re-likes
do not reactivate earlier-day membership.

Expiry is fixed at creation plus 90 days, not extended by group activity. Carry
state changes to devices; do not assume an upsert-only sync notices remote
disappearance. Handle cursors older than retention with bounded resync.

No direct client writes to event contents, actor IDs, delivery status or group
membership. Validate ownership and batch sizes in RPCs, preserve privacy and
moderation gates, and use stable identities rather than display-name guessing.
Keep current unavailable/error distinctions in target screens.

## Ordered work packages

### 0. Preflight

1. Read the design and preserve all 28 decisions. Do not simplify them to UTC
   grouping, historical like totals, read-on-screen-entry or online-only actions.
2. Start `feature/notification-inbox` from an up-to-date `main`.
   Read this plan from `chore/notification-inbox-design` as needed.
3. Preserve the pre-existing modification to
   `VibeWatchApp.xcodeproj/xcshareddata/xcschemes/VibeWatchApp.xcscheme`.
   Do not stage it, revert it or include it in unrelated commits.
4. Compare live tables, grants, social triggers, cron cleanup and deployed
   notification functions with local source. Read only. CLI access and matching
   migration IDs were verified; definition equality was not. Inspect downloads
   in session scratch, not by overwriting repo files.
5. Validate existing consumers before restricting legacy queue grants. Web
   client/UI modifications are outside scope.

### 1. Backend projection and RPCs

Files: new migration(s) in `supabase/supabase/migrations/`; new
`supabase/tests/notification_inbox_test.sql`; existing social/feed tests and
`supabase/tests/run.sh`.

- Add tables, owner checks, account/source/group/member uniqueness and indexes
  for user/revision sync, attention ordering, active membership and expiry.
- Add atomic activation and idempotent historical backfill. Preserve original
  creation/expiry; no replayed pushes or invented legacy actor IDs.
- Publish each eligible comment before the delivery dedup gate. Update active
  like memberships on insert/unlike/re-like; serialize account changes.
- Preserve social delivery cadence with atomic deduplication. Link queue rows
  to item IDs and represented revisions without rearming old delivery rows.
- Project non-social queue inserts through one shared path. Filter reminder
  projection using authoritative inbox preferences.
- Add bounded activation/sync/hydration/acknowledge/dismiss/mark-all/settings
  RPCs, stable UUID profile lookup and bounded comment-anchor retrieval.
- Enforce current content visibility gates, including blocked/deleted actors,
  reported/hidden posts, removed comments and unavailable parents.
- Add inbox retention to cleanup; enforce expiry at query time too.

Gate: SQL harness passes, including owner isolation, concurrent publication/
mark-all cases and existing delivery-dedup assertions.

### 2. Producers and compatible push payloads

Files: `supabase/functions/process-notifications/{index,logic,logic_test}.ts`,
`supabase/functions/streak-reminder/index.ts`,
`supabase/functions/import-driver/index.ts`, shared notification types/copy only
where needed.

- Emit additive versioned item/inbox destinations, preserving legacy fields.
  Digests must not use the first queue row as the new inbox target.
- Add import job identity. Streak generation accepts existing delivery
  eligibility or enabled inbox reminder, preserving explicit opt-in.
- Preserve caps, quiet hours, cooldowns and email behavior.
- Inbox-only reminders must not accidentally send a push or email. Use a
  dedicated inbox projection call if the existing queue/consumer gates cannot
  represent inbox-only generation safely; inspect every email reader.

Gate: relevant Deno and SQL regressions pass. Existing dispatcher claim/retry
windows are reported separately, not rewritten as part of this feature.

### 3. iOS state, persistence and preferences

New focused files: `Core/Models/NotificationInboxModels.swift`,
`Core/Repositories/NotificationInboxRepository.swift`,
`Core/Services/NotificationInboxStore.swift`. Use existing injection patterns
where tests need a replaceable repository; no additional dependency/container.

Existing integration points: `Core/Database/SQLiteService.swift` and its
appropriate versioned migration owner; `Core/Services/LocalDataResetService.swift`;
`NotificationService.swift`, `NotificationPreferencesStore.swift`,
`LocalizationManager.swift`; `App/VibeWatchApp.swift`, `App/AppDelegate.swift`.

- Implement bounded metadata sync, online batch hydration and durable pending
  actions; guard asynchronous responses with account-generation identity.
- Persist metadata and pending changes atomically. Overlay pending actions on
  refresh, retry idempotently and surface permanent rejection. Show dismissal
  success only after its local transaction commits; restore state on local
  persistence failure.
- Reuse title-image caching. Social identity/text/images must not enter disk
  caches indirectly through shared components.
- Activate once per account. Coalesce lifecycle/push/manual triggers; refresh
  every 60 seconds only while the inbox is visible, online and active.
- Read inbox settings from the server, patch explicit changes only and preserve
  pending edits. Keep reminder controls visible without push permission.
- Reset all new state and pending work at logout. Existing release-alert
  repository types only manage subscriptions; do not turn them into a monolith.

Gate: tests cover revisions, offline durability, snapshot reads, expiry,
cross-account wipe and pending preference changes.

### 4. Navigation

Files: `Core/Utilities/AppNavigationManager.swift`, `App/MainTabView.swift`,
`Features/Profile/Views/ProfileView.swift`, `PublicProfileView.swift` and its
ViewModel; `Features/Social/Views/ActivityCardDetailView.swift`,
`ActivityCommentsSheet.swift`; relevant Supabase social methods.

- Coordinate dismissal/presentation without fixed sleeps. Exercise entry from
  all four tabs and the additional DiscoveryView caller.
- Reuse post detail, connect its like action and add targeted comment context.
  Do not scan all preceding comment pages.
- Preserve inbox return for media/follower/progress/import routes. A direct
  push has an appropriate root return, not a fabricated prior inbox.
- Handle cold start/auth readiness, expired/dismissed items, malformed legacy
  payloads and unavailable targets. A target error does not undo a deliberate
  acknowledgement.

Gate: routing tests for singles/digests, all nine types, stale revisions,
renamed profiles, late-page comments and unavailable/offline targets.

### 5. UI, localization and analytics

New: `Features/Profile/Views/NotificationInboxView.swift`,
`NotificationInboxRow.swift`, and
`Features/Profile/ViewModels/NotificationInboxViewModel.swift` as needed.

Existing: `ProfileView.swift`, `NotificationPreferencesView.swift`,
`Shared/Components/AppHeaderView.swift` and its Discover/Tracking/Social/Lists
callers; `Core/Services/Analytics/AnalyticsEvent.swift` and facade;
`Resources/Localization/*.lproj/Localizable.strings` and plural resources.

- Implement the visual contract with a native swipe-capable List, including
  loading, empty, offline, retry, stale-cache and unknown-count states.
- Render structured parameters in the app locale, not queue fallback English.
- Add typed inbox-open, item-open, mark-all, dismissal and navigation-result
  events. Preserve the existing push-open event and distinguish item source.
  No social text, display names or personal target IDs.
- Keep `install_id`, `schema_version = 3` and consent. Do not add inbox events to
  replay triggers; verify existing text masking covers previews.

Gate: localization/parity tests, accessibility checks and simulator acceptance
against the supplied visual references.

### 6. Verification, review and commit

From `VibeWatch/`:

```sh
supabase/tests/run.sh
```

From each changed Edge Function directory with tests:

```sh
deno test --allow-env
```

```sh
xcodebuild test -project VibeWatchApp.xcodeproj -scheme VibeWatchApp \
  -destination 'platform=iOS Simulator,name=iPhone 18 Pro' \
  -derivedDataPath build/agents/DerivedData \
  -clonedSourcePackagesDirPath build/agents/SourcePackages
```

Register new XCTest files in `project.pbxproj` and confirm the expected tests
actually ran. Run SwiftLint on changed Swift files, separating new from existing
violations. Use installed simulators only.

Review the full diff and the design's regression matrix. Remove task scratch and
`build/agents/` when done. Commit explicit implementation paths in logical units.
No merge/push/deploy without instruction. Report exact outcomes, created/deleted
artifacts, remaining device-only checks and unresolved risks.

### 7. Separately authorized rollout

Verify additive schema/backfill before deploying compatible producers/dispatcher,
then release iOS only after the read contract is validated. Verify deployed
source by downloading to scratch and comparing.

Rollback must retain inbox history and activation state; do not drop tables to
revert a client. Production migration/deploy, real push tests and App Store
submission need explicit authorization. Never invoke a producer as a read-only
verification.

## Current verification and handoff status

VERIFIED: local inspection; Supabase function metadata accessible; local/remote
migration IDs match through `20261113120000`.

Implementation status (2026-11-13, branch `feature/notification-inbox`): work
packages 1–6 are implemented locally. Nothing is deployed; no production data
was written.

- Preflight (read only): a schema-only dump of the live `public` schema matched
  local source for every function the inbox touches (social notify triggers,
  `notifications_retention_sweep`, `get_public_profile`, `activity_interaction_gate`,
  comment/like RPCs, `get_activity_feed`), the `notifications` and
  `user_notification_preferences` tables, their triggers, policies and grants.
  Unrelated drift exists (`apply_mutations` and others) and was not touched.
  Deployed Edge Function source was not downloaded or compared.
- Backend: migration `20261113150000_notification_inbox.sql`, harness test
  `supabase/tests/notification_inbox_test.sql` plus a two-session concurrency
  check in `run.sh`. Dispatcher, streak and import producers carry additive
  inbox fields; legacy payload fields are unchanged.
- Legacy queue grants: no iOS or web caller reads or writes `notifications`
  directly. The broad client UPDATE/DELETE grants were left unchanged because
  older App Store builds cannot be audited; tightening them is a follow-up.
- iOS: SQLite migrations 18–19, store, RPC repository, inbox UI, bell and avatar
  dot, preferences, navigation, targeted comments, post-detail like action,
  analytics and 20 languages.

Coordinator review corrections — VERIFIED in local source:
- Format untrusted names in one pass without revisiting inserted tokens.
- Commit acknowledged reads/dismissals and pending-operation removal together;
  preserve them when an older sync page arrives.
- Invalidate in-flight social presentation on lifecycle changes and refresh;
  reload visible cards when presentation, connectivity or foreground state changes.
- Keep comment pagination separate from the target anchor and pending comments.
- Use the observed server revision/count for unloaded inbox items, with a local
  pending-operation/expiry adjustment. SQLite migration 19 stores the count time.
- Add regression coverage for these paths, transaction rollback and migration
  from version 18.

VERIFIED: the 32 inbox/navigation/comment-pagination tests pass on the installed
iPhone 18 Pro simulator (iOS 27.2). Eleven are new regression tests. The complete
suite ran 793 tests: 792 passed; the remaining test crashed in the existing
shared-database migration path (`DatabaseMigrationTests.testMigration3AddsUpdatedAtToClipComments`,
`illegal multi-threaded access to database connection`). The migration-version
expectation was updated from 18 to 19 and now passes. The shared-database
migration class passed all 3 tests when run in isolation; the concurrent SQLite
crash remains a separate unresolved issue, not a green full-suite result.

VERIFIED: changed-file SwiftLint reports 3 existing errors and 74 warnings
(baseline: the same 3 errors and 72 warnings); `git diff --check` passes.
Backend SQL/Deno tests were not repeated for these client-only corrections.
Manual UI/VoiceOver and real push validation remain pending; no push or deployment
is authorized by these checks.

UNKNOWN: real-device delivery, deployed-source equality and the production
behaviour of the backfill. Rollout (section 7) still needs explicit approval.

The named `notification-system` is a live Herdr agent, not an OpenCode subagent
profile. Verified idle in pane `w0:p4`, tab `w0:t4` ("Notification system
implementation"), in this checkout. Delegate with the named Herdr agent surface;
retain its current model/settings. The coordinator waits for completion,
performs Ponytail review, then awaits manual-test approval before final push.

Second Brain needs a design-status update. Propose a source-cited diff for
`04-Projects/VibeWatch/VibeWatch.md`, preserving YAML/wikilinks, and wait for
separate approval before editing the vault. The proposed diff is included in
`docs/notification-inbox-design.md`; it has not been applied.
