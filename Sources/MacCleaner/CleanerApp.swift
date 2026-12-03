import AppKit
import SwiftUI

@main
enum SweepApp {
    @MainActor static func main() {
        let args = CommandLine.arguments
        if args.count == 3, args[1] == "--authorized-operation" {
            AdminAuthorization.worker(args[2])
            return
        }
        guard geteuid() != 0 else { return }
        let app = NSApplication.shared
        let delegate = SweepDelegate()
        app.delegate = delegate
        if app.activationPolicy() != .regular { app.setActivationPolicy(.regular) }
        withExtendedLifetime(delegate) { app.run() }
    }
}

@MainActor
private final class SweepDelegate: NSObject, NSApplicationDelegate {
    private let desk = Desk()
    private var window: NSWindow?

    func applicationWillFinishLaunching(_ notification: Notification) {
        desk.start()
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1120, height: 740),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                              backing: .buffered, defer: true)
        window.animationBehavior = .none
        window.title = desk.readOnly ? "Sweep · 只读查看" : "Sweep"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.minSize = NSSize(width: 920, height: 620)
        window.isRestorable = !desk.readOnly
        window.center()
        if !desk.readOnly { window.setFrameAutosaveName("Sweep Main") }
        let host = NSHostingView(rootView: RootScreen().environmentObject(desk))
        host.sizingOptions = []
        window.contentView = host
        self.window = window
        window.makeKeyAndOrderFront(nil)
    }
    func applicationDidBecomeActive(_ notification: Notification) { desk.refreshAccess() }
    func applicationDidFinishLaunching(_ notification: Notification) {
        installMenus()
    }
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { window?.makeKeyAndOrderFront(nil) }
        return true
    }
    private func installMenus() {
        let menu = NSMenu()
        func submenu(_ title: String) -> NSMenu {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            menu.addItem(item)
            let sub = NSMenu(title: title)
            item.submenu = sub
            return sub
        }
        let app = submenu("Sweep")
        app.addItem(withTitle: "关于 Sweep", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        app.addItem(.separator())
        app.addItem(withTitle: "隐藏 Sweep", action: #selector(NSApplication.hide(_:)), keyEquivalent: "h")
        app.addItem(withTitle: "退出 Sweep", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        let edit = submenu("编辑")
        for (title, action, key) in [("剪切", "cut:", "x"), ("拷贝", "copy:", "c"), ("粘贴", "paste:", "v"), ("全选", "selectAll:", "a")] {
            edit.addItem(withTitle: title, action: Selector(action), keyEquivalent: key)
        }
        let view = submenu("显示")
        view.addItem(withTitle: "重新扫描", action: #selector(refresh), keyEquivalent: "r").target = self
        for (i, page) in Page.allCases.enumerated() {
            let item = view.addItem(withTitle: page.rawValue, action: #selector(navigate(_:)), keyEquivalent: String(i + 1))
            item.target = self
            item.tag = i
        }
        let windows = submenu("窗口")
        windows.addItem(withTitle: "最小化", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")
        windows.addItem(withTitle: "关闭", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        NSApp.windowsMenu = windows
        NSApp.mainMenu = menu
    }
    @objc private func refresh() { desk.refreshCurrent() }
    @objc private func navigate(_ sender: NSMenuItem) { desk.go(Page.allCases[sender.tag]) }
}
enum Page: String, CaseIterable {
    case health = "一键体检", apps = "应用卸载", radar = "大文件", agents = "开机自启", history = "清理记录"
    var icon: String {
        switch self { case .health: "sparkles"; case .apps: "trash"; case .radar: "shippingbox"; case .agents: "paperplane"; case .history: "shield.lefthalf.filled" }
    }
}
enum Panel: Identifiable {
    case category(Kind), app(AppInfo), confirm(Preview), agent(AgentItem), result(Outcome), progress(String)
    var id: String {
        switch self { case .progress: "progress"; case let .result(r): r.id.uuidString; case let .category(k): k.rawValue; case let .app(a): a.url.path; case let .confirm(p): p.id.uuidString; case let .agent(a): a.url.path }
    }
}
