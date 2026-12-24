package com.duanju.duanju_app

import android.os.Build

/**
 * Android 模拟器启发式判定（spec: emulator-black-screen-fix，Task 4）。
 *
 * 纯字符串信号判定，不依赖电话/传感器等 PackageManager 特性：
 * 1. [Build.HARDWARE] 命中 goldfish/ranchu/vbox 等模拟器虚拟硬件 → 确定性信号；
 * 2. 指纹、产品名、型号、品牌、设备名、主板、厂商中至少两个字段命中
 *    模拟器关键字（generic/ranchu/goldfish/sdk_gphone/sdk_google/emulator/vbox/genymotion）。
 *
 * 多信号组合是为了避免把真机误判为模拟器：单一字段出现 generic 等字样
 * （个别 OEM 定制 ROM）不足以改变播放默认行为。
 */

private val EMULATOR_HINT = Regex(
    "generic|ranchu|goldfish|sdk_gphone|sdk_google|emulator|vbox|genymotion",
    RegexOption.IGNORE_CASE,
)

private val EMULATOR_HARDWARE = setOf("goldfish", "ranchu", "ranchu64", "vbox86", "vbox86p")

internal fun detectEmulator(
    fingerprint: String?,
    product: String?,
    model: String?,
    brand: String?,
    device: String?,
    hardware: String?,
    board: String?,
    manufacturer: String?,
): Boolean {
    val hardwareValue = hardware?.lowercase().orEmpty()
    if (hardwareValue in EMULATOR_HARDWARE) return true

    val hintFields = listOf(fingerprint, product, model, brand, device, board, manufacturer)
    val hits = hintFields.count { value ->
        !value.isNullOrBlank() && EMULATOR_HINT.containsMatchIn(value)
    }
    return hits >= 2
}

internal fun isEmulatorDevice(): Boolean = detectEmulator(
    fingerprint = Build.FINGERPRINT,
    product = Build.PRODUCT,
    model = Build.MODEL,
    brand = Build.BRAND,
    device = Build.DEVICE,
    hardware = Build.HARDWARE,
    board = Build.BOARD,
    manufacturer = Build.MANUFACTURER,
)
