//
//  BackgroundAudioManager.swift
//  Ksign
//
//  Created by Nagata Asami on 10/10/25.
//

import AVFoundation

class BackgroundAudioManager {
    static let shared = BackgroundAudioManager()
    private let _engine = AVAudioEngine()
    /// Who needs Ksign to keep running in the background. With a single
    /// on/off switch, the first install to finish (or a download) let iOS
    /// suspend Ksign while it was still sending the other apps.
    private var _owners: Set<String> = []

    private init() {}

    func start(for owner: String) {
        guard OptionsManager.shared.options.backgroundAudio else { return }
        let isRunning = !_owners.isEmpty
        _owners.insert(owner)
        guard !isRunning else { return }
        do {
            let session = AVAudioSession.sharedInstance()

            try session.setCategory(.playback, options: [.mixWithOthers])
            try session.setActive(true)
            let silence = AVAudioSourceNode { _, _, frameCount, audioBufferList -> OSStatus in
                let ablPointer = UnsafeMutableAudioBufferListPointer(audioBufferList)
                for buffer in ablPointer {
                    memset(buffer.mData, 0, Int(buffer.mDataByteSize))
                }
                return noErr
            }

            _engine.attach(silence)
            _engine.connect(silence, to: _engine.mainMixerNode, format: nil)
            try _engine.start()
        } catch {
            print("failed to start engine:", error)
        }
    }

    func stop(for owner: String) {
        guard _owners.remove(owner) != nil, _owners.isEmpty else { return }
        _engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false)
    }
}
