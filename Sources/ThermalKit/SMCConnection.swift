import CThermalBridge
import Foundation
import IOKit

public enum SMCError: Error, CustomStringConvertible, Equatable {
    case serviceNotFound
    case openFailed(kern_return_t)
    case callFailed(FourCC, kern_return_t)
    case smcResult(FourCC, UInt8)
    case keyNotFound(FourCC)
    case notPrivileged(FourCC)
    case sizeMismatch(FourCC, expected: Int, got: Int)

    public var description: String {
        switch self {
        case .serviceNotFound: return "AppleSMC service not found"
        case .openFailed(let kr): return "IOServiceOpen(AppleSMC) failed: \(String(format: "0x%08x", kr))"
        case .callFailed(let key, let kr): return "SMC call for \(key) failed: \(String(format: "0x%08x", kr))"
        case .smcResult(let key, let code): return "SMC returned \(String(format: "0x%02x", code)) for \(key)"
        case .keyNotFound(let key): return "SMC key \(key) not present"
        case .notPrivileged(let key): return "writing \(key) needs root (run with sudo or through the helper)"
        case .sizeMismatch(let key, let expected, let got): return "\(key) expects \(expected) bytes, got \(got)"
        }
    }
}

/// Connection to the AppleSMC user client.
///
/// Reading does not need root. Writing is exposed only as `@_spi(Privileged)`, used by the
/// root helper and the sudo CLI; the kernel rejects writes from unprivileged processes anyway.
public final class SMCConnection {
    private var connection: io_connect_t = 0
    private var infoCache: [FourCC: SMCKeyInfo] = [:]
    private let lock = NSLock()

    /// SMC "key not found" result code.
    static let resultKeyNotFound: UInt8 = 0x84

    public init() throws {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSMC"))
        guard service != 0 else { throw SMCError.serviceNotFound }
        defer { IOObjectRelease(service) }
        let kr = IOServiceOpen(service, mach_task_self_, 0, &connection)
        guard kr == kIOReturnSuccess else { throw SMCError.openFailed(kr) }
    }

    deinit {
        if connection != 0 { IOServiceClose(connection) }
    }

    // MARK: Public API

    public func keyInfo(_ key: FourCC) throws -> SMCKeyInfo {
        lock.lock(); defer { lock.unlock() }
        return try keyInfoLocked(key)
    }

    public func read(_ key: FourCC) throws -> SMCValue {
        lock.lock(); defer { lock.unlock() }
        let info = try keyInfoLocked(key)
        var input = TBSMCParamStruct()
        input.key = key.rawValue
        input.keyInfo.dataSize = UInt32(info.size)
        input.data8 = UInt8(TB_SMC_CMD_READ_BYTES)
        let output = try call(input, key: key)
        return SMCValue(key: key, info: info, bytes: withUnsafeBytes(of: output.bytes) { Array($0) })
    }

    /// Returns nil instead of throwing when the key does not exist on this model.
    public func readIfPresent(_ key: FourCC) -> SMCValue? {
        try? read(key)
    }

    /// True when the key reads within a few attempts; a single transient failure is not absence.
    public func isPresent(_ key: FourCC, attempts: Int = 5) -> Bool {
        for attempt in 0..<attempts {
            if readIfPresent(key) != nil { return true }
            if attempt < attempts - 1 { Thread.sleep(forTimeInterval: 0.02) }
        }
        return false
    }

    public func number(_ key: FourCC) -> Double? {
        readIfPresent(key)?.number
    }

    public var keyCount: Int {
        Int(number("#KEY") ?? 0)
    }

    public func key(at index: Int) throws -> FourCC {
        lock.lock(); defer { lock.unlock() }
        var input = TBSMCParamStruct()
        input.data8 = UInt8(TB_SMC_CMD_READ_INDEX)
        input.data32 = UInt32(index)
        let output = try call(input, key: "#idx")
        return FourCC(rawValue: output.key)
    }

    /// Enumerates every key the SMC exposes. Takes a few hundred ms; cache the result.
    public func allKeys() -> [FourCC] {
        (0..<keyCount).compactMap { try? key(at: $0) }
    }

    /// Writes raw bytes; `bytes.count` must equal the key's declared size.
    @_spi(Privileged)
    public func write(_ key: FourCC, bytes: [UInt8]) throws {
        lock.lock(); defer { lock.unlock() }
        let info = try keyInfoLocked(key)
        guard bytes.count == info.size, bytes.count <= 32 else {
            throw SMCError.sizeMismatch(key, expected: info.size, got: bytes.count)
        }
        var input = TBSMCParamStruct()
        input.key = key.rawValue
        input.keyInfo.dataSize = UInt32(info.size)
        input.data8 = UInt8(TB_SMC_CMD_WRITE_BYTES)
        withUnsafeMutableBytes(of: &input.bytes) { buffer in
            for (i, byte) in bytes.enumerated() { buffer[i] = byte }
        }
        _ = try call(input, key: key)
    }

    /// Encodes `value` with the key's own data type, then writes it.
    @_spi(Privileged)
    public func write(_ key: FourCC, value: Double) throws {
        let info = try keyInfo(key)
        guard let bytes = SMCCodec.encode(type: info.type, size: info.size, value: value) else {
            throw SMCError.sizeMismatch(key, expected: info.size, got: 0)
        }
        try write(key, bytes: bytes)
    }

    // MARK: Private

    private func keyInfoLocked(_ key: FourCC) throws -> SMCKeyInfo {
        if let cached = infoCache[key] { return cached }
        var input = TBSMCParamStruct()
        input.key = key.rawValue
        input.data8 = UInt8(TB_SMC_CMD_READ_KEYINFO)
        let output = try call(input, key: key)
        let info = SMCKeyInfo(
            size: Int(output.keyInfo.dataSize),
            type: FourCC(rawValue: output.keyInfo.dataType),
            attributes: output.keyInfo.dataAttributes
        )
        infoCache[key] = info
        return info
    }

    private func call(_ input: TBSMCParamStruct, key: FourCC) throws -> TBSMCParamStruct {
        var input = input
        var output = TBSMCParamStruct()
        var outputSize = MemoryLayout<TBSMCParamStruct>.stride
        let kr = IOConnectCallStructMethod(
            connection, UInt32(TB_SMC_SELECTOR_HANDLE_YPC_EVENT),
            &input, MemoryLayout<TBSMCParamStruct>.stride,
            &output, &outputSize
        )
        if kr == kIOReturnNotPrivileged { throw SMCError.notPrivileged(key) }
        guard kr == kIOReturnSuccess else { throw SMCError.callFailed(key, kr) }
        if output.result == Self.resultKeyNotFound { throw SMCError.keyNotFound(key) }
        guard output.result == 0 else { throw SMCError.smcResult(key, output.result) }
        return output
    }
}
