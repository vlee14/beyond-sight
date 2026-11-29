import { RadarCanvasRenderer } from "./core/radarCanvas.js";
import { Radar3DRenderer } from "./core/radar3D.js";
import { ReplayEngine } from "./core/replayEngine.js";
import { initCoreBackend } from "./core/coreBridge.js";

const radarCanvas = document.getElementById("radarCanvas");
const scopeCanvas = document.getElementById("scopeCanvas");
const renderer2D = new RadarCanvasRenderer(radarCanvas);
const renderer3D = new Radar3DRenderer(radarCanvas);
const replay = new ReplayEngine();

let viewDimension = "3d"; // Default to stunning 3D reconstruction (toggleable to 2D anytime!)
renderer3D.setEnabled(true);

let appMode = "replay"; // "replay" | "live"
let isPlaying = false;
let playbackSpeed = 1.0;
let lastFrameMs = performance.now();
let selectedEmitterID = null;

let liveTarget = "";
let liveTimer = null;
let currentState = {
  floorPlan: { walls: [], doors: [], objects: [] },
  receiverPosition: { x: 0, y: 0 },
  emitters: [],
  links: [],
  rtiFrame: null,
  isArmed: true
};

// DOM Elements
const statusDot = document.getElementById("statusDot");
const statusLabel = document.getElementById("statusLabel");
const motionStateChip = document.getElementById("motionStateChip");
const coreBackendChip = document.getElementById("coreBackendChip");
const btnToggleDrawer = document.getElementById("btnToggleDrawer");
const inspectorDrawer = document.getElementById("inspectorDrawer");
const btnModeReplay = document.getElementById("btnModeReplay");
const btnModeLive = document.getElementById("btnModeLive");
const replaySourceControls = document.getElementById("replaySourceControls");
const liveSourceControls = document.getElementById("liveSourceControls");
const captureSelect = document.getElementById("captureSelect");
const btnPullNow = document.getElementById("btnPullNow");
const liveTargetInput = document.getElementById("liveTargetInput");
const btnDiscover = document.getElementById("btnDiscover");
const btnConnectLive = document.getElementById("btnConnectLive");
const timelineBar = document.getElementById("timelineBar");
const btnPlayPause = document.getElementById("btnPlayPause");
const timeScrubber = document.getElementById("timeScrubber");
const timeReadout = document.getElementById("timeReadout");
const speedSelect = document.getElementById("speedSelect");
const hudWalls = document.getElementById("hudWalls");
const hudAnchors = document.getElementById("hudAnchors");
const hudPeak = document.getElementById("hudPeak");
const btnResetView = document.getElementById("btnResetView");
const btnView2D = document.getElementById("btnView2D");
const btnView3D = document.getElementById("btnView3D");
const rtiModeSelect = document.getElementById("rtiModeSelect");
const minRssiSlider = document.getElementById("minRssiSlider");
const minRssiVal = document.getElementById("minRssiVal");
const noiseFloorSlider = document.getElementById("noiseFloorSlider");
const noiseFloorVal = document.getElementById("noiseFloorVal");
const chkMedian3 = document.getElementById("chkMedian3");
const chkLinks = document.getElementById("chkLinks");
const chkFresnel = document.getElementById("chkFresnel");
const chkLabels = document.getElementById("chkLabels");
const anchorList = document.getElementById("anchorList");
const anchorCountMeta = document.getElementById("anchorCountMeta");
const scopeMeta = document.getElementById("scopeMeta");

function fmtTime(sec) {
  const s = Math.max(0, Math.floor(sec));
  const m = Math.floor(s / 60);
  const rem = s % 60;
  return `${String(m).padStart(2, "0")}:${String(rem).padStart(2, "0")}`;
}

function setMode(mode) {
  appMode = mode;
  btnModeReplay.classList.toggle("active", mode === "replay");
  btnModeLive.classList.toggle("active", mode === "live");
  replaySourceControls.classList.toggle("hidden", mode !== "replay");
  liveSourceControls.classList.toggle("hidden", mode !== "live");
  timelineBar.classList.toggle("hidden", mode !== "replay");

  if (mode === "replay") {
    stopLiveStream();
    statusLabel.textContent = captureSelect.value ? `Replay: ${captureSelect.value}` : "No capture loaded";
  } else {
    isPlaying = false;
    btnPlayPause.textContent = "Play";
    statusLabel.textContent = liveTarget ? `Streaming ${liveTarget}` : "Click Auto-Find or enter iPhone URL";
  }
}

async function refreshCaptures(selectFirst = true) {
  const res = await fetch("/api/captures");
  const data = await res.json();
  captureSelect.innerHTML = "";
  for (const name of data.captures || []) {
    const opt = document.createElement("option");
    opt.value = name;
    opt.textContent = name;
    captureSelect.appendChild(opt);
  }
  if (selectFirst && data.captures?.length) {
    await loadCapture(data.captures[0]);
  }
}

async function loadCapture(name) {
  statusLabel.textContent = `Loading ${name}…`;
  const [snapRes, logRes] = await Promise.all([
    fetch(`/api/capture/${encodeURIComponent(name)}/snapshot.json`),
    fetch(`/api/capture/${encodeURIComponent(name)}/session_log.jsonl`)
  ]);
  const snapshot = await snapRes.json();
  const jsonl = await logRes.text();
  replay.load(snapshot, jsonl);
  currentState = { ...replay.evaluate(), isArmed: true };
  if (replay.tEnd > replay.tStart) {
    const frac = (replay.currentTime - replay.tStart) / Math.max(1e-6, replay.tEnd - replay.tStart);
    timeScrubber.value = String(Math.round(frac * 1000));
    timeReadout.textContent = `${fmtTime(replay.currentTime - replay.tStart)} / ${fmtTime(replay.tEnd - replay.tStart)}`;
  }
  renderer2D.resetView();
  renderer3D.resetView();
  isPlaying = true;
  btnPlayPause.textContent = "Pause";
  statusLabel.textContent = `Replaying ${name} (${replay.bleEvents.length} BLE pkts)`;
  updateInspectorUI();
}

function stopLiveStream() {
  if (liveTimer) {
    clearInterval(liveTimer);
    liveTimer = null;
  }
  btnConnectLive.textContent = "Connect";
}

async function pollLiveOnce() {
  if (!liveTarget) return;
  try {
    const res = await fetch(`/api/live?target=${encodeURIComponent(liveTarget)}`);
    if (!res.ok) throw new Error(`HTTP ${res.status}`);
    const payload = await res.json();
    const normLinks = (payload.activeLinks || []).map((l) => ({
      ...l,
      emitterID: l.emitterID ?? l.emitterId,
      rawRSSI: l.rawRSSI ?? l.rawRssi ?? -80,
      baselineRSSI: l.baselineRSSI ?? l.baselineRssi ?? -80,
      attenuationDB: l.attenuationDB ?? l.attenuationDb ?? 0,
      recentRSSIHistory: l.recentRSSIHistory ?? l.recentRssiHistory ?? []
    }));
    const normEmitters = (payload.emitters || [])
      .map((e) => ({ ...e, lastRSSI: e.lastRSSI ?? e.lastRssi ?? -85 }))
      .filter((e) => e.position && (e.isUserLocked || e.lastRSSI >= Number(minRssiSlider.value)))
      .slice(0, 12);
    currentState = {
      floorPlan: payload.floorPlan || { walls: [], doors: [], objects: [] },
      receiverPosition: payload.receiverPosition || { x: 0, y: 0 },
      emitters: normEmitters,
      links: normLinks,
      rtiFrame: payload.rtiFrame || null,
      isArmed: payload.imuStationary !== false
    };
    statusLabel.textContent = `Live: ${liveTarget} (${currentState.links.length} links)`;
    updateInspectorUI();
  } catch (err) {
    statusLabel.textContent = `Live error: ${err.message}`;
  }
}

function startLiveStream(target) {
  stopLiveStream();
  liveTarget = target.trim();
  if (!liveTarget) return;
  liveTargetInput.value = liveTarget;
  btnConnectLive.textContent = "Disconnect";
  pollLiveOnce();
  liveTimer = setInterval(pollLiveOnce, 300);
}

async function discoverPhone() {
  statusLabel.textContent = "Scanning local Wi-Fi for iPhone (:8787)…";
  const res = await fetch("/api/discover");
  const data = await res.json();
  if (data.found) {
    liveTargetInput.value = data.found;
    statusLabel.textContent = `Found iPhone at ${data.found}`;
    return data.found;
  }
  statusLabel.textContent = "iPhone not found on Wi-Fi — open Beyond Sight on phone";
  return null;
}

function drawOscilloscope(link) {
  const ctx = scopeCanvas.getContext("2d");
  const rect = scopeCanvas.getBoundingClientRect();
  const dpr = window.devicePixelRatio || 1;
  const w = Math.max(160, Math.floor(rect.width));
  const h = 110;
  if (scopeCanvas.width !== Math.floor(w * dpr) || scopeCanvas.height !== Math.floor(h * dpr)) {
    scopeCanvas.width = Math.floor(w * dpr);
    scopeCanvas.height = Math.floor(h * dpr);
  }
  ctx.save();
  ctx.scale(dpr, dpr);
  ctx.fillStyle = "#060b13";
  ctx.fillRect(0, 0, w, h);

  if (!link || !link.recentRSSIHistory?.length) {
    scopeMeta.textContent = "Select an anchor";
    ctx.restore();
    return;
  }

  scopeMeta.textContent = `${link.emitterName.slice(0, 14)} • ${link.rawRSSI.toFixed(0)} dBm`;
  const minDB = -98, maxDB = -40;
  const yPos = (db) => h * (1 - Math.max(0, Math.min(1, (db - minDB) / (maxDB - minDB))));

  // Gridlines
  ctx.strokeStyle = "rgba(255,255,255,0.07)";
  ctx.lineWidth = 1;
  for (let db = -90; db <= -50; db += 10) {
    const y = yPos(db);
    ctx.beginPath(); ctx.moveTo(0, y); ctx.lineTo(w, y); ctx.stroke();
  }

  // Baseline
  const by = yPos(link.baselineRSSI);
  ctx.save();
  ctx.strokeStyle = "rgba(52, 211, 153, 0.7)";
  ctx.setLineDash([4, 4]);
  ctx.beginPath(); ctx.moveTo(0, by); ctx.lineTo(w, by); ctx.stroke();
  ctx.restore();

  // Smooth filled gradient under RSSI trace
  const hist = link.recentRSSIHistory;
  const strokeColor = link.motionZScore >= 2.5 ? "#f87171" : "#22d3ee";
  const areaGrad = ctx.createLinearGradient(0, 0, 0, h);
  areaGrad.addColorStop(0, link.motionZScore >= 2.5 ? "rgba(248,113,113,0.32)" : "rgba(34,211,238,0.28)");
  areaGrad.addColorStop(1, "rgba(6,11,19,0.0)");

  ctx.beginPath();
  for (let i = 0; i < hist.length; i++) {
    const x = (w * i) / Math.max(1, hist.length - 1);
    const y = yPos(hist[i]);
    if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
  }
  ctx.lineTo(w, h);
  ctx.lineTo(0, h);
  ctx.closePath();
  ctx.fillStyle = areaGrad;
  ctx.fill();

  ctx.strokeStyle = strokeColor;
  ctx.lineWidth = 2.2;
  ctx.beginPath();
  for (let i = 0; i < hist.length; i++) {
    const x = (w * i) / Math.max(1, hist.length - 1);
    const y = yPos(hist[i]);
    if (i === 0) ctx.moveTo(x, y); else ctx.lineTo(x, y);
  }
  ctx.stroke();
  ctx.restore();
}

function updateInspectorUI() {
  const frame = currentState.rtiFrame;
  const links = currentState.links || [];
  const wallCount = currentState.floorPlan?.walls?.length || 0;
  const peak = frame?.maxIntensity || 0;
  const confPct = Math.round((frame?.confidence || Math.min(1, peak / 1.4)) * 100);
  const tw = frame?.throughWallDetected;

  hudWalls.textContent = `${wallCount}`;
  hudAnchors.textContent = `${links.length}`;
  hudPeak.textContent = `${confPct}%`;
  anchorCountMeta.textContent = `${links.length}`;

  const cls = tw ? " wall" : peak >= 0.45 ? " motion" : "";
  statusDot.className = "brand-icon" + cls;
  if (motionStateChip) {
    motionStateChip.className = "state-chip" + cls;
    motionStateChip.textContent = tw ? "THROUGH-WALL" : peak >= 0.45 ? "MOTION" : "QUIET";
  }

  if (!selectedEmitterID || !links.some((l) => l.emitterID === selectedEmitterID)) {
    selectedEmitterID = links[0]?.emitterID || null;
  }

  anchorList.innerHTML = "";
  for (const link of links) {
    const row = document.createElement("div");
    row.className = "anchor-item" + (link.emitterID === selectedEmitterID ? " selected" : "");
    const zColor = link.motionZScore >= 2.5 ? "#f87171" : link.motionZScore >= 1.6 ? "#fb923c" : "#22d3ee";
    const barPct = Math.min(100, Math.round((link.motionZScore / 4.0) * 100));
    row.innerHTML = `
      <div>
        <div class="anchor-name">${link.emitterName}</div>
        <div class="anchor-sub">${link.rawRSSI.toFixed(0)} dBm • σ ${Math.sqrt(link.rollingVariance || 0).toFixed(1)} dB • ${link.wallCrossings}w</div>
      </div>
      <div class="anchor-z" style="color:${zColor}">Z ${link.motionZScore.toFixed(1)}</div>
      <div class="anchor-heatbar" style="width:${barPct}%;background:${zColor}"></div>
    `;
    row.addEventListener("click", () => {
      selectedEmitterID = link.emitterID;
      updateInspectorUI();
    });
    anchorList.appendChild(row);
  }

  const selLink = links.find((l) => l.emitterID === selectedEmitterID) || links[0];
  drawOscilloscope(selLink);
}

// Event Wiring
btnModeReplay.addEventListener("click", () => setMode("replay"));
btnModeLive.addEventListener("click", () => setMode("live"));
captureSelect.addEventListener("change", () => loadCapture(captureSelect.value));
btnResetView.addEventListener("click", () => {
  renderer2D.resetView();
  renderer3D.resetView();
});

function setViewDimension(dim) {
  viewDimension = dim;
  const is3D = dim === "3d";
  renderer2D.setEnabled(!is3D);
  renderer3D.setEnabled(is3D);
  btnView2D.classList.toggle("active", !is3D);
  btnView3D.classList.toggle("active", is3D);
  const hint = document.getElementById("canvasHint");
  if (hint) {
    hint.textContent = is3D
      ? "Drag: Orbit • Right-Drag / Shift: Pan • Scroll: Zoom • Double-Click: Reset"
      : "Drag: Pan • Scroll: Zoom at Cursor • Double-Click: Reset";
  }
}
btnView2D.addEventListener("click", () => setViewDimension("2d"));
btnView3D.addEventListener("click", () => setViewDimension("3d"));
setViewDimension("3d");

btnPlayPause.addEventListener("click", () => {
  isPlaying = !isPlaying;
  btnPlayPause.textContent = isPlaying ? "Pause" : "Play";
});

speedSelect.addEventListener("change", () => {
  playbackSpeed = Number(speedSelect.value);
});

timeScrubber.addEventListener("input", () => {
  if (replay.tEnd <= replay.tStart) return;
  const frac = Number(timeScrubber.value) / 1000;
  replay.seek(replay.tStart + frac * (replay.tEnd - replay.tStart));
  currentState = { ...replay.evaluate(), isArmed: true };
  updateInspectorUI();
});

btnDiscover.addEventListener("click", async () => {
  const url = await discoverPhone();
  if (url) startLiveStream(url);
});

btnConnectLive.addEventListener("click", () => {
  if (liveTimer) {
    stopLiveStream();
  } else {
    startLiveStream(liveTargetInput.value);
  }
});

btnPullNow.addEventListener("click", async () => {
  const target = liveTargetInput.value.trim() || (await discoverPhone());
  if (!target) return;
  statusLabel.textContent = `Pulling fresh capture from ${target}…`;
  const res = await fetch(`/api/pull?target=${encodeURIComponent(target)}`, { method: "POST" });
  if (res.ok) {
    await refreshCaptures(true);
  } else {
    statusLabel.textContent = "Pull failed — check iPhone is open on Wi-Fi";
  }
});

function syncPhysicsParams() {
  minRssiVal.textContent = `${minRssiSlider.value} dBm`;
  noiseFloorVal.textContent = `${Number(noiseFloorSlider.value).toFixed(1)} dB`;
  if (appMode === "replay") {
    replay.updateParams({
      rtiMode: rtiModeSelect.value,
      useMedian3: chkMedian3.checked,
      minRSSI: Number(minRssiSlider.value),
      noiseFloorDB: Number(noiseFloorSlider.value)
    });
    currentState = { ...replay.evaluate(), isArmed: true };
    updateInspectorUI();
  }
}

rtiModeSelect.addEventListener("change", syncPhysicsParams);
minRssiSlider.addEventListener("input", syncPhysicsParams);
noiseFloorSlider.addEventListener("input", syncPhysicsParams);
chkMedian3.addEventListener("change", syncPhysicsParams);

// Main Animation Loop
let uiTickCounter = 0;
function tick(nowMs) {
  const dt = Math.min(0.1, (nowMs - lastFrameMs) / 1000);
  lastFrameMs = nowMs;

  if (appMode === "replay" && isPlaying && replay.tEnd > replay.tStart) {
    currentState = { ...replay.advanceBy(dt * playbackSpeed), isArmed: true };
    const frac = (replay.currentTime - replay.tStart) / Math.max(1e-6, replay.tEnd - replay.tStart);
    timeScrubber.value = String(Math.round(frac * 1000));
    timeReadout.textContent = `${fmtTime(replay.currentTime - replay.tStart)} / ${fmtTime(replay.tEnd - replay.tStart)}`;
    uiTickCounter++;
    if (uiTickCounter % 6 === 0) updateInspectorUI();
  }

  const activeRenderer = viewDimension === "3d" ? renderer3D : renderer2D;
  activeRenderer.render({
    ...currentState,
    showLinks: chkLinks.checked,
    showFresnel: chkFresnel.checked,
    showLabels: chkLabels.checked,
    nowMs
  });

  requestAnimationFrame(tick);
}

btnToggleDrawer?.addEventListener("click", () => {
  inspectorDrawer?.classList.toggle("collapsed");
});

initCoreBackend().then(({ label }) => {
  if (coreBackendChip) {
    coreBackendChip.textContent = label.includes("WASM") ? "RUST WASM" : "JS CORE";
  }
  refreshCaptures(true);
});
requestAnimationFrame(tick);
