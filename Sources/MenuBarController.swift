import AppKit
import ServiceManagement

/// Owns the status bar item, the menu, and routes hotkey actions to the controllers.
final class MenuBarController: NSObject, NSMenuDelegate {

    private let statusItem: NSStatusItem
    private let menu = NSMenu()
    private let hud = HUDWindow()
    private let hotkeys = HotkeyManager()

    private var configuration: Configuration
    private let brightnessSlider = NSSlider()
    private let volumeSlider = NSSlider()
    private var hotkeyItem: NSMenuItem?
    private var launchAtLoginItem: NSMenuItem?
    private var muteItem: NSMenuItem?
    private var proxyItem: NSMenuItem?
    private var proxyEndpointItem: NSMenuItem?
    private var outputDeviceItem: NSMenuItem?
    private var systemVolumeLabel: NSMenuItem?
    private var registrationWarning: [HotkeyAction] = []

    // Lazy so that hotkey registration completes before the (slower) DDC handshake.
    private lazy var ddc = DDCController.shared
    private lazy var audio = AudioController.shared
    private lazy var proxy = ProxyController.shared

    override init() {
        configuration = Configuration.load()
        // Materialise the config file on first launch so it is easy to find and edit.
        if !FileManager.default.fileExists(atPath: Configuration.fileURL.path) {
            configuration.save()
        }
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        super.init()

        // Register hotkeys first: on a freshly installed bundle macOS may spend a
        // second or two verifying the signature, and DDC enumeration is not needed
        // before the hotkeys become live.
        installHotkeys()
        configureStatusItem()
        buildMenu()
        if #available(macOS 13.0, *) {
            debugLog("SMAppService status=\(SMAppService.mainApp.status.rawValue)")
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenConfigurationChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil)
        // Sleep/wake breaks the DDC link without a screen-parameter change in some
        // cases, so listen for those as well; both handlers rebuild the connection.
        for name in [NSWorkspace.screensDidWakeNotification, NSWorkspace.didWakeNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(
                self,
                selector: #selector(systemDidWake),
                name: name,
                object: nil)
        }
    }

    // MARK: - Status item

    private func configureStatusItem() {
        if let button = statusItem.button {
            button.image = Self.menuBarIcon()
            button.toolTip = "Lumen — 亮度与音量"
        }
        statusItem.menu = menu
    }

    /// The menu bar glyph, loaded from the bundle so it matches the app icon.
    /// It is a template image: macOS tints it for the light or dark menu bar, so
    /// it stays legible in both. Falls back to a system symbol if the resource is
    /// missing, which keeps a broken bundle usable rather than iconless.
    private static func menuBarIcon() -> NSImage? {
        // 18 pt matches the visual weight of neighbouring menu bar extras; the
        // 128 px master is downsampled by AppKit with high-quality interpolation.
        let pointSize = NSSize(width: 18, height: 18)
        if let url = Bundle.main.url(forResource: "menubar", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            image.size = pointSize
            image.isTemplate = true
            return image
        }
        let fallback = NSImage(systemSymbolName: "sun.max.fill", accessibilityDescription: "Lumen")
        return fallback?.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .regular))
    }

    // MARK: - Menu construction

    private func buildMenu() {
        menu.delegate = self
        menu.autoenablesItems = false
        rebuildMenuItems()
    }

    private func rebuildMenuItems() {
        menu.removeAllItems()

        let header = NSMenuItem(title: headerTitle(), action: nil, keyEquivalent: "")
        header.isEnabled = false
        menu.addItem(header)

        if !ddc.isAvailable {
            let warning = NSMenuItem(title: "未检测到可 DDC 控制的显示器", action: nil, keyEquivalent: "")
            warning.isEnabled = false
            menu.addItem(warning)
        }

        menu.addItem(.separator())

        // Brightness
        let brightnessLabel = NSMenuItem(title: "亮度", action: nil, keyEquivalent: "")
        brightnessLabel.isEnabled = false
        menu.addItem(brightnessLabel)

        let brightnessContainer = NSMenuItem()
        brightnessSlider.minValue = 0
        brightnessSlider.maxValue = 1
        brightnessSlider.doubleValue = ddc.brightness
        brightnessSlider.isContinuous = true
        brightnessSlider.target = self
        brightnessSlider.action = #selector(brightnessSliderChanged(_:))
        brightnessSlider.isEnabled = ddc.isAvailable
        brightnessSlider.frame = NSRect(x: 0, y: 0, width: 200, height: 24)
        let brightnessWrapper = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        brightnessSlider.frame = NSRect(x: 10, y: 2, width: 200, height: 24)
        brightnessWrapper.addSubview(brightnessSlider)
        brightnessContainer.view = brightnessWrapper
        menu.addItem(brightnessContainer)

        menu.addItem(.separator())

        // Output device
        let deviceItem = NSMenuItem(title: "输出设备", action: nil, keyEquivalent: "")
        deviceItem.submenu = buildOutputDeviceMenu()
        self.outputDeviceItem = deviceItem
        menu.addItem(deviceItem)

        // Volume — one slider, aimed at whatever the current output device actually is.
        // A Bluetooth headset takes it through CoreAudio; a display's speakers take it
        // through DDC/CI, because those expose no software volume at all.
        let volumeLabel = NSMenuItem(title: volumeTitle(), action: nil, keyEquivalent: "")
        volumeLabel.isEnabled = false
        systemVolumeLabel = volumeLabel
        menu.addItem(volumeLabel)

        let volumeContainer = NSMenuItem()
        volumeSlider.minValue = 0
        volumeSlider.maxValue = 1
        volumeSlider.doubleValue = currentVolume
        volumeSlider.isContinuous = true
        volumeSlider.target = self
        volumeSlider.action = #selector(volumeSliderChanged(_:))
        volumeSlider.isEnabled = isVolumeControllable
        let volumeWrapper = NSView(frame: NSRect(x: 0, y: 0, width: 220, height: 28))
        volumeSlider.frame = NSRect(x: 10, y: 2, width: 200, height: 24)
        volumeWrapper.addSubview(volumeSlider)
        volumeContainer.view = volumeWrapper
        menu.addItem(volumeContainer)

        let muteItem = NSMenuItem(title: isMuted ? "取消静音" : "静音",
                                  action: #selector(toggleMuteFromMenu),
                                  keyEquivalent: "")
        muteItem.target = self
        muteItem.isEnabled = isMuteControllable
        self.muteItem = muteItem
        menu.addItem(muteItem)

        menu.addItem(.separator())

        // Hotkey summary
        let hotkeySummary = NSMenuItem(title: "快捷键", action: nil, keyEquivalent: "")
        let hotkeySubmenu = NSMenu()
        for action in HotkeyAction.allCases {
            guard let binding = configuration.binding(for: action) else { continue }
            let failed = registrationWarning.contains(action)
            let title = "\(action.title)    \(binding.displayName)\(failed ? "  ⚠︎ 占用" : "")"
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            hotkeySubmenu.addItem(item)
        }
        hotkeySubmenu.addItem(.separator())
        let revealItem = NSMenuItem(title: "打开配置文件…", action: #selector(revealConfig), keyEquivalent: "")
        revealItem.target = self
        hotkeySubmenu.addItem(revealItem)
        let reloadItem = NSMenuItem(title: "重新载入配置", action: #selector(reloadConfig), keyEquivalent: "")
        reloadItem.target = self
        hotkeySubmenu.addItem(reloadItem)
        let resetItem = NSMenuItem(title: "恢复默认快捷键", action: #selector(resetConfig), keyEquivalent: "")
        resetItem.target = self
        hotkeySubmenu.addItem(resetItem)
        hotkeySummary.submenu = hotkeySubmenu
        menu.addItem(hotkeySummary)

        menu.addItem(.separator())

        // System proxy
        let proxyItem = NSMenuItem(title: proxyTitle(),
                                   action: #selector(toggleProxyFromMenu),
                                   keyEquivalent: "")
        proxyItem.target = self
        proxyItem.state = proxy.state.isEnabled ? .on : .off
        self.proxyItem = proxyItem
        menu.addItem(proxyItem)

        let endpoint = proxyEndpointTitle()
        let endpointItem = NSMenuItem(title: endpoint ?? "", action: nil, keyEquivalent: "")
        endpointItem.isEnabled = false
        endpointItem.isHidden = endpoint == nil
        proxyEndpointItem = endpointItem
        menu.addItem(endpointItem)

        menu.addItem(.separator())

        let launchItem = NSMenuItem(title: "开机自动启动", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        launchItem.target = self
        launchItem.state = isLaunchAtLoginEnabled ? .on : .off
        launchAtLoginItem = launchItem
        menu.addItem(launchItem)

        let refreshItem = NSMenuItem(title: "重新同步显示器状态", action: #selector(resync), keyEquivalent: "")
        refreshItem.target = self
        menu.addItem(refreshItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "退出 Lumen", action: #selector(quit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    private func headerTitle() -> String {
        let name = ddc.displayName
        let display = name.isEmpty ? "外接显示器" : name
        if ddc.isAvailable {
            return "\(display) · DDC 已连接"
        }
        return "\(display)"
    }

    private func proxyTitle() -> String {
        proxy.state.isEnabled ? "系统代理 · 已开启" : "系统代理 · 已关闭"
    }

    /// Shows the proxy address and which protocols are active, or just the address
    /// it would use when the proxy is off.
    ///
    /// The network service name is deliberately omitted: the row already acts on the
    /// current service, and the full string was getting truncated in the menu.
    private func proxyEndpointTitle() -> String? {
        let state = proxy.state
        guard state.server != nil else { return nil }
        if state.isEnabled {
            return "\(state.endpoint) · \(state.protocolSummary)"
        }
        return state.endpoint
    }

    // MARK: - Menu actions

    @objc private func brightnessSliderChanged(_ sender: NSSlider) {
        ddc.setBrightness(sender.doubleValue)
        hud.show(kind: .brightness, level: ddc.brightness, duration: 0.5)
    }

    @objc private func volumeSliderChanged(_ sender: NSSlider) {
        setVolume(sender.doubleValue)
        hud.show(kind: .volume, level: currentVolume, duration: 0.5)
    }

    @objc private func toggleMuteFromMenu() {
        audio.toggleMute()
        hud.show(kind: .mute(audio.isMuted), level: audio.isMuted ? 0 : (audio.volume ?? 0), duration: 0.7)
        rebuildMenuItems()
    }

    // MARK: - Unified volume

    /// True when the default output is a display reached over HDMI / DisplayPort.
    /// Those speakers have no CoreAudio volume at all; the level lives behind DDC.
    private var volumeGoesToDisplay: Bool {
        audio.isDefaultOutputDisplayAudio
    }

    /// Whether the current output can be turned up or down at all.
    private var isVolumeControllable: Bool {
        volumeGoesToDisplay ? ddc.isAvailable : audio.supportsVolume
    }

    /// Mute needs a software mute bit, which display speakers do not expose — the
    /// Mi Monitor answers DDC VCP 0x8D with "unsupported".
    private var isMuteControllable: Bool {
        !volumeGoesToDisplay && audio.supportsMute
    }

    private var currentVolume: Double {
        volumeGoesToDisplay ? ddc.monitorVolume : (audio.volume ?? 0)
    }

    private var isMuted: Bool {
        isMuteControllable && audio.isMuted
    }

    /// One row, one meaning: it always addresses whatever is actually making sound.
    /// The suffix only appears when even that is impossible, so the row never turns
    /// into a slider that silently refuses to move.
    private func volumeTitle() -> String {
        let name = volumeGoesToDisplay
            ? (ddc.displayName.isEmpty ? "外接屏" : ddc.displayName)
            : audio.outputDeviceName
        return isVolumeControllable ? "音量 · \(name)" : "音量 · \(name)（无法调节）"
    }

    private func setVolume(_ value: Double) {
        if volumeGoesToDisplay {
            ddc.setMonitorVolume(value)
        } else {
            audio.setVolume(value)
        }
    }

    /// Steps the volume and reports the result. A DDC write can fail without any
    /// visible symptom — the bar would still animate — so a failure gets its own HUD
    /// instead of a level the monitor never received.
    private func stepVolume(by delta: Double) {
        guard isVolumeControllable else {
            // Logged because the alternative is a hotkey that silently does nothing.
            debugLog("volume hotkey: \(audio.outputDeviceName) has no controllable volume")
            hud.showStatus(kind: .volume, detail: "\(audio.outputDeviceName) 音量不可调")
            return
        }
        if volumeGoesToDisplay {
            if ddc.stepMonitorVolume(by: delta) {
                hud.show(kind: .volume, level: ddc.monitorVolume)
            } else {
                hud.showStatus(kind: .unavailable, detail: "无 DDC 响应")
            }
        } else {
            audio.stepVolume(by: delta)
            hud.show(kind: .volume, level: audio.volume ?? 0)
        }
    }

    /// Retitles the mute row in place. The mute state can change from the hotkey, the
    /// menu item, the keyboard's own mute key or System Settings, so the label must be
    /// re-read on every menu open instead of only when this app flips it.
    private func refreshMuteRow() {
        muteItem?.title = isMuted ? "取消静音" : "静音"
        muteItem?.isEnabled = isMuteControllable
    }

    /// Keeps the output-device section in step with reality. macOS reroutes audio on
    /// its own when a Bluetooth headset connects or drops, and rebuilding the whole
    /// menu while it is opening makes the panel flicker, so the rows are updated in
    /// place instead.
    private func refreshAudioRows() {
        guard let outputDeviceItem, let systemVolumeLabel else { return }
        outputDeviceItem.submenu = buildOutputDeviceMenu()
        systemVolumeLabel.title = volumeTitle()
        volumeSlider.isEnabled = isVolumeControllable
        volumeSlider.doubleValue = currentVolume
        refreshMuteRow()
    }

    /// Builds the output-device list fresh every time the menu is rebuilt: Bluetooth
    /// headsets come and go, and a stale list would offer devices that are gone.
    private func buildOutputDeviceMenu() -> NSMenu {
        let submenu = NSMenu()
        let devices = audio.outputDevices
        let currentUID = audio.defaultOutputUID

        guard !devices.isEmpty else {
            let empty = NSMenuItem(title: "未找到输出设备", action: nil, keyEquivalent: "")
            empty.isEnabled = false
            submenu.addItem(empty)
            return submenu
        }

        for device in devices {
            let item = NSMenuItem(title: device.name,
                                  action: #selector(selectOutputDevice(_:)),
                                  keyEquivalent: "")
            item.target = self
            item.representedObject = device.uid
            item.state = device.uid == currentUID ? .on : .off
            item.toolTip = device.name
            submenu.addItem(item)
        }

        return submenu
    }

    @objc private func selectOutputDevice(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String,
              uid != audio.defaultOutputUID else { return }
        guard audio.selectOutputDevice(uid: uid) else {
            hud.showStatus(kind: .unavailable, detail: "切换输出设备失败")
            return
        }
        // The new route is not ready the instant the property is set — a Bluetooth
        // handset in particular takes a moment — so report the device name rather
        // than a level that may still belong to the previous one.
        let name = audio.outputDeviceName
        rebuildMenuItems()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self else { return }
            self.volumeSlider.doubleValue = self.currentVolume
            self.refreshMuteRow()
            if self.isVolumeControllable {
                self.hud.show(kind: .volume, level: self.currentVolume)
            } else {
                self.hud.showStatus(kind: .volume, detail: name)
            }
        }
    }

    @objc private func toggleProxyFromMenu() {
        // The switch itself takes ~200 ms of subprocess work, so keep the menu
        // responsive and update it once the change has actually landed.
        proxy.toggle { [weak self] success, state in
            guard let self else { return }
            if success {
                self.hud.showStatus(kind: .proxy(state.isEnabled), detail: state.endpoint)
            } else {
                NSLog("Lumen: proxy toggle failed")
            }
            self.rebuildMenuItems()
        }
    }

    @objc private func revealConfig() {
        configuration.save()
        NSWorkspace.shared.activateFileViewerSelecting([Configuration.fileURL])
    }

    @objc private func reloadConfig() {
        configuration = Configuration.load()
        installHotkeys()
        rebuildMenuItems()
    }

    @objc private func resetConfig() {
        configuration = .default
        configuration.save()
        installHotkeys()
        ddc.syncFromHardware()
        rebuildMenuItems()
    }

    @objc private func resync() {
        // The menu entry exists so the user can recover from exactly the case this
        // fixes: a display that re-enumerated behind a stale handle. Rebuild, don't
        // just re-read.
        ddc.invalidate(reason: "manual resync")
        rebuildMenuItems()
    }

    @objc private func toggleLaunchAtLogin() {
        setLaunchAtLogin(!isLaunchAtLoginEnabled)
        if let item = launchAtLoginItem {
            item.state = isLaunchAtLoginEnabled ? .on : .off
        }
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    @objc private func screenConfigurationChanged() {
        // Rebuild rather than just re-read: after a link retrain the cached
        // IOAVService keeps accepting writes that the monitor drops, so a resync on
        // the old handle would report stale values and change nothing.
        ddc.invalidate(reason: "screen parameters changed")
    }

    @objc private func systemDidWake() {
        ddc.invalidate(reason: "system woke")
    }

    // MARK: - Menu delegate

    func menuWillOpen(_ menu: NSMenu) {
        ddc.syncFromHardware()
        proxy.refresh()
        brightnessSlider.doubleValue = ddc.brightness
        volumeSlider.doubleValue = currentVolume
        // The output route can change outside this app (Bluetooth connects, the
        // system reroutes after a call), so the device list and the system volume
        // row are refreshed here rather than only when Lumen changes them.
        refreshAudioRows()
        // The mute state and the proxy can both be changed outside this app (keyboard
        // mute key, System Settings), so refresh those rows in place rather than
        // rebuilding the whole menu while it is opening.
        refreshMuteRow()
        refreshProxyRows()
    }

    /// Updates the proxy menu rows to match the current state.
    private func refreshProxyRows() {
        proxyItem?.title = proxyTitle()
        proxyItem?.state = proxy.state.isEnabled ? .on : .off
        if let endpoint = proxyEndpointTitle() {
            proxyEndpointItem?.title = endpoint
            proxyEndpointItem?.isHidden = false
        } else {
            proxyEndpointItem?.isHidden = true
        }
    }

    // MARK: - Hotkeys

    private func installHotkeys() {
        hotkeys.installHandler { [weak self] action in
            self?.handle(action)
        }
        registrationWarning = hotkeys.apply(configuration)
        debugLog("installed failures=\(registrationWarning.map { $0.rawValue })")
        if !registrationWarning.isEmpty {
            NSLog("Lumen: could not register hotkeys for %@",
                  registrationWarning.map { $0.rawValue }.joined(separator: ", "))
        }
    }

    /// Appends to a debug log so hotkey delivery can be verified without a debugger.
    private func debugLog(_ message: @autoclosure () -> String) {
        Log.debug(message())
    }

    private func handle(_ action: HotkeyAction) {
        debugLog("handle \(action.rawValue)")
        switch action {
        case .brightnessUp:
            showBrightness(step: configuration.brightnessStep)
        case .brightnessDown:
            showBrightness(step: -configuration.brightnessStep)
        case .volumeUp, .volumeDown:
            stepVolume(by: action == .volumeUp ? configuration.volumeStep : -configuration.volumeStep)
        case .toggleMute:
            guard isMuteControllable else {
                debugLog("mute hotkey: \(audio.outputDeviceName) has no mute control")
                hud.showStatus(kind: .volume, detail: "\(audio.outputDeviceName) 无法静音")
                break
            }
            audio.toggleMute()
            let muted = audio.isMuted
            hud.show(kind: .mute(muted), level: muted ? 0 : (audio.volume ?? 0))
            // Keep the menu row in step with the hotkey, like the menu item does.
            refreshMuteRow()
        case .openPanel:
            statusItem.button?.performClick(nil)
        }
    }

    /// Steps the brightness and reports the result. A DDC write can fail without any
    /// visible symptom — the bar would still animate — so a failure gets its own HUD
    /// instead of a level the monitor never received.
    private func showBrightness(step: Double) {
        if ddc.stepBrightness(by: step) {
            hud.show(kind: .brightness, level: ddc.brightness)
        } else {
            hud.showStatus(kind: .unavailable, detail: "无 DDC 响应")
        }
    }

    // MARK: - Launch at login

    private var isLaunchAtLoginEnabled: Bool {
        guard #available(macOS 13.0, *) else { return false }
        let status = SMAppService.mainApp.status
        return status == .enabled || status == .requiresApproval
    }

    private func setLaunchAtLogin(_ enabled: Bool) {
        guard #available(macOS 13.0, *) else { return }
        let service = SMAppService.mainApp
        do {
            if enabled {
                if service.status != .enabled { try service.register() }
            } else {
                if service.status == .enabled { try service.unregister() }
            }
        } catch {
            NSLog("Lumen: launch-at-login change failed: %@", error.localizedDescription)
        }
    }
}
