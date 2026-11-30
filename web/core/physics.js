/**
 * Beyond Sight — Shared Core RF Physics Engine (ES Module)
 *
 * 1:1 algorithmic parity with `packages/BeyondSightPhysics` (Swift):
 *  - Wall segment intersection & doorway exclusion
 *  - 3-sample median-filtered per-link signal processor (BLE ch 37/38/39 ripple suppression)
 *  - Woodbury dual Cholesky Radio Tomographic Imaging (Attenuation, Variance, Fused)
 *  - Dynamic moving-emitter arrangement tracker
 */

export function dist2D(a, b) {
  return Math.hypot(a.x - b.x, a.y - b.y);
}

export function segmentIntersection(a, b, c, d) {
  const rx = b.x - a.x, ry = b.y - a.y;
  const sx = d.x - c.x, sy = d.y - c.y;
  const denom = rx * sy - ry * sx;
  if (Math.abs(denom) < 1e-9) return null;
  const qpx = c.x - a.x, qpy = c.y - a.y;
  const t = (qpx * sy - qpy * sx) / denom;
  const u = (qpx * ry - qpy * rx) / denom;
  if (t >= 0 && t <= 1 && u >= 0 && u <= 1) {
    return { x: a.x + t * rx, y: a.y + t * ry };
  }
  return null;
}

export function pointToSegmentDist(p, a, b) {
  const abx = b.x - a.x, aby = b.y - a.y;
  const lenSq = abx * abx + aby * aby;
  if (lenSq < 1e-12) return dist2D(p, a);
  const t = Math.max(0, Math.min(1, ((p.x - a.x) * abx + (p.y - a.y) * aby) / lenSq));
  return dist2D(p, { x: a.x + t * abx, y: a.y + t * aby });
}

export function countWallCrossings(a, b, floorPlan) {
  if (!floorPlan || !floorPlan.walls) return 0;
  const doors = floorPlan.doors || [];
  let hits = 0;
  for (const wall of floorPlan.walls) {
    const hit = segmentIntersection(a, b, wall.start, wall.end);
    if (!hit) continue;
    let inDoor = false;
    for (const door of doors) {
      if (pointToSegmentDist(hit, door.start, door.end) < 0.15) {
        inDoor = true;
        break;
      }
    }
    if (!inDoor) hits += 1;
  }
  return hits;
}

export function floorPlanBounds(floorPlan, padding = 0.5) {
  const xs = [], ys = [];
  for (const w of floorPlan?.walls || []) {
    xs.push(w.start.x, w.end.x);
    ys.push(w.start.y, w.end.y);
  }
  for (const o of floorPlan?.objects || []) {
    xs.push(o.center.x);
    ys.push(o.center.y);
  }
  if (!xs.length) {
    return { minX: -3, maxX: 3, minY: -3, maxY: 3, width: 6, height: 6, center: { x: 0, y: 0 } };
  }
  const minX = Math.min(...xs) - padding;
  const maxX = Math.max(...xs) + padding;
  const minY = Math.min(...ys) - padding;
  const maxY = Math.max(...ys) + padding;
  return {
    minX, maxX, minY, maxY,
    width: Math.max(0.5, maxX - minX),
    height: Math.max(0.5, maxY - minY),
    center: { x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5 }
  };
}

export function longestWallAlignmentAngle(floorPlan) {
  let bestLen = 0;
  let angle = 0;
  for (const w of floorPlan?.walls || []) {
    const len = dist2D(w.start, w.end);
    if (len > bestLen && len > 0.5) {
      bestLen = len;
      angle = -Math.atan2(w.end.y - w.start.y, w.end.x - w.start.x);
    }
  }
  return angle;
}

export function createVoxelGrid(bounds, cellSize = 0.35, maxVoxels = 420) {
  const maxV = Math.max(16, maxVoxels);
  const bw = Number.isFinite(bounds.width) ? Math.min(500, Math.max(0.5, bounds.width)) : 6;
  const bh = Number.isFinite(bounds.height) ? Math.min(500, Math.max(0.5, bounds.height)) : 6;
  let resolved = Math.max(0.15, Number.isFinite(cellSize) ? cellSize : 0.35);
  let cols = Math.max(4, Math.ceil(bw / resolved));
  let rows = Math.max(4, Math.ceil(bh / resolved));
  while (cols * rows > maxV && (cols > 4 || rows > 4)) {
    resolved *= 1.12;
    cols = Math.max(4, Math.ceil(bw / resolved));
    rows = Math.max(4, Math.ceil(bh / resolved));
  }
  const centers = [];
  for (let r = 0; r < rows; r++) {
    for (let c = 0; c < cols; c++) {
      centers.push({
        x: bounds.minX + (c + 0.5) * resolved,
        y: bounds.minY + (r + 0.5) * resolved
      });
    }
  }
  return { columns: cols, rows, cellSize: resolved, origin: { x: bounds.minX, y: bounds.minY }, centers };
}

export class RFLinkProcessor {
  constructor(options = {}) {
    this.varianceWindowSeconds = options.varianceWindowSeconds ?? 3.0;
    this.maxHistoryPoints = options.maxHistoryPoints ?? 80;
    this.baselineAlpha = options.baselineAlpha ?? 0.025;
    this.useMedian3 = options.useMedian3 ?? true;
    this.noiseFloorDB = options.noiseFloorDB ?? 1.6;
    this.buffers = new Map();
  }

  reset() {
    this.buffers.clear();
  }

  restoreBaselines(saved = []) {
    for (const item of saved) {
      const id = item.emitterId ?? item.emitterID;
      if (!id) continue;
      this.buffers.set(id, {
        burstT0: -Infinity,
        burstVals: [],
        rawWindow: [],
        kfX: item.baselineMean,
        kfP: 4.0,
        kfTs: 0,
        kfInit: false,
        prevKfX: item.baselineMean,
        prevKfP: 4.0,
        prevKfTs: 0,
        prevKfInit: false,
        samples: [],
        baselineMean: item.baselineMean,
        baselineVariance: Math.max(1.2, item.baselineVariance ?? 2.5),
        isLocked: Boolean(item.isLocked)
      });
    }
  }

  _hampel(win, latest) {
    if (win.length < 3) return latest;
    const s = [...win].sort((a, b) => a - b);
    const med = s[Math.floor(s.length / 2)];
    const devs = win.map((v) => Math.abs(v - med)).sort((a, b) => a - b);
    const mad = Math.max(1.2, devs[Math.floor(devs.length / 2)] * 1.4826);
    if (Math.abs(latest - med) > 2.2 * mad) return med;
    return 0.55 * latest + 0.45 * med;
  }

  _applyKalman(buf, cleaned, timestamp, fromPrev) {
    const init = fromPrev ? buf.prevKfInit : buf.kfInit;
    const x0 = fromPrev ? buf.prevKfX : buf.kfX;
    const p0 = fromPrev ? buf.prevKfP : buf.kfP;
    const ts0 = fromPrev ? buf.prevKfTs : buf.kfTs;
    if (!init) {
      buf.kfX = cleaned;
      buf.kfP = 4.0;
      buf.kfTs = timestamp;
      buf.kfInit = true;
      return cleaned;
    }
    const dt = Math.max(0.05, Math.min(2.0, timestamp - ts0));
    const innov = cleaned - x0;
    const qRate = Math.abs(innov) < 3.5 ? 1.8 : 6.5;
    const pPred = p0 + qRate * dt;
    const k = pPred / (pPred + 4.5);
    const xNew = x0 + k * innov;
    buf.kfX = xNew;
    buf.kfP = (1 - k) * pPred;
    buf.kfTs = timestamp;
    buf.kfInit = true;
    return xNew;
  }

  ingest(emitterID, rssi, timestamp, phoneIsStationary = true) {
    if (!(rssi > -115 && rssi < 0)) return;
    let buf = this.buffers.get(emitterID);
    if (!buf) {
      buf = {
        burstT0: timestamp,
        burstVals: [rssi],
        rawWindow: [rssi],
        kfX: rssi,
        kfP: 4.0,
        kfTs: timestamp,
        kfInit: true,
        prevKfX: rssi,
        prevKfP: 4.0,
        prevKfTs: timestamp,
        prevKfInit: false,
        samples: [{ timestamp, rssi }],
        baselineMean: rssi,
        baselineVariance: 2.5,
        isLocked: false
      };
      this.buffers.set(emitterID, buf);
      return;
    }

    let val = rssi;
    if (this.useMedian3) {
      const sameBurst = (timestamp - buf.burstT0) >= 0 && (timestamp - buf.burstT0) <= 0.12 && buf.burstVals.length > 0 && buf.samples.length > 0;
      if (sameBurst) {
        if (buf.burstVals.length < 6) buf.burstVals.push(rssi);
        const sb = [...buf.burstVals].sort((a, b) => a - b);
        const comb = sb.length === 2
          ? 0.65 * sb[1] + 0.35 * sb[0]
          : sb.slice(Math.floor(sb.length / 2)).reduce((a, b) => a + b, 0) / (sb.length - Math.floor(sb.length / 2));
        buf.rawWindow[buf.rawWindow.length - 1] = comb;
        const hampel = this._hampel(buf.rawWindow, comb);
        const smooth = this._applyKalman(buf, hampel, timestamp, true);
        buf.samples[buf.samples.length - 1] = { timestamp, rssi: smooth };
        return;
      }
      buf.prevKfInit = buf.kfInit;
      buf.prevKfX = buf.kfX;
      buf.prevKfP = buf.kfP;
      buf.prevKfTs = buf.kfTs;
      buf.burstT0 = timestamp;
      buf.burstVals = [rssi];
      buf.rawWindow.push(rssi);
      if (buf.rawWindow.length > 5) buf.rawWindow.shift();
      val = this._applyKalman(buf, this._hampel(buf.rawWindow, rssi), timestamp, false);
    } else {
      buf.burstT0 = -Infinity;
      buf.burstVals = [];
      buf.rawWindow.push(rssi);
      if (buf.rawWindow.length > 5) buf.rawWindow.shift();
    }

    buf.samples.push({ timestamp, rssi: val });
    if (buf.samples.length > this.maxHistoryPoints) {
      buf.samples.splice(0, buf.samples.length - this.maxHistoryPoints);
    }

    if (!buf.isLocked && phoneIsStationary) {
      const delta = val - buf.baselineMean;
      const alpha = Math.abs(delta) > 4.0 ? this.baselineAlpha * 0.12 : this.baselineAlpha;
      buf.baselineMean += alpha * delta;
      buf.baselineVariance = Math.max(
        1.2,
        (1 - alpha) * buf.baselineVariance + alpha * Math.min(delta * delta, 36.0)
      );
    }
  }

  evaluateLinks(anchors, receiverPosition, floorPlan, now) {
    const out = [];
    const cutoff = now - this.varianceWindowSeconds;

    for (const anchor of anchors) {
      if (!anchor.position) continue;
      const buf = this.buffers.get(anchor.id);
      if (!buf || buf.samples.length === 0) continue;

      const latest = buf.samples[buf.samples.length - 1];
      const recent = buf.samples.filter((s) => s.timestamp >= cutoff);
      const active = recent.length ? recent : [latest];
      const mean = active.reduce((acc, s) => acc + s.rssi, 0) / active.length;

      let variance = 0;
      if (active.length >= 2) {
        const clipDB = Math.max(5.0, Math.max(this.noiseFloorDB, Math.sqrt(buf.baselineVariance)) * 3.0);
        variance = active.reduce((acc, s) => {
          const d = Math.max(-clipDB, Math.min(clipDB, s.rssi - mean));
          return acc + d * d;
        }, 0) / (active.length - 1);
      }

      const attenuationDB = Math.max(0, buf.baselineMean - mean);
      const noiseStd = Math.max(this.noiseFloorDB, Math.sqrt(buf.baselineVariance));
      const motionZScore = Math.max(attenuationDB / noiseStd, (Math.sqrt(variance) / noiseStd) * 1.1);
      const span = active.length >= 2 ? Math.max(0.2, latest.timestamp - active[0].timestamp) : this.varianceWindowSeconds;
      const wallCrossings = countWallCrossings(anchor.position, receiverPosition, floorPlan);
      const linkDist = Math.max(0.2, dist2D(anchor.position, receiverPosition));

      out.push({
        emitterID: anchor.id,
        emitterName: anchor.name,
        emitterPosition: anchor.position,
        receiverPosition,
        rawRSSI: latest.rssi,
        baselineRSSI: buf.baselineMean,
        attenuationDB,
        rollingVariance: variance,
        motionZScore,
        packetRateHz: active.length / span,
        wallCrossings,
        isThroughWall: wallCrossings > 0,
        maxFresnelRadiusMeters: Math.sqrt(0.1229 * linkDist * 0.25),
        recentRSSIHistory: buf.samples.slice(-60).map((s) => s.rssi)
      });
    }

    return out.sort((a, b) => b.motionZScore - a.motionZScore);
  }
}

function invertSPDCholesky(a, n) {
  const L = new Float64Array(n * n);
  for (let i = 0; i < n; i++) {
    for (let j = 0; j <= i; j++) {
      let sum = a[i * n + j];
      for (let k = 0; k < j; k++) sum -= L[i * n + k] * L[j * n + k];
      if (i === j) {
        if (sum <= 1e-12) return null;
        L[i * n + j] = Math.sqrt(sum);
      } else {
        L[i * n + j] = sum / L[j * n + j];
      }
    }
  }
  const inv = new Float64Array(n * n);
  const y = new Float64Array(n);
  const x = new Float64Array(n);
  for (let col = 0; col < n; col++) {
    for (let i = 0; i < n; i++) {
      let sum = i === col ? 1 : 0;
      for (let k = 0; k < i; k++) sum -= L[i * n + k] * y[k];
      y[i] = sum / L[i * n + i];
    }
    for (let i = n - 1; i >= 0; i--) {
      let sum = y[i];
      for (let k = i + 1; k < n; k++) sum -= L[k * n + i] * x[k];
      x[i] = sum / L[i * n + i];
    }
    for (let row = 0; row < n; row++) inv[row * n + col] = x[row];
  }
  return inv;
}

export class RTISolver {
  constructor(config = {}) {
    this.excessPathLengthMeters = config.excessPathLengthMeters ?? 0.28;
    this.correlationDistanceMeters = config.correlationDistanceMeters ?? 1.25;
    this.regularizationAlpha = config.regularizationAlpha ?? 0.65;
    this.detectionThreshold = config.detectionThreshold ?? 0.45;
    this.cacheKey = "";
    this.cachedPi = null;
  }

  invalidate() {
    this.cacheKey = "";
    this.cachedPi = null;
  }

  solve(links, grid, mode = "variance", timestamp = 0) {
    const m = grid.centers.length;
    const n = links.length;
    if (n === 0 || m === 0) {
      return {
        timestamp,
        grid,
        values: new Array(m).fill(0),
        maxIntensity: 0,
        peakPosition: null,
        throughWallDetected: false,
        activeLinkCount: 0,
        mode
      };
    }

    // Canonicalize link order by emitterID so dynamic Z-score ranking swaps don't bust the cache
    const ordered = [...links].sort((a, b) => String(a.emitterID).localeCompare(String(b.emitterID)));
    const rx = ordered[0].receiverPosition;
    const key = `${grid.columns}x${grid.rows}:${grid.origin.x.toFixed(2)},${grid.origin.y.toFixed(2)}:${grid.cellSize.toFixed(3)}|${rx.x.toFixed(1)},${rx.y.toFixed(1)}|${this.excessPathLengthMeters},${this.correlationDistanceMeters},${this.regularizationAlpha}|` +
      ordered.map((l) => `${l.emitterID}@${l.emitterPosition.x.toFixed(1)},${l.emitterPosition.y.toFixed(1)}`).join("|");

    if (key !== this.cacheKey || !this.cachedPi) {
      this.cachedPi = this._computeProjection(ordered, grid);
      this.cacheKey = key;
    }

    const y = new Float64Array(n);
    for (let i = 0; i < n; i++) {
      const l = ordered[i];
      const conf = Math.max(0.45, Math.min(1.0, (l.packetRateHz || 1.0) / 1.0));
      const zGate = Math.max(0.25, Math.min(1.0, ((l.motionZScore || 0) - 0.5) / 0.9));
      let raw = 0;
      if (mode === "attenuation") {
        raw = Math.max(0, l.attenuationDB);
      } else if (mode === "variance") {
        raw = Math.max(0, Math.sqrt(l.rollingVariance));
      } else {
        raw = 0.55 * Math.max(0, l.attenuationDB) + 0.45 * Math.max(0, Math.sqrt(l.rollingVariance) * 1.4);
      }
      y[i] = raw * conf * zGate;
    }

    const values = new Array(m);
    let maxVal = 0;
    let maxIdx = -1;
    const pi = this.cachedPi;

    for (let row = 0; row < m; row++) {
      let acc = 0;
      const offset = row * n;
      for (let col = 0; col < n; col++) acc += pi[offset + col] * y[col];
      const clamped = Math.max(0, acc);
      values[row] = clamped;
      if (clamped > maxVal) {
        maxVal = clamped;
        maxIdx = row;
      }
    }

    const throughWallDetected = links.some(
      (l) => l.isThroughWall && l.motionZScore >= 2.5 && (l.attenuationDB >= 3.0 || l.rollingVariance >= 6.0)
    );

    const peakPos = maxIdx >= 0 && maxVal >= this.detectionThreshold ? grid.centers[maxIdx] : null;
    let target = null;
    if (peakPos) {
      const thresh = Math.max(maxVal * 0.42, this.detectionThreshold * 0.6);
      let sumW = 0, cxx = 0, cxy = 0, cyy = 0;
      for (let i = 0; i < m; i++) {
        const v = values[i];
        if (v < thresh) continue;
        const dx = grid.centers[i].x - peakPos.x;
        const dy = grid.centers[i].y - peakPos.y;
        if (dx * dx + dy * dy > 3.24) continue;
        const w = v * v;
        sumW += w; cxx += w * dx * dx; cxy += w * dx * dy; cyy += w * dy * dy;
      }
      let major = 0.35, minor = 0.25, orient = 0;
      if (sumW > 1e-9) {
        const sxx = cxx / sumW, sxy = cxy / sumW, syy = cyy / sumW;
        const tr = sxx + syy;
        const disc = Math.sqrt((sxx - syy) ** 2 + 4 * sxy * sxy);
        major = Math.max(0.18, Math.min(1.35, 1.5 * Math.sqrt(Math.max(0, 0.5 * (tr + disc)))));
        minor = Math.max(0.15, Math.min(major, 1.5 * Math.sqrt(Math.max(0, 0.5 * (tr - disc)))));
        orient = 0.5 * Math.atan2(2 * sxy, sxx - syy);
      }
      const area = Math.PI * major * minor;
      const disrupted = links.filter((l) => l.motionZScore >= 1.8);
      const peakAtten = disrupted.reduce((a, l) => Math.max(a, l.attenuationDB || 0), 0);
      const classification = disrupted.length >= 4 && area >= 1.45
        ? "Broad / Multi-Target"
        : (disrupted.length <= 1 && peakAtten < 4.0 && area < 0.45 ? "Small / Gesture" : "Person (Stationary)");
      target = {
        center: peakPos,
        semiMajorMeters: major,
        semiMinorMeters: minor,
        orientationRadians: orient,
        footprintAreaM2: area,
        estimatedHeightMeters: classification === "Small / Gesture" ? 0.85 : 1.68,
        speedMps: 0,
        headingRadians: 0,
        classification
      };
    }

    return {
      timestamp,
      grid,
      values,
      maxIntensity: maxVal,
      peakPosition: peakPos,
      throughWallDetected,
      activeLinkCount: n,
      mode,
      target
    };
  }

  _computeProjection(links, grid) {
    const n = links.length;
    const m = grid.centers.length;
    const centers = grid.centers;
    const nz = Array.from({ length: n }, () => []);
    const lambda = this.excessPathLengthMeters;

    for (let i = 0; i < n; i++) {
      const e = links[i].emitterPosition;
      const r = links[i].receiverPosition;
      const d = Math.max(0.25, dist2D(e, r));
      const base = 1 / Math.sqrt(d);
      for (let j = 0; j < m; j++) {
        const v = centers[j];
        const excess = dist2D(e, v) + dist2D(r, v) - d;
        if (excess <= lambda) {
          const taper = 0.5 * (1 + Math.cos((Math.PI * Math.max(0, excess)) / Math.max(1e-6, lambda)));
          nz[i].push([j, base * (0.35 + 0.65 * taper)]);
        }
      }
      if (nz[i].length === 0 && m > 0) {
        const mx = (e.x + r.x) * 0.5;
        const my = (e.y + r.y) * 0.5;
        let bestJ = 0;
        let bestD2 = Infinity;
        for (let j = 0; j < m; j++) {
          const dx = centers[j].x - mx;
          const dy = centers[j].y - my;
          const d2 = dx * dx + dy * dy;
          if (d2 < bestD2) {
            bestD2 = d2;
            bestJ = j;
          }
        }
        nz[i].push([bestJ, base]);
      }
    }

    const invDelta = 1 / Math.max(0.15, this.correlationDistanceMeters);
    const B = new Float64Array(m * n);
    for (let j = 0; j < m; j++) {
      const vj = centers[j];
      const bRow = j * n;
      for (let i = 0; i < n; i++) {
        let sum = 0;
        for (const [k, wik] of nz[i]) {
          sum += Math.exp(-dist2D(vj, centers[k]) * invDelta) * wik;
        }
        B[bRow + i] = sum;
      }
    }

    const S = new Float64Array(n * n);
    for (let i = 0; i < n; i++) {
      for (let col = 0; col < n; col++) {
        let sum = 0;
        for (const [k, wik] of nz[i]) sum += wik * B[k * n + col];
        if (i === col) sum += this.regularizationAlpha;
        S[i * n + col] = sum;
      }
    }

    const Sinv = invertSPDCholesky(S, n);
    if (!Sinv) return new Float64Array(m * n);

    const pi = new Float64Array(m * n);
    for (let j = 0; j < m; j++) {
      const rowOff = j * n;
      for (let col = 0; col < n; col++) {
        let sum = 0;
        for (let k = 0; k < n; k++) sum += B[rowOff + k] * Sinv[k * n + col];
        pi[rowOff + col] = sum;
      }
    }
    return pi;
  }
}
