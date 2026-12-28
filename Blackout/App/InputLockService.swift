import AppKit
import ApplicationServices

/// Swallows key presses session-wide, except the uncover shortcut, and hides the pointer.
@MainActor final class InputLockService: InputLocking {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?
    private var allowed: Shortcut?

    func requestPermission() -> Bool {
        // Literal value of kAXTrustedCheckOptionPrompt, a global var that Swift 6 rejects as unsafe.
        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
    }

    func lock(allowing shortcut: Shortcut) -> Bool {
        allowed = shortcut
        if let tap {
            if CGEvent.tapIsEnabled(tap: tap) { return true }
            unlock()
            allowed = shortcut
        }
        // Key-up and modifier events pass through so keys held while locking never get stuck.
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            | CGEventMask(1 << NSEvent.EventType.systemDefined.rawValue)
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap,
            eventsOfInterest: mask,
            callback: { _, type, event, context in
                guard let context else { return Unmanaged.passUnretained(event) }
                nonisolated(unsafe) let event = event
                nonisolated(unsafe) let pointer = context
                // The run loop source is attached to the main run loop.
                let swallow = MainActor.assumeIsolated {
                    Unmanaged<InputLockService>.fromOpaque(pointer).takeUnretainedValue()
                        .shouldSwallow(type, event)
                }
                return swallow ? nil : Unmanaged.passUnretained(event)
            },
            userInfo: Unmanaged.passUnretained(self).toOpaque()
        ) else {
            allowed = nil
            return false
        }
        let source = CFMachPortCreateRunLoopSource(nil, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        self.tap = tap
        self.source = source
        Self.allowBackgroundCursorHiding()
        CGDisplayHideCursor(CGMainDisplayID())
        return true
    }

    func unlock() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        source = nil
        allowed = nil
        CGDisplayShowCursor(CGMainDisplayID())
    }

    private func shouldSwallow(_ type: CGEventType, _ event: CGEvent) -> Bool {
        switch type {
        case .tapDisabledByTimeout, .tapDisabledByUserInput:
            if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
            return false
        case .keyDown:
            let keyCode = UInt32(event.getIntegerValueField(.keyboardEventKeycode))
            return allowed?.matches(keyCode: keyCode, flags: event.flags) != true
        default:
            // Subtype 8 is media, volume, and brightness keys; other system events must pass.
            return NSEvent(cgEvent: event)?.subtype.rawValue == 8
        }
    }

    /// CGDisplayHideCursor is ignored for background apps unless this private WindowServer
    /// property is set. If the symbols disappear, only the covers' own cursor hiding remains.
    private static func allowBackgroundCursorHiding() {
        typealias DefaultConnection = @convention(c) () -> Int32
        typealias SetProperty = @convention(c) (Int32, Int32, CFString, CFTypeRef) -> Int32
        let global = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT
        guard let connectionSymbol = dlsym(global, "_CGSDefaultConnection"),
              let propertySymbol = dlsym(global, "CGSSetConnectionProperty") else { return }
        let connection = unsafeBitCast(connectionSymbol, to: DefaultConnection.self)()
        _ = unsafeBitCast(propertySymbol, to: SetProperty.self)(
            connection, connection, "SetsCursorInBackground" as CFString, kCFBooleanTrue)
    }
}
