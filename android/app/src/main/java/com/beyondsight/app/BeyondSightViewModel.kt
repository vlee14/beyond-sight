package com.beyondsight.app

import android.app.Application
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.beyondsight.app.sensors.BleScannerAndroid
import com.beyondsight.app.sensors.ImuStationarityGate
import com.beyondsight.app.sensors.LocalHttpSyncServer
import com.beyondsight.app.sensors.RfObservation
import com.beyondsight.app.sensors.WifiScannerAndroid
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.launch
import org.json.JSONObject
import uniffi.beyond_sight_core.BeyondSightEngine
import uniffi.beyond_sight_core.beyondSightCoreVersion
import java.io.File
import java.util.concurrent.ConcurrentLinkedQueue

data class AnchorSummary(
    val id: String,
    val name: String,
    val rssi: Double,
    val zScore: Double,
    val x: Double,
    val y: Double,
    val isThroughWall: Boolean
)

data class RadarUiState(
    val coreVersion: String = "",
    val serverUrl: String = "Starting…",
    val imuStationary: Boolean = false,
    val stillProgress: Float = 0f,
    val baselineLocked: Boolean = false,
    val maxIntensity: Double = 0.0,
    val throughWallDetected: Boolean = false,
    val activeLinks: List<AnchorSummary> = emptyList(),
    val packetCount: Int = 0
)

class BeyondSightViewModel(application: Application) : AndroidViewModel(application) {
    private val engine = BeyondSightEngine()
    private val workspaceFile = File(application.filesDir, "beyond_sight_workspace.json")
    private val logLines = ConcurrentLinkedQueue<String>()

    @Volatile private var latestLiveJson: ByteArray = "{}".toByteArray()
    @Volatile private var imuStationary: Boolean = false
    @Volatile private var stillProgress: Float = 0f
    @Volatile private var packetCounter: Int = 0
    @Volatile private var baselineLocked: Boolean = false

    private val _uiState = MutableStateFlow(RadarUiState(coreVersion = beyondSightCoreVersion()))
    val uiState: StateFlow<RadarUiState> = _uiState.asStateFlow()

    private val bleScanner = BleScannerAndroid(application) { obs -> handleObservation(obs) }
    private val wifiScanner = WifiScannerAndroid(application) { obs -> handleObservation(obs) }
    private val imuGate = ImuStationarityGate(application) { still, progress ->
        imuStationary = still
        stillProgress = progress
    }

    private val syncServer = LocalHttpSyncServer(
        port = 8787,
        statusProvider = {
            """{"ok":true,"core":"${beyondSightCoreVersion()}","packets":$packetCounter,"imuStationary":$imuStationary}"""
                .toByteArray()
        },
        liveProvider = { latestLiveJson },
        snapshotProvider = { engine.exportWorkspaceJson().toByteArray() },
        logsProvider = { logLines.joinToString("\n").toByteArray() }
    )

    init {
        if (workspaceFile.exists()) {
            runCatching { engine.importWorkspaceJson(workspaceFile.readText()) }
        }
        val url = syncServer.start()
        _uiState.value = _uiState.value.copy(serverUrl = url)
        imuGate.start()

        viewModelScope.launch {
            while (true) {
                delay(200L)
                tickEngine()
            }
        }
    }

    fun startSensors() {
        bleScanner.start()
        wifiScanner.start()
    }

    fun toggleBaselineLock() {
        baselineLocked = !baselineLocked
        if (baselineLocked) {
            engine.lockBaselines()
        } else {
            engine.unlockBaselines()
        }
        saveWorkspace()
    }

    fun saveWorkspace() {
        runCatching { workspaceFile.writeText(engine.exportWorkspaceJson()) }
    }

    private fun handleObservation(obs: RfObservation) {
        packetCounter += 1
        engine.ingestSample(
            emitterId = obs.emitterId,
            name = obs.name,
            vendor = obs.vendor,
            kind = obs.kind,
            rssi = obs.rssi,
            txPower = obs.txPower ?: -59.0,
            hasTxPower = obs.txPower != null,
            timestamp = obs.timestampSeconds,
            phoneStationary = imuStationary
        )
        val line = """{"type":"ble","ts":${obs.timestampSeconds},"id":"${obs.emitterId}","name":"${obs.name.replace("\"", "'")}","vendor":"${obs.vendor}","kind":"${obs.kind}","rssi":${obs.rssi},"rxX":0,"rxY":0,"still":$imuStationary}"""
        logLines.add(line)
        while (logLines.size > 4000) logLines.poll()
    }

    private fun tickEngine() {
        val now = System.currentTimeMillis() / 1000.0
        val mode = if (baselineLocked) "fused" else "variance"
        val jsonStr = engine.tickRtiJson(mode, now, imuStationary)
        latestLiveJson = jsonStr.toByteArray()

        runCatching {
            val root = JSONObject(jsonStr)
            val rti = root.getJSONObject("rtiFrame")
            val linksArr = root.getJSONArray("activeLinks")
            val parsedLinks = mutableListOf<AnchorSummary>()
            for (i in 0 until linksArr.length()) {
                val obj = linksArr.getJSONObject(i)
                val pos = obj.getJSONObject("emitterPosition")
                parsedLinks.add(
                    AnchorSummary(
                        id = obj.getString("emitterId"),
                        name = obj.getString("emitterName"),
                        rssi = obj.getDouble("rawRssi"),
                        zScore = obj.getDouble("motionZScore"),
                        x = pos.getDouble("x"),
                        y = pos.getDouble("y"),
                        isThroughWall = obj.getBoolean("isThroughWall")
                    )
                )
            }
            _uiState.value = _uiState.value.copy(
                imuStationary = imuStationary,
                stillProgress = stillProgress,
                baselineLocked = baselineLocked,
                maxIntensity = rti.getDouble("maxIntensity"),
                throughWallDetected = rti.getBoolean("throughWallDetected"),
                activeLinks = parsedLinks,
                packetCount = packetCounter
            )
        }
    }

    override fun onCleared() {
        super.onCleared()
        bleScanner.stop()
        wifiScanner.stop()
        imuGate.stop()
        syncServer.stop()
    }
}
