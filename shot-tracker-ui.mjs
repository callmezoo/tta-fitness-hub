/**
 * TTA Fitness Hub — Automated Basketball Shot Log Browser Module
 *
 * Provides:
 *  - Pure telemetry validator, CSV parser, 4-point homography solver, and verified-totals calculator
 *  - Interactive Video Clip Scrubber & 4-Point Court/Rim Canvas Calibrator
 *  - Half-Court SVG Shot Chart with confidence & review-reason badges
 *  - 1-Tap Coach/Athlete Review Drawer (filter needs_review, scrub clip, toggle made/missed/delete, batch-approve)
 *  - Direct Supabase persistence to `shot_sessions`, `shot_events`, `shot_event_audits`, and `verified_totals`
 *  - Youth athlete privacy guardrails (local-only clip playback; raw video never uploaded)
 */

import {
  LIVE_MODEL_VERSION,
  LiveBallTracker,
  LiveShotFSM,
  detectBasketballInRgba,
  playShotChime
} from "./shot-live-engine.mjs";

export const CAMERA_PRESETS = {
  baseline_rim: {
    label: "Baseline Rim (Under/Behind Basket)",
    hint: "Best for swish vs. front-rim depth; mount 7–9 ft high behind baseline.",
    minFps: 60
  },
  wing_45: {
    label: "Wing 45° (Recommended Tripod)",
    hint: "Best all-around balance of arc trajectory, net cylinder visibility, and 3PT/paint zone clarity.",
    minFps: 60
  },
  top_key: {
    label: "Top of Key / High Balcony",
    hint: "Best for multi-shooter 5-spot court mapping; watch for backboard occlusion on rim drops.",
    minFps: 60
  },
  handheld_pan: {
    label: "Handheld / Panning Phone",
    hint: "Borderline rim interactions auto-route to Needs Review to prevent pan-blur miscounts.",
    minFps: 60
  }
};

export const SHOT_ZONE_LABELS = {
  paint: "Paint / Rim",
  midrange: "Mid-Range",
  corner_3: "Corner 3",
  wing_3: "Wing 3",
  top_3: "Top of Key 3",
  free_throw: "Free Throw",
  unknown: "Unmapped Zone"
};

export const CANONICAL_PAINT_ANCHORS_FT = [
  { x: -8, y: 0, label: "Left baseline paint block" },
  { x: 8, y: 0, label: "Right baseline paint block" },
  { x: 8, y: 19, label: "Right free-throw elbow" },
  { x: -8, y: 19, label: "Left free-throw elbow" }
];

const VALID_PRESETS = new Set(Object.keys(CAMERA_PRESETS));
const VALID_ZONES = new Set(Object.keys(SHOT_ZONE_LABELS));
const VALID_TYPES = new Set(["2PT", "3PT", "FT"]);
const VALID_OUTCOMES = new Set(["made", "missed", "needs_review"]);
const VALID_PRIVACY = new Set(["local_only", "blurred_clip", "standard"]);
const VALID_RETENTION = new Set(["none", "local_only", "cloud_link"]);

function esc(v) {
  return String(v ?? "").replace(/[&<>"']/g, c => ({
    "&": "&amp;", "<": "&lt;", ">": "&gt;", '"': "&quot;", "'": "&#39;"
  })[c]);
}

export function fmtMs(ms) {
  const totalSec = Math.max(0, Number(ms || 0) / 1000);
  const mins = Math.floor(totalSec / 60);
  const secs = (totalSec % 60).toFixed(1).padStart(4, "0");
  return `${mins}:${secs}`;
}

export function fmtPct(makes, attempts) {
  if (!attempts || attempts <= 0) return "\u2014";
  return ((makes / attempts) * 100).toFixed(1) + "%";
}

/** Pure-JS 8-DOF 4-point DLT homography solver (image px -> canonical half-court ft). */
export function computeHomography4Pt(imagePoints, courtPoints = CANONICAL_PAINT_ANCHORS_FT) {
  if (!Array.isArray(imagePoints) || imagePoints.length !== 4 || courtPoints.length !== 4) {
    throw new Error("Exactly 4 calibration anchor points are required.");
  }
  const m = [];
  for (let i = 0; i < 4; i++) {
    const { x, y } = imagePoints[i];
    const { x: u, y: v } = courtPoints[i];
    m.push([x, y, 1, 0, 0, 0, -u * x, -u * y, u]);
    m.push([0, 0, 0, x, y, 1, -v * x, -v * y, v]);
  }
  const n = 8;
  for (let col = 0; col < n; col++) {
    let pivot = col;
    for (let r = col + 1; r < n; r++) {
      if (Math.abs(m[r][col]) > Math.abs(m[pivot][col])) pivot = r;
    }
    if (Math.abs(m[pivot][col]) < 1e-12) {
      throw new Error("Calibration points are collinear — spread the 4 paint corners out.");
    }
    [m[col], m[pivot]] = [m[pivot], m[col]];
    const pv = m[col][col];
    for (let j = col; j <= n; j++) m[col][j] /= pv;
    for (let r = 0; r < n; r++) {
      if (r === col) continue;
      const f = m[r][col];
      for (let j = col; j <= n; j++) m[r][j] -= f * m[col][j];
    }
  }
  return [...m.map(row => Number(row[n].toFixed(8))), 1];
}

export function projectCourtPoint(h, x, y) {
  if (!Array.isArray(h) || h.length !== 9) return null;
  const denom = h[6] * x + h[7] * y + h[8];
  if (Math.abs(denom) < 1e-9) return null;
  const cx = Math.max(-25, Math.min(25, (h[0] * x + h[1] * y + h[2]) / denom));
  const cy = Math.max(0, Math.min(47, (h[3] * x + h[4] * y + h[5]) / denom));
  return { x: Number(cx.toFixed(2)), y: Number(cy.toFixed(2)) };
}

export function classifyCourtZone(cx, cy, { threePtArcFt = 19.75, corner3XFt = 19.75 } = {}) {
  if (cx == null || cy == null) return { zone: "unknown", shotType: "2PT", distanceFt: null };
  const dx = cx;
  const dy = cy - 5.25;
  const dist = Number(Math.hypot(dx, dy).toFixed(2));
  const inCornerY = cy <= 14.0;
  const isThree = (inCornerY && Math.abs(cx) >= corner3XFt) || (!inCornerY && dist >= threePtArcFt);
  if (isThree) {
    if (inCornerY) return { zone: "corner_3", shotType: "3PT", distanceFt: dist };
    const ang = Math.abs((Math.atan2(dx, Math.max(dy, 0.1)) * 180) / Math.PI);
    return { zone: ang <= 24 ? "top_3" : "wing_3", shotType: "3PT", distanceFt: dist };
  }
  if (Math.abs(cx) <= 8 && cy >= 0 && cy <= 19) return { zone: "paint", shotType: "2PT", distanceFt: dist };
  return { zone: "midrange", shotType: "2PT", distanceFt: dist };
}

/** Validate a ShotTelemetryPayloadV1 object (mirrors shot-tracker/schema.py). */
export function validateTelemetryPayload(payload, { isYouth = false } = {}) {
  const errors = [];
  if (!payload || typeof payload !== "object") return ["Telemetry file must be a JSON object."];
  if (payload.schema_version !== "1.0") errors.push("schema_version must be '1.0'.");
  const s = payload.session;
  if (!s || typeof s !== "object") {
    errors.push("Missing session metadata.");
  } else {
    if (!String(s.title || "").trim()) errors.push("session.title is required.");
    if (!VALID_PRESETS.has(s.camera_preset)) errors.push("Invalid session.camera_preset.");
    if (!VALID_PRIVACY.has(s.privacy_mode)) errors.push("Invalid session.privacy_mode.");
    if (!VALID_RETENTION.has(s.video_retention)) errors.push("Invalid session.video_retention.");
    if (isYouth && s.video_retention === "cloud_link" && s.privacy_mode === "standard") {
      errors.push("Youth athlete sessions require local_only or blurred_clip privacy mode.");
    }
  }
  if (!Array.isArray(payload.events)) {
    errors.push("events must be an array.");
    return errors;
  }
  for (let i = 0; i < payload.events.length; i++) {
    const ev = payload.events[i];
    if (!ev || typeof ev !== "object") { errors.push(`events[${i}] must be an object.`); continue; }
    if (!VALID_ZONES.has(ev.zone)) errors.push(`events[${i}].zone invalid.`);
    if (!VALID_TYPES.has(ev.shot_type)) errors.push(`events[${i}].shot_type invalid.`);
    if (!VALID_OUTCOMES.has(ev.outcome)) errors.push(`events[${i}].outcome invalid.`);
    const conf = Number(ev.confidence);
    if (!Number.isFinite(conf) || conf < 0 || conf > 1) errors.push(`events[${i}].confidence must be 0..1.`);
    if (!Number.isInteger(ev.timestamp_ms) || ev.timestamp_ms < 0) errors.push(`events[${i}].timestamp_ms invalid.`);
    if (!Number.isInteger(ev.clip_start_ms) || !Number.isInteger(ev.clip_end_ms) || ev.clip_end_ms < ev.clip_start_ms) {
      errors.push(`events[${i}] clip timestamps invalid.`);
    }
    if (!ev.raw_model_output || typeof ev.raw_model_output !== "object") {
      errors.push(`events[${i}].raw_model_output is required for auditability.`);
    }
  }
  return errors;
}

/** Parse CSV exported by shot-tracker/exporter.py into a ShotTelemetryPayloadV1 object. */
export function parseCsvTelemetry(csvText, sessionMeta = {}) {
  const lines = String(csvText || "").trim().split(/\r?\n/).filter(Boolean);
  if (lines.length < 2) throw new Error("CSV file has no shot event rows.");
  const headers = lines[0].split(",").map(h => h.trim());
  const numOrNull = v => (v === "" || v == null ? null : Number(v));
  const events = lines.slice(1).map((line, idx) => {
    const cols = line.split(",");
    const row = Object.fromEntries(headers.map((h, i) => [h, (cols[i] ?? "").trim()]));
    const ts = Math.max(0, Number.parseInt(row.timestamp_ms, 10) || 0);
    const cStart = Math.max(0, Number.parseInt(row.clip_start_ms, 10) || Math.max(0, ts - 3500));
    const cEnd = Math.max(cStart, Number.parseInt(row.clip_end_ms, 10) || ts + 4000);
    const outcome = VALID_OUTCOMES.has(row.outcome) ? row.outcome : "needs_review";
    const conf = Math.max(0, Math.min(1, Number(row.confidence) || 0.5));
    return {
      event_uid: row.event_uid || `csv-${idx + 1}`,
      athlete_id: row.athlete_id || "team_or_unassigned",
      timestamp_ms: ts,
      court_x: numOrNull(row.court_x),
      court_y: numOrNull(row.court_y),
      distance_ft: numOrNull(row.distance_ft),
      zone: VALID_ZONES.has(row.zone) ? row.zone : "unknown",
      shot_type: VALID_TYPES.has(row.shot_type) ? row.shot_type : "2PT",
      outcome,
      confidence: conf,
      arc_peak_px: numOrNull(row.arc_peak_px),
      entry_angle_deg: numOrNull(row.entry_angle_deg),
      clip_start_ms: cStart,
      clip_end_ms: cEnd,
      source: row.source === "manual_override" ? "manual_override" : "ai",
      is_putback: row.is_putback === "True" || row.is_putback === "true",
      review_reason: row.review_reason || null,
      raw_model_output: {
        fsm_state_trace: ["CSV_IMPORT"],
        model_outcome: VALID_OUTCOMES.has(row.model_outcome) ? row.model_outcome : outcome,
        model_confidence: Number(row.model_confidence) || conf,
        model_version: "tta-shot-fsm-v1",
        net_occluded_frames: Number.parseInt(row.net_occluded_frames, 10) || 0,
        rim_bounces: Number.parseInt(row.rim_bounces, 10) || 0,
        release_velocity_px_s: null,
        arc_fit_r2: null,
        attribution_method: "unassigned",
        attribution_confidence: 0,
        detected_jersey: null,
        is_putback: row.is_putback === "True" || row.is_putback === "true",
        review_reason: row.review_reason || null
      }
    };
  });

  return {
    schema_version: "1.0",
    model_version: "tta-shot-fsm-v1",
    session: {
      title: sessionMeta.title || "Imported CSV Shooting Session",
      recorded_at: new Date().toISOString(),
      camera_preset: VALID_PRESETS.has(sessionMeta.camera_preset) ? sessionMeta.camera_preset : "wing_45",
      fps: 30,
      duration_ms: events.reduce((m, e) => Math.max(m, e.clip_end_ms), 0),
      privacy_mode: sessionMeta.privacy_mode || "local_only",
      video_retention: sessionMeta.video_retention || "none",
      source_video_ref: sessionMeta.source_video_ref || null,
      calibration: sessionMeta.calibration || {}
    },
    events
  };
}

/**
 * Compute verified vs pending AI totals (mirrors `public.verified_totals` SQL view).
 * Only verified made/missed shots count in primary totals unless `includePendingAi` is toggled.
 */
export function computeSessionTotals(events, { includePendingAi = false } = {}) {
  const active = (events || []).filter(e => !e.deleted_at);
  let verifiedMakes = 0, verifiedAttempts = 0;
  let pendingMakes = 0, pendingAttempts = 0;
  let needsReviewCount = 0, putbackAttempts = 0;
  const splits = {
    "2PT": { makes: 0, attempts: 0 },
    "3PT": { makes: 0, attempts: 0 },
    "FT": { makes: 0, attempts: 0 }
  };
  let angleSum = 0, angleCount = 0, confSum = 0;

  for (const ev of active) {
    confSum += Number(ev.confidence) || 0;
    if (ev.entry_angle_deg != null && Number.isFinite(Number(ev.entry_angle_deg))) {
      angleSum += Number(ev.entry_angle_deg);
      angleCount++;
    }
    if (ev.outcome === "needs_review") {
      needsReviewCount++;
      continue;
    }
    const isMake = ev.outcome === "made";
    const isVerified = !!ev.verified;
    if (isVerified) {
      verifiedAttempts++;
      if (isMake) verifiedMakes++;
    } else {
      pendingAttempts++;
      if (isMake) pendingMakes++;
    }
    if (isVerified || includePendingAi) {
      const st = VALID_TYPES.has(ev.shot_type) ? ev.shot_type : "2PT";
      splits[st].attempts++;
      if (isMake) splits[st].makes++;
      if (ev.is_putback) putbackAttempts++;
    }
  }

  const displayMakes = includePendingAi ? verifiedMakes + pendingMakes : verifiedMakes;
  const displayAttempts = includePendingAi ? verifiedAttempts + pendingAttempts : verifiedAttempts;
  return {
    totalEvents: active.length,
    verifiedMakes,
    verifiedAttempts,
    verifiedFgPct: fmtPct(verifiedMakes, verifiedAttempts),
    pendingMakes,
    pendingAttempts,
    needsReviewCount,
    displayMakes,
    displayAttempts,
    displayFgPct: fmtPct(displayMakes, displayAttempts),
    putbackAttempts,
    splits,
    avgEntryAngleDeg: angleCount ? Number((angleSum / angleCount).toFixed(1)) : null,
    avgConfidence: active.length ? Number((confSum / active.length).toFixed(3)) : null
  };
}

/** Generate a realistic 6-shot sample telemetry payload covering all CV states for instant testing. */
export function buildSampleDemoTelemetry(athleteId = "team_or_unassigned", cameraPreset = "wing_45") {
  const aid = athleteId || "team_or_unassigned";
  return {
    schema_version: "1.0",
    model_version: "tta-shot-fsm-v1",
    session: {
      title: "Sample Automated 5-Spot & Putback Clip",
      recorded_at: new Date().toISOString(),
      camera_preset: VALID_PRESETS.has(cameraPreset) ? cameraPreset : "wing_45",
      fps: 60,
      duration_ms: 48000,
      privacy_mode: "local_only",
      video_retention: "none",
      source_video_ref: null,
      calibration: {
        method: "manual_4pt",
        camera_preset: cameraPreset,
        frame_width: 1280,
        frame_height: 720,
        rim_box: { x1: 610, y1: 193, x2: 670, y2: 207 }
      }
    },
    events: [
      {
        event_uid: "demo-swish-1",
        athlete_id: aid,
        timestamp_ms: 4200,
        court_x: -21.2,
        court_y: 6.4,
        distance_ft: 21.23,
        zone: "corner_3",
        shot_type: "3PT",
        outcome: "made",
        confidence: 0.94,
        arc_peak_px: 132,
        entry_angle_deg: 46.8,
        clip_start_ms: 700,
        clip_end_ms: 8200,
        source: "ai",
        is_putback: false,
        review_reason: null,
        raw_model_output: {
          fsm_state_trace: ["ATTEMPT_STARTED", "IN_FLIGHT", "RIM_INTERACTION", "VERDICT_MAKE"],
          model_outcome: "made",
          model_confidence: 0.94,
          model_version: "tta-shot-fsm-v1",
          net_occluded_frames: 0,
          rim_bounces: 0,
          release_velocity_px_s: 512,
          arc_fit_r2: 0.986,
          attribution_method: "single_athlete",
          attribution_confidence: 0.95,
          detected_jersey: null,
          is_putback: false,
          review_reason: null
        }
      },
      {
        event_uid: "demo-netocc-2",
        athlete_id: aid,
        timestamp_ms: 11800,
        court_x: -14.8,
        court_y: 21.4,
        distance_ft: 21.92,
        zone: "wing_3",
        shot_type: "3PT",
        outcome: "made",
        confidence: 0.88,
        arc_peak_px: 124,
        entry_angle_deg: 45.1,
        clip_start_ms: 8300,
        clip_end_ms: 15800,
        source: "ai",
        is_putback: false,
        review_reason: null,
        raw_model_output: {
          fsm_state_trace: ["ATTEMPT_STARTED", "IN_FLIGHT", "RIM_INTERACTION", "NET_OCCLUDED", "VERDICT_MAKE"],
          model_outcome: "made",
          model_confidence: 0.88,
          model_version: "tta-shot-fsm-v1",
          net_occluded_frames: 5,
          rim_bounces: 0,
          release_velocity_px_s: 498,
          arc_fit_r2: 0.971,
          attribution_method: "single_athlete",
          attribution_confidence: 0.95,
          detected_jersey: null,
          is_putback: false,
          review_reason: null
        }
      },
      {
        event_uid: "demo-frontrim-3",
        athlete_id: aid,
        timestamp_ms: 19400,
        court_x: 0.5,
        court_y: 25.8,
        distance_ft: 20.56,
        zone: "top_3",
        shot_type: "3PT",
        outcome: "missed",
        confidence: 0.91,
        arc_peak_px: 108,
        entry_angle_deg: 41.3,
        clip_start_ms: 15900,
        clip_end_ms: 23400,
        source: "ai",
        is_putback: false,
        review_reason: null,
        raw_model_output: {
          fsm_state_trace: ["ATTEMPT_STARTED", "IN_FLIGHT", "RIM_INTERACTION", "VERDICT_MISS"],
          model_outcome: "missed",
          model_confidence: 0.91,
          model_version: "tta-shot-fsm-v1",
          net_occluded_frames: 0,
          rim_bounces: 1,
          release_velocity_px_s: 472,
          arc_fit_r2: 0.962,
          attribution_method: "single_athlete",
          attribution_confidence: 0.95,
          detected_jersey: null,
          is_putback: false,
          review_reason: null
        }
      },
      {
        event_uid: "demo-putback-4",
        athlete_id: aid,
        timestamp_ms: 21100,
        court_x: -2.4,
        court_y: 7.1,
        distance_ft: 3.03,
        zone: "paint",
        shot_type: "2PT",
        outcome: "made",
        confidence: 0.89,
        arc_peak_px: 48,
        entry_angle_deg: 53.4,
        clip_start_ms: 17600,
        clip_end_ms: 25100,
        source: "ai",
        is_putback: true,
        review_reason: null,
        raw_model_output: {
          fsm_state_trace: ["ATTEMPT_STARTED", "IN_FLIGHT", "RIM_INTERACTION", "VERDICT_MAKE"],
          model_outcome: "made",
          model_confidence: 0.89,
          model_version: "tta-shot-fsm-v1",
          net_occluded_frames: 1,
          rim_bounces: 0,
          release_velocity_px_s: 230,
          arc_fit_r2: 0.914,
          attribution_method: "single_athlete",
          attribution_confidence: 0.92,
          detected_jersey: null,
          is_putback: true,
          review_reason: null
        }
      },
      {
        event_uid: "demo-rattle-review-5",
        athlete_id: aid,
        timestamp_ms: 31500,
        court_x: 13.6,
        court_y: 16.5,
        distance_ft: 17.65,
        zone: "midrange",
        shot_type: "2PT",
        outcome: "needs_review",
        confidence: 0.56,
        arc_peak_px: 112,
        entry_angle_deg: 43.2,
        clip_start_ms: 28000,
        clip_end_ms: 36000,
        source: "ai",
        is_putback: false,
        review_reason: "rattle_ambiguity",
        raw_model_output: {
          fsm_state_trace: ["ATTEMPT_STARTED", "IN_FLIGHT", "RIM_INTERACTION", "VERDICT_NEEDS_REVIEW"],
          model_outcome: "needs_review",
          model_confidence: 0.56,
          model_version: "tta-shot-fsm-v1",
          net_occluded_frames: 2,
          rim_bounces: 2,
          release_velocity_px_s: 455,
          arc_fit_r2: 0.941,
          attribution_method: "single_athlete",
          attribution_confidence: 0.95,
          detected_jersey: null,
          is_putback: false,
          review_reason: "rattle_ambiguity"
        }
      },
      {
        event_uid: "demo-ft-6",
        athlete_id: aid,
        timestamp_ms: 41200,
        court_x: 0.0,
        court_y: 19.0,
        distance_ft: 13.75,
        zone: "free_throw",
        shot_type: "FT",
        outcome: "made",
        confidence: 0.95,
        arc_peak_px: 118,
        entry_angle_deg: 48.0,
        clip_start_ms: 37700,
        clip_end_ms: 45200,
        source: "ai",
        is_putback: false,
        review_reason: null,
        raw_model_output: {
          fsm_state_trace: ["ATTEMPT_STARTED", "IN_FLIGHT", "RIM_INTERACTION", "VERDICT_MAKE"],
          model_outcome: "made",
          model_confidence: 0.95,
          model_version: "tta-shot-fsm-v1",
          net_occluded_frames: 0,
          rim_bounces: 0,
          release_velocity_px_s: 410,
          arc_fit_r2: 0.991,
          attribution_method: "single_athlete",
          attribution_confidence: 0.95,
          detected_jersey: null,
          is_putback: false,
          review_reason: null
        }
      }
    ]
  };
}

/** Render an interactive dark-mode half-court SVG shot chart. */
export function renderHalfCourtSvg(events, selectedEventId = null) {
  // Court spans x: -25..25 (50ft), y: 0..34 (34ft shown) -> SVG viewBox 0..500 x 0..340 (10px per ft)
  const toSvgX = cx => Math.max(12, Math.min(488, 250 + Number(cx) * 10));
  const toSvgY = cy => Math.max(12, Math.min(328, Number(cy) * 10));
  const dots = (events || [])
    .filter(ev => !ev.deleted_at && ev.court_x != null && ev.court_y != null)
    .map(ev => {
      const sx = toSvgX(ev.court_x);
      const sy = toSvgY(ev.court_y);
      const sel = ev.id === selectedEventId;
      const stroke = sel ? "#ffffff" : "#101113";
      const sw = sel ? 2.5 : 1.5;
      if (ev.outcome === "made") {
        return `<g class="sl-chart-dot" data-ai-select="${esc(ev.id)}" style="cursor:pointer">
          <circle cx="${sx}" cy="${sy}" r="${sel ? 9 : 7}" fill="${ev.verified ? "#64ddb0" : "rgba(100,221,176,0.45)"}" stroke="${stroke}" stroke-width="${sw}"/>
          <title>MAKE (${Math.round(ev.confidence * 100)}%) \xB7 ${esc(SHOT_ZONE_LABELS[ev.zone] || ev.zone)} \xB7 ${fmtMs(ev.timestamp_ms)}</title>
        </g>`;
      }
      if (ev.outcome === "missed") {
        return `<g class="sl-chart-dot" data-ai-select="${esc(ev.id)}" style="cursor:pointer">
          <circle cx="${sx}" cy="${sy}" r="${sel ? 9 : 7}" fill="${ev.verified ? "#ff8197" : "rgba(255,129,151,0.45)"}" stroke="${stroke}" stroke-width="${sw}"/>
          <path d="M${sx - 3.5} ${sy - 3.5}L${sx + 3.5} ${sy + 3.5}M${sx + 3.5} ${sy - 3.5}L${sx - 3.5} ${sy + 3.5}" stroke="#101113" stroke-width="1.6"/>
          <title>MISS (${Math.round(ev.confidence * 100)}%) \xB7 ${esc(SHOT_ZONE_LABELS[ev.zone] || ev.zone)} \xB7 ${fmtMs(ev.timestamp_ms)}</title>
        </g>`;
      }
      return `<g class="sl-chart-dot" data-ai-select="${esc(ev.id)}" style="cursor:pointer">
        <circle cx="${sx}" cy="${sy}" r="${sel ? 10 : 8}" fill="#ffc247" stroke="${stroke}" stroke-width="${sw}"/>
        <text x="${sx}" y="${sy + 3.5}" text-anchor="middle" font-size="10" font-weight="800" fill="#101113">?</text>
        <title>NEEDS REVIEW (${esc(ev.review_reason || "ambiguous")}) \xB7 ${fmtMs(ev.timestamp_ms)}</title>
      </g>`;
    })
    .join("");

  return `<svg class="sl-court-svg" viewBox="0 0 500 340" role="img" aria-label="Half-court shot chart">
    <rect x="2" y="2" width="496" height="336" rx="10" fill="#121418" stroke="#2b2e34" stroke-width="2"/>
    <!-- Paint -->
    <rect x="170" y="2" width="160" height="190" fill="rgba(255,194,71,0.05)" stroke="#353944" stroke-width="1.8"/>
    <!-- Free throw circle -->
    <circle cx="250" cy="190" r="60" fill="none" stroke="#353944" stroke-width="1.6"/>
    <!-- 3PT corner lines + HS arc (19.75ft radius around (250, 52.5)) -->
    <path d="M 52.5 2 L 52.5 140 A 197.5 197.5 0 0 0 447.5 140 L 447.5 2" fill="none" stroke="#4a5060" stroke-width="1.8"/>
    <!-- Backboard & Rim -->
    <line x1="220" y1="40" x2="280" y2="40" stroke="#9ea4b3" stroke-width="3"/>
    <circle cx="250" cy="52.5" r="8" fill="none" stroke="#ffc247" stroke-width="2.4"/>
    ${dots}
  </svg>`;
}

const CAMERA_CHECKLIST_HTML = `
  <details class="tr-panel">
    <summary style="cursor:pointer;font-weight:700">Gym Camera Setup Checklist (Angle, FPS, Shutter &amp; Rim Framing)</summary>
    <div class="tr-stack" style="margin-top:10px;font-size:.88rem;color:var(--muted)">
      <div><strong style="color:var(--text)">1. Camera Angle:</strong> Use <strong>Wing 45°</strong> on a stationary tripod 6–8 ft high (best balance of arc height, net exit, and 3PT/paint visibility). Avoid shooting straight through the glass backboard.</div>
      <div><strong style="color:var(--text)">2. Frame Rate &amp; Shutter:</strong> Record at <strong>60 FPS</strong> (1080p) with fast shutter / sports mode (≥ 1/250s in bright gyms) to eliminate ball motion blur near the rim.</div>
      <div><strong style="color:var(--text)">3. Rim &amp; Paint Framing:</strong> Keep the entire rim, net cylinder, backboard, AND all 4 paint corners visible in frame with at least 25% headroom above the backboard for high-arc 3s.</div>
      <div><strong style="color:var(--text)">4. Calibration:</strong> Lock exposure/focus (AE/AF Lock) so gym lighting doesn't shift. If auto-rim detection misses, tap the 4 paint anchors once in the Calibrator below.</div>
      <div><strong style="color:var(--text)">5. Youth Privacy:</strong> Keep Privacy Mode on <strong>Local-Only</strong> (default) or <strong>Blurred Clip</strong> — raw youth video stays on your device while only verified telemetry syncs to Supabase.</div>
    </div>
  </details>`;

/**
 * Mount the interactive AI Video Shot Log Studio & 1-Tap Review Drawer.
 */
export async function mountAiShotLogStudio({ container, ctx, sb }) {
  const isYouthSubject = ctx.subject?.role === "youth_athlete" || ctx.user?.role === "youth_athlete";
  const canEdit = !ctx.isPreview && !!ctx.subject?.id;
  const rosterOptions = [
    { id: "team_or_unassigned", label: "Team / Unassigned" },
    ...(ctx.profiles || [])
      .filter(p => p.role !== "coach" && p.status !== "inactive")
      .map(p => ({ id: p.id, label: p.fullName }))
  ];

  const state = {
    loading: true,
    error: "",
    sessions: [],
    activeSessionId: null,
    events: [],
    audits: [],
    filter: "needs_review", // needs_review | all | pending | verified | putbacks
    includePendingAi: false,
    selectedEventId: null,
    cameraPreset: "wing_45",
    privacyMode: isYouthSubject ? "local_only" : "local_only",
    localVideoUrl: null,
    localVideoName: "",
    clipStopMs: null,
    calibrating: false,
    calStep: 0, // 0 = rim, 1..4 = 4 paint corners
    calRim: null,
    calAnchors: [],
    calMatrix: null,
    busy: false,
    // Live Camera on-device tracking state
    liveActive: false,
    livePaused: false,
    liveFacing: "environment",
    liveChime: true,
    liveRecordBuffer: true,
    liveRimWidth: 58,
    liveFps: 0,
    liveSessionTitle: "Live Camera Shooting Session",
    liveEvents: [],
    liveLastFlash: null,
    liveError: ""
  };

  // Live camera runtime handles (kept outside render state so video element isn't torn down each frame)
  const liveRuntime = {
    stream: null,
    rafId: null,
    recorder: null,
    recordedChunks: [],
    startedAtMs: 0,
    prevLuma: null,
    frameCounter: 0,
    fpsLastAt: 0,
    ballTracker: new LiveBallTracker(),
    fsm: null,
    audioRef: { current: null },
    procCanvas: typeof document !== "undefined" ? document.createElement("canvas") : null,
    procCtx: null
  };
  if (liveRuntime.procCanvas) {
    liveRuntime.procCanvas.width = 320;
    liveRuntime.procCanvas.height = 180;
    liveRuntime.procCtx = liveRuntime.procCanvas.getContext("2d", { willReadFrequently: true });
  }

  function stopLiveTracks() {
    if (liveRuntime.rafId != null) {
      cancelAnimationFrame(liveRuntime.rafId);
      liveRuntime.rafId = null;
    }
    if (liveRuntime.stream) {
      for (const tr of liveRuntime.stream.getTracks()) {
        try { tr.stop(); } catch {}
      }
      liveRuntime.stream = null;
    }
  }

  function ensureLiveRim() {
    if (state.calRim) return state.calRim;
    const hw = state.liveRimWidth / 2;
    state.calRim = { x1: 320 - hw, y1: 112, x2: 320 + hw, y2: 126 };
    return state.calRim;
  }

  function updateLiveHudDom() {
    const hudCounts = container.querySelector("[data-live-counts]");
    const hudState = container.querySelector("[data-live-fsm-state]");
    const hudFps = container.querySelector("[data-live-fps]");
    const hudLast = container.querySelector("[data-live-last-shot]");
    const syncBtn = container.querySelector('[data-ai-action="stop-sync-live"]');
    const activeEvs = state.liveEvents.filter(e => !e.deleted_at);
    const makes = activeEvs.filter(e => e.outcome === "made").length;
    const misses = activeEvs.filter(e => e.outcome === "missed").length;
    const rev = activeEvs.filter(e => e.outcome === "needs_review").length;
    const att = makes + misses;
    if (hudCounts) hudCounts.textContent = `${makes} / ${att} (${fmtPct(makes, att)}) \xB7 ${rev} review`;
    if (hudState) hudState.textContent = liveRuntime.fsm ? liveRuntime.fsm.getStateLabel().replace(/_/g, " ") : "IDLE";
    if (hudFps) hudFps.textContent = `${state.liveFps} FPS`;
    if (syncBtn) syncBtn.textContent = activeEvs.length ? `Stop & Sync (${activeEvs.length} shots)` : "Stop Live Camera";
    if (hudLast) {
      const last = activeEvs[activeEvs.length - 1];
      if (!last) {
        hudLast.innerHTML = `<span class="tr-muted" style="font-size:.82rem">Tap the rim on the live preview to lock the target box, then start shooting.</span>`;
      } else {
        const badge = last.outcome === "made" ? "sl-badge-hit" : last.outcome === "missed" ? "sl-badge" : "sl-badge-2pt";
        const lbl = last.outcome === "made" ? "MAKE" : last.outcome === "missed" ? "MISS" : "NEEDS REVIEW";
        hudLast.innerHTML = `<div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between">
          <div class="sl-badges">
            <span class="sl-badge ${badge}">Last: ${lbl}</span>
            <span class="sl-badge">${Math.round((last.confidence || 0) * 100)}%</span>
            <span class="sl-badge">${esc(SHOT_ZONE_LABELS[last.zone] || last.zone)}</span>
            ${last.is_putback ? `<span class="sl-badge sl-badge-2pt">Putback</span>` : ""}
          </div>
          <div class="tr-actions">
            <button type="button" class="tr-button tr-button-small" data-live-fix="made" data-live-uid="${esc(last.event_uid)}" style="color:var(--green)">\u2713 Made</button>
            <button type="button" class="tr-button tr-button-small" data-live-fix="missed" data-live-uid="${esc(last.event_uid)}" style="color:var(--rose)">\u2715 Missed</button>
            <button type="button" class="tr-button tr-button-small tr-danger" data-live-fix="drop" data-live-uid="${esc(last.event_uid)}">Ignore</button>
          </div>
        </div>`;
      }
    }
  }

  function runLiveLoop() {
    if (!state.liveActive || !container.isConnected) {
      stopLiveTracks();
      return;
    }
    const vid = container.querySelector("[data-live-video]");
    const overlay = container.querySelector("[data-live-overlay]");
    if (vid && overlay && vid.readyState >= 2 && liveRuntime.procCtx) {
      const nowPerf = performance.now();
      liveRuntime.frameCounter += 1;
      if (nowPerf - liveRuntime.fpsLastAt >= 1000) {
        state.liveFps = Math.round((liveRuntime.frameCounter * 1000) / Math.max(1, nowPerf - liveRuntime.fpsLastAt));
        liveRuntime.frameCounter = 0;
        liveRuntime.fpsLastAt = nowPerf;
        const hudFps = container.querySelector("[data-live-fps]");
        if (hudFps) hudFps.textContent = `${state.liveFps} FPS`;
      }

      const pw = liveRuntime.procCanvas.width;
      const ph = liveRuntime.procCanvas.height;
      const ow = overlay.width;
      const oh = overlay.height;
      const sx = ow / pw;
      const sy = oh / ph;
      const elapsedMs = Math.max(0, Math.round(nowPerf - liveRuntime.startedAtMs));

      let detectedPt = null;
      if (!state.livePaused && liveRuntime.fsm) {
        liveRuntime.procCtx.drawImage(vid, 0, 0, pw, ph);
        const img = liveRuntime.procCtx.getImageData(0, 0, pw, ph);
        const det = detectBasketballInRgba(img.data, liveRuntime.prevLuma, pw, ph);
        liveRuntime.prevLuma = det.nextLuma;
        const scaledRaw = det.x != null ? { x: det.x * sx, y: det.y * sy } : null;
        detectedPt = liveRuntime.ballTracker.update(scaledRaw, elapsedMs);
        const shotEv = liveRuntime.fsm.update({
          timestampMs: elapsedMs,
          x: detectedPt ? detectedPt.x : null,
          y: detectedPt ? detectedPt.y : null,
          confidence: det.confidence
        });
        if (shotEv) {
          state.liveEvents.push(shotEv);
          state.liveLastFlash = {
            outcome: shotEv.outcome,
            label: shotEv.outcome === "made" ? `MAKE (${Math.round(shotEv.confidence * 100)}%)`
              : shotEv.outcome === "missed" ? `MISS (${Math.round(shotEv.confidence * 100)}%)`
              : "NEEDS REVIEW",
            until: nowPerf + 2200
          };
          if (state.liveChime) playShotChime(liveRuntime.audioRef, shotEv.outcome);
          updateLiveHudDom();
        }
      }

      // Draw live HUD overlay (rim box, net drop cylinder, ball trail, verdict flash)
      const oc = overlay.getContext("2d");
      oc.clearRect(0, 0, ow, oh);
      const rim = ensureLiveRim();
      const rw = rim.x2 - rim.x1;
      const rcx = (rim.x1 + rim.x2) * 0.5;

      // Net drop cylinder guide
      oc.save();
      oc.setLineDash([5, 4]);
      oc.strokeStyle = "rgba(100, 221, 176, 0.75)";
      oc.lineWidth = 1.6;
      oc.strokeRect(rcx - rw * 0.65, rim.y2, rw * 1.3, rw * 1.35);
      oc.restore();

      // Gold rim lock box
      oc.strokeStyle = "#ffc247";
      oc.lineWidth = 2.5;
      oc.strokeRect(rim.x1, rim.y1, rw, rim.y2 - rim.y1);
      oc.fillStyle = "#ffc247";
      oc.font = "bold 11px Inter, sans-serif";
      oc.fillText("RIM LOCK (tap video to move)", Math.max(8, rim.x1 - 30), Math.max(14, rim.y1 - 6));

      // Ball trail
      const trail = liveRuntime.fsm?.trail || [];
      for (let i = 0; i < trail.length; i++) {
        const pt = trail[i];
        const alpha = (i + 1) / trail.length;
        oc.fillStyle = `rgba(255, 194, 71, ${(alpha * 0.85).toFixed(2)})`;
        oc.beginPath();
        oc.arc(pt.x, pt.y, 2.5 + alpha * 4, 0, Math.PI * 2);
        oc.fill();
      }
      if (detectedPt) {
        oc.strokeStyle = "#64ddb0";
        oc.lineWidth = 2;
        oc.beginPath();
        oc.arc(detectedPt.x, detectedPt.y, 11, 0, Math.PI * 2);
        oc.stroke();
      }

      // Flash verdict banner
      if (state.liveLastFlash && nowPerf < state.liveLastFlash.until) {
        const bg = state.liveLastFlash.outcome === "made" ? "rgba(16, 185, 129, 0.9)"
          : state.liveLastFlash.outcome === "missed" ? "rgba(244, 63, 94, 0.88)"
          : "rgba(245, 158, 11, 0.92)";
        oc.fillStyle = bg;
        oc.fillRect(ow * 0.5 - 125, 16, 250, 38);
        oc.fillStyle = "#101113";
        oc.font = "800 16px Inter, sans-serif";
        oc.textAlign = "center";
        oc.fillText(state.liveLastFlash.label, ow * 0.5, 41);
        oc.textAlign = "left";
      }

      const hudState = container.querySelector("[data-live-fsm-state]");
      if (hudState && liveRuntime.fsm) {
        hudState.textContent = liveRuntime.fsm.getStateLabel().replace(/_/g, " ");
      }
    }
    liveRuntime.rafId = requestAnimationFrame(runLiveLoop);
  }

  async function startLiveCamera() {
    state.liveError = "";
    if (!navigator.mediaDevices?.getUserMedia) {
      state.liveError = "Live camera requires HTTPS (or localhost) in a modern browser.";
      render();
      return;
    }
    stopLiveTracks();
    try {
      const constraints = {
        audio: false,
        video: {
          facingMode: { ideal: state.liveFacing },
          width: { ideal: 1280 },
          height: { ideal: 720 },
          frameRate: { ideal: 60, min: 24 }
        }
      };
      const stream = await navigator.mediaDevices.getUserMedia(constraints);
      liveRuntime.stream = stream;
      liveRuntime.startedAtMs = performance.now();
      liveRuntime.prevLuma = null;
      liveRuntime.frameCounter = 0;
      liveRuntime.fpsLastAt = performance.now();
      liveRuntime.ballTracker.reset();
      liveRuntime.recordedChunks = [];
      state.liveEvents = [];
      state.liveLastFlash = null;
      state.livePaused = false;
      state.liveActive = true;

      const rim = ensureLiveRim();
      liveRuntime.fsm = new LiveShotFSM({
        rimBox: rim,
        cameraPreset: state.cameraPreset,
        athleteId: ctx.subject?.id || "team_or_unassigned",
        homographyMatrix: state.calMatrix
      });

      // Optional local-only MediaRecorder buffer so Review Drawer can scrub 6-10s snippets
      if (state.liveRecordBuffer && typeof MediaRecorder !== "undefined") {
        try {
          const mime = ["video/webm;codecs=vp8", "video/webm", "video/mp4"].find(m => MediaRecorder.isTypeSupported(m));
          const rec = mime ? new MediaRecorder(stream, { mimeType: mime }) : new MediaRecorder(stream);
          rec.ondataavailable = ev => { if (ev.data && ev.data.size > 0) liveRuntime.recordedChunks.push(ev.data); };
          rec.start(1000);
          liveRuntime.recorder = rec;
        } catch {
          liveRuntime.recorder = null;
        }
      }

      render();
      const vid = container.querySelector("[data-live-video]");
      if (vid) {
        vid.srcObject = stream;
        await vid.play().catch(() => {});
      }
      updateLiveHudDom();
      liveRuntime.rafId = requestAnimationFrame(runLiveLoop);
    } catch (err) {
      state.liveActive = false;
      state.liveError = err?.message || "Camera permission denied or camera unavailable.";
      render();
    }
  }

  async function stopAndSyncLiveCamera() {
    const durationMs = Math.max(0, Math.round(performance.now() - liveRuntime.startedAtMs));
    let recordedBlobUrl = null;
    if (liveRuntime.recorder && liveRuntime.recorder.state !== "inactive") {
      await new Promise(resolve => {
        liveRuntime.recorder.onstop = resolve;
        try { liveRuntime.recorder.stop(); } catch { resolve(); }
      });
      if (liveRuntime.recordedChunks.length) {
        const blob = new Blob(liveRuntime.recordedChunks, { type: liveRuntime.recorder.mimeType || "video/webm" });
        recordedBlobUrl = URL.createObjectURL(blob);
      }
      liveRuntime.recorder = null;
    }
    stopLiveTracks();
    state.liveActive = false;

    if (recordedBlobUrl) {
      if (state.localVideoUrl) URL.revokeObjectURL(state.localVideoUrl);
      state.localVideoUrl = recordedBlobUrl;
      state.localVideoName = `${state.liveSessionTitle || "live-session"} (local RAM buffer)`;
    }

    const validEvents = state.liveEvents.filter(e => !e.deleted_at);
    if (!validEvents.length) {
      ctx.toast("Live camera stopped (no shots recorded).");
      render();
      return;
    }

    const payload = {
      schema_version: "1.0",
      model_version: LIVE_MODEL_VERSION,
      session: {
        title: state.liveSessionTitle || "Live Camera Shooting Session",
        recorded_at: new Date().toISOString(),
        camera_preset: state.cameraPreset,
        fps: Math.max(15, state.liveFps || 30),
        duration_ms: durationMs,
        privacy_mode: isYouthSubject ? "local_only" : state.privacyMode,
        video_retention: "none",
        source_video_ref: null,
        calibration: {
          method: state.calMatrix ? "manual_4pt" : "auto",
          camera_preset: state.cameraPreset,
          frame_width: 640,
          frame_height: 360,
          rim_box: ensureLiveRim(),
          ...(state.calMatrix ? { image_points: state.calAnchors, homography_matrix: state.calMatrix } : {})
        }
      },
      events: validEvents
    };

    try {
      await ingestPayloadToSupabase(payload);
      state.liveEvents = [];
    } catch (err) {
      ctx.toast(err?.message || "Could not sync live shots to Supabase.", "error");
      render();
    }
  }

  async function loadSessions() {
    state.loading = true;
    state.error = "";
    render();
    try {
      const { data: sessRows, error: sErr } = await sb
        .from("shot_sessions")
        .select("*")
        .eq("tenant_id", ctx.user.tenantId)
        .order("recorded_at", { ascending: false })
        .limit(25);
      if (sErr) throw sErr;
      state.sessions = sessRows || [];
      if (!state.activeSessionId && state.sessions.length) {
        state.activeSessionId = state.sessions[0].id;
      }
      if (state.activeSessionId) {
        await loadSessionEvents(state.activeSessionId);
      } else {
        state.events = [];
        state.audits = [];
      }
    } catch (err) {
      state.error = err?.message || "Could not load AI shot sessions.";
    } finally {
      state.loading = false;
      render();
    }
  }

  async function loadSessionEvents(sessionId) {
    const [{ data: evRows, error: eErr }, { data: audRows }] = await Promise.all([
      sb.from("shot_events")
        .select("*")
        .eq("session_id", sessionId)
        .is("deleted_at", null)
        .order("timestamp_ms", { ascending: true }),
      sb.from("shot_event_audits")
        .select("*")
        .eq("session_id", sessionId)
        .order("created_at", { ascending: false })
        .limit(40)
    ]);
    if (eErr) throw eErr;
    state.events = evRows || [];
    state.audits = audRows || [];
    const sess = state.sessions.find(s => s.id === sessionId);
    if (sess) {
      state.cameraPreset = sess.camera_preset || "wing_45";
      state.privacyMode = sess.privacy_mode || "local_only";
      if (sess.calibration?.homography_matrix) state.calMatrix = sess.calibration.homography_matrix;
      if (sess.calibration?.rim_box) state.calRim = sess.calibration.rim_box;
      if (Array.isArray(sess.calibration?.image_points)) state.calAnchors = sess.calibration.image_points;
    }
    const firstReview = state.events.find(e => e.outcome === "needs_review");
    if (!firstReview && state.filter === "needs_review" && state.events.length) {
      state.filter = "all";
    }
  }

  async function ingestPayloadToSupabase(payload) {
    const errs = validateTelemetryPayload(payload, { isYouth: isYouthSubject });
    if (errs.length) throw new Error(errs.join(" "));

    const sMeta = payload.session;
    const enforcedPrivacy = isYouthSubject && sMeta.privacy_mode === "standard" ? "local_only" : sMeta.privacy_mode;
    const enforcedRetention = isYouthSubject && sMeta.video_retention === "cloud_link" && enforcedPrivacy === "standard"
      ? "local_only" : sMeta.video_retention;

    const { data: insertedSess, error: sErr } = await sb
      .from("shot_sessions")
      .insert({
        tenant_id: ctx.user.tenantId,
        created_by: ctx.user.id,
        athlete_id: ctx.subject?.id || null,
        title: sMeta.title,
        camera_preset: sMeta.camera_preset || state.cameraPreset,
        calibration: state.calMatrix
          ? {
              method: "manual_4pt",
              camera_preset: state.cameraPreset,
              rim_box: state.calRim,
              image_points: state.calAnchors,
              homography_matrix: state.calMatrix
            }
          : (sMeta.calibration || {}),
        privacy_mode: enforcedPrivacy,
        video_retention: enforcedRetention,
        source_video_ref: sMeta.source_video_ref || (state.localVideoName || null),
        model_version: payload.model_version || "tta-shot-fsm-v1",
        raw_telemetry: {
          schema_version: payload.schema_version,
          fps: sMeta.fps,
          duration_ms: sMeta.duration_ms,
          ingested_event_count: payload.events.length
        },
        status: payload.events.some(e => e.outcome === "needs_review") ? "in_review" : "in_review",
        recorded_at: sMeta.recorded_at || new Date().toISOString()
      })
      .select("*")
      .single();
    if (sErr) throw sErr;

    if (payload.events.length) {
      const rows = payload.events.map(ev => ({
        tenant_id: ctx.user.tenantId,
        session_id: insertedSess.id,
        athlete_id: ev.athlete_id || ctx.subject?.id || "team_or_unassigned",
        timestamp_ms: ev.timestamp_ms,
        court_x: ev.court_x,
        court_y: ev.court_y,
        distance_ft: ev.distance_ft,
        zone: ev.zone,
        shot_type: ev.shot_type,
        outcome: ev.outcome,
        confidence: ev.confidence,
        arc_peak_px: ev.arc_peak_px,
        entry_angle_deg: ev.entry_angle_deg,
        clip_start_ms: ev.clip_start_ms,
        clip_end_ms: ev.clip_end_ms,
        source: ev.source || "ai",
        is_putback: !!ev.is_putback,
        review_reason: ev.review_reason || null,
        verified: !!ev.verified,
        verified_by: ev.verified ? ctx.user.id : null,
        verified_at: ev.verified ? new Date().toISOString() : null,
        raw_model_output: ev.raw_model_output
      }));
      const { error: evErr } = await sb.from("shot_events").insert(rows);
      if (evErr) throw evErr;
    }

    state.activeSessionId = insertedSess.id;
    state.filter = payload.events.some(e => e.outcome === "needs_review") ? "needs_review" : "all";
    ctx.toast(`Imported ${payload.events.length} AI shot events into review queue.`);
    await loadSessions();
  }

  async function updateEvent(eventId, patch, toastMsg) {
    state.busy = true;
    render();
    try {
      const { error } = await sb
        .from("shot_events")
        .update(patch)
        .eq("id", eventId)
        .eq("tenant_id", ctx.user.tenantId);
      if (error) throw error;
      if (toastMsg) ctx.toast(toastMsg);
      await loadSessionEvents(state.activeSessionId);
    } catch (err) {
      ctx.toast(err?.message || "Could not update shot event.", "error");
    } finally {
      state.busy = false;
      render();
    }
  }

  async function batchApproveHighConfidence(threshold = 0.85) {
    const eligible = state.events.filter(
      e => !e.deleted_at && !e.verified && (e.outcome === "made" || e.outcome === "missed") && Number(e.confidence) >= threshold
    );
    if (!eligible.length) {
      ctx.toast("No unverified high-confidence shots left to batch-approve.");
      return;
    }
    state.busy = true;
    render();
    try {
      const ids = eligible.map(e => e.id);
      const { error } = await sb
        .from("shot_events")
        .update({ verified: true, verified_by: ctx.user.id, verified_at: new Date().toISOString() })
        .in("id", ids)
        .eq("tenant_id", ctx.user.tenantId);
      if (error) throw error;

      // Mark session verified if zero needs_review and zero unverified remain
      const remaining = state.events.filter(
        e => !ids.includes(e.id) && !e.deleted_at && (!e.verified || e.outcome === "needs_review")
      );
      if (!remaining.length && state.activeSessionId) {
        await sb.from("shot_sessions").update({ status: "verified" }).eq("id", state.activeSessionId);
      }
      ctx.toast(`Verified ${eligible.length} high-confidence AI shots.`);
      await loadSessions();
    } catch (err) {
      ctx.toast(err?.message || "Batch approval failed.", "error");
    } finally {
      state.busy = false;
      render();
    }
  }

  async function saveCalibrationToSession() {
    if (!state.activeSessionId || !state.calMatrix) return;
    try {
      const calObj = {
        method: "manual_4pt",
        camera_preset: state.cameraPreset,
        rim_box: state.calRim,
        image_points: state.calAnchors,
        court_points_ft: CANONICAL_PAINT_ANCHORS_FT.map(({ x, y }) => ({ x, y })),
        homography_matrix: state.calMatrix
      };
      const { error } = await sb
        .from("shot_sessions")
        .update({ calibration: calObj, camera_preset: state.cameraPreset })
        .eq("id", state.activeSessionId);
      if (error) throw error;
      ctx.toast("4-point court & rim calibration saved to session.");
      await loadSessions();
    } catch (err) {
      ctx.toast(err?.message || "Could not save calibration.", "error");
    }
  }

  function scrubVideoToEvent(ev) {
    state.selectedEventId = ev.id;
    const vid = container.querySelector("[data-ai-video]");
    if (vid && state.localVideoUrl) {
      vid.currentTime = Math.max(0, (ev.clip_start_ms || 0) / 1000);
      state.clipStopMs = ev.clip_end_ms || null;
      vid.play().catch(() => {});
    }
    render();
  }

  function drawCalibrationCanvas() {
    const canvas = container.querySelector("[data-ai-cal-canvas]");
    if (!canvas) return;
    const c = canvas.getContext("2d");
    const vid = container.querySelector("[data-ai-video]");
    c.clearRect(0, 0, canvas.width, canvas.height);
    if (vid && vid.readyState >= 2 && state.localVideoUrl) {
      c.drawImage(vid, 0, 0, canvas.width, canvas.height);
    } else {
      c.fillStyle = "#14171d";
      c.fillRect(0, 0, canvas.width, canvas.height);
      c.strokeStyle = "#2b2e34";
      for (let x = 40; x < canvas.width; x += 40) { c.beginPath(); c.moveTo(x, 0); c.lineTo(x, canvas.height); c.stroke(); }
      for (let y = 40; y < canvas.height; y += 40) { c.beginPath(); c.moveTo(0, y); c.lineTo(canvas.width, y); c.stroke(); }
      c.fillStyle = "#a6a9b2";
      c.font = "13px Inter, sans-serif";
      c.fillText("Load a local gym clip above to capture a live frame, or click directly to place anchors.", 16, 26);
    }
    if (state.calRim) {
      c.strokeStyle = "#ffc247";
      c.lineWidth = 2.5;
      c.strokeRect(state.calRim.x1, state.calRim.y1, state.calRim.x2 - state.calRim.x1, state.calRim.y2 - state.calRim.y1);
      c.fillStyle = "#ffc247";
      c.font = "bold 11px Inter, sans-serif";
      c.fillText("RIM", state.calRim.x1, Math.max(12, state.calRim.y1 - 4));
    }
    if (state.calAnchors.length) {
      c.strokeStyle = "#64ddb0";
      c.lineWidth = 2;
      c.beginPath();
      state.calAnchors.forEach((pt, idx) => {
        if (idx === 0) c.moveTo(pt.x, pt.y);
        else c.lineTo(pt.x, pt.y);
      });
      if (state.calAnchors.length === 4) c.closePath();
      c.stroke();
      state.calAnchors.forEach((pt, idx) => {
        c.fillStyle = "#64ddb0";
        c.beginPath();
        c.arc(pt.x, pt.y, 6, 0, Math.PI * 2);
        c.fill();
        c.fillStyle = "#101113";
        c.font = "bold 10px Inter, sans-serif";
        c.fillText(String(idx + 1), pt.x - 3, pt.y + 3.5);
      });
    }
  }

  function render() {
    const activeSess = state.sessions.find(s => s.id === state.activeSessionId) || null;
    const totals = computeSessionTotals(state.events, { includePendingAi: state.includePendingAi });
    const filteredEvents = state.events.filter(ev => {
      if (ev.deleted_at) return false;
      if (state.filter === "needs_review") return ev.outcome === "needs_review";
      if (state.filter === "pending") return !ev.verified && ev.outcome !== "needs_review";
      if (state.filter === "verified") return !!ev.verified;
      if (state.filter === "putbacks") return !!ev.is_putback;
      return true;
    });
    const highConfPending = state.events.filter(
      e => !e.deleted_at && !e.verified && (e.outcome === "made" || e.outcome === "missed") && Number(e.confidence) >= 0.85
    ).length;

    const calPrompts = [
      "Step 1/5: Click the center of the rim",
      "Step 2/5: Click Left Baseline Paint Block (-8, 0)",
      "Step 3/5: Click Right Baseline Paint Block (+8, 0)",
      "Step 4/5: Click Right Free-Throw Elbow (+8, 19)",
      "Step 5/5: Click Left Free-Throw Elbow (-8, 19)",
      "Calibration complete! Homography ready."
    ];

    const cliHint = state.calRim && state.calAnchors.length === 4
      ? `python3 -m shot_tracker.pipeline --video clip.mp4 --preset ${state.cameraPreset} --rim ${Math.round(state.calRim.x1)},${Math.round(state.calRim.y1)},${Math.round(state.calRim.x2)},${Math.round(state.calRim.y2)} --anchors "${state.calAnchors.map(p => `${Math.round(p.x)},${Math.round(p.y)}`).join(";")}" --privacy ${state.privacyMode} --out telemetry.json`
      : `python3 -m shot_tracker.pipeline --video clip.mp4 --preset ${state.cameraPreset} --privacy ${state.privacyMode} --out telemetry.json`;

    container.innerHTML = `
      <div class="tr-stack">
        ${isYouthSubject ? `<div class="tr-callout" style="border-left:3px solid var(--green)"><strong>Youth Privacy Guardrail Active:</strong> Video clips stay strictly local in your browser (never uploaded to the cloud). Only verified shooting telemetry syncs to Supabase.</div>` : ""}

        <section class="tr-panel tr-stack">
          <div class="tr-panel-heading">
            <div>
              <p class="tr-kicker">Automated CV Pipeline + Review Queue</p>
              <h2>AI Clip Import &amp; Calibration</h2>
            </div>
            <div class="tr-actions">
              ${canEdit ? `<button type="button" class="tr-button ${state.liveActive ? "tr-danger" : "tr-primary"} tr-button-small" data-ai-action="${state.liveActive ? "stop-sync-live" : "start-live"}">${state.liveActive ? "Stop Live Camera" : "\u25CF Live Camera"}</button>` : ""}
              ${canEdit ? `<button type="button" class="tr-button tr-button-small" data-ai-action="load-demo">Load Sample AI Session</button>` : ""}
              <button type="button" class="tr-button tr-button-small" data-ai-action="toggle-cal">${state.calibrating ? "Hide 4-Pt Calibrator" : "4-Pt Court Calibrator"}</button>
            </div>
          </div>

          ${state.liveError ? `<p class="tr-callout rose">${esc(state.liveError)}</p>` : ""}

          ${state.liveActive ? `
            <div class="tr-panel tr-stack" style="background:#0f1116;border-color:rgba(255,194,71,0.45)">
              <div class="tr-panel-heading">
                <div>
                  <span class="sl-badge sl-badge-hit">\u25CF LIVE ON-DEVICE</span>
                  <span class="sl-badge" data-live-fsm-state>WATCHING RIM</span>
                  <span class="sl-badge" data-live-fps>${state.liveFps} FPS</span>
                </div>
                <strong data-live-counts style="color:var(--amber)">0 / 0 (\u2014) \xB7 0 review</strong>
              </div>
              <div style="position:relative;width:100%;max-width:720px;margin:0 auto;border-radius:10px;overflow:hidden;background:#000">
                <video data-live-video autoplay playsinline muted style="display:block;width:100%;height:auto"></video>
                <canvas data-live-overlay width="640" height="360" style="position:absolute;inset:0;width:100%;height:100%;cursor:crosshair;touch-action:none"></canvas>
              </div>
              <div data-live-last-shot></div>
              <div class="tr-form-grid">
                <label class="tr-field">
                  <span>Session title</span>
                  <input type="text" maxlength="120" value="${esc(state.liveSessionTitle)}" data-live-field="liveSessionTitle">
                </label>
                <label class="tr-field">
                  <span>Rim lock width (${state.liveRimWidth} px)</span>
                  <input type="range" min="28" max="110" step="2" value="${state.liveRimWidth}" data-live-field="liveRimWidth">
                </label>
              </div>
              <div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between">
                <div class="tr-actions">
                  <button type="button" class="tr-button tr-button-small" data-ai-action="flip-camera">Switch Camera (${state.liveFacing === "environment" ? "Rear" : "Front"})</button>
                  <button type="button" class="tr-button tr-button-small" data-ai-action="toggle-live-pause">${state.livePaused ? "Resume Tracking" : "Pause Tracking"}</button>
                  <label style="display:inline-flex;align-items:center;gap:6px;font-size:.82rem;color:var(--muted);cursor:pointer">
                    <input type="checkbox" data-live-toggle="liveChime" ${state.liveChime ? "checked" : ""} style="width:auto"> Audio chime
                  </label>
                  <label style="display:inline-flex;align-items:center;gap:6px;font-size:.82rem;color:var(--muted);cursor:pointer">
                    <input type="checkbox" data-live-toggle="liveRecordBuffer" ${state.liveRecordBuffer ? "checked" : ""} style="width:auto"> Local review clip buffer
                  </label>
                </div>
                <button type="button" class="tr-button tr-primary" data-ai-action="stop-sync-live">Stop &amp; Sync</button>
              </div>
              <p class="tr-muted" style="font-size:.78rem">100% on-device processing — raw camera video never leaves your phone/iPad/Mac. Mount on a tripod at Wing 45\xB0 and tap the rim on screen to lock.</p>
            </div>` : ""}

          <div class="tr-form-grid">
            <label class="tr-field">
              <span>Camera angle preset</span>
              <select data-ai-field="cameraPreset">
                ${Object.entries(CAMERA_PRESETS).map(([k, v]) => `<option value="${k}" ${k === state.cameraPreset ? "selected" : ""}>${esc(v.label)}</option>`).join("")}
              </select>
            </label>
            <label class="tr-field">
              <span>Privacy mode</span>
              <select data-ai-field="privacyMode">
                <option value="local_only" ${state.privacyMode === "local_only" ? "selected" : ""}>Local-only (no raw video upload)</option>
                <option value="blurred_clip" ${state.privacyMode === "blurred_clip" ? "selected" : ""}>Face/background blurred clip</option>
                ${isYouthSubject ? "" : `<option value="standard" ${state.privacyMode === "standard" ? "selected" : ""}>Standard adult session</option>`}
              </select>
            </label>
            <label class="tr-field">
              <span>Local video clip (for scrubbing)</span>
              <input type="file" accept="video/*" data-ai-input="videoFile">
            </label>
            <label class="tr-field">
              <span>Import AI Telemetry (.json / .csv)</span>
              <input type="file" accept=".json,.csv,application/json,text/csv" data-ai-input="telemetryFile" ${canEdit ? "" : "disabled"}>
            </label>
          </div>
          <p class="tr-muted" style="font-size:.82rem">${esc(CAMERA_PRESETS[state.cameraPreset].hint)}</p>

          ${state.localVideoUrl ? `
            <div class="tr-stack">
              <video data-ai-video src="${esc(state.localVideoUrl)}" controls playsinline muted style="width:100%;max-height:360px;border-radius:10px;background:#000"></video>
              <span class="tr-muted" style="font-size:.78rem">Loaded locally: ${esc(state.localVideoName)} (stays on device). Click any shot timestamp below to scrub straight to its 6–10s clip window.</span>
            </div>` : ""}

          ${state.calibrating ? `
            <div class="tr-panel tr-stack" style="background:#121418">
              <div class="tr-panel-heading">
                <div><strong>Manual 4-Point Court &amp; Rim Fallback</strong><p class="tr-muted" style="font-size:.82rem">${esc(calPrompts[Math.min(5, state.calStep)])}</p></div>
                <div class="tr-actions">
                  <button type="button" class="tr-button tr-button-small" data-ai-action="reset-cal">Reset Points</button>
                  ${state.calMatrix && activeSess ? `<button type="button" class="tr-button tr-primary tr-button-small" data-ai-action="save-cal">Save Calibration</button>` : ""}
                </div>
              </div>
              <canvas data-ai-cal-canvas width="640" height="360" style="width:100%;max-width:640px;border-radius:8px;border:1px solid var(--border);cursor:crosshair"></canvas>
              <code style="display:block;padding:8px 10px;border-radius:8px;background:#0d0e11;font-size:.75rem;overflow-x:auto;color:var(--sky)">${esc(cliHint)}</code>
            </div>` : ""}
        </section>

        ${CAMERA_CHECKLIST_HTML}

        <section class="tr-panel tr-stack">
          <div class="tr-panel-heading">
            <div>
              <p class="tr-kicker">Verified Telemetry (Supabase)</p>
              <h2>${activeSess ? esc(activeSess.title) : "No AI Shot Sessions Yet"}</h2>
            </div>
            ${state.sessions.length ? `
              <select data-ai-field="activeSessionId" aria-label="Select AI shot session" style="max-width:290px">
                ${state.sessions.map(s => `<option value="${esc(s.id)}" ${s.id === state.activeSessionId ? "selected" : ""}>${esc(s.title)} (${esc(s.status)})</option>`).join("")}
              </select>` : ""}
          </div>

          ${state.error ? `<p class="tr-callout rose">${esc(state.error)}</p>` : ""}
          ${state.loading ? `<p class="tr-muted">Loading verified telemetry\u2026</p>` : activeSess ? `
            <div class="sl-scoreboard">
              <div class="sl-stat is-hit">
                <span>${state.includePendingAi ? "Makes (incl. pending AI)" : "Verified Makes / Att"}</span>
                <strong>${totals.displayMakes} / ${totals.displayAttempts}</strong>
                <small>${totals.displayFgPct} FG \xB7 ${totals.putbackAttempts} putbacks</small>
              </div>
              <div class="sl-stat ${totals.needsReviewCount ? "is-accent" : "is-hit"}">
                <span>Needs Review</span>
                <strong>${totals.needsReviewCount}</strong>
                <small>${totals.pendingAttempts} unverified AI pending</small>
              </div>
              <div class="sl-stat">
                <span>2PT / 3PT / FT</span>
                <strong>${totals.splits["3PT"].makes}/${totals.splits["3PT"].attempts} 3PT</strong>
                <small>2PT ${totals.splits["2PT"].makes}/${totals.splits["2PT"].attempts} \xB7 FT ${totals.splits["FT"].makes}/${totals.splits["FT"].attempts}</small>
              </div>
              <div class="sl-stat">
                <span>Avg Entry / Conf</span>
                <strong>${totals.avgEntryAngleDeg != null ? totals.avgEntryAngleDeg + "\xB0" : "\u2014"}</strong>
                <small>Model conf ${totals.avgConfidence != null ? Math.round(totals.avgConfidence * 100) + "%" : "\u2014"}</small>
              </div>
            </div>

            <div class="sl-page-layout">
              <div class="tr-stack">
                <div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between">
                  <div class="sl-presets">
                    ${[
                      ["needs_review", `Needs Review (${totals.needsReviewCount})`],
                      ["pending", `Unverified AI (${totals.pendingAttempts})`],
                      ["verified", `Verified (${totals.verifiedAttempts})`],
                      ["putbacks", "Putbacks"],
                      ["all", `All (${totals.totalEvents})`]
                    ].map(([k, lbl]) => `<button type="button" class="tr-button tr-button-small ${state.filter === k ? "tr-primary" : ""}" data-ai-filter="${k}">${esc(lbl)}</button>`).join("")}
                  </div>
                  <div class="tr-actions">
                    <label style="display:inline-flex;align-items:center;gap:6px;font-size:.82rem;color:var(--muted);cursor:pointer">
                      <input type="checkbox" data-ai-toggle="includePendingAi" ${state.includePendingAi ? "checked" : ""} style="width:auto">
                      Include pending AI estimates
                    </label>
                    ${canEdit && highConfPending > 0 ? `<button type="button" class="tr-button tr-primary tr-button-small" data-ai-action="batch-approve" ${state.busy ? "disabled" : ""}>Batch-Approve \u226585% (${highConfPending})</button>` : ""}
                  </div>
                </div>

                <div class="sl-drill-list">
                  ${filteredEvents.length ? filteredEvents.map(ev => {
                    const raw = ev.raw_model_output || {};
                    const confPct = Math.round((Number(ev.confidence) || 0) * 100);
                    const badgeClass = ev.outcome === "made" ? "sl-badge-hit" : ev.outcome === "missed" ? "sl-badge" : "sl-badge-2pt";
                    const outLabel = ev.outcome === "made" ? "MADE" : ev.outcome === "missed" ? "MISSED" : "NEEDS REVIEW";
                    return `<article class="sl-drill-card ${ev.id === state.selectedEventId ? "is-target-hit" : ""}" data-ai-event="${esc(ev.id)}">
                      <div class="sl-drill-head">
                        <div class="sl-drill-title">
                          <div class="sl-badges">
                            <span class="sl-badge ${badgeClass}">${outLabel}</span>
                            <span class="sl-badge ${ev.shot_type === "3PT" ? "sl-badge-3pt" : ev.shot_type === "FT" ? "sl-badge-ft" : "sl-badge-2pt"}">${esc(SHOT_ZONE_LABELS[ev.zone] || ev.zone)} \xB7 ${esc(ev.shot_type)}</span>
                            ${ev.is_putback ? `<span class="sl-badge sl-badge-2pt">Putback</span>` : ""}
                            ${ev.verified ? `<span class="sl-badge sl-badge-ft">\u2713 Verified</span>` : `<span class="sl-badge">Pending AI</span>`}
                            ${ev.source === "manual_override" ? `<span class="sl-badge">Override</span>` : `<span class="sl-badge">AI ${confPct}%</span>`}
                            ${ev.review_reason ? `<span class="sl-badge" style="color:var(--amber)">Flag: ${esc(ev.review_reason)}</span>` : ""}
                          </div>
                          <span class="tr-muted" style="font-size:.8rem;margin-top:4px">
                            t=${fmtMs(ev.timestamp_ms)} (clip ${fmtMs(ev.clip_start_ms)}\u2013${fmtMs(ev.clip_end_ms)})
                            ${ev.distance_ft != null ? ` \xB7 ${ev.distance_ft} ft` : ""}
                            ${ev.entry_angle_deg != null ? ` \xB7 ${ev.entry_angle_deg}\xB0 entry` : ""}
                            \xB7 Raw AI: ${esc(raw.model_outcome || ev.outcome)} (${Math.round((Number(raw.model_confidence ?? ev.confidence) || 0) * 100)}%, ${raw.rim_bounces || 0} bounces, ${raw.net_occluded_frames || 0} occ frames)
                          </span>
                        </div>
                        <button type="button" class="tr-button tr-button-small" data-ai-scrub="${esc(ev.id)}">\u25B6 Scrub ${fmtMs(ev.clip_start_ms)}</button>
                      </div>
                      ${canEdit ? `
                        <div style="display:flex;flex-wrap:wrap;gap:8px;align-items:center;justify-content:space-between">
                          <div class="tr-actions">
                            <button type="button" class="tr-button tr-button-small" style="border-color:rgba(100,221,176,.5);color:var(--green)" data-ai-verdict="made" data-ai-id="${esc(ev.id)}" ${state.busy ? "disabled" : ""}>\u2713 Made</button>
                            <button type="button" class="tr-button tr-button-small" style="border-color:rgba(255,129,151,.5);color:var(--rose)" data-ai-verdict="missed" data-ai-id="${esc(ev.id)}" ${state.busy ? "disabled" : ""}>\u2715 Missed</button>
                            ${!ev.verified && ev.outcome !== "needs_review" ? `<button type="button" class="tr-button tr-button-small" data-ai-verify="${esc(ev.id)}" ${state.busy ? "disabled" : ""}>Confirm AI</button>` : ""}
                            <button type="button" class="tr-button tr-button-small tr-danger" data-ai-delete="${esc(ev.id)}" ${state.busy ? "disabled" : ""}>Delete</button>
                          </div>
                          <select data-ai-athlete="${esc(ev.id)}" aria-label="Assign shooter" style="max-width:190px;padding:6px 28px 6px 10px;font-size:.82rem">
                            ${rosterOptions.map(o => `<option value="${esc(o.id)}" ${o.id === ev.athlete_id ? "selected" : ""}>${esc(o.label)}</option>`).join("")}
                          </select>
                        </div>` : ""}
                    </article>`;
                  }).join("") : `<p class="tr-empty">No shots match this filter.</p>`}
                </div>
              </div>

              <aside class="tr-stack">
                <div class="tr-panel tr-stack">
                  <div><p class="tr-kicker">Spatial Telemetry</p><h3>Half-Court Shot Chart</h3></div>
                  ${renderHalfCourtSvg(state.events, state.selectedEventId)}
                  <div class="sl-splits" style="font-size:.76rem">
                    <span class="sl-split-chip"><b style="color:var(--green)">\u25CF</b> Make</span>
                    <span class="sl-split-chip"><b style="color:var(--rose)">\u2715</b> Miss</span>
                    <span class="sl-split-chip"><b style="color:var(--amber)">?</b> Needs Review</span>
                  </div>
                </div>
                <details class="tr-panel">
                  <summary style="cursor:pointer;font-weight:700">Audit Trail (${state.audits.length})</summary>
                  <div class="tr-history-set-list" style="margin-top:8px">
                    ${state.audits.length ? state.audits.slice(0, 15).map(a =>
                      `<div><span>${esc(a.action)}</span><span>${esc(a.previous_outcome || "\u2014")} \u2192 ${esc(a.new_outcome || "\u2014")}</span></div>`
                    ).join("") : `<p class="tr-muted">No audit entries yet.</p>`}
                  </div>
                </details>
              </aside>
            </div>` : `<p class="tr-empty">Import a JSON/CSV telemetry file from your MacBook Air Python pipeline (or click <strong>Load Sample AI Session</strong> above) to test the automated Review Queue &amp; Shot Chart.</p>`}
        </section>
      </div>`;

    if (state.calibrating) drawCalibrationCanvas();

    // Auto-pause video at clip_end_ms when scrubbing a shot review snippet
    const vid = container.querySelector("[data-ai-video]");
    if (vid) {
      vid.ontimeupdate = () => {
        if (state.clipStopMs != null && vid.currentTime * 1000 >= state.clipStopMs) {
          vid.pause();
          state.clipStopMs = null;
        }
      };
    }
  }

  // Event delegation on container
  container.addEventListener("input", ev => {
    const el = ev.target;
    if (el.dataset.liveField === "liveSessionTitle") {
      state.liveSessionTitle = el.value;
    } else if (el.dataset.liveField === "liveRimWidth") {
      state.liveRimWidth = Number(el.value) || 58;
      const rim = ensureLiveRim();
      const cx = (rim.x1 + rim.x2) * 0.5;
      const hw = state.liveRimWidth / 2;
      state.calRim = { x1: cx - hw, y1: rim.y1, x2: cx + hw, y2: rim.y2 };
      if (liveRuntime.fsm) liveRuntime.fsm.setRimBox(state.calRim);
    }
  });

  container.addEventListener("change", async ev => {
    const el = ev.target;
    if (el.dataset.liveToggle === "liveChime") {
      state.liveChime = !!el.checked;
      return;
    }
    if (el.dataset.liveToggle === "liveRecordBuffer") {
      state.liveRecordBuffer = !!el.checked;
      return;
    }
    if (el.dataset.aiField === "cameraPreset") {
      state.cameraPreset = el.value;
      render();
      return;
    }
    if (el.dataset.aiField === "privacyMode") {
      state.privacyMode = el.value;
      render();
      return;
    }
    if (el.dataset.aiField === "activeSessionId") {
      state.activeSessionId = el.value;
      await loadSessionEvents(state.activeSessionId);
      render();
      return;
    }
    if (el.dataset.aiToggle === "includePendingAi") {
      state.includePendingAi = !!el.checked;
      render();
      return;
    }
    if (el.dataset.aiAthlete) {
      await updateEvent(el.dataset.aiAthlete, { athlete_id: el.value }, "Shooter attribution updated.");
      return;
    }
    if (el.dataset.aiInput === "videoFile" && el.files?.[0]) {
      if (state.localVideoUrl) URL.revokeObjectURL(state.localVideoUrl);
      state.localVideoUrl = URL.createObjectURL(el.files[0]);
      state.localVideoName = el.files[0].name;
      render();
      return;
    }
    if (el.dataset.aiInput === "telemetryFile" && el.files?.[0]) {
      const file = el.files[0];
      try {
        const text = await file.text();
        const payload = file.name.toLowerCase().endsWith(".csv")
          ? parseCsvTelemetry(text, { title: file.name.replace(/\.csv$/i, ""), camera_preset: state.cameraPreset, privacy_mode: state.privacyMode })
          : JSON.parse(text);
        await ingestPayloadToSupabase(payload);
      } catch (err) {
        ctx.toast(err?.message || "Invalid telemetry file.", "error");
      }
      el.value = "";
    }
  });

  container.addEventListener("click", async ev => {
    const liveOverlay = ev.target.closest("[data-live-overlay]");
    if (liveOverlay) {
      const rect = liveOverlay.getBoundingClientRect();
      const px = ((ev.clientX - rect.left) / rect.width) * liveOverlay.width;
      const py = ((ev.clientY - rect.top) / rect.height) * liveOverlay.height;
      const hw = state.liveRimWidth / 2;
      state.calRim = { x1: px - hw, y1: py - 7, x2: px + hw, y2: py + 7 };
      if (liveRuntime.fsm) liveRuntime.fsm.setRimBox(state.calRim);
      ctx.toast("Rim lock updated!");
      return;
    }

    const liveFixBtn = ev.target.closest("[data-live-fix]");
    if (liveFixBtn) {
      const uid = liveFixBtn.dataset.liveUid;
      const fix = liveFixBtn.dataset.liveFix;
      const target = state.liveEvents.find(x => x.event_uid === uid);
      if (target) {
        if (fix === "drop") {
          target.deleted_at = new Date().toISOString();
        } else {
          target.outcome = fix;
          target.source = "manual_override";
          target.verified = true;
        }
        updateLiveHudDom();
      }
      return;
    }

    const canvas = ev.target.closest("[data-ai-cal-canvas]");
    if (canvas) {
      const rect = canvas.getBoundingClientRect();
      const px = ((ev.clientX - rect.left) / rect.width) * canvas.width;
      const py = ((ev.clientY - rect.top) / rect.height) * canvas.height;
      if (state.calStep === 0) {
        state.calRim = { x1: px - 26, y1: py - 7, x2: px + 26, y2: py + 7 };
        state.calStep = 1;
      } else if (state.calStep >= 1 && state.calStep <= 4) {
        state.calAnchors.push({ x: Number(px.toFixed(1)), y: Number(py.toFixed(1)) });
        state.calStep += 1;
        if (state.calAnchors.length === 4) {
          try {
            state.calMatrix = computeHomography4Pt(state.calAnchors);
            ctx.toast("4-point homography computed!");
          } catch (err) {
            ctx.toast(err.message, "error");
            state.calAnchors = [];
            state.calStep = 1;
          }
        }
      }
      render();
      return;
    }

    const filterBtn = ev.target.closest("[data-ai-filter]");
    if (filterBtn) {
      state.filter = filterBtn.dataset.aiFilter;
      render();
      return;
    }
    const selDot = ev.target.closest("[data-ai-select]");
    if (selDot) {
      const targetEv = state.events.find(x => x.id === selDot.dataset.aiSelect);
      if (targetEv) scrubVideoToEvent(targetEv);
      return;
    }
    const scrubBtn = ev.target.closest("[data-ai-scrub]");
    if (scrubBtn) {
      const targetEv = state.events.find(x => x.id === scrubBtn.dataset.aiScrub);
      if (targetEv) scrubVideoToEvent(targetEv);
      return;
    }
    const verdictBtn = ev.target.closest("[data-ai-verdict]");
    if (verdictBtn) {
      const outcome = verdictBtn.dataset.aiVerdict;
      await updateEvent(
        verdictBtn.dataset.aiId,
        { outcome, source: "manual_override", verified: true, verified_by: ctx.user.id, verified_at: new Date().toISOString() },
        outcome === "made" ? "Marked Made & verified." : "Marked Missed & verified."
      );
      return;
    }
    const verifyBtn = ev.target.closest("[data-ai-verify]");
    if (verifyBtn) {
      await updateEvent(
        verifyBtn.dataset.aiVerify,
        { verified: true, verified_by: ctx.user.id, verified_at: new Date().toISOString() },
        "AI shot confirmed."
      );
      return;
    }
    const delBtn = ev.target.closest("[data-ai-delete]");
    if (delBtn) {
      await updateEvent(
        delBtn.dataset.aiDelete,
        { deleted_at: new Date().toISOString() },
        "Shot removed (preserved in audit trail)."
      );
      return;
    }
    const actBtn = ev.target.closest("[data-ai-action]");
    if (!actBtn) return;
    const act = actBtn.dataset.aiAction;
    if (act === "toggle-cal") {
      state.calibrating = !state.calibrating;
      render();
    } else if (act === "reset-cal") {
      state.calStep = 0;
      state.calRim = null;
      state.calAnchors = [];
      state.calMatrix = null;
      render();
    } else if (act === "save-cal") {
      await saveCalibrationToSession();
    } else if (act === "batch-approve") {
      await batchApproveHighConfidence(0.85);
    } else if (act === "start-live") {
      await startLiveCamera();
    } else if (act === "stop-sync-live") {
      await stopAndSyncLiveCamera();
    } else if (act === "flip-camera") {
      state.liveFacing = state.liveFacing === "environment" ? "user" : "environment";
      await startLiveCamera();
    } else if (act === "toggle-live-pause") {
      state.livePaused = !state.livePaused;
      const btn = container.querySelector('[data-ai-action="toggle-live-pause"]');
      if (btn) btn.textContent = state.livePaused ? "Resume Tracking" : "Pause Tracking";
    } else if (act === "load-demo") {
      try {
        await ingestPayloadToSupabase(buildSampleDemoTelemetry(ctx.subject?.id || "team_or_unassigned", state.cameraPreset));
      } catch (err) {
        ctx.toast(err?.message || "Could not load sample AI session.", "error");
      }
    }
  });

  await loadSessions();
}
