import Foundation
import IOKit.hid

/// Keyboards, mice and trackpads attached to this Mac (built-in, USB or Bluetooth).
///
/// A Mac without any – a Mac mini or Mac Studio whose only screen and input is the iMac – would be
/// unreachable after a reconnect in Normal Use, so it reconnects in display mode instead
/// (SenderSession.autoConnectIfPossible). Only enumerates devices, never opens them: no Input
/// Monitoring permission needed. DuoDisplay's own injected input is CGEvents, not HID devices,
/// so it does not count.
enum LocalInput {
    /// Product names of the attached keyboards / pointing devices ("unnamed" when there is none).
    static func devices() -> [String] {
        let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let usages = [kHIDUsage_GD_Keyboard, kHIDUsage_GD_Keypad, kHIDUsage_GD_Mouse, kHIDUsage_GD_Pointer]
        let matching = usages.map {
            [kIOHIDDeviceUsagePageKey: kHIDPage_GenericDesktop, kIOHIDDeviceUsageKey: $0] as [String: Any]
        }
        IOHIDManagerSetDeviceMatchingMultiple(manager, matching as CFArray)
        guard let set = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice> else { return [] }
        return set.map { IOHIDDeviceGetProperty($0, kIOHIDProductKey as CFString) as? String ?? "unnamed" }.sorted()
    }

    static var isPresent: Bool { !devices().isEmpty }
}
