# Repository Instructions


## Git workflow

- Work directly on the `main` branch. Do not create or use a dedicated branch or worktree unless the prompt explicitly says otherwise.
- If the prompt explicitly names another branch or worktree, follow that instruction.

## Store architecture

- The permanent runtime target is exactly two durable stores: `UserState.sqlite` is the only CloudKit-backed store, and `SharedDatabase.sqlite` is the local podcast library used by the app. The one allowed exception is `LibraryMigration-<store UUID>.sqlite` (`StoreSplitMigrationScratch`), a small local file for copy checkpoints, scratch rows and receipts. It holds no user data and must never be CloudKit-backed.
- **Library schema is frozen.** Do not add, remove or change any entity, stored property or relationship in `SharedDatabase.sqlite` (every `@Model` in `ModelContainerManager.makeLegacyContainer`, including the types they reference such as `PodcastSettings`). The models contain Codable enums and structs, so Core Data answers *any* schema change, even one empty table or one `Bool` with a default, by copying the entire database before the store opens. Measured: 0.01 s unchanged, 80–90 s for a 4.5 GB library, all of it blocking launch.
  - Put new state somewhere else: `UserDefaults` for local preferences (see `LocalSettingFlags`), `UserState.sqlite` for synced user data, or a separate small local store for bookkeeping.
  - `LibrarySchemaFreezeTests` enforces this. Never update its hashes or skip it to get a build green. A change that truly needs the library schema is a product decision for the maintainer first, with the launch cost measured on a large library.
- A `SharedDatabase.sqlite` with no `libraryOrigin` marker is an existing legacy library. Keep it local with CloudKit disabled; never attach it to CloudKit, overwrite it from cache, or copy the whole library as part of cutover.
- A library created from split-install data must be marked `built` before it appears at the `SharedDatabase.sqlite` path. Built libraries must skip the legacy UserState copy and stale-subscription tombstone pass.
- `PodcastCache.sqlite` and `LibraryRuntime.sqlite` are historical migration inputs only. Keep them intact while any live caller or resumable copy needs them; stop opening and writing them before considering a separate cleanup. Never let a missing obsolete store block a usable local library.
- Preserve queue, playlist, bookmark, playback, download, transcript and listening-history references while moving their authoritative records. Reconcile portable state by stable identity and timestamps; do not infer deletion from incomplete feeds or cache state.
- Follow `Documentation/TwoDatabasePlan.md` for the current implementation status and safe promotion rules. Older cache/runtime end-state proposals are historical and superseded.

## Engineering Philosophy — Pragmatic Solo Developer

This project is maintained by a solo developer, often as a free, open-source application with a small user base. Optimize for useful, reliable software with minimal complexity and maintenance effort. Do not apply big-company processes or engineering standards unless explicitly requested.

This section is the default decision rule for scope, testing, and implementation effort. Preserve explicit project-specific requirements, especially data safety, privacy, security, platform constraints, and documented user-visible behavior. Interpret generic checklists proportionally to the change rather than expanding every task into a major project.

### 1. Simplicity first

- Prefer the simplest implementation that solves the actual problem for realistic users.
- Follow existing architecture, patterns, and native platform APIs.
- Avoid unnecessary abstractions, protocols, layers, dependencies, configuration, and infrastructure.
- Do not build generic frameworks for one-off functionality or speculate about future use.
- Prefer small, understandable changes over large rewrites; remove obsolete code when safe.
- If a simple approach handles roughly 90–95% of realistic cases, prefer it over a much more complex approach to theoretical completeness, unless the remainder risks user data, security, or essential functionality.

### 2. Requirements and scope

- Implement the requested outcome without inventing additional requirements.
- Distinguish essential behavior from optional enhancements.
- Cover common usage and observed failures; do not chase every hypothetical edge case.
- Do not create follow-up issues or expand GitHub acceptance criteria for speculative improvements.
- Do not block a task for nice-to-have refinements, exhaustive compatibility work, or theoretical future-proofing.
- When requirements are ambiguous but low-risk, choose a reasonable default and proceed.

### 3. Proportional testing

- Testing effort must match the change's complexity and risk.
- Add focused tests for important domain logic, migrations, data integrity, and confirmed regressions where practical.
- Do not require unit tests for every function, view, or trivial code change.
- Do not introduce elaborate mocks, test harnesses, or dependencies solely for coverage.
- A successful build plus targeted checks is enough for many small changes.
- Manual validation may cover device-specific UI, hardware, and platform behavior. Clearly state what remains to be checked, but do not keep implementation issues open solely for unavailable physical-device verification.
- Never claim a build or test passed when it was not run.

### 4. Reliability without overengineering

Prioritize, in order: (1) avoiding user-data loss or corruption, (2) avoiding common crashes and freezes, (3) keeping core functionality working, and (4) recoverable, understandable failures.

- Handle likely and observed errors; avoid defensive machinery for implausible scenarios.
- Prefer graceful degradation and straightforward recovery over elaborate retry systems.
- Use non-blocking feedback for recoverable background errors; do not interrupt users unnecessarily.
- Do not silently discard data or suppress failures requiring user action.
- Security, privacy, authentication, and irreversible operations deserve extra care even in a small app.

### 5. Architecture and performance

- Refactor only what is necessary for the requested change or an evidenced problem.
- Prefer incremental improvements, existing services, and established patterns.
- Do not maintain parallel implementations without a concrete migration reason.
- Optimize reported or measured user-visible slowness; avoid speculative caches, concurrency systems, and benchmarks.
- Accept small inefficiencies when the alternative adds substantial maintenance burden.

### 6. Definition of done

A task is done when the requested behavior is implemented, the relevant build/checks have been attempted where the environment allows, important regressions have been reasonably checked, and no serious new issue is known.

The following are **not automatic release gates**: exhaustive edge-case coverage, complete unit/UI test coverage, formal benchmarks, extensive architecture documentation, future-proof abstractions, old development-schema compatibility, extra settings, or physical-device verification unavailable to the agent.

Respect any explicit, narrower project requirement that applies to the task. Do not confuse optional improvements with blockers.

### 7. Agent behavior and communication

- Favor working software and clear maintenance over theoretical perfection.
- Do the work rather than turning small requests into lengthy plans.
- Ask for clarification only when the decision materially affects functionality, user data, security, or architecture.
- Keep changes focused and summaries concise: what changed, what was verified, and any real remaining risk.
- Recommend further work only when it has clear practical value.
- Never hide limitations, invent verification results, or compromise essential user-data protection.

**Guiding principle: Good enough, reliable, understandable, and shipped is usually better than theoretically perfect but excessively complex.**

We are not apple, google or amazon. we don't need to cover all edge cases. the app is a small free podcast client. we don't need tests for everything. 

## Native glass control design requirements

- Preserve the established November episode-row appearance: short, horizontally elongated native clear-glass action buttons. Use the shared `episodeActionIconContent()` label sizing for play/pause, queue, contextual row and detail/discovery media actions; the system supplies vertical chrome. Never impose a square glass label, extra 44-point minimum inside compact icon labels, stacked padding, custom corner radii, circular clipping or forced border shapes just to make these controls look similar. Do not equate 44-point accessibility hit targets with 44×44 label content.
- Keep the playlist pair together in its own glass container; play/pause and download/trash must stay independent. In EpisodeRow and Episode Detail, use a simple native HStack with two equal flexible Spacers: leading play button at the padded content edge, playlist pair centered on the full content width, trailing action at the opposite padded edge. If the trailing action is absent, reserve the natural width of the leading button with a hidden, noninteractive placeholder. Keep the complete glass buttons at their intrinsic widths including system chrome; never put a rendered button inside a fixed-width label-sized outer frame. Retain the existing adaptive compact queue menu for narrow widths. Do not introduce a custom Layout or change the button shapes to solve positioning. The row metadata download action stays smaller and expands into inline progress with direct pause/resume/cancel; its presentation mode is independent of detail and discovery.
- Keep labelled actions labelled (Chapters, Transcript, Bookmarks, More, Subscribe/Subscribed, Search Transcripts and Podroll); use native content-sized controls and adaptive wrapping. Do not replace labels with icons or change unrelated control shapes during a targeted fix.
- Full-player transport and native toolbar/navigation controls retain their intentional system appearance; do not globally override glass/button styles. Compare the affected row, episode detail, podcast detail and discovery screens before declaring a visual regression fixed; report missing screenshot/device verification explicitly.

## Player design requirements

The following behavior is a strict product requirement for the full player on every iPhone variant, including the closed iPhone Duo. The one exception is the unfolded iPhone Duo (regular width and regular height): there the player covers the display and uses both sides of the fold, with artwork and controls on one and the Shownotes, Transcript, Chapters and Episodes pane on the other (upright: above and below). Nothing may sit on the fold. Folding the phone with the player open must keep the player open. Preserve the following when changing the player, its presentation host, responsive layouts, artwork loading, or ESADesignKit integration.

- Use ESADesignKit's `coverHero` behavior, following the sibling **Game Collector** app as the implementation reference. The episode artwork is the hero image at rest. As the user scrolls, the same hero grows in place and becomes the visual background while one continuous frosted content surface moves over it.
- Do not implement the transition by scaling a second artwork image inside the scrolling controls. Do not replace the hero with a static blurred background.
- The primary transport controls (skip back, play or pause, skip forward, and their companion actions) scroll normally until they reach the top of the player viewport. They must then remain pinned to the top while the remaining content scrolls beneath them. They must never pin to the middle of the screen or relative to the hero's reserved scroll margin. The scrolling and pinned copies must use identical horizontal insets so the scissors and bookmark keep the same distance from the skip controls during the transition. Where iPhone Duo places system bars on the vertical axis (the closed outer display, reported by `UITraitCollection.verticalBarEdge`), the pinned copy instead becomes a vertical column in that bar strip, below the camera and status items (HIG, Designing for iPhone Duo → Vertical controls), keeping the clip, skip back, play or pause, skip forward and bookmark order from top to bottom. The scrolling copy stays horizontal.
- The inline transcript card overlays the bottom of the cover artwork. It belongs to the scrolling player content and must scroll away with that content; it must not remain fixed to the viewport or the artwork background.
- The transcript visibility button belongs at the left edge of the chapter row, and playback settings belongs at its right edge. Keep sufficient horizontal clearance between these outer buttons and the previous/next chapter buttons to prevent accidental skips. In DEBUG builds, when no chapter controls are available, put the transcript/chapter generation action in the chapter slot. Place the primary transport controls above the compact row containing playback speed, AirPlay, and sleep timer. When the inline transcript card is visible, its full-transcript button belongs in the card's bottom-right corner; do not add a separate full-transcript button row.
- Do not place the pinned transport controls on a separate opaque or differently colored strip. Keep the continuous hero and frosted background treatment.
- Layout dimensions may adapt for short, wide, folded, or regular-width iPhone displays, but this interaction model and visual hierarchy must remain the same.
- Video playback may use its dedicated media presentation instead of the artwork hero. Increased Contrast may use the accessibility fallback.
- Do not refactor ZStack layouts containing a subview layered over an invisible NavigationLink with EmptyView(), as this pattern intentionally suppresses SwiftUI's default trailing disclosure chevron while keeping the row fully tappable.

Before considering a player layout change complete, verify the resting and scrolled states on a standard portrait iPhone and a closed iPhone Duo, and the two-sided layout on an unfolded and a half-open iPhone Duo, in landscape and upright. Confirm the hero transition, transcript placement, top-pinned transport controls (vertical-bar column on the closed iPhone Duo, where the system uses the vertical axis), and continuous background treatment.

## User Guide maintenance (required for user-facing feature changes)

The in-app User Guide is accessed through **Settings → Help & About → Using Up Next**. Issue [#347](https://github.com/holgerkrupp/PodcastClient/issues/347) tracks turning the current short help view into the canonical, searchable, illustrated guide; the planned content/asset source lives under `Documentation/UserGuide/`. Until that guide structure lands, capture missing topics and content changes in #347 instead of inventing unrelated documentation locations.

**Any agent changing a user-visible feature must treat accurate user help as part of the feature's definition of done.** When adding, removing, renaming, moving or changing a control, default, gesture, screen, behavior, error message, background refresh/sync behavior, App Intent, widget, or supported platform/OS:

- Inspect the relevant User Guide topics and the existing Settings help/Siri guides. Add or amend the corresponding content **in the same change** (steps, actual control labels and locations, user-visible outcomes, requirements, screenshots/illustrations, searchable terms, and cross-links); remove stale instructions. New major features require a new topic.
- Check that any “Open …” action/deep link still reaches the correct real UI, is safe if prerequisite context is unavailable, and respects platform/OS capability gates; do not assume unsupported `upnext://` routes exist.
- If the visible UI changes, refresh affected **real fixture-based screenshots** without leaking personal listening history, credentials or private feeds. Review compact-height iPhone, regular-width/iPad and macOS when the layout/workflow differs, plus accessibility/localization.
- Preserve the distinction between shipped, experimental, future and DEBUG-only capabilities. Do not state that an iOS-scheduled background refresh is guaranteed at an exact time.
- Run applicable guide registry/link/resource validation and UI/navigation/screenshot tests when available. In the PR description, identify the guide topics changed, or explicitly explain why no user-facing documentation update was needed.

Also keep the canonical [view hierarchy and action-location guide](Documentation/UpNextViewHierarchy.md) aligned when an action moves or its behavior changes. Documentation is not optional follow-up work for completed user-facing features.

## Startup and loading UX

Do not introduce a full-screen loading or spinner view that blocks the app at
startup when the primary app container is already available. Render the main
content as soon as it can be used and keep remaining initialization work
asynchronous and out of the launch-critical path. Reserve a launch error or
retry view for genuine initialization failures, not normal readiness or
background setup.

## Non-blocking error presentation and automatic recovery

**Do not interrupt the user with a modal warning for a failure that the app can
handle or retry itself.** In particular, background/automatic iCloud or
UserState sync, playback-position and listening-history persistence, durable
retry queues, downloads, feed refresh, cache maintenance and migration must
never trigger an unsolicited `.alert`, blocking sheet or startup overlay.
This includes one-time-per-launch or one-time-per-session warnings: limiting
their frequency does not make them non-blocking. Playback, navigation and
normal use must remain available whenever their local data is usable.

- Preserve the user's local data and recover automatically with bounded,
  resumable and idempotent retries. Never treat dismissal of a message, a
  successful local enqueue or an empty retry queue as proof of iCloud export.
- Surface a persistent problem only through quiet, context-specific status
  (for example the relevant screen or Settings → iCloud Sync), with clear
  actionable guidance when an actual user action is necessary. Do not show
  raw technical errors or repeatedly reappear after a transient failure.
  A non-blocking indication must not obscure controls or steal focus.
- Record privacy-safe diagnostics (error category, phase, retry count, age,
  pending-work count and recovery outcome), and clear stale warning state only
  after the missing work has been safely reconstructed or reconciled. Keep
  private feed URLs, listening-history contents and credentials out of logs.
- Modal confirmation is appropriate only for an explicit user-initiated
  decision requiring immediate input, such as destructive deletion, irreversible
  migration or permissions. An unrecoverable failure that actually prevents
  opening the app may have a dedicated recovery screen; routine background
  failures are not such a case.
- Cover failure, offline, full-storage, background/foreground transition,
  automatic recovery and relaunch scenarios in tests. Review the User Guide and
  view hierarchy when changing error presentation or recovery behavior.

## User Guide and feature documentation

### Documentation ownership and validation

- The shipped entry point is **Settings → Help & About → Using Up Next**. The current implementation and topic registry are in `Raul/Features/Help/UserGuideView.swift`; issue #347 tracks the planned canonical source and illustration structure under `Documentation/UserGuide/`. Until that structure lands, do not create a second manual or alternate content directory; record missing topics and source/asset work in #347.
- Every user-facing change requires a same-change guide review against source and the current UI: real labels and entry paths, outcomes, aliases, related topics, safe typed action destinations, and platform/OS availability. Review compact iPhone, regular-width/iPad, macOS, Dynamic Type, accessibility, localization, dark mode, and capability gates where the workflow differs. Keep DEBUG-only, experimental, planned, and unavailable behavior conditional.
- Guide screenshots/illustrations must be reproducible from preview or UI-test fixtures using anonymized sample titles, transcripts, and artwork. Never use account state, private feeds, credentials, personal history, or fabricated UI. Record source screen, platform/OS, locale, and last-verified app version; document the regeneration workflow and refresh only affected images.
- Safe “Open …” actions must use existing typed navigation and guard missing context or unsupported platforms. Never invent `upnext://` routes, trigger destructive/bulk actions from help, or duplicate the Siri & Shortcuts guide’s App Intent catalog.
- Issue #517 is the consolidated guide validation gate. Reuse the existing screenshot fixture contract and test targets to check topic IDs, related links, title/alias/body search, action destinations and availability guards, accessibility labels, packaged resources, offline/no-network behavior, and Settings → guide → topic → action → back. Playback-specific validation remains #515. Do not claim physical-device or hardware results from source inspection.
- There is currently no standalone public guide-registry test API or dedicated guide test target. Add focused automated checks only when an existing fixture/UI target can cover them without duplicating implementation; otherwise report the manual/fixture checks and limitation.
- Keep `Documentation/UpNextViewHierarchy.md` aligned whenever an action moves or its behavior changes. It is the canonical action-location and documentation-maintenance contract; it does not replace the in-app guide.

- Treat the in-app guide as part of every user-visible feature. For any addition, removal, rename, placement, gesture, option/default, platform gate, refresh/sync behavior, Siri/App Intent, widget, or error-state change, review the matching topics in `Raul/Features/Help/UserGuideView.swift` in the same change. Update the steps, examples, search aliases, related topics, availability notes, and safe actions, or record why no guide change is needed. Add a topic for each major new feature.
- Keep guide actions aligned with real app navigation and guard actions that need a selected episode, podcast, downloaded file, transcript, or supported OS. Opening help must not perform a destructive or bulk action. Never create arbitrary `upnext://` URLs for guide navigation.
- Use current app terminology and verify behavior in source and the current UI. Mark platform and OS limits plainly; do not describe DEBUG-only, experimental, or planned functionality as generally available.
- Keep examples anonymized and offline. Use screenshots only from reproducible preview/UI-test fixtures with sample titles and transcripts; never capture account state, credentials, private feed URLs, or listening history. Record the source screen, platform/OS, locale, and last-verified app version alongside each screenshot. Do not invent a screenshot of UI that is not present in the app.
- Review `Documentation/UpNextViewHierarchy.md` for hierarchy changes. The guide registry and article content are currently maintained with the SwiftUI guide module. Update the registry, searchable aliases, related-topic IDs, and guide actions together when topics change. Validate that IDs and related links resolve, search covers titles/aliases/article copy, and routes point to supported destinations; run applicable guide and screenshot checks when present.

## Xcode build artifacts

Never create DerivedData, build products, test results, or other generated
Xcode artifacts inside the repository.

Do not use paths such as:

    .derivedData
    .derivedData-*
    build
    build-*

For temporary validation builds, use a directory outside the repository,
preferably under:

    $TMPDIR/PodcastClient/

or:

    ~/Library/Caches/PodcastClient/

Temporary build directories created by an agent must be removed after the
validation run unless they are deliberately being retained for debugging.

## Public broadcaster discovery

- Resolve broadcaster catalogue entries to a validated RSS/Atom feed before
  handing them to the ordinary `PodcastFeed` and subscription flow. Keep
  provider APIs and response models behind the discovery provider.
- Treat publisher and Apple title matches as candidates, not proof. Confirm the
  publisher and complete programme identity, then validate the feed with
  `PodcastFeedResolver`; never substitute a partial or stale feed on title
  similarity alone.
- For ARD Sounds, keep official ARD metadata and publisher-advertised feeds
  ahead of Apple lookups. Only after those sources fail may a verified
  `urn:ard:show:…` be sent to `https://ardsounds.tisba.de/show/{urn}` as a
  silent ordinary-RSS fallback. Parse and validate that response through
  `PodcastFeedResolver`, cache successful resolution briefly, and never make
  this request while browsing. Treat the hosted generator as an external
  dependency and keep its URL and user/library data out of diagnostics.
- Keep discovery network work off catalogue browsing paths. Bound resolution
  requests, propagate cancellation, cache successful results for a limited
  time, and keep diagnostics free of private feed URLs and user identifiers.
- A non-RSS source needs a separate architecture review of podcast/episode
  identity, split SwiftData stores, authoritative CloudKit synchronization,
  restoration, history/bookmarks, playlists, queue, downloads, refresh, and
  OPML before any persisted source change. Never store a fabricated RSS URL.

## User Guide maintenance

- Treat accurate user help as part of every user-visible feature change. Check
  the relevant guide topics, Settings help, and Siri guide in the same change;
  update steps, control labels/locations, outcomes, requirements, aliases,
  cross-links, actions, availability, and fixture-based screenshots where they
  exist. Keep `Documentation/UpNextViewHierarchy.md` aligned when actions move.
- Until the canonical searchable guide under `Documentation/UserGuide/` and its
  app module land, do not create an alternate guide location. Record missing
  topics and content changes in GitHub issue #347, and explain the guide gap in
  the feature PR.
- Guide routes must target real UI and safely handle missing context or
  unsupported platforms. Opening help must never trigger destructive or bulk
  actions. Keep examples offline and anonymized; do not invent screenshots or
  describe experimental or DEBUG-only behavior as generally available.

## App skills for Siri AI

- Adopt Apple's [app skills guidance](https://developer.apple.com/documentation/appintents/orchestrating-complex-actions-with-app-skills) for meaningful multi-step app workflows. Provide the necessary App Intents and app entities, then add app skills that explain how to combine those intents, relevant domain knowledge, and what to avoid.
- Follow Apple's current skills-bundle format and Xcode target integration. Verify SDK and OS availability and preserve the app's existing supported platforms; the Siri AI Developer Preview and its APIs may change.
- Treat skills as guidance, not deterministic enforcement. Keep validation, privacy, permissions, and confirmation of consequential actions in the app and its intents.

## Human interface guidelines

- Follow the cross-platform checklist in [hig.md](hig.md) when designing, changing, or reviewing the app’s interface; verify the guidance against the current Apple HIG and supported targets.

## Agentic integration

- Follow [agentic.md](agentic.md) when designing, implementing, or reviewing App Intents, Siri, Shortcuts, Spotlight, and related agentic integrations; verify platform and SDK availability.

## Documentation authority and navigation

- Start with the [documentation index](docs/README.md) and read only the guidance relevant to the task. For interface work use [hig.md](hig.md); for App Intents and related system integrations use [agentic.md](agentic.md). Neither file establishes that an optional platform or feature is supported.
- Treat source code, tests, and actual targets/build settings as evidence of current behavior and configuration. The README describes intended product and platform scope; investigate and explicitly report discrepancies rather than assuming either is current.
- Follow applicable agent instructions and the user's current request for mandatory rules and scope. A current issue describes requested or proposed work, not proof it is implemented. Resolve conflicting requirements explicitly; do not silently override safety or project constraints.
- Platform and integration guides apply only where relevant and supported. Decision records, audits, spikes, and dated notes may describe historical or proposed states; check their status, date, source evidence, and any successor before relying on them. Never claim a capability or device validation based on documentation alone.
- Keep each topic's reusable guidance in its owning file; link to it rather than copying checklists. Record material documentation conflicts, verification performed, and remaining limitations.

# Project Rules: Swift 6 & Modern SwiftUI (iOS 26 / iOS 27)

## Target Environment
- **Deployment Target:** iOS 26.0+ and iOS 27.0+ ONLY. (Yes, iOS 26 and iOS 27 exist.)
- **No Legacy Support:** Do NOT add `#available` checks or fallbacks for iOS 18 or earlier. Do NOT use `UIDesignRequiresCompatibility` in `Info.plist`.
- **Language & Toolchain:** Swift 6 mode (Swift 6.2–6.4) with strict concurrency checking enabled.
- **UI Framework:** SwiftUI-first. Avoid UIKit unless explicitly requested. Do not introduce third-party dependencies without asking first.

---

## Swift 6 & Strict Concurrency
- **Concurrency First:** Always use `async/await`, structured concurrency (`TaskGroup`, `.task {}`), and `AsyncSequence`. Never use `DispatchQueue.main.async`, GCD, or completion-handler closures when an `async` API exists. Avoid Combine for new code.
- **Actor Isolation:**
  - Mark all UI-facing models and `@Observable` classes with `@MainActor` (unless the project uses MainActor default actor isolation).
  - Use `actor` for services holding shared mutable state (networking, caches, persistence) instead of manual locks or queues.
- **Sendable Compliance:**
  - Make data models value types (`struct`, `enum`) conforming to `Sendable`.
  - Never use `@unchecked Sendable` or `nonisolated(unsafe)` unless strictly necessary—and always add a comment explaining why it is thread-safe.
- **Modern Language & Foundation:**
  - Use `Task.sleep(for:)` instead of `Task.sleep(nanoseconds:)`.
  - Use `await` inside `defer` blocks for async cleanup when targeting Swift 6.4 / iOS 27.
  - Prefer Swift-native string/Foundation APIs: `replacing(_:with:)` over `replacingOccurrences(of:with:)`, `URL.documentsDirectory` and `appending(path:)` over legacy `FileManager` path APIs.
  - If calling C `stat()`, qualify as `Darwin.stat()` to avoid conflicts with Swift 6.4 `FilePath`/`FileDescriptor` methods.

---

## State Management & Architecture
- **Observation Framework:** Always use `@Observable` classes for shared/reference state.
  - Use `@State` to own an `@Observable` instance in a view.
  - Use `@Bindable` for bindings and `@Environment` for dependency injection.
  - **NEVER** use `ObservableObject`, `@Published`, `@StateObject`, `@ObservedObject`, or `@EnvironmentObject`.
- **View Decomposition:** Extract subviews into separate `View` structs rather than computed properties. Never use `AnyView`.
- **Lifecycle:** Use SwiftUI `.task {}` and `.task(id:)` for view-scoped async work so tasks cancel automatically on disappear.

---

## Liquid Glass Design System (iOS 26+)
- **Layering Rule:** Apply Liquid Glass ONLY to floating navigation and control layers (toolbars, floating buttons, overlays). **NEVER** apply `.glassEffect()` to main content (list rows, cards, tables, or media).
- **Modifier Order:** Apply layout and visual modifiers (`.padding()`, `.frame()`) BEFORE `.glassEffect()`.
- **Variants:**
  - Default to `.glassEffect(.regular)` for controls with text or icons.
  - Use `.glassEffect(.clear)` only for small floating controls over rich media (photos, video, maps) with high-contrast foregrounds.
  - Use `.glassEffect(isEnabled ? .regular : .identity)` for conditional toggling.
  - Chain `.interactive()` on custom glass controls that respond to touch.
- **Grouping & Morphing:**
  - Wrap multiple adjacent glass controls in a `GlassEffectContainer(spacing:)` so they render together and blend cleanly. Never layer glass directly on top of other glass.
  - For morphing transitions, pair `GlassEffectContainer` with `@Namespace`, `.glassEffectID(_:in:)`, and `withAnimation`.
- **Buttons:** Use `.buttonStyle(.glass)` for secondary actions and `.buttonStyle(.glassProminent)` for primary actions. Let standard bars and sheets use their automatic system glass styling.

---

## Modern SwiftUI APIs (No Deprecated Patterns)
- **Navigation & Tabs:**
  - Always use `NavigationStack` / `NavigationSplitView` with `.navigationDestination(for:)`. Never use `NavigationView`.
  - Always use the `Tab` API inside `TabView`. Never use `.tabItem()`.
- **Styling & Layout:**
  - Use `.foregroundStyle()` instead of `.foregroundColor()`.
  - Use `.clipShape(.rect(cornerRadius:))` instead of `.cornerRadius()`.
  - Use `.bold()` instead of `.fontWeight(.bold)`.
  - Use `.scrollIndicators(.hidden)` instead of `ScrollView(showsIndicators: false)`.
  - Use `ScrollPosition` and `.defaultScrollAnchor()` instead of `ScrollViewReader`.
  - Prefer `.containerRelativeFrame()` or `.visualEffect()` over `GeometryReader`. Never use `UIScreen.main.bounds`.
  - Use `ImageRenderer` instead of `UIGraphicsImageRenderer`.
- **Interaction & Modifiers:**
  - Use the 0-parameter or 2-parameter `.onChange(of:)` variant. Never use the deprecated 1-parameter variant.
  - Use `Button` (with accessible labels like `Button("Add", systemImage: "plus")`) instead of `.onTapGesture()`, unless tap location or tap count is required.
  - Iterate enumerated sequences directly: `ForEach(items.enumerated(), id: \.element.id)` (do not wrap in `Array(...)`).
- **iOS 27-Specific Enhancements (when targeting iOS 27+):**
  - Use `.visibilityPriority(_:)`, `ToolbarOverflowMenu`, and `.topBarPinnedTrailing` to manage crowded toolbars.
  - Use the new reorderable container APIs and `.swipeActionsContainer` for drag-to-reorder and swipe actions in `LazyVGrid` and `ScrollView` (not just `List`).
  - Use `WritableDocument` / `ReadableDocument` for document-based apps.

---

## SwiftData & CloudKit (iOS 26 / iOS 27)
- **CloudKit Schema Rules (Mandatory):**
  - **NEVER** use `@Attribute(.unique)` on synced `@Model` classes—CloudKit does not support unique constraints.
  - Every non-optional property **MUST** have a default value (or be declared optional).
  - Every `@Relationship` **MUST** be optional (e.g., `var items: [Item]? = []`) and define an explicit inverse. Avoid `.deny` delete rules.
  - Keep CloudKit schema changes strictly additive; never rename or delete existing synced properties in production.
- **Modern Modeling (iOS 26+):**
  - Use **SwiftData model inheritance** (iOS 26+) to share common properties and methods across related `@Model` subclasses instead of duplicating fields.
  - Define `VersionedSchema` and `SchemaMigrationPlan` for local schema evolution.
- **Concurrency & Performance (Swift 6):**
  - **NEVER** pass `@Model` instances across actor boundaries. Pass `PersistentIdentifier` instead and re-fetch inside the target context.
  - Run background imports, batch updates, and heavy queries inside a `@ModelActor` rather than blocking `@MainActor`.
  - Filter and sort at the database level using `#Predicate` and `FetchDescriptor` (with `fetchLimit` and `propertiesToFetch`)—never fetch all records into memory to filter in Swift.
  - Avoid saving inside tight loops; batch mutations and call `modelContext.save()` once per logical unit of work.

---

## App Intents, Siri & Spotlight (iOS 26 / iOS 27)
- **Task-First Design:** Model concrete user actions (e.g., *"Log workout"*, *"Create task"*) rather than thin deep-link wrappers. Use **one `AppIntent` per action** and handle variations via `@Parameter` rather than creating duplicate intents.
- **Lightweight Entities:** Expose user-facing data as lightweight `AppEntity` structs—**never** conform raw SwiftData `@Model` classes directly to `AppEntity`. Pair every entity with an `EntityQuery` (or `EntityStringQuery`) so Siri and Spotlight can resolve items by ID or search.
- **Schemas & Spotlight Indexing:**
  - Adopt Apple's **App Intents Assistant Schemas** whenever your app's domain matches a system schema.
  - Index key entities for **Spotlight's semantic index** so Siri and system search can find and act on user content without launching the app.
- **On-Screen Context (iOS 27+):** Use the **View Annotations API** on key SwiftUI views so Siri can understand and act on what is currently on screen.
- **Extension-Ready Architecture:** Keep intent business logic and SwiftData access decoupled from UI code (in a shared Swift package) so background intents execute cleanly without launching the app. Inject shared dependencies using `@Dependency`.
- **Correct Surface:** Use `AppIntent` for system/cross-app surfaces (Siri, Shortcuts, Spotlight, Apple Intelligence). Use the **Foundation Models `Tool` protocol** only for in-app LLM tool calling.
- **Testing (iOS 27+):** Validate intent execution and system pathways using the **App Intents Testing framework** in unit tests rather than relying on UI automation.
---

## Platform development documentation

Before changing user-facing behavior, a platform target, or an integration, use the [platform development guide](Docs/platform-development.md). Keep checked-in target settings and more specific product guidance authoritative. Update the linked validation or integration document when the change affects it.
