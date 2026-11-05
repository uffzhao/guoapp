package com.duanju.duanju_app

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class EmulatorDetectorTest {

    // 本机 AVD Medium_Phone_API_36.1（android-36.1 playstore arm64-v8a）实测 Build.* 快照
    @Test
    fun detectsLocalGphoneEmulatorSnapshot() {
        assertTrue(
            detectEmulator(
                fingerprint = "google/sdk_gphone64_arm64/emu64a:16/BE4B.251210.005/14574095:user/release-keys",
                product = "sdk_gphone64_arm64",
                model = "sdk_gphone64_arm64",
                brand = "google",
                device = "emu64a",
                hardware = "ranchu",
                board = "goldfish_arm64",
                manufacturer = "Google",
            ),
        )
    }

    // 当前 USB 连接真机 HUAWEI BAL-AL00（Adreno 660，hardware=qcom）实测快照
    @Test
    fun keepsHuaweiPhysicalPhoneSnapshotPhysical() {
        assertFalse(
            detectEmulator(
                fingerprint = "HUAWEI/BAL-AL00A/HWBAL:12/HUAWEIBAL-AL00A/104.2.0.203C27:user/release-keys",
                product = "BAL-AL00A",
                model = "BAL-AL00",
                brand = "HUAWEI",
                device = "HWBAL",
                hardware = "qcom",
                board = "BAL",
                manufacturer = "HUAWEI",
            ),
        )
    }

    @Test
    fun detectsGoldfishAndRanchuHardwareAlone() {
        assertTrue(detectEmulator(null, null, null, null, null, "goldfish", null, null))
        assertTrue(detectEmulator(null, null, null, null, null, "ranchu", null, null))
        assertTrue(detectEmulator(null, null, null, null, null, "RANCHU", null, null))
    }

    @Test
    fun detectsVirtualBoxAndGenymotionHardware() {
        assertTrue(detectEmulator(null, null, null, null, null, "vbox86", null, null))
        assertTrue(detectEmulator(null, null, null, null, null, "vbox86p", null, null))
    }

    @Test
    fun detectsClassicGenericAospImageByMultipleHints() {
        assertTrue(
            detectEmulator(
                fingerprint = "generic/sdk/generic:10/QP1A.190711.020/eng:eng/test-keys",
                product = "sdk",
                model = "Android SDK built for x86",
                brand = "generic",
                device = "generic",
                hardware = "goldfish",
                board = "",
                manufacturer = "unknown",
            ),
        )
        // brand/device 双 generic 也应命中（即便 hardware 不是 goldfish）
        assertTrue(
            detectEmulator(
                fingerprint = "",
                product = "",
                model = "",
                brand = "generic_x86",
                device = "generic_x86",
                hardware = "",
                board = "",
                manufacturer = "",
            ),
        )
    }

    @Test
    fun detectsGenymotionByManufacturerAndProductHints() {
        assertTrue(
            detectEmulator(
                fingerprint = "generic/vbox86p/vbox86p:9/...:user/test-keys",
                product = "vbox86p",
                model = "Samsung Galaxy S10",
                brand = "Genymotion",
                device = "vbox86p",
                hardware = "vbox86",
                board = "vbox86p",
                manufacturer = "Genymotion",
            ),
        )
    }

    @Test
    fun singleHintAloneIsNotEnoughToAvoidPhysicalFalsePositive() {
        // 仅有一个字段出现 emulator 字样（可能是 OEM ROM 代号），真机不得被误判
        assertFalse(
            detectEmulator(
                fingerprint = "OEM/emulator-edition/phone:15/abc:user/release-keys",
                product = "real_phone",
                model = "REAL X1",
                brand = "REAL",
                device = "realx1",
                hardware = "qcom",
                board = "realboard",
                manufacturer = "REAL",
            ),
        )
    }

    @Test
    fun unknownOrBlankFieldsMeanPhysicalDevice() {
        assertFalse(detectEmulator(null, null, null, null, null, null, null, null))
        assertFalse(detectEmulator("", "", "", "", "", "", "", ""))
        assertFalse(
            detectEmulator("unknown", "unknown", "unknown", "unknown", "unknown", "", "", "unknown"),
        )
    }
}
