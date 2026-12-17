import AudioToolbox
import CoreAudio
import Foundation

/// 切り分け用（--tone <出力UID> [--tap unmuted|muted] [--auhal]）。1234Hz を3秒、その機器へ直接書く
func runTone(uid: String, tap: String?, auhal: Bool) {
    guard let dev = CA.outputDevices().first(where: { $0.uid == uid }) else { logLine("tone: 機器なし"); return }
    let rate = CA.float64(dev.id, kAudioDevicePropertyNominalSampleRate) ?? 48000
    var tapID = AudioObjectID(0), agg = AudioObjectID(0)
    var tp: AudioDeviceIOProcID?
    if let tap, #available(macOS 14.2, *), let me = CA.ownProcessObject() {
        let d = CATapDescription(stereoGlobalTapButExcludeProcesses: [me])
        d.isPrivate = true; d.muteBehavior = tap == "muted" ? .mutedWhenTapped : .unmuted
        AudioHardwareCreateProcessTap(d, &tapID)
        let a: [String: Any] = [kAudioAggregateDeviceNameKey: "DD Tone", kAudioAggregateDeviceUIDKey: CA.ownUIDPrefix + UUID().uuidString,
                                kAudioAggregateDeviceIsPrivateKey: true, kAudioAggregateDeviceTapAutoStartKey: true,
                                kAudioAggregateDeviceTapListKey: [[kAudioSubTapUIDKey: d.uuid.uuidString]]]
        AudioHardwareCreateAggregateDevice(a as CFDictionary, &agg)
        AudioDeviceCreateIOProcIDWithBlock(&tp, agg, nil) { _, _, _, _, _ in }
        AudioDeviceStart(agg, tp)
    }
    var n = 0
    let fill: (UnsafeMutablePointer<AudioBufferList>) -> Void = { out in
        let l = UnsafeMutableAudioBufferListPointer(out)
        var fr = 0
        for b in l {
            guard let p = b.mData?.assumingMemoryBound(to: Float.self) else { continue }
            let ch = max(1, Int(b.mNumberChannels)); fr = Int(b.mDataByteSize) / 4 / ch
            for f in 0..<fr { let y = Float(sin(2 * .pi * 1234 * Double(n + f) / rate) * 0.2); for c in 0..<ch { p[f * ch + c] = y } }
        }
        n += fr
    }
    var err: OSStatus = 0
    if auhal {
        var cd = AudioComponentDescription(componentType: kAudioUnitType_Output, componentSubType: kAudioUnitSubType_HALOutput,
                                           componentManufacturer: kAudioUnitManufacturer_Apple, componentFlags: 0, componentFlagsMask: 0)
        var au: AudioUnit?
        AudioComponentInstanceNew(AudioComponentFindNext(nil, &cd)!, &au)
        var id = dev.id
        AudioUnitSetProperty(au!, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &id, 4)
        var f = AudioStreamBasicDescription(mSampleRate: rate, mFormatID: kAudioFormatLinearPCM, mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
                                            mBytesPerPacket: 8, mFramesPerPacket: 1, mBytesPerFrame: 8, mChannelsPerFrame: 2, mBitsPerChannel: 32, mReserved: 0)
        AudioUnitSetProperty(au!, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &f, UInt32(MemoryLayout.size(ofValue: f)))
        final class Box { let f: (UnsafeMutablePointer<AudioBufferList>) -> Void; init(_ f: @escaping (UnsafeMutablePointer<AudioBufferList>) -> Void) { self.f = f } }
        let box = Box(fill)
        var cb = AURenderCallbackStruct(inputProc: { ref, _, _, _, _, io in
            if let io { Unmanaged<Box>.fromOpaque(ref).takeUnretainedValue().f(io) }
            return noErr
        }, inputProcRefCon: Unmanaged.passRetained(box).toOpaque())
        AudioUnitSetProperty(au!, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout.size(ofValue: cb)))
        err = AudioUnitInitialize(au!); if err == 0 { err = AudioOutputUnitStart(au!) }
        usleep(3_000_000); AudioOutputUnitStop(au!)
    } else {
        var p: AudioDeviceIOProcID?
        err = AudioDeviceCreateIOProcIDWithBlock(&p, dev.id, nil) { _, _, _, o, _ in fill(o) }
        if err == 0 { err = AudioDeviceStart(dev.id, p) }
        usleep(3_000_000); AudioDeviceStop(dev.id, p); if let p { AudioDeviceDestroyIOProcID(dev.id, p) }
    }
    if agg != 0 { AudioDeviceStop(agg, tp); if let tp { AudioDeviceDestroyIOProcID(agg, tp) }; AudioHardwareDestroyAggregateDevice(agg) }
    if tapID != 0, #available(macOS 14.2, *) { AudioHardwareDestroyProcessTap(tapID) }
    logLine("tone: \(dev.name) tap=\(tap ?? "なし") auhal=\(auhal) err=\(err) frames=\(n)")
}
