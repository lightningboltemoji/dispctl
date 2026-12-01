import CoreGraphics

/// Identifies a physical display across replugs and reboots. CoreGraphics display IDs can change
/// between sessions, and a switched-off display has no UUID, but vendor/model/serial stay available.
public struct DisplayKey: Codable, Hashable, Sendable, CustomStringConvertible {
    public var vendor: UInt32
    public var model: UInt32
    public var serial: UInt32

    public init(vendor: UInt32, model: UInt32, serial: UInt32) {
        self.vendor = vendor
        self.model = model
        self.serial = serial
    }

    public var description: String {
        "\(String(vendor, radix: 16)):\(String(model, radix: 16)):\(serial)"
    }

    /// The stand-in WindowServer creates when no real display is on: vendor 'unkn', model 'virt'.
    /// It never shows anything, so it must not count as a display being on.
    public var isPlaceholder: Bool { vendor == 0x756E_6B6E && model == 0x7669_7274 }
}

public struct Display: Sendable, Equatable {
    public var id: CGDirectDisplayID
    public var key: DisplayKey
    public var name: String
    public var isBuiltin: Bool
    /// Switched on and part of the desktop (including while in display sleep).
    public var isActive: Bool
    public var isMain: Bool
    /// Physically present and able to show a picture if switched on. False for an unplugged
    /// display, and for the built-in display while the lid is closed.
    public var isConnected: Bool

    public init(
        id: CGDirectDisplayID, key: DisplayKey, name: String, isBuiltin: Bool,
        isActive: Bool, isMain: Bool = false, isConnected: Bool
    ) {
        self.id = id
        self.key = key
        self.name = name
        self.isBuiltin = isBuiltin
        self.isActive = isActive
        self.isMain = isMain
        self.isConnected = isConnected
    }

    /// Switched off by software while plugged in (as opposed to unplugged or lid closed).
    public var isOff: Bool { isConnected && !isActive }
}
