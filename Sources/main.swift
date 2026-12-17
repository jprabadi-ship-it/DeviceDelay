import AppKit
import CoreAudio
import ServiceManagement

// MARK: - 設定

/// 機器ごとの設定。UserDefaults に辞書で残す（devices = [UID: [on, delay, volume]]）
struct DeviceSetting {
    var on = false
    var delayMs = 0
    var volume = 100
}

final class Settings {
    static let shared = Settings()
    private let d = UserDefaults.standard

    var enabled: Bool {
        get { d.object(forKey: "enabled") as? Bool ?? true }
        set { d.set(newValue, forKey: "enabled") }
    }

    /// システム音だけを鳴らす機器の UID。nil なら分けない
    var systemUID: String? {
        get { d.string(forKey: "systemSoundDevice") }
        set { d.set(newValue, forKey: "systemSoundDevice") }
    }

    func device(_ uid: String) -> DeviceSetting {
        guard let all = d.dictionary(forKey: "devices"), let v = all[uid] as? [String: Any] else { return DeviceSetting() }
        return DeviceSetting(on: v["on"] as? Bool ?? false,
                             delayMs: min(Int(DelayEngine.maxDelayMs), max(0, v["delay"] as? Int ?? 0)),
                             volume: min(100, max(0, v["volume"] as? Int ?? 100)))
    }

    func set(_ uid: String, _ s: DeviceSetting) {
        var all = d.dictionary(forKey: "devices") ?? [:]
        all[uid] = ["on": s.on, "delay": s.delayMs, "volume": s.volume]
        d.set(all, forKey: "devices")
    }
}

// MARK: - ホイールで動くスライダー

/// ポインタを載せてホイールを回すと値が変わる。上へ回すと増える（「ナチュラルなスクロール」の設定によらない）
final class WheelSlider: NSSlider {
    /// ホイール1目盛りで動く量。速く回すとその分多く動く
    var wheelStep: Double = 1
    private var rest: Double = 0

    override func scrollWheel(with event: NSEvent) {
        var d = Double(event.scrollingDeltaY)
        if event.isDirectionInvertedFromDevice { d = -d }
        guard d != 0 else { return }
        let move: Double
        if event.hasPreciseScrollingDeltas {
            // トラックパッドなどは細かい量で届くので、ためてから動かす
            if event.phase == .began || rest * d < 0 { rest = 0 }
            rest += d / 4
            move = rest.rounded(.towardZero)
            rest -= move
        } else {
            move = (d < 0 ? -1 : 1) * max(1, abs(d).rounded())
        }
        guard move != 0 else { return }
        let v = min(maxValue, max(minValue, doubleValue.rounded() + move * wheelStep))
        guard v != doubleValue else { return }
        doubleValue = v
        sendAction(action, to: target)
    }
}

// MARK: - メニューの中の機器1台ぶんの行

final class DeviceRow: NSView {
    static let width: CGFloat = 330
    private let uid: String
    private var setting: DeviceSetting
    private let onChange: (DeviceSetting, _ toggled: Bool) -> Void
    private let check: NSButton
    private let valueLabel = NSTextField(labelWithString: "")
    private let stepper = NSStepper()
    let delaySlider = WheelSlider()
    let volumeSlider = WheelSlider()
    private let volumeLabel = NSTextField(labelWithString: "")

    init(device: OutputDevice, setting: DeviceSetting, isDefault: Bool, isSystem: Bool, onChange: @escaping (DeviceSetting, Bool) -> Void) {
        uid = device.uid
        self.setting = setting
        self.onChange = onChange
        check = NSButton(checkboxWithTitle: device.name + (isDefault ? "（既定）" : "") + (isSystem ? "（システム音）" : ""), target: nil, action: nil)
        // チェックが無くても、システム音を鳴らす機器なら遅延と音量を出す
        let open = setting.on || isSystem
        let h: CGFloat = open ? 76 : 26
        super.init(frame: NSRect(x: 0, y: 0, width: Self.width, height: h))

        check.state = setting.on ? .on : .off
        check.target = self; check.action = #selector(toggled)
        check.lineBreakMode = .byTruncatingTail
        check.frame = NSRect(x: 14, y: h - 23, width: open ? 200 : Self.width - 28, height: 20)
        addSubview(check)
        guard open else { return }

        valueLabel.alignment = .right
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        valueLabel.frame = NSRect(x: 216, y: h - 22, width: 74, height: 17)
        addSubview(valueLabel)

        stepper.minValue = 0; stepper.maxValue = DelayEngine.maxDelayMs; stepper.increment = 1
        stepper.valueWraps = false; stepper.autorepeat = true
        stepper.controlSize = .small
        stepper.target = self; stepper.action = #selector(stepped)
        stepper.frame = NSRect(x: 294, y: h - 26, width: 19, height: 24)
        addSubview(stepper)

        addLabel("遅延", y: 29)
        delaySlider.minValue = 0; delaySlider.maxValue = DelayEngine.maxDelayMs
        delaySlider.isContinuous = true; delaySlider.controlSize = .small
        delaySlider.target = self; delaySlider.action = #selector(delaySlid)
        delaySlider.frame = NSRect(x: 68, y: 27, width: 246, height: 20)
        addSubview(delaySlider)

        addLabel("音量", y: 7)
        volumeSlider.minValue = 0; volumeSlider.maxValue = 100
        volumeSlider.wheelStep = 2
        volumeSlider.isContinuous = true; volumeSlider.controlSize = .small
        volumeSlider.target = self; volumeSlider.action = #selector(volumeSlid)
        volumeSlider.frame = NSRect(x: 68, y: 5, width: 200, height: 20)
        addSubview(volumeSlider)
        volumeLabel.alignment = .right
        volumeLabel.font = .monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        volumeLabel.textColor = .secondaryLabelColor
        volumeLabel.frame = NSRect(x: 270, y: 7, width: 44, height: 15)
        addSubview(volumeLabel)
        refresh()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func addLabel(_ text: String, y: CGFloat) {
        let l = NSTextField(labelWithString: text)
        l.font = .systemFont(ofSize: 11)
        l.textColor = .secondaryLabelColor
        l.frame = NSRect(x: 34, y: y, width: 32, height: 15)
        addSubview(l)
    }

    private func refresh() {
        valueLabel.stringValue = "\(setting.delayMs) ms"
        stepper.integerValue = setting.delayMs
        delaySlider.integerValue = setting.delayMs
        volumeSlider.integerValue = setting.volume
        volumeLabel.stringValue = "\(setting.volume)%"
    }

    @objc private func toggled() { setting.on = check.state == .on; onChange(setting, true) }
    @objc private func stepped() { setting.delayMs = stepper.integerValue; refresh(); onChange(setting, false) }
    @objc private func delaySlid() { setting.delayMs = Int(delaySlider.doubleValue.rounded()); refresh(); onChange(setting, false) }
    @objc private func volumeSlid() { setting.volume = Int(volumeSlider.doubleValue.rounded()); refresh(); onChange(setting, false) }
}

// MARK: - 製品の情報

enum Product {
    static let slug = "devicedelay"
    static let page = URL(string: "https://devicedelay.gigowat.com/")!
    static var version: String { Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "?" }
}

// MARK: - 本体

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let settings = Settings.shared
    private let engine = DelayEngine()
    private var statusItem: NSStatusItem!
    private let menu = NSMenu()
    private var statusLine = NSMenuItem()
    private var timer: Timer?
    private var pendingSync: DispatchWorkItem?
    private var requesting = false
    private var notice: String?
    private var tripNotice: String?
    private var lastStart = Date.distantPast
    private var lastIOCount = 0
    private var stalledSince: Date?
    private var statsTick = 0

    func applicationDidFinishLaunching(_ note: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let img = NSImage(systemSymbolName: "timer", accessibilityDescription: "DeviceDelay") {
            img.isTemplate = true
            statusItem.button?.image = img
        } else {
            statusItem.button?.title = "Delay"
        }
        menu.delegate = self
        menu.autoenablesItems = false
        statusItem.menu = menu

        // 機器の抜き差しを見張る。自分の集約デバイスの作り直しでも通知が来るので、少し待ってまとめて処理する
        var a = CA.addr(kAudioHardwarePropertyDevices)
        AudioObjectAddPropertyListenerBlock(CA.system, &a, .main) { [weak self] _, _ in self?.scheduleSync() }
        // 鳴らし直し役のプロセス（SoundSource）が現れたり消えたりしたら、タップを作り直す
        var pa = CA.addr(kAudioHardwarePropertyProcessObjectList)
        AudioObjectAddPropertyListenerBlock(CA.system, &pa, .main) { [weak self] _, _ in
            guard let self, self.engine.running else { return }
            let sysChanged = self.engine.systemUID != nil && CA.systemSoundProcesses() != self.engine.systemProcs
            guard sysChanged || SoundSource.relayProcesses() != self.engine.relays else { return }
            self.scheduleSync()
        }
        for n in [NSWorkspace.didLaunchApplicationNotification, NSWorkspace.didTerminateApplicationNotification] {
            NSWorkspace.shared.notificationCenter.addObserver(forName: n, object: nil, queue: .main) { [weak self] note in
                let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                if app?.bundleIdentifier == SoundSource.bundleID { self?.scheduleSync(force: true, after: 1) }
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.scheduleSync(force: true, after: 2)
        }
        let t = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in self?.tick() }
        RunLoop.main.add(t, forMode: .common)
        timer = t
        if CommandLine.arguments.contains("--menutest") { runMenuTest() }
        logLine("起動 \(Product.version)")
        sync()
        // 新しい版の確認（gigowat の Mac アプリ共通の部品。原本は ~/総合/GigowatUpdater、写しを直接直さない）
        UserDefaults.standard.register(defaults: ["checkUpdates": true])
        if UserDefaults.standard.bool(forKey: "checkUpdates") { GigowatUpdater.shared.checkOnLaunch(slug: Product.slug) }
    }

    func applicationWillTerminate(_ note: Notification) { engine.stop() }

    // MARK: 音の処理との同期

    private func scheduleSync(force: Bool = false, after: Double = 0.5) {
        pendingSync?.cancel()
        let w = DispatchWorkItem { [weak self] in self?.sync(force: force) }
        pendingSync = w
        DispatchQueue.main.asyncAfter(deadline: .now() + after, execute: w)
    }

    /// 鳴らす対象（つながっていてチェックの入った機器）
    private func wanted() -> [OutputDevice] {
        CA.outputDevices().filter { settings.device($0.uid).on }
    }

    /// システム音を鳴らす機器（つながっているときだけ）
    private func systemTarget() -> OutputDevice? {
        guard let uid = settings.systemUID else { return nil }
        return CA.outputDevices().first { $0.uid == uid }
    }

    private func withSystem(_ devs: [OutputDevice]) -> [OutputDevice] {
        guard let s = systemTarget(), !devs.contains(s) else { return devs }
        return devs + [s]
    }

    private func sync(force: Bool = false) {
        defer { updateIcon() }
        let devs = wanted()
        guard settings.enabled, !devs.isEmpty else { engine.stop(); notice = nil; return }

        switch CapturePermission.state() {
        case .denied:
            engine.stop()
            notice = "システム設定 ›「システムオーディオ録音」で許可が必要です"
            return
        case .unknown:
            guard !requesting else { return }
            requesting = true
            notice = "許可を待っています"
            CapturePermission.request { [weak self] _ in
                self?.requesting = false
                self?.sync()
            }
            return
        case .granted, .unavailable:
            break
        }

        // SoundSource が動いているのに除外されていないと、音が回る。始めない
        if SoundSource.isRunning, !SoundSource.excludesSelf() {
            engine.stop()
            notice = "SoundSource の設定 ›「除外するアプリケーション」に DeviceDelay を追加してください"
            return
        }
        let relays = SoundSource.relayProcesses()
        let uids = devs.map(\.uid)
        let sys = systemTarget()
        let sysProcs = sys == nil ? [] : CA.systemSoundProcesses()
        if force || !engine.running || engine.uids != uids || engine.relays != relays
            || engine.systemUID != sys?.uid || engine.systemProcs != sysProcs {
            let all = withSystem(devs)
            let gains = currentGains(all)
            var initial: [String: (Double, Float)] = [:]
            for d in all { initial[d.uid] = (Double(settings.device(d.uid).delayMs), gains[d.uid] ?? 1) }
            lastStart = Date()
            stalledSince = nil
            if engine.start(uids: uids, relays: relays, systemUID: sys?.uid, systemProcs: sysProcs, initial: initial) {
                notice = nil
            } else {
                notice = "開始できません: \(engine.lastError ?? "?")"
            }
        }
        pushParams(devs)
    }

    /// 音量キーは既定の出力の音量を変える。元の音は消しているので、その音量をこちらの倍率として写す。
    /// 既定の出力そのものが対象なら、その機器は自分の音量がそのまま効くので写さない
    private func currentGains(_ devs: [OutputDevice]) -> [String: Float] {
        let def = CA.defaultOutput()
        let master: Float = def.flatMap { CA.outputVolume($0) }.map { $0 * $0 } ?? 1
        var out: [String: Float] = [:]
        for d in devs {
            let v = Float(settings.device(d.uid).volume) / 100
            // システム音だけの機器には写さない（警告音の大きさは macOS の側で別に決まっている）
            let systemOnly = d.uid == settings.systemUID && !settings.device(d.uid).on
            out[d.uid] = v * v * (d.id == def || systemOnly ? 1 : master)
        }
        return out
    }

    private func pushParams(_ devs: [OutputDevice]? = nil) {
        guard engine.running else { return }
        let devs = withSystem(devs ?? wanted())
        let gains = currentGains(devs)
        for d in devs {
            engine.set(uid: d.uid, delayMs: Double(settings.device(d.uid).delayMs), gain: gains[d.uid] ?? 1)
        }
    }

    private func tick() {
        guard settings.enabled else { return }
        if engine.running, let ctx = engine.ring {
            if engine.tripped {
                // 音が回り始めたのを音の処理が見つけて無音にした。こちらも止めて、勝手には再開しない
                logLine("受けた音が異常に大きい（回り込み）ので止めました")
                engine.stop()
                settings.enabled = false
                notice = nil
                tripNotice = "音が回り込んだので止めました。ほかの音声ルーティングアプリとの組み合わせを確認してください"
                updateIcon()
                return
            }
            pushParams()
            // サンプルレートを途中で変えられたら、遅延のサンプル数が合わなくなるので作り直す
            if engine.ratesChanged { logLine("サンプルレートが変わったので作り直します"); sync(force: true); return }
            // 音の処理が呼ばれなくなっていたら作り直す（やり直しは5秒以上あける）
            // 見るのは出力側。受け取り側は、何も再生されていなければ止まっているのがふつう
            let outCount = engine.units.map(\.ioCount).min() ?? 0
            if outCount == lastIOCount {
                if stalledSince == nil { stalledSince = Date() }
                if let s = stalledSince, Date().timeIntervalSince(s) > 2, Date().timeIntervalSince(lastStart) > 5 {
                    logLine("音の処理が止まっているので作り直します")
                    sync(force: true)
                }
            } else {
                stalledSince = nil
                lastIOCount = outCount
            }
            statsTick += 1
            if statsTick % 20 == 0, UserDefaults.standard.bool(forKey: "debugStats") {
                let us = engine.units
                logLine("stats in io=\(ctx.ioCount) peak=\(ctx.inPeak) システム音peak=\(engine.systemPeak) | "
                    + us.map { "\($0.uid.suffix(12)) io=\($0.ioCount) peak=\(String(format: "%.3f", $0.outPeak)) 遅延=\(Int($0.curDelay * 1000))ms gain=\(String(format: "%.2f", $0.curGain)) 読み損ね=\($0.underruns) 個数=\($0.lastFrames) とび最大=\(String(format: "%.2f", $0.maxJump)) とび回数=\($0.jumps) 間に合わず=\($0.overloads)" }.joined(separator: " | "))
                ctx.inPeak = 0; engine.systemPeak = 0
                for u in us { u.outPeak = 0; u.maxJump = 0 }
            }
        } else if !requesting, Date().timeIntervalSince(lastStart) > 10, !wanted().isEmpty {
            sync()
        }
    }

    private func updateIcon() {
        statusItem.button?.appearsDisabled = !engine.running
        statusItem.button?.toolTip = statusText()
    }

    private func statusText() -> String {
        if !settings.enabled { return tripNotice ?? "オフ（音はふつうに出ます）" }
        if let n = notice { return n }
        if engine.running {
            let khz = engine.rate / 1000
            let r = khz == khz.rounded() ? String(format: "%.0f", khz) : String(format: "%.1f", khz)
            let ng = engine.failed.isEmpty ? "" : "（\(engine.failed.count)台は始められません）"
            return "動作中: \(engine.uids.count)台へ出力\(engine.systemUID == nil ? "" : "＋システム音")・\(r) kHz\(ng)"
        }
        return "出力する機器にチェックを入れてください"
    }

    // MARK: メニュー

    /// 検査用（--menutest）: メニューを開き、スライダーの画面上の位置と値を記録し続ける（約10秒で閉じる）。見た目も画像に残す
    private func runMenuTest() {
        var n = 0
        let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] t in
            guard let self else { return }
            let rows = self.menu.items.compactMap { $0.view as? DeviceRow }.filter { $0.delaySlider.superview != nil }
            guard let r = rows.last, let w = r.window, let top = NSScreen.screens.first?.frame.maxY else { return }
            func at(_ v: NSView) -> String {
                let p = w.convertPoint(toScreen: v.convert(NSPoint(x: v.bounds.midX, y: v.bounds.midY), to: nil))
                return "\(Int(p.x)),\(Int(top - p.y))"
            }
            logLine("menutest: 遅延=\(r.delaySlider.integerValue)@\(at(r.delaySlider)) 音量=\(r.volumeSlider.integerValue)@\(at(r.volumeSlider))")
            if n == 0, let cv = w.contentView, let rep = cv.bitmapImageRepForCachingDisplay(in: cv.bounds) {
                cv.cacheDisplay(in: cv.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: NSTemporaryDirectory() + "devicedelay-menu.png"))
            }
            n += 1
            if n > 33 { t.invalidate(); self.menu.cancelTracking() }
        }
        RunLoop.main.add(t, forMode: .common)
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { self.statusItem.button?.performClick(nil) }
    }

    func menuNeedsUpdate(_ menu: NSMenu) { rebuildMenu() }

    private func rebuildMenu() {
        menu.removeAllItems()
        let on = NSMenuItem(title: "ディレイを有効にする", action: #selector(toggleEnabled), keyEquivalent: "")
        on.target = self
        on.state = settings.enabled ? .on : .off
        menu.addItem(on)
        statusLine = NSMenuItem(title: statusText(), action: nil, keyEquivalent: "")
        statusLine.isEnabled = false
        menu.addItem(statusLine)
        menu.addItem(.separator())

        let def = CA.defaultOutput()
        let devs = CA.outputDevices()
        if devs.isEmpty {
            let none = NSMenuItem(title: "出力機器がありません", action: nil, keyEquivalent: "")
            none.isEnabled = false
            menu.addItem(none)
        }
        for d in devs {
            let item = NSMenuItem()
            item.view = row(for: d, isDefault: d.id == def, item: item)
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let sysItem = NSMenuItem(title: "システム音を鳴らす機器", action: nil, keyEquivalent: "")
        let sub = NSMenu()
        let same = NSMenuItem(title: "分けない（チェックした全機器）", action: #selector(chooseSystem(_:)), keyEquivalent: "")
        same.target = self
        same.state = settings.systemUID == nil ? .on : .off
        sub.addItem(same)
        sub.addItem(.separator())
        for d in devs {
            let i = NSMenuItem(title: d.name, action: #selector(chooseSystem(_:)), keyEquivalent: "")
            i.target = self
            i.representedObject = d.uid
            i.state = d.uid == settings.systemUID ? .on : .off
            sub.addItem(i)
        }
        sysItem.submenu = sub
        menu.addItem(sysItem)
        let reset = NSMenuItem(title: "遅延をすべて 0 ms に戻す", action: #selector(resetDelays), keyEquivalent: "")
        reset.target = self
        menu.addItem(reset)
        let login = NSMenuItem(title: "ログイン時に起動", action: #selector(toggleLogin), keyEquivalent: "")
        login.target = self
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(login)
        menu.addItem(.separator())
        let upd = NSMenuItem(title: "起動時に新しい版を確認する", action: #selector(toggleUpdates), keyEquivalent: "")
        upd.target = self
        upd.state = UserDefaults.standard.bool(forKey: "checkUpdates") ? .on : .off
        menu.addItem(upd)
        let check = NSMenuItem(title: "新しい版を確認…", action: #selector(checkNow), keyEquivalent: "")
        check.target = self
        menu.addItem(check)
        let about = NSMenuItem(title: "DeviceDelay について（版 \(Product.version)）", action: #selector(openPage), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "DeviceDelay を終了", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.addItem(quit)
    }

    private func row(for d: OutputDevice, isDefault: Bool, item: NSMenuItem) -> DeviceRow {
        DeviceRow(device: d, setting: settings.device(d.uid), isDefault: isDefault, isSystem: d.uid == settings.systemUID) { [weak self, weak item] s, toggled in
            guard let self else { return }
            self.settings.set(d.uid, s)
            if toggled {
                self.sync()
                // チェックで行の高さが変わるので、行を作り直して差し替える
                if let item { item.view = self.row(for: d, isDefault: isDefault, item: item) }
                self.statusLine.title = self.statusText()
            } else {
                self.pushParams()
            }
        }
    }

    @objc private func toggleEnabled() {
        settings.enabled.toggle()
        tripNotice = nil
        sync()
    }

    @objc private func chooseSystem(_ item: NSMenuItem) {
        settings.systemUID = item.representedObject as? String
        sync()
    }

    @objc private func resetDelays() {
        for d in CA.outputDevices() {
            var s = settings.device(d.uid)
            s.delayMs = 0
            settings.set(d.uid, s)
        }
        pushParams()
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch {
            logLine("ログイン項目の切り替えに失敗: \(error)")
        }
    }

    @objc private func toggleUpdates() {
        UserDefaults.standard.set(!UserDefaults.standard.bool(forKey: "checkUpdates"), forKey: "checkUpdates")
    }
    @MainActor @objc private func checkNow() { GigowatUpdater.shared.checkNow(slug: Product.slug) }
    @objc private func openPage() { NSWorkspace.shared.open(Product.page) }
}

// MARK: - 音の処理だけの試験（--unittest）。音は鳴らさない

func runUnitTest() -> Int32 {
    let rate = 48000.0, block = 512, base = 0.05
    let ring = SharedRing(rate: rate)
    // A: 48kHz・左右が交互、B: 96kHz・左右が別バッファ、C: 48kHz・モノラル
    let a = OutputUnit(uid: "A", rate: 48000, base: base, delay: 0, gain: 1)
    let b = OutputUnit(uid: "B", rate: 96000, base: base, delay: 0.010, gain: 1)
    let c = OutputUnit(uid: "C", rate: 48000, base: base, delay: 0.100, gain: 1)
    let t0: UInt64 = 1_000_000_000
    func ticks(_ sec: Double) -> UInt64 { t0 + UInt64((sec / HostClock.ticksToSec).rounded()) }
    func stamp(_ sec: Double) -> AudioTimeStamp {
        var t = AudioTimeStamp(); t.mHostTime = ticks(sec); t.mFlags = .hostTimeValid; return t
    }
    func makeList(_ channels: [Int], frames: Int) -> UnsafeMutableAudioBufferListPointer {
        let l = AudioBufferList.allocate(maximumBuffers: channels.count)
        for (i, ch) in channels.enumerated() {
            let p = UnsafeMutablePointer<Float>.allocate(capacity: frames * ch)
            p.initialize(repeating: 0, count: frames * ch)
            l[i] = AudioBuffer(mNumberChannels: UInt32(ch), mDataByteSize: UInt32(frames * ch * 4), mData: p)
        }
        return l
    }
    func f(_ l: UnsafeMutableAudioBufferListPointer, _ i: Int) -> UnsafeMutablePointer<Float> { l[i].mData!.assumingMemoryBound(to: Float.self) }
    let input = makeList([2, 2], frames: block)       // 前がマイク、最後がタップ
    let outA = makeList([2], frames: block), outB = makeList([1, 1], frames: block * 2), outC = makeList([1], frames: block)

    var best: [String: (Int, Float)] = [:]
    func note(_ k: String, _ idx: Int, _ v: Float) { if abs(v) > abs(best[k]?.1 ?? 0) { best[k] = (idx, v) } }
    for m in 0..<24 {
        let sec = Double(m * block) / rate
        for i in 0..<block * 2 { f(input, 0)[i] = 0.9; f(input, 1)[i] = 0 }   // マイク側の音は使われないはず
        if m == 1 { f(input, 1)[(1000 - block) * 2] = 1.0; f(input, 1)[(1000 - block) * 2 + 1] = 0.5 }   // 通しで1000番目
        var ti = stamp(sec)
        ring.consume(UnsafePointer(input.unsafePointer), time: &ti, channels: 2, interleaved: true)
        if m == 20 { c.targetDelay = 0.02 }   // 途中で遅延を変えても落ちないこと
        var to = stamp(sec)
        a.render(outA.unsafeMutablePointer, time: &to, ring: ring)
        b.render(outB.unsafeMutablePointer, time: &to, ring: ring)
        c.render(outC.unsafeMutablePointer, time: &to, ring: ring)
        for n in 0..<block {
            note("A.L", m * block + n, f(outA, 0)[n * 2]); note("A.R", m * block + n, f(outA, 0)[n * 2 + 1])
            note("C", m * block + n, f(outC, 0)[n])
        }
        for n in 0..<block * 2 { note("B.L", m * block * 2 + n, f(outB, 0)[n]); note("B.R", m * block * 2 + n, f(outB, 1)[n]) }
    }
    // 1000番目の音は「受けた時刻＋基本の遅れ＋遅延」に鳴る。位置はその機器のサンプル数で数える
    let expect: [(String, Int, Float)] = [("A.L", 1000 + 2400, 1), ("A.R", 1000 + 2400, 0.5),
                                          ("B.L", 2000 + 5760, 1), ("B.R", 2000 + 5760, 0.5), ("C", 1000 + 7200, 0.75)]
    var ok = true
    for (k, t, v) in expect {
        let got = best[k] ?? (-1, 0)
        let pass = abs(got.0 - t) <= 1 && abs(got.1 - v) < 0.03
        ok = ok && pass
        print("\(pass ? "OK  " : "NG  ")\(k): 位置 \(got.0)（期待 \(t)）, 値 \(got.1)（期待 \(v)）")
    }
    // ホイール: 上へ1で +1、速く5で +5、下へ1で -1、端で止まる
    do {
        _ = NSApplication.shared   // 通知（sendAction）は NSApplication が無いと届かない
        final class Sink: NSObject { var n = 0; @objc func hit() { n += 1 } }
        let sink = Sink(), w = WheelSlider()
        w.minValue = 0; w.maxValue = 1000; w.doubleValue = 60
        w.target = sink; w.action = #selector(Sink.hit)
        var got: [Int] = []
        for d in [Int32(1), 5, -1, -100] {
            if let e = CGEvent(scrollWheelEvent2Source: nil, units: .line, wheelCount: 1, wheel1: d, wheel2: 0, wheel3: 0), let ns = NSEvent(cgEvent: e) { w.scrollWheel(with: ns) }
            got.append(w.integerValue)
        }
        let pass = got == [61, 66, 65, 0] && sink.n == 4
        ok = ok && pass
        print("\(pass ? "OK  " : "NG  ")ホイール: \(got)（期待 [61, 66, 65, 0]）, 通知 \(sink.n) 回（期待 4）")
    }
    // 再生が2秒止まってから再開しても、止まる前の音がもう一度鳴らないこと
    do {
        let r2 = SharedRing(rate: rate)
        let u = OutputUnit(uid: "D", rate: rate, base: base, delay: 0.5, gain: 1)
        var stale: Float = 0, fresh: Float = 0
        for m in 0..<400 {
            let sec = Double(m * block) / rate
            var t = stamp(sec)
            if m < 100 || m >= 290 {
                let v: Float = m < 100 ? 0.5 : 0.25
                for i in 0..<block * 2 { f(input, 1)[i] = v }
                r2.consume(UnsafePointer(input.unsafePointer), time: &t, channels: 2, interleaved: true)
            }
            u.render(outA.unsafeMutablePointer, time: &t, ring: r2)
            for n in 0..<block {
                let y = f(outA, 0)[n * 2], at = m * block + n, resume = 290 * block
                if at >= resume, at < resume + Int(0.54 * rate) { stale = max(stale, abs(y)) }
                if at > resume + Int(0.56 * rate) { fresh = max(fresh, abs(y)) }
            }
        }
        let pass = stale < 0.001 && abs(fresh - 0.25) < 0.01
        ok = ok && pass
        print("\(pass ? "OK  " : "NG  ")再開: 前の音の残り \(stale)（期待 0）, 新しい音 \(fresh)（期待 0.25）")
    }
    // 安全装置: 異常に大きい音が入ったら、その回から何も鳴らさない
    for i in 0..<block * 2 { f(input, 1)[i] = 0.5 }
    f(input, 1)[100] = 3.0
    var ti = stamp(Double(24 * block) / rate)
    ring.consume(UnsafePointer(input.unsafePointer), time: &ti, channels: 2, interleaved: true)
    a.render(outA.unsafeMutablePointer, time: &ti, ring: ring)
    var silent = true
    for i in 0..<block * 2 where f(outA, 0)[i] != 0 { silent = false }
    let tripOK = ring.tripped && silent
    ok = ok && tripOK
    print("\(tripOK ? "OK  " : "NG  ")安全装置: 3.0 の音で止まり、その後は無音（tripped=\(ring.tripped), 無音=\(silent)）")
    print(ok ? "すべて通過" : "失敗あり")
    return ok ? 0 : 1
}

// MARK: - 入口

if CommandLine.arguments.contains("--unittest") { exit(runUnitTest()) }
if let i = CommandLine.arguments.firstIndex(of: "--probe"), i + 1 < CommandLine.arguments.count {
    let uid = CommandLine.arguments[i + 1], muted = CommandLine.arguments.contains("--muted")
    if CommandLine.arguments.contains("--asapp") {
        // 本番と同じく、常駐アプリとして動いている状態で検査する
        DispatchQueue.global().async {
            sleep(2)
            if #available(macOS 14.2, *) { runProbe(outUID: uid, muted: muted) }
            exit(0)
        }
        let a = NSApplication.shared
        a.setActivationPolicy(.accessory)
        a.run()
    }
    if #available(macOS 14.2, *) { runProbe(outUID: uid, muted: muted) }
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--tone"), i + 1 < CommandLine.arguments.count {
    let ar = CommandLine.arguments
    runTone(uid: ar[i + 1], tap: ar.firstIndex(of: "--tap").map { ar[$0 + 1] }, auhal: ar.contains("--auhal"))
    exit(0)
}
if CommandLine.arguments.contains("--list") {
    // 出力機器の一覧（defaults で設定を書くときの UID を調べる用）
    let def = CA.defaultOutput()
    for d in CA.outputDevices() {
        let busy = CA.uint32(d.id, kAudioDevicePropertyDeviceIsRunningSomewhere) ?? 0
        let rate = CA.float64(d.id, kAudioDevicePropertyNominalSampleRate) ?? 0
        let vol = CA.outputVolume(d.id).map { String(format: "%.2f", $0) } ?? "なし"
        print("\(d.id == def ? "*" : " ") \(d.name)\tuid=\(d.uid)\t\(d.channels)ch 並び=\(CA.layout(d.id, kAudioObjectPropertyScopeOutput)) \(Int(rate))Hz 音量=\(vol) 使用中=\(busy)")
    }
    exit(0)
}

if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).count > 1 {
    exit(0)   // もう動いている
}
let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
