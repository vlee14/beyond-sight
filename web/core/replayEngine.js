/**
 * Beyond Sight — Offline JSONL Replay Engine
 *
 * Replays captured `snapshot.json` + `session_log.jsonl` through the exact shared
 * `RFLinkProcessor` + `RTISolver` core so you can scrub time, adjust noise/filter
 * parameters, and evaluate detection accuracy on real apartment recordings.
 */

import {
  RFLinkProcessor,
  RTISolver,
  createVoxelGrid,
  floorPlanBounds
} from "./physics.js";
import { getCoreBackend } from "./coreBridge.js";

export class ReplayEngine {
  constructor() {
    this.snapshot = null;
    this.bleEvents = [];
    this.tStart = 0;
    this.tEnd = 0;
    this.currentTime = 0;
    this.cursor = 0;

    this.wasmEngine = null;
    this.processor = new RFLinkProcessor();
    this.solver = new RTISolver();
    this.emitterMap = new Map();
    this.receiverPosition = { x: 0, y: 0 };
    this.phoneStationary = true;

    // Live-tunable parameters
    this.params = {
      rtiMode: "variance",
      useMedian3: true,
      minRSSI: -78,
      noiseFloorDB: 1.6,
      maxAnchors: 8
    };
  }

  load(snapshot, jsonlText) {
    this.snapshot = snapshot;
    this.receiverPosition = snapshot?.receiverPosition || { x: 0, y: 0 };
    this.phoneStationary = true;
    this.bleEvents = [];

    for (const raw of (jsonlText || "").split(/\r?\n/)) {
      const line = raw.trim();
      if (!line) continue;
      try {
        const evt = JSON.parse(line);
        if (
          evt.type === "ble" &&
          typeof evt.id === "string" &&
          Number.isFinite(evt.ts) &&
          Number.isFinite(evt.rssi) &&
          Number.isFinite(evt.rxX) &&
          Number.isFinite(evt.rxY)
        ) {
          this.bleEvents.push(evt);
        }
      } catch {
        // skip malformed line
      }
    }
    this.bleEvents.sort((a, b) => a.ts - b.ts);

    if (this.bleEvents.length) {
      this.tStart = this.bleEvents[0].ts;
      this.tEnd = this.bleEvents[this.bleEvents.length - 1].ts;
    } else {
      this.tStart = 0;
      this.tEnd = 0;
    }
    // Warm up 5s of BLE history so anchors, Hampel filter, and oscilloscope are live immediately
    const warmStart = this.tEnd > this.tStart ? Math.min(this.tEnd, this.tStart + 5.0) : this.tStart;
    this.seek(warmStart, true);
  }

  updateParams(partial) {
    const needsReingest =
      (partial.useMedian3 !== undefined && partial.useMedian3 !== this.params.useMedian3) ||
      (partial.minRSSI !== undefined && partial.minRSSI !== this.params.minRSSI) ||
      (partial.noiseFloorDB !== undefined && partial.noiseFloorDB !== this.params.noiseFloorDB);
    Object.assign(this.params, partial);
    this.processor.useMedian3 = this.params.useMedian3;
    this.processor.noiseFloorDB = this.params.noiseFloorDB;
    if (needsReingest) {
      this.solver.invalidate();
      this.seek(this.currentTime, true);
    }
  }

  seek(targetTime, forceReset = false) {
    const clamped = Math.max(this.tStart, Math.min(this.tEnd, targetTime));
    if (!forceReset && clamped >= this.currentTime && (this.wasmEngine || this.emitterMap.size > 0)) {
      return this.advanceTo(clamped);
    }

    const fpBounds = floorPlanBounds(this.snapshot?.floorPlan, 2.5);
    const normalizedEmitters = (this.snapshot?.emitters || []).map((em) => {
      let pos = em.position ? { ...em.position } : null;
      if (pos) {
        pos.x = Math.max(fpBounds.minX, Math.min(fpBounds.maxX, pos.x));
        pos.y = Math.max(fpBounds.minY, Math.min(fpBounds.maxY, pos.y));
      }
      return {
        id: em.id,
        name: em.name || "RF Beacon",
        vendor: em.vendor || "Unknown",
        kind: em.kind || "RF Beacon",
        position: pos,
        positionUncertaintyMeters: em.positionUncertaintyMeters ?? 2.4,
        txPowerAt1m: em.txPowerAt1m ?? -59.0,
        pathLossExponent: em.pathLossExponent ?? 2.4,
        isStationaryAnchor: Boolean(em.isStationaryAnchor),
        isUserLocked: Boolean(em.isUserLocked),
        mobility: "Stationary",
        lastRssi: em.lastRssi ?? em.lastRSSI ?? -85.0,
        lastSeenTs: em.lastSeenTs ?? this.tStart,
        sampleCount: 0
      };
    });
    const normalizedBaselines = (this.snapshot?.baselines || []).map((b) => ({
      emitterId: b.emitterId ?? b.emitterID,
      baselineMean: b.baselineMean ?? -75.0,
      baselineVariance: b.baselineVariance ?? 2.5,
      isLocked: Boolean(b.isLocked)
    })).filter((b) => Boolean(b.emitterId));

    const { wasm } = getCoreBackend();
    if (wasm && typeof wasm.BeyondSightEngine === "function") {
      if (this.wasmEngine && typeof this.wasmEngine.free === "function") {
        this.wasmEngine.free();
      }
      this.wasmEngine = new wasm.BeyondSightEngine();
      this.wasmEngine.configure(this.params.useMedian3, this.params.minRSSI, this.params.noiseFloorDB);
      if (this.snapshot) {
        const ok = this.wasmEngine.import_workspace_json(JSON.stringify({
          schemaVersion: 1,
          floorPlan: this.snapshot.floorPlan || { id: "", name: "My Space", walls: [], doors: [], objects: [] },
          receiverPosition: this.snapshot.receiverPosition || { x: 0, y: 0 },
          emitters: normalizedEmitters,
          baselines: normalizedBaselines
        }));
        if (!ok) {
          console.warn("WASM import_workspace_json failed; falling back to JS core");
          this.wasmEngine.free();
          this.wasmEngine = null;
        }
      }
    } else {
      this.wasmEngine = null;
    }

    this.processor = new RFLinkProcessor({
      useMedian3: this.params.useMedian3,
      noiseFloorDB: this.params.noiseFloorDB
    });
    if (normalizedBaselines.length) {
      this.processor.restoreBaselines(normalizedBaselines);
    }
    this.solver.invalidate();

    this.emitterMap.clear();
    for (const em of this.snapshot?.emitters || []) {
      let pos = em.position ? { ...em.position } : null;
      if (pos) {
        pos.x = Math.max(fpBounds.minX, Math.min(fpBounds.maxX, pos.x));
        pos.y = Math.max(fpBounds.minY, Math.min(fpBounds.maxY, pos.y));
      }
      this.emitterMap.set(em.id, { ...em, mobility: "Stationary", position: pos, sampleCount: 0 });
    }

    this.cursor = 0;
    this.currentTime = this.tStart;
    this.phoneStationary = true;
    return this.advanceTo(clamped);
  }

  advanceBy(deltaSeconds) {
    if (this.tEnd <= this.tStart) return this.evaluate();
    const next = this.currentTime + deltaSeconds;
    if (next > this.tEnd) {
      return this.seek(this.tStart, true);
    }
    return this.advanceTo(next);
  }

  advanceTo(targetTime) {
    this.currentTime = Math.max(this.tStart, Math.min(this.tEnd, targetTime));
    while (this.cursor < this.bleEvents.length && this.bleEvents[this.cursor].ts <= this.currentTime) {
      const evt = this.bleEvents[this.cursor++];
      this.receiverPosition = { x: evt.rxX, y: evt.rxY };
      this.phoneStationary = evt.still !== false;
      if (this.wasmEngine) {
        this.wasmEngine.set_receiver_position(evt.rxX, evt.rxY);
        this.wasmEngine.ingest_sample(
          evt.id,
          evt.name || "RF Beacon",
          evt.vendor || "Unknown",
          evt.kind || "RF Beacon",
          evt.rssi,
          evt.tx ?? -59.0,
          evt.tx !== undefined && evt.tx !== null,
          evt.ts,
          this.phoneStationary
        );
      } else {
        let em = this.emitterMap.get(evt.id);
        if (!em) {
          em = {
            id: evt.id,
            name: evt.name || "RF Beacon",
            vendor: evt.vendor || "Unknown",
            kind: evt.kind || "RF Beacon",
            position: { x: evt.rxX + 1.5, y: evt.rxY },
            isStationaryAnchor: evt.rssi >= -76,
            isUserLocked: false,
            mobility: "Stationary",
            lastRSSI: evt.rssi,
            lastSeenTs: evt.ts,
            sampleCount: 0
          };
          this.emitterMap.set(evt.id, em);
        }
        em.lastRSSI = evt.rssi;
        em.lastSeenTs = evt.ts;
        em.sampleCount += 1;
        this.processor.ingest(evt.id, evt.rssi, evt.ts, this.phoneStationary);
      }
    }
    return this.evaluate();
  }

  getActiveAnchors() {
    const out = [];
    for (const em of this.emitterMap.values()) {
      if (!em.position) continue;
      const fresh = em.lastSeenTs !== undefined && (this.currentTime - em.lastSeenTs) < 15.0;
      const strong = (em.lastRSSI ?? -100) >= this.params.minRSSI;
      if (em.isUserLocked || (fresh && strong && em.sampleCount >= 3)) {
        out.push(em);
      }
    }
    out.sort((a, b) => {
      if (a.isUserLocked !== b.isUserLocked) return a.isUserLocked ? -1 : 1;
      const aNamed = !a.name.startsWith("RF Beacon") && !a.name.startsWith("BLE 0x");
      const bNamed = !b.name.startsWith("RF Beacon") && !b.name.startsWith("BLE 0x");
      if (aNamed !== bNamed) return aNamed ? -1 : 1;
      return (b.lastRSSI ?? -100) - (a.lastRSSI ?? -100);
    });
    return out.slice(0, this.params.maxAnchors);
  }

  evaluate() {
    if (this.wasmEngine) {
      const payload = JSON.parse(this.wasmEngine.tick_rti_json(this.params.rtiMode, this.currentTime, this.phoneStationary));
      const links = (payload.activeLinks || []).map((l) => ({
        ...l,
        emitterID: l.emitterID ?? l.emitterId,
        rawRSSI: l.rawRSSI ?? l.rawRssi ?? -80,
        baselineRSSI: l.baselineRSSI ?? l.baselineRssi ?? -80,
        attenuationDB: l.attenuationDB ?? l.attenuationDb ?? 0,
        recentRSSIHistory: l.recentRSSIHistory ?? l.recentRssiHistory ?? []
      }));
      const emitters = (payload.emitters || []).map((e) => ({
        ...e,
        lastRSSI: e.lastRSSI ?? e.lastRssi ?? -85
      }));
      return {
        floorPlan: payload.floorPlan,
        receiverPosition: payload.receiverPosition,
        emitters,
        links,
        rtiFrame: payload.rtiFrame,
        isArmed: this.phoneStationary,
        currentTime: this.currentTime,
        duration: Math.max(0, this.tEnd - this.tStart),
        elapsed: Math.max(0, this.currentTime - this.tStart)
      };
    }

    const floorPlan = this.snapshot?.floorPlan || { walls: [], doors: [], objects: [] };
    const anchors = this.getActiveAnchors();
    const links = this.processor.evaluateLinks(anchors, this.receiverPosition, floorPlan, this.currentTime);
    const bounds = floorPlanBounds(floorPlan, 0.5);
    const grid = createVoxelGrid(bounds, 0.35, 420);
    const rtiFrame = this.solver.solve(links, grid, this.params.rtiMode, this.currentTime);

    return {
      floorPlan,
      receiverPosition: this.receiverPosition,
      emitters: anchors,
      links,
      rtiFrame,
      currentTime: this.currentTime,
      duration: Math.max(0, this.tEnd - this.tStart),
      elapsed: Math.max(0, this.currentTime - this.tStart)
    };
  }
}
