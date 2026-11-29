package com.beyondsight.app.sensors

import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context

data class RfObservation(
    val emitterId: String,
    val name: String,
    val vendor: String,
    val kind: String,
    val rssi: Double,
    val txPower: Double?,
    val timestampSeconds: Double
)

class BleScannerAndroid(
    private val context: Context,
    private val onObservation: (RfObservation) -> Unit
) {
    private var scanning = false
    private val callback = object : ScanCallback() {
        @SuppressLint("MissingPermission")
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val rssi = result.rssi.toDouble()
            if (rssi >= 0.0 || rssi <= -115.0) return
            val addr = result.device?.address ?: return
            val advName = result.scanRecord?.deviceName ?: result.device?.name
            val displayName = if (!advName.isNullOrBlank()) advName.trim() else "BLE ${addr.takeLast(5)}"
            val tx = result.scanRecord?.txPowerLevel?.takeIf { it != Int.MIN_VALUE }?.toDouble()
            val nowSec = System.currentTimeMillis() / 1000.0

            onObservation(
                RfObservation(
                    emitterId = "ble-$addr",
                    name = displayName,
                    vendor = "BLE",
                    kind = inferKind(displayName),
                    rssi = rssi,
                    txPower = tx,
                    timestampSeconds = nowSec
                )
            )
        }
    }

    @SuppressLint("MissingPermission")
    fun start() {
        if (scanning) return
        val mgr = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return
        val scanner = mgr.adapter?.bluetoothLeScanner ?: return
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()
        runCatching {
            scanner.startScan(null, settings, callback)
            scanning = true
        }
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        if (!scanning) return
        val mgr = context.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return
        runCatching {
            mgr.adapter?.bluetoothLeScanner?.stopScan(callback)
        }
        scanning = false
    }

    private fun inferKind(name: String): String {
        val lower = name.lowercase()
        return when {
            lower.contains("tv") || lower.contains("oled") -> "Smart TV"
            lower.contains("speaker") || lower.contains("sonos") || lower.contains("nest") || lower.contains("echo") -> "Smart Speaker"
            lower.contains("hue") || lower.contains("bulb") || lower.contains("lamp") -> "Smart Light"
            lower.contains("watch") || lower.contains("buds") || lower.contains("band") -> "Wearable"
            lower.contains("plug") || lower.contains("matter") || lower.contains("esp") -> "IoT Plug / Hub"
            else -> "RF Beacon"
        }
    }
}
