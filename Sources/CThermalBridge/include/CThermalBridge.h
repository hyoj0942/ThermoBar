// C declarations that Swift cannot express directly:
//  1. The AppleSMC user-client parameter block (exact C layout, 80 bytes).
//  2. Private IOHIDEventSystemClient symbols exported by IOKit.framework
//     (no public header), used for Apple Silicon thermal sensors.
#ifndef CTHERMALBRIDGE_H
#define CTHERMALBRIDGE_H

#include <stdint.h>
#include <CoreFoundation/CoreFoundation.h>

// MARK: - AppleSMC

enum {
    TB_SMC_SELECTOR_HANDLE_YPC_EVENT = 2,   // kSMCHandleYPCEvent
    TB_SMC_CMD_READ_BYTES            = 5,
    TB_SMC_CMD_WRITE_BYTES           = 6,
    TB_SMC_CMD_READ_INDEX            = 8,
    TB_SMC_CMD_READ_KEYINFO          = 9,
};

typedef struct {
    char     major;
    char     minor;
    char     build;
    char     reserved;
    uint16_t release;
} TBSMCVersion;

typedef struct {
    uint16_t version;
    uint16_t length;
    uint32_t cpuPLimit;
    uint32_t gpuPLimit;
    uint32_t memPLimit;
} TBSMCPLimitData;

typedef struct {
    uint32_t dataSize;
    uint32_t dataType;
    uint8_t  dataAttributes;
} TBSMCKeyInfo;

typedef struct {
    uint32_t        key;
    TBSMCVersion    vers;
    TBSMCPLimitData pLimitData;
    TBSMCKeyInfo    keyInfo;
    uint8_t         result;
    uint8_t         status;
    uint8_t         data8;
    uint32_t        data32;
    uint8_t         bytes[32];
} TBSMCParamStruct;

// Compile-time layout check: the kernel rejects any other size.
_Static_assert(sizeof(TBSMCParamStruct) == 80, "TBSMCParamStruct must be 80 bytes");

// MARK: - IOHIDEventSystemClient (private, exported by IOKit)

typedef struct __IOHIDEvent *IOHIDEventRef;
typedef struct __IOHIDServiceClient *IOHIDServiceClientRef;
typedef struct __IOHIDEventSystemClient *IOHIDEventSystemClientRef;

enum {
    TB_HID_EVENT_TYPE_TEMPERATURE = 15,          // kIOHIDEventTypeTemperature
    TB_HID_USAGE_PAGE_APPLE_VENDOR = 0xff00,     // kHIDPage_AppleVendor
    TB_HID_USAGE_TEMPERATURE_SENSOR = 5,         // kHIDUsage_AppleVendor_TemperatureSensor
};

IOHIDEventSystemClientRef IOHIDEventSystemClientCreate(CFAllocatorRef allocator);
int IOHIDEventSystemClientSetMatching(IOHIDEventSystemClientRef client, CFDictionaryRef match);
// CF_RETURNS_RETAINED keeps Swift's ownership correct even if Foundation (and the SDK's own
// audited declarations) are not imported where these are called.
CFArrayRef IOHIDEventSystemClientCopyServices(IOHIDEventSystemClientRef client) CF_RETURNS_RETAINED;
CFTypeRef IOHIDServiceClientCopyProperty(IOHIDServiceClientRef service, CFStringRef property) CF_RETURNS_RETAINED;
IOHIDEventRef IOHIDServiceClientCopyEvent(IOHIDServiceClientRef service, int64_t type, int32_t options, int64_t timestamp);
double IOHIDEventGetFloatValue(IOHIDEventRef event, int32_t field);

static inline int32_t TBHIDEventFieldBase(int32_t type) { return type << 16; }

#endif
