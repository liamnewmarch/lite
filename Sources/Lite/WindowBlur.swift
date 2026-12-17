import AppKit
import Darwin

/// Blurs what's behind a see-through window (`background-blur`, `background-blur-radius`).
///
/// macOS has no public API for this. The window server's private
/// `CGSSetWindowBackgroundBlurRadius` (used by iTerm2, kitty and Alacritty) blurs the
/// desktop behind a window's transparent pixels, with no tint of its own, so the
/// terminal's background colour stays exact. It's looked up at run time with `dlsym`
/// rather than linked, so if a macOS update removes it, Lite still launches and the
/// blur just doesn't happen (logged once). The public alternatives tint and frost:
/// `NSVisualEffectView` adds its own material colour, and Liquid Glass can't sit under
/// the find bar's and palette's glass (glass doesn't layer).
///
/// Corners: when the blur is turned on in a window that's already on screen (after being
/// off, e.g. a config reload or `set-option`), the window server blurs a square region
/// that ignores the window's rounded corners, and drops its thin border. Set before the
/// window first shows, the corners are right. Setting the window's corner radius again
/// with a window-server transaction (`SLSTransactionSetWindowCornerRadius`, arguments read
/// from SkyLight's machine code: transaction, window id, radius as a double) restores them.
/// Checked Dec 2026 by capturing a test window's corners over a checkerboard: re-ordering
/// the window, `invalidateShadow`, toggling `hasShadow` and a frame nudge didn't help.
///
/// Edges: the same transaction also decides the window's edge. AppKit sets up the window's
/// corners itself a moment after the window is shown or `isOpaque` changes, and with a blur
/// on, its setup draws a glassy, lit-from-the-top-left rim inside the border. Our transaction
/// replaces that with a flat edge, but only if it reaches the window server after AppKit's:
/// sent within about 0.05 s it's overwritten, from 0.1 s on it holds (it then survives
/// resizing, focus changes and re-ordering). So it's sent at once (corners right away) and
/// again `settleDelay` later, and again when the window becomes visible (new windows and
/// tabs). A timer, because AppKit's update has no notification; checked with captures.
///
/// Border: even flat, the window kept a hairline all round (a dark line outside, a lighter
/// band inside), part of the shadow AppKit asks for. Setting the window's shadow parameters
/// again with `SLSSetWindowShadowAndRimParameters` (the values it already has, read with the
/// matching getter: blur, density, x/y offset, flags; floats then ints, checked by reading
/// them back) leaves the shadow and drops that rim, so it's done alongside the corners. It
/// survives focus changes, resizing and `invalidateShadow`; toggling `hasShadow` brings
/// AppKit's rim back, which is how turning the blur off restores it. Only with the blur on:
/// on a see-through window without one, the shadow went too.
@MainActor
enum WindowBlur {
    private typealias DefaultConnection = @convention(c) () -> Int32
    private typealias SetBlurRadius = @convention(c) (Int32, Int32, Int32) -> Int32
    private typealias TransactionCreate = @convention(c) (Int32) -> Unmanaged<CFTypeRef>?
    private typealias TransactionSetCornerRadius = @convention(c) (CFTypeRef, UInt32, Double) -> Void
    private typealias TransactionCommit = @convention(c) (CFTypeRef, Int32) -> Int32
    private typealias GetShadow = @convention(c) (Int32, Int32, UnsafeMutablePointer<Float>, UnsafeMutablePointer<Float>,
                                                  UnsafeMutablePointer<Int32>, UnsafeMutablePointer<Int32>,
                                                  UnsafeMutablePointer<UInt32>) -> Int32
    private typealias SetShadow = @convention(c) (Int32, Int32, Float, Float, Int32, Int32, UInt32) -> Int32

    private struct Functions {
        let connection: DefaultConnection
        let setRadius: SetBlurRadius
        /// For the corners; nil if any of the three is missing (the blur still works).
        let corners: (TransactionCreate, TransactionSetCornerRadius, TransactionCommit)?
        /// For the flat border; nil if either is missing.
        let shadow: (GetShadow, SetShadow)?
    }

    /// The functions, or nil when the blur ones aren't there.
    private static let functions: Functions? = {
        let rtldDefault = UnsafeMutableRawPointer(bitPattern: -2) // RTLD_DEFAULT: search every loaded image
        guard let connection = dlsym(rtldDefault, "CGSDefaultConnectionForThread"),
              let setRadius = dlsym(rtldDefault, "CGSSetWindowBackgroundBlurRadius") else {
            print("[blur] unavailable: the window server's blur function wasn't found")
            return nil
        }
        var corners: (TransactionCreate, TransactionSetCornerRadius, TransactionCommit)?
        if let create = dlsym(rtldDefault, "SLSTransactionCreate"),
           let setCorner = dlsym(rtldDefault, "SLSTransactionSetWindowCornerRadius"),
           let commit = dlsym(rtldDefault, "SLSTransactionCommit") {
            corners = (unsafeBitCast(create, to: TransactionCreate.self),
                       unsafeBitCast(setCorner, to: TransactionSetCornerRadius.self),
                       unsafeBitCast(commit, to: TransactionCommit.self))
        } else {
            print("[blur] the corner function wasn't found: the blur may show past the window's corners")
        }
        var shadow: (GetShadow, SetShadow)?
        if let get = dlsym(rtldDefault, "SLSGetWindowShadowAndRimParameters"),
           let set = dlsym(rtldDefault, "SLSSetWindowShadowAndRimParameters") {
            shadow = (unsafeBitCast(get, to: GetShadow.self), unsafeBitCast(set, to: SetShadow.self))
        }
        return Functions(connection: unsafeBitCast(connection, to: DefaultConnection.self),
                         setRadius: unsafeBitCast(setRadius, to: SetBlurRadius.self), corners: corners,
                         shadow: shadow)
    }()

    /// Sets `window`'s blur radius (0 = none), then its corner radius (`cornerRadius`, the
    /// window's own) so the blur keeps to the rounded shape. The window must have a window
    /// number (created; `defer: false` gives it one at once).
    static func apply(radius: Double, cornerRadius: CGFloat, to window: NSWindow) {
        guard window.windowNumber > 0 else { return }
        let id = ObjectIdentifier(window)
        // Skip the lookup (and its log line) for windows that never asked for a blur.
        if radius <= 0, blurred[id] == nil { return }
        guard let f = functions else { return }
        let error = f.setRadius(f.connection(), Int32(window.windowNumber), Int32(radius.rounded()))
        if error != 0 { print("[blur] failed: error \(error)") }
        if radius > 0 {
            blurred[id] = cornerRadius
            commitCorners(of: window)
            settle(window)
        } else {
            blurred[id] = nil
            // AppKit rebuilds the shadow, rim included.
            if window.hasShadow { window.hasShadow = false; window.hasShadow = true }
        }
    }

    /// Call when the window becomes visible: AppKit sets its corners up again then.
    static func windowDidAppear(_ window: NSWindow) {
        if blurred[ObjectIdentifier(window)] != nil { settle(window) }
    }

    /// Call when the window closes (a later window could reuse its identifier).
    static func forget(_ window: NSWindow) { blurred[ObjectIdentifier(window)] = nil }

    /// How long after AppKit's own corner setup ours must arrive to win (see the type's comment).
    private static let settleDelay: TimeInterval = 0.25

    private static func settle(_ window: NSWindow) {
        DispatchQueue.main.asyncAfter(deadline: .now() + settleDelay) { [weak window] in
            MainActor.assumeIsolated {
                if let window { commitCorners(of: window) }
            }
        }
    }

    private static func commitCorners(of window: NSWindow) {
        guard window.windowNumber > 0, let cornerRadius = blurred[ObjectIdentifier(window)],
              let f = functions, let (create, setCorner, commit) = f.corners,
              let t = create(f.connection())?.takeRetainedValue() else { return }
        setCorner(t, UInt32(window.windowNumber), Double(cornerRadius))
        _ = commit(t, 1)
        flattenBorder(of: window)
    }

    /// Re-sets the window's shadow as it is, which drops AppKit's rim (see the type's comment).
    private static func flattenBorder(of window: NSWindow) {
        guard window.hasShadow, let f = functions, let (get, set) = f.shadow else { return }
        let connection = f.connection(), wid = Int32(window.windowNumber)
        var blur: Float = 0, density: Float = 0, x: Int32 = 0, y: Int32 = 0, flags: UInt32 = 0
        guard get(connection, wid, &blur, &density, &x, &y, &flags) == 0 else { return }
        _ = set(connection, wid, blur, density, x, y, flags)
    }

    /// Windows with a blur set (their corner radius), so turning it off resets them.
    private static var blurred: [ObjectIdentifier: CGFloat] = [:]
}
