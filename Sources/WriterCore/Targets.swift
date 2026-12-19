import Foundation

/// One thing to flash: a half or the dongle.
public struct Device: Codable, Hashable, Identifiable, Sendable {
    public let name: String  // "dongle", "left" or "right"
    public let what: String  // shown to the person
    public let firmware: String  // first shield in build.yaml, or the entry's artifact-name
    public let board: String  // key into Targets.boards
    /// Flashed in place of settings_reset when resetting, for a device whose
    /// firmware settings_reset would break: the Forager's left half, whose
    /// two firmwares sit behind a boot stub that settings_reset overwrites.
    public var reset: String? = nil

    public var id: String { name }

    /// The file a settings reset puts on this device.
    public var resetFirmware: String { reset ?? Firmware.settingsReset }

    /// Whether a plugged-in device that says it was built for `shield` is
    /// this one. Firmware names are the shield, sometimes with more after it
    /// (waterfowl_left_peripheral_for_dongle); a device that has just had a
    /// settings reset could be any of them. A dongle is the same hardware
    /// whichever keyboard it serves, so any dongle will do for a dongle
    /// (one last built for the Waterfowl, say, when flashing the Urchin's).
    public func runs(shield: String) -> Bool {
        shield == Firmware.settingsReset || firmware == shield || firmware.hasPrefix(shield + "_")
            || (name == "dongle" && shield.hasSuffix("_dongle"))
    }
}

public struct Keyboard: Codable, Hashable, Identifiable, Sendable {
    public let id: String
    public let label: String
    /// In flashing (and so pairing) order.
    public let devices: [Device]
    /// Shown while flashing with a settings reset.
    public let resetNote: String?

    enum CodingKeys: String, CodingKey {
        case id, label, devices
        case resetNote = "reset_note"
    }
}

public struct Board: Codable, Hashable, Sendable {
    public let label: String
    /// Words looked for in a bootloader drive's INFO_UF2.TXT.
    public let hints: [String]
}

/// targets.json: the keyboards and the firmware file each device takes.
public struct Targets: Codable, Sendable {
    public let boards: [String: Board]
    public let keyboards: [Keyboard]

    /// All that the app knows about with pretend drives: no real board's
    /// hints and no real firmware's name, so a test couldn't flash a real
    /// keyboard even if it found one, and doesn't look as if it is trying to.
    public static let pretend = Targets(
        boards: [
            "fake_alpha": Board(label: "Fakeboard Alpha", hints: ["fakeboard-alpha"]),
            "fake_beta": Board(label: "Fakeboard Beta", hints: ["fakeboard-beta"]),
        ],
        keyboards: [
            Keyboard(
                id: "pretend", label: "Pretend Keyboard",
                devices: [
                    Device(name: "dongle", what: "Pretend dongle", firmware: "pretend_dongle", board: "fake_alpha"),
                    Device(name: "left", what: "Pretend LEFT half", firmware: "pretend_left", board: "fake_beta"),
                    Device(name: "right", what: "Pretend RIGHT half", firmware: "pretend_right", board: "fake_beta"),
                ],
                resetNote: "This is a test: nothing real is being reset.")
        ])

    public static func load(from url: URL) throws -> Targets {
        try JSONDecoder().decode(Targets.self, from: Data(contentsOf: url))
    }
}
