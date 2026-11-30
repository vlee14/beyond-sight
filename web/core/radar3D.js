/**
 * Beyond Sight — Interactive 3D Architectural & Volumetric RF Reconstruction Renderer (Web)
 *
 * Pure zero-dependency 3D perspective canvas engine:
 *  - Drag to orbit (azimuth + elevation), scroll to zoom, double-click to reset
 *  - Translucent glass RoomPlan walls extruded to real wall height with crisp wireframe edges
 *  - 3D furniture blocks & doorway thresholds
 *  - Volumetric 3D RTI motion energy columns + glowing human-scale peak silhouette
 *  - Suspended 3D Fresnel beams penetrating translucent walls
 */

import { dist2D, longestWallAlignmentAngle } from "./physics.js";

export class Radar3DRenderer {
  constructor(canvas) {
    this.canvas = canvas;
    this.ctx = canvas.getContext("2d");
    this.yaw = -0.58;        // Orbit azimuth (rad)
    this.pitch = 0.62;       // Elevation angle (rad)
    this.distance = 9.5;     // Camera distance (meters)
    this.target = { x: 0, y: 0, z: 0.75 }; // Orbit/pan pivot in local 3D meters
    this.dragMode = null;    // "orbit" | "pan" | null
    this.lastMouse = null;
    this.enabled = false;
    this._lastRight = { x: 1, y: 0, z: 0 };
    this._lastUp = { x: 0, y: 0, z: 1 };
    this._cssW = 800;
    this._cssH = 600;
    this._cachedPlan = null;
    this._planMeta = null;
    this._drawList = [];
    this._bindResize();
    this._bindInteractions();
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
      this.dragMode = null;
      this.lastMouse = null;
    }
  }

  resetView() {
    this.yaw = -0.58;
    this.pitch = 0.62;
    this.distance = 9.5;
    this.target = { x: 0, y: 0, z: 0.75 };
  }

  _bindInteractions() {
    this.canvas.addEventListener("contextmenu", (e) => {
      if (this.enabled) e.preventDefault();
    });

    this.canvas.addEventListener("wheel", (e) => {
      if (!this.enabled) return;
      e.preventDefault();
      const factor = e.deltaY < 0 ? 0.91 : 1.1;
      this.distance = Math.max(2.5, Math.min(26.0, this.distance * factor));
    }, { passive: false });

    this.canvas.addEventListener("mousedown", (e) => {
      if (!this.enabled) return;
      e.preventDefault();
      if (e.button === 2 || e.button === 1 || e.shiftKey) {
        this.dragMode = "pan";
      } else if (e.button === 0) {
        this.dragMode = "orbit";
      }
      this.lastMouse = { x: e.clientX, y: e.clientY };
    });

    window.addEventListener("mouseup", () => {
      this.dragMode = null;
      this.lastMouse = null;
    });

    window.addEventListener("mousemove", (e) => {
      if (!this.enabled || !this.dragMode || !this.lastMouse) return;
      const dx = e.clientX - this.lastMouse.x;
      const dy = e.clientY - this.lastMouse.y;
      this.lastMouse = { x: e.clientX, y: e.clientY };

      if (this.dragMode === "orbit") {
        // Natural turntable orbit: dragging right rotates the room right with your cursor
        this.yaw -= dx * 0.007;
        this.pitch = Math.max(0.16, Math.min(1.45, this.pitch + dy * 0.0065));
      } else if (this.dragMode === "pan") {
        // Screen-space pan scaled by camera distance
        const panSpeed = this.distance * 0.0014;
        const r = this._lastRight;
        const u = this._lastUp;
        this.target.x -= (r.x * dx - u.x * dy) * panSpeed;
        this.target.y -= (r.y * dx - u.y * dy) * panSpeed;
        this.target.z = Math.max(-0.5, Math.min(3.5, this.target.z - (r.z * dx - u.z * dy) * panSpeed));
      }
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

    // Deep holographic backdrop
    const bg = ctx.createRadialGradient(w * 0.5, h * 0.45, 20, w * 0.5, h * 0.5, Math.max(w, h) * 0.72);
    bg.addColorStop(0, "#0e1d31");
    bg.addColorStop(1, "#050911");
    ctx.fillStyle = bg;
    ctx.fillRect(0, 0, w, h);

    // Cache floorplan alignment & center by reference
    const wallCount = floorPlan?.walls?.length || 0;
    if (this._cachedPlan !== floorPlan || this._planMeta?.wallCount !== wallCount) {
      const align = longestWallAlignmentAngle(floorPlan);
      let minX = Infinity, maxX = -Infinity, minY = Infinity, maxY = -Infinity;
      for (const wall of floorPlan?.walls || []) {
        minX = Math.min(minX, wall.start.x, wall.end.x);
        maxX = Math.max(maxX, wall.start.x, wall.end.x);
        minY = Math.min(minY, wall.start.y, wall.end.y);
        maxY = Math.max(maxY, wall.start.y, wall.end.y);
      }
      this._cachedPlan = floorPlan;
      const span = Number.isFinite(minX) ? Math.max(8, maxX - minX, maxY - minY) : 8;
      this._planMeta = {
        wallCount,
        align,
        cosA: Math.cos(align),
        sinA: Math.sin(align),
        center: Number.isFinite(minX) ? { x: (minX + maxX) * 0.5, y: (minY + maxY) * 0.5 } : null,
        gridHalf: Math.min(12, Math.max(4, Math.ceil(span * 0.6)))
      };
    }
    const { align, cosA, sinA, gridHalf } = this._planMeta;
    const center = this._planMeta.center || receiverPosition;

    // World (x, floorY) + vertical height z -> aligned centered 3D (X, Y_depth, Z_up)
    const toLocal3D = (pt, z = 0) => {
      const dx = pt.x - center.x;
      const dy = pt.y - center.y;
      return {
        x: dx * cosA - dy * sinA,
        y: dx * sinA + dy * cosA,
        z
      };
    };

    // Orbit camera basis around pan/orbit pivot `this.target`
    const cy = Math.cos(this.yaw), sy = Math.sin(this.yaw);
    const cp = Math.cos(this.pitch), sp = Math.sin(this.pitch);
    const camPos = {
      x: this.target.x + this.distance * cp * sy,
      y: this.target.y - this.distance * cp * cy,
      z: this.target.z + this.distance * sp
    };

    // Forward, Right, Up camera axes
    const fx = this.target.x - camPos.x;
    const fy = this.target.y - camPos.y;
    const fz = this.target.z - camPos.z;
    const fLen = Math.hypot(fx, fy, fz) || 1;
    const fwd = { x: fx / fLen, y: fy / fLen, z: fz / fLen };
    // Right = normalize(fwd x worldUp(0,0,1)) = (fwd.y, -fwd.x, 0)
    const rLen = Math.hypot(fwd.y, -fwd.x) || 1;
    const right = { x: fwd.y / rLen, y: -fwd.x / rLen, z: 0 };
    // Up = right x fwd
    const up = {
      x: right.y * fwd.z - right.z * fwd.y,
      y: right.z * fwd.x - right.x * fwd.z,
      z: right.x * fwd.y - right.y * fwd.x
    };
    this._lastRight = right;
    this._lastUp = up;

    const focal = Math.min(w, h) * 0.92;
    const project = (p3) => {
      const vx = p3.x - camPos.x;
      const vy = p3.y - camPos.y;
      const vz = p3.z - camPos.z;
      const depth = vx * fwd.x + vy * fwd.y + vz * fwd.z;
      if (depth < 0.25) return null;
      const cx = vx * right.x + vy * right.y + vz * right.z;
      const cyScr = vx * up.x + vy * up.y + vz * up.z;
      return {
        x: w * 0.5 + (cx * focal) / depth,
        y: h * 0.53 - (cyScr * focal) / depth,
        depth
      };
    };

    // 1. 3D Floor Plane Grid sized to the mapped space
    const gridExtent = gridHalf + 0.5;
    ctx.strokeStyle = "rgba(56, 189, 248, 0.08)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let g = -gridHalf; g <= gridHalf; g++) {
      const a1 = project({ x: g, y: -gridExtent, z: 0 });
      const b1 = project({ x: g, y: gridExtent, z: 0 });
      if (a1 && b1) { ctx.moveTo(a1.x, a1.y); ctx.lineTo(b1.x, b1.y); }
      const a2 = project({ x: -gridExtent, y: g, z: 0 });
      const b2 = project({ x: gridExtent, y: g, z: 0 });
      if (a2 && b2) { ctx.moveTo(a2.x, a2.y); ctx.lineTo(b2.x, b2.y); }
    }
    ctx.stroke();

    // 2. Animated 3D floor pulse ring centered at iPhone
    const phase = (nowMs % 3000) / 3000;
    const rxLocal = toLocal3D(receiverPosition, 0.02);
    const pulseR = 0.25 + phase * 4.5;
    ctx.beginPath();
    let started = false;
    for (let s = 0; s <= 40; s++) {
      const th = (s / 40) * Math.PI * 2;
      const p = project({ x: rxLocal.x + pulseR * Math.cos(th), y: rxLocal.y + pulseR * Math.sin(th), z: 0.02 });
      if (!p) continue;
      if (!started) { ctx.moveTo(p.x, p.y); started = true; } else { ctx.lineTo(p.x, p.y); }
    }
    ctx.strokeStyle = `rgba(34, 211, 238, ${(1 - phase) * 0.3})`;
    ctx.lineWidth = 1.5;
    ctx.stroke();

    // Collect depth-sorted translucent primitives into flat tagged structs (no per-voxel closures)
    const drawables = this._drawList;
    drawables.length = 0;

    // 3. Translucent Glass RoomPlan Walls
    for (const wall of floorPlan?.walls || []) {
      const wallH = wall.height || 2.55;
      const b0 = project(toLocal3D(wall.start, 0));
      const b1 = project(toLocal3D(wall.end, 0));
      const t1 = project(toLocal3D(wall.end, wallH));
      const t0 = project(toLocal3D(wall.start, wallH));
      if (!b0 || !b1 || !t1 || !t0) continue;
      drawables.push({
        type: 0,
        depth: (b0.depth + b1.depth + t1.depth + t0.depth) * 0.25,
        b0, b1, t1, t0
      });
    }

    // 4. 3D Doorway Threshold Frames
    for (const door of floorPlan?.doors || []) {
      const dh = 2.1;
      const p0 = project(toLocal3D(door.start, 0));
      const p1 = project(toLocal3D(door.end, 0));
      const p2 = project(toLocal3D(door.end, dh));
      const p3 = project(toLocal3D(door.start, dh));
      if (!p0 || !p1 || !p2 || !p3) continue;
      drawables.push({
        type: 1,
        depth: (p0.depth + p1.depth) * 0.5 - 0.05,
        p0, p1, p2, p3
      });
    }

    // 5. 3D Furniture Blocks (rotated by yawRadians + floor alignment)
    for (const obj of floorPlan?.objects || []) {
      const hw = (obj.width || 0.7) * 0.5;
      const hd = (obj.depth || 0.7) * 0.5;
      const oh = obj.category?.toLowerCase().includes("chair") ? 0.8 : 0.72;
      const c = toLocal3D(obj.center, 0);
      const yaw = (obj.yawRadians || 0) + align;
      const cy = Math.cos(yaw), sy = Math.sin(yaw);
      const corners = [
        [-hw, -hd], [hw, -hd], [hw, hd], [-hw, hd]
      ];
      const bp = [];
      const tp = [];
      let valid = true;
      let depthSum = 0;
      for (let i = 0; i < 4; i++) {
        const rx = corners[i][0] * cy - corners[i][1] * sy;
        const ry = corners[i][0] * sy + corners[i][1] * cy;
        const bPt = project({ x: c.x + rx, y: c.y + ry, z: 0 });
        const tPt = project({ x: c.x + rx, y: c.y + ry, z: oh });
        if (!bPt || !tPt) { valid = false; break; }
        bp.push(bPt);
        tp.push(tPt);
        depthSum += bPt.depth;
      }
      if (!valid) continue;
      drawables.push({ type: 2, depth: depthSum * 0.25, bp, tp });
    }

    // 6. Volumetric 3D RTI Energy Columns
    if (isArmed && rtiFrame && rtiFrame.values?.length && rtiFrame.grid?.centers?.length) {
      const normDenom = Math.max(0.75, rtiFrame.maxIntensity || 0.75);
      const cellSize = rtiFrame.grid.cellSize || 0.35;
      const count = Math.min(rtiFrame.values.length, rtiFrame.grid.centers.length);
      for (let i = 0; i < count; i++) {
        const v = rtiFrame.values[i];
        if (v < 0.16) continue;
        const pt = rtiFrame.grid.centers[i];
        if (!pt) continue;
        const t = Math.min(1, v / normDenom);
        const colH = 0.25 + t * 1.55;
        const b = project(toLocal3D(pt, 0.02));
        const top = project(toLocal3D(pt, colH));
        if (!b || !top) continue;
        const rad = Math.max(4, (cellSize * 0.55 * focal) / b.depth);
        const rgb = t < 0.45 ? "34,211,238" : t < 0.75 ? "251,146,60" : "248,113,113";
        drawables.push({ type: 3, depth: b.depth, b, top, rad, rgb, t });
      }
    }

    // Painter's algorithm sort (far -> near)
    drawables.sort((a, b) => b.depth - a.depth);
    for (let idx = 0; idx < drawables.length; idx++) {
      const d = drawables[idx];
      if (d.type === 0) {
        ctx.beginPath();
        ctx.moveTo(d.b0.x, d.b0.y);
        ctx.lineTo(d.b1.x, d.b1.y);
        ctx.lineTo(d.t1.x, d.t1.y);
        ctx.lineTo(d.t0.x, d.t0.y);
        ctx.closePath();
        ctx.fillStyle = "rgba(148, 197, 255, 0.09)";
        ctx.fill();
        ctx.strokeStyle = "rgba(186, 230, 253, 0.42)";
        ctx.lineWidth = 1.4;
        ctx.stroke();

        ctx.beginPath();
        ctx.moveTo(d.b0.x, d.b0.y);
        ctx.lineTo(d.b1.x, d.b1.y);
        ctx.strokeStyle = "rgba(241, 245, 249, 0.9)";
        ctx.lineWidth = 2.6;
        ctx.stroke();
      } else if (d.type === 1) {
        ctx.save();
        ctx.strokeStyle = "rgba(34, 211, 238, 0.85)";
        ctx.lineWidth = 1.8;
        ctx.setLineDash([4, 3]);
        ctx.beginPath();
        ctx.moveTo(d.p0.x, d.p0.y); ctx.lineTo(d.p3.x, d.p3.y);
        ctx.lineTo(d.p2.x, d.p2.y); ctx.lineTo(d.p1.x, d.p1.y);
        ctx.stroke();
        ctx.restore();
      } else if (d.type === 2) {
        ctx.fillStyle = "rgba(100, 116, 139, 0.16)";
        ctx.strokeStyle = "rgba(148, 163, 184, 0.35)";
        ctx.lineWidth = 1;
        ctx.beginPath();
        ctx.moveTo(d.tp[0].x, d.tp[0].y);
        for (let i = 1; i < 4; i++) ctx.lineTo(d.tp[i].x, d.tp[i].y);
        ctx.closePath();
        ctx.fill(); ctx.stroke();
        ctx.beginPath();
        for (let i = 0; i < 4; i++) {
          ctx.moveTo(d.bp[i].x, d.bp[i].y); ctx.lineTo(d.tp[i].x, d.tp[i].y);
        }
        ctx.stroke();
      } else {
        // Two-band tapered volumetric column (avoids 400+ createLinearGradient calls/frame)
        const midX = (d.b.x + d.top.x) * 0.5;
        const midY = (d.b.y + d.top.y) * 0.5;
        const midRad = d.rad * 0.72;
        ctx.fillStyle = `rgba(${d.rgb},${0.16 + 0.38 * d.t})`;
        ctx.beginPath();
        ctx.moveTo(d.b.x - d.rad, d.b.y);
        ctx.lineTo(d.b.x + d.rad, d.b.y);
        ctx.lineTo(midX + midRad, midY);
        ctx.lineTo(midX - midRad, midY);
        ctx.closePath();
        ctx.fill();

        ctx.fillStyle = `rgba(${d.rgb},${0.06 + 0.16 * d.t})`;
        ctx.beginPath();
        ctx.moveTo(midX - midRad, midY);
        ctx.lineTo(midX + midRad, midY);
        ctx.lineTo(d.top.x + d.rad * 0.45, d.top.y);
        ctx.lineTo(d.top.x - d.rad * 0.45, d.top.y);
        ctx.closePath();
        ctx.fill();

        ctx.fillStyle = `rgba(${d.rgb},${0.25 + 0.4 * d.t})`;
        ctx.beginPath();
        ctx.ellipse(d.b.x, d.b.y, d.rad, d.rad * 0.45, 0, 0, Math.PI * 2);
        ctx.fill();
      }
    }

    // 7. 3D Suspended RF Links (at ~0.95m height, visibly penetrating glass walls!)
    const linkZ = 0.95;
    for (const link of links) {
      const disrupted = link.motionZScore >= 1.8;
      if (!showLinks && !disrupted) continue;
      const p1 = project(toLocal3D(link.receiverPosition, linkZ));
      const p2 = project(toLocal3D(link.emitterPosition, linkZ));
      if (!p1 || !p2) continue;

      if (!disrupted) {
        ctx.strokeStyle = "rgba(56, 189, 248, 0.16)";
        ctx.lineWidth = 1;
        ctx.beginPath(); ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y); ctx.stroke();
        continue;
      }

      const color = link.motionZScore >= 2.5 ? (link.isThroughWall ? "#f87171" : "#fb923c") : "#facc15";
      ctx.strokeStyle = color;
      ctx.lineWidth = 2.4;
      ctx.beginPath(); ctx.moveTo(p1.x, p1.y); ctx.lineTo(p2.x, p2.y); ctx.stroke();

      // 3D Fresnel ring around midpoint of disrupted link
      if (showFresnel) {
        const midPt = {
          x: (link.receiverPosition.x + link.emitterPosition.x) * 0.5,
          y: (link.receiverPosition.y + link.emitterPosition.y) * 0.5
        };
        const mp = project(toLocal3D(midPt, linkZ));
        if (mp) {
          const rPx = Math.max(8, ((link.maxFresnelRadiusMeters || 0.35) * focal) / mp.depth);
          ctx.save();
          ctx.strokeStyle = color;
          ctx.setLineDash([3, 3]);
          ctx.lineWidth = 1.2;
          ctx.beginPath();
          ctx.ellipse(mp.x, mp.y, rPx * 0.65, rPx, 0, 0, Math.PI * 2);
          ctx.stroke();
          ctx.restore();
        }
      }
    }

    // 8. Floating 3D Emitters with vertical floor drop-pins
    for (const em of emitters) {
      if (!em.position) continue;
      const pf = project(toLocal3D(em.position, 0));
      const pt = project(toLocal3D(em.position, linkZ));
      if (!pf || !pt) continue;
      const mob = em.mobility || "Stationary";
      const color = mob === "Moving" ? "#c084fc" : mob === "Relocated" ? "#fb923c" : em.isUserLocked ? "#34d399" : "#38bdf8";

      // Drop-pin line
      ctx.strokeStyle = "rgba(255,255,255,0.2)";
      ctx.lineWidth = 1;
      ctx.beginPath(); ctx.moveTo(pf.x, pf.y); ctx.lineTo(pt.x, pt.y); ctx.stroke();

      // Glowing node orb
      ctx.fillStyle = color;
      ctx.beginPath(); ctx.arc(pt.x, pt.y, 4.8, 0, Math.PI * 2); ctx.fill();

      if (showLabels || em.isUserLocked) {
        ctx.font = "600 10px ui-sans-serif, system-ui, sans-serif";
        ctx.fillStyle = "rgba(241,245,249,0.88)";
        ctx.textAlign = "center";
        const rawName = em.name || "RF Beacon";
        const label = rawName.length > 16 ? rawName.slice(0, 15) + "…" : rawName;
        ctx.fillText(label, pt.x, pt.y - 10);
      }
    }

    // 9. 3D Glowing Kalman Motion Trail + Peak Human-Scale Column Reticle
    if (isArmed && rtiFrame?.motionTrail?.length >= 2) {
      const trail = rtiFrame.motionTrail;
      for (let i = 1; i < trail.length; i++) {
        const pA = project(toLocal3D(trail[i - 1], 0.95));
        const pB = project(toLocal3D(trail[i], 0.95));
        if (!pA || !pB) continue;
        const frac = i / trail.length;
        ctx.strokeStyle = `rgba(251, 146, 60, ${0.18 + 0.72 * frac})`;
        ctx.lineWidth = 1.6 + 3.0 * frac;
        ctx.lineCap = "round";
        ctx.beginPath();
        ctx.moveTo(pA.x, pA.y);
        ctx.lineTo(pB.x, pB.y);
        ctx.stroke();
      }
    }

    if (isArmed && rtiFrame?.peakPosition) {
      const target = rtiFrame.target;
      const peakPt = target?.center || rtiFrame.peakPosition;
      const estH = target?.estimatedHeightMeters || 1.68;
      const major = target?.semiMajorMeters || 0.35;
      const minor = target?.semiMinorMeters || 0.26;
      const orient = (target?.orientationRadians || 0) + align;
      const isSmall = target?.classification === "Small / Gesture";
      const targetRgb = isSmall ? "250,204,21" : "248,113,113";
      const targetHex = isSmall ? "#facc15" : "#f87171";

      const localCenter = toLocal3D(peakPt, 0);
      const base = project({ x: localCenter.x, y: localCenter.y, z: 0.02 });
      const head = project({ x: localCenter.x, y: localCenter.y, z: estH });
      if (base && head) {
        const cosO = Math.cos(orient), sinO = Math.sin(orient);
        const buildRing = (zHeight, scaleFactor) => {
          const pts = [];
          for (let s = 0; s < 28; s++) {
            const th = (s / 28) * Math.PI * 2;
            const lx = major * scaleFactor * Math.cos(th);
            const ly = minor * scaleFactor * Math.sin(th);
            const wx = localCenter.x + lx * cosO - ly * sinO;
            const wy = localCenter.y + lx * sinO + ly * cosO;
            const p = project({ x: wx, y: wy, z: zHeight });
            if (p) pts.push(p);
          }
          return pts;
        };

        // Oriented 3D floor footprint ellipse + mid-height & top silhouette contours
        const floorRing = buildRing(0.03, 1.0);
        const midRing = buildRing(estH * 0.55, isSmall ? 0.75 : 0.72);
        const topRing = buildRing(estH * 0.92, isSmall ? 0.35 : 0.42);

        if (floorRing.length >= 6) {
          ctx.beginPath();
          ctx.moveTo(floorRing[0].x, floorRing[0].y);
          for (let i = 1; i < floorRing.length; i++) ctx.lineTo(floorRing[i].x, floorRing[i].y);
          ctx.closePath();
          ctx.fillStyle = `rgba(${targetRgb}, 0.16)`;
          ctx.fill();
          ctx.strokeStyle = targetHex;
          ctx.lineWidth = 2;
          ctx.stroke();
        }
        if (midRing.length >= 6) {
          ctx.beginPath();
          ctx.moveTo(midRing[0].x, midRing[0].y);
          for (let i = 1; i < midRing.length; i++) ctx.lineTo(midRing[i].x, midRing[i].y);
          ctx.closePath();
          ctx.fillStyle = `rgba(${targetRgb}, 0.12)`;
          ctx.fill();
          ctx.strokeStyle = `rgba(${targetRgb}, 0.55)`;
          ctx.lineWidth = 1.2;
          ctx.stroke();
        }
        if (topRing.length >= 6) {
          ctx.beginPath();
          ctx.moveTo(topRing[0].x, topRing[0].y);
          for (let i = 1; i < topRing.length; i++) ctx.lineTo(topRing[i].x, topRing[i].y);
          ctx.closePath();
          ctx.strokeStyle = `rgba(${targetRgb}, 0.42)`;
          ctx.lineWidth = 1;
          ctx.stroke();
        }
        // Subtle vertical silhouette ribs connecting floor -> mid -> top
        if (floorRing.length === midRing.length && floorRing.length >= 8) {
          ctx.strokeStyle = `rgba(${targetRgb}, 0.28)`;
          ctx.lineWidth = 1;
          ctx.beginPath();
          for (let i = 0; i < floorRing.length; i += 7) {
            ctx.moveTo(floorRing[i].x, floorRing[i].y);
            ctx.lineTo(midRing[i].x, midRing[i].y);
            if (topRing[i]) ctx.lineTo(topRing[i].x, topRing[i].y);
          }
          ctx.stroke();
        }

        // Center axis + head marker
        ctx.beginPath();
        ctx.moveTo(base.x, base.y);
        ctx.lineTo(head.x, head.y);
        ctx.strokeStyle = `rgba(${targetRgb}, 0.72)`;
        ctx.lineWidth = 2;
        ctx.stroke();

        ctx.fillStyle = targetHex;
        ctx.beginPath(); ctx.arc(head.x, head.y, isSmall ? 5 : 6.5, 0, Math.PI * 2); ctx.fill();

        const d = dist2D(receiverPosition, peakPt);
        const clsLabel = (target?.classification || "MOTION").toUpperCase();
        const sizeLabel = `${(major * 2).toFixed(1)}×${(minor * 2).toFixed(1)}m`;
        ctx.font = "700 10px ui-monospace, monospace";
        ctx.fillStyle = isSmall ? "#facc15" : "#fb923c";
        ctx.textAlign = "center";
        ctx.fillText(`${clsLabel} • ${d.toFixed(1)}m (${sizeLabel})`, head.x, head.y - 12);
      }
    }

    // 10. 3D iPhone Receiver Beacon
    const rxFloor = project(toLocal3D(receiverPosition, 0));
    const rxTop = project(toLocal3D(receiverPosition, linkZ));
    if (rxFloor && rxTop) {
      ctx.strokeStyle = "rgba(34, 211, 238, 0.55)";
      ctx.lineWidth = 1.6;
      ctx.beginPath(); ctx.moveTo(rxFloor.x, rxFloor.y); ctx.lineTo(rxTop.x, rxTop.y); ctx.stroke();

      ctx.fillStyle = "rgba(34, 211, 238, 0.28)";
      ctx.beginPath(); ctx.arc(rxTop.x, rxTop.y, 10, 0, Math.PI * 2); ctx.fill();
      ctx.strokeStyle = "#22d3ee";
      ctx.lineWidth = 2;
      ctx.stroke();
      ctx.fillStyle = "#ffffff";
      ctx.beginPath(); ctx.arc(rxTop.x, rxTop.y, 4, 0, Math.PI * 2); ctx.fill();
    }

    ctx.restore();
  }
}
