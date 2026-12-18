//
//  IPodArtworkDatabase.swift
//
//  Cover art lives in `iPod_Control/Artwork`: an index (`ArtworkDB`) and raw
//  RGB565 thumbnails in `.ithmb` files. Entries that belong to other software
//  are kept as they are; Up Next's thumbnails go into files of their own,
//  which are rewritten on every sync.
//

import CoreGraphics
import Foundation
import ImageIO

struct IPodArtworkDatabase {
    /// The number in the name of Up Next's thumbnail files (`F1028_90.ithmb`).
    static let fileNumber = 90

    struct Thumbnail: Equatable {
        var format: IPodArtworkFormat
        var offset: Int
        var size: Int
    }

    struct Entry {
        var imageID: Int
        var trackID: UInt64
        var sourceSize: Int
        var thumbnails: [Thumbnail]
    }

    private var existing: [Data] = []
    private var existingFormats: [Data] = []
    private var albumSectionBody: Data?
    private var nextImageID = 100

    /// `data` is the current `ArtworkDB`, if there is one. Entries for
    /// `replacing` tracks are dropped.
    init(data: Data?, replacing: Set<UInt64>) throws {
        guard let data else { return }
        guard data.tag(at: 0) == "mhfd" else {
            throw IPodFormatError.unexpectedChunk(expected: "mhfd", found: data.tag(at: 0))
        }
        nextImageID = max(100, data.u32(at: 28))
        var offset = data.u32(at: 4)
        for _ in 0..<data.u32(at: 20) {
            guard data.tag(at: offset) == "mhsd" else {
                throw IPodFormatError.unexpectedChunk(expected: "mhsd", found: data.tag(at: offset))
            }
            let section = try data.chunk(at: offset, length: data.u32(at: offset + 8))
            offset += section.count
            let body = try section.chunk(at: section.u32(at: 4), length: section.count - section.u32(at: 4))
            switch section.u16(at: 12) {
            case 1:
                var position = body.u32(at: 4)
                for _ in 0..<body.u32(at: 8) {
                    let item = try body.chunk(at: position, length: body.u32(at: position + 8))
                    guard item.count > 0 else { throw IPodFormatError.truncated }
                    position += item.count
                    nextImageID = max(nextImageID, item.u32(at: 16) + 1)
                    if replacing.contains(item.u64(at: 20)) == false {
                        existing.append(item)
                    }
                }
            case 2:
                albumSectionBody = body
            case 3:
                var position = body.u32(at: 4)
                for _ in 0..<body.u32(at: 8) {
                    let item = try body.chunk(at: position, length: body.u32(at: position + 8))
                    guard item.count > 0 else { throw IPodFormatError.truncated }
                    position += item.count
                    existingFormats.append(item)
                }
            default:
                break
            }
        }
    }

    mutating func reserveImageID() -> Int {
        defer { nextImageID += 1 }
        return nextImageID
    }

    func serialized(adding entries: [Entry], formats: [IPodArtworkFormat]) -> Data {
        let items = existing + entries.map(Self.record)

        var images = Self.header("mhli", length: 0x5C, second: items.count)
        items.forEach { images.append($0) }

        var albums = albumSectionBody ?? Self.header("mhla", length: 0x5C, second: 0)
        if albums.isEmpty { albums = Self.header("mhla", length: 0x5C, second: 0) }

        let known = Set(existingFormats.map { $0.u32(at: 16) })
        let addedFormats = formats.filter { known.contains($0.id) == false }.map { format in
            var writer = IPodByteWriter()
            writer.tag("mhif")
            writer.u32(0x7C)
            writer.u32(0x7C)
            writer.u32(0)
            writer.u32(format.id)
            writer.u32(format.edge * format.edge * 2)
            writer.zeros(0x7C - writer.count)
            return writer.data
        }
        let allFormats = existingFormats + addedFormats
        var files = Self.header("mhlf", length: 0x5C, second: allFormats.count)
        allFormats.forEach { files.append($0) }

        var body = Data()
        for (index, sectionBody) in [images, albums, files].enumerated() {
            var writer = IPodByteWriter()
            writer.tag("mhsd")
            writer.u32(0x60)
            writer.u32(0x60 + sectionBody.count)
            writer.u16(index + 1)
            writer.zeros(0x60 - writer.count)
            body.append(writer.data)
            body.append(sectionBody)
        }

        var writer = IPodByteWriter()
        writer.tag("mhfd")
        writer.u32(0x84)
        writer.u32(0x84 + body.count)
        writer.u32(0)
        writer.u32(2)
        writer.u32(3)
        writer.u32(0)
        writer.u32(nextImageID)
        writer.zeros(16)
        writer.u8(2)
        writer.zeros(0x84 - writer.count)
        return writer.data + body
    }

    private static func header(_ tag: String, length: Int, second: Int) -> Data {
        var writer = IPodByteWriter()
        writer.tag(tag)
        writer.u32(length)
        writer.u32(second)
        writer.zeros(length - writer.count)
        return writer.data
    }

    private static func record(_ entry: Entry) -> Data {
        var children = Data()
        for thumbnail in entry.thumbnails {
            let name = ":F\(thumbnail.format.id)_\(fileNumber).ithmb"
            let padding = (4 - (36 + name.utf16.count * 2) % 4) % 4

            var file = IPodByteWriter()
            file.tag("mhod")
            file.u32(24)
            file.u32(36 + name.utf16.count * 2 + padding)
            file.u16(3)
            file.u8(0)
            file.u8(padding)
            file.zeros(8)
            file.u32(name.utf16.count * 2)
            file.u8(2)
            file.zeros(7)
            file.utf16LE(name)
            file.zeros(padding)

            var image = IPodByteWriter()
            image.tag("mhni")
            image.u32(0x4C)
            image.u32(0x4C + file.count)
            image.u32(1)
            image.u32(thumbnail.format.id)
            image.u32(thumbnail.offset)
            image.u32(thumbnail.size)
            image.zeros(4) // padding inside the image
            image.u16(thumbnail.format.edge)
            image.u16(thumbnail.format.edge)
            image.zeros(0x4C - image.count)
            image.bytes(file.data)

            var container = IPodByteWriter()
            container.tag("mhod")
            container.u32(24)
            container.u32(24 + image.count)
            container.u16(2)
            container.zeros(10)
            container.bytes(image.data)
            children.append(container.data)
        }

        var writer = IPodByteWriter()
        writer.tag("mhii")
        writer.u32(0x98)
        writer.u32(0x98 + children.count)
        writer.u32(entry.thumbnails.count)
        writer.u32(entry.imageID)
        writer.u64(entry.trackID)
        writer.zeros(20) // unknown, rating, unknown, two dates
        writer.u32(entry.sourceSize)
        writer.zeros(0x98 - writer.count)
        writer.bytes(children)
        return writer.data
    }

    /// Raw little-endian RGB565 pixels of the image, cropped to a square.
    static func thumbnail(from imageData: Data, edge: Int) -> Data? {
        guard let source = CGImageSourceCreateWithData(imageData as CFData, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil),
              image.width > 0, image.height > 0,
              let context = CGContext(
                data: nil, width: edge, height: edge, bitsPerComponent: 8, bytesPerRow: edge * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { return nil }
        let scale = Double(edge) / Double(min(image.width, image.height))
        let width = Double(image.width) * scale
        let height = Double(image.height) * scale
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (Double(edge) - width) / 2, y: (Double(edge) - height) / 2,
            width: width, height: height
        ))
        guard let pixels = context.data?.assumingMemoryBound(to: UInt8.self) else { return nil }
        var writer = IPodByteWriter()
        for index in 0..<(edge * edge) {
            let red = Int(pixels[index * 4])
            let green = Int(pixels[index * 4 + 1])
            let blue = Int(pixels[index * 4 + 2])
            writer.u16((red >> 3) << 11 | (green >> 2) << 5 | blue >> 3)
        }
        return writer.data
    }
}
