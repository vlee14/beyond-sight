package com.beyondsight.app

import android.app.Application
import android.util.Log
import androidx.lifecycle.AndroidViewModel
import androidx.lifecycle.viewModelScope
import com.beyondsight.app.sensors.BleScannerAndroid
import com.beyondsight.app.sensors.ImuStationarityGate
import com.beyondsight.app.sensors.LocalHttpSyncServer
import com.beyondsight.app.sensors.RfObservation
import com.beyondsight.app.sensors.WifiScannerAndroid
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import org.json.JSONObject
import uniffi.beyond_sight_core.BeyondSightEngine
import uniffi.beyond_sight_core.beyondSightCoreVersion
import java.io.File
import java.util.concurrent.atomic.AtomicInteger

data class AnchorSummary(
    val id: String,
    val name: String,
    val rssi: Double,
    val zScore: Double,
    val x: Double,
    val y: Double,
    val isThroughWall: Boolean
)

data class TargetSummary(
    val x: Double,
    val y: Double,
    val semiMajorMeters: Double,
    val semiMinorMeters: Double,
    val orientationRadians: Double,
    val classification: String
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
    val target: TargetSummary? = null,
    val packetCount: Int = 0
)

class BeyondSightViewModel(application: Application) : AndroidViewModel(application) {
    private val engine = BeyondSightEngine()
    private val workspaceFile = File(application.filesDir, "beyond_sight_workspace.json")
    private val logLock = Any()
    private val logLines = ArrayDeque<String>(4000)

    @Volatile private var latestLiveJson: ByteArray = "{}".toByteArray(Charsets.UTF_8)
    @Volatile private var latestSnapshotJson: ByteArray = "{}".toByteArray(Charsets.UTF_8)
    @Volatile private var imuStationary: Boolean = false
    @Volatile private var stillProgress: Float = 0f
    private val packetCounter = AtomicInteger(0)
    @Volatile private var baselineLocked: Boolean = false
    @Volatile private var sensorsRequested: Boolean = false
    private var tickJob: Job? = null

    private val _uiState = MutableStateFlow(RadarUiState(coreVersion = beyondSightCoreVersion()))
    val uiState: StateFlow<RadarUiState> = _uiState.asStateFlow()

    private val bleScanner = BleScannerAndroid(application) { obs -> enqueueObservation(obs) }
    private val wifiScanner = WifiScannerAndroid(application) { obs -> enqueueObservation(obs) }
    private val imuGate = ImuStationarityGate(application) { still, progress ->
        imuStationary = still
        stillProgress = progress
    }

    private val syncServer = LocalHttpSyncServer(
        port = 8787,
        statusProvider = {
            """{"ok":true,"core":"${beyondSightCoreVersion()}","packets":${packetCounter.get()},"imuStationary":$imuStationary}"""
                .toByteArray(Charsets.UTF_8)
        },
        liveProvider = { latestLiveJson },
        snapshotProvider = { latestSnapshotJson },
        logsProvider = {
            synchronized(logLock) {
                if (logLines.isEmpty()) ByteArray(0)
                else (logLines.joinToString("\n") + "\n").toByteArray(Charsets.UTF_8)
            }
        },
        onClearLogs = {
            synchronized(logLock) { logLines.clear() }
        }
    )

    init {
        viewModelScope.launch(Dispatchers.IO) {
            if (workspaceFile.exists()) {
                runCatching {
                    val savedText = workspaceFile.readText()
                    if (engine.importWorkspaceJson(savedText)) {
                        val root = JSONObject(savedText)
                        val baselines = root.optJSONArray("baselines")
                        var anyLocked = false
                        if (baselines != null) {
                            for (i in 0 until baselines.length()) {
                                if (baselines.optJSONObject(i)?.optBoolean("isLocked", false) == true) {
                                    anyLocked = true
                                    break
                                }
                            }
                        }
                        baselineLocked = anyLocked
                        _uiState.update { it.copy(baselineLocked = anyLocked) }
                    }
                }.onFailure { Log.w(TAG, "Failed to restore workspace", it) }
            }
            latestSnapshotJson = runCatching { engine.exportWorkspaceJson().toByteArray(Charsets.UTF_8) }
                .getOrDefault("{}".toByteArray(Charsets.UTF_8))
            val url = syncServer.start()
            _uiState.update { it.copy(serverUrl = url) }
        }
    }

    fun startSensors() {
        sensorsRequested = true
        resumeSensors()
    }

    fun resumeSensors() {
        imuGate.start()
        if (sensorsRequested) {
            bleScanner.start()
            wifiScanner.start()
        }
        if (tickJob?.isActive != true) {
            tickJob = viewModelScope.launch(Dispatchers.Default) {
                var snapCounter = 0
                while (isActive) {
                    delay(200L)
                    tickEngine(refreshSnapshot = (++snapCounter % 10 == 0))
                }
            }
        }
    }

    fun pauseSensors() {
        tickJob?.cancel()
        tickJob = null
        bleScanner.stop()
        wifiScanner.stop()
        imuGate.stop()
    }

    fun toggleBaselineLock() {
        val next = !baselineLocked
        baselineLocked = next
        _uiState.update { it.copy(baselineLocked = next) }
        viewModelScope.launch(Dispatchers.IO) {
            if (next) engine.lockBaselines() else engine.unlockBaselines()
            persistWorkspaceOnIO()
        }
    }

    fun saveWorkspace() {
        viewModelScope.launch(Dispatchers.IO) {
            persistWorkspaceOnIO()
        }
    }

    private fun persistWorkspaceOnIO() {
        runCatching {
            val json = engine.exportWorkspaceJson()
            latestSnapshotJson = json.toByteArray(Charsets.UTF_8)
            workspaceFile.writeText(json)
        }.onFailure { Log.w(TAG, "Failed to save workspace", it) }
    }

    private fun enqueueObservation(obs: RfObservation) {
        viewModelScope.launch(Dispatchers.Default) {
            handleObservation(obs)
        }
    }

    private fun handleObservation(obs: RfObservation) {
        packetCounter.incrementAndGet()
        val still = imuStationary
        engine.ingestSample(
            emitterId = obs.emitterId,
            name = obs.name,
            vendor = obs.vendor,
            kind = obs.kind,
            rssi = obs.rssi,
            txPower = obs.txPower ?: -59.0,
            hasTxPower = obs.txPower != null,
            timestamp = obs.timestampSeconds,
            phoneStationary = still
        )
        val evtType = if (obs.kind == "Wi-Fi AP") "wifi" else "ble"
        val line = JSONObject().apply {
            put("type", evtType)
            put("ts", obs.timestampSeconds)
            put("id", obs.emitterId)
            put("name", obs.name)
            put("vendor", obs.vendor)
            put("kind", obs.kind)
            put("rssi", obs.rssi)
            put("rxX", 0.0)
            put("rxY", 0.0)
            put("still", still)
        }.toString()
        synchronized(logLock) {
            if (logLines.size >= 4000) logLines.removeFirst()
            logLines.addLast(line)
        }
    }

    private fun tickEngine(refreshSnapshot: Boolean) {
        val now = System.currentTimeMillis() / 1000.0
        val mode = if (baselineLocked) "fused" else "variance"
        val still = imuStationary
        val jsonStr = engine.tickRtiJson(mode, now, still)
        latestLiveJson = jsonStr.toByteArray(Charsets.UTF_8)
        if (refreshSnapshot) {
            latestSnapshotJson = runCatching { engine.exportWorkspaceJson().toByteArray(Charsets.UTF_8) }
                .getOrDefault(latestSnapshotJson)
        }

        runCatching {
            val root = JSONObject(jsonStr)
            val rti = root.getJSONObject("rtiFrame")
            val linksArr = root.getJSONArray("activeLinks")
            val parsedLinks = ArrayList<AnchorSummary>(linksArr.length())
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
            val targetObj = rti.optJSONObject("target")
            val parsedTarget = targetObj?.let { t ->
                val c = t.optJSONObject("center")
                if (c != null) {
                    TargetSummary(
                        x = c.optDouble("x", 0.0),
                        y = c.optDouble("y", 0.0),
                        semiMajorMeters = t.optDouble("semiMajorMeters", 0.35),
                        semiMinorMeters = t.optDouble("semiMinorMeters", 0.25),
                        orientationRadians = t.optDouble("orientationRadians", 0.0),
                        classification = t.optString("classification", "Motion")
                    )
                } else null
            }
            _uiState.update {
                it.copy(
                    imuStationary = still,
                    stillProgress = stillProgress,
                    baselineLocked = baselineLocked,
                    maxIntensity = rti.getDouble("maxIntensity"),
                    throughWallDetected = rti.getBoolean("throughWallDetected"),
                    activeLinks = parsedLinks,
                    target = parsedTarget,
                    packetCount = packetCounter.get()
                )
            }
        }.onFailure { Log.w(TAG, "tickEngine JSON parse failed", it) }
    }

    override fun onCleared() {
        super.onCleared()
        pauseSensors()
        syncServer.stop()
        runCatching { engine.close() }
    }

    companion object {
        private const val TAG = "BeyondSightVM"
    }
}
