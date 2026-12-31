/**
 * TTA Fitness Hub — On-Device Live Camera Basketball Detector & Shot Attempt FSM
 *
 * Zero server uploads, zero external dependencies, 100% youth-safe on-device inference.
 * Designed for 30–60 FPS live phone/iPad/MacBook tripod tracking with deterministic
 * physics parity to `shot-tracker/shot_fsm.py`.
 */

import { classifyCourtZone, projectCourtPoint } from "./shot-tracker-ui.mjs";

export const LIVE_MODEL_VERSION = "tta-live-browser-fsm-v1";

/**
 * Fast single-pass basketball candidate detector on a downscaled RGBA frame (e.g. 320x180).
 * Combines indoor basketball HSV orange band + inter-frame luminance motion so static
 * orange gym cones, bleachers, or shirts are automatically rejected.
 */
export function detectBasketballInRgba(
  rgba,
  prevLuma,
  width,
  height,
  {
    motionThreshold = 16,
    minPixels = 10,
    maxPixels = 900,
    cellSize = 16
  } = {}
) {
  const total = width * height;
  const nextLuma = new Uint8Array(total);
  const cols = Math.ceil(width / cellSize);
  const rows = Math.ceil(height / cellSize);
  const cellCount = new Uint16Array(cols * rows);
  const cellSumX = new Float32Array(cols * rows);
  const cellSumY = new Float32Array(cols * rows);

  const hasPrev = prevLuma && prevLuma.length === total;

  for (let y = 0; y < height; y++) {
    const rowOff = y * width;
    const cy = (y / cellSize) | 0;
    for (let x = 0; x < width; x++) {
      const idx = rowOff + x;
      const p = idx << 2;
      const r = rgba[p];
      const g = rgba[p + 1];
      const b = rgba[p + 2];

      // Fast integer luminance approximation
      const luma = (r * 77 + g * 150 + b * 29) >> 8;
      nextLuma[idx] = luma;

      if (!hasPrev) continue;
      if (Math.abs(luma - prevLuma[idx]) < motionThreshold) continue;

      // Fast basketball orange HSV check: R dominant, warm orange hue (~6..36 deg), solid saturation
      const maxC = r > g ? (r > b ? r : b) : (g > b ? g : b);
      if (maxC < 64) continue; // Value >= 0.25
      const minC = r < g ? (r < b ? r : b) : (g < b ? g : b);
      const delta = maxC - minC;
      if (delta < 28) continue;
      if (delta * 100 < maxC * 30) continue; // Saturation >= 0.30
      if (maxC !== r || g < b) continue; // Orange hue sector (0..60 deg)

      // Hue in [6, 38] deg -> (g - b) / delta in [0.10, 0.64]
      const hFrac = (g - b) / delta;
      if (hFrac < 0.08 || hFrac > 0.68) continue;

      const cIdx = cy * cols + ((x / cellSize) | 0);
      cellCount[cIdx] += 1;
      cellSumX[cIdx] += x;
      cellSumY[cIdx] += y;
    }
  }

  if (!hasPrev) {
    return { x: null, y: null, radiusPx: 0, confidence: 0, pixelCount: 0, nextLuma };
  }

  // Find peak 3x3 cell cluster (handles ball straddling grid cell boundaries)
  let bestScore = 0;
  let bestCx = 0;
  let bestCy = 0;
  let bestCount = 0;

  for (let cy = 0; cy < rows; cy++) {
    for (let cx = 0; cx < cols; cx++) {
      const centerCnt = cellCount[cy * cols + cx];
      if (centerCnt < 3) continue;
      let sumCnt = 0;
      let sx = 0;
      let sy = 0;
      for (let dy = -1; dy <= 1; dy++) {
        const ny = cy + dy;
        if (ny < 0 || ny >= rows) continue;
        for (let dx = -1; dx <= 1; dx++) {
          const nx = cx + dx;
          if (nx < 0 || nx >= cols) continue;
          const k = ny * cols + nx;
          const c = cellCount[k];
          if (c > 0) {
            sumCnt += c;
            sx += cellSumX[k];
            sy += cellSumY[k];
          }
        }
      }
      if (sumCnt >= minPixels && sumCnt <= maxPixels && sumCnt > bestScore) {
        bestScore = sumCnt;
        bestCount = sumCnt;
        bestCx = sx / sumCnt;
        bestCy = sy / sumCnt;
      }
    }
  }

  if (bestCount < minPixels) {
    return { x: null, y: null, radiusPx: 0, confidence: 0, pixelCount: 0, nextLuma };
  }

  const radiusPx = Math.max(4, Math.sqrt(bestCount / Math.PI));
  const confidence = Math.min(0.92, 0.55 + Math.min(0.37, bestCount / 140));
  return {
    x: bestCx,
    y: bestCy,
    radiusPx,
    confidence: Number(confidence.toFixed(3)),
    pixelCount: bestCount,
    nextLuma
  };
}

/** Least-squares gravity parabola y(t) = a*t^2 + b*t + c (+y down -> a > 0). */
export function fitParabolaY(points) {
  const n = points.length;
  if (n < 3) return { a: null, b: null, c: null, r2: 0 };
  const t0 = points[0][0];
  const ts = points.map(p => p[0] - t0);
  const ys = points.map(p => p[1]);
  if (Math.max(...ts) - Math.min(...ts) < 1e-4) return { a: null, b: null, c: null, r2: 0 };

  let s0 = n, s1 = 0, s2 = 0, s3 = 0, s4 = 0, sy0 = 0, sy1 = 0, sy2 = 0;
  for (let i = 0; i < n; i++) {
    const t = ts[i], t2 = t * t, y = ys[i];
    s1 += t; s2 += t2; s3 += t2 * t; s4 += t2 * t2;
    sy0 += y; sy1 += t * y; sy2 += t2 * y;
  }

  const m = [
    [s0, s1, s2, sy0],
    [s1, s2, s3, sy1],
    [s2, s3, s4, sy2]
  ];
  for (let col = 0; col < 3; col++) {
    let pivot = col;
    for (let r = col + 1; r < 3; r++) {
      if (Math.abs(m[r][col]) > Math.abs(m[pivot][col])) pivot = r;
    }
    if (Math.abs(m[pivot][col]) < 1e-12) return { a: null, b: null, c: null, r2: 0 };
    [m[col], m[pivot]] = [m[pivot], m[col]];
    const pv = m[col][col];
    for (let j = col; j < 4; j++) m[col][j] /= pv;
    for (let r = 0; r < 3; r++) {
      if (r === col) continue;
      const f = m[r][col];
      for (let j = col; j < 4; j++) m[r][j] -= f * m[col][j];
    }
  }

  const c = m[0][3], b = m[1][3], a = m[2][3];
  const meanY = sy0 / s0;
  let ssTot = 0, ssRes = 0;
  for (let i = 0; i < n; i++) {
    const pred = a * ts[i] * ts[i] + b * ts[i] + c;
    ssTot += (ys[i] - meanY) ** 2;
    ssRes += (ys[i] - pred) ** 2;
  }
  const r2 = ssTot > 1e-9 ? Math.max(0, Math.min(1, 1 - ssRes / ssTot)) : 0;
  return { a, b, c, r2 };
}

/** Constant-velocity + gravity outlier rejector for smooth live ball tracking. */
export class LiveBallTracker {
  constructor({ maxJumpPx = 220, gravityPxS2 = 900 } = {}) {
    this.maxJumpPx = maxJumpPx;
    this.gravityPxS2 = gravityPxS2;
    this.state = null;
  }

  reset() {
    this.state = null;
  }

  update(rawXy, timestampMs) {
    if (!rawXy || rawXy.x == null || rawXy.y == null) {
      if (this.state) {
        this.state.missed += 1;
        if (this.state.missed > 15) this.state = null;
      }
      return null;
    }
    const { x: rx, y: ry } = rawXy;
    if (!this.state) {
      this.state = { x: rx, y: ry, vx: 0, vy: 0, lastMs: timestampMs, missed: 0 };
      return { x: rx, y: ry };
    }
    const dt = Math.max(1e-3, (timestampMs - this.state.lastMs) / 1000);
    const predX = this.state.x + this.state.vx * dt;
    const predY = this.state.y + this.state.vy * dt + 0.5 * this.gravityPxS2 * dt * dt;
    const allowed = this.maxJumpPx * Math.max(1, dt * 30);
    if (Math.hypot(rx - predX, ry - predY) > allowed && this.state.missed < 4) {
      this.state.missed += 1;
      return null;
    }
    const alpha = 0.78;
    const nx = alpha * rx + (1 - alpha) * predX;
    const ny = alpha * ry + (1 - alpha) * predY;
    this.state = {
      x: nx,
      y: ny,
      vx: (nx - this.state.x) / dt,
      vy: (ny - this.state.y) / dt,
      lastMs: timestampMs,
      missed: 0
    };
    return { x: nx, y: ny };
  }
}

/**
 * Deterministic Live Shot Attempt FSM (mirrors shot-tracker/shot_fsm.py).
 * Operates in canonical calibration canvas coordinates (e.g. 640x360).
 */
export class LiveShotFSM {
  constructor({
    rimBox,
    cameraPreset = "wing_45",
    athleteId = "team_or_unassigned",
    homographyMatrix = null,
    threePtArcFt = 19.75,
    minUpwardVyPxS = 140,
    minPutbackUpwardVyPxS = 75,
    minApexAboveRimPx = 14,
    minArcPoints = 5,
    minArcR2 = 0.70,
    netOcclusionGraceFrames = 12,
    rimInteractionMaxFrames = 24,
    maxFlightMs = 2800,
    putbackWindowMs = 2600
  }) {
    this.rim = rimBox;
    this.cameraPreset = cameraPreset;
    this.athleteId = athleteId || "team_or_unassigned";
    this.homographyMatrix = homographyMatrix;
    this.threePtArcFt = threePtArcFt;
    this.cfg = {
      minUpwardVyPxS,
      minPutbackUpwardVyPxS,
      minApexAboveRimPx,
      minArcPoints,
      minArcR2,
      netOcclusionGraceFrames,
      rimInteractionMaxFrames,
      maxFlightMs,
      putbackWindowMs,
      clipPreMs: 3500,
      clipPostMs: 4000
    };
    this.active = null;
    this.prevVis = null;
    this.lastMissMs = null;
    this.cooldownUntilMs = -1;
    this.events = [];
    this.trail = [];
  }

  setRimBox(rimBox) {
    this.rim = rimBox;
  }

  setHomography(h) {
    this.homographyMatrix = h;
  }

  setAthleteId(aid) {
    this.athleteId = aid || "team_or_unassigned";
  }

  getStateLabel() {
    if (!this.active) return "WATCHING_RIM";
    return this.active.state;
  }

  _rimMetrics() {
    const { x1, y1, x2, y2 } = this.rim;
    const width = Math.max(12, x2 - x1);
    const height = Math.max(4, y2 - y1);
    return { x1, y1, x2, y2, cx: (x1 + x2) * 0.5, cy: (y1 + y2) * 0.5, width, height };
  }

  _inRimEntryX(x) {
    const r = this._rimMetrics();
    const pad = r.width * 0.28;
    return x >= r.x1 - pad && x <= r.x2 + pad;
  }

  _inNetCylinderX(x) {
    const r = this._rimMetrics();
    return Math.abs(x - r.cx) <= r.width * 0.65;
  }

  _inRimZone(x, y) {
    const r = this._rimMetrics();
    const xPad = r.width * 0.85;
    const yPad = r.height * 1.6 + r.width * 0.45;
    return x >= r.x1 - xPad && x <= r.x2 + xPad && y >= r.y1 - yPad && y <= r.y2 + r.width * 1.4;
  }

  _belowNetExit(y) {
    const r = this._rimMetrics();
    return y >= r.y2 + r.width * 1.3;
  }

  _isApproachingRim(att) {
    if (att.points.length < 3) return false;
    const r = this._rimMetrics();
    const distStart = Math.abs(att.points[0][1] - r.cx);
    const distEnd = Math.abs(att.points[att.points.length - 1][1] - r.cx);
    return distEnd <= distStart - r.width * 0.22 || distEnd <= r.width * 2.2;
  }

  _computeEntryAngle(att) {
    if (att.rimEntryVel) {
      const [vx, vy] = att.rimEntryVel;
      if (vy > 1) return Number(((Math.atan2(vy, Math.max(Math.abs(vx), 1e-3)) * 180) / Math.PI).toFixed(1));
    }
    if (att.points.length >= 2) {
      const p1 = att.points[att.points.length - 2];
      const p2 = att.points[att.points.length - 1];
      const dt = Math.max(1e-3, p2[0] - p1[0]);
      const vx = (p2[1] - p1[1]) / dt;
      const vy = (p2[2] - p1[2]) / dt;
      if (vy > 1) return Number(((Math.atan2(vy, Math.max(Math.abs(vx), 1e-3)) * 180) / Math.PI).toFixed(1));
    }
    return null;
  }

  _verifyArc(att) {
    const r = this._rimMetrics();
    const pts = att.points.map(p => [p[0], p[2]]);
    if (att.isPutback && pts.length >= 3) {
      const fit = fitParabolaY(pts);
      return { valid: att.apexY <= r.y1 - 4 && this._isApproachingRim(att), r2: fit.r2, angle: this._computeEntryAngle(att) };
    }
    if (pts.length < this.cfg.minArcPoints) return { valid: false, r2: 0, angle: null };
    const fit = fitParabolaY(pts);
    if (fit.a == null || fit.a <= 15) return { valid: false, r2: fit.r2, angle: null };
    if (fit.r2 < this.cfg.minArcR2) return { valid: false, r2: fit.r2, angle: null };
    if (att.apexY > r.y1 - this.cfg.minApexAboveRimPx) return { valid: false, r2: fit.r2, angle: null };
    if (!this._isApproachingRim(att)) return { valid: false, r2: fit.r2, angle: null };
    return { valid: true, r2: fit.r2, angle: this._computeEntryAngle(att) };
  }

  _finalize(att, outcome, confidence, endMs, { r2 = null, angle = null, reviewReason = null } = {}) {
    const r = this._rimMetrics();
    const vState = outcome === "made" ? "VERDICT_MAKE" : outcome === "missed" ? "VERDICT_MISS" : "VERDICT_NEEDS_REVIEW";
    if (att.state !== vState) { att.state = vState; att.stateTrace.push(vState); }

    if (this.cameraPreset === "handheld_pan" && (outcome === "made" || outcome === "missed") && confidence < 0.78) {
      outcome = "needs_review";
      reviewReason = reviewReason || "camera_pan_blur";
      att.stateTrace.push("VERDICT_NEEDS_REVIEW");
    }

    let courtX = null, courtY = null, distanceFt = null, zone = att.isPutback ? "paint" : "unknown", shotType = "2PT";
    if (this.homographyMatrix) {
      const mapped = projectCourtPoint(this.homographyMatrix, att.releasePx.x, att.releasePx.y);
      if (mapped) {
        courtX = mapped.x;
        courtY = mapped.y;
        const z = classifyCourtZone(courtX, courtY, { threePtArcFt: this.threePtArcFt, corner3XFt: this.threePtArcFt });
        zone = z.zone;
        shotType = z.shotType;
        distanceFt = z.distanceFt;
      }
    }

    const clipStartMs = Math.max(0, Math.round(att.startMs - this.cfg.clipPreMs));
    let clipEndMs = Math.max(clipStartMs + 6000, Math.round(endMs + this.cfg.clipPostMs));
    if (clipEndMs - clipStartMs > 10000) clipEndMs = clipStartMs + 10000;

    const conf = Number(Math.max(0, Math.min(1, confidence)).toFixed(3));
    const arcPeakPx = att.apexY < 1e8 ? Number(Math.max(0, r.y1 - att.apexY).toFixed(2)) : null;

    const ev = {
      event_uid: `live-${Date.now().toString(36)}-${Math.random().toString(36).slice(2, 7)}`,
      athlete_id: this.athleteId,
      timestamp_ms: Math.round(att.startMs),
      court_x: courtX,
      court_y: courtY,
      distance_ft: distanceFt,
      zone,
      shot_type: shotType,
      outcome,
      confidence: conf,
      arc_peak_px: arcPeakPx,
      entry_angle_deg: angle,
      clip_start_ms: clipStartMs,
      clip_end_ms: clipEndMs,
      source: "ai",
      is_putback: att.isPutback,
      review_reason: reviewReason,
      verified: false,
      raw_model_output: {
        fsm_state_trace: [...att.stateTrace],
        model_outcome: outcome,
        model_confidence: conf,
        model_version: LIVE_MODEL_VERSION,
        net_occluded_frames: att.netOccludedFrames,
        rim_bounces: att.rimBounces,
        release_velocity_px_s: Number(Math.abs(att.releaseVy).toFixed(1)),
        arc_fit_r2: r2 != null ? Number(r2.toFixed(3)) : null,
        attribution_method: this.athleteId !== "team_or_unassigned" ? "single_athlete" : "unassigned",
        attribution_confidence: this.athleteId !== "team_or_unassigned" ? 0.95 : 0,
        detected_jersey: null,
        is_putback: att.isPutback,
        review_reason: reviewReason
      }
    };

    this.events.push(ev);
    if (outcome === "missed") this.lastMissMs = endMs;
    else if (outcome === "made") this.lastMissMs = null;
    this.cooldownUntilMs = endMs + (outcome === "missed" ? 150 : 450);
    this.active = null;
    return ev;
  }

  update(obs) {
    if (!this.rim) return null;
    const tSec = obs.timestampMs / 1000;
    const hasBall = obs.x != null && obs.y != null;

    if (hasBall) {
      this.trail.push({ x: obs.x, y: obs.y, t: obs.timestampMs });
      if (this.trail.length > 28) this.trail.shift();
    }

    // 1. IDLE -> check release trigger
    if (!this.active) {
      if (!hasBall) return null;
      const prev = this.prevVis;
      this.prevVis = obs;
      if (!prev || prev.x == null || prev.y == null) return null;
      if (obs.timestampMs < this.cooldownUntilMs) return null;
      const dt = (obs.timestampMs - prev.timestampMs) / 1000;
      if (dt <= 0 || dt > 0.35) return null;

      const vy = (obs.y - prev.y) / dt;
      const r = this._rimMetrics();
      const distToRim = Math.hypot(obs.x - r.cx, obs.y - r.cy);
      const inPutback =
        this.lastMissMs != null &&
        obs.timestampMs - this.lastMissMs <= this.cfg.putbackWindowMs &&
        distToRim <= r.width * 3.2;

      const thresh = inPutback ? this.cfg.minPutbackUpwardVyPxS : this.cfg.minUpwardVyPxS;
      if (vy <= -thresh) {
        this.active = {
          startMs: prev.timestampMs,
          releasePx: { x: prev.x, y: prev.y },
          releaseVy: vy,
          isPutback: inPutback,
          state: "ATTEMPT_STARTED",
          stateTrace: ["ATTEMPT_STARTED"],
          points: [
            [prev.timestampMs / 1000, prev.x, prev.y],
            [tSec, obs.x, obs.y]
          ],
          apexY: Math.min(prev.y, obs.y),
          enteredRimTop: false,
          rimEntryVel: null,
          netOccludedFrames: 0,
          rimBounces: 0,
          lastVy: vy,
          rimInteractionFrames: 0,
          lastVis: [tSec, obs.x, obs.y]
        };
      }
      return null;
    }

    const att = this.active;
    const r = this._rimMetrics();

    if (obs.timestampMs - att.startMs > this.cfg.maxFlightMs) {
      if (att.enteredRimTop || att.rimInteractionFrames > 0) {
        const v = this._verifyArc(att);
        return this._finalize(att, "needs_review", 0.48, obs.timestampMs, {
          r2: v.r2, angle: v.angle, reviewReason: "net_occlusion_timeout"
        });
      }
      this.active = null;
      return null;
    }

    // Occluded frame handling
    if (!hasBall) {
      if (att.state === "RIM_INTERACTION" || att.state === "NET_OCCLUDED" || att.enteredRimTop) {
        if (att.state !== "NET_OCCLUDED") { att.state = "NET_OCCLUDED"; att.stateTrace.push("NET_OCCLUDED"); }
        att.netOccludedFrames += 1;
        if (att.netOccludedFrames > this.cfg.netOcclusionGraceFrames) {
          const v = this._verifyArc(att);
          return this._finalize(att, "needs_review", 0.52, obs.timestampMs, {
            r2: v.r2, angle: v.angle, reviewReason: "net_occlusion_timeout"
          });
        }
      }
      return null;
    }

    this.prevVis = obs;
    const [prevT, prevX, prevY] = att.lastVis || [tSec, obs.x, obs.y];
    const dt = Math.max(1e-3, tSec - prevT);
    const vx = (obs.x - prevX) / dt;
    const vy = (obs.y - prevY) / dt;

    if (att.state === "ATTEMPT_STARTED" || att.state === "IN_FLIGHT") {
      att.points.push([tSec, obs.x, obs.y]);
    }
    att.apexY = Math.min(att.apexY, obs.y);
    att.lastVis = [tSec, obs.x, obs.y];

    if (att.state === "ATTEMPT_STARTED" && att.points.length >= 3) {
      att.state = "IN_FLIGHT";
      att.stateTrace.push("IN_FLIGHT");
    }

    if (att.state === "IN_FLIGHT" && vy > 110 && obs.y > r.y2 + r.width * 2.0) {
      if (att.apexY > r.y1 - this.cfg.minApexAboveRimPx && !att.isPutback) {
        this.active = null;
        return null;
      }
    }

    const crossedRimDown =
      prevY <= r.y1 + r.height * 0.6 &&
      obs.y >= r.y1 - r.height * 0.2 &&
      vy > 0 &&
      this._inRimEntryX(obs.x);

    if (crossedRimDown && !att.enteredRimTop) {
      const v = this._verifyArc(att);
      if (!v.valid) {
        this.active = null;
        return null;
      }
      att.enteredRimTop = true;
      att.rimEntryVel = [vx, vy];
      att.state = "RIM_INTERACTION";
      att.stateTrace.push("RIM_INTERACTION");
    }

    if (
      att.state === "IN_FLIGHT" &&
      this._inRimZone(obs.x, obs.y) &&
      ((att.lastVy > 35 && vy < -35) ||
        (obs.y >= r.y1 && att.apexY <= r.y1 - (att.isPutback ? 4 : this.cfg.minApexAboveRimPx)))
    ) {
      const v = this._verifyArc(att);
      if (v.valid) {
        att.rimEntryVel = att.rimEntryVel || [vx, Math.max(vy, att.lastVy)];
        att.state = "RIM_INTERACTION";
        att.stateTrace.push("RIM_INTERACTION");
      }
    }

    if (att.state === "RIM_INTERACTION" || att.state === "NET_OCCLUDED") {
      att.rimInteractionFrames += 1;
      const nearRimPlane = obs.y >= r.y1 - r.width * 1.1 && obs.y <= r.y2 + r.width * 0.6;
      if (nearRimPlane && att.lastVy > 35 && vy < -35) {
        att.rimBounces += 1;
      }

      if (this._belowNetExit(obs.y) && vy > 25 && this._inNetCylinderX(obs.x)) {
        const v = this._verifyArc(att);
        if (att.rimBounces === 0) {
          const conf = att.netOccludedFrames === 0 ? 0.93 : Math.max(0.84, 0.91 - 0.008 * att.netOccludedFrames);
          return this._finalize(att, "made", conf, obs.timestampMs, { r2: v.r2, angle: v.angle });
        }
        if (att.rimBounces === 1) {
          return this._finalize(att, "made", att.enteredRimTop ? 0.81 : 0.74, obs.timestampMs, { r2: v.r2, angle: v.angle });
        }
        if (Math.abs(obs.x - r.cx) > r.width * 0.42) {
          return this._finalize(att, "needs_review", 0.60, obs.timestampMs, {
            r2: v.r2, angle: v.angle, reviewReason: "rattle_ambiguity"
          });
        }
        return this._finalize(att, "made", 0.75, obs.timestampMs, { r2: v.r2, angle: v.angle });
      }

      const horizDist = Math.abs(obs.x - r.cx);
      const bouncedAway = horizDist > r.width * 1.15 && (obs.y >= r.y2 || vy < -55 || att.rimBounces >= 1);
      const droppedOutside = this._belowNetExit(obs.y) && !this._inNetCylinderX(obs.x);
      if (bouncedAway || droppedOutside) {
        const v = this._verifyArc(att);
        if (att.rimBounces >= 2 && horizDist <= r.width * 1.35) {
          return this._finalize(att, "needs_review", 0.55, obs.timestampMs, {
            r2: v.r2, angle: v.angle, reviewReason: "multi_bounce"
          });
        }
        return this._finalize(att, "missed", horizDist > r.width * 1.4 ? 0.89 : 0.82, obs.timestampMs, {
          r2: v.r2, angle: v.angle
        });
      }

      if (att.rimInteractionFrames >= this.cfg.rimInteractionMaxFrames) {
        const v = this._verifyArc(att);
        return this._finalize(att, "needs_review", 0.50, obs.timestampMs, {
          r2: v.r2, angle: v.angle, reviewReason: att.rimBounces >= 1 ? "rattle_ambiguity" : "front_rim_occlusion"
        });
      }
    }

    att.lastVy = vy;
    return null;
  }
}

/** Optional Web Audio court-side feedback chime (no external audio files required). */
export function playShotChime(audioCtxRef, outcome) {
  try {
    const AudioCtx = globalThis.AudioContext || globalThis.webkitAudioContext;
    if (!AudioCtx) return;
    if (!audioCtxRef.current) audioCtxRef.current = new AudioCtx();
    const ctx = audioCtxRef.current;
    if (ctx.state === "suspended") ctx.resume().catch(() => {});
    const now = ctx.currentTime;
    const osc = ctx.createOscillator();
    const gain = ctx.createGain();
    osc.connect(gain);
    gain.connect(ctx.destination);
    if (outcome === "made") {
      osc.type = "sine";
      osc.frequency.setValueAtTime(660, now);
      osc.frequency.setValueAtTime(880, now + 0.1);
      gain.gain.setValueAtTime(0.14, now);
      gain.gain.exponentialRampToValueAtTime(0.001, now + 0.28);
      osc.start(now);
      osc.stop(now + 0.3);
    } else if (outcome === "missed") {
      osc.type = "triangle";
      osc.frequency.setValueAtTime(240, now);
      osc.frequency.setValueAtTime(185, now + 0.08);
      gain.gain.setValueAtTime(0.1, now);
      gain.gain.exponentialRampToValueAtTime(0.001, now + 0.22);
      osc.start(now);
      osc.stop(now + 0.24);
    } else {
      osc.type = "sine";
      osc.frequency.setValueAtTime(520, now);
      osc.frequency.setValueAtTime(520, now + 0.14);
      gain.gain.setValueAtTime(0.1, now);
      gain.gain.exponentialRampToValueAtTime(0.001, now + 0.26);
      osc.start(now);
      osc.stop(now + 0.28);
    }
  } catch {
    // Ignore autoplay restrictions
  }
}
