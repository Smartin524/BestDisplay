import ServiceManagement
import SwiftUI

struct MainWindow: View {
    @EnvironmentObject var manager: DisplayManager
    @State private var selection: String?

    var body: some View {
        NavigationSplitView {
            List(selection: $selection) {
                Section("显示器") {
                    ForEach(manager.displays) { d in
                        HStack(spacing: 10) {
                            Image(systemName: d.isBuiltin ? "laptopcomputer" : "display")
                                .font(.title3)
                                .foregroundStyle(d.hiDPIActive ? Color.accentColor : Color.secondary)
                                .frame(width: 26)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(d.name)
                                Text(d.subtitle).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                        .tag(d.uuid)
                    }
                }
                Section("应用") {
                    Label("关于", systemImage: "info.circle").tag("about")
                }
            }
            .navigationSplitViewColumnWidth(min: 210, ideal: 240)
        } detail: {
            Group {
                if selection == "about" {
                    AboutView()
                } else if let d = manager.displays.first(where: { $0.uuid == selection }) ?? manager.displays.first {
                    // New identity per display so per-view state (slider index, "show all") never carries over.
                    DisplayDetail(info: d).id(d.uuid)
                } else {
                    ContentUnavailableView("未找到显示器", systemImage: "display.trianglebadge.exclamationmark")
                }
            }
            .background {
                LinearGradient(colors: [Color.accentColor.opacity(0.22), Color.purple.opacity(0.10), .clear],
                               startPoint: .topLeading, endPoint: .bottomTrailing)
                    .ignoresSafeArea()
            }
        }
        .onAppear { selection = selection ?? manager.displays.first?.uuid }
    }
}

struct DisplayDetail: View {
    @EnvironmentObject var manager: DisplayManager
    let info: DisplayInfo
    @State private var showAll = false

    private var presets: [(Int, Int)] {
        // Same list `enableHiDPI` will offer, including a saved remote-mode aspect.
        HiDPIPresets.sizes(nativeWidth: info.nativeWidth, nativeHeight: info.nativeHeight,
                           aspect: manager.profiles[info.uuid]?.aspect?.ratio)
    }

    var body: some View {
        ScrollView {
            GlassEffectContainer(spacing: 16) {
                VStack(spacing: 16) {
                    hero
                    hiDPICard
                    refreshCard
                    GlassCard(title: "亮度", symbol: "sun.max") {
                        BrightnessSlider(info: info)
                        Button("重置") { manager.resetBrightness(for: info) }
                            .buttonStyle(.glass)
                    }
                    modesCard
                    infoCard
                }
                .padding(22)
            }
        }
        .scrollContentBackground(.hidden)
    }

    // MARK: Sections

    private var hero: some View {
        HStack(spacing: 16) {
            DisplayIcon(info: info, size: 60)
            VStack(alignment: .leading, spacing: 6) {
                Text(info.name).font(.title2.weight(.semibold))
                HStack(spacing: 6) {
                    if info.hiDPIActive { GlassChip(text: "HiDPI", tint: .accentColor) }
                    if let c = info.current {
                        GlassChip(text: c.label)
                        if c.refresh > 0 { GlassChip(text: "\(Int(c.refresh.rounded())) Hz") }
                    }
                }
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(18)
        .glassEffect(.regular, in: .rect(cornerRadius: 26))
    }

    private var hiDPICard: some View {
        GlassCard(title: "HiDPI 清晰缩放", symbol: "sparkles") {
            HStack {
                Text("开启 HiDPI").font(.callout)
                Spacer()
                HiDPIToggle(info: info).labelsHidden()
            }
            Text("通过虚拟显示器以 2 倍渲染桌面，再缩小到面板上，任何尺寸下文字都保持清晰。")
                .font(.caption).foregroundStyle(.secondary)
            if info.hiDPIActive {
                ResolutionSlider(info: info)
                Divider()
                LabeledContent("渲染尺寸") {
                    if let c = info.current { Text("\(c.pixelWidth) × \(c.pixelHeight)").monospacedDigit() }
                }
                LabeledContent("面板") { Text("\(info.nativeWidth) × \(info.nativeHeight)").monospacedDigit() }
            } else {
                Text("开启后可选的显示尺寸").font(.caption).foregroundStyle(.secondary)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 96), spacing: 8)], alignment: .leading, spacing: 8) {
                    ForEach(presets.indices, id: \.self) { i in
                        GlassChip(text: "\(presets[i].0)×\(presets[i].1)")
                    }
                }
            }
        }
    }

    private var refreshCard: some View {
        GlassCard(title: "刷新率与远控", symbol: "speedometer") {
            RefreshRatePicker(info: info)
            Text("开不开 HiDPI 都可使用。可选刷新率取决于当前分辨率。")
                .font(.caption).foregroundStyle(.secondary)
            Divider()
            RemoteModePicker(info: info)
            Text("需先开启 HiDPI。远控模式会把显示比例调成你远控它的那台 Mac（如 MacBook Air）的形状，远控画面没有黑边；实体显示器上则会出现黑边。")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    private var modesCard: some View {
        GlassCard(title: "分辨率列表", symbol: "rectangle.grid.2x2") {
            Toggle("显示全部模式", isOn: $showAll)
            let list = showAll ? info.allModes : info.sliderModes
            LazyVGrid(columns: [GridItem(.adaptive(minimum: 138), spacing: 8)], spacing: 8) {
                ForEach(list) { m in modeButton(m) }
            }
        }
    }

    @ViewBuilder
    private func modeButton(_ m: DisplayMode) -> some View {
        let selected = m.id == info.current?.id
        let label = HStack(spacing: 5) {
            Text(m.label).monospacedDigit()
            if m.isHiDPI { Image(systemName: "sparkle").font(.caption2) }
            if showAll { Text("\(Int(m.refresh.rounded()))Hz").font(.caption2).opacity(0.7) }
        }
        .frame(maxWidth: .infinity)
        if selected {
            Button { manager.setMode(m, on: info) } label: { label }.buttonStyle(.glassProminent)
        } else {
            Button { manager.setMode(m, on: info) } label: { label }.buttonStyle(.glass)
        }
    }

    private var infoCard: some View {
        GlassCard(title: "信息", symbol: "info.circle") {
            LabeledContent("显示器 ID") { Text("\(info.id)").monospacedDigit() }
            LabeledContent("UUID") { Text(info.uuid).font(.caption.monospaced()).textSelection(.enabled) }
        }
    }
}

struct AboutView: View {
    @EnvironmentObject var manager: DisplayManager
    @State private var launchAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        ScrollView {
            VStack(spacing: 18) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable().frame(width: 112, height: 112)
                    .padding(.top, 24)
                Text("Best Display").font(.largeTitle.weight(.bold))
                Text("为任意显示器带来 HiDPI 清晰缩放").foregroundStyle(.secondary)

                GlassCard {
                    Toggle("对没有 Retina 模式的显示器自动开启 HiDPI", isOn: $manager.autoHiDPI)
                    Divider()
                    Toggle("开机自启", isOn: Binding(
                        get: { launchAtLogin },
                        set: { on in
                            do {
                                if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
                            } catch {
                                manager.message = "开机自启设置失败：\(error.localizedDescription)"
                            }
                            launchAtLogin = SMAppService.mainApp.status == .enabled
                        }))
                }
                .frame(maxWidth: 480)

                Text("原理：创建虚拟显示器并镜像到你的面板。")
                    .font(.caption).foregroundStyle(.tertiary)
            }
            .frame(maxWidth: .infinity)
            .padding(22)
        }
    }
}
