package com.beyondsight.app.sensors

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import android.os.SystemClock
import kotlin.math.sqrt

/**
 * 2.5-second Schmitt-trigger IMU stationarity gate matching the iOS MotionGateService.
 * Uses monotonic elapsedRealtime, deadband hysteresis, and accelerometer fallback on devices
 * lacking virtual TYPE_LINEAR_ACCELERATION.
 */
class ImuStationarityGate(
    context: Context,
    private val onStateChanged: (isStationary: Boolean, progress: Float) -> Unit
) : SensorEventListener {
    private val sensorManager = context.applicationContext.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private var running = false
    private var lastAccelMag = 0.0
    private var lastGyroMag = 0.0
    private var gravity = DoubleArray(3)
    private var gravityInit = false
    private var quietElapsedMs = 0L
    private var lastUpdateMs = 0L
    private val requiredQuietMs = 2500L

    fun start() {
        if (running || sensorManager == null) return
        running = true
        quietElapsedMs = 0L
        lastUpdateMs = SystemClock.elapsedRealtime()
        gravityInit = false

        val linearAccel = sensorManager.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION)
        val rawAccel = if (linearAccel == null) sensorManager.getDefaultSensor(Sensor.TYPE_ACCELEROMETER) else null
        val gyro = sensorManager.getDefaultSensor(Sensor.TYPE_GYROSCOPE)

        (linearAccel ?: rawAccel)?.let {
            sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
        }
        gyro?.let {
            sensorManager.registerListener(this, it, SensorManager.SENSOR_DELAY_UI)
        }
    }

    fun stop() {
        if (!running) return
        running = false
        sensorManager?.unregisterListener(this)
    }

    override fun onSensorChanged(event: SensorEvent) {
        when (event.sensor.type) {
            Sensor.TYPE_LINEAR_ACCELERATION -> {
                val mag = sqrt(
                    (event.values[0] * event.values[0] +
                        event.values[1] * event.values[1] +
                        event.values[2] * event.values[2]).toDouble()
                )
                lastAccelMag = mag / 9.81
            }
            Sensor.TYPE_ACCELEROMETER -> {
                val ax = event.values[0].toDouble()
                val ay = event.values[1].toDouble()
                val az = event.values[2].toDouble()
                if (!gravityInit) {
                    gravity[0] = ax; gravity[1] = ay; gravity[2] = az
                    gravityInit = true
                }
                val alpha = 0.85
                gravity[0] = alpha * gravity[0] + (1.0 - alpha) * ax
                gravity[1] = alpha * gravity[1] + (1.0 - alpha) * ay
                gravity[2] = alpha * gravity[2] + (1.0 - alpha) * az
                val lx = ax - gravity[0]
                val ly = ay - gravity[1]
                val lz = az - gravity[2]
                lastAccelMag = sqrt(lx * lx + ly * ly + lz * lz) / 9.81
            }
            Sensor.TYPE_GYROSCOPE -> {
                lastGyroMag = sqrt(
                    (event.values[0] * event.values[0] +
                        event.values[1] * event.values[1] +
                        event.values[2] * event.values[2]).toDouble()
                )
            }
        }

        val now = SystemClock.elapsedRealtime()
        val dt = (now - lastUpdateMs).coerceIn(0L, 500L)
        lastUpdateMs = now

        val movedNow = lastAccelMag > 0.055 || lastGyroMag > 0.22
        val strictlyQuiet = lastAccelMag < 0.032 && lastGyroMag < 0.08

        if (movedNow) {
            quietElapsedMs = 0L
        } else if (strictlyQuiet) {
            quietElapsedMs = (quietElapsedMs + dt).coerceAtMost(requiredQuietMs)
        }
        // Deadband hysteresis: hold quietElapsedMs constant without advancing or resetting.

        val progress = (quietElapsedMs.toFloat() / requiredQuietMs.toFloat()).coerceIn(0f, 1f)
        onStateChanged(quietElapsedMs >= requiredQuietMs, progress)
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}
