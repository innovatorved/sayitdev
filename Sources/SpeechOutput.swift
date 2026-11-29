// ============================================================================
// SpeechOutput.swift — On-device TTS via AVSpeechSynthesizer
// ============================================================================

@preconcurrency import AVFAudio
import Foundation
import SayItDevCLI
import os

private final class SpeechSynthesizerDelegate: NSObject, AVSpeechSynthesizerDelegate, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<(@Sendable () -> Void)?>(initialState: nil)

    init(onFinish: @escaping @Sendable () -> Void) {
        super.init()
        lock.withLock { $0 = onFinish }
    }

    private func fireOnce() {
        let cb = lock.withLock { current -> (@Sendable () -> Void)? in
            let copy = current
            current = nil
            return copy
        }
        cb?()
    }

    func cancel() {
        lock.withLock { $0 = nil }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        fireOnce()
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        fireOnce()
    }
}

enum SpeechOutput {
    /// Retained on MainActor so AVSpeechSynthesizer is never deallocated while
    /// internal Speech/Audio XPC callbacks are still tearing down (deallocating
    /// a local AVSpeechSynthesizer immediately after speech causes SIGSEGV).
    @MainActor
    private static let speakSynthesizer = AVSpeechSynthesizer()

    @MainActor
    static func resolveVoice(config: VoiceConfig) async -> AVSpeechSynthesisVoice? {
        if config.voiceName?.lowercased() == "personal" {
            await withCheckedContinuation { cont in
                AVSpeechSynthesizer.requestPersonalVoiceAuthorization { _ in cont.resume() }
            }
            return AVSpeechSynthesisVoice.speechVoices().first {
                $0.voiceTraits.contains(.isPersonalVoice)
            }
        }
        if let name = config.voiceName, !name.isEmpty, name.lowercased() != "default" {
            if let v = AVSpeechSynthesisVoice(identifier: name) { return v }
            if let v = AVSpeechSynthesisVoice(language: name) { return v }
            return AVSpeechSynthesisVoice.speechVoices().first {
                $0.name.lowercased() == name.lowercased()
            }
        }
        return AVSpeechSynthesisVoice(language: config.locale.identifier)
            ?? AVSpeechSynthesisVoice(language: "en-US")
    }

    static func makeUtterance(_ text: String, config: VoiceConfig, voice: AVSpeechSynthesisVoice?) -> AVSpeechUtterance {
        let u = AVSpeechUtterance(string: text)
        u.voice = voice
        if let speed = config.rate {
            u.rate = VoiceConfig.avSpeechRate(
                forSpeed: speed,
                minRate: AVSpeechUtteranceMinimumSpeechRate,
                defaultRate: AVSpeechUtteranceDefaultSpeechRate,
                maxRate: AVSpeechUtteranceMaximumSpeechRate
            )
        } else {
            u.rate = AVSpeechUtteranceDefaultSpeechRate
        }
        return u
    }

    /// Speak through the default output device; blocks until finished.
    @MainActor
    static func speak(_ text: String, config: VoiceConfig) async throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let voice = await resolveVoice(config: config)
        let utterance = makeUtterance(trimmed, config: config, voice: voice)
        let synthesizer = speakSynthesizer
        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        // CLI tools must pump RunLoop.main or AVSpeechSynthesizer never completes.
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            let finishedLock = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish() {
                let shouldResume = finishedLock.withLock { done -> Bool in
                    guard !done else { return false }
                    done = true
                    return true
                }
                if shouldResume {
                    cont.resume()
                }
            }
            let delegate = SpeechSynthesizerDelegate(onFinish: finish)
            synthesizer.delegate = delegate
            defer {
                delegate.cancel()
                synthesizer.delegate = nil
            }
            synthesizer.speak(utterance)

            let rate = max(utterance.rate, 0.01)
            let estSeconds = max(2.0, Double(trimmed.count) / (Double(rate) * 12.0) + 1.5)
            let deadline = Date(timeIntervalSinceNow: min(estSeconds + 5.0, 120.0))

            var sawSpeaking = false
            var idleTicks = 0
            while !finishedLock.withLock({ $0 }) && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
                if synthesizer.isSpeaking {
                    sawSpeaking = true
                    idleTicks = 0
                } else if sawSpeaking {
                    idleTicks += 1
                    if idleTicks >= 3 {
                        finish()
                    }
                }
            }
            finish()
        }

        // Brief tail so the last phonemes reach the output device before process exit.
        try await Task.sleep(nanoseconds: 100_000_000)
    }

    /// Render speech to audio bytes (for server).
    @MainActor
    static func render(_ text: String, config: VoiceConfig) async throws -> (data: Data, contentType: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechOutputError.emptyInput }
        let voice = await resolveVoice(config: config)
        let utterance = makeUtterance(trimmed, config: config, voice: voice)
        let synthesizer = AVSpeechSynthesizer()

        final class BufferBox: @unchecked Sendable {
            private let lock = NSLock()
            private var _finished = false
            private var _buffers: [AVAudioPCMBuffer] = []

            var isFinished: Bool {
                lock.lock()
                defer { lock.unlock() }
                return _finished
            }

            func append(_ buffer: AVAudioPCMBuffer) {
                lock.lock()
                _buffers.append(buffer)
                lock.unlock()
            }

            func markFinished() {
                lock.lock()
                _finished = true
                lock.unlock()
            }

            func snapshotBuffers() -> [AVAudioPCMBuffer] {
                lock.lock()
                defer { lock.unlock() }
                return _buffers
            }
        }

        let box = BufferBox()
        synthesizer.write(utterance) { buffer in
            if let pcm = buffer as? AVAudioPCMBuffer {
                if pcm.frameLength > 0 {
                    box.append(pcm)
                } else {
                    box.markFinished()
                }
            } else {
                box.markFinished()
            }
        }
        let deadline = Date(timeIntervalSinceNow: 120)
        while !box.isFinished && Date() < deadline {
            try await Task.sleep(for: .milliseconds(50))
        }
        guard box.isFinished else { throw SpeechOutputError.renderFailed }
        let buffers = box.snapshotBuffers()
        guard let first = buffers.first else { throw SpeechOutputError.renderFailed }
        let format = first.format
        switch config.audioFormat {
        case .wav:
            let tempURL = FileManager.default.temporaryDirectory
                .appendingPathComponent("sayitdev-tts-\(UUID().uuidString).wav")
            defer { try? FileManager.default.removeItem(at: tempURL) }
            let file = try AVAudioFile(forWriting: tempURL, settings: format.settings)
            for b in buffers { try file.write(from: b) }
            return (try Data(contentsOf: tempURL), "audio/wav")
        case .pcm:
            var pcmData = Data()
            for b in buffers {
                let abl = UnsafeMutableAudioBufferListPointer(b.mutableAudioBufferList)
                for audioBuf in abl {
                    if let mData = audioBuf.mData, audioBuf.mDataByteSize > 0 {
                        pcmData.append(mData.assumingMemoryBound(to: UInt8.self), count: Int(audioBuf.mDataByteSize))
                    }
                }
            }
            guard !pcmData.isEmpty else { throw SpeechOutputError.renderFailed }
            return (pcmData, "audio/pcm")
        }
    }

    static func listVoicesJSON() -> String {
        struct VoiceRow: Encodable {
            let id: String
            let name: String
            let language: String
            let personal: Bool
        }
        let rows = AVSpeechSynthesisVoice.speechVoices().map {
            VoiceRow(
                id: $0.identifier,
                name: $0.name,
                language: $0.language,
                personal: $0.voiceTraits.contains(.isPersonalVoice)
            )
        }
        struct Payload: Encodable { let voices: [VoiceRow] }
        let data = (try? JSONEncoder().encode(Payload(voices: rows))) ?? Data("{}".utf8)
        return String(data: data, encoding: .utf8) ?? "{}"
    }
}

enum SpeechOutputError: Error, LocalizedError {
    case emptyInput
    case renderFailed

    var errorDescription: String? {
        switch self {
        case .emptyInput: return "TTS input text is empty"
        case .renderFailed: return "Failed to render speech audio"
        }
    }
}
