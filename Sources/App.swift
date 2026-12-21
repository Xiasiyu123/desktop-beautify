import AppKit
import AVFoundation

// 桌面美化：只做动态壁纸。贴壁层级借鉴开源项目 Gesso（MIT，zhanglun/gesso）。
let pinLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))

final class WallpaperWindow: NSWindow {
    // 双播放器交叉淡化循环：AVPlayerLooper 在循环点会露出一帧黑屏闪一下，
    // 改成视频快结束时第二个播放器从头播并淡入盖住第一个，循环点无黑帧。
    // 两个视频层下面还垫一张视频首帧图，就算有空隙露出的也是首帧不是黑屏。
    private var players: [AVPlayer] = []
    private var playerLayers: [AVPlayerLayer] = []
    private var activeIndex = 0
    private var crossfading = false
    private var durationSec: Double = 0
    private var fadeSec: Double = 0.8
    private var timer: Timer?
    private var pausedFlag = false
    private var generation = 0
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
    deinit {
        timer?.invalidate()
        players.forEach { $0.pause() }
    }
    func show(url: URL) {
        generation += 1
        let gen = generation
        stopEngine()
        contentView?.subviews.forEach { $0.removeFromSuperview() }
        contentView?.layer?.sublayers?.forEach { $0.removeFromSuperlayer() }
        let ext = url.pathExtension.lowercased()
        if ["mp4","mov","m4v"].contains(ext) {
            contentView!.wantsLayer = true
            let bounds = contentView!.bounds
            let asset = AVURLAsset(url: url)
            // 首帧垫底图
            let poster = CALayer()
            poster.frame = bounds
            poster.contentsGravity = .resizeAspectFill
            poster.masksToBounds = true
            contentView!.layer?.addSublayer(poster)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { _, image, _, _, _ in
                guard let image else { return }
                DispatchQueue.main.async {
                    if gen == self.generation { poster.contents = image }
                }
            }
            // 双播放器
            for i in 0..<2 {
                let item = AVPlayerItem(asset: asset)
                let player = AVPlayer(playerItem: item)
                player.isMuted = true
                player.actionAtItemEnd = .pause
                let layer = AVPlayerLayer(player: player)
                layer.frame = bounds
                layer.videoGravity = .resizeAspectFill
                layer.backgroundColor = NSColor.clear.cgColor
                layer.opacity = i == 0 ? 1 : 0
                contentView!.layer?.addSublayer(layer)
                players.append(player)
                playerLayers.append(layer)
                NotificationCenter.default.addObserver(
                    self, selector: #selector(itemEnded(_:)),
                    name: .AVPlayerItemDidPlayToEndTime, object: item)
            }
            activeIndex = 0
            crossfading = false
            asset.loadValuesAsynchronously(forKeys: ["duration"]) {
                DispatchQueue.main.async {
                    guard gen == self.generation else { return }
                    let seconds = CMTimeGetSeconds(asset.duration)
                    if seconds.isFinite && seconds > 0 {
                        self.durationSec = seconds
                        self.fadeSec = min(0.8, max(0.15, seconds / 5))
                    }
                }
            }
            if !pausedFlag { players[0].play() }
            let t = Timer(timeInterval: 0.05, repeats: true) { [weak self] _ in self?.tick() }
            RunLoop.main.add(t, forMode: .common)
            timer = t
        } else if let img = NSImage(contentsOf: url) {
            let iv = NSImageView(frame: contentView!.bounds)
            iv.image = img; iv.imageScaling = .scaleProportionallyUpOrDown
            contentView!.addSubview(iv); imageView = iv
        }
    }
    private func stopEngine() {
        timer?.invalidate(); timer = nil
        for player in players {
            player.pause()
            if let item = player.currentItem {
                NotificationCenter.default.removeObserver(
                    self, name: .AVPlayerItemDidPlayToEndTime, object: item)
            }
            player.replaceCurrentItem(with: nil)
        }
        players = []
        playerLayers = []
        durationSec = 0
        crossfading = false
    }
    private func tick() {
        guard !pausedFlag, !crossfading, players.count == 2, durationSec > 0 else { return }
        let now = CMTimeGetSeconds(players[activeIndex].currentTime())
        guard now.isFinite else { return }
        if durationSec - now <= fadeSec + 0.05 {
            startCrossfade()
        }
    }
    private func startCrossfade() {
        crossfading = true
        let gen = generation
        let oldIndex = activeIndex
        let nextIndex = 1 - activeIndex
        let nextPlayer = players[nextIndex]
        let nextLayer = playerLayers[nextIndex]
        // 下一层置顶，从透明淡入；旧的在下面继续播到结尾
        nextLayer.removeFromSuperlayer()
        contentView?.layer?.addSublayer(nextLayer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nextLayer.opacity = 0
        CATransaction.commit()
        nextPlayer.play()
        CATransaction.begin()
        CATransaction.setAnimationDuration(fadeSec)
        CATransaction.setCompletionBlock { [weak self] in
            guard let self = self, gen == self.generation, self.players.count == 2 else { return }
            let oldPlayer = self.players[oldIndex]
            oldPlayer.pause()
            oldPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.playerLayers[oldIndex].opacity = 0
            CATransaction.commit()
            self.activeIndex = nextIndex
            self.crossfading = false
        }
        nextLayer.opacity = 1
        CATransaction.commit()
    }
    @objc private func itemEnded(_ note: Notification) {
        // 兜底：正常情况交叉淡化先发生；若某层播到结尾还没切走，直接从头播，
        // 垫底首帧图保证这一瞬间露出的不是黑屏。
        guard !crossfading, players.count == 2,
              let item = note.object as? AVPlayerItem,
              item === players[activeIndex].currentItem else { return }
        players[activeIndex].seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        if !pausedFlag { players[activeIndex].play() }
    }
    func setPaused(_ p: Bool) {
        pausedFlag = p
        if p {
            players.forEach { $0.pause() }
        } else if players.count == 2 {
            players[activeIndex].play()
            if crossfading { players[1 - activeIndex].play() }
        }
    }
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
