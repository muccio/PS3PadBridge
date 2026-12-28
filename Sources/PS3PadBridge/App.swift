import SwiftUI
import AppKit

// MARK: - App Delegate for Clean Shutdown

final class AppDelegate: NSObject, NSApplicationDelegate {
    var onTerminate: (() -> Void)?

    func applicationWillTerminate(_ notification: Notification) {
        onTerminate?()
    }
}

// MARK: - Calibration Wizard Step Model

enum LearnTarget: Int, CaseIterable, Identifiable {
    case leftStickX = 0
    case leftStickY
    case rightStickX
    case rightStickY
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

    var id: Int { rawValue }

    var title: String {
        switch self {
        case .leftStickX: return "Move Left Stick Left / Right (X Axis)"
        case .leftStickY: return "Move Left Stick Up / Down (Y Axis)"
        case .rightStickX: return "Move Right Stick Left / Right (X Axis)"
        case .rightStickY: return "Move Right Stick Up / Down (Y Axis)"
        case .dpadUp: return "Press D-Pad Up (Hat Switch or Button)"
        case .dpadDown: return "Press D-Pad Down (Hat Switch or Button)"
        case .dpadLeft: return "Press D-Pad Left (Hat Switch or Button)"
        case .dpadRight: return "Press D-Pad Right (Hat Switch or Button)"
        case .cross: return "Press Cross (✕)"
        case .circle: return "Press Circle (○)"
        case .square: return "Press Square (□)"
        case .triangle: return "Press Triangle (△)"
        case .l1: return "Press L1"
        case .r1: return "Press R1"
        case .l2: return "Press L2"
        case .r2: return "Press R2"
        case .l3: return "Press L3 (Left Stick Click)"
        case .r3: return "Press R3 (Right Stick Click)"
        case .select: return "Press Select"
        case .start: return "Press Start"
        }
    }

    var isAxis: Bool {
        switch self {
        case .leftStickX, .leftStickY, .rightStickX, .rightStickY: return true
        default: return false
        }
    }

    var logicalButton: LogicalButton? {
        switch self {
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
        default: return nil
        }
    }
}

// MARK: - Bridge Coordinator

final class BridgeCoordinator: ObservableObject {
    let permissions = PermissionsManager()
    let hidEngine = HIDEngine()
    let injector = InputInjector()
    let mappingEngine: MappingEngine

    @Published var profiles: [GameProfile]
    @Published var settings: AppSettings
    @Published var activeProfileID: UUID
    @Published var manuallyPaused: Bool = false
    @Published var autoPaused: Bool = false
    @Published var selfAppSuspended: Bool = false
    @Published var foregroundAppName: String = "Unknown"
    @Published var foregroundBundleID: String = ""

    // Calibration wizard state
    @Published var wizardStep: Int = 1 // 1 = Auto-Center, 2 = Range, 3 = Sequential Learn
    @Published var isLearningInputs: Bool = false
    @Published var currentLearnTarget: LearnTarget = .leftStickX
    @Published var learnStatusMessage: String = "Ready to start calibration."

    private var globalKillMonitor: Any?
    private var localKillMonitor: Any?
    private var workspaceObserver: NSObjectProtocol?
    private var axisBaselineForLearn: [UInt32: Int] = [:]

    var activeProfile: GameProfile {
        profiles.first(where: { $0.id == activeProfileID }) ?? profiles[0]
    }

    var isEffectivelyActive: Bool {
        !manuallyPaused && !autoPaused && !selfAppSuspended && hidEngine.isConnected && !isLearningInputs
    }

    var statusText: String {
        if manuallyPaused {
            return "Paused"
        }
        if selfAppSuspended {
            return "Auto-Paused (PS3PadBridge Focused)"
        }
        if autoPaused {
            return "Auto-Paused"
        }
        return "Active: \(activeProfile.name)"
    }

    var statusColor: Color {
        if manuallyPaused { return .red }
        if selfAppSuspended || autoPaused { return .orange }
        return hidEngine.isConnected ? .green : .secondary
    }

    init() {
        let loadedProfiles = PersistenceStore.loadProfiles()
        let loadedSettings = PersistenceStore.loadSettings()
        let initialID = loadedSettings.selectedProfileID.flatMap { id in
            loadedProfiles.contains(where: { $0.id == id }) ? id : nil
        } ?? loadedProfiles[0].id

        self.profiles = loadedProfiles
        self.settings = loadedSettings
        self.activeProfileID = initialID

        let initialProfile = loadedProfiles.first(where: { $0.id == initialID }) ?? loadedProfiles[0]
        self.mappingEngine = MappingEngine(hidEngine: hidEngine, injector: injector, initialProfile: initialProfile)

        hidEngine.onDeviceDisconnected = { [weak self] in
            self?.injector.releaseAll()
            self?.syncEngineState()
        }

        hidEngine.onRawInputEvent = { [weak self] info, rawValue in
            self?.handleRawEventForLearn(info: info, rawValue: rawValue)
        }

        mappingEngine.onKillSwitchTriggered = { [weak self] in
            self?.togglePauseKillSwitch()
        }

        setupGlobalKillSwitch()
        setupWorkspaceObserver()

        hidEngine.start()
        mappingEngine.start()

        evaluateFrontmostApp(NSWorkspace.shared.frontmostApplication)
        syncEngineState()
    }

    deinit {
        shutdown()
    }

    func shutdown() {
        injector.releaseAll()
        mappingEngine.stop()
        hidEngine.stop()
        if let m = globalKillMonitor { NSEvent.removeMonitor(m); globalKillMonitor = nil }
        if let m = localKillMonitor { NSEvent.removeMonitor(m); localKillMonitor = nil }
        if let obs = workspaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            workspaceObserver = nil
        }
    }

    // MARK: - Kill-Switch (Cmd+Opt+P or Select+Start)

    private func setupGlobalKillSwitch() {
        let handler: (NSEvent) -> Bool = { [weak self] event in
            let flags = event.modifierFlags.intersection([.command, .option, .control, .shift])
            // keyCode 35 = P
            if flags == [.command, .option] && event.keyCode == 35 {
                DispatchQueue.main.async {
                    self?.togglePauseKillSwitch()
                }
                return true
            }
            return false
        }

        globalKillMonitor = NSEvent.addGlobalMonitorForEvents(matching: .keyDown) { event in
            _ = handler(event)
        }
        localKillMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            return handler(event) ? nil : event
        }
    }

    func togglePauseKillSwitch() {
        injector.releaseAll()
        manuallyPaused.toggle()
        syncEngineState()
    }

    // MARK: - NSWorkspace Auto-Switch Coordinator

    private func setupWorkspaceObserver() {
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let app = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                ?? NSWorkspace.shared.frontmostApplication
            self?.evaluateFrontmostApp(app)
        }
    }

    func evaluateFrontmostApp(_ app: NSRunningApplication?) {
        let bundleID = app?.bundleIdentifier ?? ""
        let appName = app?.localizedName ?? (bundleID.isEmpty ? "Unknown" : bundleID)
        foregroundAppName = appName
        foregroundBundleID = bundleID

        // Self-App Guard: suspend injection without altering selected profile
        if !bundleID.isEmpty && bundleID == Bundle.main.bundleIdentifier {
            if !selfAppSuspended {
                injector.releaseAll()
                selfAppSuspended = true
                syncEngineState()
            }
            return
        } else if selfAppSuspended {
            selfAppSuspended = false
        }

        guard settings.autoSwitchEnabled else {
            if autoPaused {
                autoPaused = false
            }
            syncEngineState()
            return
        }

        if let matched = profiles.first(where: { profile in
            matchesTargetBundleID(bundleID, targetSpec: profile.targetBundleID)
        }) {
            if activeProfileID != matched.id {
                // Stuck-Key Prevention: ALWAYS releaseAll() before switching active profile
                injector.releaseAll()
                activeProfileID = matched.id
                settings.selectedProfileID = matched.id
                PersistenceStore.saveSettings(settings)
            }
            autoPaused = false
        } else if settings.autoPauseOnUnmatchedApp {
            // Stuck-Key Prevention: ALWAYS releaseAll() before entering auto-pause
            injector.releaseAll()
            autoPaused = true
        } else {
            autoPaused = false
        }

        syncEngineState()
    }

    private func matchesTargetBundleID(_ bundleID: String, targetSpec: String?) -> Bool {
        guard !bundleID.isEmpty, let spec = targetSpec else { return false }
        let lowerBundle = bundleID.lowercased()
        let targets = spec
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
            .filter { !$0.isEmpty }
        for target in targets {
            if lowerBundle == target || lowerBundle.hasPrefix(target + ".") {
                return true
            }
        }
        return false
    }

    func bindForegroundAppToActiveProfile() {
        let fg = foregroundBundleID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !fg.isEmpty, fg != Bundle.main.bundleIdentifier,
              let idx = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        if let existing = profiles[idx].targetBundleID?.trimmingCharacters(in: .whitespacesAndNewlines), !existing.isEmpty {
            if !matchesTargetBundleID(fg, targetSpec: existing) {
                profiles[idx].targetBundleID = "\(existing), \(fg)"
            }
        } else {
            profiles[idx].targetBundleID = fg
        }
        saveProfilesAndSync()
    }

    // MARK: - Profile & Settings Mutations

    func selectProfile(_ id: UUID) {
        guard activeProfileID != id, profiles.contains(where: { $0.id == id }) else { return }
        injector.releaseAll()
        activeProfileID = id
        settings.selectedProfileID = id
        PersistenceStore.saveSettings(settings)
        syncEngineState()
    }

    func saveProfilesAndSync() {
        PersistenceStore.saveProfiles(profiles)
        if !profiles.contains(where: { $0.id == activeProfileID }), let first = profiles.first {
            activeProfileID = first.id
        }
        evaluateFrontmostApp(NSWorkspace.shared.frontmostApplication)
        syncEngineState()
    }

    func resetDefaultProfiles() {
        injector.releaseAll()
        profiles = PersistenceStore.defaultProfiles()
        activeProfileID = profiles[0].id
        settings.selectedProfileID = activeProfileID
        PersistenceStore.saveProfiles(profiles)
        PersistenceStore.saveSettings(settings)
        evaluateFrontmostApp(NSWorkspace.shared.frontmostApplication)
        syncEngineState()
    }

    func setAutoSwitchEnabled(_ enabled: Bool) {
        settings.autoSwitchEnabled = enabled
        PersistenceStore.saveSettings(settings)
        evaluateFrontmostApp(NSWorkspace.shared.frontmostApplication)
    }

    func setAutoPauseOnUnmatchedApp(_ enabled: Bool) {
        settings.autoPauseOnUnmatchedApp = enabled
        PersistenceStore.saveSettings(settings)
        evaluateFrontmostApp(NSWorkspace.shared.frontmostApplication)
    }

    func syncEngineState() {
        mappingEngine.updateProfile(activeProfile)
        mappingEngine.setInjectionAllowed(isEffectivelyActive)
    }

    // MARK: - Calibration Wizard Step 3 (Sequential Input Learn)

    func startSequentialLearn() {
        guard hidEngine.isConnected else { return }
        injector.releaseAll()
        isLearningInputs = true
        currentLearnTarget = .leftStickX
        captureAxisBaselines()
        learnStatusMessage = currentLearnTarget.title
        syncEngineState()
    }

    func stopSequentialLearn() {
        isLearningInputs = false
        learnStatusMessage = "Sequential learn finished."
        syncEngineState()
    }

    func advanceLearnStep() {
        if let next = LearnTarget(rawValue: currentLearnTarget.rawValue + 1) {
            currentLearnTarget = next
            captureAxisBaselines()
            learnStatusMessage = next.title
        } else {
            stopSequentialLearn()
        }
    }

    func previousLearnStep() {
        if let prev = LearnTarget(rawValue: currentLearnTarget.rawValue - 1) {
            currentLearnTarget = prev
            captureAxisBaselines()
            learnStatusMessage = prev.title
        }
    }

    private func captureAxisBaselines() {
        axisBaselineForLearn.removeAll()
        for el in hidEngine.elements where !el.isButton && !el.isHat {
            axisBaselineForLearn[el.cookie] = el.lastRawValue
        }
    }

    private func handleRawEventForLearn(info: HIDElementInfo, rawValue: Int) {
        guard isLearningInputs, var cal = hidEngine.currentCalibration() else { return }

        if currentLearnTarget.isAxis {
            guard !info.isButton && !info.isHat else { return }
            let baseline = axisBaselineForLearn[info.cookie] ?? ((info.logicalMin + info.logicalMax) / 2)
            let span = max(1, info.logicalMax - info.logicalMin)
            let deltaFraction = Double(abs(rawValue - baseline)) / Double(span)
            guard deltaFraction >= 0.25 else { return }

            let axisCal = AxisCalibration(
                cookie: info.cookie,
                minRaw: info.logicalMin,
                maxRaw: info.logicalMax,
                centerRaw: Double(baseline),
                restJitter: 0.02
            )

            switch currentLearnTarget {
            case .leftStickX: cal.leftStickX = axisCal
            case .leftStickY: cal.leftStickY = axisCal
            case .rightStickX: cal.rightStickX = axisCal
            case .rightStickY: cal.rightStickY = axisCal
            default: break
            }

            hidEngine.updateCalibration(cal)
            advanceLearnStep()
            return
        }

        // D-Pad targets can learn either a Hat Switch OR individual buttons
        if let logicalBtn = currentLearnTarget.logicalButton {
            let isDpad = [.dpadUp, .dpadDown, .dpadLeft, .dpadRight].contains(logicalBtn)
            if isDpad && info.isHat {
                let dir = rawValue - info.logicalMin
                guard (0...7).contains(dir) else { return }
                cal.dpadHatCookie = info.cookie
                cal.dpadHatMin = info.logicalMin
                cal.dpadHatMax = info.logicalMax
                hidEngine.updateCalibration(cal)
                // Hat Switch covers all 4 D-Pad directions; jump to Cross
                currentLearnTarget = .cross
                learnStatusMessage = "Hat Switch detected! Next: \(currentLearnTarget.title)"
                return
            }

            guard info.isButton && rawValue != 0 else { return }
            if isDpad {
                // Controller uses discrete buttons for D-Pad
                cal.dpadHatCookie = nil
            }
            cal.buttonCookies[logicalBtn] = info.cookie
            hidEngine.updateCalibration(cal)
            advanceLearnStep()
        }
    }
}

// MARK: - 2D Stick Visualizer

struct StickVisualizerView: View {
    let title: String
    let rawX: Double
    let rawY: Double
    let calX: Double
    let calY: Double
    let effectiveDeadzone: Double

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.caption.weight(.semibold))
            GeometryReader { geo in
                let size = min(geo.size.width, geo.size.height)
                let center = CGPoint(x: size / 2, y: size / 2)
                let radius = size / 2 - 4
                let dzRadius = radius * min(1.0, max(0.0, effectiveDeadzone))

                ZStack {
                    Circle()
                        .fill(Color(NSColor.controlBackgroundColor))
                    Circle()
                        .stroke(Color.secondary.opacity(0.4), lineWidth: 1)

                    // Crosshair
                    Path { p in
                        p.move(to: CGPoint(x: center.x, y: 4))
                        p.addLine(to: CGPoint(x: center.x, y: size - 4))
                        p.move(to: CGPoint(x: 4, y: center.y))
                        p.addLine(to: CGPoint(x: size - 4, y: center.y))
                    }
                    .stroke(Color.secondary.opacity(0.25), lineWidth: 1)

                    // Effective Deadzone Circle (profile deadzone + drift floor)
                    Circle()
                        .fill(Color.orange.opacity(0.14))
                        .overlay(Circle().stroke(Color.orange.opacity(0.7), style: StrokeStyle(lineWidth: 1, dash: [3, 3])))
                        .frame(width: dzRadius * 2, height: dzRadius * 2)

                    // Raw Dot (gray/orange)
                    Circle()
                        .fill(Color.gray.opacity(0.7))
                        .frame(width: 8, height: 8)
                        .position(
                            x: center.x + rawX * radius,
                            y: center.y + rawY * radius
                        )

                    // Calibrated Dot (blue)
                    Circle()
                        .fill(Color.accentColor)
                        .frame(width: 10, height: 10)
                        .position(
                            x: center.x + calX * radius,
                            y: center.y + calY * radius
                        )
                }
                .frame(width: size, height: size)
            }
            .frame(width: 120, height: 120)

            Text(String(format: "Cal: %.2f, %.2f | DZ: %.2f", calX, calY, effectiveDeadzone))
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(.secondary)
        }
    }
}

// MARK: - Main Window Views

struct DashboardView: View {
    @ObservedObject var coordinator: BridgeCoordinator
    @ObservedObject var hid: HIDEngine
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                // Status Banner
                GroupBox {
                    HStack(spacing: 14) {
                        Circle()
                            .fill(coordinator.statusColor)
                            .frame(width: 14, height: 14)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(coordinator.statusText)
                                .font(.headline)
                            Text("Foreground App: \(coordinator.foregroundAppName) (\(coordinator.foregroundBundleID.isEmpty ? "—" : coordinator.foregroundBundleID))")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Button(coordinator.manuallyPaused ? "Resume" : "Pause") {
                            coordinator.togglePauseKillSwitch()
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(coordinator.manuallyPaused ? .green : .red)
                    }
                    .padding(6)
                }

                if coordinator.autoPaused && !coordinator.foregroundBundleID.isEmpty {
                    GroupBox {
                        HStack(spacing: 10) {
                            Image(systemName: "pause.circle.fill")
                                .foregroundColor(.orange)
                            Text("Auto-Paused on \(coordinator.foregroundAppName).")
                                .font(.caption)
                            Spacer()
                            Button("Link to \(coordinator.activeProfile.name)") {
                                coordinator.bindForegroundAppToActiveProfile()
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(.orange)
                            Button("Disable Auto-Pause") {
                                coordinator.setAutoPauseOnUnmatchedApp(false)
                            }
                            .buttonStyle(.bordered)
                        }
                        .padding(4)
                    }
                }

                // Active Profile & Auto-Switch Controls
                GroupBox("Profile & Auto-Switch") {
                    VStack(alignment: .leading, spacing: 10) {
                        HStack {
                            Text("Active Profile:")
                            Picker("Active Profile", selection: Binding(
                                get: { coordinator.activeProfileID },
                                set: { coordinator.selectProfile($0) }
                            )) {
                                ForEach(coordinator.profiles) { profile in
                                    Text(profile.name).tag(profile.id)
                                }
                            }
                            .labelsHidden()
                            .frame(maxWidth: 240)

                            Spacer()

                            Text("Kill-Switch: ⌘⌥P or Select+Start")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Toggle("Auto-Switch Profile by Foreground App", isOn: Binding(
                            get: { coordinator.settings.autoSwitchEnabled },
                            set: { coordinator.setAutoSwitchEnabled($0) }
                        ))

                        Toggle("Auto-Pause on Unmatched App (prevent stray input)", isOn: Binding(
                            get: { coordinator.settings.autoPauseOnUnmatchedApp },
                            set: { coordinator.setAutoPauseOnUnmatchedApp($0) }
                        ))
                        .disabled(!coordinator.settings.autoSwitchEnabled)
                    }
                    .padding(6)
                }

                // Controller & Live Stick Monitor
                GroupBox("Controller & Anti-Drift Status") {
                    VStack(alignment: .leading, spacing: 12) {
                        HStack {
                            Image(systemName: hid.isConnected ? "gamecontroller.fill" : "gamecontroller")
                                .foregroundColor(hid.isConnected ? .green : .secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(hid.deviceName)
                                    .font(.subheadline.weight(.medium))
                                if hid.isConnected {
                                    Text(String(format: "VID: 0x%04X  PID: 0x%04X", hid.vendorID, hid.productID))
                                        .font(.caption.monospaced())
                                        .foregroundColor(.secondary)
                                }
                            }

                            Spacer()

                            Button("Zero Drift / Recenter Sticks") {
                                hid.runAutoCenter()
                            }
                            .disabled(!hid.isConnected || hid.isAutoCentering)
                        }

                        if hid.isAutoCentering {
                            ProgressView(value: hid.autoCenterProgress) {
                                Text("Leave sticks untouched... sampling neutral center (600ms)")
                                    .font(.caption)
                            }
                        }

                        HStack(spacing: 28) {
                            Spacer()
                            StickVisualizerView(
                                title: "Left Stick (Gray=Raw, Blue=Cal)",
                                rawX: hid.uiSnapshot.rawLeftX,
                                rawY: hid.uiSnapshot.rawLeftY,
                                calX: hid.uiSnapshot.leftX,
                                calY: hid.uiSnapshot.leftY,
                                effectiveDeadzone: max(
                                    coordinator.activeProfile.leftStickDeadzone,
                                    max(hid.activeCalibration?.leftStickX?.restJitter ?? 0,
                                        hid.activeCalibration?.leftStickY?.restJitter ?? 0) + 0.03
                                )
                            )
                            StickVisualizerView(
                                title: "Right Stick (Gray=Raw, Blue=Cal)",
                                rawX: hid.uiSnapshot.rawRightX,
                                rawY: hid.uiSnapshot.rawRightY,
                                calX: hid.uiSnapshot.rightX,
                                calY: hid.uiSnapshot.rightY,
                                effectiveDeadzone: max(
                                    coordinator.activeProfile.rightStickDeadzone,
                                    max(hid.activeCalibration?.rightStickX?.restJitter ?? 0,
                                        hid.activeCalibration?.rightStickY?.restJitter ?? 0) + 0.03
                                )
                            )
                            Spacer()
                        }
                    }
                    .padding(6)
                }

                // Permissions Card
                GroupBox("macOS Permissions (Required for Input Injection & HID)") {
                    VStack(spacing: 8) {
                        HStack {
                            Image(systemName: permissions.accessibilityGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(permissions.accessibilityGranted ? .green : .orange)
                            Text("Accessibility (CGEvent Keyboard & Mouse)")
                            Spacer()
                            if !permissions.accessibilityGranted {
                                Button("Prompt") { permissions.requestAccessibilityPrompt() }
                            }
                            Button("Open Settings") { permissions.openAccessibilitySettings() }
                        }

                        Divider()

                        HStack {
                            Image(systemName: permissions.inputMonitoringGranted ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(permissions.inputMonitoringGranted ? .green : .orange)
                            Text("Input Monitoring (IOHIDManager)")
                            Spacer()
                            if !permissions.inputMonitoringGranted {
                                Button("Prompt") { permissions.requestInputMonitoringPrompt() }
                            }
                            Button("Open Settings") { permissions.openInputMonitoringSettings() }
                        }
                    }
                    .padding(6)
                }
            }
            .padding(16)
        }
    }
}

struct CalibrationView: View {
    @ObservedObject var coordinator: BridgeCoordinator
    @ObservedObject var hid: HIDEngine

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                GroupBox("Full Calibration Wizard") {
                    VStack(alignment: .leading, spacing: 14) {
                        Picker("Step", selection: $coordinator.wizardStep) {
                            Text("1. Auto-Center Neutral").tag(1)
                            Text("2. Full-Circle Range").tag(2)
                            Text("3. Button & Axis Learn").tag(3)
                        }
                        .pickerStyle(.segmented)

                        if coordinator.wizardStep == 1 {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Step 1: Auto-Center Neutral (Anti-Drift)")
                                    .font(.headline)
                                Text("Release both sticks and leave the controller completely still. PS3PadBridge will sample all stick axes for 600ms (~60 samples) to learn the true resting center and drift floor.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)

                                HStack {
                                    Button("Run 600ms Auto-Center") {
                                        hid.runAutoCenter()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!hid.isConnected || hid.isAutoCentering)

                                    Button("Next: Step 2 →") {
                                        coordinator.wizardStep = 2
                                    }
                                }

                                if hid.isAutoCentering {
                                    ProgressView(value: hid.autoCenterProgress)
                                }
                            }
                        } else if coordinator.wizardStep == 2 {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Step 2: Record Full-Circle Stick Range (3s)")
                                    .font(.headline)
                                Text("Click Start and rotate both Left and Right sticks in full 360° circles for 3 seconds to measure true min/max travel for asymmetric normalization.")
                                    .font(.subheadline)
                                    .foregroundColor(.secondary)

                                HStack {
                                    Button("Record Range (3s)") {
                                        hid.runStickRangeRecording()
                                    }
                                    .buttonStyle(.borderedProminent)
                                    .disabled(!hid.isConnected || hid.isRecordingRange)

                                    Button("Next: Step 3 →") {
                                        coordinator.wizardStep = 3
                                    }
                                }

                                if hid.isRecordingRange {
                                    ProgressView(value: hid.rangeProgress)
                                }
                            }
                        } else {
                            VStack(alignment: .leading, spacing: 10) {
                                Text("Step 3: Sequential Button & Axis Learn")
                                    .font(.headline)
                                Text(coordinator.isLearningInputs ? coordinator.learnStatusMessage : "Map any generic USB PS3 clone by pressing each control when prompted.")
                                    .font(.subheadline)
                                    .foregroundColor(coordinator.isLearningInputs ? .orange : .secondary)

                                HStack(spacing: 10) {
                                    if !coordinator.isLearningInputs {
                                        Button("Start Sequential Learn") {
                                            coordinator.startSequentialLearn()
                                        }
                                        .buttonStyle(.borderedProminent)
                                        .disabled(!hid.isConnected)
                                    } else {
                                        Button("Back") { coordinator.previousLearnStep() }
                                            .disabled(coordinator.currentLearnTarget.rawValue == 0)
                                        Button("Skip") { coordinator.advanceLearnStep() }
                                        Button("Finish") { coordinator.stopSequentialLearn() }
                                            .buttonStyle(.borderedProminent)
                                    }
                                }
                            }
                        }
                    }
                    .padding(8)
                }

                // Live 2D Stick Visualizers & Calibration Values
                GroupBox("Live Stick Visualizers & Axis Calibration") {
                    VStack(spacing: 12) {
                        HStack(spacing: 28) {
                            Spacer()
                            StickVisualizerView(
                                title: "Left Stick",
                                rawX: hid.uiSnapshot.rawLeftX,
                                rawY: hid.uiSnapshot.rawLeftY,
                                calX: hid.uiSnapshot.leftX,
                                calY: hid.uiSnapshot.leftY,
                                effectiveDeadzone: max(
                                    coordinator.activeProfile.leftStickDeadzone,
                                    max(hid.activeCalibration?.leftStickX?.restJitter ?? 0,
                                        hid.activeCalibration?.leftStickY?.restJitter ?? 0) + 0.03
                                )
                            )
                            StickVisualizerView(
                                title: "Right Stick",
                                rawX: hid.uiSnapshot.rawRightX,
                                rawY: hid.uiSnapshot.rawRightY,
                                calX: hid.uiSnapshot.rightX,
                                calY: hid.uiSnapshot.rightY,
                                effectiveDeadzone: max(
                                    coordinator.activeProfile.rightStickDeadzone,
                                    max(hid.activeCalibration?.rightStickX?.restJitter ?? 0,
                                        hid.activeCalibration?.rightStickY?.restJitter ?? 0) + 0.03
                                )
                            )
                            Spacer()
                        }

                        if let cal = hid.activeCalibration {
                            VStack(alignment: .leading, spacing: 4) {
                                axisSummaryRow("L-Stick X", cal.leftStickX)
                                axisSummaryRow("L-Stick Y", cal.leftStickY)
                                axisSummaryRow("R-Stick X", cal.rightStickX)
                                axisSummaryRow("R-Stick Y", cal.rightStickY)
                            }
                            .font(.system(.caption, design: .monospaced))
                        }
                    }
                    .padding(8)
                }

                // Live Raw HID Monitor
                GroupBox("Live Raw HID Input Monitor") {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Last Event: \(hid.lastRawEventSummary)")
                            .font(.system(.caption, design: .monospaced))
                            .foregroundColor(.accentColor)

                        if hid.elements.isEmpty {
                            Text("Connect a USB HID controller to inspect raw elements.")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 180))], spacing: 6) {
                                ForEach(hid.elements) { el in
                                    HStack {
                                        Text(el.label)
                                            .font(.system(size: 11, design: .monospaced))
                                            .lineLimit(1)
                                        Spacer()
                                        Text("\(el.lastRawValue)")
                                            .font(.system(size: 11, weight: .bold, design: .monospaced))
                                            .foregroundColor(el.isButton && el.lastRawValue != 0 ? .green : .primary)
                                    }
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3)
                                    .background(Color(NSColor.controlBackgroundColor))
                                    .cornerRadius(4)
                                }
                            }
                        }
                    }
                    .padding(8)
                }
            }
            .padding(16)
        }
    }

    private func axisSummaryRow(_ name: String, _ axis: AxisCalibration?) -> some View {
        HStack {
            Text(name).frame(width: 80, alignment: .leading)
            if let a = axis {
                Text(String(format: "cookie=%u  min=%d  center=%.1f  max=%d  jitter=%.3f", a.cookie, a.minRaw, a.centerRaw, a.maxRaw, a.restJitter))
            } else {
                Text("Not assigned").foregroundColor(.secondary)
            }
        }
    }
}

// MARK: - App Entry Point

@main
struct PS3PadBridgeApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var coordinator = BridgeCoordinator()

    var body: some Scene {
        WindowGroup("PS3PadBridge") {
            TabView {
                DashboardView(
                    coordinator: coordinator,
                    hid: coordinator.hidEngine,
                    permissions: coordinator.permissions
                )
                .tabItem {
                    Label("Dashboard", systemImage: "gauge")
                }

                ProfileEditorView(
                    profiles: $coordinator.profiles,
                    selectedProfileID: Binding(
                        get: { coordinator.activeProfileID },
                        set: { coordinator.selectProfile($0) }
                    ),
                    onProfilesChanged: {
                        coordinator.saveProfilesAndSync()
                    },
                    onResetDefaults: {
                        coordinator.resetDefaultProfiles()
                    }
                )
                .tabItem {
                    Label("Profiles", systemImage: "slider.horizontal.3")
                }

                CalibrationView(
                    coordinator: coordinator,
                    hid: coordinator.hidEngine
                )
                .tabItem {
                    Label("Calibration", systemImage: "scope")
                }
            }
            .frame(minWidth: 740, minHeight: 580)
            .onAppear {
                appDelegate.onTerminate = { [weak coordinator] in
                    coordinator?.shutdown()
                }
            }
        }

        MenuBarExtra {
            Text(coordinator.statusText)
                .font(.headline)

            Divider()

            Button(coordinator.manuallyPaused ? "Resume Bridge (⌘⌥P)" : "Pause Bridge (⌘⌥P)") {
                coordinator.togglePauseKillSwitch()
            }

            Divider()

            Menu("Profile: \(coordinator.activeProfile.name)") {
                ForEach(coordinator.profiles) { profile in
                    Button {
                        coordinator.selectProfile(profile.id)
                    } label: {
                        if profile.id == coordinator.activeProfileID {
                            Text("✓ \(profile.name)")
                        } else {
                            Text(profile.name)
                        }
                    }
                }
            }

            Toggle("Auto-Switch by App", isOn: Binding(
                get: { coordinator.settings.autoSwitchEnabled },
                set: { coordinator.setAutoSwitchEnabled($0) }
            ))

            Toggle("Auto-Pause on Unmatched App", isOn: Binding(
                get: { coordinator.settings.autoPauseOnUnmatchedApp },
                set: { coordinator.setAutoPauseOnUnmatchedApp($0) }
            ))

            Divider()

            Button("Zero Drift / Recenter Sticks") {
                coordinator.hidEngine.runAutoCenter()
            }
            .disabled(!coordinator.hidEngine.isConnected)

            Button("Open PS3PadBridge Window") {
                NSApp.activate(ignoringOtherApps: true)
                for window in NSApp.windows {
                    window.makeKeyAndOrderFront(nil)
                }
            }

            Divider()

            Button("Quit PS3PadBridge") {
                coordinator.shutdown()
                NSApp.terminate(nil)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: coordinator.isEffectivelyActive ? "gamecontroller.fill" : "gamecontroller")
                Text(coordinator.manuallyPaused ? "Paused" : coordinator.activeProfile.name)
            }
        }
    }
}
