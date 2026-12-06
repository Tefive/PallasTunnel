import SwiftUI
import UniformTypeIdentifiers

struct LogLine: Identifiable {
    let id = UUID()
    let text: String
    let bad: Bool
    var color: Color { bad ? Color(red: 1.0, green: 0.42, blue: 0.42)
                           : Color(red: 0.62, green: 0.69, blue: 0.77) }
}

struct ContentView: View {

    // 设备与目标
    @State private var targets: [Target] = []
    @State private var selected: Target?
    @State private var resolvedDelay: Int?
    @State private var resolvedAudience: String?
    @State private var showPicker = false

    // 流程状态
    @State private var needsReboot = false     // ① 做完必须重启才放行 ③（红线）
    @State private var hasPairing = TunnelProbe.shared.hasPairing
    @State private var showImporter = false
    @State private var tunnelUp = false
    @State private var logs: [LogLine] = []

    private let bg     = Color(red: 0.106, green: 0.125, blue: 0.153)
    private let card   = Color(red: 0.141, green: 0.165, blue: 0.200)
    private let border = Color(red: 0.227, green: 0.267, blue: 0.322)
    private let fg     = Color(red: 0.933, green: 0.949, blue: 0.969)
    private let sub    = Color(red: 0.624, green: 0.690, blue: 0.769)
    private let accent = Color(red: 0.298, green: 0.553, blue: 1.000)

    private let profileServer = ProfileServer()

    var body: some View {
        ZStack {
            bg.ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header
                    deviceCard
                    pairingCard
                    tunnelCard
                    targetCard
                    stepsCard
                    logCard
                }
                .padding(18)
            }
        }
        .sheet(isPresented: $showPicker) { pickerSheet }
        .sheet(isPresented: $showImporter) {
            PairingPicker { url in
                showImporter = false
                do {
                    try TunnelProbe.shared.importPairing(from: url)
                    hasPairing = true
                    add("配对文件已导入：\(url.lastPathComponent)", false)
                } catch { add("导入失败：\(error.localizedDescription)", true) }
            } onCancel: { showImporter = false }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pallasPairingImported)) { _ in
            hasPairing = true
            add("配对文件已导入（外部打开）", false)
        }
        .onReceive(NotificationCenter.default.publisher(for: .pallasPairingImportFailed)) { note in
            add("导入失败：\(note.object as? String ?? "未知")", true)
        }
        .onAppear {
            loadCatalog()
            hasPairing = TunnelProbe.shared.scanDocuments()
            tunnelUp = TunnelProbe.shared.tunnelUp()
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)) { _ in
            hasPairing = TunnelProbe.shared.scanDocuments()
            tunnelUp = TunnelProbe.shared.tunnelUp()
        }
    }

    // MARK: - 区块

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("PALLAS").font(.system(size: 12, weight: .bold)).foregroundColor(accent)
                Spacer()
                Text("v\(Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?") (\(Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "?"))")
                    .font(.system(size: 11, design: .monospaced)).foregroundColor(sub)
            }
            Text("延迟更新 · 手机版").font(.system(size: 24, weight: .bold)).foregroundColor(fg)
            Text("本机隧道冒充 USB · 备份恢复与电脑版同一套").font(.system(size: 12)).foregroundColor(sub)
        }.padding(.top, 6)
    }

    private var deviceCard: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(DeviceInfo.displayName).font(.system(size: 16, weight: .semibold)).foregroundColor(fg)
            Text("iOS \(DeviceInfo.osVersion) · \(DeviceInfo.productType)")
                .font(.system(size: 12)).foregroundColor(sub)
            if DeviceInfo.isLegacy {
                Text("旧版分支（<14.5）：需要第③步写通道").font(.system(size: 11)).foregroundColor(.orange)
            }
        }
        .padding(14).frame(maxWidth: .infinity, alignment: .leading)
        .background(card).overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var pairingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("配对文件").font(.system(size: 13, weight: .semibold)).foregroundColor(fg)
                Spacer()
                Text(hasPairing ? "已导入 ✓" : "未导入")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(hasPairing ? .green : .orange)
            }
            Button { showImporter = true } label: {
                Text("导入 .mobiledevicepairing").frame(maxWidth: .infinity)
            }.buttonStyle(PButton(bg: card, fg: fg))
            Text("用「Pallas 配对助手」（安卓）提取，微信/QQ 发过来").font(.system(size: 11)).foregroundColor(sub)
        }
        .padding(14).background(card)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var tunnelCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("隧道（外置 LocalDevVPN）").font(.system(size: 13, weight: .semibold)).foregroundColor(fg)
                Spacer()
                Text(tunnelUp ? "已连接 ✓" : "未连接")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundColor(tunnelUp ? .green : .orange)
            }
            Button {
                tunnelUp = TunnelProbe.shared.tunnelUp()
                add(tunnelUp ? "检测到隧道：LocalDevVPN 已连接，可跑 ①" : "未检测到隧道：先打开 LocalDevVPN 连接，再回来刷新", !tunnelUp)
            } label: {
                Text("刷新隧道检测").frame(maxWidth: .infinity)
            }.buttonStyle(PButton(bg: card, fg: fg))
            HStack(spacing: 8) {
                Button { TunnelProbe.shared.start(log: add) } label: {
                    Text("① 起 muxer").frame(maxWidth: .infinity)
                }.buttonStyle(PButton(bg: card, fg: fg))
                Button { TunnelProbe.shared.probeBackupService(log: add) } label: {
                    Text("② 探测备份服务").frame(maxWidth: .infinity)
                }.buttonStyle(PButton(bg: card, fg: fg))
            }
            Text("美区 App Store 免费装 LocalDevVPN 并连接（开启动即自动连接）；重启后开它一次重连。关隧道去 LocalDevVPN 里操作。")
                .font(.system(size: 11)).foregroundColor(sub)
        }
        .padding(14).background(card)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var targetCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("目标版本").font(.system(size: 13, weight: .semibold)).foregroundColor(fg)
            Button { showPicker = true } label: {
                Text(selected?.label ?? (targets.isEmpty ? "清单加载中…" : "选择目标版本"))
                    .frame(maxWidth: .infinity)
            }.buttonStyle(PButton(bg: card, fg: fg))
            if let d = resolvedDelay {
                Text("已探测：延迟 \(d) 天" + (resolvedAudience != nil ? " · 旧版通道" : ""))
                    .font(.system(size: 11)).foregroundColor(.green)
            }
        }
        .padding(14).background(card)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var stepsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("四步操作").font(.system(size: 13, weight: .semibold)).foregroundColor(fg)

            Button { stepSupervise() } label: {
                Text("① 开启监管（做完必须重启）").frame(maxWidth: .infinity)
            }.buttonStyle(PButton(bg: accent, fg: .white))

            Button { stepProfile() } label: {
                Text("② 安装描述文件（跳 Safari）").frame(maxWidth: .infinity)
            }.buttonStyle(PButton(bg: accent, fg: .white))

            if DeviceInfo.isLegacy {
                Button { stepChannel() } label: {
                    Text("③ 写通道值（仅旧版分支）").frame(maxWidth: .infinity)
                }.buttonStyle(PButton(bg: needsReboot ? card : accent, fg: needsReboot ? sub : .white))
                if needsReboot {
                    Text("⚠️ 刚做完①：先重启手机再点③，同批写入通道会被冲掉（真机红线）")
                        .font(.system(size: 11)).foregroundColor(.orange)
                }
            } else {
                Text("③ 写通道值：本系统不需要（≥14.5 自动查旧版通道），流程为 ①→②→④")
                    .font(.system(size: 11)).foregroundColor(sub)
            }

            Button { stepRevert() } label: {
                Text("④ 抹除监管（升级完成后用）").frame(maxWidth: .infinity)
            }.buttonStyle(PButton(bg: card, fg: fg))
        }
        .padding(14).background(card)
        .overlay(RoundedRectangle(cornerRadius: 12).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 12))
    }

    private var logCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            if logs.isEmpty {
                Text("（暂无）").font(.system(size: 11, design: .monospaced)).foregroundColor(Color(white: 0.4))
            }
            ForEach(logs) { l in
                Text(l.text).font(.system(size: 11, design: .monospaced)).foregroundColor(l.color)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(10).frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
        .background(Color(white: 0.085))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(border, lineWidth: 1))
        .clipShape(RoundedRectangle(cornerRadius: 10))
    }

    private var pickerSheet: some View {
        ZStack {
            bg.ignoresSafeArea()
            VStack(alignment: .leading, spacing: 10) {
                Text("选择目标版本").font(.system(size: 18, weight: .bold)).foregroundColor(fg).padding(.top, 20)
                ScrollView {
                    VStack(spacing: 8) {
                        ForEach(targets) { t in
                            Button {
                                selected = t; showPicker = false; resolve(t)
                            } label: {
                                Text(t.label).frame(maxWidth: .infinity, alignment: .leading)
                            }.buttonStyle(PButton(bg: card, fg: fg))
                        }
                    }
                }
            }.padding(18)
        }
    }

    // MARK: - 动作

    private func loadCatalog() {
        Catalog.fetch { result in
            switch result {
            case .success(let list):
                targets = list
                add("清单已加载：\(list.count) 个目标", false)
            case .failure(let err):
                add("清单加载失败：\(err.localizedDescription)", true)
            }
        }
    }

    private func resolve(_ t: Target) {
        add("探测 \(t.version)（延迟天数从小到大试）…", false)
        GDMF.resolve(target: t, pool: targets) { delay, audience, msg in
            resolvedDelay = delay; resolvedAudience = audience
            add(msg, delay == nil)
        }
    }

    private func stepSupervise() {
        RestoreEngine.run(RestoreEngine.superviseFiles(), label: "监管配置", log: add)
        needsReboot = true
        add("① 完成写入后请重启手机，重启回连后再做 ②③", false)
    }

    private func stepProfile() {
        guard let t = selected, let d = resolvedDelay else {
            add("先选目标版本并等探测完成", true); return
        }
        let data = ProfileMaker.make(version: t.version, delay: d)
        add("描述文件已生成（\(data.count) 字节），跳 Safari 下载…", false)
        profileServer.serveAndOpen(profile: data) { url in
            if url != nil {
                add("Safari 已打开：下载后到 设置→已下载描述文件 安装，装完回 App", false)
            } else {
                add("跳转 Safari 失败", true)
            }
        }
    }

    private func stepChannel() {
        if needsReboot {
            add("红线拦截：① 之后必须先重启，通道值同批写入会被受管初始化冲掉", true)
            return
        }
        guard let aud = resolvedAudience else {
            add("该目标不需要旧版通道（探测未返回 audience）", true); return
        }
        RestoreEngine.run(RestoreEngine.channelFiles(audience: aud), label: "通道配置", log: add)
    }

    private func stepRevert() {
        RestoreEngine.run(RestoreEngine.revertFiles(), label: "清除配置", log: add)
        needsReboot = false
        // 流程收尾：外置隧道由客户在 LocalDevVPN 里断开
        add("全部完成。去 LocalDevVPN 断开隧道即可；本软件可随时删除，无残留", false)
    }

    private func add(_ text: String, _ bad: Bool) {
        DispatchQueue.main.async {
            logs.append(LogLine(text: text, bad: bad))
            if logs.count > 300 { logs.removeFirst(logs.count - 300) }
        }
    }
}

struct PButton: ButtonStyle {
    let bg: Color
    let fg: Color
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 15, weight: .semibold))
            .foregroundColor(fg)
            .padding(.vertical, 13).padding(.horizontal, 12)
            .frame(maxWidth: .infinity)
            .background(bg)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .opacity(configuration.isPressed ? 0.72 : 1.0)
    }
}
