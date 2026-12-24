//
//  CastMediaProbe.swift
//  Runner
//
//  Debug-page media analyzer (Task 27): inspects an arbitrary http(s) stream
//  with AVFoundation and reports codec family / profile / level / resolution /
//  frame rate / bitrate / audio parameters, replacing manual ffprobe during
//  on-device verification.
//
//  Design: all tricky codec/profile/level logic lives in pure functions over
//  hand-crafted configuration atoms, so it is fully covered by host XCTests
//  without video fixtures. Only the thin AVAsset loading boundary below is
//  device-verified (Task 26).
//

import AVFoundation
import CoreMedia

public enum CastMediaProbe {

    public enum ProbeError: Error, Equatable {
        /// The supplied URL was missing or not an http/https resource.
        case invalidURL
        /// AVFoundation could not load the asset/tracks (network, codec, …).
        case loadFailed(String)
    }

    // MARK: - four-character-code helpers

    /// Decodes a big-endian FourCharCode (e.g. 0x68766331 -> "hvc1").
    /// macOSRoman is used so every byte sequence maps to a string instead of
    /// failing UTF-8 decoding; codec codes are ASCII anyway.
    public static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF),
        ]
        return String(bytes: bytes, encoding: .macOSRoman) ?? ""
    }

    public static func videoCodecName(_ code: String) -> String {
        switch code {
        case "hvc1", "hev1": return "H.265/HEVC"
        case "avc1", "avc3": return "H.264/AVC"
        case "mp4v": return "MPEG-4 Visual"
        case "av01": return "AV1"
        default: return code
        }
    }

    public static func audioCodecName(_ code: String) -> String {
        switch code {
        // "mp4a" is the ISO BMFF sample entry; "aac " is the ASBD format id
        // that AVFoundation exposes for the same AAC elementary stream.
        case "mp4a", "aac ": return "AAC"
        case "ac-3": return "Dolby AC-3"
        case "ec-3": return "Dolby E-AC-3"
        case "fLaC": return "FLAC"
        case "Opus": return "Opus"
        default: return code
        }
    }

    // MARK: - AVC (H.264) avcC atom

    /// Parses an ISO/IEC 14496-15 avcC configuration atom:
    /// byte 1 is profile_idc, byte 3 is level_idc.
    public static func avcProfileLevel(avcC: Data) -> (profile: String, level: String)? {
        guard avcC.count >= 4 else { return nil }
        let bytes = [UInt8](avcC)
        let profileIdc = Int(bytes[1])
        let levelIdc = Int(bytes[3])
        return (avcProfileName(profileIdc), avcLevelString(levelIdc))
    }

    private static func avcProfileName(_ idc: Int) -> String {
        switch idc {
        case 66: return "Constrained Baseline"
        case 77: return "Main"
        case 100: return "High"
        case 110: return "High 10"
        default: return "Profile \(idc)"
        }
    }

    private static func avcLevelString(_ idc: Int) -> String {
        String(format: "L%.1f", Double(idc) / 10.0)
    }

    // MARK: - HEVC (H.265) hvcC atom

    /// Parses an HEVC decoder configuration record (13-byte header):
    /// byte 1 packs general_profile_idc in its low 5 bits (bit 5 is the
    /// general_tier_flag and must not leak into the idc), byte 12 is
    /// general_level_idc where level = idc / 30.
    public static func hevcProfileLevel(hvcC: Data) -> (profile: String, level: String)? {
        guard hvcC.count >= 13 else { return nil }
        let bytes = [UInt8](hvcC)
        let profileIdc = Int(bytes[1] & 0x1F)
        let levelIdc = Int(bytes[12])
        return (hevcProfileName(profileIdc),
                String(format: "%.1f", Double(levelIdc) / 30.0))
    }

    private static func hevcProfileName(_ idc: Int) -> String {
        switch idc {
        case 1: return "Main"
        case 2: return "Main 10"
        default: return "Profile \(idc)"
        }
    }

    // MARK: - AVAsset loading

    /// Loads the asset at `rawURL` and extracts media parameters.
    /// Uses the legacy key-based loading API (deployment target is iOS 15.1);
    /// the completion is always delivered on the main thread.
    public static func analyze(url rawURL: String,
                               completion: @escaping (Result<CastMediaProbeInfo, Error>) -> Void) {
        guard let url = URL(string: rawURL),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            completion(.failure(ProbeError.invalidURL))
            return
        }

        let asset = AVURLAsset(url: url)
        asset.loadValuesAsynchronously(forKeys: ["tracks", "duration"]) {
            DispatchQueue.main.async {
                var trackError: NSError?
                let tracksStatus = asset.statusOfValue(forKey: "tracks", error: &trackError)
                guard tracksStatus == .loaded else {
                    completion(.failure(ProbeError.loadFailed(
                        trackError?.localizedDescription ?? "无法读取媒体轨道")))
                    return
                }

                var durationSeconds = 0.0
                let durationStatus = asset.statusOfValue(forKey: "duration", error: &trackError)
                if durationStatus == .loaded {
                    let seconds = CMTimeGetSeconds(asset.duration)
                    if seconds.isFinite, seconds >= 0 { durationSeconds = seconds }
                }

                let tracks = asset.tracks
                let info = buildInfo(tracks: tracks, durationSeconds: durationSeconds)
                completion(.success(info))
            }
        }
    }

    private static func buildInfo(tracks: [AVAssetTrack],
                                  durationSeconds: Double) -> CastMediaProbeInfo {
        var info = CastMediaProbeInfo(durationSeconds: durationSeconds)

        if let videoTrack = tracks.first(where: { $0.mediaType == .video }),
           let description = (videoTrack.formatDescriptions as? [CMFormatDescription])?.first {
            let codec = fourCCString(CMFormatDescriptionGetMediaSubType(description))
            info.videoCodec = codec
            info.videoCodecName = videoCodecName(codec)

            if let atoms = sampleDescriptionAtoms(description) {
                if let avcC = atoms["avcC"],
                   let resolved = avcProfileLevel(avcC: avcC) {
                    info.profile = resolved.profile
                    info.level = resolved.level
                } else if let hvcC = atoms["hvcC"],
                          let resolved = hevcProfileLevel(hvcC: hvcC) {
                    info.profile = resolved.profile
                    info.level = resolved.level
                }
            }

            let dimensions = CMVideoFormatDescriptionGetDimensions(description)
            info.width = Int(dimensions.width)
            info.height = Int(dimensions.height)
            info.frameRate = Double(videoTrack.nominalFrameRate)
            info.bitRate = Double(videoTrack.estimatedDataRate)
        }

        if let audioTrack = tracks.first(where: { $0.mediaType == .audio }),
           let description = (audioTrack.formatDescriptions as? [CMFormatDescription])?.first {
            let codec = fourCCString(CMFormatDescriptionGetMediaSubType(description))
            info.audioCodec = codec
            info.audioCodecName = audioCodecName(codec)

            if let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(description) {
                info.audioSampleRate = Double(asbd.pointee.mSampleRate)
                info.audioChannels = Int(asbd.pointee.mChannelsPerFrame)
            }
        }

        return info
    }

    private static func sampleDescriptionAtoms(
        _ description: CMFormatDescription
    ) -> [String: Data]? {
        guard let extensions = CMFormatDescriptionGetExtensions(description)
            as? [String: Any] else { return nil }
        return extensions[kCMFormatDescriptionExtension_SampleDescriptionExtensionAtoms
            as String] as? [String: Data]
    }
}

// MARK: - result model

/// Immutable media parameters decoded for the debug-page analysis card.
/// Absent fields stay at safe defaults so a partial track layout still yields
/// a usable report.
public struct CastMediaProbeInfo {
    public var videoCodec: String
    public var videoCodecName: String
    public var profile: String
    public var level: String
    public var width: Int
    public var height: Int
    public var frameRate: Double
    public var bitRate: Double
    public var durationSeconds: Double
    public var audioCodec: String
    public var audioCodecName: String
    public var audioSampleRate: Double
    public var audioChannels: Int

    public init(videoCodec: String = "",
                videoCodecName: String = "",
                profile: String = "",
                level: String = "",
                width: Int = 0,
                height: Int = 0,
                frameRate: Double = 0,
                bitRate: Double = 0,
                durationSeconds: Double = 0,
                audioCodec: String = "",
                audioCodecName: String = "",
                audioSampleRate: Double = 0,
                audioChannels: Int = 0) {
        self.videoCodec = videoCodec
        self.videoCodecName = videoCodecName
        self.profile = profile
        self.level = level
        self.width = width
        self.height = height
        self.frameRate = frameRate
        self.bitRate = bitRate
        self.durationSeconds = durationSeconds
        self.audioCodec = audioCodec
        self.audioCodecName = audioCodecName
        self.audioSampleRate = audioSampleRate
        self.audioChannels = audioChannels
    }

    /// Channel payload for `duanju/cast-receiver` -> Dart.
    public var wire: [String: Any] {
        [
            "videoCodec": videoCodec,
            "videoCodecName": videoCodecName,
            "profile": profile,
            "level": level,
            "width": width,
            "height": height,
            "frameRate": frameRate,
            "bitRate": bitRate,
            "durationSeconds": durationSeconds,
            "audioCodec": audioCodec,
            "audioCodecName": audioCodecName,
            "audioSampleRate": audioSampleRate,
            "audioChannels": audioChannels,
        ]
    }
}
