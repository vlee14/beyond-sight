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
    this._bindInteractions();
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

    const rect = this.canvas.getBoundingClientRect();
    const dpr = window.devicePixelRatio || 1;
    const w = Math.max(200, Math.floor(rect.width));
    const h = Math.max(200, Math.floor(rect.height));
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

    // Align floorplan so longest wall runs cleanly along X
    const align = longestWallAlignmentAngle(floorPlan);
    const cosA = Math.cos(align), sinA = Math.sin(align);

    const xs = [], ys = [];
    for (const wall of floorPlan?.walls || []) {
      xs.push(wall.start.x, wall.end.x);
      ys.push(wall.start.y, wall.end.y);
    }
    const center = xs.length
      ? { x: (Math.min(...xs) + Math.max(...xs)) * 0.5, y: (Math.min(...ys) + Math.max(...ys)) * 0.5 }
      : receiverPosition;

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

    // 1. 3D Floor Plane Grid (-4m .. +4m)
    const gridExtent = 4.5;
    ctx.strokeStyle = "rgba(56, 189, 248, 0.08)";
    ctx.lineWidth = 1;
    ctx.beginPath();
    for (let g = -4; g <= 4; g++) {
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

    // Collect depth-sorted translucent primitives (walls, furniture, volumetric RTI pillars)
    const drawables = [];

    // 3. Translucent Glass RoomPlan Walls
    for (const wall of floorPlan?.walls || []) {
      const wallH = wall.height || 2.55;
      const b0 = toLocal3D(wall.start, 0);
      const b1 = toLocal3D(wall.end, 0);
      const t1 = toLocal3D(wall.end, wallH);
      const t0 = toLocal3D(wall.start, wallH);
      const pts = [project(b0), project(b1), project(t1), project(t0)];
      if (pts.some((p) => !p)) continue;
      const avgDepth = (pts[0].depth + pts[1].depth + pts[2].depth + pts[3].depth) * 0.25;
      drawables.push({
        depth: avgDepth,
        draw: () => {
          ctx.beginPath();
          ctx.moveTo(pts[0].x, pts[0].y);
          ctx.lineTo(pts[1].x, pts[1].y);
          ctx.lineTo(pts[2].x, pts[2].y);
          ctx.lineTo(pts[3].x, pts[3].y);
          ctx.closePath();
          ctx.fillStyle = "rgba(148, 197, 255, 0.09)";
          ctx.fill();
          ctx.strokeStyle = "rgba(186, 230, 253, 0.42)";
          ctx.lineWidth = 1.4;
          ctx.stroke();

          // Bright floor footprint line
          ctx.beginPath();
          ctx.moveTo(pts[0].x, pts[0].y);
          ctx.lineTo(pts[1].x, pts[1].y);
          ctx.strokeStyle = "rgba(241, 245, 249, 0.9)";
          ctx.lineWidth = 2.6;
          ctx.stroke();
        }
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
        depth: (p0.depth + p1.depth) * 0.5 - 0.05,
        draw: () => {
          ctx.save();
          ctx.strokeStyle = "rgba(34, 211, 238, 0.85)";
          ctx.lineWidth = 1.8;
          ctx.setLineDash([4, 3]);
          ctx.beginPath();
          ctx.moveTo(p0.x, p0.y); ctx.lineTo(p3.x, p3.y);
          ctx.lineTo(p2.x, p2.y); ctx.lineTo(p1.x, p1.y);
          ctx.stroke();
          ctx.restore();
        }
      });
    }

    // 5. 3D Furniture Blocks
    for (const obj of floorPlan?.objects || []) {
      const hw = (obj.width || 0.7) * 0.5;
      const hd = (obj.depth || 0.7) * 0.5;
      const oh = obj.category?.toLowerCase().includes("chair") ? 0.8 : 0.72;
      const c = toLocal3D(obj.center, 0);
      const base = [
        { x: c.x - hw, y: c.y - hd, z: 0 },
        { x: c.x + hw, y: c.y - hd, z: 0 },
        { x: c.x + hw, y: c.y + hd, z: 0 },
        { x: c.x - hw, y: c.y + hd, z: 0 }
      ];
      const top = base.map((p) => ({ ...p, z: oh }));
      const bp = base.map(project), tp = top.map(project);
      if (bp.some((p) => !p) || tp.some((p) => !p)) continue;
      const depth = bp.reduce((s, p) => s + p.depth, 0) * 0.25;
      drawables.push({
        depth,
        draw: () => {
          ctx.fillStyle = "rgba(100, 116, 139, 0.16)";
          ctx.strokeStyle = "rgba(148, 163, 184, 0.35)";
          ctx.lineWidth = 1;
          // Top face
          ctx.beginPath();
          ctx.moveTo(tp[0].x, tp[0].y);
          for (let i = 1; i < 4; i++) ctx.lineTo(tp[i].x, tp[i].y);
          ctx.closePath();
          ctx.fill(); ctx.stroke();
          // Vertical posts
          ctx.beginPath();
          for (let i = 0; i < 4; i++) {
            ctx.moveTo(bp[i].x, bp[i].y); ctx.lineTo(tp[i].x, tp[i].y);
          }
          ctx.stroke();
        }
      });
    }

    // 6. Volumetric 3D RTI Energy Columns
    if (isArmed && rtiFrame && rtiFrame.values?.length) {
      const normDenom = Math.max(0.75, rtiFrame.maxIntensity || 0.75);
      for (let i = 0; i < rtiFrame.values.length; i++) {
        const v = rtiFrame.values[i];
        if (v < 0.16) continue;
        const t = Math.min(1, v / normDenom);
        const colH = 0.25 + t * 1.55; // rises up to ~1.8m human height
        const pt = rtiFrame.grid.centers[i];
        const b = project(toLocal3D(pt, 0.02));
        const top = project(toLocal3D(pt, colH));
        if (!b || !top) continue;
        const rad = Math.max(4, (rtiFrame.grid.cellSize * 0.55 * focal) / b.depth);
        const rgb = t < 0.45 ? "34,211,238" : t < 0.75 ? "251,146,60" : "248,113,113";
        drawables.push({
          depth: b.depth,
          draw: () => {
            const grad = ctx.createLinearGradient(b.x, b.y, top.x, top.y);
            grad.addColorStop(0, `rgba(${rgb},${0.18 + 0.45 * t})`);
            grad.addColorStop(1, `rgba(${rgb},0.02)`);
            ctx.fillStyle = grad;
            ctx.beginPath();
            ctx.moveTo(b.x - rad, b.y);
            ctx.lineTo(b.x + rad, b.y);
            ctx.lineTo(top.x + rad * 0.45, top.y);
            ctx.lineTo(top.x - rad * 0.45, top.y);
            ctx.closePath();
            ctx.fill();

            // Glowing floor base disc
            ctx.fillStyle = `rgba(${rgb},${0.25 + 0.4 * t})`;
            ctx.beginPath();
            ctx.ellipse(b.x, b.y, rad, rad * 0.45, 0, 0, Math.PI * 2);
            ctx.fill();
          }
        });
      }
    }

    // Painter's algorithm sort (far -> near)
    drawables.sort((a, b) => b.depth - a.depth);
    for (const d of drawables) d.draw();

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
        const label = em.name.length > 16 ? em.name.slice(0, 15) + "…" : em.name;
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
      const base = project(toLocal3D(rtiFrame.peakPosition, 0));
      const head = project(toLocal3D(rtiFrame.peakPosition, 1.72));
      if (base && head) {
        const pulseR = Math.max(10, (0.35 * focal) / base.depth);
        ctx.strokeStyle = "#f87171";
        ctx.lineWidth = 2;
        ctx.beginPath();
        ctx.ellipse(base.x, base.y, pulseR, pulseR * 0.45, 0, 0, Math.PI * 2);
        ctx.stroke();

        ctx.beginPath();
        ctx.moveTo(base.x, base.y);
        ctx.lineTo(head.x, head.y);
        ctx.strokeStyle = "rgba(248, 113, 113, 0.88)";
        ctx.lineWidth = 2.4;
        ctx.stroke();

        ctx.fillStyle = "#f87171";
        ctx.beginPath(); ctx.arc(head.x, head.y, 6.5, 0, Math.PI * 2); ctx.fill();

        const d = dist2D(receiverPosition, rtiFrame.peakPosition);
        const confPct = Math.round((rtiFrame.confidence || 0) * 100);
        ctx.font = "700 10px ui-monospace, monospace";
        ctx.fillStyle = "#fb923c";
        ctx.textAlign = "center";
        ctx.fillText(`MOTION ${d.toFixed(1)}m${confPct > 0 ? ` • ${confPct}%` : ""}`, head.x, head.y - 12);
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
