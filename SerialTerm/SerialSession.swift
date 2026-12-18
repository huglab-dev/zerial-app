import Combine
import Darwin
import Foundation
import IOKit.serial

/// Owns the active POSIX file descriptor and separates read/write queues so TX backpressure
/// never stalls RX reads and closed/reused FDs can never be accessed by stale queued operations.
private final class SerialIOTransport: @unchecked Sendable {
    private let lock = NSLock()
    private let readQueue = DispatchQueue(label: "com.huglab.SerialTerm.SerialRead", qos: .userInteractive)
    private let writeQueue = DispatchQueue(label: "com.huglab.SerialTerm.SerialWrite", qos: .userInteractive)

    private var fd: Int32 = -1
    private var generation: UInt64 = 0
    private var readSource: DispatchSourceRead?

    var currentFD: Int32 {
        lock.withLock { fd }
    }

    func attach(
        fd newFD: Int32,
        onData: @escaping @Sendable (Data) -> Void,
        onDisconnect: @escaping @Sendable (String) -> Void
    ) {
        close()

        let gen: UInt64 = lock.withLock {
            generation &+= 1
            fd = newFD
            return generation
        }

        let source = DispatchSource.makeReadSource(fileDescriptor: newFD, queue: readQueue)
        source.setEventHandler { [weak self] in
            guard let self else { return }
            var buffer = [UInt8](repeating: 0, count: 4096)
            while true {
                let isCurrent = self.lock.withLock { self.fd == newFD && self.generation == gen }
                guard isCurrent else { break }

                let count = Darwin.read(newFD, &buffer, buffer.count)
                if count > 0 {
                    onData(Data(buffer[0..<count]))
                } else if count == 0 {
                    onDisconnect("Device disconnected (EOF)")
                    break
                } else {
                    let err = errno
                    if err == EAGAIN || err == EWOULDBLOCK {
                        break
                    }
                    if err == EINTR {
                        continue
                    }
                    if err == EIO || err == ENXIO || err == EBADF {
                        onDisconnect(String(cString: strerror(err)))
                    }
                    break
                }
            }
        }
        source.setCancelHandler {
            Darwin.close(newFD)
        }

        lock.withLock {
            readSource = source
        }
        source.resume()
    }

    func close() {
        let (sourceToCancel, orphanFD): (DispatchSourceRead?, Int32) = lock.withLock {
            generation &+= 1
            let src = readSource
            let oldFD = fd
            readSource = nil
            fd = -1
            return (src, src == nil ? oldFD : -1)
        }

        if let sourceToCancel {
            sourceToCancel.cancel()
        } else if orphanFD >= 0 {
            Darwin.close(orphanFD)
        }
    }

    func write(
        _ data: Data,
        onWriteError: @escaping @Sendable (String) -> Void
    ) {
        guard !data.isEmpty else { return }
        let (activeFD, gen) = lock.withLock { (fd, generation) }
        guard activeFD >= 0 else { return }

        writeQueue.async { [weak self] in
            guard let self else { return }
            var offset = 0
            let total = data.count
            var retries = 0

            data.withUnsafeBytes { rawBuffer in
                guard let basePtr = rawBuffer.baseAddress else { return }
                while offset < total {
                    let stillValid = self.lock.withLock { self.fd == activeFD && self.generation == gen }
                    guard stillValid else { return }

                    let written = Darwin.write(activeFD, basePtr.advanced(by: offset), total - offset)
                    if written > 0 {
                        offset += written
                        retries = 0
                    } else if written == -1 && (errno == EAGAIN || errno == EWOULDBLOCK || errno == EINTR) {
                        retries += 1
                        if retries > 500 {
                            onWriteError("Write timeout (TX buffer full)")
                            return
                        }
                        usleep(1000)
                    } else {
                        let err = errno
                        let stillCurrent = self.lock.withLock { self.fd == activeFD && self.generation == gen }
                        if stillCurrent {
                            onWriteError("Write error (\(String(cString: strerror(err))))")
                        }
                        return
                    }
                }
            }
        }
    }

    func sendBreak() {
        let (activeFD, gen) = lock.withLock { (fd, generation) }
        guard activeFD >= 0 else { return }

        writeQueue.async { [weak self] in
            guard let self else { return }
            let stillValid = self.lock.withLock { self.fd == activeFD && self.generation == gen }
            guard stillValid else { return }
            _ = tcsendbreak(activeFD, 0)
        }
    }

    func withActiveFD<T>(_ body: (Int32) throws -> T) rethrows -> T? {
        try lock.withLock {
            guard fd >= 0 else { return nil }
            return try body(fd)
        }
    }

    deinit {
        close()
    }
}

@MainActor
final class SerialSession: ObservableObject {
    @Published private(set) var state: ConnectionState = .disconnected
    @Published private(set) var lastError: String?
    @Published var settings: SerialSettings

    @Published var autoReconnectEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoReconnectEnabled, forKey: PreferenceKeys.autoReconnect)
        }
    }

    @Published var localEchoEnabled: Bool {
        didSet {
            UserDefaults.standard.set(localEchoEnabled, forKey: PreferenceKeys.localEcho)
        }
    }

    /// Called on MainActor in strict FIFO order when bytes arrive or status messages are emitted.
    var onTerminalOutput: ((Data) -> Void)?

    private let transport = SerialIOTransport()
    private let logger: SessionLogger
    private weak var portMonitor: PortMonitor?

    private var reconnectTimer: Timer?
    private var pendingReconnectWork: Task<Void, Never>?
    private var isAttemptingOpen = false
    private var portUpdateCancellable: AnyCancellable?
    private var currentProfileName: String?

    init(
        portMonitor: PortMonitor,
        logger: SessionLogger,
        initialSettings: SerialSettings = SerialSettings()
    ) {
        self.portMonitor = portMonitor
        self.logger = logger
        self.settings = initialSettings

        let defaults = UserDefaults.standard
        let savedAutoReconnect = defaults.object(forKey: PreferenceKeys.autoReconnect) as? Bool
        self.autoReconnectEnabled = savedAutoReconnect ?? true
        self.localEchoEnabled = defaults.bool(forKey: PreferenceKeys.localEcho)

        portUpdateCancellable = portMonitor.portsUpdated
            .receive(on: DispatchQueue.main)
            .sink { [weak self] allPorts in
                self?.handlePortsUpdated(allPorts)
            }
    }

    func setProfileName(_ name: String?) {
        currentProfileName = name
    }

    // MARK: - Connect / Disconnect

    func connect(to port: SerialPortInfo, settings: SerialSettings? = nil, profileName: String? = nil) {
        if let settings {
            self.settings = settings
        }
        if let profileName {
            self.currentProfileName = profileName
        }

        cancelReconnectTimers()
        transport.close()
        lastError = nil

        do {
            try openAndConfigurePort(port, settings: self.settings)
            state = .connected(port)
            UserDefaults.standard.set(port.path, forKey: PreferenceKeys.lastSelectedPortPath)

            emitTerminalNotice("--- Connected: \(port.path) @ \(self.settings.shortDescription) ---", colorCode: "32")

            if port.isVirtual {
                portMonitor?.virtualResponder.sendWelcomeBanner(settingsDescription: self.settings.shortDescription)
            }

            if logger.autoStartLogging && !logger.isLogging {
                logger.startLogging(port: port, settings: self.settings, profileName: currentProfileName)
            }
        } catch {
            state = .disconnected
            lastError = error.localizedDescription
            emitTerminalNotice("--- Connection error: \(error.localizedDescription) ---", colorCode: "31")
        }
    }

    func disconnect(userInitiated: Bool = true) {
        cancelReconnectTimers()
        transport.close()

        if userInitiated {
            let wasActive = state.isActiveOrReconnecting
            state = .disconnected
            lastError = nil
            if wasActive {
                emitTerminalNotice("--- Disconnected ---", colorCode: "90")
                if logger.isLogging {
                    logger.stopLogging()
                }
            }
        } else {
            state = .disconnected
        }
    }

    // MARK: - Live Settings & Control

    func updateSettings(
        baudRate: Int? = nil,
        dataBits: DataBits? = nil,
        parity: Parity? = nil,
        stopBits: StopBits? = nil,
        backspaceMode: BackspaceMode? = nil
    ) {
        var updated = settings
        if let baudRate { updated.baudRate = baudRate }
        if let dataBits { updated.dataBits = dataBits }
        if let parity { updated.parity = parity }
        if let stopBits { updated.stopBits = stopBits }
        if let backspaceMode { updated.backspaceMode = backspaceMode }

        guard updated != settings else { return }
        let termiosChanged =
            updated.baudRate != settings.baudRate ||
            updated.dataBits != settings.dataBits ||
            updated.parity != settings.parity ||
            updated.stopBits != settings.stopBits
        let backspaceChanged = updated.backspaceMode != settings.backspaceMode

        settings = updated
        UserDefaults.standard.set(updated.baudRate, forKey: PreferenceKeys.lastBaudRate)
        UserDefaults.standard.set(updated.backspaceMode.rawValue, forKey: PreferenceKeys.lastBackspaceMode)

        if termiosChanged {
            let isVirtual = state.activePort?.isVirtual ?? false
            do {
                let applied: Bool? = try transport.withActiveFD { fd in
                    try Self.applyTermios(fd: fd, settings: updated, isVirtual: isVirtual)
                    return true
                }
                if applied == true {
                    lastError = nil
                    if case .connected(let port) = state {
                        logger.logEvent("Parameters updated: \(updated.shortDescription) (\(port.shortDeviceName))")
                    }
                }
            } catch {
                lastError = "Failed to update settings: \(error.localizedDescription)"
            }
        }

        if backspaceChanged, case .connected(let port) = state {
            logger.logEvent("Backspace mode updated: \(updated.backspaceMode.displayName) (\(port.shortDeviceName))")
        }
    }

    func send(_ data: Data) {
        guard !data.isEmpty, state.isConnected else { return }

        let outgoing = settings.backspaceMode.transformOutgoing(data)

        if localEchoEnabled {
            onTerminalOutput?(outgoing)
        }

        transport.write(outgoing) { [weak self] errorReason in
            DispatchQueue.main.async { [weak self] in
                self?.handleUnexpectedDisconnect(reason: errorReason)
            }
        }
    }

    func sendBreak() {
        guard state.isConnected else { return }
        transport.sendBreak()
    }

    // MARK: - POSIX Open & Termios

    private func openAndConfigurePort(_ port: SerialPortInfo, settings: SerialSettings) throws {
        let fd = Darwin.open(port.path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else {
            throw SerialError.posix(errno, action: "open(\(port.path))")
        }

        if ioctl(fd, TIOCEXCL) == -1 {
            let err = errno
            Darwin.close(fd)
            throw SerialError.posix(err, action: "TIOCEXCL")
        }

        do {
            try Self.applyTermios(fd: fd, settings: settings, isVirtual: port.isVirtual)
        } catch {
            Darwin.close(fd)
            throw error
        }

        let sessionLogger = self.logger
        transport.attach(
            fd: fd,
            onData: { [weak self] data in
                // Log directly on serial read queue (strict FIFO)
                sessionLogger.logReceivedData(data)
                // Dispatch to main queue (strict FIFO unlike unstructured Task)
                DispatchQueue.main.async { [weak self] in
                    self?.onTerminalOutput?(data)
                }
            },
            onDisconnect: { [weak self] reason in
                DispatchQueue.main.async { [weak self] in
                    self?.handleUnexpectedDisconnect(reason: reason)
                }
            }
        )
    }

    private nonisolated static func applyTermios(fd: Int32, settings: SerialSettings, isVirtual: Bool) throws {
        var options = termios()
        guard tcgetattr(fd, &options) == 0 else {
            throw SerialError.posix(errno, action: "tcgetattr")
        }

        cfmakeraw(&options)
        options.c_cflag |= tcflag_t(CLOCAL | CREAD)

        // Data bits
        options.c_cflag &= ~tcflag_t(CSIZE)
        switch settings.dataBits {
        case .five: options.c_cflag |= tcflag_t(CS5)
        case .six: options.c_cflag |= tcflag_t(CS6)
        case .seven: options.c_cflag |= tcflag_t(CS7)
        case .eight: options.c_cflag |= tcflag_t(CS8)
        }

        // Parity
        switch settings.parity {
        case .none:
            options.c_cflag &= ~tcflag_t(PARENB | PARODD)
        case .even:
            options.c_cflag |= tcflag_t(PARENB)
            options.c_cflag &= ~tcflag_t(PARODD)
        case .odd:
            options.c_cflag |= tcflag_t(PARENB | PARODD)
        }

        // Stop bits
        switch settings.stopBits {
        case .one: options.c_cflag &= ~tcflag_t(CSTOPB)
        case .two: options.c_cflag |= tcflag_t(CSTOPB)
        }

        // Disable software flow control
        options.c_iflag &= ~tcflag_t(IXON | IXOFF | IXANY)

        // Non-blocking read control chars
        withUnsafeMutablePointer(to: &options.c_cc) { ccPtr in
            let raw = UnsafeMutableRawPointer(ccPtr).assumingMemoryBound(to: cc_t.self)
            raw[Int(VMIN)] = 1
            raw[Int(VTIME)] = 0
        }

        let useCustomSpeed = settings.baudRate > 230400 || cfsetspeed(&options, speed_t(settings.baudRate)) != 0
        if useCustomSpeed {
            _ = cfsetspeed(&options, speed_t(B9600))
        }

        guard tcsetattr(fd, TCSANOW, &options) == 0 else {
            throw SerialError.posix(errno, action: "tcsetattr")
        }

        // Virtual PTYs don't have a hardware UART clock, so IOSSIOSPEED is only applied to real serial ports.
        if useCustomSpeed && !isVirtual {
            var customBaud = speed_t(settings.baudRate)
            if ioctl(fd, Self.iossiospeedRequest, &customBaud) == -1 {
                throw SerialError.posix(errno, action: "IOSSIOSPEED(\(settings.baudRate))")
            }
        }
    }

    // MARK: - Auto-Reconnect

    private func handleUnexpectedDisconnect(reason: String) {
        guard case .connected(let lostPort) = state else { return }

        transport.close()
        lastError = reason

        if logger.isLogging {
            logger.logEvent("Connection lost (\(lostPort.shortDeviceName)): \(reason)")
        }

        guard autoReconnectEnabled else {
            state = .disconnected
            emitTerminalNotice("--- Connection lost: \(reason) ---", colorCode: "31")
            if logger.isLogging {
                logger.stopLogging()
            }
            return
        }

        state = .reconnecting(target: lostPort, attempt: 1)
        emitTerminalNotice("--- Connection lost (\(lostPort.shortDeviceName)). Waiting to reconnect... ---", colorCode: "33")
        startReconnectTimer()
    }

    private func startReconnectTimer() {
        reconnectTimer?.invalidate()
        reconnectTimer = Timer.scheduledTimer(withTimeInterval: 1.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.evaluateReconnectCandidate()
            }
        }
    }

    private func cancelReconnectTimers() {
        reconnectTimer?.invalidate()
        reconnectTimer = nil
        pendingReconnectWork?.cancel()
        pendingReconnectWork = nil
        isAttemptingOpen = false
    }

    private func handlePortsUpdated(_ allPorts: [SerialPortInfo]) {
        if case .reconnecting(let target, _) = state {
            if let match = Self.findMatchingPort(for: target, in: allPorts) {
                scheduleReconnectAttempt(to: match)
            }
        } else if case .connected(let activePort) = state {
            // If IOKit reports the active port disappeared, trigger reconnect proactively
            let stillPresent = allPorts.contains { $0.path == activePort.path }
            if !stillPresent {
                handleUnexpectedDisconnect(reason: "USB device unplugged")
            }
        }
    }

    private func evaluateReconnectCandidate() {
        guard case .reconnecting(let target, let attempt) = state, !isAttemptingOpen else { return }
        portMonitor?.refreshPorts()
        let available = portMonitor?.allPorts ?? []

        if let match = Self.findMatchingPort(for: target, in: available) {
            scheduleReconnectAttempt(to: match)
        } else {
            state = .reconnecting(target: target, attempt: attempt + 1)
        }
    }

    private func scheduleReconnectAttempt(to matchedPort: SerialPortInfo) {
        guard case .reconnecting(let target, let attempt) = state, !isAttemptingOpen else { return }
        isAttemptingOpen = true

        pendingReconnectWork?.cancel()
        pendingReconnectWork = Task { @MainActor [weak self] in
            // Wait 400 ms so macOS finishes creating the BSD device node after IOKit notification
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            guard case .reconnecting = self.state else {
                self.isAttemptingOpen = false
                return
            }

            do {
                try self.openAndConfigurePort(matchedPort, settings: self.settings)
                self.cancelReconnectTimers()
                self.state = .connected(matchedPort)
                self.lastError = nil

                self.emitTerminalNotice(
                    "--- Reconnected to \(matchedPort.shortDeviceName) @ \(self.settings.shortDescription) ---",
                    colorCode: "33"
                )
                if matchedPort.isVirtual {
                    self.portMonitor?.virtualResponder.sendWelcomeBanner(settingsDescription: self.settings.shortDescription)
                }
                if self.logger.isLogging {
                    self.logger.logEvent("Reconnected to \(matchedPort.shortDeviceName) @ \(self.settings.shortDescription)")
                }
            } catch {
                self.isAttemptingOpen = false
                self.state = .reconnecting(target: target, attempt: attempt + 1)
            }
        }
    }

    nonisolated static func findMatchingPort(for target: SerialPortInfo, in ports: [SerialPortInfo]) -> SerialPortInfo? {
        if let serial = target.usbSerialNumber, !serial.isEmpty {
            if let exactSerialAndProduct = ports.first(where: {
                $0.usbSerialNumber == serial && $0.productName == target.productName
            }) {
                return exactSerialAndProduct
            }
            if let serialOnly = ports.first(where: { $0.usbSerialNumber == serial }) {
                return serialOnly
            }
        }
        return ports.first(where: { $0.path == target.path })
    }

    private func emitTerminalNotice(_ message: String, colorCode: String) {
        let formatted = "\r\n\u{1B}[\(colorCode)m\(message)\u{1B}[0m\r\n"
        if let data = formatted.data(using: .utf8) {
            onTerminalOutput?(data)
        }
    }

    private nonisolated static let iossiospeedRequest: UInt = {
        // _IOW('T', 2, speed_t) on Darwin
        let iocIn: UInt = 0x80000000
        let size = UInt(MemoryLayout<speed_t>.size)
        return iocIn | (size << 16) | (UInt(Character("T").asciiValue!) << 8) | 2
    }()
}

enum SerialError: LocalizedError {
    case posix(Int32, action: String)

    var errorDescription: String? {
        switch self {
        case .posix(let code, let action):
            return "\(action): \(String(cString: strerror(code))) (\(code))"
        }
    }
}
