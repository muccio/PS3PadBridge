import Foundation
import CoreGraphics

// MARK: - Logical Inputs & Buttons

enum LogicalInput: String, Codable, CaseIterable, Identifiable, Hashable {
    case lStickUp
    case lStickDown
    case lStickLeft
    case lStickRight
    case dpadUp
    case dpadDown
    case dpadLeft
    case dpadRight
    case cross
    case circle
    case square
    case triangle
    case l1
    case r1
    case l2
    case r2
    case l3
    case r3
    case select
    case start

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .lStickUp: return "L-Stick Up"
        case .lStickDown: return "L-Stick Down"
        case .lStickLeft: return "L-Stick Left"
        case .lStickRight: return "L-Stick Right"
        case .dpadUp: return "D-Pad Up"
        case .dpadDown: return "D-Pad Down"
        case .dpadLeft: return "D-Pad Left"
        case .dpadRight: return "D-Pad Right"
        case .cross: return "Cross (✕)"
        case .circle: return "Circle (○)"
        case .square: return "Square (□)"
        case .triangle: return "Triangle (△)"
        case .l1: return "L1"
        case .r1: return "R1"
        case .l2: return "L2"
        case .r2: return "R2"
        case .l3: return "L3"
        case .r3: return "R3"
        case .select: return "Select"
        case .start: return "Start"
        }
    }

    var logicalButton: LogicalButton? {
        switch self {
        case .lStickUp, .lStickDown, .lStickLeft, .lStickRight:
            return nil
        case .dpadUp: return .dpadUp
        case .dpadDown: return .dpadDown
        case .dpadLeft: return .dpadLeft
        case .dpadRight: return .dpadRight
        case .cross: return .cross
        case .circle: return .circle
        case .square: return .square
        case .triangle: return .triangle
        case .l1: return .l1
        case .r1: return .r1
        case .l2: return .l2
        case .r2: return .r2
        case .l3: return .l3
        case .r3: return .r3
        case .select: return .select
        case .start: return .start
        }
    }
}

enum LogicalButton: String, Codable, CaseIterable, Identifiable, Hashable {
    case dpadUp
    case dpadDown
    case dpadLeft
    case dpadRight
    case cross
    case circle
    case square
    case triangle
    case l1
    case r1
    case l2
    case r2
    case l3
    case r3
    case select
    case start

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .dpadUp: return "D-Pad Up"
        case .dpadDown: return "D-Pad Down"
        case .dpadLeft: return "D-Pad Left"
        case .dpadRight: return "D-Pad Right"
        case .cross: return "Cross (✕)"
        case .circle: return "Circle (○)"
        case .square: return "Square (□)"
        case .triangle: return "Triangle (△)"
        case .l1: return "L1"
        case .r1: return "R1"
        case .l2: return "L2"
        case .r2: return "R2"
        case .l3: return "L3"
        case .r3: return "R3"
        case .select: return "Select"
        case .start: return "Start"
        }
    }
}

// MARK: - Action Bindings

enum ActionBinding: Codable, Equatable, Hashable {
    case none
    case mouseLeft
    case mouseRight
    case mouseMiddle
    case scrollUp
    case scrollDown
    case recenterAndClick
    case key(keyCode: UInt16, label: String)

    var displayName: String {
        switch self {
        case .none: return "Unbound"
        case .mouseLeft: return "LMB"
        case .mouseRight: return "RMB"
        case .mouseMiddle: return "MMB"
        case .scrollUp: return "ScrollUp"
        case .scrollDown: return "ScrollDown"
        case .recenterAndClick: return "Center & Lock Camera"
        case .key(_, let label): return label
        }
    }

    var isScroll: Bool {
        switch self {
        case .scrollUp, .scrollDown: return true
        default: return false
        }
    }
}

// MARK: - Calibration Models

struct AxisCalibration: Codable, Equatable {
    var cookie: UInt32
    var minRaw: Int
    var maxRaw: Int
    var centerRaw: Double
    var restJitter: Double

    /// Asymmetric piecewise normalization preventing travel loss on off-center sticks.
    func normalize(_ raw: Int) -> Double {
        let r = Double(raw)
        let val: Double
        if r >= centerRaw {
            val = (r - centerRaw) / max(1.0, Double(maxRaw) - centerRaw)
        } else {
            val = (r - centerRaw) / max(1.0, centerRaw - Double(minRaw))
        }
        return min(1.0, max(-1.0, val))
    }

    /// Raw uncalibrated normalization against logical min/max for visualizer comparison.
    func normalizeRaw(_ raw: Int) -> Double {
        let mid = Double(minRaw + maxRaw) / 2.0
        let halfSpan = max(1.0, Double(maxRaw - minRaw) / 2.0)
        return min(1.0, max(-1.0, (Double(raw) - mid) / halfSpan))
    }

    func effectiveDeadzone(profileDeadzone: Double) -> Double {
        max(profileDeadzone, restJitter + 0.03)
    }
}

struct DeviceCalibration: Codable, Equatable {
    var vendorID: Int
    var productID: Int
    var deviceName: String
    var leftStickX: AxisCalibration?
    var leftStickY: AxisCalibration?
    var rightStickX: AxisCalibration?
    var rightStickY: AxisCalibration?
    var dpadHatCookie: UInt32?
    var dpadHatMin: Int = 0
    var dpadHatMax: Int = 7
    var buttonCookies: [LogicalButton: UInt32] = [:]

    var deviceKey: String {
        "\(vendorID):\(productID)"
    }
}

// MARK: - Game Profile & Settings

struct GameProfile: Codable, Identifiable, Equatable {
    var id: UUID
    var name: String
    var targetBundleID: String?
    var leftStickDeadzone: Double
    var rightStickDeadzone: Double
    var mouseSensitivity: Double
    var responseCurve: Double
    var invertY: Bool
    var autoHoldRMBOnRightStick: Bool
    var cameraEdgeWrap: Bool
    var bindings: [LogicalInput: ActionBinding]

    enum CodingKeys: String, CodingKey {
        case id, name, targetBundleID, leftStickDeadzone, rightStickDeadzone
        case mouseSensitivity, responseCurve, invertY, autoHoldRMBOnRightStick
        case cameraEdgeWrap, bindings
    }

    init(
        id: UUID,
        name: String,
        targetBundleID: String?,
        leftStickDeadzone: Double,
        rightStickDeadzone: Double,
        mouseSensitivity: Double,
        responseCurve: Double,
        invertY: Bool,
        autoHoldRMBOnRightStick: Bool,
        cameraEdgeWrap: Bool = true,
        bindings: [LogicalInput: ActionBinding]
    ) {
        self.id = id
        self.name = name
        self.targetBundleID = targetBundleID
        self.leftStickDeadzone = leftStickDeadzone
        self.rightStickDeadzone = rightStickDeadzone
        self.mouseSensitivity = mouseSensitivity
        self.responseCurve = responseCurve
        self.invertY = invertY
        self.autoHoldRMBOnRightStick = autoHoldRMBOnRightStick
        self.cameraEdgeWrap = cameraEdgeWrap
        self.bindings = bindings
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(UUID.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        targetBundleID = try c.decodeIfPresent(String.self, forKey: .targetBundleID)
        leftStickDeadzone = try c.decode(Double.self, forKey: .leftStickDeadzone)
        rightStickDeadzone = try c.decode(Double.self, forKey: .rightStickDeadzone)
        mouseSensitivity = try c.decode(Double.self, forKey: .mouseSensitivity)
        responseCurve = try c.decode(Double.self, forKey: .responseCurve)
        invertY = try c.decode(Bool.self, forKey: .invertY)
        autoHoldRMBOnRightStick = try c.decode(Bool.self, forKey: .autoHoldRMBOnRightStick)
        cameraEdgeWrap = try c.decodeIfPresent(Bool.self, forKey: .cameraEdgeWrap) ?? true
        bindings = try c.decode([LogicalInput: ActionBinding].self, forKey: .bindings)
    }

    func binding(for input: LogicalInput) -> ActionBinding {
        bindings[input] ?? .none
    }

    mutating func setBinding(_ binding: ActionBinding, for input: LogicalInput) {
        bindings[input] = binding
    }
}

struct AppSettings: Codable, Equatable {
    var autoSwitchEnabled: Bool = true
    var autoPauseOnUnmatchedApp: Bool = true
    var selectedProfileID: UUID? = nil
}

// MARK: - Controller State Snapshot

struct ControllerSnapshot: Equatable {
    var leftX: Double = 0
    var leftY: Double = 0
    var rightX: Double = 0
    var rightY: Double = 0
    var rawLeftX: Double = 0
    var rawLeftY: Double = 0
    var rawRightX: Double = 0
    var rawRightY: Double = 0
    var pressedButtons: Set<LogicalButton> = []
}

// MARK: - macOS Virtual KeyCode Catalog

enum KeyCodeCatalog {
    static let labels: [UInt16: String] = [
        0: "A", 1: "S", 2: "D", 3: "F", 4: "H", 5: "G", 6: "Z", 7: "X", 8: "C", 9: "V",
        11: "B", 12: "Q", 13: "W", 14: "E", 15: "R", 16: "Y", 17: "T",
        18: "1", 19: "2", 20: "3", 21: "4", 22: "6", 23: "5", 24: "=", 25: "9",
        26: "7", 27: "-", 28: "8", 29: "0", 30: "]", 31: "O", 32: "U", 33: "[",
        34: "I", 35: "P", 36: "Return", 37: "L", 38: "J", 39: "'", 40: "K", 41: ";",
        42: "\\", 43: ",", 44: "/", 45: "N", 46: "M", 47: ".",
        48: "Tab", 49: "Space", 50: "`", 51: "Delete", 53: "Esc",
        54: "Right Cmd", 55: "Left Cmd", 56: "Left Shift", 57: "Caps Lock",
        58: "Left Option", 59: "Left Control", 60: "Right Shift",
        61: "Right Option", 62: "Right Control", 63: "Fn",
        96: "F5", 97: "F6", 98: "F7", 99: "F3", 100: "F8", 101: "F9",
        103: "F11", 109: "F10", 111: "F12", 115: "Home", 116: "Page Up",
        117: "Fwd Delete", 118: "F4", 119: "End", 120: "F2", 121: "Page Down",
        122: "F1", 123: "Left Arrow", 124: "Right Arrow", 125: "Down Arrow", 126: "Up Arrow"
    ]

    static func label(for keyCode: UInt16, fallbackCharacters: String? = nil) -> String {
        if let known = labels[keyCode] {
            return known
        }
        if let chars = fallbackCharacters?.trimmingCharacters(in: .whitespacesAndNewlines), !chars.isEmpty {
            return chars.uppercased()
        }
        return "Key \(keyCode)"
    }
}

// MARK: - Default Profiles & JSON Persistence

enum PersistenceStore {
    static var baseDirectory: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let dir = appSupport.appendingPathComponent("PS3PadBridge", isDirectory: true)
        if !FileManager.default.fileExists(atPath: dir.path) {
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    static var profilesURL: URL { baseDirectory.appendingPathComponent("profiles.json") }
    static var settingsURL: URL { baseDirectory.appendingPathComponent("settings.json") }
    static var calibrationsURL: URL { baseDirectory.appendingPathComponent("calibrations.json") }

    private static let encoder: JSONEncoder = {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        return enc
    }()

    private static let decoder = JSONDecoder()

    static func defaultProfiles() -> [GameProfile] {
        let fortnite = GameProfile(
            id: UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID(),
            name: "Fortnite (Luna)",
            targetBundleID: "com.google.Chrome",
            leftStickDeadzone: 0.15,
            rightStickDeadzone: 0.12,
            mouseSensitivity: 10.0,
            responseCurve: 1.8,
            invertY: false,
            autoHoldRMBOnRightStick: false,
            cameraEdgeWrap: true,
            bindings: [
                .lStickUp: .key(keyCode: 13, label: "W"),
                .lStickDown: .key(keyCode: 1, label: "S"),
                .lStickLeft: .key(keyCode: 0, label: "A"),
                .lStickRight: .key(keyCode: 2, label: "D"),
                .dpadUp: .key(keyCode: 18, label: "1"),
                .dpadRight: .key(keyCode: 19, label: "2"),
                .dpadDown: .key(keyCode: 20, label: "3"),
                .dpadLeft: .key(keyCode: 21, label: "4"),
                .r2: .mouseLeft,
                .l2: .mouseRight,
                .cross: .key(keyCode: 49, label: "Space"),
                .circle: .key(keyCode: 8, label: "C"),
                .square: .key(keyCode: 15, label: "R"),
                .triangle: .key(keyCode: 14, label: "E"),
                .l1: .scrollUp,
                .r1: .scrollDown,
                .l3: .key(keyCode: 56, label: "Left Shift"),
                .r3: .recenterAndClick,
                .start: .key(keyCode: 53, label: "Esc"),
                .select: .key(keyCode: 46, label: "M")
            ]
        )

        let roblox = GameProfile(
            id: UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID(),
            name: "Roblox",
            targetBundleID: "com.roblox.RobloxPlayer",
            leftStickDeadzone: 0.15,
            rightStickDeadzone: 0.12,
            mouseSensitivity: 12.0,
            responseCurve: 1.5,
            invertY: false,
            autoHoldRMBOnRightStick: true,
            bindings: [
                .lStickUp: .key(keyCode: 13, label: "W"),
                .lStickDown: .key(keyCode: 1, label: "S"),
                .lStickLeft: .key(keyCode: 0, label: "A"),
                .lStickRight: .key(keyCode: 2, label: "D"),
                .dpadUp: .key(keyCode: 18, label: "1"),
                .dpadRight: .key(keyCode: 19, label: "2"),
                .dpadDown: .key(keyCode: 20, label: "3"),
                .dpadLeft: .key(keyCode: 21, label: "4"),
                .r2: .mouseLeft,
                .l2: .mouseRight,
                .cross: .key(keyCode: 49, label: "Space"),
                .circle: .none,
                .square: .key(keyCode: 14, label: "E"),
                .triangle: .none,
                .l1: .key(keyCode: 34, label: "I"),
                .r1: .key(keyCode: 31, label: "O"),
                .l3: .key(keyCode: 56, label: "Left Shift"),
                .r3: .none,
                .start: .key(keyCode: 53, label: "Esc"),
                .select: .none
            ]
        )

        return [fortnite, roblox]
    }

    static func loadProfiles() -> [GameProfile] {
        if let data = try? Data(contentsOf: profilesURL),
           let decoded = try? decoder.decode([GameProfile].self, from: data),
           !decoded.isEmpty {
            return decoded
        }
        let defaults = defaultProfiles()
        saveProfiles(defaults)
        return defaults
    }

    static func saveProfiles(_ profiles: [GameProfile]) {
        guard let data = try? encoder.encode(profiles) else { return }
        try? data.write(to: profilesURL, options: .atomic)
    }

    static func loadSettings() -> AppSettings {
        if let data = try? Data(contentsOf: settingsURL),
           let decoded = try? decoder.decode(AppSettings.self, from: data) {
            return decoded
        }
        let defaults = AppSettings()
        saveSettings(defaults)
        return defaults
    }

    static func saveSettings(_ settings: AppSettings) {
        guard let data = try? encoder.encode(settings) else { return }
        try? data.write(to: settingsURL, options: .atomic)
    }

    static func loadCalibrations() -> [String: DeviceCalibration] {
        if let data = try? Data(contentsOf: calibrationsURL),
           let decoded = try? decoder.decode([String: DeviceCalibration].self, from: data) {
            return decoded
        }
        return [:]
    }

    static func saveCalibrations(_ calibrations: [String: DeviceCalibration]) {
        guard let data = try? encoder.encode(calibrations) else { return }
        try? data.write(to: calibrationsURL, options: .atomic)
    }
}
