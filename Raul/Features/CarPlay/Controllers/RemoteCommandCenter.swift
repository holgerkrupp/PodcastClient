//
//  RemoteCommandCenter.swift
//  Raul
//
//  Created by Holger Krupp on 18.07.25.
//

import Foundation
import MediaPlayer

@MainActor
class RemoteCommandCenter {
    static let shared = RemoteCommandCenter()
    private(set) static var didInitialize = false
    let player: Player = Player.shared
    var settingLockScreenScrubbing: Bool = false
    let RCC = MPRemoteCommandCenter.shared()
    private let supportedPlaybackRates: [NSNumber] = [0.5, 1.0, 1.5, 2.0, 2.5, 3.0].map(NSNumber.init(value:))

    private var hasPlayableEpisode: Bool {
        player.currentEpisode != nil && player.currentEpisodeURL != nil
    }
    
    private init() {
        Task { @MainActor in
            guard let container = await ModelContainerManager.shared
                .prepareContainerForExternalEntryPoint() else { return }
            settingLockScreenScrubbing = await PodcastSettingsModelActor(modelContainer: container)
                .getLockScreenSliderEnable()
            updateCommandAvailability()
        }
        
        
        RCC.bookmarkCommand.isEnabled = false
        RCC.bookmarkCommand.addTarget { _ in
            guard self.hasPlayableEpisode else { return .commandFailed }
            Task { @MainActor in
                try? await self.player.createBookmark()
            }
            return .success
        }

        RCC.playCommand.addTarget { _ in
            CarPlayDiagnostics.noteCommand("play")
            guard self.hasPlayableEpisode, self.player.isPlaying == false else {
                return .commandFailed
            }
            self.player.play()
            return .success
        }
        
        
        
        // Add handler for Pause Command
        RCC.pauseCommand.addTarget { _ in
            CarPlayDiagnostics.noteCommand("pause")
            guard self.hasPlayableEpisode, self.player.isPlaying else {
                return .commandFailed
            }
            self.player.pause()
            return .success
        }

        RCC.changePlaybackRateCommand.supportedPlaybackRates = supportedPlaybackRates
        RCC.changePlaybackRateCommand.addTarget { event in
            guard let event = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            guard self.hasPlayableEpisode else { return .commandFailed }
            CarPlayDiagnostics.noteCommand("rate")
            self.player.setRate(event.playbackRate)
            return .success
        }
        
        RCC.skipForwardCommand.addTarget { _ in
            CarPlayDiagnostics.noteCommand("skipForward")
            guard self.hasPlayableEpisode,
                  self.player.remoteSkipForwardUsesChapter == false else {
                return .commandFailed
            }
            self.player.remoteSkipForward()
            return.success
        }
        RCC.skipForwardCommand.preferredIntervals = [NSNumber(value: player.skipForwardStep.rawValue)]
        
        
        // <<
        RCC.skipBackwardCommand.addTarget { _ in
            CarPlayDiagnostics.noteCommand("skipBack")
            guard self.hasPlayableEpisode,
                  self.player.remoteSkipBackUsesChapter == false else {
                return .commandFailed
            }
            self.player.remoteSkipBack()
            return.success
        }
        
        RCC.skipBackwardCommand.preferredIntervals = [NSNumber(value: player.skipBackStep.rawValue)]
        
        
        RCC.changePlaybackPositionCommand.addTarget { event in
            CarPlayDiagnostics.noteCommand("seek")
                guard self.hasPlayableEpisode else { return .commandFailed }
                if let event = event as? MPChangePlaybackPositionCommandEvent {
                    Task{
                        let time = CMTime(seconds: event.positionTime, preferredTimescale: 1000000).seconds
                        await self.player.jumpTo(time: time)
                        
                    }
                    return .success
                }
            
            return .commandFailed
        }
        
        RCC.nextTrackCommand.addTarget { _ in
            CarPlayDiagnostics.noteCommand("nextTrack")
            guard self.hasPlayableEpisode,
                  self.player.remoteSkipForwardUsesChapter else {
                return .commandFailed
            }
            self.player.remoteSkipForward()
            return .success
        }
        
        RCC.previousTrackCommand.addTarget { _ in
            CarPlayDiagnostics.noteCommand("previousTrack")
            guard self.hasPlayableEpisode,
                  self.player.remoteSkipBackUsesChapter else {
                return .commandFailed
            }
            self.player.remoteSkipBack()
            return .success
        }

        updateSkipIntervals()
        Self.didInitialize = true
        updateCommandAvailability()

    }
    
    func updateLockScreenScrubbableState(_ isEnabled: Bool) {
        settingLockScreenScrubbing = isEnabled
        updateCommandAvailability()
    }

    func updateSkipIntervals() {
        let forwardUsesChapter = player.remoteSkipForwardUsesChapter
        let backwardUsesChapter = player.remoteSkipBackUsesChapter

        RCC.skipForwardCommand.isEnabled = forwardUsesChapter == false
        RCC.nextTrackCommand.isEnabled = forwardUsesChapter
        RCC.skipForwardCommand.preferredIntervals = [NSNumber(value: player.skipForwardStep.rawValue)]

        RCC.skipBackwardCommand.isEnabled = backwardUsesChapter == false
        RCC.previousTrackCommand.isEnabled = backwardUsesChapter
        RCC.skipBackwardCommand.preferredIntervals = [NSNumber(value: player.skipBackStep.rawValue)]

        updateCommandAvailability()
    }

    /// Keep system controls honest while the app is cold, paused, or between
    /// episode loads. Disabled commands prevent macOS/CarPlay from reporting a
    /// successful action when Player has no installed media item to act on.
    func updateCommandAvailability() {
        let hasEpisode = hasPlayableEpisode
        RCC.bookmarkCommand.isEnabled = hasEpisode
        RCC.playCommand.isEnabled = hasEpisode && player.isPlaying == false
        RCC.pauseCommand.isEnabled = hasEpisode && player.isPlaying
        RCC.changePlaybackRateCommand.isEnabled = hasEpisode
        RCC.changePlaybackPositionCommand.isEnabled = hasEpisode && settingLockScreenScrubbing

        let usesForwardChapter = player.remoteSkipForwardUsesChapter
        let usesBackwardChapter = player.remoteSkipBackUsesChapter
        RCC.skipForwardCommand.isEnabled = hasEpisode && usesForwardChapter == false
        RCC.nextTrackCommand.isEnabled = hasEpisode && usesForwardChapter
        RCC.skipBackwardCommand.isEnabled = hasEpisode && usesBackwardChapter == false
        RCC.previousTrackCommand.isEnabled = hasEpisode && usesBackwardChapter
    }
}
