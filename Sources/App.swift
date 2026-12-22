import AppKit
import AVFoundation

// 换个壁纸：只做动态壁纸。贴壁层级借鉴开源项目 Gesso（MIT，zhanglun/gesso）。
let pinLevel = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.desktopWindow)))

final class WallpaperWindow: NSWindow {
    // 单播放器无缝循环（AVPlayerLooper，系统自带 gapless 循环，只用一个解码器）。
    // 双播放器交叉淡化在核显上双解码接力会卡顿，已弃用。
    // 视频层下面垫首帧图，就算循环点有空隙露出的也是首帧不是黑屏。
    private var queuePlayer: AVQueuePlayer?
    private var looper: AVPlayerLooper?
    private var timer: Timer?
    private var pausedFlag = false
    private var generation = 0
    private var imageView: NSImageView?
    private var currentURL: URL?
    private var lastTime: Double = -1
    private var stallTicks = 0
    private var lastRestart = Date.distantPast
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
        queuePlayer?.pause()
    }
    func show(url: URL) {
        generation += 1
        let gen = generation
        currentURL = url
        lastTime = -1
        stallTicks = 0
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
            // 单播放器无缝循环
            let item = AVPlayerItem(asset: asset)
            let player = AVQueuePlayer(playerItem: item)
            player.isMuted = true
            player.actionAtItemEnd = .advance
            looper = AVPlayerLooper(player: player, templateItem: item)
            queuePlayer = player
            let layer = AVPlayerLayer(player: player)
            layer.frame = bounds
            layer.videoGravity = .resizeAspectFill
            layer.backgroundColor = NSColor.clear.cgColor
            contentView!.layer?.addSublayer(layer)
            if !pausedFlag { player.play() }
            let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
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
        looper?.disableLooping()
        looper = nil
        queuePlayer?.pause()
        queuePlayer?.removeAllItems()
        queuePlayer = nil
    }
    private func tick() {
        // 看门狗：没暂停却不动（静态壁纸）就拉起来；拉不起来就重建引擎
        guard !pausedFlag, let player = queuePlayer else { return }
        if player.rate == 0 { player.play() }
        let now = CMTimeGetSeconds(player.currentTime())
        guard now.isFinite else { return }
        if abs(now - lastTime) < 0.001 {
            stallTicks += 1
            if stallTicks > 12, Date().timeIntervalSince(lastRestart) > 10,
               let url = currentURL {
                lastRestart = Date()
                stallTicks = 0
                show(url: url)
            }
        } else {
            stallTicks = 0
        }
        lastTime = now
    }
    func setPaused(_ p: Bool) {
        pausedFlag = p
        if p {
            queuePlayer?.pause()
        } else {
            queuePlayer?.play()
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
        statusItem.button?.image = NSImage(systemSymbolName: "photo.on.rectangle.angled", accessibilityDescription: "换个壁纸")
        let menu = NSMenu()
        menu.addItem(withTitle: "选择动态壁纸（视频/图片）…", action: #selector(pick), keyEquivalent: "")
        menu.addItem(withTitle: "暂停 / 继续", action: #selector(toggle), keyEquivalent: "")
        menu.addItem(withTitle: "检查更新…", action: #selector(checkUpdateManual), keyEquivalent: "")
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
        // 切换应用/桌面时把壁纸窗口重新钉回桌面层，防系统壁纸闪出来
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(repin), name: NSWorkspace.activeSpaceDidChangeNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(repin), name: NSWorkspace.didActivateApplicationNotification, object: nil)
        checkUpdateDaily()
    }
    @objc func repin() {
        windows.forEach { $0.orderFrontRegardless() }
    }
    @objc func rebuild() {
        windows.forEach { $0.close() }
        windows = NSScreen.screens.map { WallpaperWindow(screen: $0) }
        windows.forEach { $0.orderFrontRegardless() }
        if let p = UserDefaults.standard.string(forKey: key) { apply(URL(fileURLWithPath: p)) }
    }
    func apply(_ url: URL) {
        // 4K 高码率视频核显解码每轮循环都卡：首次自动优化成 1080p 缓存版再播
        let ext = url.pathExtension.lowercased()
        guard ["mp4","mov","m4v"].contains(ext) else {
            windows.forEach { $0.show(url: url) }
            setAllPaused(paused)
            syncSystemDesktopPicture(url)
            return
        }
        let asset = AVURLAsset(url: url)
        asset.loadValuesAsynchronously(forKeys: ["tracks"]) {
            DispatchQueue.main.async {
                let track = asset.tracks(withMediaType: .video).first
                let size = track?.naturalSize ?? .zero
                if size.width <= 1920 {
                    self.windows.forEach { $0.show(url: url) }
                    self.setAllPaused(self.paused)
                    self.syncSystemDesktopPicture(url)
                } else {
                    self.optimizeAndApply(url, asset: asset)
                }
            }
        }
    }
    var optimizePanel: NSPanel?
    func optimizeAndApply(_ url: URL, asset: AVURLAsset) {
        let fm = FileManager.default
        let dir = fm.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("换个壁纸/optimized", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        let attrs = try? fm.attributesOfItem(atPath: url.path)
        let fileSize = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        let cache = dir.appendingPathComponent(
            "\(url.deletingPathExtension().lastPathComponent)-\(fileSize)-1080p.mp4")
        if fm.fileExists(atPath: cache.path) {
            windows.forEach { $0.show(url: cache) }
            setAllPaused(paused)
            syncSystemDesktopPicture(cache)
            return
        }
        guard let export = AVAssetExportSession(asset: asset,
                                                presetName: AVAssetExportPreset1920x1080) else {
            windows.forEach { $0.show(url: url) }
            setAllPaused(paused)
            syncSystemDesktopPicture(url)
            return
        }
        // 先显示首帧静态图 + 优化进度，优化完自动切换动态壁纸
        syncSystemDesktopPicture(url)
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 140),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "正在优化壁纸…"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        let bar = NSProgressIndicator(frame: NSRect(x: 30, y: 60, width: 260, height: 16))
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        let label = NSTextField(labelWithString: "4K 视频优化成 1080p，只需一次…")
        label.frame = NSRect(x: 30, y: 90, width: 260, height: 16)
        label.alignment = .center
        panel.contentView?.addSubview(label)
        panel.contentView?.addSubview(bar)
        panel.center()
        optimizePanel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        export.outputURL = cache
        export.outputFileType = .mp4
        export.shouldOptimizeForNetworkUse = true
        let timer = Timer(timeInterval: 0.25, repeats: true) { _ in
            bar.doubleValue = Double(export.progress)
            label.stringValue = "优化中 \(Int(export.progress * 100))%，只需一次…"
        }
        RunLoop.main.add(timer, forMode: .common)
        export.exportAsynchronously {
            DispatchQueue.main.async {
                timer.invalidate()
                self.optimizePanel?.close()
                self.optimizePanel = nil
                let playURL = export.status == .completed ? cache : url
                self.windows.forEach { $0.show(url: playURL) }
                self.setAllPaused(self.paused)
                self.syncSystemDesktopPicture(playURL)
            }
        }
    }
    // 把系统桌面图片同步成壁纸首帧：切换应用/桌面时系统会先露出桌面图片，
    // 同步成首帧后露出的和视频画面一致，不再闪黑屏（借鉴 MotionWall 的做法）。
    func syncSystemDesktopPicture(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ["mp4","mov","m4v"].contains(ext) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.requestedTimeToleranceBefore = CMTime(seconds: 0.5, preferredTimescale: 600)
            generator.requestedTimeToleranceAfter = CMTime(seconds: 0.5, preferredTimescale: 600)
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: CMTime(seconds: 0.1, preferredTimescale: 600))]) { _, image, _, _, _ in
                guard let image else { return }
                DispatchQueue.main.async {
                    let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                        .appendingPathComponent("换个壁纸", isDirectory: true)
                    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
                    // 每次用新文件名：系统按路径缓存桌面图片，同名覆盖菜单栏颜色不刷新
                    let stamp = Int(Date().timeIntervalSince1970)
                    let file = dir.appendingPathComponent("poster-\(stamp).jpg")
                    if let old = try? FileManager.default.contentsOfDirectory(atPath: dir.path) {
                        for name in old where name.hasPrefix("poster") && name != file.lastPathComponent {
                            try? FileManager.default.removeItem(at: dir.appendingPathComponent(name))
                        }
                    }
                    let rep = NSBitmapImageRep(cgImage: image)
                    if let data = rep.representation(using: .jpeg, properties: [.compressionFactor: 0.9]) {
                        try? data.write(to: file)
                        self.setDesktopPicture(file)
                    }
                }
            }
        } else {
            setDesktopPicture(url)
        }
    }
    func setDesktopPicture(_ url: URL) {
        for screen in NSScreen.screens {
            try? NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [
                .imageScaling: NSImageScaling.scaleProportionallyUpOrDown.rawValue,
                .allowClipping: true,
            ])
        }
    }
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
    // 每天首次打开检查一次：有新版才弹窗，没更新不打扰；不再提醒只对当前版本有效
    func checkUpdateDaily() {
        let today = ISO8601DateFormatter().string(from: Date()).prefix(10)
        let defaults = UserDefaults.standard
        guard defaults.string(forKey: "lastUpdateCheckDay") != String(today) else { return }
        defaults.set(String(today), forKey: "lastUpdateCheckDay")
        Updater.fetch { [weak self] info in
            guard let self = self, let info,
                  Updater.isNewer(info.version, than: Updater.currentVersion),
                  defaults.string(forKey: "ignoredUpdateVersion") != info.version else { return }
            self.showUpdateAlert(info, allowIgnore: true)
        }
    }
    @objc func checkUpdateManual() {
        Updater.fetch { [weak self] info in
            guard let self = self else { return }
            guard let info else {
                self.simpleAlert("检查更新失败", "连不上更新通道，稍后再试。")
                return
            }
            if Updater.isNewer(info.version, than: Updater.currentVersion) {
                self.showUpdateAlert(info, allowIgnore: false)
            } else {
                self.simpleAlert("已是最新版", "当前版本 \(Updater.currentVersion)，没有新版。")
            }
        }
    }
    func showUpdateAlert(_ info: UpdateInfo, allowIgnore: Bool) {
        let alert = NSAlert()
        alert.messageText = "换个壁纸有新版 \(info.version)"
        alert.informativeText = info.notes.isEmpty ? "点「立即更新」在软件内完成更新。" : info.notes
        alert.addButton(withTitle: "立即更新")
        alert.addButton(withTitle: "以后再说")
        if allowIgnore { alert.addButton(withTitle: "不再提醒") }
        NSApp.activate(ignoringOtherApps: true)
        let response = alert.runModal()
        if response == .alertFirstButtonReturn {
            downloadAndInstall(info)
        } else if allowIgnore && response == .alertThirdButtonReturn {
            UserDefaults.standard.set(info.version, forKey: "ignoredUpdateVersion")
        }
    }
    var downloader: UpdateDownloader?
    var downloadPanel: NSPanel?
    @objc func cancelDownload() {
        downloader?.cancel()
        downloader = nil
        downloadPanel?.close()
        downloadPanel = nil
    }
    func downloadAndInstall(_ info: UpdateInfo) {
        // 不能用 runModal 弹窗等下载：模态期间主队列回调被饿死，
        // 进度和完成回调永远送不到，界面一直卡在「准备下载」。
        // 改用非模态小面板，下载回调正常刷新。
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 170),
                            styleMask: [.titled], backing: .buffered, defer: false)
        panel.title = "正在下载更新…"
        panel.isReleasedWhenClosed = false
        panel.level = .floating
        let bar = NSProgressIndicator(frame: NSRect(x: 30, y: 80, width: 260, height: 16))
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        let label = NSTextField(labelWithString: "准备下载…")
        label.frame = NSRect(x: 30, y: 105, width: 260, height: 16)
        label.alignment = .center
        let hint = NSTextField(labelWithString: "下载完成后自动安装并重新打开。")
        hint.frame = NSRect(x: 30, y: 130, width: 260, height: 16)
        hint.alignment = .center
        hint.textColor = .secondaryLabelColor
        let cancel = NSButton(title: "取消", target: self, action: #selector(cancelDownload))
        cancel.frame = NSRect(x: 110, y: 25, width: 100, height: 32)
        cancel.bezelStyle = .rounded
        panel.contentView?.addSubview(hint)
        panel.contentView?.addSubview(label)
        panel.contentView?.addSubview(bar)
        panel.contentView?.addSubview(cancel)
        panel.center()
        downloadPanel = panel
        NSApp.activate(ignoringOtherApps: true)
        panel.makeKeyAndOrderFront(nil)
        downloader = UpdateDownloader(urls: info.downloads, progress: { value, done, total, speed in
            DispatchQueue.main.async {
                bar.doubleValue = value
                let mb = { (b: Int64) in String(format: "%.1f MB", Double(b) / 1_048_576) }
                label.stringValue = String(format: "%d%% · %@ / %@ · %@/s",
                                           Int(value * 100), mb(done), mb(total),
                                           mb(Int64(speed)))
            }
        }, completion: { [weak self] file in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.downloadPanel?.close()
                self.downloadPanel = nil
                self.downloader = nil
                guard let file else {
                    self.simpleAlert("下载更新失败", "几个下载通道都没成功，稍后再试。")
                    return
                }
                self.installUpdate(zip: file)
            }
        })
        downloader?.start()
    }
    func installUpdate(zip: URL) {
        let fm = FileManager.default
        let work = fm.temporaryDirectory.appendingPathComponent("HuangeBizhi-install", isDirectory: true)
        try? fm.removeItem(at: work)
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        func run(_ path: String, _ args: [String]) -> Bool {
            let p = Process()
            p.executableURL = URL(fileURLWithPath: path)
            p.arguments = args
            p.standardOutput = Pipe()
            p.standardError = Pipe()
            guard (try? p.run()) != nil else { return false }
            p.waitUntilExit()
            return p.terminationStatus == 0
        }
        guard run("/usr/bin/ditto", ["-x", "-k", zip.path, work.path]),
              let newApp = (try? fm.contentsOfDirectory(at: work, includingPropertiesForKeys: nil))?
                .first(where: { $0.pathExtension == "app" }) else {
            simpleAlert("安装更新失败", "更新包解不开，旧版还能继续用。")
            return
        }
        // 签名问题一并解决：清下载拦截标记 + 本地重新签名
        _ = run("/usr/bin/xattr", ["-cr", newApp.path])
        _ = run("/usr/bin/codesign", ["--force", "--deep", "--sign", "-", newApp.path])
        let current = URL(fileURLWithPath: Bundle.main.bundlePath)
        let dest = current.deletingLastPathComponent().appendingPathComponent("换个壁纸.app")
        let backup = work.appendingPathComponent("old.app")
        do {
            if fm.fileExists(atPath: dest.path) {
                try fm.moveItem(at: dest, to: backup)
            }
            try fm.moveItem(at: newApp, to: dest)
        } catch {
            // 失败把旧版放回去
            if !fm.fileExists(atPath: dest.path), fm.fileExists(atPath: backup.path) {
                try? fm.moveItem(at: backup, to: dest)
            }
            simpleAlert("安装更新失败", "替换软件失败（可能没权限写这个文件夹），旧版还能继续用。")
            return
        }
        NSWorkspace.shared.open(dest)
        NSApp.terminate(nil)
    }
    func simpleAlert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        alert.addButton(withTitle: "好")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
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

// MARK: - 软件内更新
// 更新通道：仓库根目录 update-notes.json（多通道镜像，国内优先 gh-proxy），
// 安装包放固定 Release latest。下载走软件自身网络不带下载拦截标记，
// 安装时再清隔离标记 + 本地重签名，不会再弹「已损坏」。
struct UpdateInfo {
    let version: String
    let notes: String
    let downloads: [String]
}

enum Updater {
    // 带时间戳绕开各通道缓存，否则会拿到旧版更新说明和旧下载通道
    static var noteURLs: [String] {
        let t = Int(Date().timeIntervalSince1970)
        return [
            "https://gh-proxy.com/https://raw.githubusercontent.com/Xiasiyu123/desktop-beautify/main/update-notes.json?t=\(t)",
            "https://cdn.jsdelivr.net/gh/Xiasiyu123/desktop-beautify@main/update-notes.json?t=\(t)",
            "https://raw.githubusercontent.com/Xiasiyu123/desktop-beautify/main/update-notes.json?t=\(t)",
        ]
    }
    static var currentVersion: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
    }
    static func isNewer(_ remote: String, than local: String) -> Bool {
        let r = remote.split(separator: ".").map { Int($0) ?? 0 }
        let l = local.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0..<max(r.count, l.count) {
            let rv = i < r.count ? r[i] : 0
            let lv = i < l.count ? l[i] : 0
            if rv != lv { return rv > lv }
        }
        return false
    }
    static func fetch(completion: @escaping (UpdateInfo?) -> Void) {
        fetch(from: noteURLs, completion: completion)
    }
    private static func fetch(from urls: [String], completion: @escaping (UpdateInfo?) -> Void) {
        guard let first = urls.first, let url = URL(string: first) else {
            completion(nil); return
        }
        var request = URLRequest(url: url)
        request.timeoutInterval = 15
        request.cachePolicy = .reloadIgnoringLocalCacheData
        URLSession.shared.dataTask(with: request) { data, _, _ in
            var info: UpdateInfo? = nil
            if let data,
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let version = obj["version"] as? String,
               let downloads = obj["downloads"] as? [String], !downloads.isEmpty {
                info = UpdateInfo(version: version,
                                  notes: obj["notes"] as? String ?? "",
                                  downloads: downloads)
            }
            DispatchQueue.main.async {
                if let info {
                    completion(info)
                } else {
                    fetch(from: Array(urls.dropFirst()), completion: completion)
                }
            }
        }.resume()
    }
}

final class UpdateDownloader: NSObject, URLSessionDownloadDelegate {
    // 多通道并行竞速：所有下载地址同时下，谁先下完用谁，其余取消。
    // 单通道排队时某个镜像慢就会一直卡在进度条开头。
    private var urls: [String]
    private var progress: (Double, Int64, Int64, Double) -> Void
    private var completion: (URL?) -> Void
    private var session: URLSession?
    private var finished = false
    private var failures = 0
    private var bestProgress: Double = 0
    private var startTime = Date()
    init(urls: [String], progress: @escaping (Double, Int64, Int64, Double) -> Void,
         completion: @escaping (URL?) -> Void) {
        self.urls = urls
        self.progress = progress
        self.completion = completion
    }
    func cancel() {
        finished = true
        session?.invalidateAndCancel()
        session = nil
    }
    func start() {
        let valid = urls.compactMap { URL(string: $0) }
        guard !valid.isEmpty else {
            completion(nil); return
        }
        urls = valid.map { $0.absoluteString }
        startTime = Date()
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: OperationQueue())
        self.session = session
        for url in valid {
            session.downloadTask(with: url).resume()
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64,
                    totalBytesExpectedToWrite: Int64) {
        guard !finished, totalBytesExpectedToWrite > 0 else { return }
        let value = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
        if value > bestProgress {
            bestProgress = value
            let elapsed = max(Date().timeIntervalSince(startTime), 0.1)
            progress(value, totalBytesWritten, totalBytesExpectedToWrite,
                     Double(totalBytesWritten) / elapsed)
        }
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didFinishDownloadingTo location: URL) {
        guard !finished else { return }
        // 校验真是 zip 包：有些镜像会返回一小段错误页面，冒充下载成功
        let size = (try? FileManager.default.attributesOfItem(atPath: location.path)[.size] as? NSNumber)??.int64Value ?? 0
        let head = (try? FileHandle(forReadingFrom: location).readData(ofLength: 2)) ?? Data()
        guard size > 100_000, head == Data([0x50, 0x4B]) else {
            registerFailure()
            return
        }
        finished = true
        let dest = FileManager.default.temporaryDirectory
            .appendingPathComponent("HuangeBizhi-update.zip")
        try? FileManager.default.removeItem(at: dest)
        do {
            try FileManager.default.moveItem(at: location, to: dest)
            session.invalidateAndCancel()
            self.session = nil
            completion(dest)
        } catch {
            finished = false
            registerFailure()
        }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    didCompleteWithError error: Error?) {
        if error != nil { registerFailure() }
    }
    private func registerFailure() {
        guard !finished else { return }
        failures += 1
        if failures >= urls.count {
            finished = true
            session?.invalidateAndCancel()
            session = nil
            completion(nil)
        }
    }
}
