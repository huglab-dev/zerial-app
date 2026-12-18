import AppKit
import Combine
import SwiftUI

@MainActor
final class SerialAppController: ObservableObject {
    let portMonitor: PortMonitor
    let logger: SessionLogger
    let session: SerialSession
    let bridge: TerminalBridge
    let updater: UpdateChecker

    @Published var profiles: [SerialProfile]
    @Published var selectedPortPath: String?
    @Published var selectedProfileID: UUID?

    private var cancellables = Set<AnyCancellable>()

    init() {
        let monitor = PortMonitor()
        let sessionLogger = SessionLogger()
        let savedBaud = UserDefaults.standard.integer(forKey: PreferenceKeys.lastBaudRate)
        let initialBaud = savedBaud > 0 ? savedBaud : 115200
        let savedBackspace = UserDefaults.standard.string(forKey: PreferenceKeys.lastBackspaceMode)
            .flatMap(BackspaceMode.init(rawValue:)) ?? .del
        let initialSettings = SerialSettings(baudRate: initialBaud, backspaceMode: savedBackspace)
        let serialSession = SerialSession(
            portMonitor: monitor,
            logger: sessionLogger,
            initialSettings: initialSettings
        )
        let terminalBridge = TerminalBridge()
        let updateChecker = UpdateChecker()

        self.portMonitor = monitor
        self.logger = sessionLogger
        self.session = serialSession
        self.bridge = terminalBridge
        self.updater = updateChecker
        self.profiles = ProfileStore.load()

        // Wire terminal I/O
        serialSession.onTerminalOutput = { [weak terminalBridge] data in
            terminalBridge?.feed(data)
        }
        terminalBridge.onSendBytes = { [weak serialSession] data in
            serialSession?.send(data)
        }

        // Forward nested ObservableObject changes to trigger SwiftUI updates cleanly
        monitor.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        sessionLogger.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        serialSession.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        terminalBridge.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)
        updateChecker.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }.store(in: &cancellables)

        // Sync selectedPortPath when auto-reconnect attaches to a new BSD device path
        serialSession.$state
            .sink { [weak self] newState in
                if case .connected(let port) = newState {
                    self?.selectedPortPath = port.path
                }
            }
            .store(in: &cancellables)

        // Auto-select port when port list changes
        monitor.$ports
            .sink { [weak self] ports in
                self?.ensureValidPortSelection(in: ports)
            }
            .store(in: &cancellables)

        // Restore last port or pick first available
        let lastPort = UserDefaults.standard.string(forKey: PreferenceKeys.lastSelectedPortPath)
        if let lastPort, monitor.ports.contains(where: { $0.path == lastPort }) {
            selectedPortPath = lastPort
        } else {
            selectedPortPath = monitor.ports.first?.path
        }

        syncProfileSelectionWithCurrentSettings()
        updateChecker.startScheduledChecks()
    }

    var selectedPort: SerialPortInfo? {
        guard let selectedPortPath else { return portMonitor.ports.first }
        return portMonitor.ports.first(where: { $0.path == selectedPortPath }) ?? portMonitor.ports.first
    }

    var selectedProfile: SerialProfile? {
        guard let selectedProfileID else { return nil }
        return profiles.first(where: { $0.id == selectedProfileID })
    }

    func ensureValidPortSelection(in ports: [SerialPortInfo]) {
        if let current = selectedPortPath, ports.contains(where: { $0.path == current }) {
            return
        }
        selectedPortPath = ports.first?.path
    }

    func toggleConnection() {
        switch session.state {
        case .disconnected:
            guard let port = selectedPort else { return }
            session.connect(to: port, settings: session.settings, profileName: selectedProfile?.name)
            bridge.focus()
        case .connected, .reconnecting:
            session.disconnect(userInitiated: true)
        }
    }

    func toggleLogging() {
        if logger.isLogging {
            logger.stopLogging()
        } else {
            guard let port = session.state.activePort ?? selectedPort else { return }
            logger.startLogging(port: port, settings: session.settings, profileName: selectedProfile?.name)
        }
    }

    func selectProfile(_ profileID: UUID?) {
        selectedProfileID = profileID
        guard let profile = profiles.first(where: { $0.id == profileID }) else {
            session.setProfileName(nil)
            return
        }
        session.setProfileName(profile.name)
        session.updateSettings(
            baudRate: profile.baudRate,
            dataBits: profile.dataBits,
            parity: profile.parity,
            stopBits: profile.stopBits,
            backspaceMode: profile.backspaceMode
        )
    }

    func saveNewProfile(name: String) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let s = session.settings
        let profile = SerialProfile(
            name: trimmed,
            baudRate: s.baudRate,
            dataBits: s.dataBits,
            parity: s.parity,
            stopBits: s.stopBits,
            backspaceMode: s.backspaceMode
        )
        profiles.append(profile)
        ProfileStore.save(profiles)
        selectedProfileID = profile.id
        session.setProfileName(profile.name)
    }

    func deleteSelectedProfile() {
        guard let id = selectedProfileID else { return }
        profiles.removeAll { $0.id == id }
        ProfileStore.save(profiles)
        selectedProfileID = nil
        session.setProfileName(nil)
    }

    func syncProfileSelectionWithCurrentSettings() {
        if let match = profiles.first(where: { $0.matches(session.settings) }) {
            selectedProfileID = match.id
            session.setProfileName(match.name)
        } else {
            selectedProfileID = nil
            session.setProfileName(nil)
        }
    }
}

// MARK: - ContentView

struct ContentView: View {
    @ObservedObject var controller: SerialAppController

    @State private var showSettingsPopover = false
    @State private var showSaveProfileSheet = false
    @State private var newProfileName = ""
    @State private var showCustomBaudSheet = false
    @State private var customBaudText = ""

    private var session: SerialSession { controller.session }
    private var portMonitor: PortMonitor { controller.portMonitor }
    private var logger: SessionLogger { controller.logger }
    private var updater: UpdateChecker { controller.updater }

    private let chromeBarColor = Color(hex: 0x181825)
    private let terminalBgColor = Color(hex: 0x1E1E2E)
    private let hairlineColor = Color.white.opacity(0.08)

    var body: some View {
        VStack(spacing: 0) {
            toolbarView

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 1)

            ZStack(alignment: .bottom) {
                TerminalViewWrapper(
                    bridge: controller.bridge,
                    isConnected: session.state.isConnected
                )
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(terminalBgColor)

                if controller.bridge.isScrolledUp {
                    Button {
                        controller.bridge.scrollToBottom()
                    } label: {
                        Image(systemName: "arrow.down")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(CatppuccinMocha.text)
                            .frame(width: 34, height: 34)
                            .background(
                                Circle()
                                    .fill(Color(hex: 0x242538).opacity(0.95))
                                    .shadow(color: .black.opacity(0.45), radius: 8, y: 2)
                            )
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.12), lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .padding(.bottom, 10)
                    .help("Scroll to bottom")
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
                }
            }
            .animation(.easeOut(duration: 0.15), value: controller.bridge.isScrolledUp)

            Rectangle()
                .fill(hairlineColor)
                .frame(height: 1)

            statusBarView
        }
        .background(chromeBarColor)
        .foregroundStyle(CatppuccinMocha.text)
        .ignoresSafeArea(.container, edges: .top)
        .background(WindowChromeConfigurator())
        .preferredColorScheme(.dark)
        .sheet(isPresented: $showSaveProfileSheet) {
            saveProfileSheet
        }
        .sheet(isPresented: $showCustomBaudSheet) {
            customBaudSheet
        }
        .sheet(item: Binding(
            get: { controller.bridge.pendingPastePreview },
            set: { controller.bridge.pendingPastePreview = $0 }
        )) { preview in
            pastePreviewSheet(preview)
        }
        .sheet(isPresented: Binding(
            get: { controller.updater.isPresentingUpdateSheet },
            set: { controller.updater.isPresentingUpdateSheet = $0 }
        )) {
            if let update = controller.updater.availableUpdate {
                updateAvailableSheet(update)
            }
        }
    }

    // MARK: - Unified Top Toolbar

    private var toolbarView: some View {
        ZStack {
            WindowDragRegion()

            HStack(spacing: 8) {
                // Leave room for native macOS traffic lights
                Spacer()
                    .frame(width: 68)

                statusDot

                // Port Dropdown
                Menu {
                    if portMonitor.ports.isEmpty {
                        Text("No ports found")
                    } else {
                        ForEach(portMonitor.ports) { port in
                            Button {
                                controller.selectedPortPath = port.path
                            } label: {
                                if port.path == controller.selectedPortPath {
                                    Label(port.displayName, systemImage: "checkmark")
                                } else {
                                    Text(port.displayName)
                                }
                            }
                        }
                    }
                } label: {
                    ToolbarDropdownLabel(
                        title: controller.selectedPort?.displayName ?? "No ports found",
                        isDimmed: session.state.isActiveOrReconnecting || controller.selectedPort == nil
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(minWidth: 160, maxWidth: 230)
                .disabled(session.state.isActiveOrReconnecting)
                .help("Select serial port (/dev/cu.*)")

                // Profile Dropdown + Add Button
                HStack(spacing: 6) {
                    Menu {
                        Button {
                            controller.selectProfile(nil)
                        } label: {
                            if controller.selectedProfileID == nil {
                                Label("Custom", systemImage: "checkmark")
                            } else {
                                Text("Custom")
                            }
                        }

                        Divider()

                        ForEach(controller.profiles) { profile in
                            Button {
                                controller.selectProfile(profile.id)
                            } label: {
                                let label = "\(profile.name) (\(profile.summary))"
                                if profile.id == controller.selectedProfileID {
                                    Label(label, systemImage: "checkmark")
                                } else {
                                    Text(label)
                                }
                            }
                        }

                        if let current = controller.selectedProfile {
                            Divider()
                            Button(role: .destructive) {
                                controller.deleteSelectedProfile()
                            } label: {
                                Label("Delete \"\(current.name)\"", systemImage: "trash")
                            }
                        }
                    } label: {
                        ToolbarDropdownLabel(
                            title: currentProfileTitle,
                            isDimmed: false
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .frame(minWidth: 150, maxWidth: 195)
                    .help("Select or manage saved profiles")

                    ToolbarIconButton(systemName: "plus", helpText: "Save current settings as a new profile") {
                        newProfileName = "\(session.settings.baudRate) \(session.settings.dataBits.rawValue)\(session.settings.parity.shortCode)\(session.settings.stopBits.rawValue)"
                        showSaveProfileSheet = true
                    }
                }

                // Live Baud-Rate Dropdown
                Menu {
                    ForEach(baudRateOptions, id: \.self) { rate in
                        Button {
                            session.updateSettings(baudRate: rate)
                            controller.syncProfileSelectionWithCurrentSettings()
                        } label: {
                            if rate == session.settings.baudRate {
                                Label("\(rate)", systemImage: "checkmark")
                            } else {
                                Text("\(rate)")
                            }
                        }
                    }

                    Divider()

                    Button("Custom...") {
                        customBaudText = "\(session.settings.baudRate)"
                        showCustomBaudSheet = true
                    }
                } label: {
                    ToolbarDropdownLabel(
                        title: "\(session.settings.baudRate)",
                        isDimmed: false,
                        monospaced: true
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .frame(width: 86)
                .help("Baud rate (can be changed live during an active session)")

                // Settings Popover Button
                ToolbarIconButton(
                    systemName: "slider.horizontal.3",
                    isActive: showSettingsPopover,
                    helpText: "Serial parameters, auto-reconnect, and logging"
                ) {
                    showSettingsPopover.toggle()
                }
                .popover(isPresented: $showSettingsPopover, arrowEdge: .bottom) {
                    settingsPopoverContent
                }

                Spacer(minLength: 8)

                // Right Action Controls
                HStack(spacing: 6) {
                    ToolbarActionButton(
                        title: logger.isLogging ? "Logging" : "Log",
                        dotColor: logger.isLogging ? CatppuccinMocha.red : CatppuccinMocha.overlay0,
                        tint: logger.isLogging ? CatppuccinMocha.red : nil,
                        isDisabled: !logger.isLogging && controller.selectedPort == nil && !session.state.isActiveOrReconnecting,
                        helpText: "Start/stop session logging (⌘L)"
                    ) {
                        controller.toggleLogging()
                    }

                    ToolbarActionButton(
                        title: "Break",
                        tint: nil,
                        isDisabled: !session.state.isConnected,
                        helpText: "Send serial Break signal (⌘B)"
                    ) {
                        session.sendBreak()
                    }

                    ToolbarIconButton(
                        systemName: "eraser",
                        helpText: "Clear terminal (⌘K)"
                    ) {
                        controller.bridge.clear()
                    }

                    connectButton
                }
            }
            .padding(.horizontal, 12)
        }
        .frame(height: 44)
        .background(chromeBarColor)
    }

    private var currentProfileTitle: String {
        if let profile = controller.selectedProfile {
            return "\(profile.name) (\(profile.summary))"
        }
        return "Custom (\(session.settings.shortDescription))"
    }

    private var statusDot: some View {
        let color: Color = switch session.state {
        case .connected: CatppuccinMocha.green
        case .reconnecting: CatppuccinMocha.yellow
        case .disconnected: CatppuccinMocha.overlay0
        }

        let tooltip: String = switch session.state {
        case .connected(let port): "Connected to \(port.shortDeviceName)"
        case .reconnecting(let target, let attempt): "Reconnecting to \(target.shortDeviceName) (attempt \(attempt))"
        case .disconnected: "Disconnected"
        }

        return Circle()
            .fill(color)
            .frame(width: 9, height: 9)
            .shadow(color: session.state.isActiveOrReconnecting ? color.opacity(0.65) : .clear, radius: 4)
            .padding(.horizontal, 2)
            .help(tooltip)
    }

    @ViewBuilder
    private var connectButton: some View {
        switch session.state {
        case .disconnected:
            ToolbarActionButton(
                title: "Connect",
                tint: CatppuccinMocha.blue,
                isDisabled: controller.selectedPort == nil,
                minWidth: 78,
                helpText: "Connect to selected port (⌘⇧C)"
            ) {
                controller.toggleConnection()
            }

        case .connected:
            ToolbarActionButton(
                title: "Disconnect",
                tint: CatppuccinMocha.red,
                minWidth: 86,
                helpText: "Disconnect active session (⌘⇧C)"
            ) {
                controller.toggleConnection()
            }

        case .reconnecting:
            ToolbarActionButton(
                title: "Cancel",
                tint: CatppuccinMocha.yellow,
                minWidth: 78,
                helpText: "Cancel automatic reconnect (⌘⇧C)"
            ) {
                controller.toggleConnection()
            }
        }
    }

    private var baudRateOptions: [Int] {
        var rates = SerialSettings.standardBaudRates
        if !rates.contains(session.settings.baudRate) {
            rates.append(session.settings.baudRate)
            rates.sort()
        }
        return rates
    }

    // MARK: - Settings Popover

    private var settingsPopoverContent: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Serial Parameters")
                .font(.headline)

            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    Text("Data Bits")
                        .foregroundStyle(CatppuccinMocha.subtext0)
                    Picker("", selection: Binding(
                        get: { session.settings.dataBits },
                        set: {
                            session.updateSettings(dataBits: $0)
                            controller.syncProfileSelectionWithCurrentSettings()
                        }
                    )) {
                        ForEach(DataBits.allCases, id: \.self) { bits in
                            Text(bits.label).tag(bits)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                GridRow {
                    Text("Parity")
                        .foregroundStyle(CatppuccinMocha.subtext0)
                    Picker("", selection: Binding(
                        get: { session.settings.parity },
                        set: {
                            session.updateSettings(parity: $0)
                            controller.syncProfileSelectionWithCurrentSettings()
                        }
                    )) {
                        ForEach(Parity.allCases, id: \.self) { parity in
                            Text(parity.displayName).tag(parity)
                        }
                    }
                    .labelsHidden()
                }

                GridRow {
                    Text("Stop Bits")
                        .foregroundStyle(CatppuccinMocha.subtext0)
                    Picker("", selection: Binding(
                        get: { session.settings.stopBits },
                        set: {
                            session.updateSettings(stopBits: $0)
                            controller.syncProfileSelectionWithCurrentSettings()
                        }
                    )) {
                        ForEach(StopBits.allCases, id: \.self) { stop in
                            Text(stop.label).tag(stop)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                GridRow {
                    Text("Backspace")
                        .foregroundStyle(CatppuccinMocha.subtext0)
                    Picker("", selection: Binding(
                        get: { session.settings.backspaceMode },
                        set: {
                            session.updateSettings(backspaceMode: $0)
                            controller.syncProfileSelectionWithCurrentSettings()
                        }
                    )) {
                        ForEach(BackspaceMode.allCases, id: \.self) { mode in
                            Text(mode.displayName).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .help("Choose whether Backspace sends DEL (0x7F) or BS / Ctrl-H (0x08)")
                }
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Connection & Ports")
                    .font(.headline)

                Toggle("Auto-reconnect", isOn: Binding(
                    get: { session.autoReconnectEnabled },
                    set: { session.autoReconnectEnabled = $0 }
                ))

                Toggle("Local echo", isOn: Binding(
                    get: { session.localEchoEnabled },
                    set: { session.localEchoEnabled = $0 }
                ))

                Toggle("Preview before pasting (⌘V)", isOn: Binding(
                    get: { controller.bridge.confirmPasteEnabled },
                    set: { controller.bridge.confirmPasteEnabled = $0 }
                ))

                Toggle("Show system ports (Bluetooth, debug)", isOn: Binding(
                    get: { portMonitor.showSystemPorts },
                    set: { portMonitor.showSystemPorts = $0 }
                ))

                Toggle("Virtual test port (PTY without hardware)", isOn: Binding(
                    get: { portMonitor.enableVirtualPort },
                    set: { portMonitor.enableVirtualPort = $0 }
                ))
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("Session Logging")
                    .font(.headline)

                Toggle("Strip ANSI escape codes", isOn: Binding(
                    get: { logger.stripANSI },
                    set: { logger.stripANSI = $0 }
                ))

                Toggle("Timestamp each line [HH:mm:ss]", isOn: Binding(
                    get: { logger.timestampLines },
                    set: { logger.timestampLines = $0 }
                ))

                Toggle("Auto-start logging on connect", isOn: Binding(
                    get: { logger.autoStartLogging },
                    set: { logger.autoStartLogging = $0 }
                ))

                HStack {
                    Text(logger.logDirectoryURL.path)
                        .font(.caption)
                        .foregroundStyle(CatppuccinMocha.subtext0)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                    Button("Change Folder...") {
                        logger.chooseLogDirectory()
                    }
                    .controlSize(.small)
                }
                .padding(.top, 2)
            }

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("Updates")
                        .font(.headline)
                    Spacer()
                    Text("v\(updater.currentVersion)")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(CatppuccinMocha.subtext0)
                }

                Toggle("Check for updates daily", isOn: Binding(
                    get: { updater.autoCheckEnabled },
                    set: { updater.autoCheckEnabled = $0 }
                ))

                HStack(spacing: 8) {
                    if let update = updater.availableUpdate {
                        Button("Update to \(update.tagName)…") {
                            showSettingsPopover = false
                            updater.isPresentingUpdateSheet = true
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                    } else {
                        Button(updater.status == .checking ? "Checking…" : "Check for Updates") {
                            updater.checkForUpdates(userInitiated: true)
                        }
                        .controlSize(.small)
                        .disabled(updater.status == .checking || updater.isInstalling)
                    }

                    Spacer()

                    if let lastChecked = updater.lastCheckedDate {
                        Text(lastChecked, style: .relative)
                            .font(.caption2)
                            .foregroundStyle(CatppuccinMocha.overlay0)
                    }
                }
            }
        }
        .padding(16)
        .frame(width: 340)
    }

    // MARK: - Bottom Status Bar

    private var statusBarView: some View {
        HStack(spacing: 10) {
            statusBarLeft

            Spacer()

            statusBarRight
        }
        .font(.system(size: 11.5, weight: .regular))
        .padding(.horizontal, 14)
        .frame(height: 28)
        .background(chromeBarColor)
    }

    @ViewBuilder
    private var statusBarLeft: some View {
        switch session.state {
        case .disconnected:
            HStack(spacing: 7) {
                Circle()
                    .fill(CatppuccinMocha.overlay0)
                    .frame(width: 7, height: 7)
                Text("Disconnected")
                    .foregroundStyle(CatppuccinMocha.subtext0)
                if portMonitor.ports.isEmpty && !portMonitor.enableVirtualPort {
                    Text("•")
                        .foregroundStyle(CatppuccinMocha.overlay0)
                    Button("Enable virtual test port") {
                        portMonitor.enableVirtualPort = true
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(CatppuccinMocha.blue)
                }
                if let error = session.lastError ?? logger.lastError {
                    Text("• \(error)")
                        .foregroundStyle(CatppuccinMocha.red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

        case .connected(let port):
            HStack(spacing: 7) {
                Circle()
                    .fill(CatppuccinMocha.green)
                    .frame(width: 7, height: 7)
                    .shadow(color: CatppuccinMocha.green.opacity(0.5), radius: 3)
                Text("Connected")
                    .foregroundStyle(CatppuccinMocha.subtext0)
                let bsSuffix = session.settings.backspaceMode == .bs ? " • BS" : ""
                Text("• \(port.path) • \(session.settings.shortDescription)\(bsSuffix)")
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(CatppuccinMocha.subtext0)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if let logError = logger.lastError {
                    Text("• \(logError)")
                        .foregroundStyle(CatppuccinMocha.red)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }

        case .reconnecting(let target, let attempt):
            HStack(spacing: 7) {
                Circle()
                    .fill(CatppuccinMocha.yellow)
                    .frame(width: 7, height: 7)
                    .shadow(color: CatppuccinMocha.yellow.opacity(0.5), radius: 3)
                Text("Reconnecting to \(target.shortDeviceName) (attempt \(attempt))...")
                    .foregroundStyle(CatppuccinMocha.yellow)
                    .lineLimit(1)
            }
        }
    }

    private var statusBarRight: some View {
        HStack(spacing: 10) {
            if let update = updater.availableUpdate {
                Button {
                    updater.isPresentingUpdateSheet = true
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "arrow.down.circle.fill")
                            .font(.system(size: 10.5))
                        Text("Update \(update.tagName)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                    }
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(CatppuccinMocha.blue.opacity(0.16))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(CatppuccinMocha.blue.opacity(0.45), lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .foregroundStyle(CatppuccinMocha.blue)
                .help("New version available on GitHub")
            }

            if let logURL = logger.currentLogURL {
                Button {
                    logger.openCurrentLogInFinder()
                } label: {
                    HStack(spacing: 6) {
                        Circle()
                            .fill(logger.isLogging ? CatppuccinMocha.red : CatppuccinMocha.overlay0)
                            .frame(width: 6, height: 6)
                        Text(logURL.lastPathComponent)
                            .font(.system(size: 11, design: .monospaced))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3)
                    .background(
                        Capsule()
                            .fill(logger.isLogging ? CatppuccinMocha.red.opacity(0.14) : CatppuccinMocha.surface0.opacity(0.65))
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                logger.isLogging ? CatppuccinMocha.red.opacity(0.45) : Color.white.opacity(0.08),
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .foregroundStyle(logger.isLogging ? CatppuccinMocha.text : CatppuccinMocha.subtext0)
                .help("Reveal log file in Finder")
            }

            Button {
                logger.openLogDirectoryInFinder()
            } label: {
                Image(systemName: "folder")
                    .font(.system(size: 12))
                    .foregroundStyle(CatppuccinMocha.subtext0)
            }
            .buttonStyle(.plain)
            .help("Open log folder in Finder")
        }
    }

    // MARK: - Save Profile Sheet

    private var saveProfileSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save Serial Profile")
                .font(.headline)

            Text("Settings: \(session.settings.shortDescription) • Backspace: \(session.settings.backspaceMode.displayName)")
                .font(.subheadline)
                .foregroundStyle(CatppuccinMocha.subtext0)

            TextField("Profile name", text: $newProfileName)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    controller.saveNewProfile(name: newProfileName)
                    showSaveProfileSheet = false
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    showSaveProfileSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Save") {
                    controller.saveNewProfile(name: newProfileName)
                    showSaveProfileSheet = false
                }
                .buttonStyle(.borderedProminent)
                .disabled(newProfileName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 320)
    }

    // MARK: - Custom Baud Rate Sheet

    private var customBaudSheet: some View {
        let parsedBaud = Int(customBaudText.trimmingCharacters(in: .whitespacesAndNewlines))
        let isValid = (parsedBaud ?? 0) >= 50 && (parsedBaud ?? 0) <= 12_000_000

        return VStack(alignment: .leading, spacing: 14) {
            Text("Custom Baud Rate")
                .font(.headline)

            Text("Enter any hardware-supported baud rate (e.g. 74880, 250000, 1000000).")
                .font(.subheadline)
                .foregroundStyle(CatppuccinMocha.subtext0)

            TextField("Baud rate", text: $customBaudText)
                .textFieldStyle(.roundedBorder)
                .onSubmit {
                    if let baud = parsedBaud, isValid {
                        session.updateSettings(baudRate: baud)
                        controller.syncProfileSelectionWithCurrentSettings()
                        showCustomBaudSheet = false
                    }
                }

            HStack {
                Spacer()
                Button("Cancel") {
                    showCustomBaudSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Apply") {
                    if let baud = parsedBaud, isValid {
                        session.updateSettings(baudRate: baud)
                        controller.syncProfileSelectionWithCurrentSettings()
                        showCustomBaudSheet = false
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(!isValid)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 340)
    }

    // MARK: - Paste Preview Sheet

    private func pastePreviewSheet(_ preview: ClipboardPreview) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text("Paste Preview")
                    .font(.headline)

                Spacer()

                HStack(spacing: 4) {
                    if preview.hasNewlines {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 10))
                    }
                    Text(preview.statsSummary)
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                }
                .foregroundStyle(preview.hasNewlines ? CatppuccinMocha.yellow : CatppuccinMocha.subtext0)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    Capsule()
                        .fill(preview.hasNewlines ? CatppuccinMocha.yellow.opacity(0.14) : CatppuccinMocha.surface0.opacity(0.8))
                )
            }

            ScrollView([.vertical, .horizontal]) {
                Text(preview.text)
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(CatppuccinMocha.text)
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(10)
            }
            .frame(minHeight: 56, maxHeight: 180)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(CatppuccinMocha.crust)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
            )

            if preview.hasNewlines {
                Text("Contains line breaks — each line will be sent immediately.")
                    .font(.caption)
                    .foregroundStyle(CatppuccinMocha.yellow.opacity(0.9))
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    controller.bridge.cancelPendingPaste()
                }
                .keyboardShortcut(.cancelAction)

                Button("Paste") {
                    controller.bridge.confirmPendingPaste()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 440)
    }

    // MARK: - Update Available Sheet

    private func updateAvailableSheet(_ update: AvailableUpdate) -> some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text("Update Available")
                    .font(.headline)

                Spacer()

                HStack(spacing: 6) {
                    Text("v\(updater.currentVersion) → \(update.tagName)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(CatppuccinMocha.blue)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Capsule().fill(CatppuccinMocha.blue.opacity(0.14)))

                    if let size = update.formattedAssetSize {
                        Text(size)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(CatppuccinMocha.subtext0)
                    }
                }
            }

            if !update.releaseNotes.isEmpty {
                ScrollView {
                    Text(update.releaseNotes)
                        .font(.system(size: 12))
                        .foregroundStyle(CatppuccinMocha.text)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(10)
                }
                .frame(minHeight: 80, maxHeight: 200)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(CatppuccinMocha.crust)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
                )
            }

            if case .installing(let message) = updater.status {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text(message)
                        .font(.caption)
                        .foregroundStyle(CatppuccinMocha.subtext0)
                }
            }

            HStack {
                Button("Skip This Version") {
                    updater.skipVersion(update.tagName)
                }
                .disabled(updater.isInstalling)

                Spacer()

                Button("GitHub") {
                    updater.openReleasePage(update)
                }
                .disabled(updater.isInstalling)

                Button("Later") {
                    updater.isPresentingUpdateSheet = false
                }
                .keyboardShortcut(.cancelAction)
                .disabled(updater.isInstalling)

                if update.downloadURL != nil {
                    Button("Install & Relaunch") {
                        updater.installUpdate(update)
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(updater.isInstalling)
                }
            }
        }
        .padding(18)
        .frame(width: 460)
    }
}

// MARK: - Custom Modern Toolbar Controls

private struct ToolbarDropdownLabel: View {
    let title: String
    var isDimmed: Bool = false
    var monospaced: Bool = false

    @State private var isHovered = false

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
                .font(monospaced ? .system(size: 12, weight: .medium, design: .monospaced) : .system(size: 12, weight: .medium))
                .foregroundStyle(isDimmed ? CatppuccinMocha.overlay0 : CatppuccinMocha.text)
                .lineLimit(1)
                .truncationMode(.tail)

            Spacer(minLength: 2)

            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(isDimmed ? CatppuccinMocha.overlay0.opacity(0.6) : CatppuccinMocha.subtext0)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(isHovered && !isDimmed ? Color(hex: 0x2B2C40) : Color(hex: 0x232436))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(Color.white.opacity(isDimmed ? 0.06 : 0.11), lineWidth: 1)
        )
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct ToolbarIconButton: View {
    let systemName: String
    var isActive: Bool = false
    var isDisabled: Bool = false
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isDisabled ? CatppuccinMocha.overlay0 : (isActive ? CatppuccinMocha.blue : CatppuccinMocha.text))
                .frame(width: 28, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(
                            isActive
                                ? CatppuccinMocha.blue.opacity(0.16)
                                : (isHovered && !isDisabled ? Color(hex: 0x2B2C40) : Color(hex: 0x232436))
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(
                            isActive ? CatppuccinMocha.blue.opacity(0.5) : Color.white.opacity(0.11),
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
    }
}

private struct ToolbarActionButton: View {
    let title: String
    var dotColor: Color? = nil
    var tint: Color? = nil
    var isDisabled: Bool = false
    var minWidth: CGFloat? = nil
    let helpText: String
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let dotColor {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 6.5, height: 6.5)
                }
                Text(title)
                    .font(.system(size: 12, weight: .medium))
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 11)
            .frame(minWidth: minWidth, minHeight: 28, maxHeight: 28)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(backgroundColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(helpText)
        .onHover { hovering in
            isHovered = hovering
        }
    }

    private var foregroundColor: Color {
        if isDisabled { return CatppuccinMocha.overlay0 }
        if let tint { return tint }
        return CatppuccinMocha.text
    }

    private var backgroundColor: Color {
        if let tint {
            return tint.opacity(isDisabled ? 0.08 : (isHovered ? 0.24 : 0.16))
        }
        return isHovered && !isDisabled ? Color(hex: 0x2B2C40) : Color(hex: 0x232436)
    }

    private var borderColor: Color {
        if let tint {
            return tint.opacity(isDisabled ? 0.2 : 0.55)
        }
        return Color.white.opacity(isDisabled ? 0.06 : 0.12)
    }
}

// MARK: - Window Chrome & Drag Support

private struct WindowChromeConfigurator: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.backgroundColor = NSColor(srgbRed: 0x18 / 255.0, green: 0x18 / 255.0, blue: 0x25 / 255.0, alpha: 1.0)
            window.styleMask.insert(.fullSizeContentView)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

private struct WindowDragRegion: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        DragHostingView()
    }

    func updateNSView(_ nsView: NSView, context: Context) {}

    private final class DragHostingView: NSView {
        override var mouseDownCanMoveWindow: Bool { true }
    }
}
