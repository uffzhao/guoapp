//
//  CastMediaProbeTests.swift
//  CastReceiverCoreTests
//
//  Host verification for the debug-page media analyzer (Task 27): the tricky
//  codec/profile/level logic lives in pure functions over hand-crafted avcC /
//  hvcC configuration atoms, so it is fully testable without video fixtures.
//  The AVAsset loading boundary itself is verified on device (Task 26).
//

import XCTest
@testable import CastReceiverCore

final class CastMediaProbeTests: XCTestCase {

    // MARK: four-character-code mapping

    func testFourCCStringDecodesBigEndianCode() {
        // 'hvc1' == 0x68766331
        let hvc1 = FourCharCode(0x6876_6331)
        XCTAssertEqual(CastMediaProbe.fourCCString(hvc1), "hvc1")
        // 'avc1' == 0x61766331
        let avc1 = FourCharCode(0x6176_6331)
        XCTAssertEqual(CastMediaProbe.fourCCString(avc1), "avc1")
    }

    func testVideoCodecNameMapsKnownFamilies() {
        XCTAssertEqual(CastMediaProbe.videoCodecName("hvc1"), "H.265/HEVC")
        XCTAssertEqual(CastMediaProbe.videoCodecName("hev1"), "H.265/HEVC")
        XCTAssertEqual(CastMediaProbe.videoCodecName("avc1"), "H.264/AVC")
        XCTAssertEqual(CastMediaProbe.videoCodecName("avc3"), "H.264/AVC")
        XCTAssertEqual(CastMediaProbe.videoCodecName("mp4v"), "MPEG-4 Visual")
        XCTAssertEqual(CastMediaProbe.videoCodecName("av01"), "AV1")
    }

    func testVideoCodecNameFallsBackToRawCode() {
        XCTAssertEqual(CastMediaProbe.videoCodecName("xyz9"), "xyz9")
    }

    func testAudioCodecNameMapsKnownFamilies() {
        XCTAssertEqual(CastMediaProbe.audioCodecName("mp4a"), "AAC")
        XCTAssertEqual(CastMediaProbe.audioCodecName("ac-3"), "Dolby AC-3")
        XCTAssertEqual(CastMediaProbe.audioCodecName("ec-3"), "Dolby E-AC-3")
        XCTAssertEqual(CastMediaProbe.audioCodecName("fLaC"), "FLAC")
        XCTAssertEqual(CastMediaProbe.audioCodecName("Opus"), "Opus")
        XCTAssertEqual(CastMediaProbe.audioCodecName("raw9"), "raw9")
    }

    // MARK: AVC (H.264) avcC parsing

    func testAVCConfigurationAtomResolvesProfileAndLevel() {
        // version=1, profile_idc=100 (High), compatibility=0, level_idc=31 (L3.1)
        let avcC = Data([1, 100, 0, 31, 255, 0, 0, 0])
        let resolved = CastMediaProbe.avcProfileLevel(avcC: avcC)
        XCTAssertEqual(resolved?.profile, "High")
        XCTAssertEqual(resolved?.level, "L3.1")
    }

    func testAVCProfileMapCoversBaselineMainAndHigh() {
        XCTAssertEqual(
            CastMediaProbe.avcProfileLevel(avcC: Data([1, 66, 0, 40]))?.profile,
            "Constrained Baseline"
        )
        XCTAssertEqual(
            CastMediaProbe.avcProfileLevel(avcC: Data([1, 77, 0, 40]))?.profile,
            "Main"
        )
        XCTAssertEqual(
            CastMediaProbe.avcProfileLevel(avcC: Data([1, 110, 0, 40]))?.profile,
            "High 10"
        )
        XCTAssertEqual(
            CastMediaProbe.avcProfileLevel(avcC: Data([1, 40, 0, 40]))?.level,
            "L4.0"
        )
    }

    func testAVCUnknownProfileReportsNumericId() {
        let resolved = CastMediaProbe.avcProfileLevel(avcC: Data([1, 200, 0, 51]))
        XCTAssertEqual(resolved?.profile, "Profile 200")
        XCTAssertEqual(resolved?.level, "L5.1")
    }

    func testTruncatedAVCAtomReturnsNil() {
        XCTAssertNil(CastMediaProbe.avcProfileLevel(avcC: Data([1, 100, 0])))
        XCTAssertNil(CastMediaProbe.avcProfileLevel(avcC: Data()))
    }

    // MARK: HEVC (H.265) hvcC parsing

    func testHEVCConfigurationAtomResolvesProfileAndLevel() {
        // 13-byte header: byte 1 packs profile_idc in its low 5 bits,
        // byte 12 is general_level_idc. profile=1 (Main), level=120 (4.0).
        var bytes = [UInt8](repeating: 0, count: 13)
        bytes[1] = 0x01
        bytes[12] = 120
        let resolved = CastMediaProbe.hevcProfileLevel(hvcC: Data(bytes))
        XCTAssertEqual(resolved?.profile, "Main")
        XCTAssertEqual(resolved?.level, "4.0")
    }

    func testHEVCTierFlagDoesNotClobberProfileIdc() {
        var bytes = [UInt8](repeating: 0, count: 13)
        // tier flag set (bit 5) + profile_idc=2 (Main 10)
        bytes[1] = 0x22
        bytes[12] = 153 // level 5.1
        let resolved = CastMediaProbe.hevcProfileLevel(hvcC: Data(bytes))
        XCTAssertEqual(resolved?.profile, "Main 10")
        XCTAssertEqual(resolved?.level, "5.1")
    }

    func testTruncatedHEVCAtomReturnsNil() {
        XCTAssertNil(CastMediaProbe.hevcProfileLevel(hvcC: Data([UInt8](repeating: 0, count: 12))))
        XCTAssertNil(CastMediaProbe.hevcProfileLevel(hvcC: Data()))
    }

    // MARK: wire payload

    func testProbeInfoWireCarriesEveryField() {
        let info = CastMediaProbeInfo(
            videoCodec: "hvc1",
            videoCodecName: "H.265/HEVC",
            profile: "Main",
            level: "4.0",
            width: 1920,
            height: 1080,
            frameRate: 25,
            bitRate: 1_500_000,
            durationSeconds: 135.5,
            audioCodec: "mp4a",
            audioCodecName: "AAC",
            audioSampleRate: 44100,
            audioChannels: 2
        )
        let wire = info.wire
        XCTAssertEqual(wire["videoCodec"] as? String, "hvc1")
        XCTAssertEqual(wire["videoCodecName"] as? String, "H.265/HEVC")
        XCTAssertEqual(wire["profile"] as? String, "Main")
        XCTAssertEqual(wire["level"] as? String, "4.0")
        XCTAssertEqual(wire["width"] as? Int, 1920)
        XCTAssertEqual(wire["height"] as? Int, 1080)
        XCTAssertEqual(wire["frameRate"] as? Double, 25)
        XCTAssertEqual(wire["bitRate"] as? Double, 1_500_000)
        XCTAssertEqual(wire["durationSeconds"] as? Double, 135.5)
        XCTAssertEqual(wire["audioCodec"] as? String, "mp4a")
        XCTAssertEqual(wire["audioSampleRate"] as? Double, 44100)
        XCTAssertEqual(wire["audioChannels"] as? Int, 2)
    }
}
