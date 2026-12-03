import SwiftUI
import AppKit

enum Ink {
    static let blue = Color(red: 0, green: 0.443, blue: 0.89)
    static let green = adaptive(0x1F8544, 0x79D995), amber = adaptive(0xAB5B00, 0xFFC170), red = adaptive(0xC32642, 0xFF94A0)
    static let mint = Color(red: 0.16, green: 0.77, blue: 0.69)
    static let paper = adaptive(0xFFFFFF, 0x27292D), canvas = adaptive(0xF5F5F7, 0x1B1C20)
    static let blueInk = adaptive(0x0066CC, 0x83BFFF), quiet = adaptive(0x636970, 0xADB2BA)
    static func adaptive(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { a in
            let n = a.bestMatch(from: [.darkAqua,.aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat((n >> 16) & 255)/255, green: CGFloat((n >> 8) & 255)/255, blue: CGFloat(n & 255)/255, alpha: 1)
        })
    }
}
struct Tile<Content: View>: View {
    @State private var hover = false
    @Environment(\.accessibilityReduceMotion) private var reduce
    var pad: CGFloat = 20
    @ViewBuilder var content: Content
    var body: some View {
        content.padding(pad).frame(maxWidth: .infinity, alignment: .leading)
            .background(Ink.paper, in: RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.035), radius: 1, y: 1)
            .shadow(color: .black.opacity(hover ? 0.075 : 0.042), radius: hover ? 14 : 9, y: hover ? 6 : 3)
            .offset(y: hover && !reduce ? -1 : 0)
            .onHover { hover = $0 }.animation(reduce ? nil : .easeOut(duration: 0.18), value: hover)
    }
}
struct Chip: View {
    let text: String
    var color: Color = Ink.quiet, symbol: String? = nil
    var body: some View {
        HStack(spacing: 4) {
            if let symbol { Image(systemName: symbol).font(.system(size: 10, weight: .semibold)) }
            Text(text)
        }.font(.system(size: 11, weight: .semibold)).foregroundStyle(color).lineLimit(1).fixedSize()
            .padding(.horizontal, 9).padding(.vertical, 5).background(color.opacity(0.10), in: Capsule())
    }
}
struct Glyph: View {
    let icon: String
    var tone: Color = Ink.blueInk, side: CGFloat = 35
    var body: some View {
        Image(systemName: icon).font(.system(size: side * 0.43, weight: .medium))
            .foregroundStyle(tone).frame(width: side, height: side)
            .background(tone.opacity(0.095), in: RoundedRectangle(cornerRadius: side * 0.31, style: .continuous))
    }
}
struct CapsuleButton: ButtonStyle {
    var primary = false
    @Environment(\.isEnabled) var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.font(.system(size: 13, weight: .semibold)).lineLimit(1)
            .padding(.horizontal, 16).padding(.vertical, 9)
            .foregroundStyle(primary ? Color.white : Ink.blueInk)
            .background(primary ? Ink.blue : Ink.blueInk.opacity(0.09), in: Capsule())
            .opacity(enabled ? (configuration.isPressed ? 0.7 : 1) : 0.43)
            .contentShape(Capsule())
    }
}
struct Heading: View {
    let title: String, subtitle: String
    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.system(size: 27, weight: .bold))
            Text(subtitle).font(.system(size: 13)).foregroundStyle(Ink.quiet)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
struct Metric: View {
    let title: String, value: String, icon: String, color: Color
    var body: some View {
        Tile(pad: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 7) {
                    Text(title).foregroundStyle(Ink.quiet).font(.system(size: 12))
                    Text(value).font(.system(size: 23, weight: .semibold, design: .rounded)).monospacedDigit()
                }
                Spacer(); Glyph(icon: icon, tone: color)
            }
        }
    }
}
struct EmptyLine: View {
    let icon: String, title: String, detail: String
    var body: some View {
        VStack(spacing: 10) {
            Glyph(icon: icon, side: 48)
            Text(title).font(.headline)
            Text(detail).font(.callout).foregroundStyle(Ink.quiet).multilineTextAlignment(.center)
        }.padding(22).frame(maxWidth: .infinity)
    }
}
func reveal(_ url: URL) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
func openTrash() { NSWorkspace.shared.open(Places.local.trash) }
func displayPath(_ u: URL) -> String { (u.path as NSString).abbreviatingWithTildeInPath }
func historyDate(_ d: Date) -> String {
    let f = DateFormatter(); f.locale = Locale(identifier: "zh_CN")
    f.dateFormat = "yyyy年M月d日 HH:mm"; return f.string(from: d)
}
struct SelectionBar: View {
    @EnvironmentObject var model: Desk
    let rows: [Entry]
    @Binding var selection: Set<URL>
    var body: some View {
        let scope = SelectionScope(rows, selection: selection, guard: model.policy)
        HStack(spacing: 12) {
            Button(scope.allSelected ? "取消全选" : "全选") { selection = scope.toggled(selection) }
                .buttonStyle(CapsuleButton()).disabled(!scope.selectable)
            Text("已选 \(scope.picked.count) / 共 \(rows.count) 项 · 预计释放 \(space(scope.bytes))")
                .font(.callout.monospacedDigit()).foregroundStyle(Ink.quiet)
            Spacer()
        }
    }
}

func scanAge(_ date: Date) -> String {
    let minutes = max(0, Int(Date().timeIntervalSince(date) / 60))
    if minutes < 1 { return "上次扫描于刚刚" }
    if minutes < 60 { return "上次扫描于 \(minutes) 分钟前" }
    if minutes < 1440 { return "上次扫描于 \(minutes / 60) 小时前" }
    return "上次扫描于 \(minutes / 1440) 天前"
}

struct RestrictionChip: View {
    let reason: String
    var body: some View {
        let core = reason == ItemRestriction.core, access = reason == ItemRestriction.fullDisk
        Chip(text: reason, color: core ? Ink.red : Ink.amber, symbol: core ? "lock.fill" : (access ? "exclamationmark.triangle.fill" : "info.circle"))
    }
}

struct DiskAccessBanner: View {
    @EnvironmentObject var model: Desk
    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Label("尚未开启『完全磁盘访问权限』，暂无法完整清理部分 App 沙盒残留", systemImage: "externaldrive.badge.exclamationmark")
                .font(.system(size: 13, weight: .semibold)).foregroundStyle(Ink.blueInk)
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("1. 打开 Sweep.app 的开关，列表里找不到时点 ＋ 或拖入。")
                    Text("2. 退出并重新打开 Sweep，再查看残留。")
                }.font(.caption).foregroundStyle(Ink.quiet)
                Spacer(minLength: 2)
                Button("一键前往系统设置开启") {
                    if !NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles")!) {
                        model.notice = "请打开「系统设置 → 隐私与安全性 → 完全磁盘访问权限」。"
                    }
                }.buttonStyle(CapsuleButton(primary: true))
            }
            Button("打开 Sweep 所在位置") { reveal(Bundle.main.bundleURL) }.buttonStyle(.borderless).font(.caption)
        }.padding(.horizontal, 14).padding(.vertical, 9)
            .background(Ink.blueInk.opacity(0.065), in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(Ink.blueInk.opacity(0.18)))
    }
}

struct FileRow: View {
    @EnvironmentObject var model: Desk
    let item: Entry
    @Binding var selection: Set<URL>
    var note: String? = nil
    var body: some View {
        let allowed = model.policy.canSelect(item)
        HStack(spacing: 10) {
            Toggle("选择 \(item.url.leaf)", isOn: Binding(get: { allowed && selection.contains(item.url) }, set: { new in
                if new && allowed { selection.insert(item.url) } else { selection.remove(item.url) }
            })).labelsHidden().toggleStyle(.checkbox).disabled(!allowed)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.url.leaf).lineLimit(1).truncationMode(.middle).fontWeight(.medium)
                Text(note ?? displayPath(item.url.parent)).font(.caption).foregroundStyle(Ink.quiet).lineLimit(1).truncationMode(.middle)
            }
            Spacer()
            if let lock = item.lock { RestrictionChip(reason: lock) }
            Text(item.lock != nil && item.seal == 0 ? "—" : space(item.bytes)).monospacedDigit().font(.callout)
            Button { reveal(item.url) } label: { Image(systemName: "folder") }.buttonStyle(.borderless).help("在访达中定位").accessibilityLabel("在访达中定位")
        }.padding(.vertical, 6).help(displayPath(item.url))
    }
}
struct RootScreen: View {
    private static let brand = Bundle.main.url(forResource: "Brand", withExtension: "png").flatMap(NSImage.init(contentsOf:)) ?? NSApp.applicationIconImage!
    @EnvironmentObject var model: Desk
    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                HStack(spacing: 6) {
                    Image(nsImage: Self.brand).resizable().frame(width: 33, height: 33)
                    Text("Sweep").font(.system(size: 17, weight: .bold))
                }
                Spacer(minLength: 0)
                HStack(spacing: 1) {
                    ForEach(Page.allCases, id: \.self) { p in
                        let on = model.page == p
                        Button { model.go(p) } label: {
                            Label(p.rawValue, systemImage: p.icon)
                                .font(.system(size: 12, weight: on ? .semibold : .regular)).fixedSize()
                                .padding(.horizontal, 10).padding(.vertical, 7)
                                .foregroundStyle(on ? Ink.blueInk : Ink.quiet)
                                .background(on ? Ink.paper : .clear, in: Capsule())
                                .shadow(color: on ? .black.opacity(0.065) : .clear, radius: 2, y: 1)
                        }.buttonStyle(.plain).accessibilityAddTraits(on ? .isSelected : [])
                    }
                }.padding(3).background(Color.primary.opacity(0.055), in: Capsule())
                Spacer(minLength: 0)
                HStack(spacing: 6) {
                    Circle().fill(Ink.mint).frame(width: 7, height: 7)
                    Text(model.report.summary.totalBytes > 0 ? "剩余 " + space(model.report.summary.availableBytes) : "读取磁盘").font(.caption.monospacedDigit())
                }.fixedSize().padding(.horizontal, 10).padding(.vertical, 7).background(Ink.paper, in: Capsule())
                Button { model.toggleSound() } label: {
                    Image(systemName: model.muted ? "speaker.slash.fill" : "speaker.wave.2.fill").frame(width: 22, height: 24)
                }.buttonStyle(.plain).foregroundStyle(Ink.quiet)
                    .accessibilityLabel(model.muted ? "开启完成音效" : "静音完成音效")
                    .help(model.muted ? "开启完成音效" : "静音完成音效")
                Button { model.refreshCurrent() } label: { Image(systemName: "arrow.clockwise").frame(width: 19,height: 24) }
                    .buttonStyle(.plain).accessibilityLabel("重新扫描").help("重新扫描 ⌘R").disabled(model.busy || model.loadingSnapshot || model.working.contains(model.currentJob))
            }.padding(.horizontal, 20).padding(.top, 5).padding(.bottom, 11)
            Divider().opacity(0.5)
            if model.diskAccess == .restricted { DiskAccessBanner().padding(.horizontal, 24).padding(.top, 8) }
            Group {
                switch model.page {
                case .health:
                    if model.completed { HealthPage() } else { FirstHealthPage() }
                case .apps: AppsPage()
                case .radar: RadarPage()
                case .agents: AgentsPage()
                case .history: HistoryPage()
                }
            }.frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            if model.busy || !model.working.isEmpty {
                HStack(spacing: 9) { ProgressView().controlSize(.small); Text(model.busy ? "正在执行已确认的操作…" : model.working.map(\.label).sorted().joined(separator: " · ")).font(.callout); Spacer() }
                    .padding(.horizontal, 24).padding(.vertical, 8).background(.regularMaterial)
            }
        }.background {
            ZStack {
                Ink.canvas
                RadialGradient(colors: [Ink.blue.opacity(0.075), .clear], center: .topLeading, startRadius: 0, endRadius: 580)
                RadialGradient(colors: [.pink.opacity(0.05), .clear], center: .topTrailing, startRadius: 0, endRadius: 440)
            }.ignoresSafeArea()
        }
        .sheet(isPresented: Binding(get: { model.panel != nil }, set: { if !$0 && !model.busy { model.panel = nil } })) {
            OperationSheet().environmentObject(model)
        }
        .alert("Sweep", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("知道了") { model.notice = nil }
        } message: { Text(model.notice ?? "") }
    }
}


// Keep one sheet mounted from detail through confirmation, authorization and result.
// Replacing the presented item can race the outgoing sheet's dismissal on macOS.
private struct OperationSheet: View {
    @EnvironmentObject var model: Desk
    var body: some View {
        Group {
            switch model.panel {
            case .category(let k): CategorySheet(kind: k)
            case .app(let a): AppSheet(app: a)
            case .confirm(let p): ConfirmSheet(plan: p)
            case .result(let r): ResultSheet(result: r)
            case .agent(let a): AgentSheet(item: a)
            case .progress(let title):
                VStack(spacing: 16) {
                    ProgressView()
                    Text(title).font(.headline)
                    Text("如果 macOS 请求授权，请在系统窗口中确认。").foregroundStyle(Ink.quiet)
                }.frame(minWidth: 590, minHeight: 370)
            case nil: EmptyView()
            }
        }.id(model.panel?.id).interactiveDismissDisabled(model.busy)
    }
}
