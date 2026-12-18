import AppKit
import Foundation

@MainActor
final class SessionLogger: ObservableObject {
    @Published private(set) var isLogging = false
    @Published private(set) var currentLogURL: URL?
    @Published private(set) var lastError: String?

    @Published var stripANSI: Bool {
        didSet {
            UserDefaults.standard.set(stripANSI, forKey: PreferenceKeys.stripANSI)
            let value = stripANSI
            ioQueue.async { [state] in state.stripANSI = value }
        }
    }

    @Published var timestampLines: Bool {
        didSet {
            UserDefaults.standard.set(timestampLines, forKey: PreferenceKeys.timestampLines)
            let value = timestampLines
            ioQueue.async { [state] in state.timestampLines = value }
        }
    }

    @Published var autoStartLogging: Bool {
        didSet {
            UserDefaults.standard.set(autoStartLogging, forKey: PreferenceKeys.autoStartLogging)
        }
    }

    @Published var logDirectoryURL: URL {
        didSet {
            UserDefaults.standard.set(logDirectoryURL.path, forKey: PreferenceKeys.logDirectoryPath)
        }
    }

    private let ioQueue = DispatchQueue(label: "com.huglab.SerialTerm.SessionLogger", qos: .utility)
    private let state: LoggerIOState

    init() {
        let defaults = UserDefaults.standard
        let strip = defaults.object(forKey: PreferenceKeys.stripANSI) as? Bool ?? true
        let timestamps = defaults.object(forKey: PreferenceKeys.timestampLines) as? Bool ?? false
        let autoStart = defaults.object(forKey: PreferenceKeys.autoStartLogging) as? Bool ?? false

        let dirURL: URL
        if let savedPath = defaults.string(forKey: PreferenceKeys.logDirectoryPath), !savedPath.isEmpty {
            dirURL = URL(fileURLWithPath: savedPath, isDirectory: true)
        } else {
            let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first
                ?? URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true).appendingPathComponent("Documents", isDirectory: true)
            dirURL = docs.appendingPathComponent("SerialLogs", isDirectory: true)
        }

        self.stripANSI = strip
        self.timestampLines = timestamps
        self.autoStartLogging = autoStart
        self.logDirectoryURL = dirURL
        self.state = LoggerIOState(stripANSI: strip, timestampLines: timestamps, queue: ioQueue)
    }

    func startLogging(port: SerialPortInfo, settings: SerialSettings, profileName: String?) {
        guard !isLogging else { return }
        lastError = nil

        let directory = logDirectoryURL
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            lastError = "Failed to create log directory: \(error.localizedDescription)"
            return
        }

        let fileName = Self.makeFileName(port: port, profileName: profileName)
        let fileURL = directory.appendingPathComponent(fileName)

        let created = FileManager.default.createFile(atPath: fileURL.path, contents: nil)
        guard created else {
            lastError = "Failed to create log file: \(fileURL.lastPathComponent)"
            return
        }

        do {
            let handle = try FileHandle(forWritingTo: fileURL)
            let timestamp = Self.headerDateFormatter.string(from: Date())
            let header = "=== Log started: \(timestamp) | Port: \(port.path) | \(settings.shortDescription) ===\n"

            ioQueue.async { [state] in
                state.open(handle: handle)
                state.writeText(header, syncImmediately: true)
            }

            currentLogURL = fileURL
            isLogging = true
        } catch {
            lastError = "Failed to open log file: \(error.localizedDescription)"
        }
    }

    func stopLogging() {
        guard isLogging else { return }

        let timestamp = Self.headerDateFormatter.string(from: Date())
        let footer = "\n=== Log ended: \(timestamp) ===\n"

        ioQueue.sync { [state] in
            state.flushPendingBuffers()
            state.writeText(footer, syncImmediately: true)
            state.close()
        }

        isLogging = false
    }

    func stopLoggingSyncForTermination() {
        stopLogging()
    }

    nonisolated func logReceivedData(_ data: Data) {
        guard !data.isEmpty else { return }
        ioQueue.async { [state] in
            state.appendReceivedData(data)
        }
    }

    func logEvent(_ message: String) {
        guard isLogging else { return }
        let timeStr = Self.timeOnlyFormatter.string(from: Date())
        let line = "\n--- [\(timeStr)] \(message) ---\n"
        ioQueue.async { [state] in
            state.flushPendingBuffers()
            state.writeText(line, syncImmediately: true)
        }
    }

    func chooseLogDirectory() {
        let panel = NSOpenPanel()
        panel.title = "Choose Session Log Directory"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = logDirectoryURL

        if panel.runModal() == .OK, let url = panel.url {
            logDirectoryURL = url
            lastError = nil
        }
    }

    func openCurrentLogInFinder() {
        guard let url = currentLogURL else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    func openLogDirectoryInFinder() {
        try? FileManager.default.createDirectory(at: logDirectoryURL, withIntermediateDirectories: true)
        NSWorkspace.shared.open(logDirectoryURL)
    }

    // MARK: - Helpers

    static func makeFileName(port: SerialPortInfo, profileName: String?) -> String {
        let datePart = fileDateFormatter.string(from: Date())
        let rawLabel = (profileName?.isEmpty == false ? profileName! : port.shortDeviceName)
        let sanitized = sanitizeFileComponent(rawLabel)
        return "\(datePart)_\(sanitized).log"
    }

    nonisolated static func sanitizeFileComponent(_ input: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = input.unicodeScalars.map { scalar -> Character in
            if allowed.contains(scalar) {
                return Character(scalar)
            }
            return "-"
        }
        let collapsed = String(mapped)
            .replacingOccurrences(of: "-+", with: "-", options: .regularExpression)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
        return collapsed.isEmpty ? "serial" : collapsed
    }

    private static let fileDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd_HH-mm-ss"
        return f
    }()

    private static let headerDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return f
    }()

    private static let timeOnlyFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()
}

// MARK: - Thread-safe IO State (accessed exclusively on ioQueue)

private final class LoggerIOState: @unchecked Sendable {
    var stripANSI: Bool
    var timestampLines: Bool

    private let queue: DispatchQueue
    private var fileHandle: FileHandle?
    private var syncTimer: DispatchSourceTimer?
    private var hasUnsyncedWrites = false

    private var pendingBuffer = Data()
    private var isAtLineStart = true

    // Non-greedy OSC (BEL or ST terminated), CSI, 3-byte charset designations, and 2-byte ESC sequences
    private static let oscRegex = try! NSRegularExpression(pattern: "\u{1B}\\][^\u{07}\u{1B}]*?(?:\u{07}|\u{1B}\\\\)")
    private static let csiRegex = try! NSRegularExpression(pattern: "\u{1B}\\[[0-9;?]*[ -/]*[@-~]")
    private static let charsetRegex = try! NSRegularExpression(pattern: "\u{1B}[()*+][0-9A-Za-z]")
    private static let otherEscRegex = try! NSRegularExpression(pattern: "\u{1B}[@-Z\\\\-_]")

    private static let lineTimestampFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init(stripANSI: Bool, timestampLines: Bool, queue: DispatchQueue) {
        self.stripANSI = stripANSI
        self.timestampLines = timestampLines
        self.queue = queue
    }

    func open(handle: FileHandle) {
        close()
        fileHandle = handle
        pendingBuffer.removeAll(keepingCapacity: false)
        isAtLineStart = true
        hasUnsyncedWrites = false
        startSyncTimer()
    }

    func close() {
        stopSyncTimer()
        if hasUnsyncedWrites {
            try? fileHandle?.synchronize()
            hasUnsyncedWrites = false
        }
        try? fileHandle?.close()
        fileHandle = nil
        pendingBuffer.removeAll(keepingCapacity: false)
        isAtLineStart = true
    }

    private func startSyncTimer() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 1.5, repeating: 1.5, leeway: .milliseconds(250))
        timer.setEventHandler { [weak self] in
            guard let self, self.hasUnsyncedWrites else { return }
            try? self.fileHandle?.synchronize()
            self.hasUnsyncedWrites = false
        }
        syncTimer = timer
        timer.resume()
    }

    private func stopSyncTimer() {
        syncTimer?.cancel()
        syncTimer = nil
    }

    func writeText(_ text: String, syncImmediately: Bool = false) {
        guard let handle = fileHandle, let data = text.data(using: .utf8) else { return }
        try? handle.write(contentsOf: data)
        if syncImmediately {
            try? handle.synchronize()
            hasUnsyncedWrites = false
        } else {
            hasUnsyncedWrites = true
        }
        if let last = text.last {
            isAtLineStart = (last == "\n")
        }
    }

    func flushPendingBuffers() {
        guard !pendingBuffer.isEmpty else { return }
        let buffered = pendingBuffer
        pendingBuffer.removeAll(keepingCapacity: false)
        if stripANSI {
            let text = String(decoding: buffered, as: UTF8.self)
            let cleaned = Self.cleanANSI(in: text)
            if !cleaned.isEmpty {
                writeFormattedText(cleaned)
            }
        } else {
            writeRaw(buffered)
        }
    }

    func appendReceivedData(_ data: Data) {
        guard fileHandle != nil else { return }

        if !stripANSI && !timestampLines {
            writeRaw(data)
            return
        }

        var combined = Data()
        if !pendingBuffer.isEmpty {
            combined.append(pendingBuffer)
            pendingBuffer.removeAll(keepingCapacity: false)
        }
        combined.append(data)

        // Hold back trailing incomplete ESC sequence (if stripANSI) or incomplete UTF-8 multi-byte sequence
        var holdbackStart = combined.count
        if stripANSI, let escIndex = trailingIncompleteEscapeIndex(in: combined) {
            holdbackStart = min(holdbackStart, escIndex)
        }
        if let utf8Index = trailingIncompleteUTF8Index(in: combined[0..<holdbackStart]) {
            holdbackStart = min(holdbackStart, utf8Index)
        }

        if holdbackStart < combined.count {
            pendingBuffer = combined.subdata(in: holdbackStart..<combined.count)
            combined = combined.subdata(in: 0..<holdbackStart)
        }

        guard !combined.isEmpty else { return }
        let text = String(decoding: combined, as: UTF8.self)
        let processed = stripANSI ? Self.cleanANSI(in: text) : text
        if !processed.isEmpty {
            writeFormattedText(processed)
        }
    }

    private func writeRaw(_ data: Data) {
        guard let handle = fileHandle else { return }
        try? handle.write(contentsOf: data)
        hasUnsyncedWrites = true
    }

    private func writeFormattedText(_ text: String) {
        guard timestampLines else {
            writeText(text)
            return
        }

        let stamp = "[\(Self.lineTimestampFormatter.string(from: Date()))] "
        var output = ""
        output.reserveCapacity(text.count + 32)

        for ch in text {
            if isAtLineStart && ch != "\n" && ch != "\r" {
                output.append(stamp)
                isAtLineStart = false
            }
            output.append(ch)
            if ch == "\n" {
                isAtLineStart = true
            }
        }

        writeText(output)
    }

    static func cleanANSI(in input: String) -> String {
        var result = input
        let fullRange = { NSRange(result.startIndex..<result.endIndex, in: result) }
        result = oscRegex.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "")
        result = csiRegex.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "")
        result = charsetRegex.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "")
        result = otherEscRegex.stringByReplacingMatches(in: result, range: fullRange(), withTemplate: "")
        result = result.replacingOccurrences(of: "\r\n", with: "\n")
        result = result.replacingOccurrences(of: "\r", with: "\n")
        return result
    }

    private func trailingIncompleteEscapeIndex(in data: Data) -> Int? {
        let lookback = min(data.count, 128)
        let start = data.count - lookback
        guard let escIndex = data[start..<data.count].lastIndex(of: 0x1B) else {
            return nil
        }

        let tail = data[escIndex..<data.count]
        if tail.count == 1 {
            return escIndex
        }
        let second = tail[tail.index(after: tail.startIndex)]
        if second == UInt8(ascii: "[") {
            let params = tail.dropFirst(2)
            let terminated = params.contains { $0 >= 0x40 && $0 <= 0x7E }
            return terminated ? nil : escIndex
        } else if second == UInt8(ascii: "]") {
            let body = tail.dropFirst(2)
            if body.contains(0x07) { return nil }
            if let stEsc = body.lastIndex(of: 0x1B),
               body.index(after: stEsc) < body.endIndex,
               body[body.index(after: stEsc)] == UInt8(ascii: "\\") {
                return nil
            }
            return escIndex
        } else if second == UInt8(ascii: "(") || second == UInt8(ascii: ")") || second == UInt8(ascii: "*") || second == UInt8(ascii: "+") {
            return tail.count < 3 ? escIndex : nil
        }
        return nil
    }

    /// Returns the start index of a trailing truncated UTF-8 multi-byte sequence, if any.
    private func trailingIncompleteUTF8Index(in slice: Data.SubSequence) -> Int? {
        guard !slice.isEmpty else { return nil }
        let maxTail = min(slice.count, 3)
        let end = slice.endIndex

        for offset in 1...maxTail {
            let idx = end - offset
            let byte = slice[idx]
            if byte < 0x80 {
                return nil
            }
            if (byte & 0xC0) == 0xC0 {
                // Lead byte found; determine expected UTF-8 byte length
                let expectedLength: Int
                if (byte & 0xE0) == 0xC0 { expectedLength = 2 }
                else if (byte & 0xF0) == 0xE0 { expectedLength = 3 }
                else if (byte & 0xF8) == 0xF0 { expectedLength = 4 }
                else { return nil }

                return offset < expectedLength ? idx : nil
            }
        }
        return nil
    }
}
