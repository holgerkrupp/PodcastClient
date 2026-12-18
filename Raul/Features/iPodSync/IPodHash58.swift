//
//  IPodHash58.swift
//
//  The database signature of the iPod classic and nano 3rd/4th generation:
//  an HMAC-SHA1 over the iTunesDB with a key derived from the FireWire GUID.
//  Without it those iPods show an empty library.
//

import CryptoKit
import Foundation

enum IPodHash58 {
    private static let fixed: [UInt8] = [
        0x67, 0x23, 0xFE, 0x30, 0x45, 0x33, 0xF8, 0x90, 0x99,
        0x21, 0x07, 0xC1, 0xD0, 0x12, 0xB2, 0xA1, 0x07, 0x81
    ]

    /// The two substitution tables are the AES S-box and its inverse.
    static let tables: (forward: [UInt8], inverse: [UInt8]) = {
        var forward = [UInt8](repeating: 0, count: 256)
        var p: UInt8 = 1
        var q: UInt8 = 1
        repeat {
            p = p ^ (p << 1) ^ (p & 0x80 != 0 ? 0x1B : 0)
            q ^= q << 1
            q ^= q << 2
            q ^= q << 4
            if q & 0x80 != 0 { q ^= 0x09 }
            let mixed = q ^ rotate(q, 1) ^ rotate(q, 2) ^ rotate(q, 3) ^ rotate(q, 4)
            forward[Int(p)] = mixed ^ 0x63
        } while p != 1
        forward[0] = 0x63
        var inverse = [UInt8](repeating: 0, count: 256)
        for (index, value) in forward.enumerated() {
            inverse[Int(value)] = UInt8(index)
        }
        return (forward, inverse)
    }()

    private static func rotate(_ value: UInt8, _ bits: Int) -> UInt8 {
        (value << bits) | (value >> (8 - bits))
    }

    /// Accepts the 16 hex digit FireWire GUID, with or without `0x`.
    static func firewireID(_ string: String) -> [UInt8]? {
        var hex = Substring(string.trimmingCharacters(in: .whitespacesAndNewlines))
        if hex.hasPrefix("0x") || hex.hasPrefix("0X") { hex = hex.dropFirst(2) }
        guard hex.count >= 16 else { return nil }
        var bytes: [UInt8] = []
        var index = hex.startIndex
        for _ in 0..<8 {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        return bytes
    }

    static func key(firewireID: [UInt8]) -> Data {
        var mixed: [UInt8] = []
        for pair in 0..<4 {
            let value = lcm(Int(firewireID[pair * 2]), Int(firewireID[pair * 2 + 1]))
            let high = (value >> 8) & 0xFF
            let low = value & 0xFF
            mixed += [tables.forward[high], tables.inverse[high], tables.forward[low], tables.inverse[low]]
        }
        var key = Data(Insecure.SHA1.hash(data: fixed + mixed))
        key.append(Data(count: 64 - key.count))
        return key
    }

    private static func lcm(_ a: Int, _ b: Int) -> Int {
        guard a != 0, b != 0 else { return 1 }
        var x = a
        var y = b
        while y != 0 { (x, y) = (y, x % y) }
        return a * b / x
    }

    /// Signs a complete iTunesDB in place. The database ID and an unknown block
    /// are zeroed while hashing and restored afterwards.
    static func sign(_ database: inout Data, firewireID: [UInt8]) {
        guard database.count >= 0x6C, firewireID.count == 8 else { return }
        database.setU8(1, at: 0x30)
        database.setU8(0, at: 0x31)
        for offset in 0x58..<0x6C { database.setU8(0, at: offset) }

        var unsigned = database
        for offset in 0x18..<0x20 { unsigned.setU8(0, at: offset) }
        for offset in 0x32..<0x46 { unsigned.setU8(0, at: offset) }

        let code = HMAC<Insecure.SHA1>.authenticationCode(
            for: unsigned,
            using: SymmetricKey(data: key(firewireID: firewireID))
        )
        for (index, byte) in code.enumerated() {
            database.setU8(Int(byte), at: 0x58 + index)
        }
    }
}
