import AudioToolbox
import CoreAudio
import Foundation
import os

/// Mac の時計（mach の刻み）と秒の変換
enum HostClock {
    static let ticksToSec: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom) / 1e9
    }()
}

/// タップで受けた音をためておく輪。書くのはタップの処理だけ、読むのは各出力機器の処理。
/// 「Mac の時計のこの時刻に受けたのは何番目の音か」も覚えておき、出力側はそこから読む位置を決める。
/// 出力機器を1つの集約デバイスにまとめない（HDMI の機器を1台入れただけで全部が無音になった）ための作り
final class SharedRing {
    static let tripLevel: Float = 2.5
    let rate: Double
    let cap: Int
    let mask: Int
    let bufL: UnsafeMutablePointer<Float>
    let bufR: UnsafeMutablePointer<Float>
    private let lock = os_unfair_lock_t.allocate(capacity: 1)
    private var written = 0
    private var t0: UInt64 = 0
    private var w0: Double = 0
    private var valid = false
    // 動いているかの確認用
    var ioCount = 0
    var inPeak: Float = 0
    /// 受けた音が異常に大きい（出した音がまた入ってきて回っている）と分かったら立てる。立ったあとは何も鳴らさない
    var tripped = false

    init(rate: Double) {
        self.rate = rate
        var c = 1
        while Double(c) < rate * (DelayEngine.maxDelayMs / 1000 + 0.8) { c <<= 1 }
        cap = c; mask = c - 1
        bufL = .allocate(capacity: c); bufL.initialize(repeating: 0, count: c)
        bufR = .allocate(capacity: c); bufR.initialize(repeating: 0, count: c)
        lock.initialize(to: os_unfair_lock())
    }

    deinit { bufL.deallocate(); bufR.deallocate(); lock.deallocate() }

    /// 左右を frames 個書く。hostTime は先頭の音を受けた時刻
    func write(_ lp: UnsafePointer<Float>, _ rp: UnsafePointer<Float>, stride: Int, frames: Int, hostTime: UInt64) {
        ioCount &+= 1
        guard !tripped, frames > 0 else { return }
        var peak: Float = 0
        for f in 0..<frames {
            let a = abs(lp[f * stride]), b = abs(rp[f * stride])
            if !(a <= Self.tripLevel) || !(b <= Self.tripLevel) { tripped = true; return }
            if a > peak { peak = a }
            if b > peak { peak = b }
        }
        if peak > inPeak { inPeak = peak }
        var start = written
        // 何も再生されていない間、タップは呼ばれない。空いた時間は無音で埋め、時刻と位置の対応を保つ
        // （埋めないと、再開したときに遅延の分だけ前の音がもう一度鳴る）
        if valid {
            let gap = w0 + Double(Int64(bitPattern: hostTime &- t0)) * HostClock.ticksToSec * rate - Double(start)
            if gap > rate * 0.05 {
                let g = Int(gap.rounded())
                for i in max(0, g - cap)..<g { let k = (start + i) & mask; bufL[k] = 0; bufR[k] = 0 }
                start += g
            }
        }
        for f in 0..<frames {
            let i = (start + f) & mask
            bufL[i] = lp[f * stride]; bufR[i] = rp[f * stride]
        }
        // 時刻と位置の対応を、少しずつ寄せながら更新する（1回ごとの揺れをそのまま使わない）
        os_unfair_lock_lock(lock)
        if valid {
            let pred = w0 + Double(Int64(bitPattern: hostTime &- t0)) * HostClock.ticksToSec * rate
            let err = Double(start) - pred
            w0 = abs(err) > rate * 0.05 ? Double(start) : pred + err * 0.05
        } else {
            w0 = Double(start); valid = true
        }
        t0 = hostTime
        written = start + frames
        os_unfair_lock_unlock(lock)
    }

    /// 時刻 hostTime に受けた（受けるはずの）音の位置と、いま書き終えている位置
    func position(at hostTime: UInt64) -> (pos: Double, written: Int)? {
        os_unfair_lock_lock(lock)
        let v = valid, t = t0, w = w0, wr = written
        os_unfair_lock_unlock(lock)
        guard v else { return nil }
        return (w + Double(Int64(bitPattern: hostTime &- t)) * HostClock.ticksToSec * rate, wr)
    }

    /// タップの処理から呼ぶ。入力の最後に並ぶタップの音を書く
    func consume(_ input: UnsafePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>, channels: Int, interleaved: Bool) {
        let inL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        guard inL.count > 0 else { return }
        let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : mach_absolute_time()
        if interleaved {
            let b = inL[inL.count - 1]
            let n = max(1, Int(b.mNumberChannels))
            guard let d = b.mData?.assumingMemoryBound(to: Float.self) else { return }
            write(d, n > 1 ? d + 1 : d, stride: n, frames: Int(b.mDataByteSize) / MemoryLayout<Float>.size / n, hostTime: host)
        } else {
            let k = max(1, min(channels, inL.count))
            let b0 = inL[inL.count - k], b1 = k > 1 ? inL[inL.count - k + 1] : inL[inL.count - k]
            guard let d0 = b0.mData?.assumingMemoryBound(to: Float.self),
                  let d1 = b1.mData?.assumingMemoryBound(to: Float.self) else { return }
            write(d0, d1, stride: 1, frames: Int(b0.mDataByteSize) / MemoryLayout<Float>.size, hostTime: host)
        }
    }
}

/// 出力機器1台ぶん。自分の機器の処理の中で、輪から「鳴らす時刻 −（基本の遅れ＋設定した遅延）」の位置を読む
final class OutputUnit {
    let uid: String
    let rate: Double
    let base: Double
    let fadeLen: Int
    let gainCoef: Float
    // 画面側が書く
    var targetDelay: Double
    var targetGain: Float
    // 音の処理だけが触る
    var curDelay: Double
    var fadeFrom: Double = 0
    var fadeLeft = 0
    var curGain: Float
    var ioCount = 0
    var underruns = 0
    var outPeak: Float = 0
    // 計測用: つなぎ目のとび（受けた音のサンプル数で）の最大・回数、間に合わなかった回数、1回の個数
    var nextPos = Double.nan
    var maxJump: Double = 0
    var jumps = 0
    var overloads = 0
    var lastFrames = 0

    init(uid: String, rate: Double, base: Double, delay: Double, gain: Float) {
        self.uid = uid; self.rate = rate; self.base = base
        fadeLen = max(16, Int(rate * 0.03))
        gainCoef = Float(1 - exp(-1 / (rate * 0.02)))
        targetDelay = delay; curDelay = delay
        targetGain = gain; curGain = gain
    }

    func render(_ output: UnsafeMutablePointer<AudioBufferList>, time: UnsafePointer<AudioTimeStamp>, ring: SharedRing) {
        let outL = UnsafeMutableAudioBufferListPointer(output)
        for b in outL { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        ioCount &+= 1
        guard !ring.tripped, outL.count > 0 else { return }
        let host = time.pointee.mFlags.contains(.hostTimeValid) ? time.pointee.mHostTime : mach_absolute_time()
        guard let (pos, written) = ring.position(at: host) else { return }

        // この機器の左右の出口（1つのバッファに交互か、別々のバッファか、モノラルか）
        let ob = outL[0]
        let n = max(1, Int(ob.mNumberChannels))
        guard let od = ob.mData?.assumingMemoryBound(to: Float.self) else { return }
        let oL = od, oLStride = n
        var oR: UnsafeMutablePointer<Float>? = nil
        var oRStride = 1
        if n >= 2 {
            oR = od + 1; oRStride = n
        } else if outL.count >= 2, let d2 = outL[1].mData?.assumingMemoryBound(to: Float.self) {
            oR = d2; oRStride = max(1, Int(outL[1].mNumberChannels))
        }
        let count = Int(ob.mDataByteSize) / MemoryLayout<Float>.size / n

        // 遅延が変わったら、古い位置と新しい位置を短く混ぜながら切り替える（プチッという音を出さない）
        if fadeLeft == 0 {
            let t = min(max(0, targetDelay), DelayEngine.maxDelayMs / 1000)
            if t != curDelay { fadeFrom = curDelay; curDelay = t; fadeLeft = fadeLen }
        }
        let rr = ring.rate, step = rr / rate
        let p0 = pos - (base + curDelay) * rr
        lastFrames = count
        if fadeLeft == 0, !nextPos.isNaN {
            let j = abs(p0 - nextPos)
            if j > maxJump { maxJump = j }
            if j > 0.05 { jumps &+= 1 }
        }
        nextPos = p0 + Double(count) * step
        let shift = (curDelay - fadeFrom) * rr          // 古い遅延の位置は、新しい位置からこれだけ先
        let bufL = ring.bufL, bufR = ring.bufR, mask = ring.mask
        let lo = Double(written - ring.cap + 2), hi = Double(written - 2)
        var fade = fadeLeft, gain = curGain, peak: Float = 0, missed = false
        let tg = targetGain, coef = gainCoef, flen = Float(fadeLen)

        @inline(__always) func read(_ p: Double) -> (Float, Float) {
            guard p >= lo, p < hi else { missed = true; return (0, 0) }
            let fl = p.rounded(.down)
            let i = Int(fl), a = Float(p - fl)
            let i0 = i & mask, i1 = (i + 1) & mask
            return (bufL[i0] + (bufL[i1] - bufL[i0]) * a, bufR[i0] + (bufR[i1] - bufR[i0]) * a)
        }
        for f in 0..<count {
            let p = p0 + Double(f) * step
            var (yl, yr) = read(p)
            if fade > 0 {
                let (ol, or) = read(p + shift)
                let t = Float(fade) / flen
                yl = ol * t + yl * (1 - t); yr = or * t + yr * (1 - t)
                fade -= 1
            }
            gain += (tg - gain) * coef
            yl = max(-1, min(1, yl * gain)); yr = max(-1, min(1, yr * gain))
            if let oR {
                oL[f * oLStride] = yl
                oR[f * oRStride] = yr
            } else {
                oL[f * oLStride] = (yl + yr) * 0.5
            }
            let o = abs(yl); if o > peak { peak = o }
        }
        fadeLeft = fade; curGain = gain
        if peak > outPeak { outPeak = peak }
        if missed { underruns &+= 1 }
    }
}

struct EngineError: Error { let text: String }

/// Mac 全体の音をタップで受け（元の音は消す）、選んだ出力機器それぞれへ、機器ごとに遅らせて鳴らす
final class DelayEngine {
    static let maxDelayMs: Double = 1000
    /// どの機器にもかかる基本の遅れ（秒）。受けた音が届く前に読みに行かないための余裕
    static var baseLatency: Double {
        let ms = UserDefaults.standard.object(forKey: "baseLatencyMs") as? Double ?? 60
        return min(300, max(20, ms)) / 1000
    }

    private var tapID = AudioObjectID(kAudioObjectUnknown)
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    // 鳴らし直し役のプロセスを消すためだけのタップ（音は捨てる）
    private var muteTapID = AudioObjectID(kAudioObjectUnknown)
    private var muteAggID = AudioObjectID(kAudioObjectUnknown)
    private var muteProcID: AudioDeviceIOProcID?
    // システム音だけを受けるタップ（1台だけへ鳴らす）
    private var sysTapID = AudioObjectID(kAudioObjectUnknown)
    private var sysAggID = AudioObjectID(kAudioObjectUnknown)
    private var sysProcID: AudioDeviceIOProcID?
    private var sysRing: SharedRing?
    private(set) var systemUID: String?
    private(set) var systemProcs: [AudioObjectID] = []
    private let muteQueue = DispatchQueue(label: "devicedelay.mutetap")
    private var outputs: [(dev: AudioObjectID, proc: AudioDeviceIOProcID, unit: OutputUnit)] = []
    private var overloadListeners: [(AudioObjectID, AudioObjectPropertyListenerBlock)] = []
    private(set) var ring: SharedRing?
    private(set) var uids: [String] = []
    private(set) var relays: [AudioObjectID] = []
    private(set) var lastError: String?
    /// 始められなかった機器（ほかの機器は鳴らす）
    private(set) var failed: [String] = []

    var running: Bool { ring != nil }
    var rate: Double { ring?.rate ?? 0 }
    var tripped: Bool { ring?.tripped == true || sysRing?.tripped == true }
    var systemPeak: Float { get { sysRing?.inPeak ?? 0 } set { sysRing?.inPeak = newValue } }
    var units: [OutputUnit] { outputs.map(\.unit) }

    /// タップか出力機器のサンプルレートが、始めたときから変わったか
    var ratesChanged: Bool {
        guard let ring else { return false }
        if let r = CA.float64(aggID, kAudioDevicePropertyNominalSampleRate), r != ring.rate { return true }
        return outputs.contains { CA.float64($0.dev, kAudioDevicePropertyNominalSampleRate) != $0.unit.rate }
    }

    /// initial は uid ごとの（遅延ミリ秒, 音量の倍率）
    @discardableResult
    func start(uids: [String], relays: [AudioObjectID], systemUID: String?, systemProcs: [AudioObjectID], initial: [String: (Double, Float)]) -> Bool {
        stop()
        do {
            try build(uids: uids, relays: relays, systemUID: systemUID, systemProcs: systemProcs, initial: initial)
            self.systemUID = systemUID
            self.systemProcs = systemProcs
            self.uids = uids
            self.relays = relays
            lastError = nil
            return true
        } catch {
            lastError = (error as? EngineError)?.text ?? "\(error)"
            logLine("開始に失敗: \(lastError!)")
            tearDown()
            return false
        }
    }

    func stop() {
        if running { logLine("停止") }
        tearDown()
    }

    func set(uid: String, delayMs: Double, gain: Float) {
        for o in outputs where o.unit.uid == uid {
            o.unit.targetDelay = min(max(0, delayMs), Self.maxDelayMs) / 1000
            o.unit.targetGain = gain
        }
    }

    // MARK: -

    private func build(uids: [String], relays: [AudioObjectID], systemUID: String?, systemProcs: [AudioObjectID], initial: [String: (Double, Float)]) throws {
        guard #available(macOS 14.2, *) else { throw EngineError(text: "macOS 14.2 以降が必要です") }
        guard let me = CA.ownProcessObject() else { throw EngineError(text: "自分のプロセスを CoreAudio で見つけられません") }

        // 自分の出した音をもう一度拾わないよう、自分を外して全体を受ける。
        // 受け取っている間だけ元の音を消すので、こちらが止まれば元の出力に戻る。
        // relays は、ほかのアプリの音を受けて機器へ鳴らし直すプロセス（SoundSource の arkaudiod など）。
        // これも一緒に受けると同じ音が二重に入るので外し、下の別のタップで消すだけにする
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [me] + relays + (systemUID == nil ? [] : systemProcs))
        let ring = try openTap(desc, name: "DeviceDelay", tap: &tapID, agg: &aggID, proc: &procID)
        if !relays.isEmpty { try buildMuteTap(relays) }

        // 出力機器は1台ずつ別々に動かす。1台が始められなくても、ほかは鳴らす
        let devs = Dictionary(CA.outputDevices().map { ($0.uid, $0.id) }, uniquingKeysWith: { a, _ in a })
        let base = Self.baseLatency
        failed = []
        func addOutput(_ uid: String, _ ring: SharedRing) {
            guard let dev = devs[uid], let r = CA.float64(dev, kAudioDevicePropertyNominalSampleRate), r > 0 else { failed.append(uid); return }
            let (ms, gain) = initial[uid] ?? (0, 1)
            let unit = OutputUnit(uid: uid, rate: r, base: base, delay: ms / 1000, gain: gain)
            var p: AudioDeviceIOProcID?
            let e1 = AudioDeviceCreateIOProcIDWithBlock(&p, dev, nil) { _, _, _, output, outTime in
                unit.render(output, time: outTime, ring: ring)
            }
            guard e1 == noErr, let p else { failed.append(uid); logLine("出力を登録できません \(uid) (\(e1))"); return }
            let e2 = AudioDeviceStart(dev, p)
            guard e2 == noErr else {
                AudioDeviceDestroyIOProcID(dev, p)
                failed.append(uid); logLine("出力を始められません \(uid) (\(e2))"); return
            }
            var oa = CA.addr(kAudioDeviceProcessorOverload)
            let ol: AudioObjectPropertyListenerBlock = { _, _ in unit.overloads += 1 }
            AudioObjectAddPropertyListenerBlock(dev, &oa, .main, ol)
            overloadListeners.append((dev, ol))
            outputs.append((dev, p, unit))
        }
        for uid in uids { addOutput(uid, ring) }
        if let systemUID, !systemProcs.isEmpty {
            let d = CATapDescription(stereoMixdownOfProcesses: systemProcs)
            let r = try openTap(d, name: "DeviceDelay System", tap: &sysTapID, agg: &sysAggID, proc: &sysProcID)
            sysRing = r
            addOutput(systemUID, r)
        }
        guard !outputs.isEmpty else { throw EngineError(text: "どの出力機器も始められません") }
        self.ring = ring
        logLine("開始: \(outputs.count)台 鳴らし直し役=\(relays) システム音=\(systemUID.map { String($0.suffix(20)) } ?? "分けない")\(systemProcs) タップ=\(ring.rate)Hz 基本の遅れ=\(Int(base * 1000))ms "
            + "出力=\(outputs.map { "\($0.unit.uid.suffix(20)):\(Int($0.unit.rate))Hz" }) 失敗=\(failed)")
    }

    /// 元の音を消しながら受け取るタップを作り、受けた音をためる輪を返す
    @available(macOS 14.2, *)
    private func openTap(_ desc: CATapDescription, name: String, tap: inout AudioObjectID, agg: inout AudioObjectID,
                         proc: inout AudioDeviceIOProcID?) throws -> SharedRing {
        desc.name = name
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        var err = AudioHardwareCreateProcessTap(desc, &tap)
        guard err == noErr else { throw EngineError(text: "タップを作れません (\(err))") }
        // タップだけの集約デバイス（出力機器は入れない）
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: name,
            kAudioAggregateDeviceUIDKey: CA.ownUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString] as [String: Any]],
        ]
        err = AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg)
        guard err == noErr else { throw EngineError(text: "集約デバイスを作れません (\(err))") }
        var fa = CA.addr(kAudioTapPropertyFormat)
        var asbd = AudioStreamBasicDescription()
        var size = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        guard AudioObjectGetPropertyData(tap, &fa, 0, nil, &size, &asbd) == noErr,
              asbd.mFormatID == kAudioFormatLinearPCM, asbd.mFormatFlags & kAudioFormatFlagIsFloat != 0,
              asbd.mBitsPerChannel == 32 else { throw EngineError(text: "タップの形式が想定外です") }
        let interleaved = asbd.mFormatFlags & kAudioFormatFlagIsNonInterleaved == 0
        let channels = max(1, Int(asbd.mChannelsPerFrame))
        var rate = asbd.mSampleRate
        for _ in 0..<20 {
            if let r = CA.float64(agg, kAudioDevicePropertyNominalSampleRate), r > 0 { rate = r; break }
            usleep(50_000)
        }
        let ring = SharedRing(rate: rate)
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, input, inTime, _, _ in
            ring.consume(input, time: inTime, channels: channels, interleaved: interleaved)
        }
        guard err == noErr else { throw EngineError(text: "音の受け取りを登録できません (\(err))") }
        err = AudioDeviceStart(agg, proc)
        guard err == noErr else { throw EngineError(text: "音の受け取りを始められません (\(err))") }
        return ring
    }

    @available(macOS 14.2, *)
    private func buildMuteTap(_ relays: [AudioObjectID]) throws {
        let desc = CATapDescription(stereoMixdownOfProcesses: relays)
        desc.name = "DeviceDelay Mute"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped
        var err = AudioHardwareCreateProcessTap(desc, &muteTapID)
        guard err == noErr else { throw EngineError(text: "消音用のタップを作れません (\(err))") }
        let agg: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DeviceDelay Mute",
            kAudioAggregateDeviceUIDKey: CA.ownUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString] as [String: Any]],
        ]
        err = AudioHardwareCreateAggregateDevice(agg as CFDictionary, &muteAggID)
        guard err == noErr else { throw EngineError(text: "消音用の集約デバイスを作れません (\(err))") }
        err = AudioDeviceCreateIOProcIDWithBlock(&muteProcID, muteAggID, muteQueue) { _, _, _, _, _ in }
        guard err == noErr else { throw EngineError(text: "消音用の処理を登録できません (\(err))") }
        err = AudioDeviceStart(muteAggID, muteProcID)
        guard err == noErr else { throw EngineError(text: "消音用の処理を始められません (\(err))") }
    }

    private func tearDown() {
        for o in outputs {
            AudioDeviceStop(o.dev, o.proc)
            AudioDeviceDestroyIOProcID(o.dev, o.proc)
        }
        outputs = []
        for (dev, block) in overloadListeners {
            var oa = CA.addr(kAudioDeviceProcessorOverload)
            AudioObjectRemovePropertyListenerBlock(dev, &oa, .main, block)
        }
        overloadListeners = []
        if muteAggID != kAudioObjectUnknown {
            if let p = muteProcID {
                AudioDeviceStop(muteAggID, p)
                AudioDeviceDestroyIOProcID(muteAggID, p)
            }
            AudioHardwareDestroyAggregateDevice(muteAggID)
        }
        if muteTapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(muteTapID) }
        muteProcID = nil
        muteAggID = AudioObjectID(kAudioObjectUnknown)
        muteTapID = AudioObjectID(kAudioObjectUnknown)
        relays = []
        if sysAggID != kAudioObjectUnknown {
            if let p = sysProcID {
                AudioDeviceStop(sysAggID, p)
                AudioDeviceDestroyIOProcID(sysAggID, p)
            }
            AudioHardwareDestroyAggregateDevice(sysAggID)
        }
        if sysTapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(sysTapID) }
        sysProcID = nil
        sysAggID = AudioObjectID(kAudioObjectUnknown)
        sysTapID = AudioObjectID(kAudioObjectUnknown)
        sysRing = nil
        systemUID = nil
        systemProcs = []
        if aggID != kAudioObjectUnknown {
            if let p = procID {
                AudioDeviceStop(aggID, p)
                AudioDeviceDestroyIOProcID(aggID, p)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        if tapID != kAudioObjectUnknown, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        tapID = AudioObjectID(kAudioObjectUnknown)
        ring = nil
        uids = []
    }
}
