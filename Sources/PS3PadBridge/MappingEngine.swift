import Foundation
import CoreGraphics

final class MappingEngine {
    private let hidEngine: HIDEngine
    private let injector: InputInjector
    private let queue = DispatchQueue(label: "com.ps3padbridge.mapping", qos: .userInteractive)
    private var timer: DispatchSourceTimer?

    private let configLock = NSLock()
    private var activeProfile: GameProfile
    private var isInjectionAllowed: Bool = false

    // Internal tick state (accessed strictly on `queue`)
    private var wasInjectionAllowed: Bool = false
    private var prevKillComboPressed: Bool = false
    private var activeKeys: Set<CGKeyCode> = []
    private var activeMouseButtons: Set<CGMouseButton> = []
    private var prevScrollUp: Bool = false
    private var prevScrollDown: Bool = false
    private var prevRecenterPressed: Bool = false
    private var lastScrollUpTime: TimeInterval = 0
    private var lastScrollDownTime: TimeInterval = 0

    private var smoothVelX: Double = 0
    private var smoothVelY: Double = 0
    private var mouseAccumX: Double = 0
    private var mouseAccumY: Double = 0
    private var lastTickTime: TimeInterval = 0
    private var autoRMBHeld: Bool = false
    private var lastRightStickActiveTime: TimeInterval = 0

    var onKillSwitchTriggered: (() -> Void)?

    init(hidEngine: HIDEngine, injector: InputInjector, initialProfile: GameProfile) {
        self.hidEngine = hidEngine
        self.injector = injector
        self.activeProfile = initialProfile
    }

    deinit {
        stop()
    }

    func updateProfile(_ profile: GameProfile) {
        configLock.lock()
        let changed = (activeProfile.id != profile.id)
        activeProfile = profile
        configLock.unlock()

        if changed {
            resetStateAndRelease()
        }
    }

    func setInjectionAllowed(_ allowed: Bool) {
        configLock.lock()
        let changed = (isInjectionAllowed != allowed)
        isInjectionAllowed = allowed
        configLock.unlock()

        if changed && !allowed {
            resetStateAndRelease()
        }
    }

    func resetStateAndRelease() {
        injector.releaseAll()
        queue.async { [weak self] in
            guard let self else { return }
            self.activeKeys.removeAll()
            self.activeMouseButtons.removeAll()
            self.prevScrollUp = false
            self.prevScrollDown = false
            self.prevRecenterPressed = false
            self.smoothVelX = 0
            self.smoothVelY = 0
            self.mouseAccumX = 0
            self.mouseAccumY = 0
            self.lastTickTime = 0
            self.autoRMBHeld = false
            self.lastRightStickActiveTime = 0
        }
    }

    func start() {
        guard timer == nil else { return }
        let t = DispatchSource.makeTimerSource(queue: queue)
        // 120Hz tick loop (8.333ms)
        t.schedule(deadline: .now(), repeating: .nanoseconds(8_333_333), leeway: .microseconds(500))
        t.setEventHandler { [weak self] in
            self?.tick()
        }
        timer = t
        t.resume()
    }

    func stop() {
        timer?.cancel()
        timer = nil
        injector.releaseAll()
    }

    private func tick() {
        let snapshot = hidEngine.currentSnapshot()
        let calibration = hidEngine.currentCalibration()

        // Safety Kill-Switch: controller Select + Start simultaneously
        let killCombo = snapshot.pressedButtons.contains(.select) && snapshot.pressedButtons.contains(.start)
        if killCombo && !prevKillComboPressed {
            prevKillComboPressed = true
            injector.releaseAll()
            activeKeys.removeAll()
            activeMouseButtons.removeAll()
            smoothVelX = 0
            smoothVelY = 0
            mouseAccumX = 0
            mouseAccumY = 0
            lastTickTime = 0
            autoRMBHeld = false
            DispatchQueue.main.async { [weak self] in
                self?.onKillSwitchTriggered?()
            }
            return
        } else if !killCombo {
            prevKillComboPressed = false
        }

        configLock.lock()
        let profile = activeProfile
        let allowed = isInjectionAllowed
        configLock.unlock()

        guard allowed, let cal = calibration else {
            if wasInjectionAllowed {
                wasInjectionAllowed = false
                injector.releaseAll()
                activeKeys.removeAll()
                activeMouseButtons.removeAll()
                smoothVelX = 0
                smoothVelY = 0
                mouseAccumX = 0
                mouseAccumY = 0
                lastTickTime = 0
                autoRMBHeld = false
                prevRecenterPressed = false
            }
            return
        }
        wasInjectionAllowed = true

        let now = ProcessInfo.processInfo.systemUptime
        let nominalDt = 1.0 / 120.0
        let rawDt = (lastTickTime > 0) ? (now - lastTickTime) : nominalDt
        lastTickTime = now
        let dtScale = min(2.5, max(0.4, rawDt / nominalDt))

        // 1. Evaluate Left Stick directional bindings with Drift Floor Protection
        let leftDeadzoneX = cal.leftStickX?.effectiveDeadzone(profileDeadzone: profile.leftStickDeadzone)
            ?? profile.leftStickDeadzone
        let leftDeadzoneY = cal.leftStickY?.effectiveDeadzone(profileDeadzone: profile.leftStickDeadzone)
            ?? profile.leftStickDeadzone

        var activeInputs = Set<LogicalInput>()
        if snapshot.leftY < -leftDeadzoneY { activeInputs.insert(.lStickUp) }
        if snapshot.leftY > leftDeadzoneY { activeInputs.insert(.lStickDown) }
        if snapshot.leftX < -leftDeadzoneX { activeInputs.insert(.lStickLeft) }
        if snapshot.leftX > leftDeadzoneX { activeInputs.insert(.lStickRight) }

        for input in LogicalInput.allCases {
            if let btn = input.logicalButton, snapshot.pressedButtons.contains(btn) {
                activeInputs.insert(input)
            }
        }

        // 2. Aggregate desired keys, mouse buttons, scroll, and recenter triggers
        var desiredKeys = Set<CGKeyCode>()
        var desiredMouseButtons = Set<CGMouseButton>()
        var scrollUpHeld = false
        var scrollDownHeld = false
        var recenterHeld = false

        for input in activeInputs {
            switch profile.binding(for: input) {
            case .none:
                break
            case .key(let code, _):
                desiredKeys.insert(CGKeyCode(code))
            case .mouseLeft:
                desiredMouseButtons.insert(.left)
            case .mouseRight:
                desiredMouseButtons.insert(.right)
            case .mouseMiddle:
                desiredMouseButtons.insert(.center)
            case .scrollUp:
                scrollUpHeld = true
            case .scrollDown:
                scrollDownHeld = true
            case .recenterAndClick:
                recenterHeld = true
            }
        }

        // One-shot Center & Lock Camera (re-engages Chrome Pointer Lock on Amazon Luna)
        if recenterHeld && !prevRecenterPressed {
            injector.centerCursorAndClick()
        }
        prevRecenterPressed = recenterHeld

        // 3. Right Stick -> Time-compensated, Sub-Pixel Smoothed Relative Mouse Delta
        let rightJitter = max(cal.rightStickX?.restJitter ?? 0.0, cal.rightStickY?.restJitter ?? 0.0)
        let rightDeadzone = max(profile.rightStickDeadzone, rightJitter + 0.03)

        let rx = snapshot.rightX
        let ry = snapshot.rightY
        let mag = hypot(rx, ry)

        var stepX: Int = 0
        var stepY: Int = 0
        var subPixelDX: Double = 0
        var subPixelDY: Double = 0

        if mag > rightDeadzone {
            let normalizedMag = min(1.0, (mag - rightDeadzone) / max(0.001, 1.0 - rightDeadzone))
            let curved = pow(normalizedMag, profile.responseCurve)
            let speed = curved * profile.mouseSensitivity
            let dirX = rx / mag
            let dirY = profile.invertY ? -(ry / mag) : (ry / mag)

            // Smooth exponential velocity filter (removes budget potentiometer micro-steps)
            let alpha = 0.35
            smoothVelX = smoothVelX * (1.0 - alpha) + (dirX * speed) * alpha
            smoothVelY = smoothVelY * (1.0 - alpha) + (dirY * speed) * alpha

            subPixelDX = smoothVelX * dtScale
            subPixelDY = smoothVelY * dtScale

            mouseAccumX += subPixelDX
            mouseAccumY += subPixelDY

            stepX = Int(mouseAccumX.rounded(.towardZero))
            stepY = Int(mouseAccumY.rounded(.towardZero))
            mouseAccumX -= Double(stepX)
            mouseAccumY -= Double(stepY)

            if profile.autoHoldRMBOnRightStick {
                if !autoRMBHeld && profile.cameraEdgeWrap {
                    injector.prepareForAutoRMBDrag()
                }
                lastRightStickActiveTime = now
                autoRMBHeld = true
            }
        } else {
            // Smooth decay to zero over ~2 frames instead of abrupt stop
            smoothVelX = 0
            smoothVelY = 0
            mouseAccumX = 0
            mouseAccumY = 0
            if autoRMBHeld {
                if !profile.autoHoldRMBOnRightStick || (now - lastRightStickActiveTime >= 0.180) {
                    autoRMBHeld = false
                }
            }
        }

        if autoRMBHeld {
            desiredMouseButtons.insert(.right)
        }

        // 4. Sync Keyboard State
        for key in activeKeys.subtracting(desiredKeys) {
            injector.setKey(key, down: false)
        }
        for key in desiredKeys.subtracting(activeKeys) {
            injector.setKey(key, down: true)
        }
        activeKeys = desiredKeys

        // 5. Sync Mouse Button State (before moveMouse so drag event switching is exact)
        for btn in activeMouseButtons.subtracting(desiredMouseButtons) {
            injector.setMouseButton(btn, down: false)
        }
        for btn in desiredMouseButtons.subtracting(activeMouseButtons) {
            injector.setMouseButton(btn, down: true)
        }
        activeMouseButtons = desiredMouseButtons

        // 6. Emit Relative Mouse Move / Drag with exact sub-pixel unaccelerated deltas
        if stepX != 0 || stepY != 0 || abs(subPixelDX) > 0.01 || abs(subPixelDY) > 0.01 {
            injector.moveMouse(
                dx: Double(stepX),
                dy: Double(stepY),
                unacceleratedDX: subPixelDX,
                unacceleratedDY: subPixelDY,
                edgeWrap: profile.cameraEdgeWrap,
                autoRMBDrag: autoRMBHeld
            )
        }

        // 7. Emit Scroll Wheel pulses on rising edge + gentle repeat while held
        let scrollRepeatInterval: TimeInterval = 0.22
        if scrollUpHeld {
            if !prevScrollUp || (now - lastScrollUpTime >= scrollRepeatInterval) {
                injector.scroll(deltaY: 1)
                lastScrollUpTime = now
            }
        }
        prevScrollUp = scrollUpHeld

        if scrollDownHeld {
            if !prevScrollDown || (now - lastScrollDownTime >= scrollRepeatInterval) {
                injector.scroll(deltaY: -1)
                lastScrollDownTime = now
            }
        }
        prevScrollDown = scrollDownHeld
    }
}
