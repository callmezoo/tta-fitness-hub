"""Synthetic & physics-fixture unit tests for TTA Basketball Shot Tracker.

Covers all required edge cases:
  1. Pure swish (made, high confidence)
  2. Net-occluded make (disappears inside net for 6 frames, exits downward -> made)
  3. Front-rim miss (rebounds away outside net cylinder -> missed)
  4. Rattle-in (controlled bounce -> downward net exit -> made) & ambiguous multi-bounce -> needs_review
  5. Chest pass & pump fake (anti-false-positive -> 0 events)
  6. Offensive-rebound putback (separate primary miss + putback make with is_putback=True)
  7. 4-point homography & court zone mapping (paint, midrange, corner_3, wing_3, top_3, free_throw)
  8. Multi-shooter attribution + safe `team_or_unassigned` fallback
  9. Strict schema validator, JSON/CSV exporter, and youth privacy guardrail
"""

from __future__ import annotations

import importlib.util
import json
import sys
import unittest
from pathlib import Path
from typing import List, Optional, Tuple

# Allow importing `shot-tracker` package directly regardless of hyphenated directory name
REPO_ROOT = Path(__file__).resolve().parents[2]
PKG_DIR = REPO_ROOT / "shot-tracker"
spec = importlib.util.spec_from_file_location(
    "shot_tracker",
    PKG_DIR / "__init__.py",
    submodule_search_locations=[str(PKG_DIR)],
)
assert spec and spec.loader
shot_tracker = importlib.util.module_from_spec(spec)
sys.modules["shot_tracker"] = shot_tracker
spec.loader.exec_module(shot_tracker)

from shot_tracker.attribution import RosterMember, ShooterAttributor, UNASSIGNED_ATHLETE_ID
from shot_tracker.detector import BBox, PoseKeypoints, detect_pose_release_cue
from shot_tracker.exporter import export_csv_string, export_json_string
from shot_tracker.homography import CANONICAL_PAINT_ANCHORS_FT, CourtCalibrator, classify_zone
from shot_tracker.schema import (
    DEFAULT_MODEL_VERSION,
    SchemaValidationError,
    ShotTelemetryPayload,
    assert_valid_telemetry,
    validate_telemetry_payload,
)
from shot_tracker.shot_fsm import BallObservation, RimBox, ShotAttemptFSM, ShotFSMConfig


def build_parabolic_arc(
    *,
    start_frame: int,
    fps: float,
    x0: float,
    y0: float,
    x_rim: float,
    y_rim: float,
    flight_frames: int,
    apex_above_rim_px: float = 110.0,
    shooter_feet_px: Optional[Tuple[float, float]] = None,
) -> List[BallObservation]:
    """Generate clean physical projectile arc from (x0, y0) to (x_rim, y_rim)."""
    dt = 1.0 / fps
    total_t = flight_frames * dt
    y_apex = min(y0, y_rim) - apex_above_rim_px

    # Solve exact quadratic y(t) passing through (0, y0), apex at t_peak, and (total_t, y_rim)
    # Using gravity g such that ball reaches y_apex cleanly:
    h1 = y0 - y_apex
    h2 = y_rim - y_apex
    # t_peak / total_t = sqrt(h1) / (sqrt(h1) + sqrt(h2))
    r1 = h1 ** 0.5
    r2 = h2 ** 0.5
    t_peak = total_t * (r1 / (r1 + r2))
    a = h1 / (t_peak * t_peak)  # +y down -> a > 0

    obs: List[BallObservation] = []
    for i in range(flight_frames + 1):
        t = i * dt
        frac = i / flight_frames
        x = x0 + (x_rim - x0) * frac
        y = y_apex + a * ((t - t_peak) ** 2)
        f = start_frame + i
        obs.append(
            BallObservation(
                frame_idx=f,
                timestamp_ms=int(f * 1000 / fps),
                x=x,
                y=y,
                pose_release_cue=(i <= 2),
                shooter_feet_px=shooter_feet_px,
            )
        )
    return obs


class ShotFSMScenariosTest(unittest.TestCase):
    def setUp(self) -> None:
        self.fps = 30.0
        # Rim centered at (640, 200), width = 60px, height = 14px
        self.rim = RimBox(610.0, 193.0, 670.0, 207.0)
        # Identity-like affine scaling for easy test court projection:
        # (-8, 0) -> (560, 240), (8, 0) -> (720, 240), (8, 19) -> (720, 430), (-8, 19) -> (560, 430)
        # i.e. court_x = (px - 640)/10, court_y = (py - 240)/10
        self.calibrator = CourtCalibrator.from_manual_4pt(
            camera_preset="wing_45",
            frame_width=1280,
            frame_height=720,
            rim_box=(610.0, 193.0, 670.0, 207.0),
            image_points=[(560.0, 240.0), (720.0, 240.0), (720.0, 430.0), (560.0, 430.0)],
            court_points_ft=CANONICAL_PAINT_ANCHORS_FT,
        )

    def _run_sequence(self, frames: List[BallObservation], preset: str = "wing_45") -> List:
        fsm = ShotAttemptFSM(
            self.rim,
            config=ShotFSMConfig(fps=self.fps, camera_preset=preset),
            calibrator=self.calibrator,
            attribution_fn=lambda f, xy: ("athlete-jordan", "single_athlete", 0.96, "23"),
        )
        for obs in frames:
            fsm.update(obs)
        if frames:
            fsm.flush(frames[-1].timestamp_ms + 33)
        return fsm.events

    def test_1_swish_make(self) -> None:
        # Wing 3 shooter at court (-15, 22) -> pixel (490, 460)
        arc = build_parabolic_arc(
            start_frame=10,
            fps=self.fps,
            x0=420.0,
            y0=360.0,
            x_rim=640.0,
            y_rim=196.0,
            flight_frames=24,
            apex_above_rim_px=130.0,
            shooter_feet_px=(490.0, 460.0),
        )
        # Clean downward drop straight through net cylinder
        last_f = arc[-1].frame_idx
        for k in range(1, 7):
            f = last_f + k
            arc.append(
                BallObservation(
                    frame_idx=f,
                    timestamp_ms=int(f * 1000 / self.fps),
                    x=642.0,
                    y=200.0 + k * 24.0,
                )
            )
        events = self._run_sequence(arc)
        self.assertEqual(len(events), 1)
        ev = events[0]
        self.assertEqual(ev.outcome, "made")
        self.assertGreaterEqual(ev.confidence, 0.90)
        self.assertFalse(ev.is_putback)
        self.assertEqual(ev.zone, "wing_3")
        self.assertEqual(ev.shot_type, "3PT")
        self.assertIsNotNone(ev.entry_angle_deg)
        self.assertGreater(ev.arc_peak_px, 100.0)
        self.assertIn("VERDICT_MAKE", ev.raw_model_output.fsm_state_trace)

    def test_2_net_occluded_make(self) -> None:
        arc = build_parabolic_arc(
            start_frame=20,
            fps=self.fps,
            x0=400.0,
            y0=350.0,
            x_rim=638.0,
            y_rim=196.0,
            flight_frames=22,
            apex_above_rim_px=125.0,
            shooter_feet_px=(430.0, 300.0),  # corner_3 (-21, 6)
        )
        last_f = arc[-1].frame_idx
        # 6 frames where ball disappears behind net webbing
        for k in range(1, 7):
            f = last_f + k
            arc.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=None, y=None, confidence=0.0))
        # Reappears below net cylinder moving downward
        for k in range(7, 11):
            f = last_f + k
            arc.append(
                BallObservation(
                    frame_idx=f,
                    timestamp_ms=int(f * 1000 / self.fps),
                    x=641.0,
                    y=275.0 + (k - 7) * 28.0,
                )
            )
        events = self._run_sequence(arc)
        self.assertEqual(len(events), 1)
        ev = events[0]
        self.assertEqual(ev.outcome, "made")
        self.assertGreaterEqual(ev.confidence, 0.84)
        self.assertEqual(ev.raw_model_output.net_occluded_frames, 6)
        self.assertIn("NET_OCCLUDED", ev.raw_model_output.fsm_state_trace)
        self.assertEqual(ev.zone, "corner_3")
        self.assertEqual(ev.shot_type, "3PT")

    def test_3_front_rim_miss(self) -> None:
        arc = build_parabolic_arc(
            start_frame=5,
            fps=self.fps,
            x0=430.0,
            y0=370.0,
            x_rim=612.0,  # Hits front-left lip of rim
            y_rim=195.0,
            flight_frames=22,
            apex_above_rim_px=115.0,
            shooter_feet_px=(640.0, 495.0),  # top_3 (0, 25.5)
        )
        last_f = arc[-1].frame_idx
        # Bounces up and back toward shooter (well outside net cylinder)
        rebound_pts = [
            (598.0, 175.0),
            (576.0, 162.0),
            (552.0, 166.0),
            (528.0, 185.0),
            (504.0, 218.0),
        ]
        for idx, (rx, ry) in enumerate(rebound_pts, start=1):
            f = last_f + idx
            arc.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=rx, y=ry))

        events = self._run_sequence(arc)
        self.assertEqual(len(events), 1)
        ev = events[0]
        self.assertEqual(ev.outcome, "missed")
        self.assertGreaterEqual(ev.confidence, 0.80)
        self.assertEqual(ev.zone, "top_3")
        self.assertEqual(ev.shot_type, "3PT")

    def test_4a_rattle_in_make(self) -> None:
        arc = build_parabolic_arc(
            start_frame=10,
            fps=self.fps,
            x0=450.0,
            y0=350.0,
            x_rim=660.0,  # Back rim contact
            y_rim=196.0,
            flight_frames=20,
            apex_above_rim_px=110.0,
            shooter_feet_px=(760.0, 390.0),  # midrange (12, 15)
        )
        last_f = arc[-1].frame_idx
        # 1 controlled bounce up off back rim, then clean drop through center of net
        rattle_pts = [
            (654.0, 186.0),  # bounce up (rim_bounces = 1)
            (646.0, 182.0),
            (642.0, 198.0),  # drops back into rim
            (641.0, 232.0),
            (640.0, 272.0),
            (640.0, 305.0),  # clean exit below net cylinder
        ]
        for idx, (rx, ry) in enumerate(rattle_pts, start=1):
            f = last_f + idx
            arc.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=rx, y=ry))

        events = self._run_sequence(arc)
        self.assertEqual(len(events), 1)
        ev = events[0]
        self.assertEqual(ev.outcome, "made")
        self.assertEqual(ev.raw_model_output.rim_bounces, 1)
        self.assertEqual(ev.zone, "midrange")

    def test_4b_ambiguous_multi_bounce_flags_needs_review(self) -> None:
        arc = build_parabolic_arc(
            start_frame=10,
            fps=self.fps,
            x0=450.0,
            y0=350.0,
            x_rim=620.0,
            y_rim=196.0,
            flight_frames=20,
            apex_above_rim_px=110.0,
        )
        last_f = arc[-1].frame_idx
        # Two erratic bounces on front/back rim then off-center drop -> must NOT guess
        ambiguous_pts = [
            (626.0, 184.0),  # bounce 1 up
            (634.0, 196.0),  # down
            (646.0, 204.0),  # down
            (652.0, 186.0),  # bounce 2 up
            (660.0, 194.0),  # down
            (668.0, 236.0),
            (672.0, 295.0),  # off-center drop near edge of net cylinder
        ]
        for idx, (rx, ry) in enumerate(ambiguous_pts, start=1):
            f = last_f + idx
            arc.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=rx, y=ry))

        events = self._run_sequence(arc)
        self.assertEqual(len(events), 1)
        ev = events[0]
        self.assertEqual(ev.outcome, "needs_review")
        self.assertIn(ev.review_reason, ("rattle_ambiguity", "multi_bounce"))
        self.assertGreaterEqual(ev.clip_end_ms - ev.clip_start_ms, 6000)
        self.assertLessEqual(ev.clip_end_ms - ev.clip_start_ms, 10000)

    def test_5_pass_and_pump_fake_rejected(self) -> None:
        # Flat lateral chest pass well below rim height
        pass_frames = [
            BallObservation(frame_idx=i, timestamp_ms=int(i * 1000 / self.fps), x=200.0 + i * 28.0, y=420.0 - (i % 2) * 3.0)
            for i in range(25)
        ]
        # Pump fake: small upward lift then straight back down far below rim
        fake_start = 40
        fake_ys = [420, 395, 372, 360, 378, 405, 435, 460]
        fake_frames = [
            BallObservation(frame_idx=fake_start + i, timestamp_ms=int((fake_start + i) * 1000 / self.fps), x=480.0, y=float(y))
            for i, y in enumerate(fake_ys)
        ]
        events = self._run_sequence(pass_frames + fake_frames)
        self.assertEqual(len(events), 0, "Passes and pump fakes must not trigger shot events")

    def test_6_putback_separated_from_primary_miss(self) -> None:
        # Primary missed jumper
        primary = build_parabolic_arc(
            start_frame=10,
            fps=self.fps,
            x0=430.0,
            y0=360.0,
            x_rim=612.0,
            y_rim=196.0,
            flight_frames=20,
            apex_above_rim_px=115.0,
            shooter_feet_px=(490.0, 460.0),
        )
        f0 = primary[-1].frame_idx
        # Rebound off front rim down to paint area (565, 250)
        rebound = [
            (592.0, 180.0),
            (570.0, 178.0),
            (555.0, 200.0),
            (552.0, 232.0),
            (558.0, 256.0),  # offensive rebound caught
        ]
        for k, (rx, ry) in enumerate(rebound, start=1):
            f = f0 + k
            primary.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=rx, y=ry))

        # Immediate offensive-rebound putback 8 frames later (still inside putback_window_ms)
        pb_start = f0 + len(rebound) + 6
        putback = build_parabolic_arc(
            start_frame=pb_start,
            fps=self.fps,
            x0=585.0,
            y0=255.0,
            x_rim=640.0,
            y_rim=196.0,
            flight_frames=12,
            apex_above_rim_px=45.0,
            shooter_feet_px=(615.0, 310.0),  # paint (-2.5, 7.0)
        )
        pb_end = putback[-1].frame_idx
        for k in range(1, 6):
            f = pb_end + k
            putback.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=640.0, y=205.0 + k * 24.0))

        events = self._run_sequence(primary + putback)
        self.assertEqual(len(events), 2)
        self.assertEqual(events[0].outcome, "missed")
        self.assertFalse(events[0].is_putback)
        self.assertEqual(events[1].outcome, "made")
        self.assertTrue(events[1].is_putback)
        self.assertEqual(events[1].zone, "paint")

    def test_7_zone_classification_and_pose_cue(self) -> None:
        self.assertEqual(classify_zone(0.0, 8.0)[:2], ("paint", "2PT"))
        self.assertEqual(classify_zone(12.0, 14.0)[:2], ("midrange", "2PT"))
        self.assertEqual(classify_zone(-21.5, 6.0)[:2], ("corner_3", "3PT"))
        self.assertEqual(classify_zone(16.0, 21.0)[:2], ("wing_3", "3PT"))
        self.assertEqual(classify_zone(1.0, 26.0)[:2], ("top_3", "3PT"))
        self.assertEqual(classify_zone(0.0, 19.0, is_free_throw_cue=True)[:2], ("free_throw", "FT"))

        # Extended shooting arm above shoulder near ball
        pose = PoseKeypoints(
            player_track_id=1,
            right_shoulder=(400.0, 380.0),
            right_elbow=(405.0, 330.0),
            right_wrist=(410.0, 285.0),
            feet_center=(400.0, 520.0),
        )
        cue, feet = detect_pose_release_cue([pose], (420.0, 275.0))
        self.assertTrue(cue)
        self.assertEqual(feet, (400.0, 520.0))

    def test_8_attribution_and_unassigned_fallback(self) -> None:
        roster = [
            RosterMember("ath-1", "Jordan", jersey_number="23"),
            RosterMember("ath-2", "Marcus", jersey_number="11"),
        ]
        p1 = BBox(360, 280, 440, 520, 0.92, "player", track_id=1)
        p2 = BBox(380, 285, 460, 525, 0.90, "player", track_id=2)

        # Case A: Confident jersey OCR match
        attr_ocr = ShooterAttributor(roster, jersey_ocr_fn=lambda box, f: ("23", 0.88))
        res_a = attr_ocr.attribute(10, (405.0, 340.0), [p1, p2])
        self.assertEqual(res_a.athlete_id, "ath-1")
        self.assertEqual(res_a.method, "jersey_ocr")

        # Case B: Crowded release + unreadable jersey -> must fall back to team_or_unassigned
        attr_none = ShooterAttributor(roster, jersey_ocr_fn=lambda box, f: (None, 0.1))
        res_b = attr_none.attribute(10, (405.0, 340.0), [p1, p2])
        self.assertEqual(res_b.athlete_id, UNASSIGNED_ATHLETE_ID)
        self.assertEqual(res_b.method, "unassigned")

    def test_9_schema_exporter_and_youth_privacy_guardrail(self) -> None:
        arc = build_parabolic_arc(
            start_frame=10, fps=self.fps, x0=420.0, y0=360.0, x_rim=640.0, y_rim=196.0, flight_frames=20
        )
        for k in range(1, 6):
            f = arc[-1].frame_idx + 1
            arc.append(BallObservation(frame_idx=f, timestamp_ms=int(f * 1000 / self.fps), x=640.0, y=200.0 + k * 26.0))
        events = self._run_sequence(arc)

        payload = ShotTelemetryPayload(
            session={
                "title": "Youth 5-Spot Drill",
                "recorded_at": "2026-12-30T22:00:00.000Z",
                "camera_preset": "wing_45",
                "fps": 30.0,
                "duration_ms": 15000,
                "privacy_mode": "local_only",
                "video_retention": "none",
                "source_video_ref": None,
                "calibration": self.calibrator.to_dict(),
            },
            events=events,
            model_version=DEFAULT_MODEL_VERSION,
        )
        js_str = export_json_string(payload, is_youth=True)
        csv_str = export_csv_string(payload, is_youth=True)
        parsed = json.loads(js_str)
        self.assertEqual(validate_telemetry_payload(parsed, is_youth=True), [])
        self.assertIn("event_uid,athlete_id,timestamp_ms", csv_str)

        # Youth privacy violation must fail validation
        unsafe = json.loads(js_str)
        unsafe["session"]["privacy_mode"] = "standard"
        unsafe["session"]["video_retention"] = "cloud_link"
        with self.assertRaises(SchemaValidationError):
            assert_valid_telemetry(unsafe, is_youth=True)


if __name__ == "__main__":
    unittest.main()
