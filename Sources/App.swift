import AppKit
import AVFoundation

// 换个壁纸：只做动态壁纸。贴壁层级借鉴开源项目 Gesso（MIT，zhanglun/gesso）。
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
    private var currentURL: URL?
    private var lastTime: Double = -1
    private var stallTicks = 0
    private var lastRestart = Date.distantPast
    private var nextPrerolled = false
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
        currentURL = url
        lastTime = -1
        stallTicks = 0
        nextPrerolled = false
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
        guard !pausedFlag, players.count == 2 else { return }
        let player = players[activeIndex]
        let now = CMTimeGetSeconds(player.currentTime())
        guard now.isFinite else { return }
        // 看门狗：没暂停却不动（静态壁纸）就拉起来；拉不起来就重建播放引擎
        if !crossfading {
            if player.rate == 0 {
                if durationSec == 0 || now < durationSec - 0.2 { player.play() }
            }
            if abs(now - lastTime) < 0.001 {
                stallTicks += 1
                if stallTicks > 60, Date().timeIntervalSince(lastRestart) > 10,
                   let url = currentURL {
                    lastRestart = Date()
                    stallTicks = 0
                    show(url: url)
                    return
                }
            } else {
                stallTicks = 0
            }
            lastTime = now
        }
        guard !crossfading, durationSec > 0 else { return }
        // 提前 3 秒预热下一个播放器，循环接力时首帧已就绪，不卡顿
        if durationSec - now <= fadeSec + 3, !nextPrerolled {
            nextPrerolled = true
            players[1 - activeIndex].preroll(atRate: 1) { _ in }
        }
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
        let oldLayer = playerLayers[oldIndex]
        // 下一层放在旧层下面先播起来，再把旧层淡出露出它。
        // 不能把没准备好首帧的播放层淡入盖在上面：那种层渲染出来是黑的，
        // 播完就会黑屏。旧层淡出时下面就算还没出帧，露出的也是首帧垫底图。
        nextLayer.removeFromSuperlayer()
        contentView?.layer?.insertSublayer(nextLayer, below: oldLayer)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        nextLayer.opacity = 1
        oldLayer.opacity = 1
        CATransaction.commit()
        nextPlayer.play()
        // 等新画面真正出帧再淡出旧画面，没出帧就淡出会露出静止首帧卡一会儿
        let deadline = Date().addingTimeInterval(fadeSec)
        func fadeOutOld() {
            guard gen == self.generation, self.players.count == 2 else { return }
            if !nextLayer.isReadyForDisplay, Date() < deadline {
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { fadeOutOld() }
                return
            }
            CATransaction.begin()
            CATransaction.setAnimationDuration(self.fadeSec)
        CATransaction.setCompletionBlock { [weak self] in
            guard let self = self, gen == self.generation, self.players.count == 2 else { return }
            let oldPlayer = self.players[oldIndex]
            oldPlayer.pause()
            oldPlayer.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                // 预热下一轮的首帧，轮到它播时立刻有画面
                oldPlayer.preroll(atRate: 1) { _ in }
            }
            self.activeIndex = nextIndex
            self.crossfading = false
            self.nextPrerolled = false
        }
            oldLayer.opacity = 0
            CATransaction.commit()
        }
        fadeOutOld()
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
        windows.forEach { $0.show(url: url) }
        setAllPaused(paused)
        syncSystemDesktopPicture(url)
    }
    // 把系统桌面图片同步成壁纸首帧：切换应用/桌面时系统会先露出桌面图片，
    // 同步成首帧后露出的和视频画面一致，不再闪黑屏（借鉴 MotionWall 的做法）。
    func syncSystemDesktopPicture(_ url: URL) {
        let ext = url.pathExtension.lowercased()
        if ["mp4","mov","m4v"].contains(ext) {
            let asset = AVURLAsset(url: url)
            let generator = AVAssetImageGenerator(asset: asset)
            generator.appliesPreferredTrackTransform = true
            generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { _, image, _, _, _ in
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
            try? NSWorkspace.shared.setDesktopImageURL(url, for: screen, options: [:])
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
    func downloadAndInstall(_ info: UpdateInfo) {
        let alert = NSAlert()
        alert.messageText = "正在下载更新…"
        alert.informativeText = "下载完成后自动安装并重新打开。"
        let bar = NSProgressIndicator(frame: NSRect(x: 0, y: 0, width: 260, height: 16))
        bar.isIndeterminate = false
        bar.minValue = 0
        bar.maxValue = 1
        let label = NSTextField(labelWithString: "准备下载…")
        label.frame = NSRect(x: 0, y: 22, width: 260, height: 16)
        label.alignment = .center
        let box = NSView(frame: NSRect(x: 0, y: 0, width: 260, height: 42))
        box.addSubview(bar)
        box.addSubview(label)
        alert.accessoryView = box
        alert.addButton(withTitle: "取消")
        NSApp.activate(ignoringOtherApps: true)
        // 先开始下载再弹窗，弹窗期间进度条照常刷新
        downloader = UpdateDownloader(urls: info.downloads, progress: { value, done, total, speed in
            bar.doubleValue = value
            let mb = { (b: Int64) in String(format: "%.1f MB", Double(b) / 1_048_576) }
            label.stringValue = String(format: "%d%% · %@ / %@ · %@/s",
                                       Int(value * 100), mb(done), mb(total),
                                       mb(Int64(speed)))
        }, completion: { [weak self] file in
            NSApp.stopModal()
            guard let self = self else { return }
            self.downloader = nil
            guard let file else {
                self.simpleAlert("下载更新失败", "几个下载通道都没成功，稍后再试。")
                return
            }
            self.installUpdate(zip: file)
        })
        downloader?.start()
        _ = alert.runModal()
        // 点了取消且下载还没完成：停掉
        if let downloader = downloader {
            downloader.cancel()
            self.downloader = nil
        }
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
    static let noteURLs = [
        "https://gh-proxy.com/https://raw.githubusercontent.com/Xiasiyu123/desktop-beautify/main/update-notes.json",
        "https://cdn.jsdelivr.net/gh/Xiasiyu123/desktop-beautify@main/update-notes.json",
        "https://raw.githubusercontent.com/Xiasiyu123/desktop-beautify/main/update-notes.json",
    ]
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
        let session = URLSession(configuration: .default, delegate: self, delegateQueue: .main)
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
