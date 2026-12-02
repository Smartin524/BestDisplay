import SwiftUI

struct MenuBarView: View {
    @EnvironmentObject var manager: DisplayManager
    @Environment(\.openWindow) private var openWindow

    var body: some View {
        VStack(spacing: 9) {
            // The popover itself is the glass surface: sections are separated by dividers, not nested cards.
            ForEach(Array(manager.displays.enumerated()), id: \.element.id) { i, info in
                if i > 0 { Divider() }
                DisplaySection(info: info)
            }

            if let msg = manager.message {
                Label(msg, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            GlassEffectContainer(spacing: 6) {
                HStack(spacing: 6) {
                    Button { manager.reload() } label: {
                        Label("刷新", systemImage: "arrow.clockwise")
                    }
                    .help("刷新")
                    Button {
                        NSApp.activate(ignoringOtherApps: true)
                        openWindow(id: "main")
                    } label: {
                        Label("设置", systemImage: "gearshape")
                    }
                    .help("设置")
                    Spacer()
                    Button { NSApp.terminate(nil) } label: {
                        Label("退出", systemImage: "power")
                    }
                    .keyboardShortcut("q")
                    .help("退出")
                }
                .buttonStyle(.glass)
                .labelStyle(.iconOnly)
                .controlSize(.small)
            }
        }
        .padding(12)
        .frame(width: 332)
    }
}

struct DisplaySection: View {
    let info: DisplayInfo

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                DisplayIcon(info: info, size: 32)
                VStack(alignment: .leading, spacing: 1) {
                    Text(info.name)
                        .font(.callout.weight(.semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(info.name)
                    Text(info.subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.9)
                        .help(info.subtitle)
                }
                Spacer(minLength: 2)
                MainDisplayControl(info: info)
                    .controlSize(.small)
                    .fixedSize()
            }
            HiDPIModePicker(info: info)
            if info.isBuiltin || info.hiDPIActive { ResolutionSlider(info: info) }
            RefreshRatePicker(info: info)
            RemoteModePicker(info: info)
            BrightnessSlider(info: info)
        }
    }
}
