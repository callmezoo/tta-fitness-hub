#!/usr/bin/env python3
"""MacBook Air / Threat_Film_Bot.command bridge for TTA Hub Automated Shot Tracker.

Handles loading the `shot-tracker/` package cleanly (despite the hyphenated directory name),
runs the CV + Shot FSM pipeline, prints a clear gym summary, and emits strict JSON + CSV
telemetry ready for TTA Fitness Hub -> Shot Log -> AI Video & Review Queue.
"""

from __future__ import annotations

import argparse
import importlib.util
import json
import sys
from pathlib import Path
from typing import List, Optional

PKG_DIR = Path(__file__).resolve().parent


def _load_shot_tracker_package():
    spec = importlib.util.spec_from_file_location(
        "shot_tracker",
        PKG_DIR / "__init__.py",
        submodule_search_locations=[str(PKG_DIR)],
    )
    if not spec or not spec.loader:
        raise RuntimeError(f"Could not load shot-tracker package from {PKG_DIR}")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["shot_tracker"] = mod
    spec.loader.exec_module(mod)
    return mod


def main() -> int:
    _load_shot_tracker_package()
    from shot_tracker.attribution import RosterMember
    from shot_tracker.exporter import write_csv_telemetry, write_json_telemetry
    from shot_tracker.pipeline import _parse_points, _parse_rim, run_video_pipeline

    parser = argparse.ArgumentParser(
        description="TTA Fitness Hub — Automated Basketball Shot Log Runner (Threat Film Bot Bridge)"
    )
    parser.add_argument("--video", default="", help="Path to local recorded clip (.mp4 / .mov)")
    parser.add_argument("--camera-index", type=int, default=None, help="Live camera index (0=built-in/Continuity Camera, 1=USB)")
    parser.add_argument("--no-preview", action="store_true", help="Disable OpenCV preview window during live camera capture")
    parser.add_argument("--title", default="Automated Shooting Session")
    parser.add_argument(
        "--preset",
        default="wing_45",
        choices=["baseline_rim", "wing_45", "top_key", "handheld_pan"],
    )
    parser.add_argument("--rim", default="", help="Optional rim box x1,y1,x2,y2 (px)")
    parser.add_argument(
        "--anchors",
        default="",
        help="Optional 4-point paint anchors x1,y1;x2,y2;x3,y3;x4,y4 (px)",
    )
    parser.add_argument("--onnx-model", default="", help="Optional Apache-2.0 RF-DETR ONNX model path")
    parser.add_argument("--athlete-id", default="", help="Optional solo athlete profile UUID")
    parser.add_argument("--roster-json", default="", help="Optional roster JSON path")
    parser.add_argument(
        "--privacy",
        default="local_only",
        choices=["local_only", "blurred_clip", "standard"],
    )
    parser.add_argument(
        "--retention",
        default="none",
        choices=["none", "local_only", "cloud_link"],
    )
    parser.add_argument("--youth", action="store_true", help="Enforce youth privacy guardrails")
    parser.add_argument("--three-pt-ft", type=float, default=19.75)
    parser.add_argument("--out", required=True, help="Output JSON telemetry path")
    parser.add_argument("--csv", default="", help="Optional output CSV telemetry path")
    args = parser.parse_args()

    is_live = args.camera_index is not None
    video_path: Optional[Path] = None
    if not is_live:
        if not args.video.strip():
            print("ERROR: Provide --video <clip> or --camera-index <0|1>.", file=sys.stderr)
            return 2
        video_path = Path(args.video).expanduser().resolve()
        if not video_path.is_file():
            print(f"ERROR: Video file not found: {video_path}", file=sys.stderr)
            return 2

    try:
        import cv2  # noqa: F401
    except ImportError:
        print(
            "ERROR: OpenCV (cv2) is not installed in this Python environment.\n"
            f"Run once: pip3 install -r \"{PKG_DIR / 'requirements.txt'}\"",
            file=sys.stderr,
        )
        return 3

    onnx_path: Optional[str] = args.onnx_model.strip() or None
    if onnx_path is None:
        default_onnx = PKG_DIR / "models" / "rfdetr-basketball.onnx"
        if default_onnx.is_file():
            onnx_path = str(default_onnx)

    roster: List[RosterMember] = []
    if args.roster_json.strip():
        raw_roster = json.loads(Path(args.roster_json).expanduser().read_text(encoding="utf-8"))
        roster = [RosterMember(**row) for row in raw_roster]
    elif args.athlete_id.strip():
        roster = [RosterMember(athlete_id=args.athlete_id.strip(), full_name="Assigned Athlete")]

    source_label = f"Live Camera #{args.camera_index}" if is_live else video_path.name
    print(f"Analyzing source: {source_label}")
    print(
        f"  Preset: {args.preset} | Privacy: {args.privacy} | 3PT Arc: {args.three_pt_ft} ft | "
        f"Detector: {'RF-DETR ONNX' if onnx_path else 'OpenCV Fallback'}"
    )
    if is_live:
        print("  Live controls: Click the rim in the preview window to lock target; press 'q' when done.")

    payload = run_video_pipeline(
        video_path=video_path,
        camera_index=args.camera_index,
        show_preview=(is_live and not args.no_preview),
        title=args.title.strip() or (f"Live Camera Session" if is_live else video_path.stem),
        camera_preset=args.preset,
        rim_box=_parse_rim(args.rim) if args.rim.strip() else None,
        anchor_points=_parse_points(args.anchors) if args.anchors.strip() else None,
        onnx_model_path=onnx_path,
        roster=roster,
        privacy_mode=args.privacy,
        video_retention=args.retention,
        is_youth=bool(args.youth or args.privacy != "standard"),
        three_pt_arc_ft=args.three_pt_ft,
    )

    out_json = write_json_telemetry(payload, args.out, is_youth=bool(args.youth))
    out_csv = write_csv_telemetry(payload, args.csv, is_youth=bool(args.youth)) if args.csv.strip() else None

    makes = sum(1 for e in payload.events if e.outcome == "made")
    misses = sum(1 for e in payload.events if e.outcome == "missed")
    review = sum(1 for e in payload.events if e.outcome == "needs_review")
    putbacks = sum(1 for e in payload.events if e.is_putback)

    print("\n================ TTA SHOT LOG SUMMARY ================")
    print(f"  Events detected : {len(payload.events)}")
    print(f"  AI Made         : {makes}")
    print(f"  AI Missed       : {misses}")
    print(f"  Needs Review    : {review}  (confirm in Hub Review Drawer)")
    print(f"  Putbacks        : {putbacks}")
    print(f"  JSON telemetry  : {out_json}")
    if out_csv:
        print(f"  CSV telemetry   : {out_csv}")
    print("======================================================")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
