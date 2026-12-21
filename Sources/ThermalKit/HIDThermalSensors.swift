import CThermalBridge
import Foundation

/// Apple Silicon thermal sensors published through the (private) IOHIDEventSystemClient API.
/// On Intel Macs this returns an empty list and the SMC is used instead.
public final class HIDThermalSensors {
    public struct Reading: Sendable {
        public let name: String
        public let celsius: Double
    }

    private let client: IOHIDEventSystemClientRef?

    public init() {
        let client = IOHIDEventSystemClientCreate(kCFAllocatorDefault)
        if let client {
            let matching: [String: Int] = [
                "PrimaryUsagePage": Int(TB_HID_USAGE_PAGE_APPLE_VENDOR),
                "PrimaryUsage": Int(TB_HID_USAGE_TEMPERATURE_SENSOR),
            ]
            _ = IOHIDEventSystemClientSetMatching(client, matching as CFDictionary)
        }
        self.client = client
    }

    deinit {
        if let client { Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(client)).release() }
    }

    /// One snapshot of every matching sensor. Sensors that return no event are skipped.
    public func read() -> [Reading] {
        guard let client,
              let services = IOHIDEventSystemClientCopyServices(client) as? [AnyObject]
        else { return [] }

        let field = TBHIDEventFieldBase(Int32(TB_HID_EVENT_TYPE_TEMPERATURE))
        var readings: [Reading] = []
        for object in services {
            let service = unsafeBitCast(object, to: IOHIDServiceClientRef.self)
            guard let name = IOHIDServiceClientCopyProperty(service, "Product" as CFString) as? String,
                let event = IOHIDServiceClientCopyEvent(service, Int64(TB_HID_EVENT_TYPE_TEMPERATURE), 0, 0)
            else { continue }
            let value = IOHIDEventGetFloatValue(event, field)
            Unmanaged<AnyObject>.fromOpaque(UnsafeRawPointer(event)).release()
            guard value.isFinite else { continue }
            readings.append(Reading(name: name, celsius: value))
        }
        return readings
    }
}
