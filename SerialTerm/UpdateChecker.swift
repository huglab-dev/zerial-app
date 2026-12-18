import AppKit
import Foundation

// MARK: - Semantic Version

struct AppVersion: Comparable, Equatable, Sendable {
    let components: [Int]
    let prerelease: String?

    init?(_ raw: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let stripped = (trimmed.hasPrefix("v") || trimmed.hasPrefix("V"))
            ? String(trimmed.dropFirst())
            : trimmed

        let parts = stripped.split(separator: "-", maxSplits: 1, omittingEmptySubsequences: false)
        let core = String(parts[0])
        let pre = parts.count > 1 ? String(parts[1]) : nil

        let rawNumbers = core.split(separator: ".")
        guard !rawNumbers.isEmpty else { return nil }

        var nums: [Int] = []
        nums.reserveCapacity(rawNumbers.count)
        for part in rawNumbers {
            guard let value = Int(part), value >= 0 else { return nil }
            nums.append(value)
        }

        self.components = nums
        self.prerelease = pre?.isEmpty == false ? pre : nil
    }

    static func == (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for i in 0..<count {
            let l = i < lhs.components.count ? lhs.components[i] : 0
            let r = i < rhs.components.count ? rhs.components[i] : 0
            if l != r { return false }
        }
        return lhs.prerelease == rhs.prerelease
    }

    static func < (lhs: AppVersion, rhs: AppVersion) -> Bool {
        let count = max(lhs.components.count, rhs.components.count)
        for i in 0..<count {
            let l = i < lhs.components.count ? lhs.components[i] : 0
            let r = i < rhs.components.count ? rhs.components[i] : 0
            if l != r { return l < r }
        }
        switch (lhs.prerelease, rhs.prerelease) {
        case (nil, nil):
            return false
        case (nil, .some):
            return false // stable > prerelease
        case (.some, nil):
            return true // prerelease < stable
        case (.some(let l), .some(let r)):
            return l.localizedStandardCompare(r) == .orderedAscending
        }
    }
}

// MARK: - GitHub Release Models

struct GitHubRelease: Decodable, Equatable, Sendable {
    struct Asset: Decodable, Equatable, Sendable {
        let name: String
        let browserDownloadURL: URL
        let size: Int

        private enum CodingKeys: String, CodingKey {
            case name
            case browserDownloadURL = "browser_download_url"
            case size
        }
    }

    let tagName: String
    let name: String?
    let body: String?
    let htmlURL: URL
    let prerelease: Bool
    let draft: Bool
    let assets: [Asset]

    private enum CodingKeys: String, CodingKey {
        case tagName = "tag_name"
        case name
        case body
        case htmlURL = "html_url"
        case prerelease
        case draft
        case assets
    }

    var preferredMacOSZipAsset: Asset? {
        let zips = assets.filter { $0.name.lowercased().hasSuffix(".zip") }
        if let macZip = zips.first(where: { $0.name.lowercased().contains("macos") || $0.name.lowercased().contains("zerial") }) {
            return macZip
        }
        return zips.first
    }
}

struct AvailableUpdate: Identifiable, Equatable, Sendable {
    var id: String { tagName }
    let tagName: String
    let version: String
    let title: String
    let releaseNotes: String
    let releaseURL: URL
    let downloadURL: URL?
    let assetSize: Int?

    var formattedAssetSize: String? {
        guard let assetSize, assetSize > 0 else { return nil }
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useMB, .useKB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: Int64(assetSize))
    }
}

enum UpdateCheckStatus: Equatable, Sendable {
    case idle
    case checking
    case upToDate(currentVersion: String)
    case updateAvailable(AvailableUpdate)
    case installing(String)
    case error(String)
}

// MARK: - UpdateChecker

@MainActor
final class UpdateChecker: ObservableObject {
    nonisolated static let repoOwner = "huglab-dev"
    nonisolated static let repoName = "zerial-app"
    nonisolated static let checkInterval: TimeInterval = 24 * 60 * 60

    nonisolated static var latestReleaseAPIURL: URL {
        URL(string: "https://api.github.com/repos/\(repoOwner)/\(repoName)/releases/latest")!
    }

    let currentVersion: String

    @Published var autoCheckEnabled: Bool {
        didSet {
            UserDefaults.standard.set(autoCheckEnabled, forKey: PreferenceKeys.autoCheckUpdates)
            if autoCheckEnabled {
                scheduleDailyTimer()
            } else {
                dailyTimerTask?.cancel()
                dailyTimerTask = nil
            }
        }
    }

    @Published private(set) var lastCheckedDate: Date?
    @Published private(set) var status: UpdateCheckStatus = .idle
    @Published var availableUpdate: AvailableUpdate?
    @Published var isPresentingUpdateSheet = false
    @Published private(set) var isInstalling = false

    private var dailyTimerTask: Task<Void, Never>?
    private var activeCheckTask: Task<Void, Never>?

    init(currentVersion: String? = nil) {
        self.currentVersion = currentVersion
            ?? (Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String)
            ?? "1.0.0"

        let defaults = UserDefaults.standard
        let savedAutoCheck = defaults.object(forKey: PreferenceKeys.autoCheckUpdates) as? Bool
        self.autoCheckEnabled = savedAutoCheck ?? true

        if let timestamp = defaults.object(forKey: PreferenceKeys.lastUpdateCheckDate) as? TimeInterval, timestamp > 0 {
            self.lastCheckedDate = Date(timeIntervalSince1970: timestamp)
        }
    }

    deinit {
        dailyTimerTask?.cancel()
        activeCheckTask?.cancel()
    }

    func startScheduledChecks() {
        guard autoCheckEnabled else { return }
        scheduleDailyTimer()

        Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            guard let self, !Task.isCancelled else { return }
            self.checkIfDue()
        }
    }

    private func scheduleDailyTimer() {
        dailyTimerTask?.cancel()
        dailyTimerTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(3600))
                guard let self, !Task.isCancelled else { return }
                self.checkIfDue()
            }
        }
    }

    func checkIfDue(now: Date = Date()) {
        guard autoCheckEnabled else { return }
        guard Self.isCheckDue(lastChecked: lastCheckedDate, now: now, interval: Self.checkInterval) else {
            return
        }
        checkForUpdates(userInitiated: false)
    }

    nonisolated static func isCheckDue(lastChecked: Date?, now: Date = Date(), interval: TimeInterval = checkInterval) -> Bool {
        guard let lastChecked else { return true }
        return now.timeIntervalSince(lastChecked) >= interval
    }

    func checkForUpdates(userInitiated: Bool) {
        guard !isInstalling else { return }
        if case .checking = status { return }

        status = .checking
        let current = currentVersion

        activeCheckTask?.cancel()
        activeCheckTask = Task { [weak self] in
            guard let self else { return }
            do {
                let release = try await Self.fetchLatestRelease(currentVersion: current)
                guard !Task.isCancelled else { return }

                let now = Date()
                self.lastCheckedDate = now
                UserDefaults.standard.set(now.timeIntervalSince1970, forKey: PreferenceKeys.lastUpdateCheckDate)

                if let update = Self.evaluateUpdate(release: release, currentVersion: current) {
                    self.availableUpdate = update
                    self.status = .updateAvailable(update)

                    let skipped = UserDefaults.standard.string(forKey: PreferenceKeys.skippedUpdateVersion)
                    if userInitiated || skipped != update.tagName {
                        self.isPresentingUpdateSheet = true
                    }
                } else {
                    self.availableUpdate = nil
                    self.status = .upToDate(currentVersion: current)
                    if userInitiated {
                        self.presentUpToDateAlert(currentVersion: current)
                    }
                }
            } catch is CancellationError {
                self.status = .idle
            } catch {
                let message = error.localizedDescription
                self.status = .error(message)
                if userInitiated {
                    self.presentErrorAlert(message: message)
                }
            }
        }
    }

    func skipVersion(_ tagName: String) {
        UserDefaults.standard.set(tagName, forKey: PreferenceKeys.skippedUpdateVersion)
        isPresentingUpdateSheet = false
    }

    func openReleasePage(_ update: AvailableUpdate) {
        NSWorkspace.shared.open(update.releaseURL)
    }

    func installUpdate(_ update: AvailableUpdate) {
        guard !isInstalling else { return }
        guard let downloadURL = update.downloadURL else {
            openReleasePage(update)
            return
        }

        isInstalling = true
        status = .installing("Downloading Zerial \(update.tagName)...")

        let currentAppURL = Bundle.main.bundleURL

        Task { [weak self] in
            guard let self else { return }
            do {
                let (zipURL, response) = try await URLSession.shared.download(from: downloadURL)
                if let http = response as? HTTPURLResponse, !(200...299).contains(http.statusCode) {
                    throw UpdateError.downloadFailed("HTTP \(http.statusCode)")
                }

                self.status = .installing("Extracting and verifying signature...")

                let result = try await Task.detached(priority: .userInitiated) {
                    try Self.prepareAndReplaceBundle(downloadedZipURL: zipURL, currentAppURL: currentAppURL)
                }.value

                switch result {
                case .replacedAndReadyToRelaunch(let targetAppURL):
                    self.status = .installing("Relaunching Zerial...")
                    Self.relaunchApp(at: targetAppURL)
                    NSApp.terminate(nil)

                case .revealedInFinder(let extractedAppURL):
                    self.isInstalling = false
                    self.status = .updateAvailable(update)
                    NSWorkspace.shared.activateFileViewerSelecting([extractedAppURL])
                    self.presentManualInstallAlert(extractedAppURL: extractedAppURL)
                }
            } catch {
                self.isInstalling = false
                self.status = .error(error.localizedDescription)
                self.presentErrorAlert(message: error.localizedDescription)
            }
        }
    }

    // MARK: - Evaluation & Networking

    nonisolated static func evaluateUpdate(release: GitHubRelease, currentVersion: String) -> AvailableUpdate? {
        guard !release.draft, !release.prerelease else { return nil }
        guard let remoteVer = AppVersion(release.tagName),
              let localVer = AppVersion(currentVersion),
              remoteVer > localVer else {
            return nil
        }

        let normalizedVersion = release.tagName.hasPrefix("v") || release.tagName.hasPrefix("V")
            ? String(release.tagName.dropFirst())
            : release.tagName
        let asset = release.preferredMacOSZipAsset

        return AvailableUpdate(
            tagName: release.tagName,
            version: normalizedVersion,
            title: (release.name?.isEmpty == false ? release.name! : "Zerial \(release.tagName)"),
            releaseNotes: release.body?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            releaseURL: release.htmlURL,
            downloadURL: asset?.browserDownloadURL,
            assetSize: asset?.size
        )
    }

    private nonisolated static func fetchLatestRelease(currentVersion: String) async throws -> GitHubRelease {
        var request = URLRequest(url: latestReleaseAPIURL)
        request.timeoutInterval = 15
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("Zerial/\(currentVersion)", forHTTPHeaderField: "User-Agent")

        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw UpdateError.networkFailed("Invalid response from GitHub.")
        }
        guard (200...299).contains(http.statusCode) else {
            throw UpdateError.networkFailed("GitHub returned HTTP \(http.statusCode).")
        }
        return try JSONDecoder().decode(GitHubRelease.self, from: data)
    }

    // MARK: - Bundle Extraction, Signature Verification & Replacement

    private enum InstallResult: Sendable {
        case replacedAndReadyToRelaunch(URL)
        case revealedInFinder(URL)
    }

    private nonisolated static func prepareAndReplaceBundle(downloadedZipURL: URL, currentAppURL: URL) throws -> InstallResult {
        let fm = FileManager.default
        let stagingDir = fm.temporaryDirectory.appendingPathComponent("ZerialUpdate-\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)

        // Extract with ditto to preserve bundle metadata and signatures
        let dittoResult = try runProcess("/usr/bin/ditto", arguments: ["-x", "-k", downloadedZipURL.path, stagingDir.path])
        guard dittoResult.exitCode == 0 else {
            throw UpdateError.extractFailed(dittoResult.stderr.isEmpty ? "ditto failed" : dittoResult.stderr)
        }

        // Locate Zerial.app inside stagingDir
        let contents = try fm.contentsOfDirectory(at: stagingDir, includingPropertiesForKeys: nil)
        guard let extractedApp = contents.first(where: { $0.pathExtension == "app" }) else {
            throw UpdateError.extractFailed("No .app bundle found in release archive.")
        }

        // Verify downloaded app's code signature integrity
        let verifyResult = try runProcess("/usr/bin/codesign", arguments: ["--verify", "--deep", "--strict", extractedApp.path])
        guard verifyResult.exitCode == 0 else {
            throw UpdateError.signatureInvalid("Downloaded app failed code signature verification.")
        }

        // If the currently running app is signed with a certificate authority, require the update to match it
        if let currentAuthority = signingAuthority(for: currentAppURL) {
            let newAuthority = signingAuthority(for: extractedApp)
            guard newAuthority == currentAuthority else {
                throw UpdateError.signatureInvalid(
                    "Update signing certificate mismatch (expected \"\(currentAuthority)\", got \"\(newAuthority ?? "unsigned")\")."
                )
            }
        }

        // Only replace in-place if running from a writable .app bundle (e.g. /Applications/Zerial.app)
        guard currentAppURL.pathExtension == "app",
              fm.isWritableFile(atPath: currentAppURL.deletingLastPathComponent().path) else {
            return .revealedInFinder(extractedApp)
        }

        let backupURL = currentAppURL.deletingLastPathComponent()
            .appendingPathComponent(".Zerial-backup-\(UUID().uuidString).app")

        do {
            try fm.moveItem(at: currentAppURL, to: backupURL)
            try fm.moveItem(at: extractedApp, to: currentAppURL)
            try? fm.removeItem(at: backupURL)
            try? fm.removeItem(at: stagingDir)
            return .replacedAndReadyToRelaunch(currentAppURL)
        } catch {
            // Rollback if move failed
            if fm.fileExists(atPath: backupURL.path) && !fm.fileExists(atPath: currentAppURL.path) {
                try? fm.moveItem(at: backupURL, to: currentAppURL)
            }
            throw UpdateError.replaceFailed(error.localizedDescription)
        }
    }

    private nonisolated static func signingAuthority(for appURL: URL) -> String? {
        guard let result = try? runProcess("/usr/bin/codesign", arguments: ["-dvv", appURL.path]) else {
            return nil
        }
        // codesign prints metadata to stderr
        for line in result.stderr.split(separator: "\n") {
            if line.hasPrefix("Authority=") {
                let value = String(line.dropFirst("Authority=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    return value
                }
            }
        }
        return nil
    }

    private nonisolated static func relaunchApp(at appURL: URL) {
        let escaped = appURL.path.replacingOccurrences(of: "'", with: "'\\''")
        let script = "sleep 1; open -n '\(escaped)'"
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sh")
        process.arguments = ["-c", script]
        try? process.run()
    }

    private nonisolated static func runProcess(_ path: String, arguments: [String]) throws -> (exitCode: Int32, stdout: String, stderr: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        process.waitUntilExit()

        let stdout = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let stderr = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }

    // MARK: - Alerts

    private func presentUpToDateAlert(currentVersion: String) {
        let alert = NSAlert()
        alert.messageText = "You're up to date!"
        alert.informativeText = "Zerial \(currentVersion) is currently the newest version available."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func presentErrorAlert(message: String) {
        let alert = NSAlert()
        alert.messageText = "Update Check Failed"
        alert.informativeText = message
        alert.alertStyle = .warning
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }

    private func presentManualInstallAlert(extractedAppURL: URL) {
        let alert = NSAlert()
        alert.messageText = "Update Downloaded"
        alert.informativeText = "Zerial could not replace the running app automatically. Move \(extractedAppURL.lastPathComponent) to /Applications to finish updating."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}

enum UpdateError: LocalizedError {
    case networkFailed(String)
    case downloadFailed(String)
    case extractFailed(String)
    case signatureInvalid(String)
    case replaceFailed(String)

    var errorDescription: String? {
        switch self {
        case .networkFailed(let msg): return "Could not reach GitHub: \(msg)"
        case .downloadFailed(let msg): return "Failed to download update: \(msg)"
        case .extractFailed(let msg): return "Failed to extract update: \(msg)"
        case .signatureInvalid(let msg): return msg
        case .replaceFailed(let msg): return "Failed to install update: \(msg)"
        }
    }
}
