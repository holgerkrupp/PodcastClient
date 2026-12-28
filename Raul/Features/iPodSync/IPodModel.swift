//
//  IPodModel.swift
//
//  Which iPod is connected and what its database format needs.
//

import Foundation

struct IPodArtworkFormat: Equatable, Sendable {
    let id: Int
    let edge: Int
}

enum IPodModel: String, CaseIterable, Codable, Sendable, Identifiable {
    case firstToFourthGeneration
    case photo
    case mini
    case video
    case classic
    case nano1, nano2, nano3, nano4, nano5, nano6, nano7
    case shuffle1, shuffle2, shuffle3, shuffle4

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .firstToFourthGeneration: String(localized: "iPod (1st–4th generation)")
        case .photo: String(localized: "iPod photo")
        case .mini: String(localized: "iPod mini")
        case .video: String(localized: "iPod (5th generation, video)")
        case .classic: String(localized: "iPod classic")
        case .nano1: String(localized: "iPod nano (1st generation)")
        case .nano2: String(localized: "iPod nano (2nd generation)")
        case .nano3: String(localized: "iPod nano (3rd generation)")
        case .nano4: String(localized: "iPod nano (4th generation)")
        case .nano5: String(localized: "iPod nano (5th generation)")
        case .nano6: String(localized: "iPod nano (6th generation)")
        case .nano7: String(localized: "iPod nano (7th generation)")
        case .shuffle1: String(localized: "iPod shuffle (1st generation)")
        case .shuffle2: String(localized: "iPod shuffle (2nd generation)")
        case .shuffle3: String(localized: "iPod shuffle (3rd generation)")
        case .shuffle4: String(localized: "iPod shuffle (4th generation)")
        }
    }

    /// The nano 5th–7th generation use a signed, compressed database (and
    /// SQLite files) that Up Next does not write. Writing the old format would
    /// leave the iPod showing an empty library.
    var isSupported: Bool {
        switch self {
        case .nano5, .nano6, .nano7: false
        default: true
        }
    }

    var needsHash58: Bool {
        switch self {
        case .classic, .nano3, .nano4: true
        default: false
        }
    }

    var isShuffle: Bool {
        switch self {
        case .shuffle1, .shuffle2, .shuffle3, .shuffle4: true
        default: false
        }
    }

    var artworkFormats: [IPodArtworkFormat] {
        switch self {
        case .photo:
            [.init(id: 1017, edge: 56), .init(id: 1016, edge: 140)]
        case .nano1, .nano2:
            [.init(id: 1031, edge: 42), .init(id: 1027, edge: 100)]
        case .video:
            [.init(id: 1028, edge: 100), .init(id: 1029, edge: 200)]
        case .classic, .nano3:
            [.init(id: 1061, edge: 56), .init(id: 1055, edge: 128),
             .init(id: 1068, edge: 128), .init(id: 1060, edge: 320)]
        case .nano4:
            [.init(id: 1055, edge: 128), .init(id: 1068, edge: 128), .init(id: 1071, edge: 240),
             .init(id: 1074, edge: 50), .init(id: 1078, edge: 80), .init(id: 1084, edge: 240)]
        default:
            []
        }
    }

    /// Apple's USB product IDs for iPods in disk mode. This is how the model is
    /// recognised: newer iPods often leave `SysInfo` empty.
    static func usbProductID(_ productID: Int) -> IPodModel? {
        switch productID {
        case 0x1201, 0x1202, 0x1203: .firstToFourthGeneration
        case 0x1204: .photo
        case 0x1205: .mini
        case 0x1209: .video
        case 0x120A: .nano1
        case 0x1260: .nano2
        case 0x1261: .classic
        case 0x1262: .nano3
        case 0x1263: .nano4
        case 0x1265: .nano5
        case 0x1266: .nano6
        case 0x1267: .nano7
        case 0x1300: .shuffle1
        case 0x1301: .shuffle2
        case 0x1302: .shuffle3
        case 0x1303: .shuffle4
        default: nil
        }
    }

    /// Parses `iPod_Control/Device/SysInfo` lines such as `ModelNumStr: xA446`.
    static func sysInfoValues(_ text: String) -> [String: String] {
        var values: [String: String] = [:]
        for line in text.split(whereSeparator: \.isNewline) {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            values[String(parts[0])] = parts[1].trimmingCharacters(in: .whitespaces)
        }
        return values
    }
}
