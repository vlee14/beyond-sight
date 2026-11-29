package com.beyondsight.app.sensors

import android.annotation.SuppressLint
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.Looper

/**
 * Android passive multi-AP Wi-Fi RSSI scanner.
 * Unlike iOS, stock Android exposes surrounding 2.4 GHz & 5 GHz Wi-Fi AP RSSI via WifiManager,
 * feeding true multi-router Wi-Fi signals into the shared Rust BeyondSightEngine alongside BLE!
 */
class WifiScannerAndroid(
    private val context: Context,
    private val onObservation: (RfObservation) -> Unit
) {
    private val wifiManager = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
    private val handler = Handler(Looper.getMainLooper())
    private var running = false

    private val receiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            emitCachedScanResults()
        }
    }

    private val pollRunnable = object : Runnable {
        @Suppress("DEPRECATION")
        override fun run() {
            if (!running) return
            emitCachedScanResults()
            runCatching { wifiManager?.startScan() }
            // Android throttles active scans (~4 per 2 min in foreground), so read cached results every 5s.
            handler.postDelayed(this, 5000L)
        }
    }

    fun start() {
        if (running || wifiManager == null) return
        running = true
        runCatching {
            context.registerReceiver(receiver, IntentFilter(WifiManager.SCAN_RESULTS_AVAILABLE_ACTION))
        }
        handler.post(pollRunnable)
    }

    fun stop() {
        if (!running) return
        running = false
        handler.removeCallbacks(pollRunnable)
        runCatching { context.unregisterReceiver(receiver) }
    }

    @SuppressLint("MissingPermission")
    @Suppress("DEPRECATION")
    private fun emitCachedScanResults() {
        val results = runCatching { wifiManager?.scanResults }.getOrNull() ?: return
        val nowSec = System.currentTimeMillis() / 1000.0
        for (ap in results) {
            val rssi = ap.level.toDouble()
            if (rssi >= 0.0 || rssi <= -115.0) continue
            val bssid = ap.BSSID ?: continue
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
