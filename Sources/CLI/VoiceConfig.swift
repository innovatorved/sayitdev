// ============================================================================
// VoiceConfig.swift — Shared voice defaults (flags + DEV_* env)
// ============================================================================

import Foundation

/// Output format for TTS rendering (server + CLI).
public enum AudioOutputFormat: String, Sendable, Equatable {
    case wav
    case pcm

    public static func parse(_ raw: String) -> AudioOutputFormat? {
        AudioOutputFormat(rawValue: raw.lowercased())
    }
}

/// Resolved voice settings shared by CLI and server handlers.
public struct VoiceConfig: Sendable, Equatable {
    /// Default STT/TTS locale when `--locale` / `DEV_STT_LOCALE` are omitted.
    public static let defaultLocale = Locale(identifier: "en-US")

    public var inputDeviceUID: String?
    public var voiceName: String?
    public var locale: Locale
    /// OpenAI / CLI speed multiplier (`0.25...4.0`, where `1.0` is normal).
    public var rate: Float?
    public var audioFormat: AudioOutputFormat
    public var timestamps: Bool

    public init(
        inputDeviceUID: String? = nil,
        voiceName: String? = nil,
        locale: Locale = VoiceConfig.defaultLocale,
        rate: Float? = nil,
        audioFormat: AudioOutputFormat = .wav,
        timestamps: Bool = false
    ) {
        self.inputDeviceUID = inputDeviceUID
        self.voiceName = voiceName
        self.locale = locale
        self.rate = rate
        self.audioFormat = audioFormat
        self.timestamps = timestamps
    }

    /// Resolve voice config from already-parsed `CLIArguments` (which already
    /// merges `DEV_*` env defaults with CLI flag overrides).
    public static func resolve(from args: CLIArguments) -> VoiceConfig {
        VoiceConfig(
            inputDeviceUID: args.inputDeviceUID,
            voiceName: args.voiceName,
            locale: args.localeID.map(Locale.init(identifier:)) ?? defaultLocale,
            rate: args.ttsRate,
            audioFormat: args.audioFormat ?? .wav,
            timestamps: args.timestamps
        )
    }

    /// Map an OpenAI/CLI speed multiplier (`0.25...4.0`, `1.0` = normal) onto
    /// `AVSpeechUtterance`'s rate scale (`minRate...defaultRate...maxRate`,
    /// typically `0.0...0.5...1.0` on macOS).
    public static func avSpeechRate(
        forSpeed speed: Float,
        minRate: Float = 0.0,
        defaultRate: Float = 0.5,
        maxRate: Float = 1.0
    ) -> Float {
        let clamped = min(4.0, max(0.25, speed))
        let mapped: Float
        if clamped <= 1.0 {
            mapped = minRate + (defaultRate - minRate) * clamped
        } else {
            mapped = defaultRate + (maxRate - defaultRate) * ((clamped - 1.0) / 3.0)
        }
        return min(maxRate, max(minRate, mapped))
    }
}
