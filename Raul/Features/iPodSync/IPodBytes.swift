//
//  IPodBytes.swift
//
//  Little helpers for the chunked binary formats on a classic iPod. All of the
//  iPod files are little-endian unless a method says otherwise. The layouts
//  were learned from the public libgpod documentation and sources; the code is
//  an independent implementation.
//

import Foundation

enum IPodFormatError: Error, Equatable {
    case truncated
    case unexpectedChunk(expected: String, found: String)
    case unsupported(String)
}

struct IPodByteWriter {
    private(set) var data = Data()

    var count: Int { data.count }

    mutating func tag(_ tag: String) { data.append(contentsOf: Array(tag.utf8)) }
    mutating func u8(_ value: Int) { data.append(UInt8(truncatingIfNeeded: value)) }
    mutating func u16(_ value: Int) { append(UInt16(truncatingIfNeeded: value).littleEndian) }
    mutating func u32(_ value: Int) { append(UInt32(truncatingIfNeeded: value).littleEndian) }
    mutating func u64(_ value: UInt64) { append(value.littleEndian) }
    mutating func zeros(_ count: Int) { data.append(Data(count: max(0, count))) }
    mutating func bytes(_ value: Data) { data.append(value) }
    mutating func utf16LE(_ string: String) { string.utf16.forEach { u16(Int($0)) } }

    /// Big-endian 24 bit, only used by the first two iPod shuffle generations.
    mutating func u24BE(_ value: Int) {
        u8(value >> 16)
        u8(value >> 8)
        u8(value)
    }

    /// Big-endian 16/32 bit, only used inside chapter data.
    mutating func u16BE(_ value: Int) { append(UInt16(truncatingIfNeeded: value).bigEndian) }
    mutating func u32BE(_ value: Int) { append(UInt32(truncatingIfNeeded: value).bigEndian) }

    mutating func patchU32(_ value: Int, at offset: Int) { data.setU32(value, at: offset) }

    private mutating func append<T: FixedWidthInteger>(_ value: T) {
        withUnsafeBytes(of: value) { data.append(contentsOf: $0) }
    }
}

/// Offset-based reads and writes. Offsets are relative to the start of the
/// value, so callers must pass zero-based `Data` (use `Data(slice)`).
extension Data {
    func u8(at offset: Int) -> Int {
        guard offset >= 0, offset < count else { return 0 }
        return Int(self[startIndex + offset])
    }

    func u16(at offset: Int) -> Int {
        u8(at: offset) | u8(at: offset + 1) << 8
    }

    func u32(at offset: Int) -> Int {
        u16(at: offset) | u16(at: offset + 2) << 16
    }

    func u64(at offset: Int) -> UInt64 {
        UInt64(u32(at: offset)) | UInt64(u32(at: offset + 4)) << 32
    }

    func tag(at offset: Int) -> String {
        guard offset >= 0, offset + 4 <= count else { return "" }
        return String(decoding: self[(startIndex + offset)..<(startIndex + offset + 4)], as: UTF8.self)
    }

    /// A zero-based copy of `length` bytes starting at `offset`.
    func chunk(at offset: Int, length: Int) throws -> Data {
        guard offset >= 0, length >= 0, offset + length <= count else {
            throw IPodFormatError.truncated
        }
        return Data(self[(startIndex + offset)..<(startIndex + offset + length)])
    }

    mutating func setU8(_ value: Int, at offset: Int) {
        guard offset >= 0, offset < count else { return }
        self[startIndex + offset] = UInt8(truncatingIfNeeded: value)
    }

    mutating func setU32(_ value: Int, at offset: Int) {
        for shift in 0..<4 {
            setU8(value >> (shift * 8), at: offset + shift)
        }
    }
}

/// The iPod counts seconds from 1904-01-01 in local time.
enum IPodTime {
    private static let epochOffset: TimeInterval = 2_082_844_800

    static func stamp(_ date: Date?, timeZone: TimeZone = .current) -> Int {
        guard let date else { return 0 }
        let value = date.timeIntervalSince1970 + epochOffset + TimeInterval(timeZone.secondsFromGMT(for: date))
        return Int(min(max(value, 0), TimeInterval(UInt32.max)))
    }

    static func date(_ stamp: Int, timeZone: TimeZone = .current) -> Date? {
        guard stamp > 0 else { return nil }
        let local = TimeInterval(stamp) - epochOffset
        let approximate = Date(timeIntervalSince1970: local)
        return Date(timeIntervalSince1970: local - TimeInterval(timeZone.secondsFromGMT(for: approximate)))
    }
}
