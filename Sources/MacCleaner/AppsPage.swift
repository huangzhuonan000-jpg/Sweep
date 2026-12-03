import SwiftUI
import AppKit
import UniformTypeIdentifiers

private enum AppFilter: String, CaseIterable {
    case all = "全部", month = "超过 30 天未用", quarter = "超过 90 天未用", never = "从未打开 / 未记录", big = "占用 > 500 MB"
    func matches(_ a: AppInfo) -> Bool {
        switch self { case .all: true; case .month: (daysSince(a.lastUsed) ?? 0) > 30; case .quarter: (daysSince(a.lastUsed) ?? 0) > 90
        case .never: a.lastUsed == nil; case .big: a.total > 500_000_000 }
    }
}
private enum AppOrder: String, CaseIterable {
    case oldest = "最久未用", size = "总占用从大到小", name = "名称"
}
@MainActor
struct FileIcon: View {
    let url: URL
    var size: CGFloat = 35
    private static let cache = NSCache<NSURL, NSImage>()
    @State private var icon: NSImage?
    private func load() async {
        if let cached = Self.cache.object(forKey: url as NSURL) { icon = cached; return }
        let path = url.path
        let result = await Task.detached(priority: .userInitiated) {
            let image = NSWorkspace.shared.icon(forFile: path)
            var rect = CGRect(x: 0, y: 0, width: 96, height: 96)
            return image.cgImage(forProposedRect: &rect, context: nil, hints: nil)
        }.value
        guard let result, !Task.isCancelled else { return }
        let native = NSImage(cgImage: result, size: NSSize(width: 48, height: 48))
        Self.cache.setObject(native, forKey: url as NSURL)
        icon = native
    }
    var body: some View {
        Group {
            if let icon { Image(nsImage: icon).resizable() }
            else { Image(systemName: url.pathExtension == "app" ? "app.dashed" : "doc").foregroundStyle(Ink.quiet) }
        }.frame(width: size, height: size).task(id: url) { await load() }
    }
}
struct AppsPage: View {
    @EnvironmentObject var model: Desk
    @State private var targeted = false
    @State private var search = ""
    @State private var filter: AppFilter = .all
    @State private var order: AppOrder = .oldest
    private var apps: [AppInfo] {
        model.report.apps.filter { a in
            filter.matches(a) && (search.isEmpty || a.name.localizedCaseInsensitiveContains(search) || a.bundleID.localizedCaseInsensitiveContains(search))
        }.sorted {
            switch order {
            case .oldest:
                if $0.lastUsed != $1.lastUsed { return ($0.lastUsed ?? .distantFuture) < ($1.lastUsed ?? .distantFuture) }
            case .size: if $0.total != $1.total { return $0.total > $1.total }
            case .name: break
            }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Heading(title: "应用卸载与孤儿残留", subtitle: (model.orphanTab ? model.dates.orphans : model.dates.apps).map(scanAge) ?? "点开软件可以查看它的关联文件。")
                Picker("查看内容", selection: $model.orphanTab) {
                    Text("已安装应用").tag(false); Text("孤儿残留扫描").tag(true)
                }.labelsHidden().pickerStyle(.segmented).fixedSize()
                    .onChange(of: model.orphanTab) { _, orphan in if !orphan { model.go(.apps) } }
            }
            if !model.orphanTab {
                HStack(spacing: 12) {
                    Glyph(icon: "square.and.arrow.down", tone: Ink.blueInk)
                    Text("把 .app 拖到这里").font(.headline)
                    Text("查看关联文件并卸载").font(.callout).foregroundStyle(Ink.quiet)
                    Spacer()
                }.padding(12).background(.thinMaterial, in: RoundedRectangle(cornerRadius: 14))
                    .overlay(RoundedRectangle(cornerRadius: 14).strokeBorder(Ink.blueInk.opacity(targeted ? 0.9 : 0.4), style: StrokeStyle(lineWidth: targeted ? 2 : 1, dash: [5, 4])))
                    .onDrop(of: [UTType.fileURL.identifier], isTargeted: $targeted) { providers in
                        guard let provider = providers.first(where: { $0.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) }) else { return false }
                        provider.loadDataRepresentation(forTypeIdentifier: UTType.fileURL.identifier) { data, _ in
                            guard let data, let url = URL(dataRepresentation: data, relativeTo: nil) else { return }
                            Task { @MainActor in model.drop(url) }
                        }
                        return true
                    }
            }
            HStack(spacing: 12) {
                Metric(title: "已安装应用", value: model.dates.apps != nil ? "\(model.report.apps.count) 个" : "—", icon: "square.grid.2x2", color: Ink.blueInk)
                Metric(title: "超过 30 天未用", value: model.dates.apps != nil ? "\(model.report.summary.unusedOver30DaysCount) 个" : "—", icon: "clock", color: Ink.amber)
                Metric(title: "疑似孤儿残留", value: model.dates.orphans != nil ? space(model.report.orphans.reduce(0) { $0 + $1.bytes }) : "—", icon: "shippingbox", color: Ink.green)
            }
            Tile(pad: 16) {
                VStack(alignment: .leading, spacing: 9) {
                    if model.orphanTab {
                        HStack {
                            Text("所属未知或已卸载应用").font(.headline); Spacer()
                            Button(model.dates.orphans == nil ? "扫描孤儿残留" : "刷新孤儿残留") { model.scan(.orphans) }
                                .disabled(model.loadingSnapshot || model.busy || model.working.contains(.orphans))
                            Button("移入所选残留") { model.preview(.orphans, SelectionScope(model.report.orphans, selection: model.orphanChoice, guard: model.policy).picked) }
                                .buttonStyle(CapsuleButton()).disabled(model.orphanChoice.isEmpty || model.busy)
                        }
                        Text(model.orphanLimits.isEmpty ? (model.dates.orphans.map(scanAge) ?? "扫描后可逐项检查归属。") : "部分目录无法读取，归属不明的项目已跳过。").font(.caption).foregroundStyle(Ink.quiet)
                        SelectionBar(rows: model.report.orphans, selection: $model.orphanChoice)
                        Divider()
                        ScrollView {
                            LazyVStack {
                                if model.report.orphans.isEmpty { EmptyLine(icon: "checkmark.circle", title: model.dates.orphans == nil ? "尚未扫描孤儿残留" : "没有找到疑似孤儿残留", detail: "共享目录与无法确定归属的文件已保留。") }
                                ForEach(model.report.orphans) { e in FileRow(item: e, selection: $model.orphanChoice); Divider() }
                            }
                        }
                    } else {
                        HStack(spacing: 8) {
                            ForEach(AppFilter.allCases, id: \.self) { f in
                                Button(f.rawValue) { filter = f }
                                    .buttonStyle(.plain).font(.system(size: 12, weight: filter == f ? .semibold : .regular))
                                    .foregroundStyle(filter == f ? Ink.blueInk : Ink.quiet)
                                    .padding(.horizontal, 9).padding(.vertical, 5).background(filter == f ? Ink.blueInk.opacity(0.09) : .clear, in: Capsule())
                            }
                            Spacer()
                            Picker("排序", selection: $order) { ForEach(AppOrder.allCases, id: \.self) { Text($0.rawValue).tag($0) } }
                                .labelsHidden().fixedSize().help("排序方式")
                        }
                        HStack {
                            Image(systemName: "magnifyingglass").foregroundStyle(Ink.quiet)
                            TextField("搜索软件名称", text: $search).textFieldStyle(.plain)
                            Spacer(); Text("\(apps.count) 个软件").font(.caption).foregroundStyle(Ink.quiet)
                        }.padding(8).background(Ink.canvas, in: RoundedRectangle(cornerRadius: 9))
                        ScrollView {
                            LazyVStack(spacing: 2) {
                                if apps.isEmpty { EmptyLine(icon: "magnifyingglass", title: model.dates.apps != nil ? "没有符合条件的软件" : "正在读取应用", detail: model.dates.apps != nil ? "可以切换筛选条件或修改搜索词。" : "读完后，软件和使用日期会出现在这里。") }
                                ForEach(apps) { a in
                                    Button { model.panel = .app(a) } label: {
                                        HStack(spacing: 12) {
                                            FileIcon(url: a.url)
                                            VStack(alignment: .leading, spacing: 3) {
                                                Text(a.name).font(.headline).lineLimit(1)
                                                Text("版本 \(a.version)").font(.caption).foregroundStyle(Ink.quiet)
                                            }
                                            Spacer()
                                            if let lock = a.lock { RestrictionChip(reason: lock) }
                                            else if let state = model.appActivity[a.url], state.count > 0 {
                                                Chip(text: state.badge, color: Ink.green, symbol: "circle.fill")
                                            }
                                            let days = daysSince(a.lastUsed)
                                            Chip(text: days.map { "已 \($0) 天未用" } ?? "从未打开 / 未记录", color: (days ?? 0) > 30 ? Ink.amber : Ink.quiet)
                                            VStack(alignment: .trailing, spacing: 3) {
                                                Text("本体 " + ((a.body?.bytes ?? a.sizeHint).map(space) ?? "待核验")); Text(a.lock != nil ? "点开查看详情" : a.body == nil ? "点开查看残留" : "残留 " + space(a.residueBytes)).foregroundStyle(Ink.quiet)
                                            }.font(.caption.monospacedDigit()).frame(minWidth: 95, alignment: .trailing)
                                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(Ink.quiet)
                                        }.padding(.vertical, 5).contentShape(Rectangle())
                                    }.buttonStyle(.plain)
                                    Divider()
                                }
                            }
                        }
                    }
                }
            }
        }.padding(.horizontal, 24).padding(.vertical, 18)
            .task(id: model.orphanTab || model.panel != nil ? [] : model.report.apps.map(\.url)) {
                if !model.orphanTab && model.panel == nil { await model.watchProcesses(for: model.report.apps) }
            }
    }
}
struct AppSheet: View {
    let app: AppInfo
    @State private var detail: AppInfo?
    @State private var verifiedBody: Entry?
    @State private var checked = false
    @EnvironmentObject var model: Desk
    @State private var selected: Set<URL> = []
    @State private var processNote: String?
    private func stopButton(_ app: AppInfo) -> some View {
        Button("强制结束进程") {
            Task {
                processNote = "正在等待关联进程退出…"
                do {
                    try await model.stopProcesses(for: app)
                    processNote = "关联进程已全部退出。"
                } catch { processNote = Recycling.guidance(error) }
            }
        }.buttonStyle(CapsuleButton()).disabled(model.busy || model.readOnly)
    }
    var body: some View {
        let app = detail ?? self.app
        let state = model.appActivity[app.url] ?? AppActivity()
        let canStop = app.lock == nil && state.canStop && !model.readOnly
        let chosen = checked ? SelectionScope(app.files, selection: selected, guard: model.policy).picked : []
        let caches = chosen.filter { if case let .residue(_, s) = $0.origin { s.cacheOnly } else { false } }
        SheetFrame(title: app.name, subtitle: "版本 \(app.version) · 本体 \((app.body?.bytes ?? app.sizeHint).map(space) ?? "待核验") · 关联文件 \(checked ? space(app.residueBytes) : "核验中")", spacious: true) {
            VStack(alignment: .leading, spacing: 10) {
                if model.diskAccess == .restricted || app.files.contains(where: { $0.lock == ItemRestriction.fullDisk }) {
                    DiskAccessBanner()
                }
                HStack {
                    Text("关联文件明细").font(.headline); Spacer()
                    if let lock = app.lock { RestrictionChip(reason: lock) }
                    else if state.count > 0 { Chip(text: state.badge, color: Ink.green, symbol: "circle.fill") }
                    if canStop { stopButton(app) }
                    Button("在访达中查看软件") { reveal(app.url) }.buttonStyle(.borderless)
                }
                if state.restricted > 0 {
                    Text("有关联进程受到保护或无法核实身份，请从软件中退出。").font(.caption).foregroundStyle(Ink.amber)
                } else if let processNote { Text(processNote).font(.callout).foregroundStyle(Ink.quiet) }
                SelectionBar(rows: app.files, selection: $selected).disabled(!checked || app.lock != nil)
                if let body = verifiedBody, chosen.isEmpty {
                    Text("当前卸载清单仅含软件本体 · " + space(body.bytes)).font(.caption).foregroundStyle(Ink.quiet)
                }
                if !checked && app.lock == nil { ProgressView(detail == nil ? "正在查找关联文件…" : "正在核验体积和保护项…").controlSize(.small) }
                ScrollView {
                    LazyVStack {
                        if app.files.isEmpty && (checked || app.lock != nil) { EmptyLine(icon: app.lock == nil ? "tray" : "lock.shield", title: app.lock == nil ? "没有可确认归属的残留" : "这款软件已锁定", detail: app.lock == nil ? "共享或归属不清的目录会自动保留。" : (app.lock == ItemRestriction.core ? "软件本体与关联资料都受到保护。" : "软件本体暂时无法核验，请重新扫描。")) }
                        ForEach(app.files) { e in
                            if case let .residue(_, shelf) = e.origin { FileRow(item: e, selection: $selected, note: shelf.label + " · " + displayPath(e.url.parent)).disabled(!checked || app.lock != nil); Divider() }
                        }
                    }
                }
            }
        } footer: {
            Button("仅清理该软件缓存") { model.preview(.cache(app.url), caches) }.buttonStyle(CapsuleButton())
                .disabled(!checked || state.count > 0 || caches.isEmpty || app.lock != nil || model.busy)
            if canStop { stopButton(app) }
            Spacer()
            Button("彻底卸载 + 清理所选残留") {
                if let body = verifiedBody { model.preview(.uninstall(app.url), chosen + [body]) }
            }.buttonStyle(CapsuleButton(primary: true)).disabled(verifiedBody == nil || app.lock != nil || model.busy)
        }.task(id: self.app.url) {
            let owners = await model.catalogFor(self.app)
            guard !Task.isCancelled else { return }
            guard let source = owners.apps.first(where: { $0.url.key == self.app.url.key }) else {
                var missing = self.app
                missing.lock = "软件位置已变化，请重新扫描"
                detail = missing; checked = true; return
            }
            detail = source
            guard source.lock == nil else { checked = true; return }
            async let discovery = ScanJobs.discovery(source, catalog: owners)
            let places = model.places
            let body = await Task.detached(priority: .userInitiated) { Scanner(places).checkedEntry(source.url, .application) }.value
            guard !Task.isCancelled else { return }
            if body.lock == nil { verifiedBody = body }
            let found = await discovery
            guard !Task.isCancelled else { return }
            detail = found
            let access = model.diskAccess
            let verified = await ScanJobs.checkedDetail(found, catalog: owners, access: access, verifiedBody: body)
            guard !Task.isCancelled else { return }
            detail = verified
            if verified.files.contains(where: { $0.lock == ItemRestriction.fullDisk }) { model.sandboxAccessDenied() }
            selected = Set(verified.files.filter {
                if case let .residue(_, shelf) = $0.origin { return $0.lock == nil && shelf.cacheOnly }
                return false
            }.map(\.url))
            checked = true
            model.remember(verified)
        }.task(id: self.app.url) {
            if self.app.lock == nil { await model.watchProcesses(for: [self.app]) }
        }.onChange(of: state.count) { old, new in
            if old == 0 && new > 0 { processNote = nil }
        }
    }
}
