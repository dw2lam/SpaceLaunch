import ApplicationServices
import Foundation

/// AX setters and actions aimed at SpaceLaunch's OWN windows run in-process: AppKit then
/// touches windows and text views on the calling thread and traps (dispatch_assert_queue)
/// when that isn't the main thread. These wrappers hop to the main thread only in that case;
/// calls into other apps go straight through (they are IPC and safe on any thread).
enum AXSafe {
    private static func isOwn(_ el: AXUIElement) -> Bool {
        var pid: pid_t = 0
        return AXUIElementGetPid(el, &pid) == .success && pid == getpid()
    }

    @discardableResult
    static func set(_ el: AXUIElement, _ attr: CFString, _ value: CFTypeRef) -> AXError {
        if Thread.isMainThread || !isOwn(el) { return AXUIElementSetAttributeValue(el, attr, value) }
        return DispatchQueue.main.sync { AXUIElementSetAttributeValue(el, attr, value) }
    }

    @discardableResult
    static func perform(_ el: AXUIElement, _ action: CFString) -> AXError {
        if Thread.isMainThread || !isOwn(el) { return AXUIElementPerformAction(el, action) }
        return DispatchQueue.main.sync { AXUIElementPerformAction(el, action) }
    }
}
