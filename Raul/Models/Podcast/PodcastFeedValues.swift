//
//  PodcastFeedValues.swift
//  Raul
//
//  Plain values describing what a feed declares about a podcast. Kept apart
//  from the `Podcast` model because the Apple TV app uses them without it.
//
import Foundation

struct FundingInfo: Codable, Hashable, Identifiable {
    var id = UUID()
    
    var url: URL
    var label: String
}

struct SocialInfo: Codable, Hashable, Identifiable {
    var id = UUID()
    
    // Required
    var url: URL           // maps from "uri"
    var socialprotocol: String  // maps from "protocol"
    
    // Optional
    var accountId: String?
    var accountURL: URL?   // maps from "accountUrl"
    var priority: Int?

    private enum CodingKeys: String, CodingKey {
        case url = "uri"
        case socialprotocol = "protocol"
        case accountId
        case accountURL = "accountUrl"
        case priority
    }

    init(id: UUID = UUID(), url: URL, socialprotocol: String, accountId: String? = nil, accountURL: URL? = nil, priority: Int? = nil) {
        self.id = id
        self.url = url
        self.socialprotocol = socialprotocol
        self.accountId = accountId
        self.accountURL = accountURL
        self.priority = priority
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        // Required fields
        self.url = try container.decode(URL.self, forKey: .url)
        self.socialprotocol = try container.decode(String.self, forKey: .socialprotocol)
        // Optional fields
        self.accountId = try container.decodeIfPresent(String.self, forKey: .accountId)
        self.accountURL = try container.decodeIfPresent(URL.self, forKey: .accountURL)
        self.priority = try container.decodeIfPresent(Int.self, forKey: .priority)
        // Generate a UUID if not present (not decoded from payload)
        self.id = UUID()
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(url, forKey: .url)
        try container.encode(socialprotocol, forKey: .socialprotocol)
        try container.encodeIfPresent(accountId, forKey: .accountId)
        try container.encodeIfPresent(accountURL, forKey: .accountURL)
        try container.encodeIfPresent(priority, forKey: .priority)
    }
}

struct PersonInfo: Codable, Hashable, Identifiable {
    var id = UUID()
    var name: String
    var role: String?
    var href: URL?
    var img: URL?
}

struct PodcastAlternativeFeed: Codable, Hashable, Identifiable, Sendable {
    var id: URL { url }

    var url: URL
    var title: String?
    var type: String?

    var displayTitle: String {
        if let title, title.isEmpty == false {
            return title
        }

        return url.absoluteString.removingPercentEncoding ?? url.absoluteString
    }
}
