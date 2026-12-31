import assert from "node:assert/strict";
import test from "node:test";
import {
  LiveBallTracker,
  LiveShotFSM,
  detectBasketballInRgba,
} from "../shot-live-engine.mjs";
import { validateTelemetryPayload } from "../shot-tracker-ui.mjs";

function makeFrame(w, h, circles = []) {
  const rgba = new Uint8ClampedArray(w * h * 4);
  for (let i = 0; i < w * h; i++) {
    rgba[i * 4] = 28;
    rgba[i * 4 + 1] = 30;
    rgba[i * 4 + 2] = 36;
    rgba[i * 4 + 3] = 255;
  }
  for (const { cx, cy, r, color } of circles) {
    for (let y = Math.max(0, Math.floor(cy - r)); y <= Math.min(h - 1, Math.ceil(cy + r)); y++) {
      for (let x = Math.max(0, Math.floor(cx - r)); x <= Math.min(w - 1, Math.ceil(cx + r)); x++) {
        if ((x - cx) ** 2 + (y - cy) ** 2 <= r * r) {
          const p = (y * w + x) * 4;
          rgba[p] = color[0];
          rgba[p + 1] = color[1];
          rgba[p + 2] = color[2];
        }
      }
    }
  }
  return rgba;
}

function buildArc(startMs, fps, x0, y0, xRim, yRim, nFrames, apexAboveRim = 75) {
  const dt = 1 / fps;
  const totalT = nFrames * dt;
  const yApex = Math.min(y0, yRim) - apexAboveRim;
  const h1 = y0 - yApex;
  const h2 = yRim - yApex;
  const r1 = Math.sqrt(h1);
  const r2 = Math.sqrt(h2);
  const tPeak = totalT * (r1 / (r1 + r2));
  const a = h1 / (tPeak * tPeak);
  const out = [];
  for (let i = 0; i <= nFrames; i++) {
    const t = i * dt;
    const frac = i / nFrames;
    out.push({
      timestampMs: Math.round(startMs + t * 1000),
      x: x0 + (xRim - x0) * frac,
      y: yApex + a * (t - tPeak) ** 2,
      confidence: 0.9,
    });
  }
  return out;
}

test("detectBasketballInRgba ignores stationary orange cone and tracks moving basketball", () => {
  const W = 320, H = 180;
  const orange = [225, 110, 32];
  // Frame 1: stationary cone at (60, 140) + ball at (140, 120)
  const f1 = makeFrame(W, H, [
    { cx: 60, cy: 140, r: 9, color: orange },
    { cx: 140, cy: 120, r: 8, color: orange },
  ]);
  const r1 = detectBasketballInRgba(f1, null, W, H);
  assert.equal(r1.x, null);

  // Frame 2: cone STILL stationary at (60, 140), ball moved to (162, 92)
  const f2 = makeFrame(W, H, [
    { cx: 60, cy: 140, r: 9, color: orange },
    { cx: 162, cy: 92, r: 8, color: orange },
  ]);
  const r2 = detectBasketballInRgba(f2, r1.nextLuma, W, H);
  assert.notEqual(r2.x, null);
  assert.ok(Math.abs(r2.x - 162) < 3.5, `Expected x near 162, got ${r2.x}`);
  assert.ok(Math.abs(r2.y - 92) < 3.5, `Expected y near 92, got ${r2.y}`);
});

test("LiveShotFSM handles swish, net-occluded make, front-rim miss, pass rejection, and putback", () => {
  const rimBox = { x1: 295, y1: 112, x2: 345, y2: 124 }; // width = 50, cx = 320
  const fps = 30;
  const fsm = new LiveShotFSM({ rimBox, cameraPreset: "wing_45", athleteId: "ath-1" });

  // 1. Swish make
  const swish = buildArc(1000, fps, 170, 230, 320, 116, 20, 80);
  const tEnd1 = swish[swish.length - 1].timestampMs;
  for (let k = 1; k <= 6; k++) swish.push({ timestampMs: tEnd1 + k * 33, x: 320, y: 122 + k * 20, confidence: 0.9 });
  for (const o of swish) fsm.update(o);
  assert.equal(fsm.events.length, 1);
  assert.equal(fsm.events[0].outcome, "made");
  assert.ok(fsm.events[0].confidence >= 0.9);

  // 2. Net-occluded make (5 missing frames inside net)
  const occ = buildArc(5000, fps, 165, 235, 319, 116, 20, 80);
  const tEnd2 = occ[occ.length - 1].timestampMs;
  for (let k = 1; k <= 5; k++) occ.push({ timestampMs: tEnd2 + k * 33, x: null, y: null, confidence: 0 });
  for (let k = 6; k <= 9; k++) occ.push({ timestampMs: tEnd2 + k * 33, x: 321, y: 192 + (k - 6) * 24, confidence: 0.85 });
  for (const o of occ) fsm.update(o);
  assert.equal(fsm.events.length, 2);
  assert.equal(fsm.events[1].outcome, "made");
  assert.equal(fsm.events[1].raw_model_output.net_occluded_frames, 5);

  // 3. Flat chest pass well below rim -> rejected
  for (let k = 0; k < 18; k++) {
    fsm.update({ timestampMs: 9000 + k * 33, x: 100 + k * 24, y: 270, confidence: 0.9 });
  }
  assert.equal(fsm.events.length, 2);

  // 4. Front-rim miss followed by immediate putback make
  const miss = buildArc(13000, fps, 180, 235, 296, 116, 18, 75);
  const tEnd4 = miss[miss.length - 1].timestampMs;
  const rebound = [[280, 102], [262, 102], [250, 122], [248, 150], [255, 165]];
  rebound.forEach(([x, y], i) => miss.push({ timestampMs: tEnd4 + (i + 1) * 33, x, y, confidence: 0.9 }));
  for (const o of miss) fsm.update(o);
  assert.equal(fsm.events.length, 3);
  assert.equal(fsm.events[2].outcome, "missed");
  assert.equal(fsm.events[2].is_putback, false);

  const pbStart = tEnd4 + (rebound.length + 6) * 33;
  const pb = buildArc(pbStart, fps, 275, 168, 320, 116, 11, 35);
  const tEndPb = pb[pb.length - 1].timestampMs;
  for (let k = 1; k <= 5; k++) pb.push({ timestampMs: tEndPb + k * 33, x: 320, y: 124 + k * 20, confidence: 0.9 });
  for (const o of pb) fsm.update(o);
  assert.equal(fsm.events.length, 4);
  assert.equal(fsm.events[3].outcome, "made");
  assert.equal(fsm.events[3].is_putback, true);

  // Emitted telemetry must pass strict v1.0 schema validator (including youth mode)
  const payload = {
    schema_version: "1.0",
    model_version: "tta-live-browser-fsm-v1",
    session: {
      title: "Live Test Session",
      recorded_at: new Date().toISOString(),
      camera_preset: "wing_45",
      fps: 30,
      duration_ms: 20000,
      privacy_mode: "local_only",
      video_retention: "none",
      source_video_ref: null,
      calibration: { method: "auto", camera_preset: "wing_45", frame_width: 640, frame_height: 360, rim_box: rimBox },
    },
    events: fsm.events,
  };
  assert.deepEqual(validateTelemetryPayload(payload, { isYouth: true }), []);

  // LiveBallTracker rejects single-frame orange-shoe teleport
  const bt = new LiveBallTracker();
  assert.deepEqual(bt.update({ x: 100, y: 100 }, 0), { x: 100, y: 100 });
  assert.equal(bt.update({ x: 580, y: 340 }, 33), null);
});
