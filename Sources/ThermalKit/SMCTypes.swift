import Foundation

/// A 4-character SMC key or type code, e.g. "FNum" or "flt ".
public struct FourCC: Hashable, Comparable, CustomStringConvertible, ExpressibleByStringLiteral, Sendable {
    public let rawValue: UInt32

    public init(rawValue: UInt32) { self.rawValue = rawValue }

    /// Builds a code from up to 4 ASCII characters; shorter strings are space-padded.
    public init(_ string: String) {
        var bytes = Array(string.utf8.prefix(4))
        while bytes.count < 4 { bytes.append(0x20) }
        rawValue = bytes.reduce(0) { ($0 << 8) | UInt32($1) }
    }

    public init(stringLiteral value: String) { self.init(value) }

    public var description: String {
        let bytes = [24, 16, 8, 0].map { UInt8((rawValue >> UInt32($0)) & 0xff) }
        return String(bytes.map { (0x20...0x7e).contains($0) ? Character(UnicodeScalar($0)) : "?" })
    }

    public static func < (lhs: FourCC, rhs: FourCC) -> Bool { lhs.rawValue < rhs.rawValue }
}

public struct SMCKeyInfo: Equatable, Sendable {
    public let size: Int
    public let type: FourCC
    public let attributes: UInt8
}

/// A raw SMC value plus its declared type, with decoding for the types fan and thermal keys use.
public struct SMCValue: Equatable, Sendable {
    public let key: FourCC
    public let info: SMCKeyInfo
    public let bytes: [UInt8]

    public init(key: FourCC, info: SMCKeyInfo, bytes: [UInt8]) {
        self.key = key
        self.info = info
        self.bytes = Array(bytes.prefix(info.size))
    }

    public var hex: String { bytes.map { String(format: "%02x", $0) }.joined(separator: " ") }

    /// Numeric interpretation, or nil when the type is not a known scalar encoding.
    public var number: Double? { SMCCodec.decode(type: info.type, bytes: bytes) }
}

/// Encoding rules. Integer and fixed-point SMC types are big-endian on every Mac;
/// `flt ` (Apple Silicon) and `ioft` are little-endian.
public enum SMCCodec {
    public static func decode(type: FourCC, bytes: [UInt8]) -> Double? {
        let t = type.description
        switch t {
        case "flt ":
            guard bytes.count >= 4 else { return nil }
            let bits = UInt32(bytes[0]) | UInt32(bytes[1]) << 8 | UInt32(bytes[2]) << 16 | UInt32(bytes[3]) << 24
            let value = Double(Float(bitPattern: bits))
            return value.isFinite ? value : nil
        case "ioft":
            guard bytes.count >= 8 else { return nil }
            let raw = bytes[0..<8].enumerated().reduce(UInt64(0)) { $0 | UInt64($1.element) << (8 * UInt64($1.offset)) }
            return Double(raw) / 65536.0
        case "flag":
            return bytes.first.map { Double($0 & 1) }
        case "ui8 ", "ui16", "ui32", "ui64", "hex_", "ch8*":
            guard t != "ch8*", !bytes.isEmpty, bytes.count <= 8 else { return nil }
            return Double(bigEndianUnsigned(bytes))
        case "si8 ", "si16", "si32", "si64":
            guard !bytes.isEmpty, bytes.count <= 8 else { return nil }
            return Double(bigEndianSigned(bytes))
        default:
            // fpXY / spXY: big-endian fixed point, Y = fractional bits given as hex digit.
            guard bytes.count == 2, t.count == 4,
                  let frac = Int(String(t[t.index(t.startIndex, offsetBy: 3)]), radix: 16)
            else { return nil }
            if t.hasPrefix("fp") {
                return Double(bigEndianUnsigned(bytes)) / Double(1 << frac)
            }
            if t.hasPrefix("sp") {
                return Double(bigEndianSigned(bytes)) / Double(1 << frac)
            }
            return nil
        }
    }

    /// Inverse of `decode` for the writable fan types. Returns nil for unsupported types
    /// or values that do not fit, so a caller can never write a truncated value.
    public static func encode(type: FourCC, size: Int, value: Double) -> [UInt8]? {
        guard value.isFinite else { return nil }
        switch type.description {
        case "flt ":
            guard size == 4 else { return nil }
            let bits = Float(value).bitPattern
            return (0..<4).map { UInt8((bits >> (8 * UInt32($0))) & 0xff) }
        case "ui8 ", "ui16", "ui32", "hex_", "flag":
            guard value >= 0, value.rounded() == value, size >= 1, size <= 4,
                  value < pow(2, Double(8 * size)) else { return nil }
            let raw = UInt64(value)
            return (0..<size).reversed().map { UInt8((raw >> (8 * UInt64($0))) & 0xff) }
        case "fpe2":
            guard size == 2, value >= 0, value * 4 < 65536 else { return nil }
            let raw = UInt16((value * 4).rounded())
            return [UInt8(raw >> 8), UInt8(raw & 0xff)]
        default:
            return nil
        }
    }

    static func bigEndianUnsigned(_ bytes: [UInt8]) -> UInt64 {
        bytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    static func bigEndianSigned(_ bytes: [UInt8]) -> Int64 {
        let unsigned = bigEndianUnsigned(bytes)
        let shift = UInt64(64 - 8 * bytes.count)
        return Int64(bitPattern: unsigned << shift) >> Int64(shift)
    }
}
