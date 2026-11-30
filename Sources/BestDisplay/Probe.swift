import AppKit
import CoreGraphics
import Foundation

/// `BestDisplay --probe`: creates a virtual display, prints the modes macOS exposes, then exits.
/// Does not mirror anything, so it never touches the real screen.
enum Probe {
    static func run() {
        let sizes: [(Int, Int)] = ProcessInfo.processInfo.environment["BD_PRESETS"] != nil
            ? HiDPIPresets.sizes(nativeWidth: 2560, nativeHeight: 1440)
            : [(1280, 720), (1704, 960), (1920, 1080)]
        if ProcessInfo.processInfo.environment["BD_APP"] != nil { _ = NSApplication.shared }
        if ProcessInfo.processInfo.environment["BD_MGR"] != nil { _ = DisplayManager.shared }
        print("sizes:", sizes)
        guard let v = VirtualFactory.make(name: ProcessInfo.processInfo.environment["BD_NAME"] ?? "Best Display Probe", uiSizes: sizes, refreshRates: [60, 120], serial: UInt32(ProcessInfo.processInfo.environment["BD_SERIAL"] ?? "1")!) else {
            print("FAILED to create virtual display"); return
        }
        if ProcessInfo.processInfo.environment["BD_EARLY"] != nil {
            RunLoop.main.run(until: Date().addingTimeInterval(0.7))
            print("early query:", DisplayManager.modes(of: v.displayID).count)
        }
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        let id = v.displayID
        print("virtual display id:", id, "total modes:", DisplayManager.modes(of: id).count)
        for m in DisplayManager.modes(of: id) {
            if m.isHiDPI && m.cg.isUsableForDesktopGUI() { print(String(format: "  looks-like %dx%d  pixels %dx%d  %.0fHz  hidpi=%@ usable=%@",
                         m.width, m.height, m.pixelWidth, m.pixelHeight, m.refresh,
                         m.isHiDPI ? "yes" : "no", m.cg.isUsableForDesktopGUI() ? "yes" : "no")) }
        }
        if let c = CGDisplayCopyDisplayMode(id) { print("current:", c.width, "x", c.height, "pixels", c.pixelWidth, "x", c.pixelHeight) }
    }
}
