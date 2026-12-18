import Combine
import Foundation
import IOKit
import IOKit.serial
import IOKit.usb

/// Nonisolated container that owns IOKit notification resources so `PortMonitor.deinit`
/// can tear them down safely without touching `@MainActor`-isolated state.
private final class IOKitNotificationBox: @unchecked Sendable {
    private let lock = NSLock()
    let queue = DispatchQueue(label: "com.huglab.SerialTerm.PortMonitor", qos: .utility)

    private var notificationPort: IONotificationPortRef?
    private var matchedIterator: io_iterator_t = 0
    private var terminatedIterator: io_iterator_t = 0
    private var onChange: (@Sendable () -> Void)?

    func start(onChange: @escaping @Sendable () -> Void) {
        lock.withLock {
            guard notificationPort == nil else { return }
            self.onChange = onChange

            guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
            notificationPort = port
            IONotificationPortSetDispatchQueue(port, queue)

            let context = Unmanaged.passUnretained(self).toOpaque()

            if let matchDict = IOServiceMatching(kIOSerialBSDServiceValue) {
                var iterator: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(
                    port,
                    kIOFirstMatchNotification,
                    matchDict,
                    ioKitBoxCallback,
                    context,
                    &iterator
                )
                if kr == KERN_SUCCESS {
                    matchedIterator = iterator
                    Self.drainIterator(iterator)
                }
            }

            if let termDict = IOServiceMatching(kIOSerialBSDServiceValue) {
                var iterator: io_iterator_t = 0
                let kr = IOServiceAddMatchingNotification(
                    port,
                    kIOTerminatedNotification,
                    termDict,
                    ioKitBoxCallback,
                    context,
                    &iterator
                )
                if kr == KERN_SUCCESS {
                    terminatedIterator = iterator
                    Self.drainIterator(iterator)
                }
            }
        }
    }

    func stop() {
        lock.withLock {
            onChange = nil
            if matchedIterator != 0 {
                IOObjectRelease(matchedIterator)
                matchedIterator = 0
            }
            if terminatedIterator != 0 {
                IOObjectRelease(terminatedIterator)
                terminatedIterator = 0
            }
            if let port = notificationPort {
                IONotificationPortDestroy(port)
                notificationPort = nil
            }
        }
    }

    deinit {
        stop()
    }

    fileprivate func handleCallback(iterator: io_iterator_t) {
        Self.drainIterator(iterator)
        let callback = lock.withLock { onChange }
        callback?()
    }

    private static func drainIterator(_ iterator: io_iterator_t) {
        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            IOObjectRelease(service)
        }
    }
}

private func ioKitBoxCallback(refcon: UnsafeMutableRawPointer?, iterator: io_iterator_t) {
    guard let refcon else { return }
    let box = Unmanaged<IOKitNotificationBox>.fromOpaque(refcon).takeUnretainedValue()
    box.handleCallback(iterator: iterator)
}

@MainActor
final class PortMonitor: ObservableObject {
    @Published private(set) var allPorts: [SerialPortInfo] = []
    @Published private(set) var ports: [SerialPortInfo] = []

    @Published var showSystemPorts: Bool {
        didSet {
            UserDefaults.standard.set(showSystemPorts, forKey: PreferenceKeys.showSystemPorts)
            applyFilter()
        }
    }

    @Published var enableVirtualPort: Bool {
        didSet {
            UserDefaults.standard.set(enableVirtualPort, forKey: PreferenceKeys.enableVirtualPort)
            if enableVirtualPort {
                virtualResponder.start()
            } else {
                virtualResponder.stop()
            }
            refreshPorts()
        }
    }

    let virtualResponder = VirtualPortResponder()

    /// Emits the full list of currently attached `/dev/cu.*` ports whenever IOKit reports a change.
    let portsUpdated = PassthroughSubject<[SerialPortInfo], Never>()

    private let ioKitBox = IOKitNotificationBox()

    private nonisolated static let systemPortPatterns = [
        "bluetooth",
        "debug-console",
        "wlan-debug"
    ]

    init(showSystemPorts: Bool? = nil) {
        if let showSystemPorts {
            self.showSystemPorts = showSystemPorts
        } else {
            self.showSystemPorts = UserDefaults.standard.bool(forKey: PreferenceKeys.showSystemPorts)
        }
        let virtualEnabled = UserDefaults.standard.bool(forKey: PreferenceKeys.enableVirtualPort)
        self.enableVirtualPort = virtualEnabled
        self.virtualResponder.onSimulateUnplug = { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshPorts()
            }
        }
        if virtualEnabled {
            self.virtualResponder.start()
        }
        start()
    }

    deinit {
        ioKitBox.stop()
        virtualResponder.stop()
    }

    func start() {
        ioKitBox.start { [weak self] in
            Task { @MainActor [weak self] in
                self?.refreshPorts()
            }
        }
        refreshPorts()
    }

    func stop() {
        ioKitBox.stop()
        virtualResponder.stop()
    }

    func refreshPorts() {
        let includeVirtual = enableVirtualPort
        let responder = virtualResponder

        ioKitBox.queue.async { [weak self] in
            var discovered = Self.scanSerialPorts()
            if includeVirtual, let virtualPort = responder.portInfo {
                discovered.insert(virtualPort, at: 0)
            }
            let snapshot = discovered
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.allPorts = snapshot
                self.applyFilter()
                self.portsUpdated.send(snapshot)
            }
        }
    }

    private func applyFilter() {
        if showSystemPorts {
            ports = allPorts
        } else {
            ports = allPorts.filter { !$0.isSystemPort }
        }
    }

    nonisolated private static func scanSerialPorts() -> [SerialPortInfo] {
        guard let matching = IOServiceMatching(kIOSerialBSDServiceValue) else {
            return []
        }

        var iterator: io_iterator_t = 0
        let kr = IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator)
        guard kr == KERN_SUCCESS else {
            return []
        }
        defer { IOObjectRelease(iterator) }

        var results: [SerialPortInfo] = []
        var seenPaths = Set<String>()

        while true {
            let service = IOIteratorNext(iterator)
            if service == 0 { break }
            defer { IOObjectRelease(service) }

            guard let path = stringProperty(forKey: kIOCalloutDeviceKey, entry: service),
                  path.hasPrefix("/dev/cu."),
                  !seenPaths.contains(path) else {
                continue
            }
            seenPaths.insert(path)

            let ttyDevice = stringProperty(forKey: kIOTTYDeviceKey, entry: service) ?? ""
            let usbMeta = findUSBMetadata(startingAt: service)

            let lowerPath = path.lowercased()
            let lowerTTY = ttyDevice.lowercased()
            let isSystem = systemPortPatterns.contains { pattern in
                lowerPath.contains(pattern) || lowerTTY.contains(pattern)
            }

            results.append(
                SerialPortInfo(
                    path: path,
                    ttyDevice: ttyDevice,
                    productName: usbMeta.productName,
                    vendorName: usbMeta.vendorName,
                    usbSerialNumber: usbMeta.serialNumber,
                    isSystemPort: isSystem
                )
            )
        }

        return results.sorted { lhs, rhs in
            if lhs.isSystemPort != rhs.isSystemPort {
                return !lhs.isSystemPort
            }
            return lhs.displayName.localizedCaseInsensitiveCompare(rhs.displayName) == .orderedAscending
        }
    }

    nonisolated private static func findUSBMetadata(startingAt service: io_registry_entry_t) -> (
        productName: String?,
        vendorName: String?,
        serialNumber: String?
    ) {
        var productName: String?
        var vendorName: String?
        var serialNumber: String?

        var current: io_registry_entry_t = service
        IOObjectRetain(current)

        var depth = 0
        while current != 0 && depth < 16 {
            if productName == nil {
                productName = stringProperty(forKey: kUSBProductString, entry: current)
                    ?? stringProperty(forKey: "Product Name", entry: current)
            }
            if vendorName == nil {
                vendorName = stringProperty(forKey: kUSBVendorString, entry: current)
                    ?? stringProperty(forKey: "Vendor Name", entry: current)
            }
            if serialNumber == nil {
                serialNumber = stringProperty(forKey: kUSBSerialNumberString, entry: current)
            }

            if productName != nil && vendorName != nil && serialNumber != nil {
                IOObjectRelease(current)
                break
            }

            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(current, kIOServicePlane, &parent)
            IOObjectRelease(current)
            if kr != KERN_SUCCESS || parent == 0 {
                break
            }
            current = parent
            depth += 1
        }

        return (productName, vendorName, serialNumber)
    }

    nonisolated private static func stringProperty(forKey key: String, entry: io_registry_entry_t) -> String? {
        guard let cfValue = IORegistryEntryCreateCFProperty(
            entry,
            key as CFString,
            kCFAllocatorDefault,
            0
        )?.takeRetainedValue() else {
            return nil
        }
        if let str = cfValue as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        }
        return nil
    }
}
