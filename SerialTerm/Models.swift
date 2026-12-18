import Foundation
import SwiftUI

// MARK: - Catppuccin Mocha Palette

enum CatppuccinMocha {
    static let base = Color(hex: 0x1E1E2E)
    static let mantle = Color(hex: 0x181825)
    static let crust = Color(hex: 0x11111B)
    static let surface0 = Color(hex: 0x313244)
    static let surface1 = Color(hex: 0x45475A)
    static let overlay0 = Color(hex: 0x6C7086)
    static let subtext0 = Color(hex: 0xA6ADC8)
    static let text = Color(hex: 0xCDD6F4)
    static let blue = Color(hex: 0x89B4FA)
    static let green = Color(hex: 0xA6E3A1)
    static let yellow = Color(hex: 0xF9E2AF)
    static let red = Color(hex: 0xF38BA8)
    static let mauve = Color(hex: 0xCBA6F7)
    static let teal = Color(hex: 0x94E2D5)

    static let hexBase: UInt32 = 0x1E1E2E
    static let hexText: UInt32 = 0xCDD6F4
    static let hexCursor: UInt32 = 0x89B4FA
}

extension Color {
    init(hex: UInt32, alpha: Double = 1.0) {
        let r = Double((hex >> 16) & 0xFF) / 255.0
        let g = Double((hex >> 8) & 0xFF) / 255.0
        let b = Double(hex & 0xFF) / 255.0
        self.init(.sRGB, red: r, green: g, blue: b, opacity: alpha)
    }
}

// MARK: - Serial Port Info

struct SerialPortInfo: Identifiable, Hashable, Codable, Sendable {
    var id: String { path }
    let path: String
    let ttyDevice: String
    let productName: String?
    let vendorName: String?
    let usbSerialNumber: String?
    let isSystemPort: Bool
    var isVirtual: Bool = false

    var shortDeviceName: String {
        (path as NSString).lastPathComponent
    }

    var displayName: String {
        if let productName, !productName.isEmpty {
            return "\(productName) (\(shortDeviceName))"
        }
        if !ttyDevice.isEmpty {
            return "\(ttyDevice) (\(shortDeviceName))"
        }
        return shortDeviceName
    }

    var detailSubtitle: String {
        var parts: [String] = []
        if let vendorName, !vendorName.isEmpty {
            parts.append(vendorName)
        }
        if let usbSerialNumber, !usbSerialNumber.isEmpty {
            parts.append("S/N: \(usbSerialNumber)")
        }
        return parts.joined(separator: " • ")
    }
}

// MARK: - Serial Parameters

enum DataBits: Int, CaseIterable, Codable, Hashable, Sendable {
    case five = 5
    case six = 6
    case seven = 7
    case eight = 8

    var label: String { "\(rawValue)" }
}

enum Parity: String, CaseIterable, Codable, Hashable, Sendable {
    case none = "N"
    case even = "E"
    case odd = "O"

    var shortCode: String { rawValue }

    var displayName: String {
        switch self {
        case .none: return "None (N)"
        case .even: return "Even (E)"
        case .odd: return "Odd (O)"
        }
    }
}

enum StopBits: Int, CaseIterable, Codable, Hashable, Sendable {
    case one = 1
    case two = 2

    var label: String { "\(rawValue)" }
}

enum BackspaceMode: String, CaseIterable, Codable, Hashable, Sendable {
    case del = "del"
    case bs = "bs"

    var displayName: String {
        switch self {
        case .del: return "DEL (0x7F)"
        case .bs: return "BS (0x08)"
        }
    }

    var shortLabel: String {
        switch self {
        case .del: return "DEL"
        case .bs: return "BS"
        }
    }

    /// Remaps outgoing terminal bytes according to the selected backspace mode.
    /// SwiftTerm emits 0x7F (DEL) for the Backspace key; in `.bs` mode, 0x7F is translated to 0x08 (BS / Ctrl-H).
    func transformOutgoing(_ data: Data) -> Data {
        switch self {
        case .del:
            return data
        case .bs:
            guard data.contains(0x7F) else { return data }
            return Data(data.map { $0 == 0x7F ? 0x08 : $0 })
        }
    }
}

struct SerialSettings: Equatable, Codable, Sendable {
    var baudRate: Int
    var dataBits: DataBits
    var parity: Parity
    var stopBits: StopBits
    var backspaceMode: BackspaceMode

    init(
        baudRate: Int = 115200,
        dataBits: DataBits = .eight,
        parity: Parity = .none,
        stopBits: StopBits = .one,
        backspaceMode: BackspaceMode = .del
    ) {
        self.baudRate = baudRate
        self.dataBits = dataBits
        self.parity = parity
        self.stopBits = stopBits
        self.backspaceMode = backspaceMode
    }

    private enum CodingKeys: String, CodingKey {
        case baudRate, dataBits, parity, stopBits, backspaceMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.baudRate = try container.decode(Int.self, forKey: .baudRate)
        self.dataBits = try container.decode(DataBits.self, forKey: .dataBits)
        self.parity = try container.decode(Parity.self, forKey: .parity)
        self.stopBits = try container.decode(StopBits.self, forKey: .stopBits)
        self.backspaceMode = try container.decodeIfPresent(BackspaceMode.self, forKey: .backspaceMode) ?? .del
    }

    var shortDescription: String {
        "\(baudRate) \(dataBits.rawValue)\(parity.shortCode)\(stopBits.rawValue)"
    }

    static let standardBaudRates: [Int] = [
        300, 1200, 2400, 4800, 9600, 19200,
        38400, 57600, 115200, 230400, 460800, 921600
    ]
}

// MARK: - Serial Profile

struct SerialProfile: Identifiable, Hashable, Codable, Sendable {
    let id: UUID
    var name: String
    var baudRate: Int
    var dataBits: DataBits
    var parity: Parity
    var stopBits: StopBits
    var backspaceMode: BackspaceMode

    init(
        id: UUID = UUID(),
        name: String,
        baudRate: Int,
        dataBits: DataBits = .eight,
        parity: Parity = .none,
        stopBits: StopBits = .one,
        backspaceMode: BackspaceMode = .del
    ) {
        self.id = id
        self.name = name
        self.baudRate = baudRate
        self.dataBits = dataBits
        self.parity = parity
        self.stopBits = stopBits
        self.backspaceMode = backspaceMode
    }

    private enum CodingKeys: String, CodingKey {
        case id, name, baudRate, dataBits, parity, stopBits, backspaceMode
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(UUID.self, forKey: .id)
        self.name = try container.decode(String.self, forKey: .name)
        self.baudRate = try container.decode(Int.self, forKey: .baudRate)
        self.dataBits = try container.decode(DataBits.self, forKey: .dataBits)
        self.parity = try container.decode(Parity.self, forKey: .parity)
        self.stopBits = try container.decode(StopBits.self, forKey: .stopBits)
        self.backspaceMode = try container.decodeIfPresent(BackspaceMode.self, forKey: .backspaceMode) ?? .del
    }

    var settings: SerialSettings {
        SerialSettings(
            baudRate: baudRate,
            dataBits: dataBits,
            parity: parity,
            stopBits: stopBits,
            backspaceMode: backspaceMode
        )
    }

    var summary: String {
        backspaceMode == .bs ? "\(settings.shortDescription) BS" : settings.shortDescription
    }

    func matches(_ settings: SerialSettings) -> Bool {
        baudRate == settings.baudRate &&
        dataBits == settings.dataBits &&
        parity == settings.parity &&
        stopBits == settings.stopBits &&
        backspaceMode == settings.backspaceMode
    }

    static let defaultProfiles: [SerialProfile] = [
        SerialProfile(name: "Standard 9600", baudRate: 9600, dataBits: .eight, parity: .none, stopBits: .one),
        SerialProfile(name: "High-Speed 115200", baudRate: 115200, dataBits: .eight, parity: .none, stopBits: .one),
        SerialProfile(name: "Console 38400", baudRate: 38400, dataBits: .eight, parity: .none, stopBits: .one),
        SerialProfile(name: "Console 57600", baudRate: 57600, dataBits: .eight, parity: .none, stopBits: .one)
    ]
}

// MARK: - Connection State

enum ConnectionState: Equatable, Sendable {
    case disconnected
    case connected(SerialPortInfo)
    case reconnecting(target: SerialPortInfo, attempt: Int)

    var isConnected: Bool {
        if case .connected = self { return true }
        return false
    }

    var isReconnecting: Bool {
        if case .reconnecting = self { return true }
        return false
    }

    var isActiveOrReconnecting: Bool {
        switch self {
        case .disconnected: return false
        case .connected, .reconnecting: return true
        }
    }

    var activePort: SerialPortInfo? {
        switch self {
        case .disconnected: return nil
        case .connected(let port): return port
        case .reconnecting(let target, _): return target
        }
    }
}

// MARK: - UserDefaults Keys & Profile Store

enum PreferenceKeys {
    static let profiles = "SerialTerm.profiles"
    static let showSystemPorts = "SerialTerm.showSystemPorts"
    static let enableVirtualPort = "SerialTerm.enableVirtualPort"
    static let autoReconnect = "SerialTerm.autoReconnect"
    static let stripANSI = "SerialTerm.stripANSI"
    static let timestampLines = "SerialTerm.timestampLines"
    static let autoStartLogging = "SerialTerm.autoStartLogging"
    static let logDirectoryPath = "SerialTerm.logDirectoryPath"
    static let lastSelectedPortPath = "SerialTerm.lastSelectedPortPath"
    static let lastBaudRate = "SerialTerm.lastBaudRate"
    static let lastBackspaceMode = "SerialTerm.lastBackspaceMode"
    static let localEcho = "SerialTerm.localEcho"
    static let confirmPaste = "SerialTerm.confirmPaste"
    static let terminalFontSize = "SerialTerm.terminalFontSize"
    static let autoCheckUpdates = "SerialTerm.autoCheckUpdates"
    static let lastUpdateCheckDate = "SerialTerm.lastUpdateCheckDate"
    static let skippedUpdateVersion = "SerialTerm.skippedUpdateVersion"
}

// MARK: - Clipboard Preview

struct ClipboardPreview: Identifiable, Equatable, Sendable {
    let id: UUID
    let text: String
    let lineCount: Int
    let charCount: Int
    let hasNewlines: Bool
    let menuTitle: String
    let menuSubtitle: String

    init?(text: String, id: UUID = UUID()) {
        guard !text.isEmpty else { return nil }
        self.id = id
        self.text = text
        self.charCount = text.count
        self.hasNewlines = text.contains("\n") || text.contains("\r")

        let normalized = text
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        var rawLines = normalized.components(separatedBy: "\n")
        // Don't count a single trailing newline as an extra empty line for the display count
        if rawLines.count > 1 && rawLines.last?.isEmpty == true {
            rawLines.removeLast()
        }
        let lines = max(1, rawLines.count)
        self.lineCount = lines
        self.menuTitle = lines > 1 ? "Paste (\(lines) lines)" : "Paste"

        let collapsed = normalized
            .replacingOccurrences(of: "\n", with: " ↵ ")
            .replacingOccurrences(of: "\t", with: " ")
            .trimmingCharacters(in: .whitespaces)
        let maxPreviewLength = 52
        if collapsed.count > maxPreviewLength {
            self.menuSubtitle = String(collapsed.prefix(maxPreviewLength - 1)) + "…"
        } else if collapsed.isEmpty {
            self.menuSubtitle = hasNewlines ? "↵ (newline)" : "(whitespace)"
        } else {
            self.menuSubtitle = collapsed
        }
    }

    var statsSummary: String {
        let lineWord = lineCount == 1 ? "line" : "lines"
        let charWord = charCount == 1 ? "char" : "chars"
        return "\(lineCount) \(lineWord) • \(charCount) \(charWord)"
    }
}

enum ProfileStore {
    static func load() -> [SerialProfile] {
        guard let data = UserDefaults.standard.data(forKey: PreferenceKeys.profiles),
              let decoded = try? JSONDecoder().decode([SerialProfile].self, from: data),
              !decoded.isEmpty else {
            let defaults = SerialProfile.defaultProfiles
            save(defaults)
            return defaults
        }
        return decoded
    }

    static func save(_ profiles: [SerialProfile]) {
        if let data = try? JSONEncoder().encode(profiles) {
            UserDefaults.standard.set(data, forKey: PreferenceKeys.profiles)
        }
    }
}
