"""End-to-end local video pipeline CLI (MacBook Air / Threat_Film_Bot compatible).

Example usage:
  python3 -m shot_tracker.pipeline \
    --video ~/Movies/shooting_session.mp4 \
    --title "5-Spot 3PT Automated Session" \
    --preset wing_45 \
    --rim 610,190,680,210 \
    --privacy local_only \
    --athlete-id "<profile-uuid>" \
    --out ./out/session_telemetry.json \
    --csv ./out/session_telemetry.csv
"""

from __future__ import annotations

import argparse
import json
from datetime import datetime, timezone
from pathlib import Path
from typing import List, Optional, Tuple

from .attribution import RosterMember, ShooterAttributor
from .detector import OnnxRfDetrDetector, OpenCVFallbackDetector, detect_pose_release_cue
from .exporter import write_csv_telemetry, write_json_telemetry
from .homography import CANONICAL_PAINT_ANCHORS_FT, CourtCalibrator
from .privacy import enforce_youth_privacy
from .schema import DEFAULT_MODEL_VERSION, ShotTelemetryPayload
from .shot_fsm import BallObservation, RimBox, ShotAttemptFSM, ShotFSMConfig
from .tracker import BallMotionTracker, SimplePlayerTracker


def _parse_rim(spec: str) -> RimBox:
    parts = [float(v.strip()) for v in spec.split(",")]
    if len(parts) != 4:
        raise ValueError("--rim must be x1,y1,x2,y2 in pixels.")
    return RimBox(parts[0], parts[1], parts[2], parts[3])


def _parse_points(spec: str) -> List[Tuple[float, float]]:
    pts = []
    for pair in spec.split(";"):
        xy = [float(v.strip()) for v in pair.split(",")]
        if len(xy) != 2:
            raise ValueError("Each calibration point must be x,y separated by ';'.")
        pts.append((xy[0], xy[1]))
    if len(pts) != 4:
        raise ValueError("--anchors requires exactly 4 image points (x1,y1;x2,y2;x3,y3;x4,y4).")
    return pts


def run_video_pipeline(
    *,
    video_path: Optional[Path] = None,
    camera_index: Optional[int] = None,
    show_preview: bool = False,
    title: str,
    camera_preset: str = "wing_45",
    rim_box: Optional[RimBox] = None,
    anchor_points: Optional[List[Tuple[float, float]]] = None,
    onnx_model_path: Optional[str] = None,
    roster: Optional[List[RosterMember]] = None,
    privacy_mode: str = "local_only",
    video_retention: str = "none",
    is_youth: bool = False,
    three_pt_arc_ft: float = 19.75,
) -> ShotTelemetryPayload:
    import time
    import cv2  # type: ignore

    privacy_mode, video_retention = enforce_youth_privacy(
        privacy_mode, video_retention, is_youth=is_youth
    )

    is_live_cam = camera_index is not None
    if is_live_cam:
        cap = cv2.VideoCapture(int(camera_index))
        cap.set(cv2.CAP_PROP_FRAME_WIDTH, 1280)
        cap.set(cv2.CAP_PROP_FRAME_HEIGHT, 720)
        cap.set(cv2.CAP_PROP_FPS, 60)
        if not cap.isOpened():
            raise RuntimeError(f"Could not open live camera index {camera_index}.")
    else:
        if video_path is None:
            raise ValueError("Provide either video_path or camera_index.")
        cap = cv2.VideoCapture(str(video_path))
        if not cap.isOpened():
            raise FileNotFoundError(f"Could not open video: {video_path}")

    fps = float(cap.get(cv2.CAP_PROP_FPS) or 30.0)
    if fps <= 1.0 or fps > 240.0:
        fps = 30.0
    width = int(cap.get(cv2.CAP_PROP_FRAME_WIDTH) or 1280)
    height = int(cap.get(cv2.CAP_PROP_FRAME_HEIGHT) or 720)
    frame_count = int(cap.get(cv2.CAP_PROP_FRAME_COUNT) or 0) if not is_live_cam else 0
    duration_ms = int((frame_count / max(fps, 1.0)) * 1000)

    active_rim = rim_box or RimBox(width * 0.46, height * 0.24, width * 0.54, height * 0.27)
    if onnx_model_path:
        detector = OnnxRfDetrDetector(onnx_model_path)
    else:
        detector = OpenCVFallbackDetector(active_rim)

    if anchor_points:
        calibrator = CourtCalibrator.from_manual_4pt(
            camera_preset=camera_preset,
            frame_width=width,
            frame_height=height,
            rim_box=(active_rim.x1, active_rim.y1, active_rim.x2, active_rim.y2),
            image_points=anchor_points,
            court_points_ft=CANONICAL_PAINT_ANCHORS_FT,
            three_pt_arc_ft=three_pt_arc_ft,
        )
    else:
        calibrator = CourtCalibrator(
            camera_preset=camera_preset,
            frame_width=width,
            frame_height=height,
            rim_box=(active_rim.x1, active_rim.y1, active_rim.x2, active_rim.y2),
            method="auto",
            three_pt_arc_ft=three_pt_arc_ft,
        )

    attributor = ShooterAttributor(roster or [])
    ball_tracker = BallMotionTracker()
    player_tracker = SimplePlayerTracker()
    frame_players_ring: dict[int, list] = {}
    jersey_cache: dict[int, Tuple[str, float]] = {}

    def _attr_callback(release_frame: int, release_px: Tuple[float, float]):
        players = frame_players_ring.get(release_frame, [])
        res = attributor.attribute(
            release_frame, release_px, players, track_jersey_cache=jersey_cache
        )
        return (res.athlete_id, res.method, res.confidence, res.detected_jersey)

    fsm = ShotAttemptFSM(
        active_rim,
        config=ShotFSMConfig(fps=fps, camera_preset=camera_preset),
        calibrator=calibrator,
        attribution_fn=_attr_callback,
    )

    win_name = "TTA Live Shot Tracker (click rim to lock, press 'q' to finish)"
    if is_live_cam and show_preview:
        def _on_mouse(event, mx, my, flags, param):
            if event == cv2.EVENT_LBUTTONDOWN:
                hw = max(24.0, (fsm.rim.x2 - fsm.rim.x1) * 0.5)
                new_rim = RimBox(mx - hw, my - 8.0, mx + hw, my + 8.0)
                fsm.rim = new_rim
                calibrator.rim_box = (new_rim.x1, new_rim.y1, new_rim.x2, new_rim.y2)
        cv2.namedWindow(win_name, cv2.WINDOW_NORMAL)
        cv2.setMouseCallback(win_name, _on_mouse)

    frame_idx = 0
    last_ts_ms = 0
    live_t0 = time.monotonic()
    while True:
        ok, frame = cap.read()
        if not ok:
            break
        ts_ms = int((time.monotonic() - live_t0) * 1000) if is_live_cam else int((frame_idx / max(fps, 1.0)) * 1000)
        last_ts_ms = ts_ms
        dets = detector.detect(frame, frame_idx, ts_ms)

        if dets.rim is not None and rim_box is None and not is_live_cam:
            fsm.rim = dets.rim
            calibrator.rim_box = (dets.rim.x1, dets.rim.y1, dets.rim.x2, dets.rim.y2)

        tracked_players = player_tracker.update(dets.players, frame_idx)
        frame_players_ring[frame_idx] = tracked_players
        # Keep only a rolling 120-frame window in RAM
        stale_key = frame_idx - 120
        frame_players_ring.pop(stale_key, None)

        raw_ball = (dets.ball.cx, dets.ball.cy) if dets.ball else None
        smooth_ball = ball_tracker.update(raw_ball, ts_ms)
        pose_cue, pose_feet = detect_pose_release_cue(dets.poses, smooth_ball)

        obs = BallObservation(
            frame_idx=frame_idx,
            timestamp_ms=ts_ms,
            x=smooth_ball[0] if smooth_ball else None,
            y=smooth_ball[1] if smooth_ball else None,
            confidence=dets.ball.confidence if dets.ball else 0.0,
            pose_release_cue=pose_cue,
            shooter_feet_px=pose_feet,
        )
        ev = fsm.update(obs)
        if is_live_cam and ev is not None:
            print(f"  [{ev.timestamp_ms/1000:.1f}s] {ev.outcome.upper()} ({int(ev.confidence*100)}%) zone={ev.zone} putback={ev.is_putback}")

        if is_live_cam and show_preview:
            r = fsm.rim
            cv2.rectangle(frame, (int(r.x1), int(r.y1)), (int(r.x2), int(r.y2)), (71, 194, 255), 2)
            if smooth_ball is not None:
                cv2.circle(frame, (int(smooth_ball[0]), int(smooth_ball[1])), 12, (176, 221, 100), 2)
            makes = sum(1 for e in fsm.events if e.outcome == "made")
            misses = sum(1 for e in fsm.events if e.outcome == "missed")
            rev = sum(1 for e in fsm.events if e.outcome == "needs_review")
            cv2.putText(
                frame,
                f"TTA LIVE | {makes}/{makes+misses} | Review: {rev} | Click rim to lock | Q to finish",
                (16, 34),
                cv2.FONT_HERSHEY_SIMPLEX,
                0.7,
                (71, 194, 255),
                2,
            )
            cv2.imshow(win_name, frame)
            if (cv2.waitKey(1) & 0xFF) == ord("q"):
                break
        frame_idx += 1

    cap.release()
    if is_live_cam and show_preview:
        cv2.destroyAllWindows()
    fsm.flush(last_ts_ms)

    session_meta = {
        "title": title,
        "recorded_at": datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%f")[:-3] + "Z",
        "camera_preset": camera_preset,
        "fps": round(fps, 2),
        "duration_ms": max(duration_ms, last_ts_ms),
        "privacy_mode": privacy_mode,
        "video_retention": video_retention,
        "source_video_ref": None if (video_retention == "none" or is_live_cam or video_path is None) else video_path.name,
        "calibration": calibrator.to_dict(),
    }
    return ShotTelemetryPayload(
        session=session_meta,
        events=fsm.events,
        model_version=DEFAULT_MODEL_VERSION,
    )


def main() -> None:
    parser = argparse.ArgumentParser(description="TTA Fitness Hub — Automated Basketball Shot Tracker")
    parser.add_argument("--video", required=True, help="Path to local recorded gym clip (.mp4/.mov)")
    parser.add_argument("--title", default="Automated Shooting Session")
    parser.add_argument("--preset", default="wing_45", choices=["baseline_rim", "wing_45", "top_key", "handheld_pan"])
    parser.add_argument("--rim", help="Manual rim box x1,y1,x2,y2 (px)")
    parser.add_argument("--anchors", help="4-point paint anchors x1,y1;x2,y2;x3,y3;x4,y4 (px)")
    parser.add_argument("--onnx-model", help="Optional RF-DETR ONNX model path (Apache-2.0)")
    parser.add_argument("--athlete-id", help="Solo athlete profile ID")
    parser.add_argument("--roster-json", help="Optional JSON file of [{athlete_id, full_name, jersey_number}]")
    parser.add_argument("--privacy", default="local_only", choices=["local_only", "blurred_clip", "standard"])
    parser.add_argument("--retention", default="none", choices=["none", "local_only", "cloud_link"])
    parser.add_argument("--youth", action="store_true", help="Enforce strict youth privacy guardrails")
    parser.add_argument("--three-pt-ft", type=float, default=19.75, help="3PT arc radius in ft (19.75 HS / 23.75 NBA)")
    parser.add_argument("--out", required=True, help="Output JSON telemetry file path")
    parser.add_argument("--csv", help="Optional output CSV telemetry file path")
    args = parser.parse_args()

    roster: List[RosterMember] = []
    if args.roster_json:
        raw_roster = json.loads(Path(args.roster_json).read_text(encoding="utf-8"))
        roster = [RosterMember(**row) for row in raw_roster]
    elif args.athlete_id:
        roster = [RosterMember(athlete_id=args.athlete_id, full_name="Assigned Athlete")]

    payload = run_video_pipeline(
        video_path=Path(args.video),
        title=args.title,
        camera_preset=args.preset,
        rim_box=_parse_rim(args.rim) if args.rim else None,
        anchor_points=_parse_points(args.anchors) if args.anchors else None,
        onnx_model_path=args.onnx_model,
        roster=roster,
        privacy_mode=args.privacy,
        video_retention=args.retention,
        is_youth=args.youth,
        three_pt_arc_ft=args.three_pt_ft,
    )
    out_json = write_json_telemetry(payload, args.out, is_youth=args.youth)
    print(f"Wrote {len(payload.events)} shot events -> {out_json}")
    if args.csv:
        out_csv = write_csv_telemetry(payload, args.csv, is_youth=args.youth)
        print(f"Wrote CSV telemetry -> {out_csv}")


if __name__ == "__main__":
    main()
