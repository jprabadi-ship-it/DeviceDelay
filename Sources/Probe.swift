import AudioToolbox
import CoreAudio
import Foundation

/// 回り込みの検査（--probe <出力UID>）。元の音は消さずにタップし、1台へごく小さい 1234Hz を1秒だけ出して、
/// それがタップへ戻ってくるかを測る。結果は記録に残す
final class ProbeState {
    let rate: Double
    var n = 0
    let sections: Int
    /// true なら、全部の出力へ同時に、1秒目から最後の1秒の手前まで出し続ける
    var long = false
    /// 0 より大きければ、受けた音もこの倍率で出力へ流す（本番と同じ形。小さい倍率なら回っても育たない）
    var through: Float = 0
    var re: [Double], im: [Double]
    var peak: [Float]
    var count: [Int]
    init(rate: Double, sections: Int) {
        self.rate = rate; self.sections = sections
        re = .init(repeating: 0, count: sections); im = .init(repeating: 0, count: sections)
        peak = .init(repeating: 0, count: sections); count = .init(repeating: 0, count: sections)
    }

    func process(_ input: UnsafePointer<AudioBufferList>, _ output: UnsafeMutablePointer<AudioBufferList>) {
        let inL = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: input))
        let outL = UnsafeMutableAudioBufferListPointer(output)
        for b in outL { if let d = b.mData { memset(d, 0, Int(b.mDataByteSize)) } }
        guard let ib = inL.last, let ip = ib.mData?.assumingMemoryBound(to: Float.self) else { return }
        let ich = max(1, Int(ib.mNumberChannels))
        let frames = Int(ib.mDataByteSize) / 4 / ich
        let w = 2 * Double.pi * 1234 / rate
        for f in 0..<frames {
            let t = n + f
            let sec = Int(Double(t) / rate)
            guard sec < sections else { break }
            let x = ip[f * ich]
            re[sec] += Double(x) * cos(w * Double(t)); im[sec] += Double(x) * sin(w * Double(t))
            if abs(x) > peak[sec] { peak[sec] = abs(x) }
            count[sec] += 1
            if long, sec >= 1, sec < sections - 1 {
                let y = Float(sin(w * Double(t)) * 0.02) + x * through
                for b in outL {
                    guard let op = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
                    let och = max(1, Int(b.mNumberChannels))
                    if f < Int(b.mDataByteSize) / 4 / och { for c in 0..<och { op[f * och + c] = y } }
                }
            } else if !long, sec >= 1, sec - 1 < outL.count {
                let y = Float(sin(w * Double(t)) * 0.01)
                let b = outL[sec - 1]
                if let op = b.mData?.assumingMemoryBound(to: Float.self) {
                    let och = max(1, Int(b.mNumberChannels))
                    if f < Int(b.mDataByteSize) / 4 / och { for c in 0..<och { op[f * och + c] = y } }
                }
            }
        }
        n += frames
    }
}

@available(macOS 14.2, *)
func runProbe(outUID: String, muted: Bool) {
    guard let me = CA.ownProcessObject() else { logLine("probe: 自分のプロセスが見つからない"); return }
    let outs = outUID.components(separatedBy: "|")
    let procs = CA.audioProcesses()
    logLine("probe: 自分=\(me) 一覧=\(procs.filter { $0.2 }.map { "\($0.0):\($0.1)" })")
    let ark = procs.filter { $0.1.hasPrefix("com.rogueamoeba") }.map(\.0)
    let arkd = procs.filter { $0.1 == "com.rogueamoeba.arkaudiod" }.map(\.0)
    logLine("probe: rogueamoeba系=\(procs.filter { $0.1.hasPrefix("com.rogueamoeba") }.map { "\($0.0):\($0.1):out=\($0.2)" })")
    let args = CommandLine.arguments
    let cases: [(String, [AudioObjectID])] = args.contains("--case-ark") ? [("消音・自分とRogueAmoebaを除外(単独)", [me] + ark)]
        : args.contains("--case-arkd") ? [("消音・自分とarkaudiodだけ除外", [me] + arkd)]
        : args.contains("--case-other") ? [("消音・自分とRogueAmoeba以外の1つを除外 \(procs.first { !$0.1.hasPrefix("com.rogueamoeba") && $0.0 != me && $0.2 }?.1 ?? "なし")", [me] + procs.filter { !$0.1.hasPrefix("com.rogueamoeba") && $0.0 != me && $0.2 }.prefix(1).map(\.0))]
        : args.contains("--case-inclall") ? [("incl 名指し(自分とRogueAmoeba以外の全プロセス)+arkは別タップで消音", procs.map(\.0).filter { $0 != me && !ark.contains($0) })]
        : args.contains("--case-none") ? [("消音・除外なし(対照)", [])]
        : args.contains("--case-me") ? [("消音・自分だけ除外(単独)", [me])]
        : args.contains("--case-incledge") ? [("incl 名指し(RogueAmoeba以外で出力中のものだけ)", procs.filter { $0.0 != me && !ark.contains($0.0) && $0.2 }.map(\.0))]
        : args.contains("--case-arkfirst") ? [("消音・arkaudiodと自分の順", arkd + [me])]
        : muted ? [("消音・自分だけ除外", [me]), ("消音・自分とRogueAmoebaを除外", [me] + ark)] : [("自分だけ除外 \(outs.count)台", [me])]
    for (label, excl) in cases {
        let incl = label.hasPrefix("incl")
        let desc = incl ? CATapDescription(stereoMixdownOfProcesses: excl) : CATapDescription(stereoGlobalTapButExcludeProcesses: excl)
        // 名指しのときは、鳴らし直し役を別のタップで消す
        var mTap = AudioObjectID(kAudioObjectUnknown), mAgg = AudioObjectID(kAudioObjectUnknown)
        var mProc: AudioDeviceIOProcID?
        if incl, !ark.isEmpty, args.contains("--with-mute") {
            let md = CATapDescription(stereoMixdownOfProcesses: ark)
            md.isPrivate = true; md.muteBehavior = .mutedWhenTapped
            AudioHardwareCreateProcessTap(md, &mTap)
            let d: [String: Any] = [kAudioAggregateDeviceNameKey: "DeviceDelay ProbeMute", kAudioAggregateDeviceUIDKey: CA.ownUIDPrefix + UUID().uuidString,
                                    kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
                                    kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: md.uuid.uuidString] as [String: Any]]]
            AudioHardwareCreateAggregateDevice(d as CFDictionary, &mAgg)
            AudioDeviceCreateIOProcIDWithBlock(&mProc, mAgg, DispatchQueue.global()) { _, _, _, _, _ in }
            AudioDeviceStart(mAgg, mProc)
        }
        defer {
            if mAgg != kAudioObjectUnknown { AudioDeviceStop(mAgg, mProc); if let p = mProc { AudioDeviceDestroyIOProcID(mAgg, p) }; AudioHardwareDestroyAggregateDevice(mAgg) }
            if mTap != kAudioObjectUnknown { AudioHardwareDestroyProcessTap(mTap) }
        }
        desc.isPrivate = true
        desc.muteBehavior = muted ? .mutedWhenTapped : .unmuted
        var tap = AudioObjectID(kAudioObjectUnknown), agg = AudioObjectID(kAudioObjectUnknown)
        guard AudioHardwareCreateProcessTap(desc, &tap) == noErr else { logLine("probe[\(label)]: タップ失敗"); continue }
        let dict: [String: Any] = [
            kAudioAggregateDeviceNameKey: "DeviceDelay Probe",
            kAudioAggregateDeviceUIDKey: CA.ownUIDPrefix + UUID().uuidString,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceMainSubDeviceKey: outs[0],
            kAudioAggregateDeviceSubDeviceListKey: outs.map { [kAudioSubDeviceUIDKey: $0, kAudioSubDeviceDriftCompensationKey: $0 != outs[0]] as [String: Any] },
            kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: desc.uuid.uuidString, kAudioSubTapDriftCompensationKey: true] as [String: Any]],
        ]
        guard AudioHardwareCreateAggregateDevice(dict as CFDictionary, &agg) == noErr else {
            logLine("probe[\(label)]: 集約失敗"); AudioHardwareDestroyProcessTap(tap); continue
        }
        usleep(300_000)
        let rate = CA.float64(agg, kAudioDevicePropertyNominalSampleRate) ?? 48000
        let nOut = CA.layout(agg, kAudioObjectPropertyScopeOutput).count
        let long = CommandLine.arguments.contains("--long")
        let st = ProbeState(rate: rate, sections: long ? 14 : nOut + 2)
        st.long = long
        if CommandLine.arguments.contains("--through") { st.through = 0.01 }
        var proc: AudioDeviceIOProcID?
        AudioDeviceCreateIOProcIDWithBlock(&proc, agg, nil) { _, i, _, o, _ in st.process(i, o) }
        AudioDeviceStart(agg, proc)
        usleep(UInt32(st.sections) * 1_000_000 + 500_000)
        AudioDeviceStop(agg, proc)
        if let p = proc { AudioDeviceDestroyIOProcID(agg, p) }
        AudioHardwareDestroyAggregateDevice(agg)
        AudioHardwareDestroyProcessTap(tap)
        let amp = (0..<st.sections).map { s -> String in
            let n = Double(max(1, st.count[s]))
            return String(format: "%.5f", 2 * (st.re[s] * st.re[s] + st.im[s] * st.im[s]).squareRoot() / n)
        }
        logLine("probe[\(label)]: rate=\(rate) 出力の並び=\(CA.layout(agg, kAudioObjectPropertyScopeOutput)) 1234Hzの大きさ（1秒ごと: 無音, 出力バッファ0,1,..., 無音）=\(amp)（出した大きさ 0.01000） ピーク=\(st.peak)")
        usleep(300_000)
    }
    logLine("probe: 終わり")
}
