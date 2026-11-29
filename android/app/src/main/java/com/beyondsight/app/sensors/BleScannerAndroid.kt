package com.beyondsight.app.sensors

import android.annotation.SuppressLint
import android.bluetooth.BluetoothManager
import android.bluetooth.le.ScanCallback
import android.bluetooth.le.ScanResult
import android.bluetooth.le.ScanSettings
import android.content.Context
import android.util.Log
import java.util.concurrent.atomic.AtomicBoolean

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
    context: Context,
    private val onObservation: (RfObservation) -> Unit
) {
    private val appContext = context.applicationContext
    private val scanning = AtomicBoolean(false)
    private val callback = object : ScanCallback() {
        @SuppressLint("MissingPermission")
        override fun onScanResult(callbackType: Int, result: ScanResult) {
            val rssi = result.rssi.toDouble()
            if (rssi >= 0.0 || rssi <= -115.0) return
            val addr = result.device?.address ?: return
            // Prefer advertisement deviceName (requires no BLUETOOTH_CONNECT); guard device.name safely.
            val advName = result.scanRecord?.deviceName?.takeIf { it.isNotBlank() }
                ?: runCatching { result.device?.name }.getOrNull()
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

        override fun onScanFailed(errorCode: Int) {
            scanning.set(false)
            Log.w("BleScannerAndroid", "BLE scan failed with errorCode=$errorCode")
        }
    }

    @SuppressLint("MissingPermission")
    fun start() {
        if (!scanning.compareAndSet(false, true)) return
        val mgr = appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager
        val scanner = mgr?.adapter?.bluetoothLeScanner
        if (scanner == null) {
            scanning.set(false)
            return
        }
        val settings = ScanSettings.Builder()
            .setScanMode(ScanSettings.SCAN_MODE_LOW_LATENCY)
            .build()
        runCatching {
            scanner.startScan(null, settings, callback)
        }.onFailure {
            scanning.set(false)
            Log.w("BleScannerAndroid", "startScan failed", it)
        }
    }

    @SuppressLint("MissingPermission")
    fun stop() {
        if (!scanning.compareAndSet(true, false)) return
        val mgr = appContext.getSystemService(Context.BLUETOOTH_SERVICE) as? BluetoothManager ?: return
        runCatching {
            mgr.adapter?.bluetoothLeScanner?.stopScan(callback)
        }.onFailure {
            Log.w("BleScannerAndroid", "stopScan failed", it)
        }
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
