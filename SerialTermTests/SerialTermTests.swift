import XCTest
@testable import Zerial

final class SerialTermTests: XCTestCase {
    func testDefaultProfiles() {
        let defaults = SerialProfile.defaultProfiles
        XCTAssertEqual(defaults.count, 4)
        XCTAssertEqual(defaults[0].name, "Standard 9600")
        XCTAssertEqual(defaults[0].summary, "9600 8N1")
        XCTAssertEqual(defaults[1].name, "High-Speed 115200")
        XCTAssertEqual(defaults[1].summary, "115200 8N1")
        XCTAssertEqual(defaults[2].name, "Console 38400")
        XCTAssertEqual(defaults[2].summary, "38400 8N1")
        XCTAssertEqual(defaults[3].name, "Console 57600")
        XCTAssertEqual(defaults[3].summary, "57600 8N1")
    }

    func testPortMatchingPrioritizesUSBSerialNumber() {
        let target = SerialPortInfo(
            path: "/dev/cu.usbserial-1410",
            ttyDevice: "usbserial-1410",
            productName: "FT232R USB UART",
            vendorName: "FTDI",
            usbSerialNumber: "A50285BI",
            isSystemPort: false
        )

        // Port moved to a different USB hub port (/dev/cu.usbserial-1420), same serial number
        let movedPort = SerialPortInfo(
            path: "/dev/cu.usbserial-1420",
            ttyDevice: "usbserial-1420",
            productName: "FT232R USB UART",
            vendorName: "FTDI",
            usbSerialNumber: "A50285BI",
            isSystemPort: false
        )
        let otherPort = SerialPortInfo(
            path: "/dev/cu.usbserial-1410",
            ttyDevice: "usbserial-1410",
            productName: "Other Adapter",
            vendorName: "Other",
            usbSerialNumber: "DIFFERENT",
            isSystemPort: false
        )

        let matched = SerialSession.findMatchingPort(for: target, in: [otherPort, movedPort])
        XCTAssertEqual(matched?.path, "/dev/cu.usbserial-1420")
    }

    func testPortMatchingFallsBackToPathWhenNoSerialNumber() {
        let target = SerialPortInfo(
            path: "/dev/cu.usbmodem101",
            ttyDevice: "usbmodem101",
            productName: "USB Serial",
            vendorName: nil,
            usbSerialNumber: nil,
            isSystemPort: false
        )
        let candidate = SerialPortInfo(
            path: "/dev/cu.usbmodem101",
            ttyDevice: "usbmodem101",
            productName: "USB Serial",
            vendorName: nil,
            usbSerialNumber: nil,
            isSystemPort: false
        )

        let matched = SerialSession.findMatchingPort(for: target, in: [candidate])
        XCTAssertEqual(matched?.path, "/dev/cu.usbmodem101")
    }

    func testSanitizeFileComponent() {
        XCTAssertEqual(SessionLogger.sanitizeFileComponent("High-Speed 115200"), "High-Speed-115200")
        XCTAssertEqual(SessionLogger.sanitizeFileComponent("cu.usbserial-1410"), "cu-usbserial-1410")
        XCTAssertEqual(SessionLogger.sanitizeFileComponent("///"), "serial")
    }

    @MainActor
    func testSessionLoggerStripsANSIAndWritesHeaderFooter() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SerialTermTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = SessionLogger()
        logger.logDirectoryURL = tempDir
        logger.stripANSI = true
        logger.timestampLines = false

        let port = SerialPortInfo(
            path: "/dev/cu.usbserial-TEST",
            ttyDevice: "usbserial-TEST",
            productName: "TestUART",
            vendorName: "TestVendor",
            usbSerialNumber: "SN123",
            isSystemPort: false
        )
        let settings = SerialSettings(baudRate: 115200, dataBits: .eight, parity: .none, stopBits: .one)

        logger.startLogging(port: port, settings: settings, profileName: "High-Speed 115200")
        XCTAssertTrue(logger.isLogging)

        let ansiPayload = Data("\u{1B}[32mOK\u{1B}[0m\r\n\u{1B}]0;WindowTitle\u{07}Ready\r\n".utf8)
        logger.logReceivedData(ansiPayload)
        logger.logEvent("Reconnected")
        logger.stopLogging()

        XCTAssertFalse(logger.isLogging)
        let logURL = try XCTUnwrap(logger.currentLogURL)
        let contents = try String(contentsOf: logURL, encoding: .utf8)

        XCTAssertTrue(contents.contains("=== Log started:"))
        XCTAssertTrue(contents.contains("Port: /dev/cu.usbserial-TEST | 115200 8N1 ==="))
        XCTAssertTrue(contents.contains("OK\nReady\n"))
        XCTAssertFalse(contents.contains("\u{1B}[32m"))
        XCTAssertFalse(contents.contains("WindowTitle"))
        XCTAssertTrue(contents.contains("Reconnected"))
        XCTAssertTrue(contents.contains("=== Log ended:"))
    }

    @MainActor
    func testSessionLoggerHandlesNonGreedyOSCCharsetAndSplitUTF8() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("SerialTermTests-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let logger = SessionLogger()
        logger.logDirectoryURL = tempDir
        logger.stripANSI = true
        logger.timestampLines = false

        let port = SerialPortInfo(
            path: "/dev/cu.usbserial-UTF8",
            ttyDevice: "usbserial-UTF8",
            productName: "TestUART",
            vendorName: nil,
            usbSerialNumber: nil,
            isSystemPort: false
        )
        logger.startLogging(port: port, settings: SerialSettings(), profileName: nil)

        // ST-terminated OSC followed by real text and a later BEL — non-greedy regex must keep "KEEP_ME"
        let oscPayload = Data("\u{1B}]0;Title\u{1B}\\KEEP_ME\u{1B}(B\u{07}\n".utf8)
        logger.logReceivedData(oscPayload)

        // Split multi-byte UTF-8 string ("ÅÄÖ") across two chunks right in the middle of a character
        let utf8Bytes = Array("ÅÄÖ\n".utf8)
        logger.logReceivedData(Data(utf8Bytes[0..<3]))
        logger.logReceivedData(Data(utf8Bytes[3...]))

        logger.stopLogging()

        let logURL = try XCTUnwrap(logger.currentLogURL)
        let contents = try String(contentsOf: logURL, encoding: .utf8)

        XCTAssertTrue(contents.contains("KEEP_ME"))
        XCTAssertFalse(contents.contains("Title"))
        XCTAssertTrue(contents.contains("ÅÄÖ"))
        XCTAssertFalse(contents.contains("\u{FFFD}"))
    }

    func testBackspaceModeTransformOutgoing() {
        let singleDel = Data([0x7F])
        XCTAssertEqual(BackspaceMode.del.transformOutgoing(singleDel), Data([0x7F]))
        XCTAssertEqual(BackspaceMode.bs.transformOutgoing(singleDel), Data([0x08]))

        let mixed = Data([0x61, 0x7F, 0x62, 0x08, 0x7F])
        XCTAssertEqual(BackspaceMode.del.transformOutgoing(mixed), mixed)
        XCTAssertEqual(BackspaceMode.bs.transformOutgoing(mixed), Data([0x61, 0x08, 0x62, 0x08, 0x08]))

        let plain = Data("show running-config\r".utf8)
        XCTAssertEqual(BackspaceMode.bs.transformOutgoing(plain), plain)
    }

    func testProfileBackspaceModeBackwardCompatibleDecodingAndMatching() throws {
        // Legacy profile JSON without backspaceMode must decode with .del
        let legacyJSON = """
        {
            "id": "11111111-1111-1111-1111-111111111111",
            "name": "Legacy 9600",
            "baudRate": 9600,
            "dataBits": 8,
            "parity": "N",
            "stopBits": 1
        }
        """
        let decoded = try JSONDecoder().decode(SerialProfile.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.backspaceMode, .del)
        XCTAssertEqual(decoded.summary, "9600 8N1")

        let switchProfile = SerialProfile(
            name: "Cisco Switch",
            baudRate: 9600,
            dataBits: .eight,
            parity: .none,
            stopBits: .one,
            backspaceMode: .bs
        )
        XCTAssertEqual(switchProfile.summary, "9600 8N1 BS")
        XCTAssertTrue(switchProfile.matches(SerialSettings(baudRate: 9600, backspaceMode: .bs)))
        XCTAssertFalse(switchProfile.matches(SerialSettings(baudRate: 9600, backspaceMode: .del)))

        let encoded = try JSONEncoder().encode(switchProfile)
        let roundTripped = try JSONDecoder().decode(SerialProfile.self, from: encoded)
        XCTAssertEqual(roundTripped, switchProfile)
    }

    func testClipboardPreviewFormatting() throws {
        XCTAssertNil(ClipboardPreview(text: ""))

        let single = try XCTUnwrap(ClipboardPreview(text: "show ip int brief"))
        XCTAssertEqual(single.lineCount, 1)
        XCTAssertFalse(single.hasNewlines)
        XCTAssertEqual(single.menuTitle, "Paste")
        XCTAssertEqual(single.menuSubtitle, "show ip int brief")
        XCTAssertEqual(single.statsSummary, "1 line • 17 chars")

        let multi = try XCTUnwrap(ClipboardPreview(text: "conf t\ninterface Gi0/1\ndescription Uplink\n"))
        XCTAssertEqual(multi.lineCount, 3)
        XCTAssertTrue(multi.hasNewlines)
        XCTAssertEqual(multi.menuTitle, "Paste (3 lines)")
        XCTAssertTrue(multi.menuSubtitle.contains("conf t ↵ interface Gi0/1"))
        XCTAssertEqual(multi.statsSummary, "3 lines • 42 chars")

        let longText = String(repeating: "a", count: 80)
        let longPreview = try XCTUnwrap(ClipboardPreview(text: longText))
        XCTAssertEqual(longPreview.menuSubtitle.count, 52)
        XCTAssertTrue(longPreview.menuSubtitle.hasSuffix("…"))
    }

    func testAppVersionComparison() throws {
        let v100 = try XCTUnwrap(AppVersion("1.0.0"))
        let v100v = try XCTUnwrap(AppVersion("v1.0.0"))
        let v10 = try XCTUnwrap(AppVersion("1.0"))
        let v101 = try XCTUnwrap(AppVersion("v1.0.1"))
        let v110 = try XCTUnwrap(AppVersion("1.1.0"))
        let v200 = try XCTUnwrap(AppVersion("2.0.0"))
        let v101Beta = try XCTUnwrap(AppVersion("v1.0.1-beta.1"))

        XCTAssertEqual(v100, v100v)
        XCTAssertEqual(v100, v10)
        XCTAssertLessThan(v100, v101)
        XCTAssertLessThan(v101Beta, v101)
        XCTAssertLessThan(v101, v110)
        XCTAssertLessThan(v110, v200)
        XCTAssertNil(AppVersion(""))
        XCTAssertNil(AppVersion("not-a-version"))
    }

    func testUpdateCheckDailyScheduleAndEvaluation() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        XCTAssertTrue(UpdateChecker.isCheckDue(lastChecked: nil, now: now))
        XCTAssertFalse(UpdateChecker.isCheckDue(lastChecked: now.addingTimeInterval(-3600), now: now))
        XCTAssertFalse(UpdateChecker.isCheckDue(lastChecked: now.addingTimeInterval(-86_399), now: now))
        XCTAssertTrue(UpdateChecker.isCheckDue(lastChecked: now.addingTimeInterval(-86_400), now: now))

        let release = GitHubRelease(
            tagName: "v1.2.0",
            name: "Zerial v1.2.0",
            body: "New features",
            htmlURL: URL(string: "https://github.com/huglab-dev/zerial-app/releases/tag/v1.2.0")!,
            prerelease: false,
            draft: false,
            assets: [
                GitHubRelease.Asset(
                    name: "Zerial-v1.2.0-macOS.zip",
                    browserDownloadURL: URL(string: "https://github.com/huglab-dev/zerial-app/releases/download/v1.2.0/Zerial-v1.2.0-macOS.zip")!,
                    size: 4_500_000
                )
            ]
        )

        let update = try XCTUnwrap(UpdateChecker.evaluateUpdate(release: release, currentVersion: "1.0.1"))
        XCTAssertEqual(update.tagName, "v1.2.0")
        XCTAssertEqual(update.version, "1.2.0")
        XCTAssertEqual(update.downloadURL?.lastPathComponent, "Zerial-v1.2.0-macOS.zip")

        XCTAssertNil(UpdateChecker.evaluateUpdate(release: release, currentVersion: "1.2.0"))
        XCTAssertNil(UpdateChecker.evaluateUpdate(release: release, currentVersion: "2.0.0"))
    }
}
