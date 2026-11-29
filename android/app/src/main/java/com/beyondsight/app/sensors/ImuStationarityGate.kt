package com.beyondsight.app.sensors

import android.content.Context
import android.hardware.Sensor
import android.hardware.SensorEvent
import android.hardware.SensorEventListener
import android.hardware.SensorManager
import kotlin.math.sqrt

/**
 * 2.5-second Schmitt-trigger IMU stationarity gate matching the iOS MotionGateService.
 */
class ImuStationarityGate(
    context: Context,
    private val onStateChanged: (isStationary: Boolean, progress: Float) -> Unit
) : SensorEventListener {
    private val sensorManager = context.getSystemService(Context.SENSOR_SERVICE) as? SensorManager
    private var lastAccelMag = 0.0
    private var lastGyroMag = 0.0
    private var quietSinceMs: Long? = null
    private val requiredQuietMs = 2500L

    fun start() {
        val accel = sensorManager?.getDefaultSensor(Sensor.TYPE_LINEAR_ACCELERATION)
        val gyro = sensorManager?.getDefaultSensor(Sensor.TYPE_GYROSCOPE)
        accel?.let { sensorManager?.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
        gyro?.let { sensorManager?.registerListener(this, it, SensorManager.SENSOR_DELAY_UI) }
    }

    fun stop() {
        sensorManager?.unregisterListener(this)
    }

    override fun onSensorChanged(event: SensorEvent) {
        val mag = sqrt(
            (event.values[0] * event.values[0] +
                event.values[1] * event.values[1] +
                event.values[2] * event.values[2]).toDouble()
        )
        when (event.sensor.type) {
            Sensor.TYPE_LINEAR_ACCELERATION -> lastAccelMag = mag / 9.81 // normalize to g
            Sensor.TYPE_GYROSCOPE -> lastGyroMag = mag
        }

        val now = System.currentTimeMillis()
        val movedNow = lastAccelMag > 0.055 || lastGyroMag > 0.22
        val strictlyQuiet = lastAccelMag < 0.032 && lastGyroMag < 0.08

        if (movedNow) {
            quietSinceMs = null
            onStateChanged(false, 0f)
        } else if (strictlyQuiet) {
            val start = quietSinceMs ?: now.also { quietSinceMs = it }
            val elapsed = (now - start).coerceAtLeast(0L)
            val progress = (elapsed.toFloat() / requiredQuietMs.toFloat()).coerceIn(0f, 1f)
            onStateChanged(elapsed >= requiredQuietMs, progress)
        }
    }

    override fun onAccuracyChanged(sensor: Sensor?, accuracy: Int) = Unit
}
