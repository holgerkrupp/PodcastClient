import SwiftUI

private enum UserGuideCategory: String, CaseIterable, Identifiable {
    case start = "Getting started"
    case discover = "Discover podcasts"
    case playback = "Playback"
    case library = "Queue & playlists"
    case chapters = "Chapters & transcripts"
    case refresh = "Refresh & downloads"
    case sharing = "Bookmarks & sharing"
    case settings = "Settings & integrations"
    case help = "Troubleshooting"

    var id: String { rawValue }
    var symbol: String {
        switch self {
        case .start: "sparkles"
        case .discover: "magnifyingglass"
        case .playback: "play.circle"
        case .library: "list.bullet.rectangle"
        case .chapters: "captions.bubble"
        case .refresh: "arrow.clockwise"
        case .sharing: "bookmark"
        case .settings: "slider.horizontal.3"
        case .help: "questionmark.circle"
        }
    }
}

private enum UserGuideAction: Hashable {
    case section(AppSection, title: String)
    case siri
    case player
}

private struct UserGuideTopic: Identifiable, Hashable {
    let id: String
    let title: String
    let category: UserGuideCategory
    let aliases: [String]
    let summary: String
    let steps: [String]
    let example: String
    let options: String
    let action: UserGuideAction?
    let related: [String]

    var searchableText: String {
        ([title, summary, example, options] + aliases + steps).joined(separator: " ")
    }
}

private enum UserGuideRegistry {
    /// Topics for platforms that have not shipped yet. Empty this to show them.
    private static let hiddenTopicIDs: Set<String> = ["apple-tv", "vision-pro"]

    /// iPod Sync exists only in the Mac app.
    private static var unavailableTopicIDs: Set<String> {
        #if os(macOS)
        hiddenTopicIDs
        #else
        hiddenTopicIDs.union(["ipod-sync"])
        #endif
    }

    static let topics = allTopics.filter { unavailableTopicIDs.contains($0.id) == false }

    private static let allTopics: [UserGuideTopic] = [
        .init(id: "first-listen", title: "From a new show to listening", category: .start,
              aliases: ["first podcast", "subscribe", "new episode", "workflow"],
              summary: "Up Next keeps newly found episodes, your listening queue, and your subscribed shows in separate places.",
              steps: ["Open Search and search for a show, or paste its website or RSS feed address.", "Select Subscribe to the show. New episodes appear in Inbox when they are found.", "Add an episode from Inbox to Up Next or a playlist, then select it to play."],
              example: "Inbox is a place to review new episodes. Up Next is the ordered list the player uses for what plays next.",
              options: "The tabs or sidebar depend on the available window width. On compact layouts, Search is the magnifying-glass tab.", action: .section(.search, title: "Open Search"), related: ["queue-inbox", "subscribe"]),
        .init(id: "queue-inbox", title: "Inbox, Up Next, and Library", category: .start,
              aliases: ["queue", "inbox", "library", "played", "archived", "hide played", "hide archived", "dismiss", "group by podcast", "group by day", "group by week", "select episodes", "batch actions", "cleanup", "quick filters", "in progress", "downloaded", "short episodes", "up next preview", "tabs", "clear inbox", "restoring", "new device", "episode not loaded", "remove all", "save for later", "saved episodes", "favorite", "favorites", "episode cover", "artwork"],
              summary: "Inbox is for triaging new episodes; Up Next is a play order; Library is your subscribed collection.",
              steps: ["Review new episodes in Inbox. Open the Inbox Options menu (…) and choose Group By to group the list by Podcast, Day, or Week; each section shows its episode count and remaining time. The Inbox picker switches between Inbox and Sideloading. Sideloading watches the Up Next folder in iCloud Drive (the one Up Next creates when Sideloading is on in Settings; a folder you create yourself with the same name isn’t watched). Put MP3, M4A and similar audio files there; files still downloading from iCloud appear once available. The view only says No audio files found after a scan succeeds. For files anywhere else, use Import from Files in the Sideloading toolbar.", "Tap Select, choose episodes or Select All, then open Actions to Play Next, Play Last, add to the selected playlist, Save for Later, Mark Played, or Dismiss from Inbox. Done leaves selection without changes. Save for Later keeps the item in Inbox and also makes it available in Library; queueing moves it to the selected playlist; Play Next and Play Last place episodes in that playlist without interrupting playback; dismissing only removes Inbox membership; Mark Played records listening history.", "For one episode, swipe left to Dismiss, swipe right to Save for Later or Favorite, or open its context menu for Play Next, Play Last, playlist, and triage actions. Undo is available for the most recent save, favorite, dismiss, or cleanup change.", "Open Inbox Options → Inbox Cleanup to preview an optional rule. Cleanup is off by default and can dismiss only unprotected pending Inbox episodes."],
              example: "Dismissing an episode clears it from Inbox without marking it played. Marking played records that you finished or no longer need it. When you open an episode, its cached cover can appear full width and sharpen as the larger image loads. On iPad, Mac and other wide screens the cover sits beside the title and playback actions instead, both for episodes and for podcasts. On a new device, Inbox and Up Next say they are restoring until your data has arrived, and Up Next shows entries that are still loading as rows you cannot play yet.",
              options: "Saved for Later and Favorite are independent UserState choices keyed to stable episode identity. Clearing Inbox does not clear either choice. Favorites can coexist with Saved, downloads, bookmarks, archive, played state, and playlist membership. Use a Smart Playlist based on Saved for Later or Favorite when you want a customizable listening view. In a podcast's episode list, Hide Played & Archived removes explicitly played, completed, and archived episodes from that view; it does not delete history or local media. Safe cleanup never touches saved, favorite, queued, downloaded, started, or played episodes. Use Clear Inbox in the Inbox Options menu and confirm to remove all current Inbox episodes at once; they remain in Library and playlists without being marked played or archived. Removing an episode from a playlist does not put it back in Inbox. A single refresh adds at most the three newest new episodes of each show to Inbox, for example after Up Next has not refreshed that show for a while; older ones stay in the show's episode list and are not added to a playlist, downloaded, or announced automatically. In a playlist, temporary All, In Progress, Short, Downloaded, podcast, category, and preset or custom duration filters change only the visible projection; they preserve the underlying order and reset when you leave the playlist. In the full player, the Up Next content tab shows the actual upcoming playback sequence; use each row's actions to play now, play next, remove, or reorder when the source is a manual playlist. Queue placement and new-episode defaults are configurable in Settings.", action: .section(.inbox, title: "Open Inbox"), related: ["queue-actions", "playlists"]),
        .init(id: "collections", title: "Group podcasts into collections", category: .library,
              aliases: ["personal collections", "podcast collections", "collection filter", "filter library", "filter inbox", "organize podcasts", "folders", "CarPlay collections"],
              summary: "Personal collections let you group subscribed podcasts without changing subscriptions, episodes, or playlists.",
              steps: ["Open Library and choose Manage Collections, or choose a collection from the Collection filter. All Podcasts is the default view.", "Create a collection, give it a name and SF Symbol, then open it and tap the podcasts that belong in it. A checkmark shows which podcasts are included; tap again to remove one. You can also touch and hold a podcast in Library and choose Collections.", "Use the Collection filter in Library or Inbox to show only episodes from that collection.", "To rename, reorder, edit membership, or delete a collection, open Manage Collections. Deleting a collection never deletes its podcasts or episodes."],
              example: "An empty collection is still available for editing, so you can create a topic before subscribing to or assigning a show.",
              options: "Collection membership uses stable podcast feed identity and is stored with personal UserState. Offline edits remain local until the normal UserState sync path reconciles them. A podcast can belong to many collections; publisher RSS categories are separate. CarPlay can browse collection names and podcast rows, but collection editing stays on iPhone.", action: .section(.library, title: "Open Library"), related: ["queue-inbox", "siri"]),
        .init(id: "recent-shownote-links", title: "Recent show-note links", category: .library,
              aliases: ["recent links", "link history", "opened links", "shownote history", "show note links", "link retention", "clear links"],
              summary: "Up Next can keep a small, local history of show-note links that you explicitly open.",
              steps: ["Open Library and choose Recent Links.", "Turn on Save Recent Links, then choose a retention period. The default is Off.", "Tap a saved link to reopen it, or choose Show Episode to return to the episode that published it.", "Use search to find a link by title, domain, or source episode. Swipe a row to remove one entry, or use Clear All and confirm to remove the local history."],
              example: "A link opened from an episode's show notes appears under Today, Yesterday, or its date with the link domain, source episode, and last opened time.",
              options: "The history is stored only on this device. It records explicit HTTP and HTTPS opens from episode show notes after the system accepts the open request; parsing, preview enrichment, redirects, copied links, and browsing outside Up Next are not recorded. Credentialed, signed, token-bearing, or otherwise unsafe URLs are omitted. Turning the setting off clears the existing local history.", action: .section(.library, title: "Open Library"), related: ["queue-inbox", "privacy-sync"]),
        .init(id: "subscribe", title: "Find and subscribe to a podcast", category: .discover,
              aliases: ["RSS", "XML", "private feed", "URL", "OPML", "import", "missing episodes", "Repair Feed URL"],
              summary: "Search accepts podcast names, websites, and feed addresses, including private feeds supported by the app.",
              steps: ["Open Search and enter a show name, website, or RSS/XML feed address.", "Choose a result to preview its episodes.", "Select Subscribe when you want the show in your Library."],
              example: "You can play or queue an episode from a preview before subscribing.",
              options: "Some private feeds require authentication. When a subscribed preview contains episodes missing from Library, Up Next checks their stable episode identities and quietly reconciles a verified catalogue with the existing subscription. A different feed is never substituted on its title or website alone. If the preview offers Repair Feed URL, open it, choose Validate Feed, review the title and episode count, and save only if it is the intended podcast. An unverified identity requires confirmation. Invalid or redirected feeds may need a corrected feed address. OPML import and export are available from the library management actions. For OPML imports and all other subscriptions, only episodes with a release date after the subscription date enter Inbox. Older episodes and episodes without a release date remain available in Library without entering Inbox.", action: .section(.search, title: "Open Search"), related: ["queue-inbox", "refresh"]),
        .init(id: "feed-information", title: "Review podcast feed information", category: .refresh,
              aliases: ["feed details", "last feed update", "last refresh", "last check", "failed feed check", "next release", "release cadence", "prediction confidence", "targeted refresh", "stored endpoint", "pending episode import", "refresh outcome", "missing episodes"],
              summary: "Podcast Details shows the redacted stored feed address, local catalogue and refresh status, and any conservative release prediction without starting a network request.",
              steps: ["Open Library and select a podcast.", "Open Manage Podcast (the … menu), then choose Feed Information.", "Review Stored endpoint, Latest local episode, the last parsed feed, successful HTTP checks, Refresh outcome, any pending episode import or failed attempt, and any predicted release window.", "Choose Refresh Feed Now when you want to use the existing single-podcast refresh flow."],
              example: "Publisher update is the RSS lastBuildDate. Last parsed feed is when the app successfully imported feed content. Last successful refresh also includes an unchanged or HTTP 304 check; that check does not prove that every episode was imported. Latest local episode is measured before your search, sorting, or played and archived filters.",
              options: "The sheet reads device-local SharedDatabase metadata and does not fetch the feed when it opens. Predictions are conservative and may be unavailable for irregular or short histories. iOS background refresh windows are earliest eligible times, not guaranteed launch times.", action: nil, related: ["refresh", "subscribe"]),
        .init(id: "player", title: "Use the player", category: .playback,
              aliases: ["play", "pause", "seek", "scrub", "skip", "mini player", "full player", "up next preview", "queue preview", "offline cover", "embedded artwork", "cover retry", "CarPlay", "car", "stop after chapter", "chapter sleep timer"],
              summary: "The mini player provides quick access to current playback. Episode covers can fall back to artwork embedded in a downloaded audio file and retry failed remote images while playback remains relevant.",
              steps: ["Tap the mini player to open the full player. On iPad it fills the window: the playback controls stay in place on the left, or at the top in portrait, while you read the show notes, follow and search the transcript, or browse chapters and Up Next. Tap Close player or swipe down on the controls to close it.", "Use the timeline to move through the episode. While dragging near a playable chapter start, the timeline snaps to it; continue dragging past it to scrub through. VoiceOver announces the time and current chapter. Tap play or pause to control playback.", "Use skip back and forward for the configured intervals. Use the chapter controls when chapters are available.", "Open the player content picker and choose Up Next to see the next episodes in the actual playback sequence. Open Queue for the source playlist, or use an episode's actions to play it now, play it next, remove it, or reorder it when those actions are available."],
              example: "If you skip by accident, use the undo prompt when it appears to return to the previous position.",
              options: "Playback speed, skip intervals, audio enhancements, output, and sleep timer are configurable or available from the player. The sleep timer can stop after a set time, at the end of the current episode, or from the full player's Stop after chapter list. The list includes the current chapter and later chapters whose end is known; choose a row to select it immediately. Selecting a different duration, chapter, or episode end replaces the previous sleep mode. Seeking past a selected chapter cancels that chapter timer, and changing episodes cancels it. In CarPlay, Up Next shows a Now Playing row while your queue is still loading, so playback controls stay available. In a long CarPlay queue, artwork appears for the first rows only; later rows show text. When offline, a downloaded MP3 or M4A can provide embedded cover art; a cached podcast cover can also appear. Remote episode artwork is retried after temporary failures and when connectivity returns. Retries depend on the app being able to run and are not guaranteed at exact times in the background. Pausing preserves the saved position, including near the end; confirmed completion removes the episode from the playlist being played. Other playlists follow their removal preference. A completed episode can be deliberately played again from its episode actions. Some controls depend on the episode and device.", action: nil, related: ["headphone-controls", "chapters", "transcripts", "settings-playback", "queue-actions", "playlists", "downloads"]),
        .init(id: "headphone-controls", title: String(localized: "Control playback with headphones"), category: .playback,
              aliases: ["AirPods", "AirPods Pro", "AirPods Max", "EarPods", "headphones", "earbuds", "Bluetooth", "headset", "remote controls", "media buttons", "double press", "triple press", "double tap", "previous track", "next track", "chapter skip", "Kopfhörer", "Kapitel springen"],
              summary: String(localized: "Use the media buttons on compatible headphones to play, pause, or move through an episode. Up Next's external skip settings choose between seconds and chapters."),
              steps: [String(localized: "Connect your headphones, then start an episode in Up Next. On AirPods 3, AirPods 4, and AirPods Pro, press the stem once to play or pause, twice for the forward command, or three times for the back command. On AirPods Max, use the Digital Crown instead. Wired EarPods use the middle button."), String(localized: "On iPhone, open Up Next → Settings → Playback → Skip Controls. Under Lock Screen, Control Center & CarPlay, set Forward button and Back button to Seconds or Chapter independently. These settings are shared with other external playback controls, not specific to one headset."), String(localized: "Choose Chapter to move between available chapter boundaries, or Seconds to use Skip forward seconds and Skip back seconds. If the episode has no chapters, Chapter mode falls back to those seconds."), String(localized: "To change the behavior for just one show, open the show in Library, choose Manage Podcast → All Podcast Settings, enable the podcast's custom settings and check Skip Controls. The show can inherit the app defaults or override them."), String(localized: "If a gesture does not work, check that Up Next is the active Now Playing app, that the headphones are connected to the device playing the episode, and that your headphone settings send the intended next or previous media command.")],
              example: String(localized: "Set Forward button to Chapter and Back button to Seconds. On compatible headphones, a forward command moves to the next chapter when one is available, while a back command rewinds by your configured interval. The in-app time-skip buttons still use seconds."),
              options: String(localized: "The operating system and your headphone model determine which media commands reach Up Next. AirPods 1 and 2 can use a double-tap assigned separately to each earbud in system settings. Other Bluetooth headphones and wired remotes may use different gestures. Forward and Back are independent, and the selected command is handled once: Seconds uses its configured interval; Chapter uses the matching previous/next chapter command when a verified chapter is available, then falls back safely to seconds. The chapter setting also changes the advertised system skip buttons, and the previous chapter action can restart the current chapter. Live streams cannot be skipped this way. Custom press-and-hold or multi-press patterns are not configurable in Up Next; Siri, volume and noise-control gestures are managed by the system or headphones. Open the Siri & Shortcuts guide for other hands-free actions, including bookmarking."), action: nil, related: ["player", "settings-playback", "chapters", "settings", "siri"]),
        .init(id: "now-playing-widget", title: "Use the Now Playing widget", category: .playback,
              aliases: ["widget", "home screen widget", "cover art", "chapter art", "skip controls", "widget blur", "frosted background"],
              summary: "The Now Playing widget shows the current episode artwork and provides playback controls from the Home Screen.",
              steps: ["Add the Up Next Now Playing widget from the Home Screen widget gallery, or add the standalone Skip Forward, Skip Back, or Play or Pause control when you want a larger single action.", "When an episode is playing, use its play or pause and skip controls. The standalone Skip Forward control can also be added as a Lock Screen accessory on supported iOS versions.", "In the Artwork design, the episode cover fills the whole widget, with the title and controls over a darkened lower area. The artwork follows the player and can show chapter artwork when the current chapter provides it."],
              example: "Changing to a chapter with its own artwork updates the image shown for the current episode.",
              options: "With Settings → Appearance → Design → Artwork, the Now Playing widget shows the cover unblurred as a full background. The Play Next Queue widget and the large Skip Forward, Skip Back, and Play or Pause controls blur and frost it like episode rows, using the Artwork background blur setting on this device. Tinted or clear Home Screen styles, Increase Contrast, and Reduce Transparency drop the cover background; Now Playing then shows a small cover. Widget updates are scheduled by the system and may not appear immediately. While an episode plays, the Now Playing widget estimates progress between updates, and Up Next refreshes it right away when you play, pause, seek, change speed or switch episodes. Progress in the Play Next Queue widget can lag behind the player by several minutes. Artwork follows the player, including offline embedded covers and successful remote retries, when an update can run. Lock Screen accessory families and interactive background execution depend on the installed iOS version and system surface; unsupported surfaces are not shown. Skip actions use the effective configured seconds, including podcast-specific overrides, and do nothing safely when there is no current episode.", action: nil, related: ["player", "queue-inbox", "downloads", "settings-appearance"]),
        .init(id: "settings-playback", title: "Speed, audio, and sleep timer", category: .playback,
              aliases: ["AirPlay", "audio", "continuous playback", "playback rate", "CarPlay speed", "settings", "audio and speed", "equalizer", "EQ", "speech clarity", "warm", "bass cut", "loudness", "shorten pauses", "trim silence", "skip silence", "enhance voices", "voice boost", "stop after chapter", "chapter sleep timer", "reset audio defaults"],
              summary: "The player keeps common playback choices near the transport controls; the shared Audio & Speed panel also appears in Playback and podcast settings.",
              steps: ["Open the full player.", "Use the compact controls below the main transport row for speed, audio output, or sleep timer.", "Tap the speed control to open Audio & Speed for Current Playback. Playback speed, Shorten pauses, Enhance voices, and EQ changes affect the episode playing now; future episodes keep their saved app or podcast settings.", "Tap Sleep timer, then choose a duration, Stop after chapter, or Stop after this episode. The chapter list starts with the current eligible chapter and continues in playback order; selecting a row arms it immediately.", "In CarPlay Now Playing, tap the speed value in the bottom toolbar and choose 0.5×, 1×, 1.5×, or 2×; the screen returns to Now Playing.", "Open Settings → Playback to edit the Audio & Speed panel. Open a podcast's settings to see whether the show is Inherited from App Defaults or has an Override; reset an override with Reset Audio & Speed to App Defaults."],
              example: "The sleep timer can stop after a duration, after the current episode, or after a selected current or upcoming chapter. Speech Clarity, Warm, and Bass Cut apply gentle tone changes; Enhance voices remains a separate control. A podcast override changes only playback choices for that show and does not rewrite queued episodes or downloaded files.",
              options: "Audio processing uses the current AVFoundation playback path for audio-only episodes. Equalizer preferences sync with other playback settings. Shorten pauses plays quiet gaps faster and returns to your speed when speech resumes; it judges quiet relative to the show's own speech level, so soft recordings and audible room noise are handled too. Enhance voices evens out loud and quiet speakers, reduces rumble, makes speech slightly clearer, and does not turn up background noise during pauses. Peaks are held below −1 dBFS after EQ and voice enhancement. Changing these options while an episode plays does not interrupt it. The equalizer does not change playback rate or pitch. Normalize is not shown because the current processor does not provide a normalize control. Available output controls depend on device, route, and media type. Video episodes use their dedicated presentation. CarPlay offers four quick speed presets; additional playback rates remain available in the iPhone player.", action: nil, related: ["headphone-controls", "player", "settings"]),
        .init(id: "video-shareplay", title: "Video and Listen Together", category: .playback,
              aliases: ["audio video", "SharePlay", "watch together", "FaceTime"],
              summary: "Some episodes include video, and supported devices can share playback through SharePlay.",
              steps: ["Open an episode that includes video and use its media switch or player action when available.", "For a shared session, start SharePlay from the player when the device and account offer it.", "Use the system playback controls to manage the shared session."],
              example: "Video uses its media presentation while playing. The artwork player is used for audio playback.",
              options: "Video and SharePlay availability depends on the episode, OS, device, and session participants. System controls such as AirPlay, CarPlay, Apple Watch, and widgets vary by platform.", action: .player, related: ["player", "settings-playback"]),
        .init(id: "chapters", title: "Chapters and automatic skips", category: .chapters,
              aliases: ["chapter list", "skip rules", "intro", "outro", "ads", "contains", "equals", "suggested chapter rule", "tip", "skip recognition", "embedded chapters", "MP3 chapters", "M4A chapters", "private feed chapters"],
              summary: "Chapters may come from a feed, audio metadata, or supported show notes. You can choose chapters and configure title rules for recurring segments.",
              steps: ["Open an episode and select the Chapters icon, or open the full player and show its chapter list, when chapters are available. Episode detail checks the downloaded audio first and can fetch remote chapter metadata in the background; you do not need to start playback.", "Use the chapter controls to move between chapters or change which chapters play. When Detect advertisements is enabled for that podcast, detected ad breaks appear in the same chronological list as selectable Advertisement chapters; an advertisement that interrupts a regular chapter shows the regular topic again after the ad.", "After you manually skip similarly titled chapters in five different episodes of the same podcast, the player may suggest a keyword rule. Tap Review Skip Rule to open a prefilled draft, edit it if necessary, then tap Save Chapter Skip Rule.", "In Settings → Playback, configure global chapter skip rules; podcast settings can override defaults. In a podcast's settings, turn on Detect advertisements to have downloaded episodes analyzed once on this device and get the ad breaks as Advertisement chapters; it is off by default, does not analyze streamed media, and does not turn on automatic skipping."],
              example: "A rule using “contains” intro can match titles such as “Welcome and intro”. “Equals” only matches the complete title.",
              options: "Chapters embedded in an MP3 or M4A file appear before playback when the downloaded file is complete or when the authenticated remote metadata check finishes, including from a private feed with saved credentials, without downloading the whole file just to inspect ID3 data. If the file has no embedded chapters, feed and show-note chapters stay available. A backgrounded check resumes when the app is active; transient failures are retried without blocking navigation. When detection is enabled, the app overlays detected ad breaks on whichever regular chapter source is available and splits a topic at an inserted ad without changing the original chapter metadata. Manually turning off a chapter or pressing Next Chapter while well before its end can contribute to a suggestion. Automatic skips and near-end button presses do not count. Skip recognition stays on this device; only a rule you explicitly save syncs via iCloud. Saving a suggestion for a show that uses global defaults enables podcast-specific settings; existing disabled overrides may be reactivated, otherwise the new settings inherit global defaults. Rules support contains, equals, starts with, and ends with. Detect advertisements is a separate, device-local podcast setting, off by default; it needs a downloaded audio episode and Apple Intelligence. Each downloaded file is transcribed on the device if necessary and checked once, while the app is open, after transcription or when you play the episode. Detection can miss ads, place a boundary a few seconds off, or flag something that is not an ad. A break the second check was unsure about is named Possible advertisement and is never skipped by keyword rules. You can skip either kind with the skip advertisement button in the player; existing chapter rules determine whether an Advertisement chapter is skipped automatically, and enabling detection alone never enables automatic skipping. A transcript gap is only skipped automatically when its boundaries are known to within a few seconds. Detection does not change publisher chapters, or guarantee background work at an exact time. Generated chapters require an eligible transcript and a supported on-device Apple Intelligence configuration; availability varies by device and OS.", action: nil, related: ["headphone-controls", "transcripts", "settings-playback"]),
        .init(id: "transcripts", title: "Read and search transcripts", category: .chapters,
              aliases: ["captions", "speaker labels", "speaker colors", "speech recognition", "transcribe", "transcribe full episode", "follow along", "follow playback", "on-device transcript enhancements", "transcript search", "word highlighting", "publisher wording", "timing", "select transcript", "copy transcript", "tap word to play", "play from word", "transcribe as you listen", "partial transcript", "transcription unavailable", "Transkript", "Untertitel"],
              summary: "Read, search, and copy the episode transcript. When a publisher provides the text, you read their wording.",
              steps: ["From episode details, select the quote-bubble icon for captions and transcript, or open Transcript in the full player or Open full transcript on the inline card. Use the search field to find words or a speaker. Choose Select Passage to copy text across lines.", "While the episode plays, choose Follow to keep the current passage centered. Select a passage’s timestamp to play from there when timing is available. When a word has verified timing, tap it to play from that exact word; words without verified timing do nothing, so use the passage timestamp instead. Tapping while text is selected only clears the selection.", "If the episode has no full transcript, choose Download episode if prompted. Choose Transcribe full episode to process the whole file, or Transcribe as you listen to save just the portions you play from the downloaded copy. Full transcription shows progress and continues if you dismiss the sheet.", "If you show the inline transcript card while a downloaded episode without a transcript is playing, Up Next starts Transcribe as you listen for you and the card shows Transcribing as you listen. Hiding the card doesn’t stop it; to stop, choose Open full transcript, then Stop transcription.", "To search saved transcripts across episodes, use transcript search in a podcast or your library."],
              example: "If a publisher supplies word timing, the spoken words can appear bold and underlined. With passage timing, the current passage is highlighted. You can still search and copy the text if playback timing is unavailable.",
              options: "When a transcript names its speakers, including numbered labels such as “Speaker 1:” written into the text of a newly downloaded transcript, each change of speaker starts a new block with the name in its own color. While a publisher transcript is on screen and the episode plays from its downloaded file, Up Next compares short portions of the audio with the publisher’s transcript on device to highlight the spoken words. This happens automatically, never for streamed playback, and pauses in Low Power Mode or at high temperatures; if it can’t run, the transcript keeps its normal timing. This can also help when inserted ads shift the timing. To do this in the background and whenever such an episode plays, turn on On-device transcript enhancements (off by default) in Settings → Transcriptions → On-Device Transcriptions. The publisher’s text stays the same. With a timing correction in use, highlighting pauses during gaps and timestamps outside matched passages can be unavailable. The compact card shows up to two caption lines while following playback. Turn following off to browse nearby text. If timing evidence is still arriving, the card says Synchronizing captions…; a confirmed inserted-audio passage says No captions for this passage, while the full transcript remains available. Loading transcript… can appear while the full transcript opens. If the text fails to load, use Retry. Creating a transcript requires local audio and a supported speech language. Partial captions may arrive later at faster playback speeds. If captions are waiting to be saved, keep Up Next open and check available storage. Current Transcriptions in On-Device Transcriptions shows queued work, including chapter generation. Automatic transcription and chapter generation wait during playback, Low Power Mode, or high temperatures. A transcription you start yourself can still run. Starting live transcription from the inline card never downloads the episode. If the card opens while playback is paused, it starts when you resume; it doesn’t start in Low Power Mode or at high temperatures, and it pauses if the device gets hot. Transcribe as you listen works with downloaded audio episodes, not video. If a short passage can’t be recognized, Up Next skips it and keeps following playback; play that passage again to retry it. After you stop it, it stays off for that episode until you start it again from the full transcript. Turning off Save episode transcriptions in Settings → Transcriptions exposes Delete Transcript Data, which also removes saved partial transcripts after confirmation.", action: nil, related: ["chapters", "downloads", "troubleshoot-transcript"]),
        .init(id: "queue-actions", title: "Reorder and manage Up Next", category: .library,
              aliases: ["do nothing", "ignore new episodes", "subscribe without inbox", "play next", "play last", "move", "remove", "remove download", "archive", "unarchive", "automatic add", "share sheet", "shared episode", "swipe right", "add to selected playlist", "simplified rows"],
              summary: "Up Next is an ordered playlist. Episode rows can append an episode to the selected playlist with a leading-edge swipe.",
              steps: ["Open any episode list, such as Inbox, Downloads, a podcast, or a playlist.", "Swipe an episode row from left to right to add it to the selected manual playlist. If no editable playlist is selected, it goes to Up Next. The action does not start playback.", "If the episode is already in that playlist, the row reports that it is already there. VoiceOver also offers the Add to action.", "Tap an episode to open its details. The compact action row contains Play or Resume, Play Next, and Play Last; long-press a queue action to choose another playlist. The download control starts a download, shows progress, and shows a trash button for a downloaded file.", "Removing a download deletes only the managed media on this device and preserves playback history, position, bookmarks, transcripts, chapters, and playlist membership. Imported media is protected. Archive and Unarchive are context-specific organization actions; they are not a way to remove listening history, playlist membership, or local media. Recently Played keeps its history.", "In Settings → Appearance, turn Simplified Rows on to hide inline episode buttons and make podcast and episode rows more compact.", "When a webpage contains a recognized episode, share it to Up Next and choose Play Next or Play Last. Up Next adds the saved episode to the selected playlist when the app opens.", "In Settings → Podcasts or a show's settings, set New episodes go to and Default playlist for auto-add."],
              example: "Play Next moves an episode near the current position. Play Last adds it after the existing queue.",
              options: "New episodes go to offers Inbox, Top of Playlist, Bottom of Playlist and Do Nothing. Choose Top or Bottom to add new episodes to the selected manual playlist. Choose Do Nothing to stay subscribed without being shown new episodes: they appear only in the show's episode list, with no Inbox entry, playlist entry, new-episode notification or automatic download. The leading swipe appends to the persisted selected manual playlist, even when viewing a different playlist; a stale or smart-playlist selection falls back to Up Next. In the share sheet, Play Next and Play Last save that same selected playlist and placement; choose Inbox to keep a shared episode out of playlists. The currently playing item can stay at the top while playback is active. Removing an episode from a manual playlist affects only that displayed playlist.", action: .section(.queue, title: "Open Up Next"), related: ["queue-inbox", "playlists", "settings-appearance"]),
        .init(id: "playlists", title: "Create and use playlists", category: .library,
              aliases: ["smart playlist", "manual playlist", "playlist icon", "icon picker", "symbols", "route podcasts", "auto-download", "restart", "save failed", "Could Not Save Playlist", "Podcast name", "Podcast feed URL", "filter by podcast", "playlist match count", "in progress", "short episodes", "saved collection", "favorites collection", "personal collection", "collection rule", "newest first", "oldest first", "shortest first", "longest first", "episodes per podcast", "duration limit", "round robin", "category view"],
              summary: "Use playlists to keep a listening order or collect episodes that match conditions.",
              steps: ["Open Playlists from Library and create a playlist.", "Enter a name, choose Manual or Smart, and select an icon from the single grid of square tiles. Smart playlists offer starting presets such as Morning Briefing, Serial Catch-up, Commute, Continue Listening, Short Episodes, Saved for Later, Favorites, News, and other metadata-based examples.", "Add episodes from their menus or route a podcast to a manual playlist in its settings. Smart playlists fill automatically from their saved rules and do not change Up Next.", "For a manual playlist, open Automatic Downloads and turn on Download episodes automatically. Choose a limit for the first episodes in playlist order, or turn the limit off for all episodes. The policy is rechecked after insertion, reorder, and settings changes.", "In Rules, choose Match all (AND), Match any (OR), or Match none (NOT), then use Add Rule and Add Group to build nested criteria. Move, duplicate, collapse, ungroup, or delete items from each rule's Actions menu; the editor also shows incomplete or unavailable values instead of silently broadening matches.", "To filter by show, search Podcast name and choose a name from your subscribed library. Search Personal collection to select one or more collections and choose whether any or all selected collections must contain the podcast. A missing or deleted collection never becomes a match, including inside a NOT group.", "Open Order & Limits in the smart editor to choose newest, oldest, shortest, longest, or recently added ordering, an optional per-podcast cap, podcast interleaving, a duration budget, or a total episode cap. Episodes without required metadata are kept last or excluded according to Unknown metadata.", "The live Preview is read-only and uses the same evaluator as the saved playlist. It is cancellable while you edit; an unavailable preview is not treated as an empty result. When editing an existing smart playlist, choose Edit Rules, then Save or Cancel; a failed Save keeps the draft available for retry."],
              example: "Podcast name → Contains → Planet Money matches episodes from that show. Podcast feed URL → Contains searches the RSS address; existing rules using that field continue to search the address. Favorites and Saved for Later can be customized as Smart Playlist filters.",
              options: "The icon grid offers a curated set for common listening habits and podcast topics. An older icon that is no longer in the grid remains selected and appears as Current until you choose a new one. Playlist automatic downloads use the global network preference and the applicable podcast filter; a disabled playlist does not download merely because an episode was added. Up Next itself has Download episodes automatically turned on for all episodes; turn it off or set a limit in Up Next's playlist settings if you prefer to download queued episodes yourself. A manual Download action is separate and remains explicit. If the same episode is eligible through more than one playlist, only one transfer is registered. Eligible work is retried after a temporary network or background interruption while the playlist still contains it; iOS scheduling is opportunistic and not guaranteed at an exact time. Smart playlist membership is evaluated from your local library; the count shows Calculating while evaluation runs and Unavailable if it fails. Duration budgets use actual media duration; an episode with unknown duration is not counted as fitting the budget. Ordering and collection membership are definitions, not stored duplicate episode lists, so refreshing or syncing with the same inputs produces the same order. Playlist changes are saved on this device before completion; iCloud delivery can take longer. If Could Not Save Playlist appears, retry when storage is available. Keep the app installed while storage or synchronization recovers.", action: .section(.library, title: "Open Library"), related: ["queue-inbox", "downloads"]),
        .init(id: "refresh", title: "Refresh subscriptions", category: .refresh,
              aliases: ["new episodes", "update feed", "refresh all", "refresh inbox", "refresh podcasts", "Refresh podcasts", "Shortcut refresh", "CarPlay refresh", "last checked", "last successful refresh", "background refresh", "foreground refresh", "processing refresh", "predicted release", "HEAD", "GET", "conditional request", "304", "missing episodes", "incomplete import", "catalogue repair", "neue Folgen", "Aktualisieren"],
              summary: "Refreshing checks subscribed podcast feeds for changes. Different refresh routes use different work and iOS controls when scheduled work can run.",
              steps: ["For one show, open its detail page and choose Refresh.", "For all shows, use Refresh podcasts in the Library or podcast list. The same action is available to supported Shortcuts and App Intents; it requests a refresh opportunity but does not make iOS run background work immediately. In CarPlay, open Inbox and choose Refresh in the navigation bar.", "If an expected episode is missing, open that show and refresh it; then check Feed Information for the last check, last parsed feed, refresh outcome, pending import, or authentication issue.", "If the feed was unchanged, wait for the publisher to publish or correct the feed. If the check failed, retry when the network or credentials are available. If the feed was parsed but the episode is still absent, confirm its release date and feed identity with the publisher."] ,
              example: "A feed can be checked without importing a new episode. “Last checked” and “last successful refresh” describe different outcomes.",
              options: "A single-podcast manual refresh performs a real feed GET and parses the response. Refresh All, quiet foreground refresh, and many scheduled checks may first use a HEAD or conditional HTTP request (for example ETag or Last-Modified); an unchanged response such as 304 means the server did not report new feed bytes, not that every local import is complete. A changed or unverified response is fetched with GET before episodes are imported. Pending imports remain retryable after unchanged HTTP checks. Opening a subscribed podcast with an incomplete or old local catalogue may start a throttled, quiet recovery; it does not fetch again on every opening. Episodes committed by discovery or background refresh also update an open podcast detail while keeping its sort and filters. Recovery preserves playback, archives, bookmarks, playlists, downloads, settings, and subscription identity. Older or undated episodes remain outside Inbox under the normal subscription policy. The CarPlay Inbox Refresh action uses the same shared refresh run as the iPhone Library, disables itself while that run is active, and reloads the Inbox when it finishes. If the run cannot complete, CarPlay offers Retry without interrupting playback. Quiet and background refreshes check a bounded number of eligible feeds within time, battery, and OS scheduling limits; fast checks may allow a run to cover more subscriptions, but they do not promise an exact interval or that every feed is checked in one run. While audio is playing, a background pass may check one feed serially with a short time limit; feed work stays low priority, and the processing pass skips transcript imports during playback. Up Next requests another general feed-check opportunity after 30 minutes; iOS may defer it or not launch it. A foreground catch-up retries for a few minutes when CloudKit export, library backfill, or another refresh temporarily blocks it; keep Up Next active for that retry window. A predicted-release refresh probes the due feed and fetches it when due. To review background refresh availability, queued task eligibility, and recent run or skip outcomes on a TestFlight build, open Settings → iCloud Sync → Support Diagnostics and copy or share the report. An eligible time is only the earliest iOS may run a task. A missing launch record does not reveal why iOS did not launch it. The refresh section contains aggregate counts and no feed addresses, credentials, episode titles, or individual listening-history entries.", action: .section(.library, title: "Open Library"), related: ["subscribe", "downloads", "feed-information"]),
        .init(id: "downloads", title: "Download episodes and manage storage", category: .refresh,
              aliases: ["offline", "automatic download", "cache", "cancel download", "remove download", "trash download", "stalled download", "retry download"],
              summary: "Downloaded episode files support offline listening. Temporary artwork and data caches are separate from episode downloads.",
              steps: ["Use an episode's download action for a manual download.", "Use Pause, Resume, or Cancel while the transfer is in progress. If a download fails or makes no progress for 90 seconds, choose Retry. A failed save may mean the device is low on free storage.", "When an episode is downloaded, tap the native trash button to remove only its local media. There is no confirmation for this reversible device-only action; playback history, position, queue and playlist membership remain.", "Open Downloads to find saved episodes and available download controls. Imported files are not removed by this control.", "Configure automatic downloads in podcast or playlist settings. Playlist downloads follow the enabled playlist's first-N or all-in-order policy, remain off when that playlist setting is off, and wait for the permitted network. A later retry can recover a committed playlist insertion after the app was suspended."],
              example: "Removing a downloaded file frees local space; it does not unsubscribe from the show.",
              options: "Up Next also tidies up after itself: exported video clips are removed from the app’s temporary files after about a day, and roughly once a week, while the device is charging and iOS allows it, the app releases unused space in its library database. Portable automatic-download policy settings sync with your account. Downloaded episode files remain on the device that downloaded them and stay available after reopening the app while the files still exist. Use Downloads → More → Rescan Files to refresh the file inventory. Covers you have already seen are stored on this device and appear again after reopening the app, also offline. Storage cleanup, scheduled or with Delete Unprotected Files, removes only downloaded episodes that are not in Up Next or still protected by archive retention. Covers and other cached files stay. Delete All Stored Files removes them too, and the system can clear them when storage is low. A missing file is unavailable; opening Downloads does not download it again. Background transfers may continue after the app closes; iOS schedules their progress. Retry restarts a stalled transfer. Sideloaded media is available only when that feature is enabled.", action: .section(.downloads, title: "Open Downloads"), related: ["transcripts", "playlists", "network-privacy"]),
        .init(id: "ipod-sync", title: "Copy episodes to an iPod", category: .refresh,
              aliases: ["iPod", "iPod classic", "iPod nano", "iPod shuffle", "iPod mini", "cable", "USB", "eject", "offline device"],
              summary: "The Mac app can copy unplayed episodes to a classic iPod connected with its cable and take over what you listened to there.",
              steps: ["On your Mac, connect the iPod with its cable and wait until it appears in Finder.", "Open Settings → Integrations → iPod Sync and choose Connect iPod…, then select the iPod itself. This is needed once per iPod.", "Choose playlists and podcasts, the number of unplayed episodes per show and an optional storage limit.", "Choose Sync Now. Missing downloads are fetched first. Keep the cable connected until it says Done.", "Choose Eject before unplugging."],
              example: "Select Up Next and keep 3 episodes per show. The next sync removes what you finished and copies what is new.",
              options: "Supported: iPod 1st–5th generation, photo, video, classic, mini, shuffle and nano 1st–4th generation. iPod nano 5th–7th generation and iPod touch are not supported. The iPod must be usable as a disk. Episodes appear under Podcasts on iPods with a screen. MP3 and AAC files are copied as they are; other audio is converted to AAC, and audio the Mac can’t read is listed and skipped. Video episodes are not copied. Music and other content that Up Next did not copy stays on the iPod, and the previous iPod database is kept as a backup file. Sync removes copied episodes that are played or no longer selected. With Take over playback from the iPod on, finished episodes and positions are applied to your library at the next sync; this is not available for iPod shuffle. If the model is not recognised, choose it in the Model menu.", action: nil, related: ["downloads", "playlists"]),
        .init(id: "bookmarks", title: "Save a bookmark or share a clip", category: .sharing,
              aliases: ["scissors", "clip", "timestamp", "episode link", "copy link", "export", "share", "range handles", "waveform selection", "clip captions", "highlighted captions", "centered captions", "subtitle line length"],
              summary: "Bookmarks save a point in an episode. Clip tools select a range to preview and share when the source media permits it.",
              steps: ["While listening, use the bookmark action to save the current position.", "Open Bookmarks to revisit saved positions.", "Use the clip action, then drag the accent-colored waveform handles to set the Start and End. If the selected range extends beyond the visible waveform, it zooms out to keep both handles on screen. Use the minus and plus buttons beside those times for fine adjustments.", "For a video clip, choose Square, Portrait, or Widescreen from the selector between Close and Export at the top. Preview the selection; preview audio remains audible when the iPhone silent switch is on. Tap the share arrow to export and share it. After a successful export, Up Next copies the episode webpage link and the clip start time to the iPhone clipboard and shows Video saved · Episode link copied. Use Copy Link in that confirmation if you need to copy it again. When captions are available, use the Captions button beside playback speed to turn the overlay on or off. If captions are unavailable, tap Captions to open its popup. For a downloaded clip, choose Generate captions for clip; these captions stay separate from the episode transcript."],
              example: "A bookmark takes you back to one moment; a clip contains a selected range of media. When captions are included, nearby words stay visible and the currently spoken word or phrase is highlighted in the center of the frame.",
              options: "If Up Next cannot queue a bookmark for syncing, it reports that the bookmark is already saved on this device. Check available storage and do not add it again. If removal cannot be saved or queued, the bookmark remains in the list; check storage and try removal again. Export can require locally available media and may be unavailable for some protected or remote sources. Captions require a transcript matched to the selected downloaded media; publisher captions also require verified synchronization. A partially transcribed episode can provide captions only where analyzed coverage overlaps the clip. Caption text is centered, limited to two lines, and includes nearby words so the active word can be read in context. Line width adapts to the clip shape. Older generated transcripts may need to be regenerated. If the audio changes, check or regenerate captions before exporting. Some transcripts highlight whole passages. The copied payload keeps the episode URL valid and adds a readable At HH:MM:SS timecode; arbitrary podcast websites are not given an unsupported timestamp query. If the episode has no valid public link, the video still saves but no copied-link confirmation is shown. Sharing at the current timestamp is a separate option from exporting a clip.", action: .section(.bookmarks, title: "Open Bookmarks"), related: ["player", "downloads", "transcripts"]),
        .init(id: "share-top-podcasts", title: "Create share images for top podcasts", category: .sharing,
              aliases: ["share podcast statistics", "share top podcasts", "Podcast Cover Wall", "Cover Wall", "podcast cover background", "recover history", "rebuild analytics"],
              summary: "Review listening history, recover older local listening records after an update, and create share images including calendar views with podcast covers.",
              steps: ["Open Listening History, or use the supported upnext://history link, and choose a period with podcast statistics.", "If older listening is missing after an update, open the Listening History options menu and choose Rebuild Analytics. Up Next merges recoverable local sessions and repairs derived totals without deleting current data.", "Tap Share Top Podcasts.", "Choose a design such as Calendar or Year Calendar to show listening days with the leading podcast cover, or choose Customize → Background → Podcast Cover Wall for a cover-based background, then return to the gallery to preview or share."],
              example: "The Podcast Cover Wall repeats the available podcast covers from the selected statistics period behind the share design.",
              options: "Calendar and Year Calendar cells use the leading podcast for each listening day or month and show its artwork when available; a missing cover uses the existing placeholder. The cover wall uses artwork already loaded for the selected share designs. Missing covers are skipped. If none are available, that design uses its existing default background. The dark overlay helps keep text and foreground covers readable. The selected background applies to portrait, square and landscape previews and exports; the other backgrounds remain available.", action: .section(.history, title: "Open Listening History"), related: ["bookmarks"]),
        .init(id: "settings", title: "Find a setting", category: .settings,
              aliases: ["appearance", "data", "storage", "podcast overrides", "field overrides", "profiles", "presets", "multi-destination", "themes", "iCloud", "blur", "Manage Podcast", "Quick Settings", "All Podcast Settings", "Open Global Settings"],
              summary: "Settings are grouped by the kind of behavior they control. Podcast settings can inherit global defaults or override them.",
              steps: ["Open Settings: on iPhone, tap the gear in Up Next. When the app shows a sidebar, as on iPad, the gear is at the top of the sidebar. On Mac, choose Up Next → Settings in the menu bar.", "Choose Playback, Podcasts, Playlists, Transcriptions, Appearance, Integrations, Privacy, or Data & Storage.", "From Library, long-press a podcast row or open a podcast and choose Manage Podcast → Quick Settings for playback speed, pause reduction, voice enhancement, and EQ. Choose All Podcast Settings for the complete podcast form.", "In Quick Settings, enable This Podcast's settings when you want an override; otherwise the show follows App Defaults. Supported values inherit field by field; an explicit OFF or reset remains that podcast's choice. Changes apply to future playback and arrivals and do not rewrite queued episodes or downloaded files.", "In the Queue section, choose Advanced multi-destination routing to add manual playlists. Smart playlists are not routing targets; pending destinations remain unresolved until that manual playlist syncs.", "Choose Open Global Settings from podcast settings to switch to the app-wide categories.", "For the Artwork background blur, open Appearance → Design, select Artwork, and adjust Background blur."],
              example: "When custom settings are enabled, supported podcast options start with the current global values. Later podcast-specific changes apply to that show, while other settings continue to follow global defaults.",
              options: "A newly created custom settings profile starts with the current global values. Disabling an existing profile keeps its saved overrides; enabling it again restores those overrides. iCloud synchronization and local feed refresh are separate processes. Appearance, including Artwork blur strength, is device-specific.", action: nil, related: ["headphone-controls", "settings-playback", "settings-appearance", "delete-all-data", "siri"]),
        .init(id: "delete-all-data", title: "Back up, restore, or delete Up Next data", category: .settings,
              aliases: ["delete all data", "full backup", "restore backup", "reset library", "clear iCloud", "Data & Storage", "erase Up Next"],
              summary: "Data & Storage can make a restorable library backup, restore one, or clear Up Next data from this device and its iCloud account.",
              steps: ["Open Settings → Data & Storage and choose Delete All Up Next Data… when you want to clear the library.", "Review the list of affected data. Choose Create Backup… to save a backup first, or Delete All Data to continue without one.", "For a backup, choose where to save the .upnextbackup file in the system file picker. The delete confirmation returns after the export finishes; confirm Delete All Data there to clear this device.", "To restore later, choose Restore from Backup… in Data & Storage, select a .upnextbackup file, review its contents, and confirm. Close and reopen Up Next to apply the restore."],
              example: "A backup contains the two Up Next databases, including subscriptions, library, playlists, playback progress, bookmarks, listening history, transcripts, and database preferences. It does not contain downloaded/imported media, private-feed credentials, or device preferences stored outside those databases.",
              options: "Deleting clears the library, synced personal data, local downloads and app-owned caches, and removes private-feed credentials stored by Up Next. A small account-scoped reset marker is kept so another device can clear stale data when it reconnects. If iCloud is unavailable, local deletion finishes and the cloud reset remains pending for retry. Restoring replaces the two databases when the app next starts and keeps a safety copy of the current databases in the App Group container. The reset and restore do not delete files you saved outside Up Next.", action: nil, related: ["settings", "privacy-sync", "downloads", "transcripts"]),
        .init(id: "settings-appearance", title: "Customize appearance", category: .settings,
              aliases: ["appearance", "design", "artwork", "frosted", "material", "blurry", "blur strength", "background blur", "widget blur", "app icon", "icon picker", "icon appearance", "favorites", "favorite icons", "search app icons", "retro computing", "iMac colors", "classic Apple", "NeXT", "DOS", "Windows 95", "classic media players", "neon and retro", "neon tubes", "classic neon", "multicolor neon", "neon pink", "neon cyan", "miami nights", "electric sunset", "radioactive", "ultraviolet", "rainbow tube", "ice and fire", "synthwave", "outrun", "synthwave outrun", "pixel gaming", "dmg", "cga", "pixel rainbow", "seasons", "winter", "spring", "summer", "autumn", "shownotes", "show notes", "link preview", "social preview", "podcast preview", "episode preview", "simplified rows", "compact episode rows", "hide inline controls", "CarPlay episode duration", "playlist duration"],
              summary: "Adjust artwork backgrounds, choose the Home Screen app icon, search and favorite icons, simplify podcast and episode rows, choose whether supported links in shownotes appear as preview cards, and optionally show episode durations in CarPlay playlists.",
              steps: ["Open Settings → Appearance.", "Choose App Icon to browse the categorized icon collection. The current icon is shown at the top. Select an icon to apply it immediately; on supported iPhone and iPad builds, the change is applied by the system.", "Use Preview appearance to view icon previews in Automatic, Light, or Dark mode. This changes only the previews and does not change the selected icon or the device's appearance setting.", "Use Search app icons to find localized icon names, category names, or subsection names. Tap the star beside an icon to add or remove it from Favorites; favorites are shown near the top of the picker and stay on this device.", "Browse Classic, Solid Colors, Gradients, Retro, Neon & Retro, Neon Tubes, Pixel Gaming, Retro Computing, Metallic & Special Finishes, Multicolor, Pride, and Seasons. Retro Computing is organized into iMac Colors, Classic Apple, NeXT-inspired, DOS-inspired, Windows 95-inspired, and Classic Media Players. Neon Tubes is organized into Classic Neon and Multicolor Neon, with static layered glow around the recognizable play symbol. Its choices remain available year-round and are never selected automatically. Its subsections can be collapsed independently. Seasons is organized into Winter, Spring, Summer, and Autumn; Neon & Retro is organized into 1980s, 1990s, 2000s, and Synthwave & Outrun.", "Turn Simplified Rows on or off to change podcast and episode row density. In simplified mode, episode actions remain available in episode details and row menus.", "Turn Show link previews in shownotes on or off. When on, supported social, podcast, and episode links can appear as preview cards; when off, shownotes display their links normally.", "Turn Show episode duration in CarPlay playlists on or off. When on, a known episode duration is appended to the existing secondary row text; unknown, zero, invalid, and live-stream durations stay hidden.", "In Settings → Podcasts → Inbox, turn Remove downloaded episodes from Inbox on if you want a successfully downloaded and verified episode dismissed automatically. It remains in Library, Downloads, and playlists; failed, canceled, partial, or missing downloads stay in Inbox.", "To adjust artwork backgrounds, open Design, select Artwork, and move the five-step Background blur slider from Minimal to Maximum. Standard preserves the original blur strength.", "Return to a podcast or episode view to see the changes; the Now Playing and Play Next Queue widgets refresh when the system allows."],
              example: "Minimal makes background artwork easier to recognize; Maximum produces a softer, more strongly frosted appearance.",
              options: "App Icon selection, favorites, and preview appearance are device-specific and do not sync through iCloud. Favorites are stored locally in UserDefaults and do not change the selected icon. Alternate app icons are available on supported iPhone and iPad builds; macOS keeps its existing primary-icon behavior and does not show this picker. The selected icon is applied immediately by the system and remains under your control throughout the year. Simplified Rows, the link preview choice, and the CarPlay episode-duration choice are also device-specific and do not sync through iCloud. CarPlay keeps the existing podcast or subtitle secondary text and appends a compact total duration only when the stored episode duration is finite and positive. When previews are off, link destinations remain available in the shownotes. Artwork blur is also device-specific and changes the Artwork design, including the blurred Home Screen widgets but not Now Playing; Adaptive Color and Uniform are unchanged. The actual cover hero and widget episode thumbnails remain sharp; the adjustable blur applies to background artwork and frosted content. Increased Contrast or Reduce Transparency can use solid accessibility backgrounds. Widget appearance follows the system's rendering mode.", action: nil, related: ["settings", "player", "chapters", "now-playing-widget", "queue-actions"]),
        .init(id: "menu-bar", title: "Menu bar and keyboard shortcuts", category: .settings,
              aliases: ["keyboard", "shortcut keys", "hardware keyboard", "menu", "Go menu", "Playback menu", "Command", "⌘", "refresh all", "sidebar"],
              summary: "On Mac, and on iPad with a keyboard or trackpad, the menu bar holds the main commands and shows their shortcuts.",
              steps: ["Use the Go menu to switch sections: ⌘1 Queue, ⌘2 Inbox, ⌘3 Library, ⌘4 Search, ⌘5 Downloads, ⌘6 Bookmarks, and ⌘7 Listening History.", "Use the Playback menu to play or pause (⌘P), skip back or forward (⌘← and ⌘→), and move between chapters (⌥⌘← and ⌥⌘→). It also has Playback Speed, Sleep Timer, Add Bookmark (⌘D), and Open Player (⇧⌘P).", "Choose File → Refresh All Podcasts (⌘R) to check every subscribed show for new episodes.", "Choose Settings (⌘,) from the app menu, or Help → Up Next Help (⌘?) to open this guide."],
              example: "While you work in another window of the app, press ⌘D to bookmark the current position without opening the player.",
              options: "Playback commands are available once an episode is loaded; chapter commands need an episode with chapters. In a narrow iPad window without a sidebar, Downloads, Bookmarks, and Listening History open inside Library. iPhone has no menu bar.", action: nil, related: ["player", "settings-playback", "settings"]),
        .init(id: "siri", title: "Siri, Shortcuts, and automations", category: .settings,
              aliases: ["App Intents", "SiriKit", "voice commands", "automation", "shortcut", "Hey Siri", "phrases", "play this episode", "recently played podcasts", "bookmark this", "save for later", "favorite episode", "add podcast to collection", "remove podcast from collection", "open collection"],
              summary: "The Siri & Shortcuts settings page lists actions available on this device and operating system.",
              steps: ["Open Settings → Integrations → Siri & Shortcuts.", "Browse the capabilities shown for your current device.", "In Shortcuts, search for Up Next to add an action to a shortcut or personal automation.", "Start an episode from Up Next when you want Siri to learn that listening choice. Up Next donates the episode and podcast identity only after playback actually starts.", "To use a phrase without the app name, name a shortcut after it, such as “Bookmark this,” and add the Up Next action. Siri runs a shortcut when you say its name."],
              example: "In Shortcuts, choose Add Podcasts to Collection, Remove Podcasts from Collection, or Open Podcast Collection. Collection actions change only personal collection membership; they do not subscribe, unsubscribe, queue, or download.",
              options: "Built-in Siri phrases must include the app name, for example “Up Next bookmark this.” The available actions and Siri phrases vary by platform and OS version. Use the existing capabilities list as the current source of truth. Siri suggestions are controlled by the system and are not guaranteed to appear immediately. Automatic next episodes, interruption recovery, imports, and playback started by Siri or Shortcuts are not treated as new listening choices. Save for Later and Favorite do not queue or play an episode. Collection actions use stable podcast and collection identities; a deleted or unavailable collection returns a safe error instead of broadening the change to the whole library.", action: .siri, related: ["refresh", "settings", "queue-inbox", "collections"]),
        .init(id: "privacy-sync", title: "Sync, privacy, and local data", category: .settings,
              aliases: ["CloudKit", "iCloud", "deleted podcast history", "continue on another device", "Handoff", "resume nearby", "current episode", "playback position", "private feed", "transcript storage", "delete data", "diagnostics", "preparing library", "migration", "sync recovery", "restoring", "new device", "reinstall", "Up Next is empty", "episode not loaded", "startup", "loading", "launch logo", "restoring library", "second device", "restore progress", "progress bar", "new iPad"],
              summary: "Up Next stores library and playback data on your devices and can synchronize supported data through iCloud. Feed refresh and sync are separate; playlist membership repairs happen quietly in the background.",
              steps: ["Review Settings → Data & Storage for storage and maintenance controls.", "Open Settings → iCloud Sync to review sync status. Only User State syncs through iCloud; your library stays on this device and each device fetches podcast details from their feeds.", "For an empty Up Next report, install the build without reinstalling or resetting data. Open Support Diagnostics and capture a snapshot while the queue is empty, then wait for entries to return or at least three minutes and capture again. Review the report preview before copying or sharing it.", "If startup says it cannot access your existing library, leave Up Next installed, choose Copy Diagnostics or Share Diagnostics on that screen, and try again when storage is available. Do not reinstall or reset the app while investigating. If the library's files are gone, Continue with iCloud Data restores your subscriptions and playlists from iCloud; anything that was only on this device stays missing.", "On an established device, the local library opens before iCloud sync and cache maintenance finish, so you can navigate while those tasks continue. A first split-library build may show progress until its durable library is complete. If a genuine opening error remains, use Retry, Copy Diagnostics, or Share Diagnostics; the library is not reset by waiting. Local library opening and iCloud upload are separate.", "Open the iCloud Sync details to review bounded error categories. An aggregate error may have unknown store attribution; a missing import event does not prove that a store is missing.", "If Settings → iCloud Sync offers Stop on Next Launch, read its warning before choosing it."],
              example: "A podcast feed may refresh successfully on one device before its updated library state appears on another device.",
              options: "Deleting a podcast keeps its listening history and statistics. The device you delete it on also keeps a small cover for statistics and share pictures. A device that never had the podcast shows a placeholder instead. When the player is paused, it can prepare the episode and position you last used on another device signed in to the same iCloud account. If you press Play before that position has arrived, Up Next moves on to it within the first minute and offers an undo for large jumps. When two devices have different positions for an episode, Up Next uses the furthest one, unless you went back on purpose. During the first restore, Up Next can load that episode’s feed ahead of other subscriptions. With Handoff enabled and Wi-Fi and Bluetooth on, choose Up Next in the app switcher on a nearby iPhone. The devices must use the same Apple Account. Handoff opens a supported public-feed episode at its saved position. If the receiving device still needs the subscription from iCloud, Up Next waits for it and can fetch the episode before the rest of the library finishes. Press Play when you’re ready. These continuations leave active playback and SharePlay alone. Import complete describes that store's latest import event; it does not guarantee that every store or the account is fully synchronized. An upload failure stays visible on the store row until a later upload succeeds. On a new installation, a status bar at the top shows how much of your library has been restored and whether Up Next is checking iCloud, restoring, loading your podcasts, offline, or waiting for a slow iCloud. Tap it to see Up Next, Podcasts, Episode Lists, Playback Progress and Listening History separately. The percentage appears once the totals from your other device are known. Your saved Up Next list and podcasts can appear before everything else has arrived, and Library, Up Next, playlists and Inbox say they are restoring instead of saying they are empty. Install the current version on your other device too and open it once, so it can share its Up Next list and totals. You can keep using the app meanwhile. Keep it open, because iCloud delivers less while Up Next is in the background. Up Next, podcasts and playback progress come first; bookmarks, listening history and statistics can keep arriving after the status bar has gone. Saved Up Next and playlist entries that are not loaded yet appear in their saved places as rows that cannot be played, moved or removed; other episodes can still be reordered. The Your Library on This Device page in Getting Started uses the same restore status. Choose Start Listening whenever you want to close it. If a playlist still has only saved entries on this device, those rows stay visible after general restore progress ends. Up Next adds playable episodes as their details become available. To sign in to a private feed, open its show in Library. Feeds that are offline or failing never remove anything from the saved queue. Adding, removing, reordering or finishing an episode on any device changes the one saved queue, and devices that are still restoring keep the episodes they have not loaded yet in their saved places. Changing Up Next settings, such as automatic downloads, never changes which episodes are in it. If iCloud is unavailable, Up Next keeps your change on this device and saves it to iCloud later. Playback and listening-history recovery runs quietly in the background; Inbox, Up Next, and the player remain usable. Check Settings → iCloud Sync for a recovery status. Keep Up Next installed while it retries. If recovery remains pending or needs attention, open Support Diagnostics on the iCloud Sync screen and review its local counts, SQLite file sizes, and categorized sync errors. You can copy or share the report if you want to. Diagnostics does not upload automatically. A local repair status does not confirm that CloudKit has exported the change to another device. Support Diagnostics keeps at most two timestamped snapshots and a short in-memory event timeline for the current app session. Its report shows unavailable counts when a query fails. If startup cannot access the existing library, copy or share diagnostics from that screen, keep Up Next installed, and try again when storage is available; do not reinstall or reset while investigating. After this update your library opens as usual. Your listening data is copied to iCloud in the background while Up Next is open, so Statistics can be incomplete for a while. AI transcripts, AI chapters and downloads stay on the device that made them. A device not updated yet keeps its own older data until it updates, and that older data can't overwrite newer changes. If it can't finish, your existing library is unchanged and Retry is safe. A device that has not been updated yet keeps its own older copy until it runs the same step, and that older copy can't overwrite newer changes. Feed and artwork caches are local. Sideloaded or private feed content may be sensitive; protect the device and account used to access it. Sync timing depends on network and Apple services.", action: nil, related: ["player", "downloads", "transcripts", "refresh", "gpodder-sync"]),
        .init(id: "apple-tv", title: "Listen on Apple TV", category: .settings,
              aliases: ["tvOS", "Apple TV", "television", "living room", "Siri Remote", "continue on TV", "search on Apple TV", "browse categories", "sleep timer on TV"],
              summary: "Up Next for Apple TV lets you find and subscribe to podcasts, play your library and shared Up Next list, and sync your position through iCloud.",
              steps: ["On Apple TV, sign in with the same Apple Account you use for Up Next on your other devices, and open Up Next. Subscriptions appear after iCloud has synced.", "Choose Browse for categories, public broadcasters and top podcasts, or Search for a podcast, an episode or a feed address. Open a podcast and choose Add to Library to subscribe on all your devices.", "Choose Up Next to continue the last episode or play from your list. Choose Library for your podcasts, playlists, Latest Episodes, Favorites, Recently Played and Bookmarks.", "Select an episode to play it. Press and hold an episode for Episode Details, Play Next, Add to Up Next, Add to Playlist, Mark as Played or Favorite.", "While an episode plays, use the player's buttons to add a bookmark or set a sleep timer.", "Choose Settings to set playback speed and continuous play for this Apple TV, pick the country used by Browse, turn Reduce tracking in network requests on or off, or refresh feeds."],
              example: "Pause an episode on your iPhone, then open Up Next on Apple TV and choose it under Continue Listening.",
              options: "Apple TV does not offer downloads, transcripts, ad detection, statistics, smart playlists or private feeds that require a username and password. Some long feeds that are split into pages show only the first page. It loads feeds directly and streams audio, so it needs a network connection. Settings changed on Apple TV stay on that Apple TV. Sync timing depends on the network and Apple services.", action: nil, related: ["privacy-sync", "queue-inbox", "subscribe"]),
        .init(id: "vision-pro", title: "Windows on Apple Vision Pro", category: .settings,
              aliases: ["visionOS", "Vision Pro", "widget", "audio clip", "AirPlay", "wall", "window", "floating player", "queue window", "snap"],
              summary: "Keep the player and your queue in their own windows and place them around your room.",
              steps: ["In the Queue section, select Open Queue Window.", "Select the player at the bottom of the main window to open Now Playing in its own window.", "Move a window by its bar. Hold it near a wall or table to snap it there.", "Use the buttons below either window to open the other one or your library.", "To keep Up Next on a wall without a window, add one of its widgets with the visionOS widget gallery.", "Select the scissors in the player to create an audio clip."],
              example: "Snap Now Playing to the wall beside your desk and leave the queue floating next to you.",
              options: "Requires visionOS 26. visionOS decides whether a snapped window returns after a restart. There is no AirPlay button; choose the audio output in Control Center. Handoff and local Spotlight indexing work as on your other devices. CarPlay, Apple Watch and the sharing extension are not part of the Apple Vision Pro app.", action: nil, related: ["player", "playlists"]),
        .init(id: "gpodder-sync", title: "Sync with other podcast apps (gpodder.net)", category: .settings,
              aliases: ["gpodder", "gpodder.net", "mygpo", "AntennaPod", "sync subscriptions", "sync playback", "other podcast apps", "Android", "Linux", "self-hosted", "external sync", "episode actions"],
              summary: "Optionally sync public subscriptions and playback positions with other podcast apps through a gpodder.net-compatible server. It is off by default and separate from iCloud sync.",
              steps: ["Open Settings → Integrations → gpodder.net Sync (under External Services).", "Read what is shared, enter the server address (https://gpodder.net by default), your username and password, then choose Sign In and Enable Sync.", "Review the First Sync list: it shows podcasts that will be added to Up Next and to the server. Choose Merge Subscriptions, or Not Now to decide later. Nothing is removed on either side.", "Turn Sync Subscriptions and Sync Playback Progress on or off independently. Choose Sync Now at any time; Up Next also syncs quietly when it returns to the foreground, at most every 15 minutes.", "If another app unsubscribed from a podcast, it appears under Removed on Server. Choose Keep to add it back on the server, or Remove to delete it from your Library after confirming.", "Choose Disconnect to remove the password and sync records from this device."],
              example: "Subscribe to a show in AntennaPod and it is added to Up Next on the next sync. Pause an episode in Up Next and AntennaPod can resume at the same position, as long as both apps use the same feed and audio file address.",
              options: "This is an optional integration with an external service that you choose; Up Next does not run it and does not need it. Only HTTPS servers are supported. The password is stored in this device's Keychain and sent only to the server you entered. Up Next registers this device with a random identifier, not your device name. Private, premium, and password-protected feeds and their episodes are never shared. Playback sync shares positions from listening after you turn it on; it never downloads, deletes, queues, or starts episodes, and it does not import complete listening history. A position from the server is applied only to an episode already in your library and only when it is newer than the local one; others are kept and retried later. Marking an episode played in another app is not yet applied as played. Problems such as being offline, a wrong password, or a busy server appear quietly on the gpodder.net Sync screen. Self-hosted mygpo servers are expected to work but have not been verified; Nextcloud GPodder Sync is not supported yet. Sync is turned on per device: if several of your Apple devices use the same account, each one can upload the same position once, which other apps treat as a duplicate. Sync runs while Up Next is open, not in the background.", action: nil, related: ["privacy-sync", "subscribe", "network-privacy"]),
        .init(id: "network-privacy", title: "Reduce tracking in network requests", category: .settings,
              aliases: ["tracking protection", "UTM", "click IDs", "network privacy", "feed URL", "signed URL"],
              summary: "Up Next removes recognized tracking parameters from supported requests by default while preserving unknown and access-related URL fields.",
              steps: ["For the app-wide default, open Settings → Privacy and turn Reduce tracking in network requests on or off.", "To use a different choice for one show, open it from Library → Manage Podcast → All Podcast Settings and turn on Use podcast-specific settings.", "In the podcast settings form, turn Reduce tracking in network requests on or off. That choice applies to new feed refresh and audio download requests for this podcast; other shows continue to use the global setting. Resuming or retrying a download uses the latest choice."],
              example: "A feed URL's source identity stays the same; the app cleans only its outgoing request URL when it recognizes tracking parameters. Supported Podtrac audio links are resolved directly to a validated HTTPS publisher address.",
              options: "A podcast-specific choice is available only while Use podcast-specific settings is on. New custom settings begin with the current global choice. Some servers can still identify requests from IP address and timing. Embedded remote images and media in shownotes are blocked. AVFoundation playback and background download redirects have platform limits, and a few podcasts may need their original link. Changing the setting affects new requests; current playback or downloads may continue.", action: nil, related: ["privacy-sync", "subscribe", "downloads", "settings"]),
        .init(id: "spotlight-search", title: "Find your library in Spotlight", category: .settings,
              aliases: ["Core Spotlight", "system search", "local search", "downloaded episode search", "privacy search"],
              summary: "On iPhone, Spotlight can search subscribed shows and downloaded episode titles when local indexing is enabled.",
              steps: ["Open Settings → Privacy.", "Turn on Show my library in Spotlight.", "Search for a subscribed podcast or a downloaded episode in system Spotlight. Selecting a result opens its podcast or episode in Up Next."],
              example: "A downloaded episode title can appear in Spotlight and open its episode details in Up Next.",
              options: "Indexing is optional and local to this device. Private feeds, credential-bearing links, and transcript contents are excluded. Turn the setting off to remove Up Next's Spotlight entries. Search availability and timing depend on the OS.", action: nil, related: ["privacy-sync", "downloads"]),
        .init(id: "people-exploration", title: "Explore credited hosts and guests", category: .discover,
              aliases: ["people", "host", "guest", "podcast:person", "credits", "cross-show people", "on-device people suggestions", "correct a host suggestion"],
              summary: "Publisher-provided people credits can lead to matching episodes. You can also review optional on-device suggestions from episode text.",
              steps: ["Open an episode or podcast that displays publisher credits. Select a credited name to search your library for other episodes with the same stable publisher profile, or with the same name and role from that show.", "To review text-based suggestions, first open Settings → Transcriptions and turn on Suggest people from episode text. On an episode with show notes or a saved transcript, open People & links and choose Suggest from show notes and transcript.", "Review each result marked Unverified. Choose Confirm, Correct to edit its name or role, or Dismiss. Confirmed suggestions remain local to this device and do not replace publisher credits.", "Select a publisher credited name to open matching episodes. Use the external-link button when the publisher provides a profile link."],
              example: "A publisher profile link can connect credits with different name formatting; a name-only credit is matched within its feed and role.",
              options: "Text suggestions are optional and require an available on-device language model. Only show notes and saved transcript text are analyzed after you request suggestions. The feature does not analyze audio, infer who is speaking, upload text, or alter publisher credits. Confirmed suggestions are stored on this device.", action: nil, related: ["subscribe", "player", "transcripts"]),
        .init(id: "live-podcasts", title: "Live episodes and notifications", category: .settings,
              aliases: ["liveItem", "live podcast", "scheduled live podcast", "Listen Live", "notifications", "widgets", "CarPlay", "CarPlay queue", "CarPlay artwork", "text-only CarPlay", "vehicle", "Apple Watch", "Apple Watch volume", "Digital Crown volume", "Watch Now Playing", "iPhone playback", "playback source", "menu bar"],
              summary: "Up Next can surface current and scheduled live items published by subscribed feeds. On Apple Watch, the Now Playing screen can adjust the active audio source's volume with the Digital Crown.",
              steps: ["Subscribe to a podcast that publishes a supported live item.", "Open Playlists and choose LIVE in the toolbar to see current and scheduled live items with the show's cover art.", "Choose Listen Live when a stream is available, or open Live details for the event page, chat, or companion links.", "On Apple Watch, open Now Playing and choose the Apple Watch or iPhone source card. While audio is playing, select Volume and turn the Digital Crown.", "If the iPhone card is unavailable or stale, start the iPhone app and wait for its playback state to sync before controlling it.", "Check podcast and notification settings if you want live updates surfaced."],
              example: "A live item is provided by the show feed; a scheduled live item appears before its start time, while ended or stale broadcasts are omitted.",
              options: "Widgets, CarPlay, Apple Watch, notifications, and SharePlay have different platform and OS availability. The app only shows controls supported by the current build and device. On Apple Watch, open Now Playing to see separate Apple Watch and iPhone source cards. Choose a card to open that source's compact artwork-first player: source selection stays in the navigation bar, Audio Output is the small trailing navigation-bar button, progress and one circular back/play-forward transport row follow, and chapters scroll below. On the Apple Watch playlist, the Ready offline card shows how many episodes are actually stored on the watch, the time left, and a Downloaded only switch; each episode explains whether it is waiting for the iPhone, a permitted network, or storage. In the watch Settings, Keep Offline limits automatic downloads to the next few episodes within the storage limit. The selected source receives transport, chapter, and volume controls, while an unavailable iPhone state remains clearly marked. Apple Watch uses the native system volume control for the selected source. If the system does not expose a route picker, use Apple Watch Control Center or the iPhone output picker. Skip buttons follow the effective seconds or chapter settings for the selected episode. On iPhone, open Settings → Integrations and turn off Show artwork in CarPlay to use text-only CarPlay if artwork causes instability; playback and navigation remain available. The preference applies as CarPlay refreshes or reconnects. In text-only mode, use the Playback actions row below the current episode to open Chapters or Bookmark current position. In CarPlay, open Settings → Appearance to turn on Show episode duration in CarPlay playlists; the current podcast or subtitle secondary text stays in place and known finite positive durations are appended after it. The setting applies when the connected playlist refreshes. Open Playlists to choose a regular or smart playlist and Inbox to review new episodes. If CarPlay connects while Up Next is in the background, Now Playing is available immediately and the library menu appears after the app becomes active. Episode text appears before available covers load. The vehicle sets the maximum number of rows a CarPlay list can display; use Up Next on iPhone to reach items beyond that limit.", action: .section(.queue, title: "Open Up Next"), related: ["refresh", "player", "settings", "queue-inbox", "playlists"]),
        .init(id: "troubleshoot-refresh", title: "An expected episode is missing", category: .help,
              aliases: ["feed did not update", "no new episodes", "refresh error", "authentication", "unchanged feed", "304", "feed GET", "missing episode flow", "Folge fehlt", "keine neuen Folgen"],
              summary: "A successful feed check does not always mean the publisher has published a new item or that it has reached its expected release time.",
              steps: ["Open the podcast and run its manual Refresh action; this performs the direct feed request.", "Open Manage Podcast → Feed Information and compare Last parsed feed, Last successful refresh, Refresh outcome, and any pending episode import. A last checked time alone does not prove that new feed content was downloaded.", "If the result is unchanged, check the publisher's feed and release date. If it is a server, network, or authentication failure, fix that condition and retry. If parsing succeeded but the item is absent, confirm the feed identity and ask the publisher to publish the episode in the feed.", "If the episode is present in the feed but not in Inbox, check its release date and the subscription's Inbox policy; older or undated items can remain in the podcast's Library without entering Inbox."],
              example: "Scheduled refresh is controlled by iOS and may run later than requested. Opening the app does not guarantee every feed will be fetched immediately.",
              options: "A row label such as Possibly Cancelled, Feed Unavailable, Authentication Missing, or Feed Issue summarizes the latest stored status; it does not change the subscription. Open the podcast for its current refresh details and recovery actions. Servers can be offline, require updated authentication, or report that a feed is unchanged. Refresh All may avoid downloading an unchanged feed body; a single manual refresh requests the feed directly.", action: .section(.library, title: "Open Library"), related: ["refresh", "subscribe", "private-feed-authentication"]),
        .init(id: "private-feed-authentication", title: "Fix podcast authentication", category: .help,
              aliases: ["private podcast", "HTTP Basic", "username", "password", "login required", "credentials", "Fix Authentication", "Enter credentials", "Sign in again", "Retry credential access", "Waiting for authentication", "Bearer token"],
              summary: "Repair access to a subscribed private podcast without changing its feed address or removing it from your Library.",
              steps: ["Open the podcast from Library. If its saved access is missing, rejected, expired, revoked, or unavailable, choose Enter credentials, Sign in again, or Retry credential access on the warning. You can also use the podcast's Library context menu or Podcast Detail → Manage Podcast.", "Enter the username and password requested by the feed, or update its private RSS link or access token in Podcast Settings.", "Up Next checks the credentials against the feed before replacing saved access. Correct credentials close the form and start a refresh; cached episodes remain available while a protected feed waits for authentication."],
              example: "A podcast may keep its episodes and listening history while waiting for credentials on a device that does not have the device-only Keychain item.",
              options: "Credentials are stored in the device Keychain. They are not included in feed URLs, CloudKit subscription records, logs, or exports. A new device may ask for credentials again. Network failures can be temporary; retry when the server is available. A server rejection requires updated credentials.", action: .section(.library, title: "Open Library"), related: ["subscribe", "refresh", "privacy-sync", "troubleshoot-refresh"]),
        .init(id: "troubleshoot-transcript", title: "A transcript or chapter is missing", category: .help,
              aliases: ["no transcript", "no chapters", "transcription unavailable", "language", "speech model", "download transcript", "timing", "highlighting"],
              summary: "Transcript and chapter availability depends on the publisher, media metadata, language, and device support.",
              steps: ["Check the episode detail and full player for Transcript or Chapters.", "If no transcript is available, choose Transcript in the player to open the transcript sheet, or choose Open full transcript on the inline transcript card; the card itself only shows captions or a status such as Creating transcript…. Choose Download episode when prompted; after the file is available, choose Transcribe full episode for a complete transcript or Transcribe as you listen for playhead-following partial coverage.", "Use the visible cancel or Retry control if a transcription is queued, preparing a speech model, analyzing, saving, or has failed. Full transcription continues through dismissal of the transcript sheet.", "If live transcription says playback is still using the streamed version, restart from the downloaded copy or let the player switch to it before trying again.", "If a passage stays without captions, play it again. If live transcription stops with a message, the message names the cause, such as the speech model or the media format; fix that and choose Transcribe as you listen again. Captions saved from an earlier download of the same episode are replaced automatically after it is downloaded again."],
              example: "A publisher may provide chapters but no transcript, or a transcript without chapter markers.",
              options: "Speech transcription requires local media and a Speech framework locale/model supported by the device. Apple Intelligence is only needed for generated chapters, not the full transcript. If text is visible but highlighting pauses, you can keep reading, searching, or copying. Some passages have no matching audio or word timing. Specific messages distinguish missing media, playback mismatch, unsupported locale, missing model, invalid format, changed media, and analyzer failure. Generated text can take time and may need correction.", action: nil, related: ["transcripts", "chapters", "downloads"])
    ]

    static func topic(id: String) -> UserGuideTopic? { topics.first { $0.id == id } }
}

struct SettingsHelpView: View {
    @State private var searchText = ""

    private var searchResults: [UserGuideTopic] {
        let scoredTopics = UserGuideRegistry.topics.compactMap { topic in
            topic.searchScore(for: searchText).map { (topic, $0) }
        }
        return scoredTopics.sorted { lhs, rhs in
            lhs.1 == rhs.1 ? lhs.0.title.localizedStandardCompare(rhs.0.title) == .orderedAscending : lhs.1 > rhs.1
        }.map(\.0)
    }

    var body: some View {
        List {
            if searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Section {
                    NavigationLink {
                        UserGuideArticleView(topic: UserGuideRegistry.topic(id: "first-listen")!)
                    } label: {
                        GuideHomeRow(title: "Getting started", summary: "Follow the shortest path from finding a show to playing an episode.", symbol: "sparkles")
                    }
                } header: { Text("Start here") }
                Section("Browse by topic") {
                    ForEach(UserGuideCategory.allCases) { category in
                        // View-based on purpose: this screen is itself pushed by a view-based
                        // link, and a value link here lands underneath it in the Settings stack.
                        NavigationLink {
                            UserGuideCategoryView(category: category, searchText: $searchText)
                        } label: {
                            GuideHomeRow(title: category.rawValue, summary: categorySummary(for: category), symbol: category.symbol)
                        }
                    }
                }
            } else if searchResults.isEmpty {
                ContentUnavailableView("No guide topics found", systemImage: "magnifyingglass", description: Text("Try a screen name or action such as queue, speed, or download."))
                    .listRowBackground(Color.clear)
            } else {
                Section("Search results") {
                    ForEach(searchResults) { topic in
                        GuideTopicRow(topic: topic)
                    }
                }
            }
        }
        .listStyle(.automatic)
        .searchable(text: $searchText, prompt: "Search the guide")
        .navigationTitle("Using Up Next")
        .platformInlineNavigationTitle()
    }

    private func categorySummary(for category: UserGuideCategory) -> String {
        let count = UserGuideRegistry.topics.lazy.filter { $0.category == category }.count
        return String(count) + " guide topic" + (count == 1 ? "" : "s")
    }
}

private struct UserGuideCategoryView: View {
    let category: UserGuideCategory
    @Binding var searchText: String

    private var topics: [UserGuideTopic] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return UserGuideRegistry.topics.filter { $0.category == category && (query.isEmpty || $0.searchScore(for: query) != nil) }
            .sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
    }

    var body: some View {
        List {
            Section {
                ForEach(topics) { topic in
                    GuideTopicRow(topic: topic)
                }
            } header: {
                Label(category.rawValue, systemImage: category.symbol)
            }
        }
        .listStyle(.automatic)
        .searchable(text: $searchText, prompt: "Search this category")
        .navigationTitle(category.rawValue)
        .platformInlineNavigationTitle()
    }
}

private struct GuideHomeRow: View {
    let title: String
    let summary: String
    let symbol: String

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                Text(summary).font(.subheadline).foregroundStyle(.secondary)
            }
        } icon: {
            Image(systemName: symbol).symbolRenderingMode(.hierarchical).foregroundStyle(.tint)
        }
        .padding(.vertical, 4)
    }
}

private struct GuideTopicRow: View {
    let topic: UserGuideTopic

    var body: some View {
        NavigationLink {
            UserGuideArticleView(topic: topic)
        } label: {
            VStack(alignment: .leading, spacing: 3) {
                Text(topic.title).foregroundStyle(.primary)
                Text(topic.summary).font(.subheadline).foregroundStyle(.secondary).lineLimit(3)
                Text(topic.category.rawValue).font(.caption).foregroundStyle(.tertiary)
            }
            .padding(.vertical, 4)
        }
    }
}

private extension UserGuideTopic {
    func searchScore(for query: String) -> Int? {
        let tokens = query.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
            .split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).map(String.init)
        guard tokens.isEmpty == false else { return nil }
        let title = self.title.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        let aliases = aliases.map { $0.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current) }
        let body = searchableText.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: .current)
        guard tokens.allSatisfy({ token in title.contains(token) || aliases.contains(where: { $0.contains(token) }) || body.contains(token) }) else { return nil }
        return tokens.reduce(0) { score, token in
            if title.contains(token) { return score + 100 }
            if aliases.contains(where: { $0.contains(token) }) { return score + 60 }
            return score + 10
        }
    }
}

private struct UserGuideArticleView: View {
    @Environment(\.userGuideNavigation) private var navigation
    let topic: UserGuideTopic

    var body: some View {
        List {
            Section("What it does") { Text(topic.summary) }
            Section("Where to find it") { Text(entryPoint) }
            if topic.id == "headphone-controls" {
                Section("Common headphone gestures") {
                    Text("AirPods with stem controls, AirPods Max, and EarPods use these common media gestures. Exact behavior depends on your device and settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Label {
                        Text("1 press · Play or pause")
                    } icon: {
                        Image(systemName: "playpause.fill").foregroundStyle(.green)
                    }
                    Label {
                        Text("2 presses · Forward")
                    } icon: {
                        Image(systemName: "forward.end.fill").foregroundStyle(.blue)
                    }
                    Label {
                        Text("3 presses · Back")
                    } icon: {
                        Image(systemName: "backward.end.fill").foregroundStyle(.orange)
                    }
                }
            }
            Section("Steps") {
                ForEach(Array(topic.steps.enumerated()), id: \.offset) { index, step in
                    LabeledContent("\(index + 1)", value: step)
                }
            }
            Section("Example") { Text(topic.example) }
            if topic.id == "refresh" || topic.id == "troubleshoot-refresh" {
                Section("How Up Next checks for new episodes") {
                    RefreshGuideDiagram()
                }
            }
            Section("Options and availability") { Text(topic.options) }
            if let action = topic.action {
                Section {
                    switch action {
                    case .section(let section, let title):
                        Button {
                            navigation?.select(section)
                        } label: {
                            Label(title, systemImage: "arrow.up.right.circle")
                        }
                    case .siri:
                    NavigationLink {
                        SiriShortcutsGuideView()
                        } label: {
                            Label("Open Siri & Shortcuts guide", systemImage: "arrow.up.forward.app")
                        }
                    case .player:
                        Button {
                            Player.shared.isPlayerSheetPresented = true
                        } label: {
                            Label("Open Player", systemImage: "play.circle")
                        }
                    }
                } header: { Text("Try it") }
            }
            let relatedTopics = topic.related.compactMap(UserGuideRegistry.topic)
            if relatedTopics.isEmpty == false {
                Section("Related topics") {
                    ForEach(relatedTopics) { related in
                        NavigationLink {
                            UserGuideArticleView(topic: related)
                        } label: {
                            Text(related.title)
                        }
                    }
                }
            }
        }
        .navigationTitle(topic.title)
        .platformInlineNavigationTitle()
    }

    private var entryPoint: String {
        if topic.id == "headphone-controls" {
            return String(localized: "On iPhone: Settings → Playback → Skip Controls.")
        }
        return switch topic.action {
        case .section(_, let title): title
        case .siri: "Settings → Integrations → Siri & Shortcuts, or search for Up Next in Shortcuts."
        case .player: "Tap the mini player or open an episode."
        case nil: "Open the relevant episode, player, podcast, or Settings page described above."
        }
    }

}

private struct RefreshGuideDiagram: View {
    private let paths: [(String, String)] = [
        ("Refresh one show", "Use a direct GET and parse the feed now."),
        ("Refresh all shows", "Check eligible feeds for changes first; GET and import only when needed."),
        ("Expected release", "Check the due show, then fetch it when due even if the quick check is unchanged."),
        ("Scheduled refresh", "Work through a limited set when iOS grants time."),
        ("Add or import a feed", "Fetch and validate its feed content."),
        ("Shortcut: Refresh podcasts", "Ask the app for a refresh opportunity; iOS still controls when background work runs.")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Refresh paths work differently")
                .font(.subheadline.weight(.semibold))
            ForEach(Array(paths.enumerated()), id: \.offset) { index, path in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(index + 1)")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .frame(width: 22, height: 22)
                        .background(.tint, in: Circle())
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(path.0).font(.subheadline.weight(.medium))
                        Text(path.1).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            Text("Missing episode? Refresh the show directly → check Feed Information → if unchanged, check the publisher's feed and release date → if failed, fix network or credentials and retry → if parsed but absent, contact the publisher. Scheduled work has no guaranteed interval.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.top, 4)
        }
        .padding(.vertical, 4)
        .accessibilityElement(children: .contain)
    }
}

private struct UserGuideNavigationKey: EnvironmentKey {
    static let defaultValue: AppNavigationModel? = nil
}

extension EnvironmentValues {
    var userGuideNavigation: AppNavigationModel? {
        get { self[UserGuideNavigationKey.self] }
        set { self[UserGuideNavigationKey.self] = newValue }
    }
}
