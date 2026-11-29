package com.beyondsight.app.sensors

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat

/**
 * Android passive multi-AP Wi-Fi RSSI scanner.
 * Deduplicates cached Android scan results via `ScanResult.timestamp` (µs since boot)
 * and respects Android 9+ foreground scan throttling (4 scans / 2 min).
 */
class WifiScannerAndroid(
    context: Context,
    private val onObservation: (RfObservation) -> Unit
) {
    private val appContext = context.applicationContext
    private val wifiManager = appContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val handler = Handler(Looper.getMainLooper())
    private val lastSeenTimestampUs = HashMap<String, Long>()
    private var running = false

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            val updated = intent?.getBooleanExtra(WifiManager.EXTRA_RESULTS_UPDATED, false) ?: false
            if (updated) {
                emitFreshScanResults()
            }
        }
    }

    private val pollRunnable = object : Runnable {
        @Suppress("DEPRECATION")
        override fun run() {
            if (!running) return
            emitFreshScanResults()
            runCatching { wifiManager?.startScan() }
            // Pace active scans to 30s (4 scans / 2 min Android 9+ foreground limit).
            handler.postDelayed(this, 30_000L)
        }
    }

    fun start() {
        if (running || wifiManager == null) return
        running = true
        runCatching {
            ContextCompat.registerReceiver(
                appContext,
                receiver,
                IntentFilter(WifiManager.SCAN_RESULTS_AVAILABLE_ACTION),
                ContextCompat.RECEIVER_NOT_EXPORTED
            )
        }
        handler.post(pollRunnable)
    }

    fun stop() {
        if (!running) return
        running = false
        handler.removeCallbacks(pollRunnable)
        runCatching { appContext.unregisterReceiver(receiver) }
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun emitFreshScanResults() {
        val results = runCatching { wifiManager?.scanResults }.getOrNull() ?: return
        val nowSec = System.currentTimeMillis() / 1000.0
        for (ap in results) {
            val rssi = ap.level.toDouble()
            if (rssi >= 0.0 || rssi <= -115.0) continue
            val bssid = ap.BSSID ?: continue
            val tsUs = ap.timestamp
            val prevUs = lastSeenTimestampUs[bssid] ?: 0L
            if (tsUs <= prevUs) continue
            lastSeenTimestampUs[bssid] = tsUs

            val ssid = ap.SSID?.takeIf { it.isNotBlank() } ?: "Wi-Fi ${bssid.takeLast(5)}"
            val band = if (ap.frequency >= 5000) "5 GHz Wi-Fi" else "2.4 GHz Wi-Fi"
            onObservation(
                RfObservation(
                    emitterId = "wifi-$bssid",
                    name = ssid,
                    vendor = band,
                    kind = "Wi-Fi AP",
                    rssi = rssi,
                    txPower = -45.0,
                    timestampSeconds = nowSec
                )
            )
        }
    }
}
