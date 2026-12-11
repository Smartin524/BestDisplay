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
    @Published private(set) var changingHiDPI: Set<String> = []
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
    private var retiringVirtualIDs: Set<CGDirectDisplayID> = []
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

    /// Arrangement remembered per set of connected displays (key: sorted physical UUIDs).
    /// macOS keeps the arrangement on the virtual display, and only for the session, so after a
    /// replug it falls back to its default side-by-side layout unless we put it back ourselves.
    private var savedLayouts: [String: [String: SavedRect]] = [:]
    private var lastOnlineSet: Set<String> = []
    /// Set when the display set changes; the saved arrangement is restored once HiDPI has settled.
    private var layoutPendingSince: Date?
    /// Displays whose automatic HiDPI setup has been scheduled but not started yet.
    private var scheduledEnables: Set<String> = []

    private let profilesKey = "BestDisplay.profiles"
    private let layoutsKey = "BestDisplay.layouts"
    private let brightnessKey = "BestDisplay.brightness"

    private init() {
        if let data = UserDefaults.standard.data(forKey: profilesKey),
           let p = try? JSONDecoder().decode([String: HiDPIProfile].self, from: data) { profiles = p }
        if let b = UserDefaults.standard.dictionary(forKey: brightnessKey) as? [String: Double] { brightness = b }
        if let data = UserDefaults.standard.data(forKey: layoutsKey),
           let l = try? JSONDecoder().decode([String: [String: SavedRect]].self, from: data) { savedLayouts = l }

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
        let onlineIDs = ids.prefix(Int(n))
        retiringVirtualIDs.formIntersection(onlineIDs)
        let hidden = virtualIDs.union(retiringVirtualIDs)
        let screens = NSScreen.screens
        for s in screens {
            if let num = s.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber {
                nameCache[CGDirectDisplayID(num.uint32Value)] = s.localizedName
            }
        }

        let physicalIDs = onlineIDs.filter { !hidden.contains($0) }
        let onlineUUIDs = Set(physicalIDs.map { Self.uuid(of: $0) })
        dropVirtuals(notIn: onlineUUIDs)

        var result: [DisplayInfo] = []
        for id in physicalIDs {
            let uuid = Self.uuid(of: id)
            let all = cachedModes(of: id)
            if CGDisplayIsInMirrorSet(id) == 0, let best = Self.nativeMode(in: all) {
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
                isMain: Self.desktopDisplay(for: id) == CGMainDisplayID(),
                nativeWidth: native.0, nativeHeight: native.1,
                controlID: controlID, current: current,
                sliderModes: Self.sliderModes(controlModes, current: current,
                                              aspect: preset.ratio ?? Double(native.0) / Double(native.1),
                                              minWidth: CGDisplayIsBuiltin(id) != 0 && !active ? Int(Double(native.0) * 0.4) : 0),
                allModes: controlModes.filter { $0.cg.isUsableForDesktopGUI() }
                    .sorted { ($0.width, $0.height, $0.refresh) < ($1.width, $1.height, $1.refresh) },
                refreshRates: Set(controlModes.filter { $0.width == current?.width && $0.height == current?.height
                                                       && $0.isHiDPI == current?.isHiDPI && $0.cg.isUsableForDesktopGUI() }
                    .map { $0.refresh.rounded() }).sorted(),
                aspect: preset))
        }
        // Quartz lists the current main display first. Keep the app's list independent of that order.
        result.sort { ($0.isBuiltin ? 0 : 1, $0.uuid) < ($1.isBuiltin ? 0 : 1, $1.uuid) }
        let sig = result.map { d in
            "\(d.id)|\(d.name)|\(d.subtitle)|\(d.controlID)|\(d.isMain)|\(d.sliderModes.map(\.id))|\(d.aspect.rawValue)"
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
        trackLayout(result)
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
        guard autoAllowed, !d.isBuiltin, !d.usesVirtualHiDPI, virtuals[d.uuid] == nil else { return false }
        if let p = profiles[d.uuid] {
            if !p.enabled { return false }        // the user turned it off
            return true                           // it was on last time
        }
        guard autoHiDPI, !d.hiDPIActive else { return false }
        // Panels that already offer large Retina modes of their own don't need it.
        let hasOwnRetina = d.allModes.contains { $0.isHiDPI && $0.width * 10 >= d.nativeWidth * 6 }
        return !hasOwnRetina && d.nativeWidth > 0
    }

    private func autoCheck(_ list: [DisplayInfo]) {
        for d in list where !handledUUIDs.contains(d.uuid) {
            handledUUIDs.insert(d.uuid)
            if shouldAutoEnable(d) {
                scheduledEnables.insert(d.uuid)
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                    self?.scheduledEnables.remove(d.uuid)
                    guard let self, let current = self.displays.first(where: { $0.uuid == d.uuid }),
                          !self.changingHiDPI.contains(d.uuid), self.shouldAutoEnable(current) else { return }
                    self.enableHiDPI(current)
                }
            }
        }
    }

    // MARK: - Display arrangement

    /// Move the source of a mirror group as a unit. Moving the mirrored panel detaches it.
    private static func desktopDisplay(for id: CGDirectDisplayID) -> CGDirectDisplayID {
        let source = CGDisplayMirrorsDisplay(id)
        return source == kCGNullDirectDisplay ? id : source
    }

    func setMainDisplay(_ display: DisplayInfo) {
        guard changingHiDPI.isEmpty else { return }
        guard CGDisplayIsOnline(display.id) != 0, Self.uuid(of: display.id) == display.uuid else {
            reload()
            message = "显示器已断开。"
            return
        }
        let target = Self.desktopDisplay(for: display.id)
        guard target != CGMainDisplayID() else { return }

        let result = Self.moveDesktopOrigin(to: target)
        reload()
        if result != .success {
            message = "无法设为主显示器（错误 \(result.rawValue)）。"
        } else if CGMainDisplayID() != target {
            message = "macOS 未切换主显示器。"
        }
    }

    private static func moveDesktopOrigin(to target: CGDirectDisplayID) -> CGError {
        var count: UInt32 = 0
        var result = CGGetActiveDisplayList(0, nil, &count)
        guard result == .success else { return result }
        var active = [CGDirectDisplayID](repeating: 0, count: Int(count))
        result = CGGetActiveDisplayList(count, &active, &count)
        guard result == .success else { return result }
        let desktops = active.prefix(Int(count)).filter { desktopDisplay(for: $0) == $0 }
        guard desktops.contains(target) else { return .invalidOperation }

        var configuration: CGDisplayConfigRef?
        result = CGBeginDisplayConfiguration(&configuration)
        guard result == .success, let configuration else { return result == .success ? .failure : result }

        // Translate every desktop by the same offset to preserve their relative arrangement.
        let offset = CGDisplayBounds(target).origin
        for id in desktops {
            let origin = CGDisplayBounds(id).origin
            result = CGConfigureDisplayOrigin(configuration, id, Int32(origin.x - offset.x), Int32(origin.y - offset.y))
            if result != .success {
                CGCancelDisplayConfiguration(configuration)
                return result
            }
        }
        // Virtual displays disappear when the app exits. Keep those layouts in the current session.
        let scope: CGConfigureOption = desktops.allSatisfy { CGDisplayIsInMirrorSet($0) == 0 } ? .permanently : .forSession
        return CGCompleteDisplayConfiguration(configuration, scope)
    }

    // MARK: - Resolution

    func setMode(_ mode: DisplayMode, on display: DisplayInfo) {
        guard changingHiDPI.isEmpty else { return }
        let layout = desktopLayout()
        guard applyMode(mode, to: display.controlID) else {
            message = "无法切换显示模式。"
            return
        }
        restoreDesktopLayout(layout, excludingModesOf: [display.id])
        if display.usesVirtualHiDPI || (!display.isBuiltin && mode.isHiDPI) {
            saveHiDPI(mode, for: display, aspect: display.aspect, mirrored: display.usesVirtualHiDPI)
        } else if !display.isBuiltin, var profile = profiles[display.uuid] {
            profile.enabled = false
            profiles[display.uuid] = profile
            saveProfiles()
        }
        refreshSoon(); refreshBurst()
    }

    func setRefresh(_ hz: Double, on display: DisplayInfo) {
        guard let c = display.current,
              let m = Self.modes(of: display.controlID).first(where: {
                  $0.width == c.width && $0.height == c.height && $0.isHiDPI == c.isHiDPI && $0.refresh.rounded() == hz }) else { return }
        setMode(m, on: display)
    }

    private func applyMode(_ mode: DisplayMode, to id: CGDirectDisplayID) -> Bool {
        if CGDisplayCopyDisplayMode(id)?.ioDisplayModeID == mode.id { return true }
        var configuration: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&configuration) == .success, let configuration else { return false }
        guard CGConfigureDisplayWithDisplayMode(configuration, id, mode.cg, nil) == .success else {
            CGCancelDisplayConfiguration(configuration)
            return false
        }
        return CGCompleteDisplayConfiguration(configuration, .forSession) == .success
    }

    private func configure(_ body: (CGDisplayConfigRef) -> Void) {
        var cfg: CGDisplayConfigRef?
        guard CGBeginDisplayConfiguration(&cfg) == .success, let c = cfg else { print("begin config failed"); return }
        body(c)
        let r = CGCompleteDisplayConfiguration(c, .forSession)
        if r != .success { print("complete config failed:", r.rawValue) }
    }

    // MARK: - HiDPI

    private func saveHiDPI(_ mode: DisplayMode, for display: DisplayInfo, aspect: AspectPreset, mirrored: Bool) {
        let saved = profiles[display.uuid]
        let size = HiDPIProfile.Size(width: mode.width, height: mode.height)
        profiles[display.uuid] = HiDPIProfile(displayUUID: display.uuid, displayName: display.name,
                                             enabled: true, uiWidth: mode.width, uiHeight: mode.height,
                                             refresh: mode.refresh, aspect: aspect,
                                             prefersMirror: mirrored ? saved?.prefersMirror : nil,
                                             nativeSize: mirrored ? saved?.nativeSize : size,
                                             mirrorSize: mirrored && aspect == .panel ? size : saved?.mirrorSize)
        saveProfiles()
    }

    private func closestMode(_ modes: [DisplayMode], size: (Int, Int), refresh: Double) -> DisplayMode? {
        modes.min {
            (abs($0.width - size.0) + abs($0.height - size.1), abs($0.refresh - refresh)) <
            (abs($1.width - size.0) + abs($1.height - size.1), abs($1.refresh - refresh))
        }
    }

    private func nativeHiDPIModes(for display: DisplayInfo) -> [DisplayMode] {
        let aspect = Double(display.nativeWidth) / Double(display.nativeHeight)
        return Self.modes(of: display.id).filter {
            $0.isHiDPI && $0.cg.isUsableForDesktopGUI()
                && abs(Double($0.width) / Double($0.height) - aspect) < 0.02
        }
    }

    private func enableNativeHiDPI(_ info: DisplayInfo, size: (Int, Int), refresh: Double, requireExactSize: Bool) -> Bool {
        guard !info.isBuiltin else { return false }
        let ownsMirror = virtuals[info.uuid] != nil
        guard ownsMirror || CGDisplayIsInMirrorSet(info.id) == 0 else { return false }
        let layout = desktopLayout()
        if ownsMirror {
            guard !nativeHiDPIModes(for: info).isEmpty else { return false }
            teardown(uuid: info.uuid, physical: info.id)
        }
        // Read fresh mode IDs after unmirroring.
        let modes = nativeHiDPIModes(for: info).filter { !requireExactSize || ($0.width, $0.height) == size }
        guard let mode = closestMode(modes, size: size, refresh: refresh),
              applyMode(mode, to: info.id) else { return false }
        saveHiDPI(mode, for: info, aspect: .panel, mirrored: false)
        restoreDesktopLayout(layout, excludingModesOf: [info.id])
        reload()
        refreshBurst()
        return true
    }

    func setHiDPIMode(_ mode: HiDPIMode, for info: DisplayInfo) {
        guard mode != info.hiDPIMode, !changingHiDPI.contains(info.uuid) else { return }
        let saved = profiles[info.uuid]
        switch mode {
        case .off:
            disableHiDPI(info)
        case .mirrored:
            let size = saved?.mirrorSize?.dimensions
                ?? HiDPIPresets.defaultSize(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight)
            enableHiDPI(info, ui: size, aspect: .panel, preferMirror: true)
        case .native:
            let size = saved?.nativeSize?.dimensions ?? (info.nativeWidth, info.nativeHeight)
            let layout = desktopLayout()
            if !enableNativeHiDPI(info, size: size, refresh: info.current?.refresh ?? 60, requireExactSize: false) {
                if info.usesVirtualHiDPI, virtuals[info.uuid] == nil {
                    restoreDesktopLayout(layout, excludingModesOf: [info.id])
                    enableHiDPI(info, ui: info.current.map { ($0.width, $0.height) }, aspect: info.aspect, preferMirror: true)
                }
                message = "macOS 没有提供可用的原生 HiDPI 档位。"
            }
        }
    }

    private struct DesktopState {
        var source: CGDirectDisplayID
        var bounds: CGRect
        var mode: DisplayMode?
    }

    private typealias DesktopLayout = [CGDirectDisplayID: DesktopState]

    private func desktopLayout() -> DesktopLayout {
        Dictionary(uniqueKeysWithValues: displays.filter { CGDisplayIsOnline($0.id) != 0 }.map {
            let source = Self.desktopDisplay(for: $0.id)
            let mode = CGDisplayCopyDisplayMode(source).map { DisplayMode(cg: $0) }
            return ($0.id, DesktopState(source: source, bounds: CGDisplayBounds(source), mode: mode))
        })
    }

    private func restoreDesktopLayout(_ layout: DesktopLayout, excludingModesOf changing: Set<CGDirectDisplayID>) {
        let changedSources = Set(changing.map(Self.desktopDisplay(for:)))
        var desktops: [CGDirectDisplayID: CGRect] = [:]
        for (physical, state) in layout where CGDisplayIsOnline(physical) != 0 {
            let source = Self.desktopDisplay(for: physical)
            desktops[source] = state.bounds
            // WindowServer can select a different mode on an unrelated display when a mirror is attached or removed.
            if !changedSources.contains(source), !changing.contains(physical), source == state.source,
               let previous = state.mode, CGDisplayCopyDisplayMode(source)?.ioDisplayModeID != previous.id,
               let mode = Self.modes(of: source).first(where: { $0.id == previous.id }) {
                _ = applyMode(mode, to: source)
            }
        }
        applyArrangement(desktops)
    }

    /// Move each desktop (mirror-group source) to the given rect's origin. With two desktops the
    /// touching edges are kept even if either one's logical size changed since `desktops` was taken.
    private func applyArrangement(_ desktops: [CGDirectDisplayID: CGRect]) {
        var origins = desktops.mapValues(\.origin)
        if desktops.count == 2, let main = desktops.first(where: { $0.value.origin == .zero }),
           let other = desktops.first(where: { $0.key != main.key }) {
            let mainSize = CGDisplayBounds(main.key).size
            let otherSize = CGDisplayBounds(other.key).size
            origins[other.key] = CGPoint(
                x: Self.adjacentPosition(other.value.minX, length: other.value.width,
                                         mainLength: main.value.width, newLength: otherSize.width, newMainLength: mainSize.width),
                y: Self.adjacentPosition(other.value.minY, length: other.value.height,
                                         mainLength: main.value.height, newLength: otherSize.height, newMainLength: mainSize.height)
            )
        }
        guard origins.contains(where: { CGDisplayBounds($0.key).origin != $0.value }) else { return }
        configure { config in
            for (id, origin) in origins {
                CGConfigureDisplayOrigin(config, id, Int32(origin.x), Int32(origin.y))
            }
        }
    }

    // MARK: - Remembered arrangement

    private func layoutKey(_ uuids: Set<String>) -> String { uuids.sorted().joined(separator: "|") }

    /// Record the arrangement while things are stable; when displays are (re)connected, wait for
    /// HiDPI to be set up again and then put the remembered arrangement back.
    private func trackLayout(_ list: [DisplayInfo]) {
        guard autoAllowed else { return }
        let set = Set(list.map(\.uuid))
        if set != lastOnlineSet {
            lastOnlineSet = set
            layoutPendingSince = set.count > 1 ? Date() : nil
            return
        }
        guard set.count > 1 else { return }
        let settled = changingHiDPI.isEmpty && scheduledEnables.isEmpty
            && list.allSatisfy { virtuals[$0.uuid] == nil || $0.usesVirtualHiDPI }
        let key = layoutKey(set)
        if let since = layoutPendingSince {
            let waited = Date().timeIntervalSince(since)
            guard (settled && waited > 1.5) || waited > 15 else { return }
            layoutPendingSince = nil
            if let saved = savedLayouts[key] {
                restoreSavedLayout(saved, list)
                return   // record on a later pass, once the move has landed
            }
        }
        guard settled else { return }
        recordLayout(key, list)
    }

    private func currentDesktops(_ list: [DisplayInfo]) -> [String: CGRect] {
        Dictionary(list.map { ($0.uuid, CGDisplayBounds(Self.desktopDisplay(for: $0.id))) },
                   uniquingKeysWith: { a, _ in a })
    }

    private func recordLayout(_ key: String, _ list: [DisplayInfo]) {
        let rects = currentDesktops(list).mapValues(SavedRect.init)
        guard savedLayouts[key] != rects else { return }
        savedLayouts[key] = rects
        if let data = try? JSONEncoder().encode(savedLayouts) { UserDefaults.standard.set(data, forKey: layoutsKey) }
    }

    private func restoreSavedLayout(_ saved: [String: SavedRect], _ list: [DisplayInfo]) {
        var desktops: [CGDirectDisplayID: CGRect] = [:]
        for d in list {
            guard let r = saved[d.uuid] else { return }   // a display we have no position for: leave it to macOS
            desktops[Self.desktopDisplay(for: d.id)] = r.rect
        }
        let now = currentDesktops(list)
        guard list.contains(where: { now[$0.uuid]?.origin != saved[$0.uuid]?.rect.origin }) else { return }
        debug("restoring saved arrangement for \(list.map(\.name))")
        applyArrangement(desktops)
        reload()
    }

    /// Preserve which edges touch when either display's logical size changes.
    private static func adjacentPosition(_ origin: CGFloat, length: CGFloat, mainLength: CGFloat,
                                         newLength: CGFloat, newMainLength: CGFloat) -> CGFloat {
        if origin >= mainLength { return origin + newMainLength - mainLength }
        if origin + length <= 0 { return origin + length - newLength }
        return min(max(origin, 1 - newLength), newMainLength - 1)
    }

    func enableHiDPI(_ info: DisplayInfo, ui: (Int, Int)? = nil, aspect: AspectPreset? = nil, preferMirror: Bool? = nil) {
        guard !changingHiDPI.contains(info.uuid), CGDisplayIsOnline(info.id) != 0, Self.uuid(of: info.id) == info.uuid else { return }
        let layout = desktopLayout()
        let preset = aspect ?? profiles[info.uuid]?.aspect ?? .panel
        let presets = HiDPIPresets.sizes(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight, aspect: preset.ratio)
        let defaultSize = HiDPIPresets.defaultSize(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight, aspect: preset.ratio)
        let saved = profiles[info.uuid]
        let requested = ui ?? saved.map { ($0.uiWidth, $0.uiHeight) } ?? defaultSize
        let refresh = saved?.refresh ?? info.current?.refresh ?? 60
        let prefersMirror = preferMirror ?? saved?.prefersMirror
        if preset == .panel, prefersMirror != true,
           enableNativeHiDPI(info, size: requested, refresh: refresh, requireExactSize: saved != nil && aspect == nil) { return }

        let target = presets.min {
            abs($0.0 - requested.0) + abs($0.1 - requested.1) < abs($1.0 - requested.0) + abs($1.1 - requested.1)
        } ?? defaultSize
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
        changingHiDPI.insert(info.uuid)
        profiles[info.uuid] = HiDPIProfile(displayUUID: info.uuid, displayName: info.name, enabled: true,
                                           uiWidth: target.0, uiHeight: target.1, refresh: wantRate, aspect: preset,
                                           prefersMirror: prefersMirror, nativeSize: saved?.nativeSize,
                                           mirrorSize: preset == .panel
                                               ? .init(width: target.0, height: target.1) : saved?.mirrorSize)
        saveProfiles()

        // The virtual display needs a moment to come online before it can be configured.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7) { [weak self, weak v] in
            guard let v else { return }
            self?.finishEnable(uuid: info.uuid, physical: info.id, virtual: v, target: target,
                               refresh: wantRate, layout: layout, attempt: 0)
        }
    }

    private func finishEnable(uuid: String, physical: CGDirectDisplayID, virtual: CGVirtualDisplay,
                              target: (Int, Int), refresh: Double, layout: DesktopLayout, attempt: Int) {
        guard virtuals[uuid] === virtual else { return }
        let vid = virtual.displayID
        let modes = Self.modes(of: vid).filter { $0.isHiDPI }
        if ProcessInfo.processInfo.environment["BD_DEBUG"] != nil { print("attempt", attempt, "vid", vid, "online", CGDisplayIsOnline(vid), "allmodes", Self.modes(of: vid).count) }
        let sameSize = modes.filter { $0.width == target.0 && $0.height == target.1 }
        guard let mode = sameSize.min(by: { abs($0.refresh - refresh) < abs($1.refresh - refresh) })
                ?? modes.max(by: { $0.width < $1.width }) else {
            if attempt < 10 {   // the virtual display needs a moment before its modes appear
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self, weak virtual] in
                    guard let virtual else { return }
                    self?.finishEnable(uuid: uuid, physical: physical, virtual: virtual, target: target, refresh: refresh,
                                       layout: layout, attempt: attempt + 1)
                }
            } else {
                changingHiDPI.remove(uuid)
                teardown(uuid: uuid, physical: physical)
                restoreDesktopLayout(layout, excludingModesOf: [physical])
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
        changingHiDPI.remove(uuid)
        if CGDisplayMirrorsDisplay(physical) != vid {
            teardown(uuid: uuid, physical: physical)
            message = "无法开启镜像 HiDPI。"
        }
        restoreDesktopLayout(layout, excludingModesOf: [physical])
        if ProcessInfo.processInfo.environment["BD_DEBUG"] != nil {
            print("mirrors now:", CGDisplayMirrorsDisplay(physical), "vid", vid)
        }
        refreshSoon(); refreshBurst()
    }

    /// Remote mode: reshape the virtual display to the controlling Mac's screen ratio.
    func setAspect(_ preset: AspectPreset, for info: DisplayInfo) {
        guard info.usesVirtualHiDPI else { return }
        if preset == .panel {
            let size = profiles[info.uuid]?.mirrorSize?.dimensions
            enableHiDPI(info, ui: size, aspect: .panel, preferMirror: true)
            return
        }
        let list = HiDPIPresets.sizes(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight, aspect: preset.ratio)
        let curH = info.hiDPIActive ? info.current?.height : nil
        let ui = curH.flatMap { h in list.min { abs($0.1 - h) < abs($1.1 - h) } }
        enableHiDPI(info, ui: ui, aspect: preset, preferMirror: true)
    }

    func disableHiDPI(_ info: DisplayInfo) {
        guard !changingHiDPI.contains(info.uuid) else { return }
        let layout = desktopLayout()
        teardown(uuid: info.uuid, physical: info.id)

        if info.usesVirtualHiDPI {
            restoreDesktopLayout(layout, excludingModesOf: [info.id])
            changingHiDPI.insert(info.uuid)
            // After unmirroring, macOS can restore the panel's previous native mode asynchronously.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { [weak self] in
                guard let self else { return }
                if self.profiles[info.uuid]?.enabled == false {
                    _ = self.disableNativeHiDPI(info)
                    self.restoreDesktopLayout(layout, excludingModesOf: [info.id])
                    self.reload()
                }
                self.changingHiDPI.remove(info.uuid)
            }
        } else {
            guard disableNativeHiDPI(info) else { return }
            if !info.isBuiltin, profiles[info.uuid] == nil, let current = info.current, current.isHiDPI {
                saveHiDPI(current, for: info, aspect: .panel, mirrored: false)
            }
            restoreDesktopLayout(layout, excludingModesOf: [info.id])
        }
        if var p = profiles[info.uuid] { p.enabled = false; profiles[info.uuid] = p; saveProfiles() }
        refreshSoon(); refreshBurst()
    }

    private func disableNativeHiDPI(_ info: DisplayInfo) -> Bool {
        guard !info.isBuiltin, CGDisplayIsOnline(info.id) != 0, Self.uuid(of: info.id) == info.uuid,
              let current = CGDisplayCopyDisplayMode(info.id).map({ DisplayMode(cg: $0) }), current.isHiDPI
        else { return true }
        let modes = Self.modes(of: info.id).filter { !$0.isHiDPI && $0.cg.isUsableForDesktopGUI() }
        guard CGDisplayIsInMirrorSet(info.id) == 0,
              let mode = closestMode(modes, size: (info.nativeWidth, info.nativeHeight), refresh: current.refresh),
              applyMode(mode, to: info.id) else {
            message = "无法关闭原生 HiDPI。"
            return false
        }
        return true
    }

    private func teardown(uuid: String, physical: CGDirectDisplayID) {
        guard let virtual = virtuals[uuid] else { return }
        // Quartz can list the virtual display briefly after its owner releases it.
        retiringVirtualIDs.insert(virtual.displayID)
        configure { cfg in CGConfigureDisplayMirrorOfDisplay(cfg, physical, kCGNullDirectDisplay) }
        virtuals[uuid] = nil   // releasing the object removes the virtual display
        invalidate()           // its display ID may be reused by the next virtual display
    }

    /// A physical display went away (unplugged, switched input): release its virtual display so no
    /// invisible screen is left behind, and forget that we handled it so `autoCheck` sets HiDPI up
    /// again from the saved profile when it comes back.
    private func dropVirtuals(notIn online: Set<String>) {
        for (uuid, virtual) in virtuals where !online.contains(uuid) {
            changingHiDPI.remove(uuid)
            retiringVirtualIDs.insert(virtual.displayID)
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
            guard let p = profiles[d.uuid], p.enabled, !changingHiDPI.contains(d.uuid) else { continue }
            let target = (p.uiWidth, p.uiHeight)
            let rate = p.refresh ?? d.current?.refresh ?? 60
            if let virtual = virtuals[d.uuid], !d.usesVirtualHiDPI {
                debug("reconcile \(d.name): mirror lost, re-mirroring")
                changingHiDPI.insert(d.uuid)
                finishEnable(uuid: d.uuid, physical: d.id, virtual: virtual, target: target, refresh: rate,
                             layout: desktopLayout(), attempt: 0)
            } else if !d.usesVirtualHiDPI {
                // A display that went offline during sleep is set up again by `autoCheck` when it
                // returns; recreating it here as well would race with that.
                continue
            } else if let c = d.current,
                      (c.width, c.height) != target || c.refresh.rounded() != rate.rounded() {
                guard let m = Self.modes(of: d.controlID).filter({ $0.isHiDPI && $0.width == target.0 && $0.height == target.1 })
                    .min(by: { abs($0.refresh - rate) < abs($1.refresh - rate) }) else { continue }
                debug("reconcile \(d.name): mode \(c.label)@\(Int(c.refresh)) -> \(m.label)@\(Int(m.refresh))")
                setMode(m, on: d)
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
        let layout = desktopLayout()
        let mirrored = Set(displays.filter { virtuals[$0.uuid] != nil }.map(\.id))
        for d in displays where virtuals[d.uuid] != nil {
            configure { cfg in CGConfigureDisplayMirrorOfDisplay(cfg, d.id, kCGNullDirectDisplay) }
        }
        virtuals.removeAll()
        restoreDesktopLayout(layout, excludingModesOf: mirrored)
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

/// A display's desktop rect in global coordinates, stored with the remembered arrangement.
struct SavedRect: Codable, Equatable {
    var x, y, width, height: Double
    init(_ r: CGRect) { x = r.minX; y = r.minY; width = r.width; height = r.height }
    var rect: CGRect { CGRect(x: x, y: y, width: width, height: height) }
}
