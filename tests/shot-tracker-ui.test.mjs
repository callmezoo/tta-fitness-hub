import assert from "node:assert/strict";
import test from "node:test";
import {
  buildSampleDemoTelemetry,
  classifyCourtZone,
  computeHomography4Pt,
  computeSessionTotals,
  parseCsvTelemetry,
  projectCourtPoint,
  renderHalfCourtSvg,
  validateTelemetryPayload,
} from "../shot-tracker-ui.mjs";

test("4-point homography & court zone classification match canonical paint anchors", () => {
  const H = computeHomography4Pt([
    { x: 560, y: 240 },
    { x: 720, y: 240 },
    { x: 720, y: 430 },
    { x: 560, y: 430 },
  ]);
  const pt = projectCourtPoint(H, 490, 460); // (-15, 22)
  assert.deepEqual(pt, { x: -15, y: 22 });
  assert.equal(classifyCourtZone(pt.x, pt.y).zone, "wing_3");
  assert.equal(classifyCourtZone(0, 8).zone, "paint");
  assert.equal(classifyCourtZone(-21.5, 6).zone, "corner_3");
  assert.equal(classifyCourtZone(12, 14).zone, "midrange");
  assert.equal(classifyCourtZone(0.5, 26).zone, "top_3");
});

test("verified_totals logic excludes unverified AI and needs_review by default", () => {
  const demo = buildSampleDemoTelemetry("ath-1", "wing_45");
  assert.equal(validateTelemetryPayload(demo, { isYouth: true }).length, 0);

  // Initially nothing verified: verified totals must be 0/0 even though pending AI has 5 decided + 1 needs_review
  const events = demo.events.map((e, i) => ({ ...e, id: `e-${i}`, verified: false, deleted_at: null }));
  const strict = computeSessionTotals(events, { includePendingAi: false });
  assert.equal(strict.verifiedMakes, 0);
  assert.equal(strict.verifiedAttempts, 0);
  assert.equal(strict.displayAttempts, 0);
  assert.equal(strict.pendingAttempts, 5);
  assert.equal(strict.needsReviewCount, 1);

  // Toggling includePendingAi surfaces the 5 decided AI shots (4/5 = 80.0%) while still excluding needs_review
  const withPending = computeSessionTotals(events, { includePendingAi: true });
  assert.equal(withPending.displayMakes, 4);
  assert.equal(withPending.displayAttempts, 5);
  assert.equal(withPending.displayFgPct, "80.0%");
  assert.equal(withPending.putbackAttempts, 1);

  // Soft-deleted events are completely excluded
  events[0].verified = true;
  events[1].verified = true;
  events[1].deleted_at = "2026-12-30T22:10:00.000Z";
  const afterDelete = computeSessionTotals(events, { includePendingAi: false });
  assert.equal(afterDelete.verifiedMakes, 1);
  assert.equal(afterDelete.verifiedAttempts, 1);
});

test("CSV parser & youth privacy validator enforce strict contract", () => {
  const csv = [
    "event_uid,athlete_id,timestamp_ms,court_x,court_y,distance_ft,zone,shot_type,outcome,confidence,arc_peak_px,entry_angle_deg,clip_start_ms,clip_end_ms,source,is_putback,review_reason,model_outcome,model_confidence,net_occluded_frames,rim_bounces",
    "shot-1,ath-1,4200,-21.2,6.4,21.23,corner_3,3PT,made,0.94,132,46.8,700,8200,ai,False,,made,0.94,0,0",
    "shot-2,team_or_unassigned,14500,12.1,16.0,16.2,midrange,2PT,needs_review,0.52,108,42.0,11000,19000,ai,False,rattle_ambiguity,needs_review,0.52,2,2",
  ].join("\n");

  const parsed = parseCsvTelemetry(csv, { title: "Morning Drill", camera_preset: "wing_45" });
  assert.equal(validateTelemetryPayload(parsed, { isYouth: true }).length, 0);
  assert.equal(parsed.events.length, 2);
  assert.equal(parsed.events[1].outcome, "needs_review");
  assert.equal(parsed.events[1].raw_model_output.rim_bounces, 2);

  // Youth privacy violation rejected
  parsed.session.privacy_mode = "standard";
  parsed.session.video_retention = "cloud_link";
  const errs = validateTelemetryPayload(parsed, { isYouth: true });
  assert.ok(errs.some(e => e.includes("Youth athlete sessions")));

  // Half-court SVG renders markers cleanly
  const svg = renderHalfCourtSvg(parsed.events.map((e, i) => ({ ...e, id: `id-${i}`, verified: i === 0 })));
  assert.ok(svg.includes("viewBox=\"0 0 500 340\""));
  assert.ok(svg.includes("NEEDS REVIEW"));
});
