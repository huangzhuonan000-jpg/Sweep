import SwiftUI

private extension RadarType {
    var color: Color {
        switch self { case .install: Ink.blueInk; case .media: .purple; case .archive: Ink.amber; case .other: Ink.green }
    }
}
struct RadarPage: View {
    @State private var filter: RadarType?
    private func choose(_ type: RadarType?) {
        filter = type == filter ? nil : type
        model.radarChoice = []
    }
    @EnvironmentObject var model: Desk
    var body: some View {
        let totals = Dictionary(grouping: model.radarRows, by: \.origin).mapValues { $0.reduce(Int64(0)) { $0 + $1.bytes } }
        let total = totals.values.reduce(0, +)
        let visible = model.radarRows.filter { filter == nil || $0.origin == filter.map(Origin.radar) }
        VStack(alignment: .leading, spacing: 15) {
            HStack {
                Heading(title: "大文件雷达", subtitle: model.radar.map { scanAge($0.at) } ?? "选择扫描范围，查看哪些文件最占空间。")
                Button(model.radarDone ? "刷新大文件" : "扫描大文件") { model.scan(.radar) }
                    .buttonStyle(CapsuleButton(primary: !model.radarDone))
                    .disabled(model.loadingSnapshot || model.busy || model.working.contains(.radar))
            }
            Tile(pad: 15) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("文件占比").font(.headline)
                        Spacer()
                        if filter != nil { Button("显示全部") { choose(nil) }.buttonStyle(.borderless) }
                        Text(space(total)).font(.headline.monospacedDigit())
                    }
                    GeometryReader { geo in
                        HStack(spacing: 0) {
                            ForEach(RadarType.allCases, id: \.self) { type in
                                let bytes = totals[.radar(type), default: 0]
                                if bytes > 0 {
                                    Button { choose(type) } label: { Rectangle().fill(type.color.opacity(filter == nil || filter == type ? 1 : 0.3)) }
                                        .buttonStyle(.plain)
                                        .frame(width: geo.size.width * CGFloat(bytes) / CGFloat(max(1, total)))
                                        .accessibilityLabel("\(type.rawValue)，\(space(bytes))").help("筛选" + type.rawValue)
                                }
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                            .background(Ink.quiet.opacity(0.1)).clipShape(Capsule())
                    }.frame(height: 18)
                    HStack(spacing: 18) {
                        ForEach(RadarType.allCases, id: \.self) { type in
                            Button { choose(type) } label: {
                                HStack(spacing: 5) {
                                    Circle().fill(type.color).frame(width: 8, height: 8)
                                    Text(type.rawValue)
                                    Text(space(totals[.radar(type), default: 0])).foregroundStyle(Ink.quiet)
                                }
                            }.buttonStyle(.plain).font(.caption).fontWeight(filter == type ? .bold : .regular)
                        }
                    }
                }
            }
            Tile(pad: 16) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Picker("范围", selection: Binding(get: { model.downloadsOnly }, set: { value in
                            model.downloadsOnly = value; filter = nil; model.resetRadarScope()
                        })) { Text("下载目录").tag(true); Text("个人目录非保护区").tag(false) }
                            .labelsHidden().pickerStyle(.segmented).fixedSize().disabled(model.busy || model.working.contains(.radar) || model.loadingSnapshot)
                        Picker("至少", selection: Binding(get: { model.threshold }, set: { value in
                            model.threshold = value; filter = nil; model.resetRadarScope()
                        })) {
                            ForEach([100,200,500,1000], id: \.self) { n in Text(n == 1000 ? "1 GB" : "\(n) MB").tag(n) }
                        }.fixedSize().disabled(model.busy || model.working.contains(.radar) || model.loadingSnapshot)
                        Spacer()
                        Button("移入所选文件") { model.preview(.radar, SelectionScope(visible, selection: model.radarChoice, guard: model.policy).picked) }
                            .buttonStyle(CapsuleButton()).disabled(model.radarChoice.isEmpty || model.busy)
                    }
                    SelectionBar(rows: visible, selection: $model.radarChoice)
                    if !model.radarLimits.isEmpty { Text("部分目录暂时无法读取，可在系统设置检查访问权限。").font(.caption).foregroundStyle(Ink.amber) }
                    Divider()
                    ScrollView {
                        LazyVStack {
                            if visible.isEmpty && model.radarDone { EmptyLine(icon: "scope", title: "这个范围内没有这么大的文件", detail: "可以调低体积门槛，或切换到个人目录非保护区。") }
                            ForEach(visible) { row in
                                HStack(spacing: 9) {
                                    FileIcon(url: row.url, size: 24)
                                    FileRow(item: row, selection: $model.radarChoice, note: displayPath(row.url.parent) + " · 已 \(daysSince(row.accessed) ?? 0) 天未访问")
                                }; Divider()
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal, 24).padding(.vertical, 18)
    }
}
struct AgentsPage: View {
    @EnvironmentObject var model: Desk
    @State private var scope = 0
    var body: some View {
        let items = model.report.agents
        let visible = items.filter { scope == 0 || (scope == 1 ? !$0.system : $0.system) }
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Heading(title: "开机自启管理", subtitle: "个人项可直接停用，系统级第三方项需要管理员授权。停用后可在这里恢复。")
                Button("打开系统『登录项与扩展』") {
                    if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.LoginItems-Settings.extension")!) {
                        model.notice = "请打开「系统设置 → 通用 → 登录项与扩展」。"
                    }
                }.buttonStyle(CapsuleButton())
            }
            HStack(spacing: 12) {
                Metric(title: "个人可管理", value: "\(items.filter { !$0.system && $0.lock == nil }.count) 项", icon: "person.crop.circle", color: Ink.blueInk)
                Metric(title: "已停用并备份", value: "\(items.filter(\.disabled).count) 项", icon: "pause.circle", color: Ink.amber)
                Metric(title: "可授权管理", value: "\(items.filter { $0.system && $0.lock == nil }.count) 项", icon: "person.badge.key", color: Ink.blueInk)
            }
            Tile(pad: 16) {
                VStack(alignment: .leading, spacing: 9) {
                    Picker("范围", selection: $scope) { Text("全部").tag(0); Text("个人").tag(1); Text("系统").tag(2) }.pickerStyle(.segmented).labelsHidden().fixedSize()
                    Divider()
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            if visible.isEmpty { EmptyLine(icon: "tray", title: "这里还没有自启项", detail: "读到的自启设置会显示在这里。") }
                            ForEach(visible) { item in
                                HStack(spacing: 11) {
                                    Glyph(icon: item.system ? "gearshape" : "paperplane", tone: item.system ? Ink.quiet : Ink.blueInk)
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text(item.owner).font(.headline).lineLimit(1)
                                        Text((item.system ? "系统级" : "个人") + " · " + item.label).font(.caption).foregroundStyle(Ink.quiet).lineLimit(1)
                                    }; Spacer()
                                    if let lock = item.lock { RestrictionChip(reason: lock) }
                                    else {
                                        Chip(text: item.disabled ? "已停用" : "已配置", color: item.disabled ? Ink.amber : Ink.green)
                                        Button(item.actionTitle) { model.panel = .agent(item) }
                                            .buttonStyle(CapsuleButton()).disabled(model.busy)
                                    }
                                }.padding(.vertical, 4).help(displayPath(item.url)); Divider()
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal, 24).padding(.vertical, 18)
    }
}
struct AgentSheet: View {
    let item: AgentItem
    @EnvironmentObject var model: Desk
    var body: some View {
        SheetFrame(title: item.disabled ? "恢复开机自启？" : "停用这个自启项？", subtitle: item.owner) {
            VStack(alignment: .leading, spacing: 13) {
                Label(item.disabled ? "自启文件会放回原处并重新启用。" : "停用这份配置并备份原文件，可随时恢复。同名服务按配置来源区分。", systemImage: "arrow.uturn.backward.circle")
                Text(item.url.path).font(.callout).textSelection(.enabled)
                Text("目标位置").font(.headline)
                if item.system { Text("macOS 将请求管理员授权。").font(.caption).foregroundStyle(Ink.blueInk) }
                Text(item.destination(model.places)?.path ?? "位置无法核实").font(.callout).textSelection(.enabled)
            }
        } footer: {
            Spacer(); Button("取消") { model.panel = nil }.keyboardShortcut(.cancelAction)
            Button("确认" + item.actionTitle) { model.toggle(item) }.buttonStyle(CapsuleButton(primary: true)).disabled(model.readOnly)
        }
    }
}
struct HistoryPage: View {
    @EnvironmentObject var model: Desk
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Heading(title: "清理记录与还原", subtitle: "每次移走了什么、原来放在哪里，都可以在这里查到。")
            Tile {
                HStack(spacing: 15) {
                    Glyph(icon: "arrow.uturn.backward.circle", tone: Ink.green, side: 49)
                    VStack(alignment: .leading, spacing: 5) {
                        Text("从废纸篓放回原处").font(.headline)
                        Text("在废纸篓中右键选「放回原处」，也可以按记录中的原位置拖回。请在清空废纸篓前还原。")
                            .font(.callout).foregroundStyle(Ink.quiet)
                    }
                    Spacer(); Button("打开废纸篓") { openTrash() }.buttonStyle(CapsuleButton())
                }
            }
            Tile {
                VStack(alignment: .leading, spacing: 12) {
                    HStack { Text("本机清理记录").font(.headline); Spacer(); Chip(text: "\(model.records.count) 次操作",color: Ink.blueInk) }
                    Divider()
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 12) {
                            if model.records.isEmpty {
                                EmptyLine(icon: "clock.arrow.circlepath", title: "还没有清理记录", detail: "第一次确认移入废纸篓后，这里会留下清单和原位置。")
                            }
                            ForEach(model.records) { record in
                                DisclosureGroup {
                                    if let pending = record.pending {
                                        Text("上次操作中断，请在原位置和废纸篓中核对这项文件。").foregroundStyle(Ink.amber)
                                        Text(pending.source).font(.caption).textSelection(.enabled)
                                    }
                                    ForEach(record.files, id: \.source) { file in
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(file.source).font(.callout).textSelection(.enabled)
                                            Text("废纸篓内 · " + file.destination).font(.caption).foregroundStyle(Ink.quiet).textSelection(.enabled)
                                            Button("在废纸篓定位") { reveal(URL(fileURLWithPath: file.destination)) }
                                                .buttonStyle(.borderless).disabled(!FileManager.default.fileExists(atPath: file.destination))
                                        }.frame(maxWidth: .infinity, alignment: .leading)
                                    }
                                } label: {
                                    HStack { Text(record.title).font(.headline); Text(historyDate(record.at)).font(.caption).foregroundStyle(Ink.quiet); Spacer(); Text("\(record.files.count) 项 · " + space(record.bytes)) }
                                }; Divider()
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal, 24).padding(.vertical, 18)
    }
}
