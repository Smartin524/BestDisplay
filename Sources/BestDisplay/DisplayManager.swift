import AppKit
import CoreGraphics
import CVirtualDisplay

enum VirtualFactory {
    /// Creates a virtual HiDPI display that offers every given "looks like" size.
    static func make(name: String, uiSizes: [(Int, Int)], refreshRates: [Double], serial: UInt32) -> CGVirtualDisplay? {
        guard let maxW = uiSizes.map({ $0.0 }).max(), let maxH = uiSizes.map({ $0.1 }).max() else { return nil }
        let d = CGVirtualDisplayDescriptor()
        d.queue = DispatchQueue.main
        d.name = name
        d.maxPixelsWide = UInt32(maxW * 2)
        d.maxPixelsHigh = UInt32(maxH * 2)
        // ~220 ppi physical size so macOS treats it as a Retina panel.
        d.sizeInMillimeters = CGSize(width: Double(maxW) * 25.4 / 110.0, height: Double(maxH) * 25.4 / 110.0)
        d.vendorID = 0x4244
        d.productID = 0x0001
        d.serialNum = serial
        guard let v = CGVirtualDisplay(descriptor: d) else { return nil }
        let s = CGVirtualDisplaySettings()
        s.hiDPI = 1
        let rates = refreshRates.isEmpty ? [60] : refreshRates
        s.modes = uiSizes.flatMap { size in rates.map { CGVirtualDisplayMode(width: UInt32(size.0), height: UInt32(size.1), refreshRate: $0) } }
        guard v.apply(s) else { return nil }
        return v
    }
}

final class DisplayManager: ObservableObject {
    static let shared = DisplayManager()

    @Published private(set) var displays: [DisplayInfo] = []
    @Published private(set) var profiles: [String: HiDPIProfile] = [:]
    @Published private(set) var brightness: [String: Double] = [:]
    /// Transient warning shown in the menu; clears itself after a few seconds.
    @Published var message: String? {
        didSet {
            guard let m = message else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
                if self?.message == m { self?.message = nil }
            }
        }
    }
    /// Turn HiDPI on by default for displays that have no usable Retina modes of their own.
    @Published var autoHiDPI: Bool = (UserDefaults.standard.object(forKey: "BestDisplay.autoHiDPI") as? Bool) ?? true {
        didSet {
            UserDefaults.standard.set(autoHiDPI, forKey: "BestDisplay.autoHiDPI")
            if autoHiDPI { handledUUIDs.removeAll(); autoCheck(displays) }
        }
    }
    private var handledUUIDs: Set<String> = []
    private let autoAllowed = !CommandLine.arguments.contains { $0.hasPrefix("--selftest") || $0 == "--probe" }

    private var virtuals: [String: CGVirtualDisplay] = [:]   // physical uuid -> virtual display
    private var nameCache: [CGDirectDisplayID: String] = [:]
    private var nativeCache: [String: (Int, Int)] = [:]
    private var rateCache: [String: [Double]] = [:]
    /// Mode lists only change on reconfiguration, so the 2 s poll reads them from here.
    private var modeCache: [CGDirectDisplayID: [DisplayMode]] = [:]
    /// Gamma tables need (re)applying: after a reconfiguration macOS may reset them.
    private var gammaDirty = true
    private var pendingRefresh: DispatchWorkItem?
    private var lastSignature = ""
    private var pollTimer: Timer?

    private let profilesKey = "BestDisplay.profiles"
    private let brightnessKey = "BestDisplay.brightness"

    private init() {
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let p = try? JSONDecoder().decode([String: HiDPIProfile].self, from: data) { profiles = p }
        if let b = UserDefaults.standard.dictionary(forKey: brightnessKey) as? [String: Double] { brightness = b }

        CGDisplayRegisterReconfigurationCallback({ _, flags, _ in
            if flags.contains(.beginConfigurationFlag) { return }
            DispatchQueue.main.async {
                DisplayManager.shared.invalidate()
                DisplayManager.shared.refreshSoon()
            }
        }, nil)
        refresh()
        // Waking (system or display sleep) can drop the mirror or reset the virtual display's mode.
        let ws = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didWakeNotification, NSWorkspace.screensDidWakeNotification] {
            ws.addObserver(forName: name, object: nil, queue: .main) { _ in
                DisplayManager.shared.scheduleReconcile()
            }
        }
        // Safety net: notifications can arrive before a mode change has settled.
        pollTimer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { _ in
            DisplayManager.shared.refresh()
        }
    }

    // MARK: - Enumeration

    /// Trailing debounce: refresh once things have been quiet for a moment.
    func refreshSoon() {
        pendingRefresh?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.refresh() }
        pendingRefresh = w
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: w)
    }

    /// After we change something ourselves, re-read a few times while the change settles.
    func refreshBurst() {
        for t in [0.4, 1.0, 2.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.reload() }
        }
    }

    /// Drop cached mode lists and re-apply gamma on the next refresh.
    func invalidate() {
        modeCache.removeAll()
        gammaDirty = true
    }

    /// Full re-read, ignoring caches (the menu's refresh button).
    func reload() {
        invalidate()
        refresh()
    }

    private func cachedModes(of id: CGDirectDisplayID) -> [DisplayMode] {
        if let m = modeCache[id] { return m }
        let m = Self.modes(of: id)
        if !m.isEmpty { modeCache[id] = m }   // a display that's still coming online reports none yet
        return m
    }

    private var virtualIDs: Set<CGDirectDisplayID> { Set(virtuals.values.map { $0.displayID }) }

    static func modes(of id: CGDirectDisplayID) -> [DisplayMode] {
        let opts = [kCGDisplayShowDuplicateLowResolutionModes: true] as CFDictionary
        let raw = (CGDisplayCopyAllDisplayModes(id, opts) as? [CGDisplayMode]) ?? []
        return raw.map { DisplayMode(cg: $0) }
    }

    func refresh() {
        var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(16, &ids, &n)
        let hidden = virtualIDs
        let screens = NSScreen.screens
        for s in screens {
            if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                nameCache[CGDirectDisplayID(num.uint32Value)] = s.localizedName
            }
        }

        let physicalIDs = ids.prefix(Int(n)).filter { !hidden.contains($0) }
        let onlineUUIDs = Set(physicalIDs.map { Self.uuid(of: $0) })
        dropVirtuals(notIn: onlineUUIDs)

        var result: [DisplayInfo] = []
        for id in physicalIDs {
            let uuid = Self.uuid(of: id)
            let all = cachedModes(of: id)
            if nativeCache[uuid] == nil, let best = Self.nativeMode(in: all) {
                nativeCache[uuid] = (best.pixelWidth, best.pixelHeight)
            }
            let nw = nativeCache[uuid]?.0 ?? 0
            let nativeRates = Set(all.filter { !$0.isHiDPI && $0.pixelWidth == nw && $0.cg.isUsableForDesktopGUI() }
                .map { $0.refresh.rounded() }).sorted()
            if !nativeRates.isEmpty { rateCache[uuid] = nativeRates }
            let native = nativeCache[uuid] ?? (CGDisplayPixelsWide(id), CGDisplayPixelsHigh(id))

            let vid = virtuals[uuid]?.displayID
            let active = vid != nil && CGDisplayMirrorsDisplay(id) == vid
            let controlID = active ? vid! : id
            let controlModes = active ? cachedModes(of: controlID) : all
            let current = CGDisplayCopyDisplayMode(controlID).map { DisplayMode(cg: $0) }
            let preset = active ? (profiles[uuid]?.aspect ?? .panel) : .panel

            result.append(DisplayInfo(
                id: id, uuid: uuid,
                name: nameCache[id] ?? (CGDisplayIsBuiltin(id) != 0 ? "内置显示器" : "显示器 \(id)"),
                isBuiltin: CGDisplayIsBuiltin(id) != 0,
                isMain: CGDisplayIsMain(id) != 0,
                nativeWidth: native.0, nativeHeight: native.1,
                controlID: controlID, hiDPIActive: active, current: current,
                sliderModes: Self.sliderModes(controlModes, current: current,
                                              aspect: preset.ratio ?? Double(native.0) / Double(native.1),
                                              minWidth: active ? 0 : Int(Double(native.0) * 0.4)),
                allModes: controlModes.filter { $0.cg.isUsableForDesktopGUI() }
                    .sorted { ($0.width, $0.height, $0.refresh) < ($1.width, $1.height, $1.refresh) },
                refreshRates: Set(controlModes.filter { $0.width == current?.width && $0.height == current?.height
                                                       && $0.isHiDPI == current?.isHiDPI && $0.cg.isUsableForDesktopGUI() }
                    .map { $0.refresh.rounded() }).sorted(),
                aspect: preset))
        }
        let sig = result.map { d in
            "\(d.id)|\(d.name)|\(d.current?.id ?? -1)|\(d.current?.refresh ?? 0)|\(d.hiDPIActive)|\(d.controlID)|\(d.isMain)|\(d.sliderModes.count)|\(d.aspect.rawValue)"
        }.joined(separator: ";")
        if sig != lastSignature {
            lastSignature = sig
            displays = result
            gammaDirty = true
        }
        if gammaDirty {
            gammaDirty = false
            for d in result { applyBrightness(uuid: d.uuid, id: d.id) }
        }
        autoCheck(result)
    }

    /// Only HiDPI (sharp) modes at the panel's aspect ratio; 1x modes are hidden unless asked for.
    private static func sliderModes(_ modes: [DisplayMode], current: DisplayMode?, aspect: Double, minWidth: Int) -> [DisplayMode] {
        var pool = modes.filter { $0.cg.isUsableForDesktopGUI() }
        pool = pool.filter { $0.isHiDPI && $0.width >= minWidth && abs(Double($0.width) / Double($0.height) - aspect) < 0.02 }
        let rate = current?.refresh ?? 60
        var best: [String: DisplayMode] = [:]
        for m in pool {
            let key = "\(m.width)x\(m.height)"
            if let old = best[key] {
                if abs(m.refresh - rate) < abs(old.refresh - rate) { best[key] = m }
            } else { best[key] = m }
        }
        return best.values.sorted { ($0.width, $0.height) < ($1.width, $1.height) }
    }

    /// The panel's native mode: the one IOKit flags as native, else the largest 1x mode.
    /// (TVs and some HDMI sinks list 1x modes larger than the panel itself.)
    static func nativeMode(in modes: [DisplayMode]) -> DisplayMode? {
        let kDisplayModeNativeFlag: UInt32 = 0x0200_0000
        let flat = modes.filter { !$0.isHiDPI }
        let byArea: (DisplayMode, DisplayMode) -> Bool = { $0.pixelWidth * $0.pixelHeight < $1.pixelWidth * $1.pixelHeight }
        return flat.filter { $0.cg.ioFlags & kDisplayModeNativeFlag != 0 }.max(by: byArea) ?? flat.max(by: byArea)
    }

    /// Serial for the virtual display, identical on every launch so macOS remembers its
    /// arrangement and settings. (`String.hashValue` is randomly seeded per process.)
    static func stableSerial(for uuid: String) -> UInt32 {
        var h: UInt32 = 2166136261                       // FNV-1a
        for b in uuid.utf8 { h = (h ^ UInt32(b)) &* 16777619 }
        return h == 0 ? 1 : h
    }

    static func uuid(of id: CGDirectDisplayID) -> String {
        guard let u = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
              let s = CFUUIDCreateString(nil, u) as String? else { return "display-\(id)" }
        return s
    }

    // MARK: - Default HiDPI

    private func shouldAutoEnable(_ d: DisplayInfo) -> Bool {
        guard autoAllowed, !d.isBuiltin, !d.hiDPIActive, virtuals[d.uuid] == nil else { return false }
        if let p = profiles[d.uuid] {
            if !p.enabled { return false }        // the user turned it off
            return true                           // it was on last time
        }
        guard autoHiDPI else { return false }
        // Panels that already offer large Retina modes of their own don't need it.
        let hasOwnRetina = d.allModes.contains { $0.isHiDPI && $0.width * 10 >= d.nativeWidth * 6 }
        return !hasOwnRetina && d.nativeWidth > 0
    }

    private func autoCheck(_ list: [DisplayInfo]) {
        for d in list where !handledUUIDs.contains(d.uuid) {
            handledUUIDs.insert(d.uuid)
            if shouldAutoEnable(d) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in self?.enableHiDPI(d) }
            }
        }
    }

    // MARK: - Resolution

    func setMode(_ mode: DisplayMode, on display: DisplayInfo) {
        configure { cfg in
            CGConfigureDisplayWithDisplayMode(cfg, display.controlID, mode.cg, nil)
        }
        if display.hiDPIActive, var p = profiles[display.uuid] {
            p.uiWidth = mode.width; p.uiHeight = mode.height; p.refresh = mode.refresh
            profiles[display.uuid] = p; saveProfiles()
        }
        refreshSoon(); refreshBurst()
    }

    func setRefresh(_ hz: Double, on display: DisplayInfo) {
        guard let c = display.current,
              let m = Self.modes(of: display.controlID).first(where: {
                  $0.width == c.width && $0.height == c.height && $0.isHiDPI == c.isHiDPI && $0.refresh.rounded() == hz }) else { return }
        setMode(m, on: display)
    }

    private func configure(_ body: (CGDisplayConfigRef) -> Void) {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { print("begin config failed"); return }
        body(c)
        let r = CGCompleteDisplayConfiguration(c, .forSession)
        if r != .success { print("complete config failed:", r.rawValue); CGCancelDisplayConfiguration(c) }
    }

    // MARK: - HiDPI (virtual display + mirroring)

    func enableHiDPI(_ info: DisplayInfo, ui: (Int, Int)? = nil, aspect: AspectPreset? = nil) {
        let preset = aspect ?? profiles[info.uuid]?.aspect ?? .panel
        let presets = HiDPIPresets.sizes(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight, aspect: preset.ratio)
        let saved = profiles[info.uuid].map { ($0.uiWidth, $0.uiHeight) }
            .flatMap { s in presets.contains(where: { $0 == s }) ? s : nil }
        let target = ui ?? saved
            ?? HiDPIPresets.defaultSize(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight, aspect: preset.ratio)
        teardown(uuid: info.uuid, physical: info.id)

        let sizes = presets
        let rates = rateCache[info.uuid] ?? [60]
        let wantRate = profiles[info.uuid]?.refresh.flatMap { r in rates.contains(r.rounded()) ? r.rounded() : nil }
            ?? rates.filter { $0 <= 120 }.max() ?? rates.max() ?? 60
        let serial = Self.stableSerial(for: info.uuid)
        guard let v = VirtualFactory.make(name: "Best Display – \(info.name)", uiSizes: sizes, refreshRates: rates, serial: serial) else {
            message = "无法创建虚拟显示器。"
            return
        }
        virtuals[info.uuid] = v
        profiles[info.uuid] = HiDPIProfile(displayUUID: info.uuid, displayName: info.name, enabled: true,
                                           uiWidth: target.0, uiHeight: target.1, refresh: wantRate, aspect: preset)
        saveProfiles()

        // The virtual display needs a moment to come online before it can be configured.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self] in
            self?.finishEnable(uuid: info.uuid, physical: info.id, target: target, refresh: wantRate, attempt: 0)
        }
    }

    private func finishEnable(uuid: String, physical: CGDirectDisplayID, target: (Int, Int), refresh: Double, attempt: Int) {
        guard let v = virtuals[uuid] else { print("finishEnable: no virtual"); return }
        let vid = v.displayID
        let modes = Self.modes(of: vid).filter { $0.isHiDPI }
        if ProcessInfo.processInfo.environment["BD_DEBUG"] != nil { print("attempt", attempt, "vid", vid, "online", CGDisplayIsOnline(vid), "allmodes", Self.modes(of: vid).count) }
        let sameSize = modes.filter { $0.width == target.0 && $0.height == target.1 }
        guard let mode = sameSize.min(by: { abs($0.refresh - refresh) < abs($1.refresh - refresh) })
                ?? modes.max(by: { $0.width < $1.width }) else {
            if attempt < 10 {   // the virtual display needs a moment before its modes appear
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
                    self?.finishEnable(uuid: uuid, physical: physical, target: target, refresh: refresh, attempt: attempt + 1)
                }
            } else {
                message = "虚拟显示器没有提供 HiDPI 模式。"
            }
            return
        }
        if ProcessInfo.processInfo.environment["BD_DEBUG"] != nil {
            print("finishEnable vid=\(vid) physical=\(physical) mode=\(mode.label) px=\(mode.pixelWidth)x\(mode.pixelHeight) online=\(CGDisplayIsOnline(vid))")
        }
        // Keep the real panel at its native size and the same refresh rate as the virtual display.
        let nativeSize = nativeCache[uuid]
        let panelMode = Self.modes(of: physical).filter {
            !$0.isHiDPI && $0.pixelWidth == nativeSize?.0 && $0.pixelHeight == nativeSize?.1 && $0.cg.isUsableForDesktopGUI()
        }.min { abs($0.refresh - mode.refresh) < abs($1.refresh - mode.refresh) }
        // Two separate transactions: combining a panel mode change with mirroring is rejected.
        if let p = panelMode, CGDisplayCopyDisplayMode(physical)?.refreshRate.rounded() != p.refresh.rounded() {
            configure { cfg in CGConfigureDisplayWithDisplayMode(cfg, physical, p.cg, nil) }
        }
        configure { cfg in
            CGConfigureDisplayWithDisplayMode(cfg, vid, mode.cg, nil)
            CGConfigureDisplayMirrorOfDisplay(cfg, physical, vid)
        }
        if ProcessInfo.processInfo.environment["BD_DEBUG"] != nil {
            print("mirrors now:", CGDisplayMirrorsDisplay(physical), "vid", vid)
        }
        refreshSoon(); refreshBurst()
    }

    /// Remote mode: reshape the virtual display to the controlling Mac's screen ratio.
    func setAspect(_ preset: AspectPreset, for info: DisplayInfo) {
        let list = HiDPIPresets.sizes(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight, aspect: preset.ratio)
        let curH = info.hiDPIActive ? info.current?.height : nil
        let ui = curH.flatMap { h in list.min { abs($0.1 - h) < abs($1.1 - h) } }
        enableHiDPI(info, ui: ui, aspect: preset)
    }

    func disableHiDPI(_ info: DisplayInfo) {
        teardown(uuid: info.uuid, physical: info.id)
        if var p = profiles[info.uuid] { p.enabled = false; profiles[info.uuid] = p; saveProfiles() }
        refreshSoon(); refreshBurst()
    }

    private func teardown(uuid: String, physical: CGDirectDisplayID) {
        guard virtuals[uuid] != nil else { return }
        configure { cfg in CGConfigureDisplayMirrorOfDisplay(cfg, physical, kCGNullDirectDisplay) }
        virtuals[uuid] = nil   // releasing the object removes the virtual display
        invalidate()           // its display ID may be reused by the next virtual display
    }

    /// A physical display went away (unplugged, switched input): release its virtual display so no
    /// invisible screen is left behind, and forget that we handled it so `autoCheck` sets HiDPI up
    /// again from the saved profile when it comes back.
    private func dropVirtuals(notIn online: Set<String>) {
        for uuid in virtuals.keys where !online.contains(uuid) {
            virtuals[uuid] = nil   // the physical side is gone, so there is no mirror to undo
            invalidate()
        }
        handledUUIDs.formIntersection(online)
    }

    // MARK: - Wake recovery

    /// Displays come back from sleep in stages, so check a few times as they settle.
    func scheduleReconcile() {
        invalidate()
        for t in [1.5, 4.0, 8.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + t) { [weak self] in self?.reconcile() }
        }
    }

    /// Put every display with an enabled HiDPI profile back the way it was saved:
    /// virtual display present, panel mirroring it, and the saved size and refresh rate.
    func reconcile() {
        guard autoAllowed else { return }
        invalidate()
        refresh()
        for d in displays where !d.isBuiltin {
            guard let p = profiles[d.uuid], p.enabled else { continue }
            let target = (p.uiWidth, p.uiHeight)
            let rate = p.refresh ?? d.current?.refresh ?? 60
            if virtuals[d.uuid] == nil {
                // A display that went offline during sleep is set up again by `autoCheck` when it
                // returns; recreating it here as well would race with that.
                continue
            } else if !d.hiDPIActive {
                debug("reconcile \(d.name): mirror lost, re-mirroring")
                finishEnable(uuid: d.uuid, physical: d.id, target: target, refresh: rate, attempt: 0)
            } else if let c = d.current,
                      (c.width, c.height) != target || c.refresh.rounded() != rate.rounded() {
                guard let m = Self.modes(of: d.controlID).filter({ $0.isHiDPI && $0.width == target.0 && $0.height == target.1 })
                    .min(by: { abs($0.refresh - rate) < abs($1.refresh - rate) }) else { continue }
                debug("reconcile \(d.name): mode \(c.label)@\(Int(c.refresh)) -> \(m.label)@\(Int(m.refresh))")
                configure { cfg in CGConfigureDisplayWithDisplayMode(cfg, d.controlID, m.cg, nil) }
                refreshSoon(); refreshBurst()
            }
        }
    }

    private func debug(_ s: String) {
        if ProcessInfo.processInfo.environment["BD_DEBUG"] != nil { print(s) }
    }

    /// HiDPI setups are (re)created by `autoCheck` as displays appear, including ones that were on at last quit.
    func restoreProfiles() { autoCheck(displays) }

    /// Called on quit: leave the user with their real displays, un-mirrored and un-dimmed.
    func shutdown() {
        for d in displays where virtuals[d.uuid] != nil {
            configure { cfg in CGConfigureDisplayMirrorOfDisplay(cfg, d.id, kCGNullDirectDisplay) }
        }
        virtuals.removeAll()
        CGDisplayRestoreColorSyncSettings()
    }

    // MARK: - Software brightness (gamma dimming)

    /// `persist: false` while a slider is being dragged; call `saveBrightness()` when it's released.
    func setBrightness(_ value: Double, for info: DisplayInfo, persist: Bool = true) {
        brightness[info.uuid] = value
        if persist { saveBrightness() }
        if value < 0.999 {
            applyBrightness(uuid: info.uuid, id: info.id)
        } else {
            // At full brightness there is nothing to apply, so the old dimmed gamma table would
            // stay in place: restore the system tables and re-dim the other displays.
            CGDisplayRestoreColorSyncSettings()
            for d in displays where d.uuid != info.uuid { applyBrightness(uuid: d.uuid, id: d.id) }
        }
    }

    private func applyBrightness(uuid: String, id: CGDirectDisplayID) {
        guard let v = brightness[uuid], v < 0.999 else { return }
        let f = CGGammaValue(v)
        CGSetDisplayTransferByFormula(id, 0, f, 1, 0, f, 1, 0, f, 1)
    }

    func saveBrightness() {
        UserDefaults.standard.set(brightness, forKey: brightnessKey)
    }

    func resetBrightness(for info: DisplayInfo) {
        setBrightness(1, for: info)
    }

    private func saveProfiles() {
        if let data = try? JSONEncoder().encode(profiles) { UserDefaults.standard.set(data, forKey: profilesKey) }
    }
}
