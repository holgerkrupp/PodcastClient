//
//  EpisodeFeedValues.swift
//  Raul
//
//  Plain values describing what a feed offers. Kept apart from the `Episode`
//  model because the Apple TV app uses them without the library store.
//
import Foundation

struct ExternalFile: Codable, Hashable, Sendable {
    
    enum FileType: String, Codable, Sendable{
        case transcript, chapter, image
    }
    
    let url:String
    let category:FileType?
    let source:String?
    let fileType:String?
}

enum EpisodeType: String, Codable{
    case full, trailer, bonus, unknown
}

enum EpisodeMedia {
    struct AlternateVideo: Hashable {
        let url: URL
        let mimeType: String?
        let title: String?
    }

    static func isUnsupportedOggVorbis(url: URL?, mimeType: String?) -> Bool {
        if let mimeType = mimeType?.lowercased() {
            if mimeType.contains("ogg") || mimeType.contains("vorbis") {
                return true
            }
        }

        switch url?.pathExtension.lowercased() {
        case "ogg", "oga":
            return true
        default:
            return false
        }
    }

    static func isVideo(url: URL?, mimeType: String?) -> Bool {
        if let mimeType = mimeType?.lowercased() {
            if mimeType.hasPrefix("video/") {
                return true
            }

            if mimeType.contains("mpegurl") || mimeType.contains("vnd.apple.mpegurl") {
                return true
            }
        }

        let pathExtension = url?.pathExtension.lowercased()
        return pathExtension == "mp4" || pathExtension == "m3u8"
    }

    static func isPlayable(url: URL?, mimeType: String?) -> Bool {
        if isUnsupportedOggVorbis(url: url, mimeType: mimeType) {
            return false
        }

        if let mimeType = mimeType?.lowercased() {
            if mimeType.hasPrefix("audio/") || mimeType.hasPrefix("video/") {
                return true
            }

            if mimeType.contains("mpegurl") || mimeType.contains("vnd.apple.mpegurl") {
                return true
            }
        }

        guard let pathExtension = url?.pathExtension.lowercased(),
              pathExtension.isEmpty == false else {
            return false
        }

        let playableExtensions: Set<String> = [
            "aac", "aif", "aiff", "flac", "m4a", "m4v", "m3u8", "mov",
            "mp3", "mp4", "opus", "wav"
        ]
        return playableExtensions.contains(pathExtension)
    }

    static func isImage(url: URL?, mimeType: String?) -> Bool {
        if let mimeType = mimeType?.lowercased(), mimeType.hasPrefix("image/") {
            return true
        }

        guard let pathExtension = url?.pathExtension.lowercased(),
              pathExtension.isEmpty == false else {
            return false
        }

        let imageExtensions: Set<String> = ["avif", "gif", "heic", "jpeg", "jpg", "png", "webp"]
        return imageExtensions.contains(pathExtension)
    }

    static func playableEnclosure(from enclosures: [[String: Any]]?) -> [String: Any]? {
        enclosures?.first { enclosure in
            let url = (enclosure["url"] as? String).flatMap(URL.init(string:))
            let mimeType = enclosure["type"] as? String
            return isPlayable(url: url, mimeType: mimeType)
        }
    }

    static func imageEnclosure(from enclosures: [[String: Any]]?) -> [String: Any]? {
        enclosures?.first { enclosure in
            let url = (enclosure["url"] as? String).flatMap(URL.init(string:))
            let mimeType = enclosure["type"] as? String
            return isImage(url: url, mimeType: mimeType)
        }
    }

    static func alternateVideo(from optionalTags: PodcastNamespaceOptionalTags?) -> AlternateVideo? {
        optionalTags?.alternateEnclosure?
            .compactMap { node -> AlternateVideo? in
                let mimeType = node.attributes["type"] ?? node.attributes["contentType"]
                let sourceURLString = node.children
                    .first { localName(from: $0.name) == "source" }?
                    .attributes["uri"]
                    ?? node.attributes["url"]
                    ?? node.attributes["uri"]

                guard let sourceURLString,
                      let url = URL(string: sourceURLString),
                      isVideo(url: url, mimeType: mimeType) else {
                    return nil
                }

                return AlternateVideo(
                    url: url,
                    mimeType: mimeType,
                    title: node.attributes["title"]
                )
            }
            .first
    }

    private static func localName(from qualifiedName: String) -> String {
        if let separatorIndex = qualifiedName.firstIndex(of: ":") {
            return String(qualifiedName[qualifiedName.index(after: separatorIndex)...])
        }
        return qualifiedName
    }
}
