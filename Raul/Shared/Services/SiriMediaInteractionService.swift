import CryptoKit
import Foundation

enum PlaybackRequestOrigin: Sendable, Equatable {
    case userInitiated
    case automatic
    case restoration
    case interruptionRecovery
    case siri
    case synchronization
    case sharePlay
}

struct SiriMediaPlaybackSnapshot: Sendable, Equatable {
    let episodeIdentifier: String
    let episodeTitle: String
    let podcastIdentifier: String?
    let podcastTitle: String?
    let podcastAuthor: String?
    let artworkData: Data?
    let resumePlayback: Bool
    let playbackSpeed: Double
    let interactionGeneration: UInt64
}

enum SiriMediaIdentifier {
    static func episode(forStableIdentityKey key: String) -> String {
        opaqueIdentifier(prefix: "episode", value: key)
    }

    static func podcast(forStableIdentityKey key: String) -> String {
        opaqueIdentifier(prefix: "podcast", value: key)
    }

    private static func opaqueIdentifier(prefix: String, value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(prefix)-\(digest)"
    }
}

struct SiriMediaDonationKey: Hashable, Sendable {
    let episodeIdentifier: String
    let interactionGeneration: UInt64
}

struct SiriMediaDonationGate: Sendable {
    private var lastDonatedKey: SiriMediaDonationKey?

    mutating func reserve(_ snapshot: SiriMediaPlaybackSnapshot) -> Bool {
        let key = SiriMediaDonationKey(
            episodeIdentifier: snapshot.episodeIdentifier,
            interactionGeneration: snapshot.interactionGeneration
        )
        guard lastDonatedKey != key else { return false }
        lastDonatedKey = key
        return true
    }
}

@MainActor
protocol SiriMediaInteractionDonating: AnyObject {
    func donate(snapshot: SiriMediaPlaybackSnapshot)
}

@MainActor
final class SiriMediaInteractionDonationCoordinator {
    private var gate = SiriMediaDonationGate()
    private let donator: any SiriMediaInteractionDonating

    init(donator: any SiriMediaInteractionDonating) {
        self.donator = donator
    }

    func donateIfNeeded(_ snapshot: SiriMediaPlaybackSnapshot) {
        guard gate.reserve(snapshot) else { return }
        donator.donate(snapshot: snapshot)
    }
}

#if os(iOS)
import Intents

@MainActor
enum SiriMediaInteractionIntentFactory {
    static func makeIntent(snapshot: SiriMediaPlaybackSnapshot) -> INPlayMediaIntent {
        let artwork = snapshot.artworkData.map(INImage.init(imageData:))
        let episode = INMediaItem(
            identifier: snapshot.episodeIdentifier,
            title: snapshot.episodeTitle,
            type: .podcastEpisode,
            artwork: artwork,
            artist: snapshot.podcastTitle
        )
        let show = snapshot.podcastIdentifier.flatMap { identifier in
            snapshot.podcastTitle.map {
                INMediaItem(
                    identifier: identifier,
                    title: $0,
                    type: .podcastShow,
                    artwork: artwork,
                    artist: snapshot.podcastAuthor
                )
            }
        }

        return INPlayMediaIntent(
            mediaItems: [episode],
            mediaContainer: show,
            playShuffled: false,
            playbackRepeatMode: .none,
            resumePlayback: snapshot.resumePlayback,
            playbackQueueLocation: .now,
            playbackSpeed: snapshot.playbackSpeed,
            mediaSearch: nil
        )
    }
}

@MainActor
final class SiriMediaInteractionDonationService: SiriMediaInteractionDonating {
    static let shared = SiriMediaInteractionDonationService()

    private init() {}

    func donate(snapshot: SiriMediaPlaybackSnapshot) {
        let interaction = INInteraction(
            intent: SiriMediaInteractionIntentFactory.makeIntent(snapshot: snapshot),
            response: nil
        )
        interaction.direction = .outgoing
        interaction.groupIdentifier = "siri-media-recent-playback"
        interaction.donate { error in
            guard error != nil else { return }
            Task { @MainActor in
                AppDiagnostics.log("siri_media_interaction_donation_failed")
            }
        }
    }
}

#if !WIDGET_EXTENSION
@MainActor
final class SiriPlayMediaIntentHandler: NSObject, @preconcurrency INPlayMediaIntentHandling {
    func handle(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        Task { @MainActor in
            guard let identifier = intent.mediaItems?.first?.identifier
                    ?? intent.mediaContainer?.identifier else {
                completion(INPlayMediaIntentResponse(code: .failureUnknownMediaType, userActivity: nil))
                return
            }

            do {
                let episodeURLString: String?
                if identifier.hasPrefix("episode-") {
                    episodeURLString = try await LibraryEntityLookup.episodeURL(
                        forSiriMediaIdentifier: identifier
                    )
                } else if identifier.hasPrefix("podcast-") {
                    episodeURLString = try await LibraryEntityLookup.episodeURL(
                        forSiriPodcastIdentifier: identifier
                    )
                } else {
                    episodeURLString = nil
                }

                guard let episodeURLString, let episodeURL = URL(string: episodeURLString) else {
                    completion(INPlayMediaIntentResponse(code: .failureUnknownMediaType, userActivity: nil))
                    return
                }

                _ = try await preparedIntentModelContainer()
                await Player.shared.playEpisode(
                    episodeURL,
                    playDirectly: false,
                    playbackOrigin: .siri,
                    skipProtectionBehavior: .ignore
                )
                Player.shared.play(origin: .siri)
                let succeeded = Player.shared.currentEpisodeURL == episodeURL
                completion(
                    INPlayMediaIntentResponse(
                        code: succeeded ? .success : .failure,
                        userActivity: nil
                    )
                )
            } catch {
                completion(INPlayMediaIntentResponse(code: .failure, userActivity: nil))
            }
        }
    }

    func confirm(intent: INPlayMediaIntent, completion: @escaping (INPlayMediaIntentResponse) -> Void) {
        let hasMedia = intent.mediaItems?.isEmpty == false || intent.mediaContainer != nil
        completion(
            INPlayMediaIntentResponse(
                code: hasMedia ? .ready : .failureUnknownMediaType,
                userActivity: nil
            )
        )
    }
}
#endif
#else
@MainActor
final class SiriMediaInteractionDonationService: SiriMediaInteractionDonating {
    static let shared = SiriMediaInteractionDonationService()
    private init() {}
    func donate(snapshot: SiriMediaPlaybackSnapshot) {}
}
#endif
