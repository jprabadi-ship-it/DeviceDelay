import AppKit
import AudioToolbox
import CoreAudio
import Foundation

/// 記録は ~/Library/Logs/DeviceDelay.log に残す（1MB を超えたら作り直す）
func logLine(_ text: String) {
    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/DeviceDelay.log")
    let f = DateFormatter()
    f.dateFormat = "yyyy-MM-dd HH:mm:ss.SSS"
    let line = "\(f.string(from: Date())) \(text)\n"
    if let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int, size > 1_000_000 {
        try? FileManager.default.removeItem(at: url)
    }
    if let h = try? FileHandle(forWritingTo: url) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.data(using: .utf8)!.write(to: url)
    }
}

/// 出力できる機器1台
struct OutputDevice: Equatable {
    let id: AudioObjectID
    let uid: String
    let name: String
    let channels: Int
}

enum CA {
    static let system = AudioObjectID(kAudioObjectSystemObject)
    /// このアプリが作る集約デバイスの UID の頭。一覧から外すのに使う
    static let ownUIDPrefix = "com.gigowat.devicedelay.agg."

    static func addr(_ sel: AudioObjectPropertySelector,
                     _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    }

    static func string(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> String? {
        var a = addr(sel)
        var s: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let err = withUnsafeMutablePointer(to: &s) { AudioObjectGetPropertyData(obj, &a, 0, nil, &size, $0) }
        guard err == noErr else { return nil }
        return s?.takeRetainedValue() as String?
    }

    static func uint32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                       _ scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> UInt32? {
        var a = addr(sel, scope)
        guard AudioObjectHasProperty(obj, &a) else { return nil }
        var v: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func float32(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector,
                        _ scope: AudioObjectPropertyScope) -> Float32? {
        var a = addr(sel, scope)
        guard AudioObjectHasProperty(obj, &a) else { return nil }
        var v: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func float64(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> Float64? {
        var a = addr(sel)
        var v: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &v) == noErr else { return nil }
        return v
    }

    static func ids(_ obj: AudioObjectID, _ sel: AudioObjectPropertySelector) -> [AudioObjectID] {
        var a = addr(sel)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(obj, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        var list = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(obj, &a, 0, nil, &size, &list) == noErr else { return [] }
        return Array(list.prefix(Int(size) / MemoryLayout<AudioObjectID>.size))
    }

    /// 音の受け渡しに使うバッファの並び（バッファごとのチャンネル数）
    static func layout(_ dev: AudioObjectID, _ scope: AudioObjectPropertyScope) -> [Int] {
        var a = addr(kAudioDevicePropertyStreamConfiguration, scope)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(dev, &a, 0, nil, &size) == noErr, size > 0 else { return [] }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(dev, &a, 0, nil, &size, raw) == noErr else { return [] }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.map { Int($0.mNumberChannels) }
    }

    /// いまつながっている出力機器（このアプリ自身の集約デバイスは除く）
    static func outputDevices() -> [OutputDevice] {
        ids(system, kAudioHardwarePropertyDevices).compactMap { dev in
            guard let uid = string(dev, kAudioDevicePropertyDeviceUID), !uid.hasPrefix(ownUIDPrefix) else { return nil }
            let ch = layout(dev, kAudioObjectPropertyScopeOutput).reduce(0, +)
            guard ch > 0 else { return nil }
            // 仮想デバイス（SoundSource の出力グループなど）や集約デバイスは、中で別のプロセスが鳴らし直すので
            // タップに拾われて音が回る。実際の機器だけを対象にする
            let transport = uint32(dev, kAudioDevicePropertyTransportType) ?? 0
            guard transport != kAudioDeviceTransportTypeVirtual, transport != kAudioDeviceTransportTypeAggregate else { return nil }
            let name = string(dev, kAudioObjectPropertyName) ?? uid
            return OutputDevice(id: dev, uid: uid, name: name, channels: ch)
        }
    }

    static func defaultOutput() -> AudioObjectID? {
        var a = addr(kAudioHardwarePropertyDefaultOutputDevice)
        var dev = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, 0, nil, &size, &dev) == noErr, dev != kAudioObjectUnknown else { return nil }
        return dev
    }

    /// 機器の音量（0〜1）。音量を持たない機器（HDMI など）は nil。消音中は 0
    static func outputVolume(_ dev: AudioObjectID) -> Float? {
        let out = kAudioObjectPropertyScopeOutput
        guard let v = float32(dev, kAudioHardwareServiceDeviceProperty_VirtualMainVolume, out) else { return nil }
        if let m = uint32(dev, kAudioDevicePropertyMute, out), m != 0 { return 0 }
        return v
    }

    /// CoreAudio から見たこのアプリ自身。タップの対象から外すのに使う
    static func ownProcessObject() -> AudioObjectID? {
        var a = addr(kAudioHardwarePropertyTranslatePIDToProcessObject)
        var pid = getpid()
        var obj = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(system, &a, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj) == noErr,
              obj != kAudioObjectUnknown else { return nil }
        return obj
    }
}

/// 「システムオーディオ録音」の許可。公開の確認手段が無いので TCC の関数を名前で引く。
/// 引けなかったときは unavailable を返し、そのまま進める。
enum CapturePermission {
    enum State { case granted, denied, unknown, unavailable }
    private typealias Preflight = @convention(c) (CFString, CFDictionary?) -> Int
    private typealias Request = @convention(c) (CFString, CFDictionary?, @escaping @convention(block) (Bool) -> Void) -> Void
    private static let handle = dlopen("/System/Library/PrivateFrameworks/TCC.framework/Versions/A/TCC", RTLD_NOW)
    private static let service = "kTCCServiceAudioCapture" as CFString

    static func state() -> State {
        guard let h = handle, let sym = dlsym(h, "TCCAccessPreflight") else { return .unavailable }
        switch unsafeBitCast(sym, to: Preflight.self)(service, nil) {
        case 0: return .granted
        case 1: return .denied
        default: return .unknown
        }
    }

    static func request(_ done: @escaping (Bool) -> Void) {
        guard let h = handle, let sym = dlsym(h, "TCCAccessRequest") else { done(true); return }
        unsafeBitCast(sym, to: Request.self)(service, nil) { ok in DispatchQueue.main.async { done(ok) } }
    }
}

extension CA {
    /// いま CoreAudio を使っているプロセス（CoreAudio 上の番号, バンドル ID, 出力中か）
    static func audioProcesses() -> [(AudioObjectID, String, Bool)] {
        ids(system, kAudioHardwarePropertyProcessObjectList).map {
            ($0, string($0, kAudioProcessPropertyBundleID) ?? "", (uint32($0, kAudioProcessPropertyIsRunningOutput) ?? 0) != 0)
        }
    }
}

/// SoundSource（Rogue Amoeba）は、動いているアプリの音を掴んで自分の出力先へ鳴らし直す。
/// このアプリの出力まで掴まれると、鳴らし直された音をタップがまた受けて、音が回って膨れ上がる（実際に起きた）。
/// SoundSource の「除外するアプリケーション」にこのアプリが入っているときだけ、一緒に動かす
enum SoundSource {
    static let bundleID = "com.rogueamoeba.soundsource"
    static let relayPrefix = "com.rogueamoeba."

    /// ほかのアプリの音を鳴らし直しているプロセス
    static func relayProcesses() -> [AudioObjectID] {
        CA.audioProcesses().filter { $0.1.hasPrefix(relayPrefix) }.map(\.0).sorted()
    }

    static var isRunning: Bool { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty }

    /// 除外の一覧にこのアプリが入っているか。保存の形は公開されていないので、中の文字列とデータを総ざらいして探す
    static func excludesSelf() -> Bool {
        CFPreferencesAppSynchronize(bundleID as CFString)
        guard let v = CFPreferencesCopyAppValue("SSAudioExclusions" as CFString, bundleID as CFString) else { return false }
        return mentionsSelf(v)
    }

    private static func mentionsSelf(_ v: Any) -> Bool {
        let needles = ["com.gigowat.devicedelay", "devicedelay.app"]
        func hit(_ s: String) -> Bool { let l = s.lowercased(); return needles.contains { l.contains($0) } }
        switch v {
        case let s as String: return hit(s)
        case let d as Data: return hit(String(decoding: d, as: UTF8.self)) || hit(String(data: d, encoding: .utf16LittleEndian) ?? "")
        case let a as [Any]: return a.contains { mentionsSelf($0) }
        case let d as [String: Any]: return d.contains { hit($0.key) || mentionsSelf($0.value) }
        default: return false
        }
    }
}

extension CA {
    /// システム音（警告音・通知音など）を鳴らす macOS のプロセス
    static func systemSoundProcesses() -> [AudioObjectID] {
        audioProcesses().filter { $0.1 == "systemsoundserverd" || $0.1 == "com.apple.systemsoundserverd" }.map(\.0).sorted()
    }
}
