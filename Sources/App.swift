import AppKit
import AVFoundation

// 桌面美化：只做动态壁纸。贴壁层级借鉴开源项目 Gesso（MIT，zhanglun/gesso）。
let pinLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))

final class WallpaperWindow: NSWindow {
    private var player: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var imageView: NSImageView?
    init(screen: NSScreen) {
        super.init(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false)
        level = pinLevel
        collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
        ignoresMouseEvents = true
        isOpaque = true
        backgroundColor = .black
        hasShadow = false
        isReleasedWhenClosed = false
        animationBehavior = .none
        contentView = NSView(frame: NSRect(origin: .zero, size: screen.frame.size))
    }
    func show(url: URL) {
        looper?.disableLooping(); looper = nil
        player?.pause(); player?.removeAllItems(); player = nil
        contentView?.subviews.forEach { $0.removeFromSuperview() }
        let ext = url.pathExtension.lowercased()
        if ["mp4","mov","m4v"].contains(ext) {
            let item = AVPlayerItem(url: url)
            let q = AVQueuePlayer()
            q.isMuted = true
            q.actionAtItemEnd = .advance
            looper = AVPlayerLooper(player: q, templateItem: item)
            player = q
            let layer = AVPlayerLayer(player: q)
            layer.frame = contentView!.bounds
            layer.videoGravity = .resizeAspectFill
            contentView!.wantsLayer = true
            contentView!.layer?.addSublayer(layer)
            q.play()
        } else if let img = NSImage(contentsOf: url) {
            let iv = NSImageView(frame: contentView!.bounds)
            iv.image = img; iv.imageScaling = .scaleProportionallyUpOrDown
            contentView!.addSubview(iv); imageView = iv
        }
    }
    func setPaused(_ p: Bool) { p ? player?.pause() : player?.play() }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var windows: [WallpaperWindow] = []
    var statusItem: NSStatusItem!
    var paused = false
    let key = "wallpaperPath"
    func applicationDidFinishLaunching(_ n: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: "桌面美化")
        let menu = NSMenu()
        menu.addItem(withTitle: "选择动态壁纸（视频/图片）…", action: #selector(pick), keyEquivalent: "")
        menu.addItem(withTitle: "暂停 / 继续", action: #selector(toggle), keyEquivalent: "")
        menu.addItem(withTitle: "恢复系统壁纸", action: #selector(clear), keyEquivalent: "")
        menu.addItem(.separator())
        // 后续功能接口：在 Features 注册表里加模块，菜单自动出现
        for f in FeatureRegistry.all {
            let item = NSMenuItem(title: f.title, action: #selector(runFeature(_:)), keyEquivalent: "")
            item.representedObject = f.id
            menu.addItem(item)
        }
        menu.addItem(withTitle: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        statusItem.menu = menu
        rebuild()
        // 低功耗：被遮挡/锁屏/低电量模式自动暂停解码
        NotificationCenter.default.addObserver(self, selector: #selector(powerChanged), name: NSNotification.Name.NSProcessInfoPowerStateDidChange, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(sleep), name: NSWorkspace.screensDidSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(wake), name: NSWorkspace.screensDidWakeNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(rebuild), name: NSApplication.didChangeScreenParametersNotification, object: nil)
    }
    @objc func rebuild() {
        windows.forEach { $0.close() }
        windows = NSScreen.screens.map { WallpaperWindow(screen: $0) }
        windows.forEach { $0.orderFrontRegardless() }
        if let p = UserDefaults.standard.string(forKey: key) { apply(URL(fileURLWithPath: p)) }
    }
    func apply(_ url: URL) { windows.forEach { $0.show(url: url) }; setAllPaused(paused) }
    func setAllPaused(_ p: Bool) { windows.forEach { $0.setPaused(p) } }
    @objc func pick() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.movie, .image]
        if panel.runModal() == .OK, let url = panel.url {
            UserDefaults.standard.set(url.path, forKey: key); apply(url)
        }
    }
    @objc func toggle() { paused.toggle(); setAllPaused(paused) }
    @objc func clear() { UserDefaults.standard.removeObject(forKey: key); windows.forEach { $0.orderOut(nil) } }
    @objc func runFeature(_ sender: NSMenuItem) {
        if let id = sender.representedObject as? String { FeatureRegistry.run(id: id) }
    }
    @objc func powerChanged() { if ProcessInfo.processInfo.isLowPowerModeEnabled { setAllPaused(true) } else if !paused { setAllPaused(false) } }
    @objc func sleep() { setAllPaused(true) }
    @objc func wake() { if !paused { setAllPaused(false) } }
}

@main
struct DesktopBeautifyApp {
    @MainActor
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
