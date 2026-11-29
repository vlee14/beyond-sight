package com.beyondsight.app

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.view.WindowManager
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.*
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.*
import androidx.compose.runtime.*
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.rotate
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import java.util.Locale

class MainActivity : ComponentActivity() {
    private val viewModel: BeyondSightViewModel by viewModels()

    private val permissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions()
    ) {
        viewModel.startSensors()
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // Keep screen awake so the phone can sit stationary and track motion continuously
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)

        val requiredPerms = buildList {
            add(Manifest.permission.ACCESS_FINE_LOCATION)
            add(Manifest.permission.ACCESS_COARSE_LOCATION)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                add(Manifest.permission.BLUETOOTH_SCAN)
                add(Manifest.permission.BLUETOOTH_CONNECT)
            }
        }
        val missing = requiredPerms.filter {
            ContextCompat.checkSelfPermission(this, it) != PackageManager.PERMISSION_GRANTED
        }
        if (missing.isEmpty()) {
            viewModel.startSensors()
        } else {
            permissionLauncher.launch(missing.toTypedArray())
        }

        setContent {
            MaterialTheme(colorScheme = darkColorScheme(primary = Color(0xFF22D3EE))) {
                BeyondSightAndroidScreen(viewModel)
            }
        }
    }

    override fun onStart() {
        super.onStart()
        viewModel.resumeSensors()
    }

    override fun onStop() {
        super.onStop()
        viewModel.pauseSensors()
    }
}

private val RingRadiiMeters = floatArrayOf(2f, 4f)
private val RingStroke = Stroke(width = 2f)

@Composable
fun BeyondSightAndroidScreen(viewModel: BeyondSightViewModel) {
    val state by viewModel.uiState.collectAsStateWithLifecycle()
    var selectedTab by remember { mutableIntStateOf(0) }

    Scaffold(
        containerColor = Color(0xFF070B12),
        bottomBar = {
            NavigationBar(containerColor = Color(0xFF0D1524)) {
                NavigationBarItem(
                    selected = selectedTab == 0,
                    onClick = { selectedTab = 0 },
                    label = { Text("Radar") },
                    icon = { Text("◎", fontSize = 18.sp) }
                )
                NavigationBarItem(
                    selected = selectedTab == 1,
                    onClick = { selectedTab = 1 },
                    label = { Text("Sources & Sync") },
                    icon = { Text("⇄", fontSize = 18.sp) }
                )
            }
        }
    ) { padding ->
        Column(
            modifier = Modifier
                .fillMaxSize()
                .padding(padding)
                .padding(14.dp),
            verticalArrangement = Arrangement.spacedBy(12.dp)
        ) {
            StatusHeader(state)

            if (selectedTab == 0) {
                RadarCanvasCard(
                    links = state.activeLinks,
                    target = state.target,
                    isArmed = state.imuStationary,
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f)
                )

                Row(horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                    Button(
                        onClick = { viewModel.toggleBaselineLock() },
                        modifier = Modifier.weight(1f),
                        colors = ButtonDefaults.buttonColors(
                            containerColor = if (state.baselineLocked) Color(0xFF34D399) else Color(0xFF22D3EE),
                            contentColor = Color(0xFF04131C)
                        )
                    ) {
                        Text(if (state.baselineLocked) "Baseline Saved" else "Save Baseline", fontWeight = FontWeight.Bold)
                    }
                    OutlinedButton(onClick = { viewModel.saveWorkspace() }) {
                        Text("Save Map")
                    }
                }
            } else {
                SyncCard(state)
                LazyColumn(
                    modifier = Modifier.weight(1f),
                    verticalArrangement = Arrangement.spacedBy(8.dp)
                ) {
                    items(state.activeLinks, key = { it.id }) { link ->
                        Surface(
                            color = Color(0xFF0E1624),
                            shape = RoundedCornerShape(12.dp)
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(12.dp),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically
                            ) {
                                Column {
                                    Text(link.name, color = Color.White, fontWeight = FontWeight.SemiBold, fontSize = 14.sp)
                                    Text(
                                        "${link.rssi.toInt()} dBm • (${String.format(Locale.US, "%.1f", link.x)}m, ${String.format(Locale.US, "%.1f", link.y)}m)",
                                        color = Color(0xFF94A3B8),
                                        fontFamily = FontFamily.Monospace,
                                        fontSize = 11.sp
                                    )
                                }
                                Text(
                                    "Z ${String.format(Locale.US, "%.1f", link.zScore)}",
                                    color = if (link.zScore >= 2.5) Color(0xFFF87171) else Color(0xFF22D3EE),
                                    fontFamily = FontFamily.Monospace,
                                    fontWeight = FontWeight.Bold
                                )
                            }
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun StatusHeader(state: RadarUiState) {
    val accent = when {
        !state.imuStationary -> Color(0xFF22D3EE)
        state.throughWallDetected -> Color(0xFFF87171)
        state.maxIntensity >= 0.32 -> Color(0xFFFB923C)
        else -> Color(0xFF34D399)
    }
    val headline = when {
        !state.imuStationary -> if (state.stillProgress > 0.05f) "Stabilizing…" else "Set Phone Still"
        state.throughWallDetected -> "Through-Wall • ${state.target?.classification ?: "Motion"}"
        state.maxIntensity >= 0.32 -> state.target?.classification ?: "Motion Detected"
        else -> "Room Quiet"
    }
    val subline = state.target?.takeIf { state.imuStationary }?.let { t ->
        "${String.format(Locale.US, "%.1f×%.1fm", t.semiMajorMeters * 2, t.semiMinorMeters * 2)} • ${state.activeLinks.size} anchors"
    } ?: "${state.activeLinks.size} Wi-Fi/BLE anchors • ${state.coreVersion}"

    Surface(color = Color(0xFF0E1624), shape = RoundedCornerShape(14.dp)) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 14.dp, vertical = 11.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween
        ) {
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(10.dp)) {
                Box(modifier = Modifier.size(10.dp).background(accent, CircleShape))
                Column {
                    Text(headline, color = accent, fontWeight = FontWeight.Bold, fontSize = 15.sp)
                    Text(subline, color = Color(0xFF94A3B8), fontSize = 11.sp)
                }
            }
            Text("${state.packetCount} pkts", color = Color(0xFF94A3B8), fontFamily = FontFamily.Monospace, fontSize = 11.sp)
        }
    }
}

@Composable
private fun RadarCanvasCard(
    links: List<AnchorSummary>,
    target: TargetSummary?,
    isArmed: Boolean,
    modifier: Modifier = Modifier
) {
    Surface(
        modifier = modifier,
        color = Color(0xFF0A1220),
        shape = RoundedCornerShape(18.dp)
    ) {
        Canvas(modifier = Modifier.fillMaxSize()) {
            val cx = size.width * 0.5f
            val cy = size.height * 0.5f
            val scale = (minOf(size.width, size.height) * 0.42f) / 5.5f

            // Subtle range rings (2m & 4m)
            for (r in RingRadiiMeters) {
                drawCircle(
                    color = Color(0xFF22D3EE).copy(alpha = 0.12f),
                    radius = r * scale,
                    center = Offset(cx, cy),
                    style = RingStroke
                )
            }

            // Links & Anchor Dots
            for (link in links) {
                val px = cx + (link.x.toFloat() * scale)
                val py = cy - (link.y.toFloat() * scale)
                val disrupted = isArmed && link.zScore >= 1.8
                val lineColor = when {
                    !disrupted -> Color(0xFF22D3EE).copy(alpha = 0.16f)
                    link.zScore >= 2.5 -> Color(0xFFF87171)
                    else -> Color(0xFFFB923C)
                }
                drawLine(lineColor, Offset(cx, cy), Offset(px, py), strokeWidth = if (disrupted) 5f else 2f)
                if (disrupted) {
                    drawCircle(lineColor.copy(alpha = 0.25f), radius = 34f, center = Offset((cx + px) * 0.5f, (cy + py) * 0.5f))
                }
                drawCircle(Color(0xFF34D399), radius = 9f, center = Offset(px, py))
            }

            // Oriented 2D Target Footprint Ellipse
            if (isArmed && target != null) {
                val tx = cx + (target.x.toFloat() * scale)
                val ty = cy - (target.y.toFloat() * scale)
                val rx = maxOf(14f, target.semiMajorMeters.toFloat() * scale)
                val ry = maxOf(10f, target.semiMinorMeters.toFloat() * scale)
                val deg = -Math.toDegrees(target.orientationRadians).toFloat()
                val tColor = if (target.classification == "Small / Gesture") Color(0xFFFACC15) else Color(0xFFF87171)
                rotate(degrees = deg, pivot = Offset(tx, ty)) {
                    drawOval(
                        color = tColor.copy(alpha = 0.22f),
                        topLeft = Offset(tx - rx, ty - ry),
                        size = Size(rx * 2f, ry * 2f)
                    )
                    drawOval(
                        color = tColor,
                        topLeft = Offset(tx - rx, ty - ry),
                        size = Size(rx * 2f, ry * 2f),
                        style = RingStroke
                    )
                }
            }

            // Phone center beacon
            drawCircle(Color(0xFF22D3EE).copy(alpha = 0.28f), radius = 22f, center = Offset(cx, cy))
            drawCircle(Color.White, radius = 8f, center = Offset(cx, cy))
        }
    }
}

@Composable
private fun SyncCard(state: RadarUiState) {
    Surface(color = Color(0xFF0E1624), shape = RoundedCornerShape(14.dp)) {
        Column(modifier = Modifier.fillMaxWidth().padding(14.dp), verticalArrangement = Arrangement.spacedBy(4.dp)) {
            Text("Web Studio Live Stream", color = Color.White, fontWeight = FontWeight.Bold, fontSize = 14.sp)
            Text(state.serverUrl, color = Color(0xFF22D3EE), fontFamily = FontFamily.Monospace, fontSize = 13.sp)
            Text("Open Beyond Sight Studio on PC and click Stream Live -> Auto-Find", color = Color(0xFF94A3B8), fontSize = 11.sp)
        }
    }
}
