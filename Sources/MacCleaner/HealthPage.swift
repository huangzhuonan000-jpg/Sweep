import SwiftUI

private struct DiskRing: View {
    let used: Double?
    var body: some View {
        ZStack {
            Circle().stroke(Ink.blue.opacity(0.10), lineWidth: 12)
            Circle().trim(from: 0, to: CGFloat(max(0.002, min(1, used ?? 0))))
                .stroke(AngularGradient(colors: [Ink.mint, .cyan, Ink.blue], center: .center),
                        style: StrokeStyle(lineWidth: 12, lineCap: .round)).rotationEffect(.degrees(-90))
            ForEach(0..<36, id: \.self) { n in
                Capsule().fill(Ink.blueInk.opacity(n % 3 == 0 ? 0.30 : 0.13))
                    .frame(width: 1.3, height: n % 3 == 0 ? 5 : 3).offset(y: -50).rotationEffect(.degrees(Double(n) * 10))
            }
            VStack(spacing: 3) {
                Image(systemName: "internaldrive.fill").font(.system(size: 18)).foregroundStyle(Ink.blueInk)
                Text(used.map { "\(Int(($0 * 100).rounded()))%" } ?? "—")
                    .monospacedDigit().font(.system(size: 26, weight: .semibold, design: .rounded))
                Text("已用").font(.caption2).foregroundStyle(Ink.quiet)
            }
        }.frame(width: 128, height: 128).padding(9)
        .accessibilityElement(children: .combine)
    }
}
struct FirstHealthPage: View {
    @EnvironmentObject var model: Desk
    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            Heading(title: "磁盘体检", subtitle: "检查临时缓存和旧安装包，逐项查看预计可释放的空间。")
            HStack(spacing: 24) {
                Image(systemName: "internaldrive").font(.system(size: 42, weight: .light)).foregroundStyle(Ink.blueInk)
                VStack(alignment: .leading, spacing: 6) {
                    Text("内置磁盘").font(.headline)
                    if model.report.summary.totalBytes > 0 {
                        Text("剩余 " + space(model.report.summary.availableBytes) + " / " + space(model.report.summary.totalBytes))
                            .font(.title2.monospacedDigit())
                    }
                }
                Spacer()
                Button(model.working.contains(.health) ? "正在体检…" : "开始体检") { model.scan(.health) }
                    .buttonStyle(CapsuleButton(primary: true))
                    .disabled(model.loadingSnapshot || model.busy || model.working.contains(.health))
            }.padding(24).background(Ink.paper, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            Label("系统、登录资料、创作工程和外接硬盘受保护", systemImage: "lock.shield")
                .font(.callout).foregroundStyle(Ink.quiet)
            Spacer()
        }.padding(24)
    }
}
struct HealthPage: View {
    @EnvironmentObject var model: Desk
    @State private var protections = false
    var body: some View {
        let r = model.report, s = r.summary
        let ready = model.completed, selected = r.health.filter { $0.lock == nil && model.healthChoice.contains($0.url) }
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                HStack(alignment: .bottom) {
                    Heading(title: "磁盘体检", subtitle: model.dates.health.map(scanAge) ?? "点击开始体检，查看可以清理的文件。")
                    Button(ready ? "刷新体检" : "开始体检") { model.scan(.health) }
                        .buttonStyle(CapsuleButton(primary: !ready)).disabled(model.loadingSnapshot || model.busy || model.working.contains(.health))
                }
                Tile(pad: 24) {
                    HStack(spacing: 0) {
                        HStack(spacing: 22) {
                            DiskRing(used: s.totalBytes > 0 ? Double(s.totalBytes - s.availableBytes) / Double(s.totalBytes) : nil)
                            VStack(alignment: .leading, spacing: 12) {
                                Text("内置磁盘").font(.system(size: 18, weight: .semibold))
                                ForEach([("总容量",s.totalBytes),("已使用",s.totalBytes - s.availableBytes),("剩余空间",s.availableBytes)], id: \.0) { label, bytes in
                                    HStack(spacing: 12) {
                                        Text(label).font(.callout).foregroundStyle(Ink.quiet)
                                        Text(s.totalBytes > 0 ? space(bytes) : "—").font(.system(size: 14, weight: .semibold, design: .rounded)).monospacedDigit()
                                    }
                                }
                            }
                        }.frame(maxWidth: .infinity)
                        Rectangle().fill(Ink.quiet.opacity(0.14)).frame(width: 1, height: 104)
                        VStack(alignment: .leading, spacing: 6) {
                            Label("推荐安全释放", systemImage: "sparkles").font(.system(size: 14, weight: .semibold)).foregroundStyle(Ink.green)
                            Text(ready ? space(s.recommendedReclaimableBytes) : "—")
                                .font(.system(size: 42, weight: .bold, design: .rounded)).monospacedDigit()
                            Text(ready ? "已勾选 \(selected.count) 项，共 \(space(selected.reduce(0) { $0 + $1.bytes })) · 清空废纸篓后释放" : "体检完成后可逐项查看")
                                .font(.caption).foregroundStyle(Ink.quiet)
                            Button { model.preview(.health, selected) } label: {
                                Label("一键移入废纸篓", systemImage: "trash")
                            }.buttonStyle(CapsuleButton(primary: true)).disabled(selected.isEmpty || model.busy)
                        }.padding(.leading, 38).frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
                HStack(alignment: .top, spacing: 16) {
                    bucket(review: false)
                    bucket(review: true)
                }
                Tile(pad: 16) {
                    VStack(alignment: .leading, spacing: 10) {
                        Button { withAnimation { protections.toggle() } } label: {
                            HStack(spacing: 12) {
                                Glyph(icon: "lock.shield", tone: Ink.red)
                                VStack(alignment: .leading, spacing: 3) {
                                    Text("已自动保护").font(.headline)
                                    Text("系统、登录资料、创作工程和外接硬盘").font(.caption).foregroundStyle(Ink.quiet)
                                }
                                Spacer(); Chip(text: "\(SafetyGuard.groups.count) 组保护", color: Ink.red)
                                Image(systemName: protections ? "chevron.up" : "chevron.down").foregroundStyle(Ink.quiet)
                            }.contentShape(Rectangle())
                        }.buttonStyle(.plain)
                        if protections {
                            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 10) {
                                ForEach(SafetyGuard.groups, id: \.self) { name in Label(name, systemImage: "lock.fill").font(.callout).foregroundStyle(Ink.quiet) }
                            }.padding(.top, 4)
                        }
                    }
                }
                if !r.limited.isEmpty {
                    Text("本次未能完整读取\(r.limited.sorted().joined(separator: "、"))。如需查看，可在系统设置的「隐私与安全性」中授予完全磁盘访问权限。")
                        .font(.caption).foregroundStyle(Ink.quiet)
                }
            }.padding(.horizontal, 24).padding(.vertical, 20)
        }
    }
    private func bucket(review: Bool) -> some View {
        let color = review ? Ink.amber : Ink.green
        let kinds = Kind.allCases.filter { $0.review == review }
        return Tile(pad: 17) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text(review ? "建议看一眼再清" : "最推荐清理").font(.system(size: 17, weight: .semibold))
                    Spacer(); Chip(text: review ? "手动选择" : "默认勾选", color: color, symbol: review ? "eye" : "checkmark")
                }
                ForEach(kinds, id: \.self) { k in
                    let rows = model.report.health.filter { $0.origin == .health(k) }
                    Button { model.panel = .category(k) } label: {
                        HStack(spacing: 9) {
                            Image(systemName: k.icon).foregroundStyle(color).frame(width: 22)
                            Text(k.rawValue).font(.system(size: 13)).lineLimit(1)
                            Spacer(); Text(model.completed ? space(rows.reduce(0) { $0 + $1.bytes }) : "—")
                                .font(.system(size: 13,weight: .medium,design: .rounded)).monospacedDigit()
                            Image(systemName: "chevron.right").font(.caption2).foregroundStyle(Ink.quiet)
                        }.padding(.vertical, 4).contentShape(Rectangle())
                    }.buttonStyle(.plain).help(k.detail)
                }
                if review {
                    Divider().padding(.vertical, 1)
                    HStack(spacing: 9) {
                        Image(systemName: "trash").foregroundStyle(color).frame(width: 22)
                        Text("系统废纸篓").font(.callout); Spacer()
                        Text(model.report.trashBytes.map(space) ?? "尚不可读").font(.callout.monospacedDigit())
                    }
                    Button { openTrash() } label: { Label("打开废纸篓检查",systemImage: "folder") }.buttonStyle(.borderless).font(.callout)
                }
            }.frame(maxWidth: .infinity, minHeight: 187, alignment: .topLeading)
        }
    }
}
struct CategorySheet: View {
    @EnvironmentObject var model: Desk
    let kind: Kind
    var body: some View {
        let rows = model.report.health.filter { $0.origin == .health(kind) }
        SheetFrame(title: kind.rawValue, subtitle: kind.detail) {
            VStack {
                SelectionBar(rows: rows, selection: $model.healthChoice)
                ScrollView {
                    LazyVStack {
                        if rows.isEmpty { EmptyLine(icon: kind.icon, title: "没有符合条件的文件", detail: "本次体检没有找到这一类可选项目。") }
                        ForEach(rows) { e in FileRow(item: e, selection: $model.healthChoice); Divider() }
                    }
                }
            }
        } footer: {
            Spacer(); Button("完成选择") { model.panel = nil }.buttonStyle(CapsuleButton(primary: true))
        }
    }
}
struct SheetFrame<Content: View, Footer: View>: View {
    let title: String, subtitle: String
    var spacious = false
    @ViewBuilder var content: Content
    @ViewBuilder var footer: Footer
    @EnvironmentObject var model: Desk
    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .top) {
                Heading(title: "Sweep · " + title, subtitle: subtitle)
                Button { model.panel = nil } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(Ink.quiet).font(.title2) }
                    .buttonStyle(.plain).accessibilityLabel("关闭").disabled(model.busy)
            }
            Divider(); content.frame(maxHeight: .infinity, alignment: .top); Divider(); HStack { footer }
        }.padding(24).frame(minWidth: spacious ? 660 : 590, idealWidth: spacious ? 730 : 660, maxWidth: 760, minHeight: spacious ? 470 : 370, idealHeight: spacious ? 565 : 460, maxHeight: spacious ? 640 : 550).background(Ink.paper)
    }
}
struct ConfirmSheet: View {
    let plan: Preview
    @EnvironmentObject var model: Desk
    @State private var activity: AppActivity?
    @State private var processError: String?
    var body: some View {
        let endFirst = activity?.canStop == true
        SheetFrame(title: endFirst ? "结束进程并卸载？" : "确认移入废纸篓？", subtitle: "\(plan.intent.title) · \(plan.entries.count) 项 · 共 \(space(plan.bytes))") {
            VStack(alignment: .leading, spacing: 12) {
                if let processError {
                    Label(processError, systemImage: "exclamationmark.circle").foregroundStyle(Ink.amber)
                } else if let target = plan.processTarget {
                    if let activity {
                        if endFirst {
                            Text("“\(target.name)”正在运行（共 \(activity.count) 个进程），需要先结束才能卸载。是否强制结束并继续卸载？").font(.headline)
                            Text("请先保存正在编辑的内容。").font(.callout).foregroundStyle(Ink.quiet)
                        }
                    } else { ProgressView("正在检查软件和后台进程…").controlSize(.small) }
                }
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(plan.entries) { e in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack { Text(e.url.leaf).font(.headline); Spacer(); Text(space(e.bytes)).monospacedDigit() }
                                Text(e.url.path).font(.caption).textSelection(.enabled)
                                Text(e.reason).font(.caption).foregroundStyle(Ink.quiet)
                            }; Divider()
                        }
                    }
                }
            }
        } footer: {
            Text(model.readOnly ? "只读查看模式" : "若需权限，访达可能请你使用指纹或管理员密码。").font(.caption).foregroundStyle(Ink.quiet)
            Spacer(); Button("取消") { model.panel = nil }.keyboardShortcut(.cancelAction)
            Button(endFirst ? "强制结束并卸载" : "确认移入废纸篓") { model.perform(plan, endingProcesses: endFirst) }
                .buttonStyle(CapsuleButton(primary: true))
                .disabled(model.readOnly || processError != nil || (plan.processTarget != nil && activity == nil))
        }.task(id: plan.id) {
            guard let target = plan.processTarget else { return }
            let manager = AppProcessManager(model.places)
            do {
                let state = try await Task.detached { try manager.activity(target) }.value
                guard !Task.isCancelled else { return }
                try state.checkProtection()
                activity = state
            } catch { processError = error.localizedDescription }
        }
    }
}

struct ResultSheet: View {
    let result: Outcome
    @EnvironmentObject var model: Desk
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var amount: Int64 = 0
    var body: some View {
        SheetFrame(title: "操作结果", subtitle: "已成功移入废纸篓 \(result.count) 项 · 跳过 \(result.skipped.count) 项") {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 16) {
                    Glyph(icon: result.count > 0 ? "checkmark.circle.fill" : "info.circle", tone: result.count > 0 ? Ink.green : Ink.amber, side: 48)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(space(amount)).font(.system(size: 33, weight: .bold, design: .rounded)).monospacedDigit()
                            .contentTransition(.numericText(value: Double(amount)))
                        Text("清空废纸篓后预计释放").font(.callout).foregroundStyle(Ink.quiet)
                    }
                }.padding(14).frame(maxWidth: .infinity, alignment: .leading)
                    .background(Ink.mint.opacity(0.08), in: RoundedRectangle(cornerRadius: 15))
                if let app = result.application {
                    let moved = result.files.contains { $0.source == app.path }
                    Label(app.leaf + (moved ? " 已移入废纸篓" : " 已保留在原处"), systemImage: moved ? "checkmark.circle" : "info.circle")
                        .font(.headline).foregroundStyle(moved ? Ink.green : Ink.amber)
                }
                if let warning = result.historyNotice { Text(warning).font(.callout).foregroundStyle(Ink.amber) }
                if result.skipped.isEmpty { Text("需要还原时，可在废纸篓中右键选择「放回原处」。").foregroundStyle(Ink.quiet) }
                else {
                    Text("跳过的项目").font(.headline)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 7) {
                            ForEach(result.skipped) { file in
                                Text(file.url.leaf).font(.headline)
                                Text(file.reason).font(.callout).foregroundStyle(Ink.quiet)
                                Divider()
                            }
                        }
                    }
                }
            }
        } footer: {
            Button("查看清理记录") { model.panel = nil; model.go(.history) }.buttonStyle(.borderless)
            Spacer(); Button("完成") { model.panel = nil }.buttonStyle(CapsuleButton(primary: true))
        }.onAppear { withAnimation(reduceMotion ? nil : .easeOut(duration: 0.42)) { amount = result.bytes } }
    }
}
