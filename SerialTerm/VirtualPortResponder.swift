import Darwin
import Foundation

/// Creates a real POSIX PTY pair so the full serial pipeline (open, termios, DispatchSource I/O,
/// SwiftTerm rendering, SessionLogger, and auto-reconnect) can be tested without physical hardware.
final class VirtualPortResponder: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.huglab.SerialTerm.VirtualPTY", qos: .utility)
    private let lock = NSLock()

    private var masterFD: Int32 = -1
    private var slaveFD: Int32 = -1
    private var readSource: DispatchSourceRead?
    private var lineBuffer = ""

    private var _slavePath: String?
    private var _onSimulateUnplug: (@Sendable () -> Void)?

    private static let pingDateFormatter: DateFormatter = {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "HH:mm:ss.SSS"
        return df
    }()

    var onSimulateUnplug: (@Sendable () -> Void)? {
        get { lock.withLock { _onSimulateUnplug } }
        set { lock.withLock { _onSimulateUnplug = newValue } }
    }

    var slavePath: String? {
        lock.withLock { _slavePath }
    }

    var portInfo: SerialPortInfo? {
        guard let path = slavePath else { return nil }
        return SerialPortInfo(
            path: path,
            ttyDevice: (path as NSString).lastPathComponent,
            productName: "Virtual Test Console (PTY)",
            vendorName: "Zerial Simulator",
            usbSerialNumber: "VIRTUAL-PTY-01",
            isSystemPort: false,
            isVirtual: true
        )
    }

    func start() {
        queue.sync {
            openPTYOnQueue()
        }
    }

    func stop() {
        queue.sync {
            closePTYOnQueue()
        }
    }

    func sendWelcomeBanner(settingsDescription: String) {
        queue.async { [weak self] in
            guard let self, self.masterFD >= 0 else { return }
            let banner = """
            \r\n\u{1B}[1;34m╔══════════════════════════════════════════════════╗\u{1B}[0m
            \u{1B}[1;34m║\u{1B}[0m   \u{1B}[1;32mZerial Virtual Test Console\u{1B}[0m (\u{1B}[36m\(settingsDescription)\u{1B}[0m)    \u{1B}[1;34m║\u{1B}[0m
            \u{1B}[1;34m╚══════════════════════════════════════════════════╝\u{1B}[0m
            Type \u{1B}[33mhelp\u{1B}[0m for commands, or type freely to echo.\r\n\r\n\u{1B}[32mserial>\u{1B}[0m 
            """
            self.writeToMaster(banner)
        }
    }

    private func openPTYOnQueue() {
        closePTYOnQueue()

        var master: Int32 = -1
        var slave: Int32 = -1
        var nameBuffer = [CChar](repeating: 0, count: Int(PATH_MAX))

        guard openpty(&master, &slave, &nameBuffer, nil, nil) == 0 else {
            return
        }

        // Put PTY into raw mode so it behaves like a serial line
        var term = termios()
        if tcgetattr(slave, &term) == 0 {
            cfmakeraw(&term)
            tcsetattr(slave, TCSANOW, &term)
        }

        let flags = fcntl(master, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(master, F_SETFL, flags | O_NONBLOCK)
        }

        self.masterFD = master
        self.slaveFD = slave
        let nameLen = strnlen(nameBuffer, nameBuffer.count)
        let nameBytes = nameBuffer.prefix(nameLen).map { UInt8(bitPattern: $0) }
        let path = String(decoding: nameBytes, as: UTF8.self)
        lock.withLock { _slavePath = path }

        let source = DispatchSource.makeReadSource(fileDescriptor: master, queue: queue)
        source.setEventHandler { [weak self] in
            self?.handleMasterRead()
        }
        source.setCancelHandler {
            if master >= 0 { Darwin.close(master) }
            if slave >= 0 { Darwin.close(slave) }
        }
        self.readSource = source
        source.resume()
    }

    private func closePTYOnQueue() {
        if let source = readSource {
            readSource = nil
            masterFD = -1
            slaveFD = -1
            source.cancel()
        } else {
            if masterFD >= 0 {
                Darwin.close(masterFD)
                masterFD = -1
            }
            if slaveFD >= 0 {
                Darwin.close(slaveFD)
                slaveFD = -1
            }
        }
        lock.withLock { _slavePath = nil }
        lineBuffer.removeAll(keepingCapacity: false)
    }

    private func handleMasterRead() {
        guard masterFD >= 0 else { return }
        var buffer = [UInt8](repeating: 0, count: 1024)
        while true {
            let count = Darwin.read(masterFD, &buffer, buffer.count)
            if count > 0 {
                let chunk = String(decoding: buffer[0..<count], as: UTF8.self)
                processInput(chunk)
            } else {
                break
            }
        }
    }

    private func processInput(_ text: String) {
        for ch in text {
            if ch == "\r" || ch == "\n" {
                writeToMaster("\r\n")
                let cmd = lineBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                lineBuffer.removeAll(keepingCapacity: false)
                handleCommand(cmd)
            } else if ch == "\u{7F}" || ch == "\u{08}" {
                if !lineBuffer.isEmpty {
                    lineBuffer.removeLast()
                    writeToMaster("\u{08} \u{08}")
                }
            } else if ch == "\u{03}" {
                // Ctrl+C
                lineBuffer.removeAll(keepingCapacity: false)
                writeToMaster("^C\r\n\u{1B}[32mserial>\u{1B}[0m ")
            } else {
                lineBuffer.append(ch)
                writeToMaster(String(ch))
            }
        }
    }

    private func handleCommand(_ cmd: String) {
        switch cmd.lowercased() {
        case "":
            writeToMaster("\u{1B}[32mserial>\u{1B}[0m ")
        case "help":
            let help = """
            Available test commands:
              \u{1B}[36mhelp\u{1B}[0m    - Show this help message
              \u{1B}[36mcolors\u{1B}[0m  - Test ANSI colors and formatting
              \u{1B}[36mping\u{1B}[0m    - Reply with PONG + timestamp
              \u{1B}[36munplug\u{1B}[0m  - Simulate unplug + reconnect after 2s\r\n
            """
            writeToMaster(help)
            writeToMaster("\u{1B}[32mserial>\u{1B}[0m ")
        case "colors":
            let palette = (0..<8).map { "\u{1B}[4\($0)m  \($0)  \u{1B}[0m" }.joined(separator: " ")
            let bright = (0..<8).map { "\u{1B}[1;3\($0)mANSI-\($0)\u{1B}[0m" }.joined(separator: " ")
            writeToMaster("\(palette)\r\n\(bright)\r\n\u{1B}[32mserial>\u{1B}[0m ")
        case "ping":
            let ts = Self.pingDateFormatter.string(from: Date())
            writeToMaster("\u{1B}[35mPONG\u{1B}[0m @ \(ts)\r\n\u{1B}[32mserial>\u{1B}[0m ")
        case "unplug":
            writeToMaster("\u{1B}[33mSimulating virtual adapter unplug...\u{1B}[0m\r\n")
            closePTYOnQueue()
            onSimulateUnplug?()
            queue.asyncAfter(deadline: .now() + 2.0) { [weak self] in
                self?.openPTYOnQueue()
                self?.onSimulateUnplug?()
            }
        default:
            writeToMaster("Echo: \u{1B}[36m\(cmd)\u{1B}[0m\r\n\u{1B}[32mserial>\u{1B}[0m ")
        }
    }

    private func writeToMaster(_ text: String) {
        guard masterFD >= 0, let data = text.data(using: .utf8) else { return }
        data.withUnsafeBytes { raw in
            guard let ptr = raw.baseAddress else { return }
            _ = Darwin.write(masterFD, ptr, data.count)
        }
    }
}
