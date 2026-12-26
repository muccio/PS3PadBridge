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
        self.eventSource = CGEventSource(stateID: .hidSystemState)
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

        guard let event = CGEvent(
            mouseEventSource: eventSource,
            mouseType: eventType,
            mouseCursorPosition: loc,
            mouseButton: button
        ) else { return }
        event.post(tap: .cghidEventTap)
    }

    func moveMouse(dx: Double, dy: Double) {
        let deltaX = Int64(dx.rounded())
        let deltaY = Int64(dy.rounded())
        guard deltaX != 0 || deltaY != 0 else { return }

        lock.lock()
        let isLeft = leftMouseDown
        let isRight = rightMouseDown
        let isMiddle = middleMouseDown
        lock.unlock()

        let current = currentCursorLocation()
        let bounds = desktopBounds()
        let nextX = min(max(current.x + Double(deltaX), bounds.minX), bounds.maxX - 1.0)
        let nextY = min(max(current.y + Double(deltaY), bounds.minY), bounds.maxY - 1.0)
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

        // Relative Mouse Delta (essential for Chrome Pointer Lock in Amazon Luna & Roblox camera)
        event.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        event.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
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
        if releaseLeft {
            if let event = CGEvent(mouseEventSource: eventSource, mouseType: .leftMouseUp, mouseCursorPosition: loc, mouseButton: .left) {
                event.post(tap: .cghidEventTap)
            }
        }
        if releaseRight {
            if let event = CGEvent(mouseEventSource: eventSource, mouseType: .rightMouseUp, mouseCursorPosition: loc, mouseButton: .right) {
                event.post(tap: .cghidEventTap)
            }
        }
        if releaseMiddle {
            if let event = CGEvent(mouseEventSource: eventSource, mouseType: .otherMouseUp, mouseCursorPosition: loc, mouseButton: .center) {
                event.post(tap: .cghidEventTap)
            }
        }
    }

    private func currentCursorLocation() -> CGPoint {
        CGEvent(source: nil)?.location ?? .zero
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
