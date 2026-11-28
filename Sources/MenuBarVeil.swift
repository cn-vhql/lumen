import AppKit
import CoreGraphics
import IOKit.pwr_mgt
import Foundation

/// Hides the menu bar while the front app is playing a full-screen video.
///
/// macOS gives an app no way to hide the menu bar of its own accord, and no way
/// to tell WindowServer "hide it, but only for this window". The only switch
/// that exists is the system-wide auto-hide preference — `NSGlobalDomain ·
/// _HIHideMenuBar`, which is what System Settings ▸ Control Center ▸
/// "Automatically hide and show the menu bar" writes. This file borrows it for
/// the duration of a video and puts the user's own value back afterwards.
///
/// (The older `AppleMenuBarVisibleInFullscreen` key that governs the menu bar in
/// full-screen Spaces is still accepted by `defaults`, but on current macOS it
/// no longer moves anything: writing it leaves `NSScreen.visibleFrame`
/// unchanged. `_HIHideMenuBar` does take effect live, on the Space that is
/// already on screen, which is why it is the one used here.)
///
/// Two signals decide when, and both have to agree:
///
///   1. the front app owns a window that covers a whole display (geometry only,
///      so no Accessibility permission is involved);
///   2. that app is actually producing playback, as reported by the power
///      assertions it publishes (`Playing audio` in Chromium, `IINA playback is
///      in progress`, WebKit's `HTMLMediaElement playback`, Chromium's
///      `Video Wake Lock`).
///
/// Nothing else counts. A full-screen document, a game, a maximised window or a
/// windowed video all leave the menu bar alone, and any uncertainty resolves to
/// "visible" — a missed hide is far better than hiding the bar when no video is
/// playing.
final class FullScreenMenuBarController {

    /// The user's switch, mirrored from the config file.
    var isEnabled: Bool = false {
        didSet {
            guard isEnabled != oldValue else { return }
            if isEnabled {
                start()
            } else {
                stop()
            }
        }
    }

    private let veil = MenuBarVeil()
    private var timer: Timer?
    private var isHidden = false

    /// The decision has to survive this long before it is applied. Hiding is
    /// allowed to be quicker than showing, matching how the bar feels when a
    /// video starts versus when it pauses.
    private let hideDelay: TimeInterval = 0.20
    private let showDelay: TimeInterval = 0.35
    /// Never flip the system preference twice inside this window; every write is
    /// re-read by WindowServer and a needless one re-animates the bar.
    private let minimumDwell: TimeInterval = 0.25

    private var candidate: Bool?
    private var candidateSince: Date?
    private var lastChangeAt: Date?
    private let interval: TimeInterval = 0.25

    // MARK: - Lifecycle

    func start() {
        guard timer == nil else { return }
        let timer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            self?.tick()
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        Log.debug("veil: started")
        tick()
    }

    func stop() {
        timer?.invalidate()
        timer = nil
        candidate = nil
        candidateSince = nil
        isHidden = false
        veil.restore()
        Log.debug("veil: stopped")
    }

    // MARK: - Sampling

    private func tick() {
        let proposed = shouldHide()
        let now = Date()

        guard proposed != isHidden else {
            candidate = nil
            candidateSince = nil
            return
        }

        if candidate != proposed {
            candidate = proposed
            candidateSince = now
            return
        }

        let required = proposed ? hideDelay : showDelay
        guard let candidateSince, now.timeIntervalSince(candidateSince) >= required else { return }
        if let lastChangeAt, now.timeIntervalSince(lastChangeAt) < minimumDwell { return }

        isHidden = proposed
        lastChangeAt = now
        self.candidate = nil
        self.candidateSince = nil
        veil.setHidden(proposed)
        Log.debug("veil: \(proposed ? "hide" : "show") menu bar")
    }

    /// The whole decision, evaluated from scratch on every tick.
    private func shouldHide() -> Bool {
        guard isEnabled, let app = NSWorkspace.shared.frontmostApplication else { return false }
        // A background-only process is never what the user is looking at.
        guard app.activationPolicy != .prohibited else { return false }
        // Two different things both count as "full screen" and they look nothing
        // alike in the window list, so either one is enough:
        //   * a native full-screen Space (⌃⌘F), whose window is inset below the
        //     menu bar while the bar is still visible;
        //   * a player that covers the whole display itself (the HTML5 player's
        //     own full-screen button), which leaves the window at 0,0 and simply
        //     draws underneath the bar.
        guard FullScreenSpace.isActive || FullScreenCoveringWindow.isActive(for: app) else {
            return false
        }
        let names = PlaybackAssertions.owned(by: app)
        return names.contains { PlaybackAssertions.looksLikePlayback($0) }
    }
}

// MARK: - Covering window

/// "Does the front app own a window that covers the entire display, menu bar
/// included?"
///
/// This is the second way a video ends up full screen: players that draw their
/// own full-screen surface (the HTML5 player inside a browser, IINA in windowed
/// full screen) keep an ordinary window and simply size it to the display. That
/// window starts at the display's top edge — a *maximised* window starts below
/// the menu bar, so the two are easy to tell apart.
///
/// Geometry needs no permission and no private API, which is why it is preferred
/// whenever it can answer.
enum FullScreenCoveringWindow {

    static func isActive(for app: NSRunningApplication) -> Bool {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        guard let windows = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else {
            return false
        }
        let displays = displayFrames()
        guard !displays.isEmpty else { return false }

        for window in windows {
            guard (window[kCGWindowOwnerPID as String] as? Int32) == app.processIdentifier,
                  (window[kCGWindowLayer as String] as? Int) == 0,
                  let alpha = window[kCGWindowAlpha as String] as? Double, alpha > 0,
                  let raw = window[kCGWindowBounds as String] as? [String: Any],
                  let bounds = rect(from: raw)
            else { continue }
            if displays.contains(where: { covers(bounds, display: $0) }) { return true }
        }
        return false
    }

    /// Display frames in the coordinate space used by `CGWindowListCopyWindowInfo`:
    /// origin at the top-left of the main display, in points.
    private static func displayFrames() -> [CGRect] {
        guard let primary = NSScreen.screens.first else { return [] }
        return NSScreen.screens.map { screen in
            CGRect(
                x: screen.frame.minX,
                y: primary.frame.maxY - screen.frame.maxY,
                width: screen.frame.width,
                height: screen.frame.height
            )
        }
    }

    private static func rect(from dictionary: [String: Any]) -> CGRect? {
        guard let x = dictionary["X"] as? Double,
              let y = dictionary["Y"] as? Double,
              let width = dictionary["Width"] as? Double,
              let height = dictionary["Height"] as? Double
        else { return nil }
        return CGRect(x: x, y: y, width: width, height: height)
    }

    /// The window has to reach the top edge of the display as well as the sides
    /// and bottom. A maximised window stops below the menu bar, so it fails on `minY`
    /// even though every other edge matches.
    private static func covers(_ window: CGRect, display: CGRect) -> Bool {
        let slack: CGFloat = 2
        return abs(window.minX - display.minX) <= slack
            && abs(window.minY - display.minY) <= slack
            && abs(window.width - display.width) <= slack
            && abs(window.height - display.height) <= slack
    }
}

// MARK: - Full-screen space

/// "Is the active Space a native full-screen Space?"
///
/// Window geometry is *not* enough here: while the menu bar is visible, macOS
/// insets a full-screen window below it (2560×1296 inside a 2560×1440 display),
/// which is indistinguishable from a maximised window. The Space itself carries
/// the answer — WindowServer tags a native full-screen Space with type 4, and
/// that is what this reads.
///
/// The API is private (`SkyLight`), so every failure path returns `false`:
/// without it the feature simply does nothing, which is the safe direction.
enum FullScreenSpace {

    private typealias MainConnectionFunction = @convention(c) () -> Int32
    private typealias CopyManagedDisplaySpacesFunction = @convention(c) (Int32) -> CFArray?

    /// Cached because this is sampled four times a second and `dlopen` is not.
    private static let api: (mainConnection: MainConnectionFunction, spaces: CopyManagedDisplaySpacesFunction)? = {
        guard let handle = dlopen(
            "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
            RTLD_NOW | RTLD_LOCAL
        ) else { return nil }
        guard let mainPointer = dlsym(handle, "SLSMainConnectionID"),
              let spacesPointer = dlsym(handle, "CGSCopyManagedDisplaySpaces")
        else { return nil }
        return (
            unsafeBitCast(mainPointer, to: MainConnectionFunction.self),
            unsafeBitCast(spacesPointer, to: CopyManagedDisplaySpacesFunction.self)
        )
    }()

    /// True when the Space on the display under the pointer is a native
    /// full-screen Space, i.e. the one a video would be filling.
    static var isActive: Bool {
        guard let api, let displays = api.spaces(api.mainConnection()) as? [[String: Any]] else {
            return false
        }
        let pointerDisplay = Self.pointerDisplayIndex(count: displays.count)
        for (index, display) in displays.enumerated() {
            if pointerDisplay != nil, index != pointerDisplay { continue }
            guard let current = display["Current Space"] as? [String: Any],
                  let type = current["type"] as? Int
            else { continue }
            if type == fullScreenType { return true }
        }
        return false
    }

    /// `ManagedSpaceType` for a native full-screen Space. Everything else — the
    /// normal desktop (0), a tiled split view (4 uses the same layout manager as
    /// full screen, but without an owning full-screen window it reports 0) — is
    /// treated as "not full screen".
    private static let fullScreenType = 4

    /// `CGSCopyManagedDisplaySpaces` lists displays in the same order as
    /// `NSScreen.screens` is *not* guaranteed, so the pointer is used only to pick
    /// a single display when there are several; with one display it is ignored.
    private static func pointerDisplayIndex(count: Int) -> Int? {
        guard count > 1 else { return nil }
        let point = NSEvent.mouseLocation
        guard let index = NSScreen.screens.firstIndex(where: { $0.frame.contains(point) }) else { return nil }
        return index < count ? index : nil
    }
}

// MARK: - Playback

enum PlaybackAssertions {

    /// Assertion names that mean "this process is playing something". Lower-cased
    /// substring matches, because every player words it differently.
    private static let hints = [
        "playing audio",           // Chromium (Chrome, Brave, Edge)
        "htmlmediaelement",        // WebKit (Safari and every WKWebView player)
        "video wake lock",         // Chromium, held only for video
        "playback is in progress", // IINA / mpv
        "media playback",
        "audio playback",
        "avplayback"
    ]

    static func looksLikePlayback(_ name: String) -> Bool {
        let lowered = name.lowercased()
        return hints.contains { lowered.contains($0) }
    }

    /// Assertion names published by `app` itself or by one of its helpers.
    ///
    /// Ownership is decided from the process's bundle, not from the name, so a
    /// plugin, a WebKit helper or a separate media process all count for the app
    /// the user is actually looking at.
    static func owned(by app: NSRunningApplication) -> [String] {
        var raw: Unmanaged<CFDictionary>?
        guard IOPMCopyAssertionsByProcess(&raw) == kIOReturnSuccess,
              let byProcess = raw?.takeRetainedValue() as? [NSNumber: [[String: Any]]]
        else { return [] }

        var names: [String] = []
        for (pidNumber, assertions) in byProcess {
            let pid = pid_t(truncating: pidNumber)
            guard owns(pid: pid, app: app) else { continue }
            for assertion in assertions {
                if let name = assertion[kIOPMAssertionNameKey as String] as? String {
                    names.append(name)
                }
            }
        }
        return names
    }

    private static func owns(pid: pid_t, app: NSRunningApplication) -> Bool {
        if pid == app.processIdentifier { return true }
        guard let owner = NSRunningApplication(processIdentifier: pid) else { return false }

        let appBundle = app.bundleIdentifier ?? ""
        let ownerBundle = owner.bundleIdentifier ?? ""
        if !appBundle.isEmpty, ownerBundle == appBundle || ownerBundle.hasPrefix(appBundle + ".") {
            return true
        }
        // Helpers that live inside the app bundle (Electron, mpv, custom players).
        if let appPath = app.bundleURL?.path, let ownerPath = owner.bundleURL?.path,
           ownerPath.hasPrefix(appPath + "/") {
            return true
        }
        // Safari plays through WebKit processes that live in /System, not in the
        // app bundle, so the bundle prefix test above cannot see them.
        let webkitHosts = ["com.apple.Safari", "com.apple.SafariTechnologyPreview"]
        if webkitHosts.contains(appBundle), ownerBundle.hasPrefix("com.apple.WebKit") {
            return true
        }
        return false
    }
}

// MARK: - The system preference

/// Owns the single system preference this feature touches, and the user's own
/// value for it.
///
/// The original value is only ever a restore point: the preference is written
/// while a video plays and put back afterwards. If Lumen exits or crashes in the
/// middle, the next launch restores it from `UserDefaults` before doing anything
/// else, so a killed process cannot leave the menu bar hidden for good.
final class MenuBarVeil {

    private enum Key {
        /// `true` = "automatically hide and show the menu bar".
        static let name = "_HIHideMenuBar" as CFString
        static let domain = kCFPreferencesAnyApplication
        static let user = kCFPreferencesCurrentUser
        static let host = kCFPreferencesAnyHost
        static let notification = Notification.Name("AppleInterfaceFullScreenMenuBarVisibilityChangedNotification")
        static let baselineExists = "veilBaselineExists"
        static let baselineValue = "veilBaselineValue"
        static let managed = "veilManagedPreference"
    }

    private let defaults: UserDefaults
    private var lastWritten: Bool?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        recoverIfNeeded()
    }

    /// `hidden == true` asks macOS to give the menu bar's strip back to whatever
    /// is on screen; `false` returns the preference to the user's own value.
    func setHidden(_ hidden: Bool) {
        captureBaselineIfNeeded()
        guard Self.readRaw() != hidden || lastWritten != hidden else {
            defaults.set(true, forKey: Key.managed)
            return
        }
        Self.write(autoHide: hidden)
        lastWritten = hidden
        defaults.set(true, forKey: Key.managed)
        Log.debug("veil: auto-hide menu bar=\(hidden)")
    }

    /// Puts the user's own value back, or removes the key when they never set it.
    func restore() {
        guard defaults.bool(forKey: Key.managed) else { return }
        defaults.set(false, forKey: Key.managed)
        lastWritten = nil
        if defaults.bool(forKey: Key.baselineExists) {
            let baseline = defaults.bool(forKey: Key.baselineValue)
            if Self.readRaw() != baseline { Self.write(autoHide: baseline) }
        } else if Self.readRaw() != nil {
            // The key did not exist before Lumen wrote it, so the honest restore is
            // to remove it again rather than to invent a value.
            Self.removeValue()
        }
        Log.debug("veil: auto-hide menu bar restored")
    }

    // MARK: - Baseline

    /// Records the value the user had before Lumen first touched the preference.
    private func captureBaselineIfNeeded() {
        guard !defaults.bool(forKey: Key.managed) else { return }
        if let existing = Self.readRaw() {
            defaults.set(true, forKey: Key.baselineExists)
            defaults.set(existing, forKey: Key.baselineValue)
        } else {
            defaults.set(false, forKey: Key.baselineExists)
            defaults.removeObject(forKey: Key.baselineValue)
        }
    }

    /// A previous run may have been killed while the bar was hidden.
    private func recoverIfNeeded() {
        guard defaults.bool(forKey: Key.managed) else { return }
        restore()
    }

    // MARK: - Preference plumbing

    private static func readRaw() -> Bool? {
        CFPreferencesSynchronize(Key.domain, Key.user, Key.host)
        guard let raw = CFPreferencesCopyValue(Key.name, Key.domain, Key.user, Key.host) else { return nil }
        return raw as? Bool
    }

    private static func write(autoHide: Bool) {
        CFPreferencesSetValue(Key.name, autoHide as CFBoolean, Key.domain, Key.user, Key.host)
        CFPreferencesSynchronize(Key.domain, Key.user, Key.host)
        // WindowServer picks the new value up by itself, but the notification makes
        // it immediate on the Space that is already on screen.
        notify()
    }

    private static func removeValue() {
        CFPreferencesSetValue(Key.name, nil, Key.domain, Key.user, Key.host)
        CFPreferencesSynchronize(Key.domain, Key.user, Key.host)
        notify()
    }

    private static func notify() {
        DistributedNotificationCenter.default().postNotificationName(
            Key.notification,
            object: nil,
            userInfo: nil,
            deliverImmediately: true
        )
    }
}
