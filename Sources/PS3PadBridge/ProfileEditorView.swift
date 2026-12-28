import SwiftUI
import AppKit
import UniformTypeIdentifiers

struct ProfileEditorView: View {
    @Binding var profiles: [GameProfile]
    @Binding var selectedProfileID: UUID
    let onProfilesChanged: () -> Void
    let onResetDefaults: () -> Void

    @State private var capturingInput: LogicalInput? = nil
    @State private var keyMonitor: Any? = nil
    @State private var runningApps: [NSRunningApplication] = []

    private var selectedIndex: Int? {
        profiles.firstIndex(where: { $0.id == selectedProfileID })
    }

    var body: some View {
        VStack(spacing: 0) {
            managementBar
            Divider()

            if let idx = selectedIndex {
                ScrollView {
                    VStack(alignment: .leading, spacing: 18) {
                        profileHeaderSection(index: idx)
                        targetAppSection(index: idx)
                        tuningSection(index: idx)
                        remappingSection(index: idx)
                    }
                    .padding(16)
                }
            } else {
                Text("No profile selected.")
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onAppear {
            refreshRunningApps()
        }
        .onDisappear {
            stopKeyCapture()
        }
    }

    // MARK: - Profile Management Bar

    private var managementBar: some View {
        HStack(spacing: 10) {
            Picker("Profile", selection: $selectedProfileID) {
                ForEach(profiles) { profile in
                    Text(profile.name).tag(profile.id)
                }
            }
            .labelsHidden()
            .frame(minWidth: 180, maxWidth: 240)

            Button("+ New Profile") {
                createProfile()
            }

            Button("Duplicate") {
                duplicateCurrentProfile()
            }
            .disabled(selectedIndex == nil)

            Button("Delete") {
                deleteCurrentProfile()
            }
            .disabled(profiles.count <= 1 || selectedIndex == nil)

            Spacer()

            Button("Reset Defaults") {
                stopKeyCapture()
                onResetDefaults()
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color(NSColor.windowBackgroundColor))
    }

    // MARK: - Profile Name

    private func profileHeaderSection(index: Int) -> some View {
        GroupBox("Profile Details") {
            HStack {
                Text("Profile Name:")
                    .frame(width: 110, alignment: .trailing)
                TextField("Profile Name", text: Binding(
                    get: { profiles[index].name },
                    set: { newValue in
                        profiles[index].name = newValue
                        onProfilesChanged()
                    }
                ))
                .textFieldStyle(.roundedBorder)
            }
            .padding(8)
        }
    }

    // MARK: - Target App / Bundle ID Binding

    private func targetAppSection(index: Int) -> some View {
        GroupBox("Target App / Auto-Switch Binding") {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 8) {
                    Text("Bundle ID:")
                        .frame(width: 110, alignment: .trailing)
                    TextField("e.g. com.google.Chrome or com.roblox.RobloxPlayer", text: Binding(
                        get: { profiles[index].targetBundleID ?? "" },
                        set: { newValue in
                            let trimmed = newValue.trimmingCharacters(in: .whitespacesAndNewlines)
                            profiles[index].targetBundleID = trimmed.isEmpty ? nil : trimmed
                            onProfilesChanged()
                        }
                    ))
                    .textFieldStyle(.roundedBorder)

                    Button("Clear") {
                        profiles[index].targetBundleID = nil
                        onProfilesChanged()
                    }
                    .disabled((profiles[index].targetBundleID ?? "").isEmpty)
                }

                HStack(spacing: 10) {
                    Spacer().frame(width: 110)

                    Menu {
                        if runningApps.isEmpty {
                            Text("No regular running apps found")
                        } else {
                            ForEach(runningApps, id: \.processIdentifier) { app in
                                if let bundleID = app.bundleIdentifier {
                                    Button("\(app.localizedName ?? bundleID) (\(bundleID))") {
                                        profiles[index].targetBundleID = bundleID
                                        onProfilesChanged()
                                    }
                                }
                            }
                        }
                        Divider()
                        Button("Refresh Running Apps") {
                            refreshRunningApps()
                        }
                    } label: {
                        Label("Pick Running App", systemImage: "macwindow")
                    }
                    .onTapGesture {
                        refreshRunningApps()
                    }

                    Button("Choose .app...") {
                        chooseAppBundle(for: index)
                    }
                }
            }
            .padding(8)
        }
    }

    // MARK: - Tuning Controls

    private func tuningSection(index: Int) -> some View {
        GroupBox("Stick & Mouse Tuning") {
            VStack(alignment: .leading, spacing: 12) {
                sliderRow(
                    title: "Left Stick Deadzone",
                    value: Binding(
                        get: { profiles[index].leftStickDeadzone },
                        set: { profiles[index].leftStickDeadzone = $0; onProfilesChanged() }
                    ),
                    range: 0.05...0.50,
                    format: "%.2f"
                )

                sliderRow(
                    title: "Right Stick Deadzone",
                    value: Binding(
                        get: { profiles[index].rightStickDeadzone },
                        set: { profiles[index].rightStickDeadzone = $0; onProfilesChanged() }
                    ),
                    range: 0.05...0.50,
                    format: "%.2f"
                )

                sliderRow(
                    title: "Mouse Sensitivity",
                    value: Binding(
                        get: { profiles[index].mouseSensitivity },
                        set: { profiles[index].mouseSensitivity = $0; onProfilesChanged() }
                    ),
                    range: 2.0...40.0,
                    format: "%.1f"
                )

                sliderRow(
                    title: "Response Curve",
                    value: Binding(
                        get: { profiles[index].responseCurve },
                        set: { profiles[index].responseCurve = $0; onProfilesChanged() }
                    ),
                    range: 1.0...3.0,
                    format: "%.2f"
                )

                Divider()

                Toggle("Invert Right Stick Y-Axis", isOn: Binding(
                    get: { profiles[index].invertY },
                    set: { profiles[index].invertY = $0; onProfilesChanged() }
                ))

                Toggle("Auto-Hold RMB on Right Stick (Roblox 3rd-Person Camera, 180ms release delay)", isOn: Binding(
                    get: { profiles[index].autoHoldRMBOnRightStick },
                    set: { profiles[index].autoHoldRMBOnRightStick = $0; onProfilesChanged() }
                ))

                Toggle("Infinite 360° Camera Edge-Wrap (Pointer Lock & Roblox)", isOn: Binding(
                    get: { profiles[index].cameraEdgeWrap },
                    set: { profiles[index].cameraEdgeWrap = $0; onProfilesChanged() }
                ))
            }
            .padding(8)
        }
    }

    private func sliderRow(title: String, value: Binding<Double>, range: ClosedRange<Double>, format: String) -> some View {
        HStack {
            Text(title)
                .frame(width: 160, alignment: .leading)
            Slider(value: value, in: range)
            Text(String(format: format, value.wrappedValue))
                .font(.system(.body, design: .monospaced))
                .frame(width: 52, alignment: .trailing)
        }
    }

    // MARK: - Visual Remapping Table

    private func remappingSection(index: Int) -> some View {
        GroupBox("Input Remapping") {
            VStack(spacing: 0) {
                HStack {
                    Text("Controller Input")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 150, alignment: .leading)
                    Text("Assigned Action")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                        .frame(width: 140, alignment: .leading)
                    Spacer()
                    Text("Assign")
                        .font(.caption.weight(.semibold))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)

                Divider()

                ForEach(LogicalInput.allCases) { input in
                    let current = profiles[index].binding(for: input)
                    let isCapturing = (capturingInput == input)

                    HStack(spacing: 10) {
                        Text(input.displayName)
                            .frame(width: 150, alignment: .leading)

                        Text(isCapturing ? "Press any key (Esc cancels)..." : current.displayName)
                            .font(.system(.body, design: .monospaced))
                            .foregroundColor(isCapturing ? .orange : (current == .none ? .secondary : .primary))
                            .frame(minWidth: 140, alignment: .leading)

                        Spacer()

                        Button(isCapturing ? "Cancel" : "Bind Key...") {
                            if isCapturing {
                                stopKeyCapture()
                            } else {
                                startKeyCapture(for: input, profileIndex: index)
                            }
                        }
                        .buttonStyle(.bordered)
                        .tint(isCapturing ? .orange : nil)

                        Menu("Mouse / Preset") {
                            Button("Unbound / None") {
                                setBinding(.none, for: input, profileIndex: index)
                            }
                            Divider()
                            Button("LMB (Left Mouse)") {
                                setBinding(.mouseLeft, for: input, profileIndex: index)
                            }
                            Button("RMB (Right Mouse)") {
                                setBinding(.mouseRight, for: input, profileIndex: index)
                            }
                            Button("MMB (Middle Mouse)") {
                                setBinding(.mouseMiddle, for: input, profileIndex: index)
                            }
                            Button("ScrollUp") {
                                setBinding(.scrollUp, for: input, profileIndex: index)
                            }
                            Button("ScrollDown") {
                                setBinding(.scrollDown, for: input, profileIndex: index)
                            }
                            Divider()
                            Button("Center & Lock Camera (Luna Pointer Lock)") {
                                setBinding(.recenterAndClick, for: input, profileIndex: index)
                            }
                            Button("Esc Key") {
                                setBinding(.key(keyCode: 53, label: "Esc"), for: input, profileIndex: index)
                            }
                        }
                        .frame(width: 130)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)

                    if input != LogicalInput.allCases.last {
                        Divider()
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    // MARK: - Actions

    private func createProfile() {
        stopKeyCapture()
        let newProfile = GameProfile(
            id: UUID(),
            name: "Custom Profile \(profiles.count + 1)",
            targetBundleID: nil,
            leftStickDeadzone: 0.15,
            rightStickDeadzone: 0.12,
            mouseSensitivity: 14.0,
            responseCurve: 1.6,
            invertY: false,
            autoHoldRMBOnRightStick: false,
            bindings: [
                .lStickUp: .key(keyCode: 13, label: "W"),
                .lStickDown: .key(keyCode: 1, label: "S"),
                .lStickLeft: .key(keyCode: 0, label: "A"),
                .lStickRight: .key(keyCode: 2, label: "D")
            ]
        )
        profiles.append(newProfile)
        selectedProfileID = newProfile.id
        onProfilesChanged()
    }

    private func duplicateCurrentProfile() {
        guard let idx = selectedIndex else { return }
        stopKeyCapture()
        var copy = profiles[idx]
        copy.id = UUID()
        copy.name = "\(copy.name) Copy"
        profiles.append(copy)
        selectedProfileID = copy.id
        onProfilesChanged()
    }

    private func deleteCurrentProfile() {
        guard profiles.count > 1, let idx = selectedIndex else { return }
        stopKeyCapture()
        profiles.remove(at: idx)
        let nextIdx = min(idx, profiles.count - 1)
        selectedProfileID = profiles[nextIdx].id
        onProfilesChanged()
    }

    private func setBinding(_ binding: ActionBinding, for input: LogicalInput, profileIndex: Int) {
        stopKeyCapture()
        guard profileIndex < profiles.count else { return }
        profiles[profileIndex].setBinding(binding, for: input)
        onProfilesChanged()
    }

    private func refreshRunningApps() {
        let selfBundle = Bundle.main.bundleIdentifier
        runningApps = NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && $0.bundleIdentifier != selfBundle && $0.bundleIdentifier != nil }
            .sorted { ($0.localizedName ?? "") < ($1.localizedName ?? "") }
    }

    private func chooseAppBundle(for index: Int) {
        let panel = NSOpenPanel()
        panel.title = "Choose Target Application"
        panel.allowedContentTypes = [.applicationBundle]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = URL(fileURLWithPath: "/Applications")

        if panel.runModal() == .OK, let url = panel.url, let bundleID = Bundle(url: url)?.bundleIdentifier {
            profiles[index].targetBundleID = bundleID
            onProfilesChanged()
        }
    }

    private func startKeyCapture(for input: LogicalInput, profileIndex: Int) {
        stopKeyCapture()
        capturingInput = input

        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: [.keyDown, .flagsChanged]) { event in
            let code = event.keyCode
            // Esc cancels capture
            if event.type == .keyDown && code == 53 {
                stopKeyCapture()
                return nil
            }

            if event.type == .flagsChanged {
                // Only capture on modifier press (ignore release)
                let modifierFlags = event.modifierFlags.intersection([.shift, .control, .option, .command, .capsLock])
                guard !modifierFlags.isEmpty else { return nil }
            }

            let label = KeyCodeCatalog.label(for: code, fallbackCharacters: event.type == .keyDown ? event.charactersIgnoringModifiers : nil)
            if profileIndex < profiles.count {
                profiles[profileIndex].setBinding(.key(keyCode: code, label: label), for: input)
                onProfilesChanged()
            }
            stopKeyCapture()
            return nil
        }
    }

    private func stopKeyCapture() {
        if let monitor = keyMonitor {
            NSEvent.removeMonitor(monitor)
            keyMonitor = nil
        }
        capturingInput = nil
    }
}
