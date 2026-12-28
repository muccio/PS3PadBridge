import Foundation
import CoreGraphics

final class InputInjector {
    private let lock = NSLock()
    private let eventSource: CGEventSource?

    private var pressedKeys: Set<CGKeyCode> = []
    private var leftMouseDown: Bool = false
    private var rightMouseDown: Bool = false
    private var middleMouseDown: Bool = false

    init() {
        let source = CGEventSource(stateID: .hidSystemState)
        source?.localEventsSuppressionInterval = 0.0
        self.eventSource = source
    }

    func setKey(_ keyCode: CGKeyCode, down: Bool) {
        lock.lock()
        let shouldPost: Bool
        if down {
            shouldPost = pressedKeys.insert(keyCode).inserted
        } else {
            shouldPost = pressedKeys.remove(keyCode) != nil
        }
        let currentModifiers = modifierFlagsLocked()
        lock.unlock()

        guard shouldPost else { return }
        guard let event = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: down) else {
            return
        }
        event.flags = currentModifiers
        event.post(tap: .cghidEventTap)
    }

    func setMouseButton(_ button: CGMouseButton, down: Bool) {
        lock.lock()
        let shouldPost: Bool
        switch button {
        case .left:
            shouldPost = (leftMouseDown != down)
            leftMouseDown = down
        case .right:
            shouldPost = (rightMouseDown != down)
            rightMouseDown = down
        case .center:
            shouldPost = (middleMouseDown != down)
            middleMouseDown = down
        @unknown default:
            shouldPost = false
        }
        lock.unlock()

        guard shouldPost else { return }

        let loc = currentCursorLocation()
        postMouseButtonEvent(button, down: down, at: loc)
    }

    /// Warps the cursor to the center of the active display and performs a quick left click
    /// to re-engage Chrome Pointer Lock (e.g. Amazon Luna / Fortnite) with one controller press.
    func centerCursorAndClick() {
        let bounds = activeDisplayBounds(containing: currentCursorLocation())
        let center = CGPoint(x: bounds.midX, y: bounds.midY)
        CGWarpMouseCursorPosition(center)
        postMouseButtonEvent(.left, down: true, at: center)
        postMouseButtonEvent(.left, down: false, at: center)
    }

    /// Ensures the cursor starts away from screen edges before Roblox auto-RMB camera dragging begins.
    func prepareForAutoRMBDrag() {
        let current = currentCursorLocation()
        let bounds = activeDisplayBounds(containing: current)
        let safeRect = bounds.insetBy(dx: 140, dy: 140)
        if !safeRect.contains(current) {
            CGWarpMouseCursorPosition(CGPoint(x: bounds.midX, y: bounds.midY))
        }
    }

    func moveMouse(dx: Double, dy: Double, edgeWrap: Bool = true, autoRMBDrag: Bool = false) {
        let deltaX = Int64(dx.rounded())
        let deltaY = Int64(dy.rounded())
        guard deltaX != 0 || deltaY != 0 else { return }

        lock.lock()
        let isLeft = leftMouseDown
        let isRight = rightMouseDown
        let isMiddle = middleMouseDown
        lock.unlock()

        var current = currentCursorLocation()
        let activeBounds = activeDisplayBounds(containing: current)
        let allBounds = desktopBounds()

        var nextX = current.x + Double(deltaX)
        var nextY = current.y + Double(deltaY)

        if edgeWrap {
            let center = CGPoint(x: activeBounds.midX, y: activeBounds.midY)
            if autoRMBDrag && isRight && !isLeft {
                // Roblox 3rd-person camera: if cursor nears screen edge while dragging RMB,
                // cleanly release -> warp to center -> re-press RMB for infinite 360-degree turn.
                let dragSafe = activeBounds.insetBy(dx: 50, dy: 50)
                if !dragSafe.contains(CGPoint(x: nextX, y: nextY)) {
                    postMouseButtonEvent(.right, down: false, at: current)
                    CGWarpMouseCursorPosition(center)
                    postMouseButtonEvent(.right, down: true, at: center)
                    current = center
                    nextX = center.x + Double(deltaX)
                    nextY = center.y + Double(deltaY)
                }
            } else if !isLeft && !isRight && !isMiddle {
                // Pointer Lock / free camera: prevent cursor from getting pinned at screen edges,
                // Dock, or Menu Bar so relative deltas never stall.
                let moveSafe = activeBounds.insetBy(dx: 24, dy: 24)
                if !moveSafe.contains(CGPoint(x: nextX, y: nextY)) {
                    CGWarpMouseCursorPosition(center)
                    current = center
                    nextX = center.x + Double(deltaX)
                    nextY = center.y + Double(deltaY)
                }
            }
        }

        nextX = min(max(nextX, allBounds.minX), allBounds.maxX - 1.0)
        nextY = min(max(nextY, allBounds.minY), allBounds.maxY - 1.0)
        let nextPoint = CGPoint(x: nextX, y: nextY)

        // Drag Event Type Switching:
        // While LMB is held emit .leftMouseDragged, while RMB is held emit .rightMouseDragged, otherwise .mouseMoved.
        let eventType: CGEventType
        let button: CGMouseButton
        if isLeft {
            eventType = .leftMouseDragged
            button = .left
        } else if isRight {
            eventType = .rightMouseDragged
            button = .right
        } else if isMiddle {
            eventType = .otherMouseDragged
            button = .center
        } else {
            eventType = .mouseMoved
            button = .left
        }

        guard let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: eventType,
            mouseCursorPosition: nextPoint,
            mouseButton: button
        ) else { return }

        // Relative Mouse Delta (standard + unaccelerated fields):
        // Chrome Pointer Lock with { unadjustedMovement: true } (used by Amazon Luna / Fortnite)
        // reads eventUnacceleratedPointerMovementX/Y rather than mouseEventDeltaX/Y.
        event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        event.setDoubleValueField(.eventUnacceleratedPointerMovementX, value: Double(deltaX))
        event.setDoubleValueField(.eventUnacceleratedPointerMovementY, value: Double(deltaY))
        event.post(tap: .cghidEventTap)
    }

    func scroll(deltaY: Int32) {
        guard deltaY != 0 else { return }
        guard let event = CGEvent(
            scrollWheelEvent2Source: eventSource,
            units: .line,
            wheelCount: 1,
            wheel1: deltaY,
            wheel2: 0,
            wheel3: 0
        ) else { return }
        event.post(tap: .cghidEventTap)
    }

    func releaseAll() {
        lock.lock()
        let keysToRelease = Array(pressedKeys)
        pressedKeys.removeAll()
        let releaseLeft = leftMouseDown
        let releaseRight = rightMouseDown
        let releaseMiddle = middleMouseDown
        leftMouseDown = false
        rightMouseDown = false
        middleMouseDown = false
        lock.unlock()

        for keyCode in keysToRelease {
            if let event = CGEvent(keyboardEventSource: eventSource, virtualKey: keyCode, keyDown: false) {
                event.post(tap: .cghidEventTap)
            }
        }

        let loc = currentCursorLocation()
        if releaseLeft { postMouseButtonEvent(.left, down: false, at: loc) }
        if releaseRight { postMouseButtonEvent(.right, down: false, at: loc) }
        if releaseMiddle { postMouseButtonEvent(.center, down: false, at: loc) }
    }

    private func postMouseButtonEvent(_ button: CGMouseButton, down: Bool, at loc: CGPoint) {
        let eventType: CGEventType
        switch (button, down) {
        case (.left, true): eventType = .leftMouseDown
        case (.left, false): eventType = .leftMouseUp
        case (.right, true): eventType = .rightMouseDown
        case (.right, false): eventType = .rightMouseUp
        case (.center, true): eventType = .otherMouseDown
        case (.center, false): eventType = .otherMouseUp
        @unknown default: return
        }

        if let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: eventType,
            mouseCursorPosition: loc,
            mouseButton: button
        ) {
            event.post(tap: .cghidEventTap)
        }
    }

    private func currentCursorLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
    }

    private func activeDisplayBounds(containing point: CGPoint) -> CGRect {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        if displayCount > 0 {
            var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
            CGGetActiveDisplayList(displayCount, &displays, &displayCount)
            for id in displays {
                let rect = CGDisplayBounds(id)
                if rect.contains(point) {
                    return rect
                }
            }
        }
        return CGDisplayBounds(CGMainDisplayID())
    }

    private func desktopBounds() -> CGRect {
        var displayCount: UInt32 = 0
        CGGetActiveDisplayList(0, nil, &displayCount)
        if displayCount == 0 {
            return CGDisplayBounds(CGMainDisplayID())
        }
        var displays = [CGDirectDisplayID](repeating: 0, count: Int(displayCount))
        CGGetActiveDisplayList(displayCount, &displays, &displayCount)
        var unionRect = CGDisplayBounds(displays[0])
        for id in displays.dropFirst() {
            unionRect = unionRect.union(CGDisplayBounds(id))
        }
        return unionRect
    }

    private func modifierFlagsLocked() -> CGEventFlags {
        var flags: CGEventFlags = []
        if pressedKeys.contains(56) || pressedKeys.contains(60) { flags.insert(.maskShift) }
        if pressedKeys.contains(59) || pressedKeys.contains(62) { flags.insert(.maskControl) }
        if pressedKeys.contains(58) || pressedKeys.contains(61) { flags.insert(.maskAlternate) }
        if pressedKeys.contains(55) || pressedKeys.contains(54) { flags.insert(.maskCommand) }
        return flags
    }
}
