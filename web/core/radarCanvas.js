/**
 * Beyond Sight — Shared High-DPI Radar & Floorplan Canvas Renderer (Web)
 *
 * Matches the iOS `FloorPlanCanvasView`:
 *  - Auto-aligns the longest RoomPlan wall horizontally
 *  - Smooth zoom & drag pan
 *  - Animated live RF pulse ring
 *  - Multi-stop glowing RTI heatmap + clean architectural walls & doors
 *  - Decluttered emitters & optional disrupted Fresnel beams
 */

import { dist2D, longestWallAlignmentAngle } from "./physics.js";

export class RadarCanvasRenderer {
  constructor(canvas) {
    this.canvas = canvas;
    this.ctx = canvas.getContext("2d");
    this.zoom = 1.0;
    this.panX = 0;
    this.panY = 0;
    this.dragging = false;
    this.lastMouse = null;
    this.enabled = false;
    this._cssW = 800;
    this._cssH = 600;
    this._cachedPlan = null;
    this._planMeta = null;
    this._heatSprites = this._createHeatSprites();
    this._bindResize();
    this._bindInteractions();
  }

  _createHeatSprites() {
    const colors = {
      cyan: "34,211,238",
      orange: "251,146,60",
      red: "248,113,113"
    };
    const out = {};
    for (const [key, rgb] of Object.entries(colors)) {
      const c = document.createElement("canvas");
      c.width = 64;
      c.height = 64;
      const g = c.getContext("2d");
      const grad = g.createRadialGradient(32, 32, 1, 32, 32, 32);
      grad.addColorStop(0, `rgba(${rgb},1)`);
      grad.addColorStop(1, `rgba(${rgb},0)`);
      g.fillStyle = grad;
      g.fillRect(0, 0, 64, 64);
      out[key] = c;
    }
    return out;
  }

  _bindResize() {
    const updateSize = () => {
      const rect = this.canvas.getBoundingClientRect();
      if (rect.width > 0 && rect.height > 0) {
        this._cssW = Math.max(200, Math.floor(rect.width));
        this._cssH = Math.max(200, Math.floor(rect.height));
      }
    };
    updateSize();
    if (typeof ResizeObserver !== "undefined") {
      this._ro = new ResizeObserver(updateSize);
      this._ro.observe(this.canvas);
    } else {
      window.addEventListener("resize", updateSize);
    }
  }

  setEnabled(enabled) {
    this.enabled = enabled;
    if (!enabled) {
      this.dragging = false;
      this.lastMouse = null;
    }
  }

  resetView() {
    this.zoom = 1.0;
    this.panX = 0;
    this.panY = 0;
  }

  _bindInteractions() {
    this.canvas.addEventListener("contextmenu", (e) => {
      if (this.enabled) e.preventDefault();
    });

    this.canvas.addEventListener("wheel", (e) => {
      if (!this.enabled) return;
      e.preventDefault();
      const rect = this.canvas.getBoundingClientRect();
      const mx = e.clientX - rect.left - rect.width * 0.5;
      const my = e.clientY - rect.top - rect.height * 0.5;
      const oldZoom = this.zoom;
      const factor = e.deltaY < 0 ? 1.12 : 1 / 1.12;
      const newZoom = Math.max(0.55, Math.min(4.5, oldZoom * factor));
      const ratio = newZoom / oldZoom;
      // Anchor zoom directly under the mouse cursor
      this.panX = mx - (mx - this.panX) * ratio;
      this.panY = my - (my - this.panY) * ratio;
      this.zoom = newZoom;
    }, { passive: false });

    this.canvas.addEventListener("mousedown", (e) => {
      if (!this.enabled) return;
      e.preventDefault();
      this.dragging = true;
      this.lastMouse = { x: e.clientX, y: e.clientY };
    });

    window.addEventListener("mouseup", () => {
      this.dragging = false;
      this.lastMouse = null;
    });

    window.addEventListener("mousemove", (e) => {
      if (!this.enabled || !this.dragging || !this.lastMouse) return;
      this.panX += e.clientX - this.lastMouse.x;
      this.panY += e.clientY - this.lastMouse.y;
      this.lastMouse = { x: e.clientX, y: e.clientY };
    });

    this.canvas.addEventListener("dblclick", () => {
      if (this.enabled) this.resetView();
    });
  }

  render(state) {
    const {
      floorPlan,
      rtiFrame,
      links = [],
      emitters = [],
      receiverPosition = { x: 0, y: 0 },
      showLinks = false,
      showFresnel = false,
      showLabels = false,
      isArmed = true,
      nowMs = performance.now()
    } = state;

    const dpr = window.devicePixelRatio || 1;
    const w = this._cssW;
    const h = this._cssH;
    if (this.canvas.width !== Math.floor(w * dpr) || this.canvas.height !== Math.floor(h * dpr)) {
      this.canvas.width = Math.floor(w * dpr);
      this.canvas.height = Math.floor(h * dpr);
    }

    const ctx = this.ctx;
    ctx.save();
    ctx.scale(dpr, dpr);

    // Background radial radar gradient
    const bg = ctx.createRadialGradient(w * 0.5, h * 0.5, 20, w * 0.5, h * 0.5, Math.max(w, h) * 0.65);
    bg.addColorStop(0, "#0d1a2a");
    bg.addColorStop(1, "#060b13");
    ctx.fillStyle = bg;
    ctx.fillRect(0, 0, w, h);

    // Cache horizontal wall alignment & bounds by floorPlan reference
    const wallCount = floorPlan?.walls?.length || 0;
    if (this._cachedPlan !== floorPlan || this._planMeta?.wallCount !== wallCount) {
      const angle = longestWallAlignmentAngle(floorPlan);
      const cosA = Math.cos(angle);
      const sinA = Math.sin(angle);
      let rawMinX = Infinity, rawMaxX = -Infinity, rawMinY = Infinity, rawMaxY = -Infinity;
      for (const wall of floorPlan?.walls || []) {
        rawMinX = Math.min(rawMinX, wall.start.x, wall.end.x);
        rawMaxX = Math.max(rawMaxX, wall.start.x, wall.end.x);
        rawMinY = Math.min(rawMinY, wall.start.y, wall.end.y);
        rawMaxY = Math.max(rawMaxY, wall.start.y, wall.end.y);
      }
      const hasWalls = Number.isFinite(rawMinX);
      const pivot = hasWalls
        ? { x: (rawMinX + rawMaxX) * 0.5, y: (rawMinY + rawMaxY) * 0.5 }
        : null;
      let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
      if (hasWalls) {
        const rotP = (pt) => {
          const dx = pt.x - pivot.x, dy = pt.y - pivot.y;
          return { x: pivot.x + dx * cosA - dy * sinA, y: pivot.y + dx * sinA + dy * cosA };
        };
        for (const wall of floorPlan.walls) {
          const a = rotP(wall.start), b = rotP(wall.end);
          minX = Math.min(minX, a.x, b.x); maxX = Math.max(maxX, a.x, b.x);
          minY = Math.min(minY, a.y, b.y); maxY = Math.max(maxY, a.y, b.y);
        }
        for (const o of floorPlan.objects || []) {
          const c = rotP(o.center);
          minX = Math.min(minX, c.x); maxX = Math.max(maxX, c.x);
          minY = Math.min(minY, c.y); maxY = Math.max(maxY, c.y);
        }
      }
      this._cachedPlan = floorPlan;
      this._planMeta = { wallCount, angle, cosA, sinA, hasWalls, pivot, minX, maxX, minY, maxY };
    }

    const { angle, cosA, sinA, hasWalls } = this._planMeta;
    const pivot = hasWalls ? this._planMeta.pivot : receiverPosition;
    const rot = (pt) => {
      const dx = pt.x - pivot.x, dy = pt.y - pivot.y;
      return { x: pivot.x + dx * cosA - dy * sinA, y: pivot.y + dx * sinA + dy * cosA };
    };

    const padM = 0.85;
    const minX = (hasWalls ? this._planMeta.minX : receiverPosition.x - 3) - padM;
    const maxX = (hasWalls ? this._planMeta.maxX : receiverPosition.x + 3) + padM;
    const minY = (hasWalls ? this._planMeta.minY : receiverPosition.y - 3) - padM;
    const maxY = (hasWalls ? this._planMeta.maxY : receiverPosition.y + 3) + padM;
    const bw = Math.max(1, maxX - minX);
    const bh = Math.max(1, maxY - minY);

    const padPx = 28;
    const baseScale = Math.min((w - padPx * 2) / bw, (h - padPx * 2) / bh);
    const scale = baseScale * this.zoom;
    const offsetX = (w - bw * scale) * 0.5 + this.panX;
    const offsetY = (h - bh * scale) * 0.5 - this.panY;

    const displayToScreen = (r) => ({
      x: (r.x - minX) * scale + offsetX,
      y: h - ((r.y - minY) * scale + offsetY)
    });
    const toScreen = (pt) => displayToScreen(rot(pt));

    // 1. Subtle 1-meter architectural grid
    ctx.strokeStyle = "rgba(255,255,255,0.045)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let gx = Math.floor(minX); gx <= Math.ceil(maxX); gx++) {
      const p1 = displayToScreen({ x: gx, y: minY });
      const p2 = displayToScreen({ x: gx, y: maxY });
      ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y);
    }
    for (let gy = Math.floor(minY); gy <= Math.ceil(maxY); gy++) {
      const p1 = displayToScreen({ x: minX, y: gy });
      const p2 = displayToScreen({ x: maxX, y: gy });
      ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y);
    }
    ctx.stroke();

    // 2. Animated pulse ring from iPhone
    const rxScreen = toScreen(receiverPosition);
    const phase = (nowMs % 3000) / 3000;
    const pulseR = (0.3 + phase * 5.0) * scale;
    ctx.beginPath();
    ctx.arc(rxScreen.x, rxScreen.y, pulseR, 0, Math.PI * 2);
    ctx.strokeStyle = `rgba(45, 212, 240, ${(1 - phase) * 0.25})`;
    ctx.lineWidth = 1.5;
    ctx.stroke();

    // 3. Glowing RTI Heatmap (using pre-baked radial sprites instead of per-voxel gradients)
    if (isArmed && rtiFrame && rtiFrame.values?.length && rtiFrame.grid?.centers?.length) {
      const normDenom = Math.max(0.75, rtiFrame.maxIntensity || 0.75);
      const rad = (rtiFrame.grid.cellSize || 0.35) * scale * 1.25;
      const diam = rad * 2;
      const count = Math.min(rtiFrame.values.length, rtiFrame.grid.centers.length);
      for (let i = 0; i < count; i++) {
        const v = rtiFrame.values[i];
        if (v < 0.14) continue;
        const center = rtiFrame.grid.centers[i];
        if (!center) continue;
        const t = Math.min(1, v / normDenom);
        const pt = toScreen(center);
        const sprite = t < 0.45 ? this._heatSprites.cyan : t < 0.75 ? this._heatSprites.orange : this._heatSprites.red;
        ctx.globalAlpha = 0.16 + 0.42 * t;
        ctx.drawImage(sprite, pt.x - rad, pt.y - rad, diam, diam);
      }
      ctx.globalAlpha = 1.0;
    }

    // 4. Furniture outlines (rotated by yawRadians + floor alignment)
    for (const obj of floorPlan?.objects || []) {
      const c = toScreen(obj.center);
      const ow = (obj.width || 0.7) * scale;
      const oh = (obj.depth || 0.7) * scale;
      ctx.save();
      ctx.translate(c.x, c.y);
      ctx.rotate(-((obj.yawRadians || 0) + angle));
      ctx.fillStyle = "rgba(255,255,255,0.05)";
      ctx.strokeStyle = "rgba(255,255,255,0.16)";
      ctx.lineWidth = 1;
      ctx.fillRect(-ow * 0.5, -oh * 0.5, ow, oh);
      ctx.strokeRect(-ow * 0.5, -oh * 0.5, ow, oh);
      ctx.restore();
    }

    // 5. Links & optional Fresnel zones
    for (const link of links) {
      const p1 = toScreen(link.receiverPosition);
      const p2 = toScreen(link.emitterPosition);
      const disrupted = link.motionZScore >= 1.8;
      if (!showLinks && !disrupted) continue;

      if (!disrupted) {
        ctx.strokeStyle = "rgba(45, 212, 240, 0.12)";
        ctx.lineWidth = 1;
        ctx.beginPath();
        ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y);
        ctx.stroke();
        continue;
      }

      const color = link.motionZScore >= 2.5 ? (link.isThroughWall ? "#f87171" : "#fb923c") : "#facc15";
      if (showFresnel) {
        const midX = (p1.x + p2.x) * 0.5;
        const midY = (p1.y + p2.y) * 0.5;
        const len = Math.hypot(p2.x - p1.x, p2.y - p1.y);
        const ang = Math.atan2(p2.y - p1.y, p2.x - p1.x);
        const minor = Math.max(8, (link.maxFresnelRadiusMeters || 0.35) * scale);
        ctx.save();
        ctx.translate(midX, midY);
        ctx.rotate(ang);
        ctx.beginPath();
        ctx.ellipse(0, 0, len * 0.5, minor, 0, 0, Math.PI * 2);
        ctx.fillStyle = link.isThroughWall ? "rgba(248,113,113,0.12)" : "rgba(251,146,60,0.12)";
        ctx.fill();
        ctx.strokeStyle = color;
        ctx.setLineDash([4, 4]);
        ctx.lineWidth = 1;
        ctx.stroke();
        ctx.restore();
      }

      ctx.strokeStyle = color;
      ctx.lineWidth = 2.2;
      ctx.beginPath();
      ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y);
      ctx.stroke();
    }

    // 6. Walls & Doorways
    ctx.strokeStyle = "rgba(241, 245, 249, 0.92)";
    ctx.lineWidth = 3.5;
    ctx.lineCap = "round";
    for (const wall of floorPlan?.walls || []) {
      const a = toScreen(wall.start);
      const b = toScreen(wall.end);
      ctx.beginPath();
      ctx.moveTo(a.x, a.y); ctx.lineTo(b.x, b.y);
      ctx.stroke();
    }
    for (const door of floorPlan?.doors || []) {
      const a = toScreen(door.start);
      const b = toScreen(door.end);
      ctx.strokeStyle = "#08101c";
      ctx.lineWidth = 5;
      ctx.beginPath(); ctx.moveTo(a.x, a.y); ctx.lineTo(b.x, b.y); ctx.stroke();
      ctx.save();
      ctx.strokeStyle = "rgba(45, 212, 240, 0.7)";
      ctx.lineWidth = 1.6;
      ctx.setLineDash([4, 3]);
      ctx.beginPath(); ctx.moveTo(a.x, a.y); ctx.lineTo(b.x, b.y); ctx.stroke();
      ctx.restore();
    }

    // 7. Emitters (clean minimal dots, optional labels)
    for (const em of emitters) {
      if (!em.position) continue;
      const p = toScreen(em.position);
      const mob = em.mobility || "Stationary";
      const color = mob === "Moving" ? "#c084fc" : mob === "Relocated" ? "#fb923c" : em.isUserLocked ? "#34d399" : "#38bdf8";

      ctx.fillStyle = color;
      ctx.beginPath();
      ctx.arc(p.x, p.y, 4.5, 0, Math.PI * 2);
      ctx.fill();

      if (showLabels || em.isUserLocked) {
        ctx.font = "600 10px ui-sans-serif, system-ui, sans-serif";
        ctx.fillStyle = "rgba(241,245,249,0.85)";
        ctx.textAlign = "center";
        const rawName = em.name || "RF Beacon";
        const label = rawName.length > 16 ? rawName.slice(0, 15) + "…" : rawName;
        ctx.fillText(label, p.x, p.y - 10);
      }
    }

    // 8. Glowing Kalman Motion Trail + Peak Reticle
    if (isArmed && rtiFrame?.motionTrail?.length >= 2) {
      const trail = rtiFrame.motionTrail;
      for (let i = 1; i < trail.length; i++) {
        const a = toScreen(trail[i - 1]);
        const b = toScreen(trail[i]);
        const frac = i / trail.length;
        ctx.strokeStyle = `rgba(251, 146, 60, ${0.15 + 0.7 * frac})`;
        ctx.lineWidth = 1.5 + 3.0 * frac;
        ctx.lineCap = "round";
        ctx.beginPath();
        ctx.moveTo(a.x, a.y);
        ctx.lineTo(b.x, b.y);
        ctx.stroke();
      }
    }

    if (isArmed && rtiFrame?.peakPosition) {
      const target = rtiFrame.target;
      const peakPt = target?.center || rtiFrame.peakPosition;
      const pk = toScreen(peakPt);
      const isSmall = target?.classification === "Small / Gesture";
      const accentHex = isSmall ? "#facc15" : "#f87171";
      const accentRgb = isSmall ? "250,204,21" : "248,113,113";

      const rxPx = Math.max(12, (target?.semiMajorMeters || 0.35) * scale);
      const ryPx = Math.max(10, (target?.semiMinorMeters || 0.25) * scale);
      const rotAng = -((target?.orientationRadians || 0) + angle);

      // Oriented 2D spatial covariance footprint ellipse
      ctx.save();
      ctx.translate(pk.x, pk.y);
      ctx.rotate(rotAng);
      ctx.fillStyle = `rgba(${accentRgb}, 0.20)`;
      ctx.strokeStyle = accentHex;
      ctx.lineWidth = 2.2;
      ctx.beginPath();
      ctx.ellipse(0, 0, rxPx, ryPx, 0, 0, Math.PI * 2);
      ctx.fill();
      ctx.stroke();
      ctx.restore();

      // Velocity heading vector when clearly moving
      if (target && target.speedMps >= 0.25) {
        const arrowEnd = toScreen({
          x: peakPt.x + Math.cos(target.headingRadians) * Math.min(0.9, target.speedMps * 0.7),
          y: peakPt.y + Math.sin(target.headingRadians) * Math.min(0.9, target.speedMps * 0.7)
        });
        ctx.strokeStyle = "#fb923c";
        ctx.lineWidth = 2.2;
        ctx.beginPath();
        ctx.moveTo(pk.x, pk.y);
        ctx.lineTo(arrowEnd.x, arrowEnd.y);
        ctx.stroke();
      }

      const d = dist2D(receiverPosition, peakPt);
      const clsLabel = (target?.classification || "MOTION").toUpperCase();
      const sizeStr = target ? ` • ${(target.semiMajorMeters * 2).toFixed(1)}×${(target.semiMinorMeters * 2).toFixed(1)}m` : "";
      ctx.font = "700 10px ui-monospace, monospace";
      ctx.fillStyle = isSmall ? "#facc15" : "#fb923c";
      ctx.textAlign = "center";
      ctx.fillText(`${clsLabel} ${d.toFixed(1)}m${sizeStr}`, pk.x, pk.y - Math.max(rxPx, ryPx) - 8);
    }

    // 9. iPhone Receiver Dot
    ctx.fillStyle = "rgba(45, 212, 240, 0.25)";
    ctx.beginPath(); ctx.arc(rxScreen.x, rxScreen.y, 11, 0, Math.PI * 2); ctx.fill();
    ctx.strokeStyle = "#22d3ee";
    ctx.lineWidth = 2.2;
    ctx.stroke();
    ctx.fillStyle = "#ffffff";
    ctx.beginPath(); ctx.arc(rxScreen.x, rxScreen.y, 4, 0, Math.PI * 2); ctx.fill();

    ctx.restore();
  }
}
