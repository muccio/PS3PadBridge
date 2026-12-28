import Foundation
import IOKit
import IOKit.hid

struct HIDElementInfo: Identifiable, Equatable {
    let cookie: UInt32
    let usagePage: UInt32
    let usage: UInt32
    let logicalMin: Int
    let logicalMax: Int
    let isButton: Bool
    let isHat: Bool
    var lastRawValue: Int

    var id: UInt32 { cookie }

    var label: String {
        if isHat {
            return "Hat Switch (cookie \(cookie))"
        } else if isButton {
            return "Button \(usage) (cookie \(cookie))"
        } else {
            return "Axis 0x\(String(usage, radix: 16).uppercased()) (cookie \(cookie))"
        }
    }
}

final class HIDEngine: ObservableObject {
    @Published private(set) var isConnected: Bool = false
    @Published private(set) var deviceName: String = "No Controller Connected"
    @Published private(set) var vendorID: Int = 0
    @Published private(set) var productID: Int = 0
    @Published private(set) var activeCalibration: DeviceCalibration?
    @Published private(set) var uiSnapshot: ControllerSnapshot = ControllerSnapshot()
    @Published private(set) var elements: [HIDElementInfo] = []
    @Published private(set) var lastRawEventSummary: String = "Waiting for input..."
    @Published private(set) var isAutoCentering: Bool = false
    @Published private(set) var autoCenterProgress: Double = 0
    @Published private(set) var isRecordingRange: Bool = false
    @Published private(set) var rangeProgress: Double = 0

    var onDeviceDisconnected: (() -> Void)?
    var onCalibrationUpdated: ((DeviceCalibration) -> Void)?
    var onRawInputEvent: ((HIDElementInfo, Int) -> Void)?

    private var manager: IOHIDManager?
    private var activeDevice: IOHIDDevice?
    private var seizedDevice: IOHIDDevice?
    private var savedCalibrations: [String: DeviceCalibration] = [:]

    private let stateLock = NSLock()
    private var latestSnapshot = ControllerSnapshot()
    private var latestCalibration: DeviceCalibration?
    private var rawValues: [UInt32: Int] = [:]
    private var elementByCookie: [UInt32: HIDElementInfo] = [:]

    private var uiRefreshTimer: Timer?
    private var samplingTimer: DispatchSourceTimer?

    init() {
        savedCalibrations = PersistenceStore.loadCalibrations()
    }

    deinit {
        stop()
    }

    func start() {
        guard manager == nil else { return }

        let mgr = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
        let criteria: [[String: Any]] = [
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_Joystick
            ],
            [
                kIOHIDDeviceUsagePageKey as String: kHIDPage_GenericDesktop,
                kIOHIDDeviceUsageKey as String: kHIDUsage_GD_GamePad
            ]
        ]
        IOHIDManagerSetDeviceMatchingMultiple(mgr, criteria as CFArray)

        let context = Unmanaged.passUnretained(self).toOpaque()

        let matchCallback: IOHIDDeviceCallback = { ctx, _, _, device in
            guard let ctx else { return }
            let engine = Unmanaged<HIDEngine>.fromOpaque(ctx).takeUnretainedValue()
            engine.handleDeviceConnected(device)
        }

        let removeCallback: IOHIDDeviceCallback = { ctx, _, _, device in
            guard let ctx else { return }
            let engine = Unmanaged<HIDEngine>.fromOpaque(ctx).takeUnretainedValue()
            engine.handleDeviceDisconnected(device)
        }

        let inputCallback: IOHIDValueCallback = { ctx, _, _, value in
            guard let ctx else { return }
            let engine = Unmanaged<HIDEngine>.fromOpaque(ctx).takeUnretainedValue()
            engine.handleInputValue(value)
        }

        IOHIDManagerRegisterDeviceMatchingCallback(mgr, matchCallback, context)
        IOHIDManagerRegisterDeviceRemovalCallback(mgr, removeCallback, context)
        IOHIDManagerRegisterInputValueCallback(mgr, inputCallback, context)
        IOHIDManagerScheduleWithRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
        manager = mgr

        uiRefreshTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            guard let self else { return }
            let snap = self.currentSnapshot()
            if self.uiSnapshot != snap {
                self.uiSnapshot = snap
            }
        }
    }

    func stop() {
        samplingTimer?.cancel()
        samplingTimer = nil
        uiRefreshTimer?.invalidate()
        uiRefreshTimer = nil

        if let seized = seizedDevice {
            IOHIDDeviceClose(seized, IOOptionBits(kIOHIDOptionsTypeNone))
            seizedDevice = nil
        }

        if let mgr = manager {
            IOHIDManagerUnscheduleFromRunLoop(mgr, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDManagerClose(mgr, IOOptionBits(kIOHIDOptionsTypeNone))
            manager = nil
        }
        activeDevice = nil
    }

    func currentSnapshot() -> ControllerSnapshot {
        stateLock.lock()
        let snap = latestSnapshot
        stateLock.unlock()
        return snap
    }

    func currentCalibration() -> DeviceCalibration? {
        stateLock.lock()
        let cal = latestCalibration
        stateLock.unlock()
        return cal
    }

    func updateCalibration(_ calibration: DeviceCalibration) {
        stateLock.lock()
        latestCalibration = calibration
        stateLock.unlock()

        savedCalibrations[calibration.deviceKey] = calibration
        PersistenceStore.saveCalibrations(savedCalibrations)
        recomputeSnapshot()

        DispatchQueue.main.async { [weak self] in
            self?.activeCalibration = calibration
            self?.onCalibrationUpdated?(calibration)
        }
    }

    // MARK: - Auto-Center Neutral (600ms, ~60 samples)

    func runAutoCenter(completion: ((DeviceCalibration?) -> Void)? = nil) {
        guard let cal = currentCalibration(), !isAutoCentering, !isRecordingRange else {
            completion?(nil)
            return
        }

        DispatchQueue.main.async {
            self.isAutoCentering = true
            self.autoCenterProgress = 0
        }

        let totalSamples = 60
        var collected: [UInt32: [Int]] = [:]
        let stickAxes: [AxisCalibration?] = [cal.leftStickX, cal.leftStickY, cal.rightStickX, cal.rightStickY]
        for axis in stickAxes.compactMap({ $0 }) {
            collected[axis.cookie] = []
        }

        var count = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(10), leeway: .milliseconds(1))
        timer.setEventHandler { [weak self] in
            guard let self else {
                timer.cancel()
                return
            }

            self.stateLock.lock()
            for cookie in collected.keys {
                if let val = self.rawValues[cookie] {
                    collected[cookie]?.append(val)
                }
            }
            self.stateLock.unlock()

            count += 1
            self.autoCenterProgress = Double(count) / Double(totalSamples)

            if count >= totalSamples {
                timer.cancel()
                self.samplingTimer = nil
                self.isAutoCentering = false
                self.autoCenterProgress = 1.0

                guard var updated = self.currentCalibration() else {
                    completion?(nil)
                    return
                }

                func applySamples(to axis: inout AxisCalibration?) {
                    guard var a = axis, let samples = collected[a.cookie], !samples.isEmpty else { return }
                    let mean = Double(samples.reduce(0, +)) / Double(samples.count)
                    let maxDev = samples.map { abs(Double($0) - mean) }.max() ?? 0.0
                    let span = max(1.0, Double(a.maxRaw - a.minRaw))
                    a.centerRaw = mean
                    a.restJitter = min(0.45, maxDev / span)
                    axis = a
                }

                applySamples(to: &updated.leftStickX)
                applySamples(to: &updated.leftStickY)
                applySamples(to: &updated.rightStickX)
                applySamples(to: &updated.rightStickY)

                self.updateCalibration(updated)
                completion?(updated)
            }
        }
        samplingTimer?.cancel()
        samplingTimer = timer
        timer.resume()
    }

    // MARK: - Full-Circle Stick Range Recording (3.0s)

    func runStickRangeRecording(completion: ((DeviceCalibration?) -> Void)? = nil) {
        guard let cal = currentCalibration(), !isAutoCentering, !isRecordingRange else {
            completion?(nil)
            return
        }

        DispatchQueue.main.async {
            self.isRecordingRange = true
            self.rangeProgress = 0
        }

        let totalTicks = 150 // 3.0s at 20ms
        var observedMin: [UInt32: Int] = [:]
        var observedMax: [UInt32: Int] = [:]
        let stickCookies = [cal.leftStickX, cal.leftStickY, cal.rightStickX, cal.rightStickY]
            .compactMap { $0?.cookie }

        var tick = 0
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now(), repeating: .milliseconds(20), leeway: .milliseconds(2))
        timer.setEventHandler { [weak self] in
            guard let self else {
                timer.cancel()
                return
            }

            self.stateLock.lock()
            for cookie in stickCookies {
                if let val = self.rawValues[cookie] {
                    observedMin[cookie] = min(observedMin[cookie] ?? val, val)
                    observedMax[cookie] = max(observedMax[cookie] ?? val, val)
                }
            }
            self.stateLock.unlock()

            tick += 1
            self.rangeProgress = Double(tick) / Double(totalTicks)

            if tick >= totalTicks {
                timer.cancel()
                self.samplingTimer = nil
                self.isRecordingRange = false
                self.rangeProgress = 1.0

                guard var updated = self.currentCalibration() else {
                    completion?(nil)
                    return
                }

                func applyRange(to axis: inout AxisCalibration?) {
                    guard var a = axis,
                          let lo = observedMin[a.cookie],
                          let hi = observedMax[a.cookie],
                          hi - lo >= 8 else { return }
                    a.minRaw = lo
                    a.maxRaw = hi
                    if a.centerRaw < Double(lo) || a.centerRaw > Double(hi) {
                        a.centerRaw = Double(lo + hi) / 2.0
                    }
                    axis = a
                }

                applyRange(to: &updated.leftStickX)
                applyRange(to: &updated.leftStickY)
                applyRange(to: &updated.rightStickX)
                applyRange(to: &updated.rightStickY)

                self.updateCalibration(updated)
                completion?(updated)
            }
        }
        samplingTimer?.cancel()
        samplingTimer = timer
        timer.resume()
    }

    // MARK: - IOHID Callbacks

    private func handleDeviceConnected(_ device: IOHIDDevice) {
        if let prevSeized = seizedDevice, prevSeized !== device {
            IOHIDDeviceClose(prevSeized, IOOptionBits(kIOHIDOptionsTypeNone))
            seizedDevice = nil
        }

        activeDevice = device

        // Exclusively seize ONLY the matched gamepad/joystick so Chrome's Web Gamepad API
        // and Roblox do not receive raw controller input at the same time as our CGEvent
        // mouse/keyboard events (eliminates Fortnite dual-input mode-switching stutter).
        var seized = false
        if IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted {
            if IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeSeizeDevice)) == kIOReturnSuccess {
                seizedDevice = device
                seized = true
            }
        }

        let vid = (IOHIDDeviceGetProperty(device, kIOHIDVendorIDKey as CFString) as? NSNumber)?.intValue ?? 0
        let pid = (IOHIDDeviceGetProperty(device, kIOHIDProductIDKey as CFString) as? NSNumber)?.intValue ?? 0
        let name = (IOHIDDeviceGetProperty(device, kIOHIDProductKey as CFString) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            ?? "USB HID Controller"

        let discovered = discoverElements(for: device)
        let deviceKey = "\(vid):\(pid)"
        let calibration: DeviceCalibration
        if let existing = savedCalibrations[deviceKey] {
            calibration = existing
        } else {
            calibration = buildGenericCalibration(vid: vid, pid: pid, name: name, elements: discovered)
            savedCalibrations[deviceKey] = calibration
            PersistenceStore.saveCalibrations(savedCalibrations)
        }

        stateLock.lock()
        rawValues.removeAll()
        elementByCookie.removeAll()
        for info in discovered {
            elementByCookie[info.cookie] = info
            rawValues[info.cookie] = info.lastRawValue
        }
        latestCalibration = calibration
        latestSnapshot = ControllerSnapshot()
        stateLock.unlock()

        recomputeSnapshot()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isConnected = true
            self.vendorID = vid
            self.productID = pid
            self.deviceName = name
            self.elements = discovered
            self.activeCalibration = calibration
            self.lastRawEventSummary = seized ? "Connected (Exclusive): \(name)" : "Connected: \(name)"
        }
    }

    private func handleDeviceDisconnected(_ device: IOHIDDevice) {
        if let current = activeDevice, current !== device {
            return
        }
        if let seized = seizedDevice, seized === device {
            IOHIDDeviceClose(seized, IOOptionBits(kIOHIDOptionsTypeNone))
            seizedDevice = nil
        }
        activeDevice = nil

        stateLock.lock()
        rawValues.removeAll()
        elementByCookie.removeAll()
        latestSnapshot = ControllerSnapshot()
        latestCalibration = nil
        stateLock.unlock()

        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.isConnected = false
            self.vendorID = 0
            self.productID = 0
            self.deviceName = "No Controller Connected"
            self.elements = []
            self.activeCalibration = nil
            self.uiSnapshot = ControllerSnapshot()
            self.lastRawEventSummary = "Controller disconnected"
            self.onDeviceDisconnected?()
        }
    }

    private func handleInputValue(_ value: IOHIDValue) {
        let element = IOHIDValueGetElement(value)
        let cookie = IOHIDElementGetCookie(element)
        let intVal = IOHIDValueGetIntegerValue(value)

        stateLock.lock()
        let prev = rawValues[cookie]
        rawValues[cookie] = intVal
        var info = elementByCookie[cookie]
        if var updatedInfo = info {
            updatedInfo.lastRawValue = intVal
            elementByCookie[cookie] = updatedInfo
            info = updatedInfo
        }
        stateLock.unlock()

        recomputeSnapshot()

        if let info, prev != intVal {
            let summary = "\(info.label) = \(intVal)"
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.lastRawEventSummary = summary
                if let idx = self.elements.firstIndex(where: { $0.cookie == cookie }) {
                    self.elements[idx].lastRawValue = intVal
                }
                self.onRawInputEvent?(info, intVal)
            }
        }
    }

    // MARK: - Generic Element Discovery & Snapshot Computation

    private func discoverElements(for device: IOHIDDevice) -> [HIDElementInfo] {
        guard let cfArray = IOHIDDeviceCopyMatchingElements(device, nil, IOOptionBits(kIOHIDOptionsTypeNone)) as? [IOHIDElement] else {
            return []
        }

        var result: [HIDElementInfo] = []
        var seenCookies = Set<UInt32>()

        for elem in cfArray {
            let type = IOHIDElementGetType(elem)
            guard type == kIOHIDElementTypeInput_Misc
                    || type == kIOHIDElementTypeInput_Button
                    || type == kIOHIDElementTypeInput_Axis else {
                continue
            }

            let cookie = IOHIDElementGetCookie(elem)
            guard seenCookies.insert(cookie).inserted else { continue }

            let usagePage = IOHIDElementGetUsagePage(elem)
            let usage = IOHIDElementGetUsage(elem)
            let lo = IOHIDElementGetLogicalMin(elem)
            let hi = IOHIDElementGetLogicalMax(elem)

            let isHat = (usagePage == UInt32(kHIDPage_GenericDesktop) && usage == UInt32(kHIDUsage_GD_Hatswitch))
            let isButton = (usagePage == UInt32(kHIDPage_Button) && usage >= 1)
            let isAxis = (usagePage == UInt32(kHIDPage_GenericDesktop) && !isHat && (hi - lo) > 1)

            guard isHat || isButton || isAxis else { continue }

            let initialValue = isAxis ? (lo + hi) / 2 : (isHat ? hi + 1 : 0)
            result.append(HIDElementInfo(
                cookie: cookie,
                usagePage: usagePage,
                usage: usage,
                logicalMin: lo,
                logicalMax: hi,
                isButton: isButton,
                isHat: isHat,
                lastRawValue: initialValue
            ))
        }

        return result.sorted { lhs, rhs in
            if lhs.usagePage != rhs.usagePage { return lhs.usagePage < rhs.usagePage }
            return lhs.usage < rhs.usage
        }
    }

    private func buildGenericCalibration(vid: Int, pid: Int, name: String, elements: [HIDElementInfo]) -> DeviceCalibration {
        var cal = DeviceCalibration(vendorID: vid, productID: pid, deviceName: name)

        func makeAxis(_ info: HIDElementInfo) -> AxisCalibration {
            AxisCalibration(
                cookie: info.cookie,
                minRaw: info.logicalMin,
                maxRaw: info.logicalMax,
                centerRaw: Double(info.logicalMin + info.logicalMax) / 2.0,
                restJitter: 0.02
            )
        }

        let axes = elements.filter { !$0.isButton && !$0.isHat }
        if let lx = axes.first(where: { $0.usage == UInt32(kHIDUsage_GD_X) }) {
            cal.leftStickX = makeAxis(lx)
        }
        if let ly = axes.first(where: { $0.usage == UInt32(kHIDUsage_GD_Y) }) {
            cal.leftStickY = makeAxis(ly)
        }
        if let rx = axes.first(where: { $0.usage == UInt32(kHIDUsage_GD_Z) })
            ?? axes.first(where: { $0.usage == UInt32(kHIDUsage_GD_Rx) }) {
            cal.rightStickX = makeAxis(rx)
        }
        if let ry = axes.first(where: { $0.usage == UInt32(kHIDUsage_GD_Rz) })
            ?? axes.first(where: { $0.usage == UInt32(kHIDUsage_GD_Ry) }) {
            cal.rightStickY = makeAxis(ry)
        }

        if let hat = elements.first(where: { $0.isHat }) {
            cal.dpadHatCookie = hat.cookie
            cal.dpadHatMin = hat.logicalMin
            cal.dpadHatMax = hat.logicalMax
        }

        // Generic HID Button 1..16 default ordering (fully re-learnable via Calibration Wizard)
        let buttons = elements.filter { $0.isButton }.sorted { $0.usage < $1.usage }
        let defaultOrder: [LogicalButton] = [
            .square, .cross, .circle, .triangle,
            .l1, .r1, .l2, .r2,
            .select, .start, .l3, .r3,
            .dpadUp, .dpadRight, .dpadDown, .dpadLeft
        ]
        for (idx, logical) in defaultOrder.enumerated() where idx < buttons.count {
            if cal.dpadHatCookie != nil && [.dpadUp, .dpadRight, .dpadDown, .dpadLeft].contains(logical) {
                continue
            }
            cal.buttonCookies[logical] = buttons[idx].cookie
        }

        return cal
    }

    private func recomputeSnapshot() {
        stateLock.lock()
        defer { stateLock.unlock() }

        guard let cal = latestCalibration else {
            latestSnapshot = ControllerSnapshot()
            return
        }

        var snap = ControllerSnapshot()

        if let lx = cal.leftStickX, let raw = rawValues[lx.cookie] {
            snap.leftX = lx.normalize(raw)
            snap.rawLeftX = lx.normalizeRaw(raw)
        }
        if let ly = cal.leftStickY, let raw = rawValues[ly.cookie] {
            snap.leftY = ly.normalize(raw)
            snap.rawLeftY = ly.normalizeRaw(raw)
        }
        if let rx = cal.rightStickX, let raw = rawValues[rx.cookie] {
            snap.rightX = rx.normalize(raw)
            snap.rawRightX = rx.normalizeRaw(raw)
        }
        if let ry = cal.rightStickY, let raw = rawValues[ry.cookie] {
            snap.rightY = ry.normalize(raw)
            snap.rawRightY = ry.normalizeRaw(raw)
        }

        // Generic buttons read as 0/1
        for (button, cookie) in cal.buttonCookies {
            if let raw = rawValues[cookie], raw != 0 {
                snap.pressedButtons.insert(button)
            }
        }

        // 8-way Hat Switch decoding (0=N, 1=NE, 2=E, 3=SE, 4=S, 5=SW, 6=W, 7=NW)
        if let hatCookie = cal.dpadHatCookie, let rawHat = rawValues[hatCookie] {
            let dir = rawHat - cal.dpadHatMin
            switch dir {
            case 0: snap.pressedButtons.insert(.dpadUp)
            case 1: snap.pressedButtons.formUnion([.dpadUp, .dpadRight])
            case 2: snap.pressedButtons.insert(.dpadRight)
            case 3: snap.pressedButtons.formUnion([.dpadDown, .dpadRight])
            case 4: snap.pressedButtons.insert(.dpadDown)
            case 5: snap.pressedButtons.formUnion([.dpadDown, .dpadLeft])
            case 6: snap.pressedButtons.insert(.dpadLeft)
            case 7: snap.pressedButtons.formUnion([.dpadUp, .dpadLeft])
            default: break
            }
        }

        latestSnapshot = snap
    }
}
