"""Strict JSON & CSV telemetry exporter for TTA Fitness Hub Shot Log."""

from __future__ import annotations

import csv
import io
import json
from pathlib import Path
from typing import Any, Dict, Iterable, Optional

from .schema import ShotTelemetryPayload, assert_valid_telemetry

CSV_COLUMNS = [
    "event_uid",
    "athlete_id",
    "timestamp_ms",
    "court_x",
    "court_y",
    "distance_ft",
    "zone",
    "shot_type",
    "outcome",
    "confidence",
    "arc_peak_px",
    "entry_angle_deg",
    "clip_start_ms",
    "clip_end_ms",
    "source",
    "is_putback",
    "review_reason",
    "model_outcome",
    "model_confidence",
    "net_occluded_frames",
    "rim_bounces",
]


def export_json_string(payload: ShotTelemetryPayload, *, is_youth: bool = False) -> str:
    data = payload.to_dict()
    assert_valid_telemetry(data, is_youth=is_youth)
    return json.dumps(data, indent=2)


def write_json_telemetry(
    payload: ShotTelemetryPayload, output_path: Path | str, *, is_youth: bool = False
) -> Path:
    path = Path(output_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(export_json_string(payload, is_youth=is_youth), encoding="utf-8")
    return path


def export_csv_string(payload: ShotTelemetryPayload, *, is_youth: bool = False) -> str:
    data = payload.to_dict()
    assert_valid_telemetry(data, is_youth=is_youth)
    buf = io.StringIO()
    writer = csv.DictWriter(buf, fieldnames=CSV_COLUMNS)
    writer.writeheader()
    for ev in data["events"]:
        raw = ev.get("raw_model_output") or {}
        writer.writerow(
            {
                "event_uid": ev["event_uid"],
                "athlete_id": ev["athlete_id"],
                "timestamp_ms": ev["timestamp_ms"],
                "court_x": ev.get("court_x", ""),
                "court_y": ev.get("court_y", ""),
                "distance_ft": ev.get("distance_ft", ""),
                "zone": ev["zone"],
                "shot_type": ev["shot_type"],
                "outcome": ev["outcome"],
                "confidence": ev["confidence"],
                "arc_peak_px": ev.get("arc_peak_px", ""),
                "entry_angle_deg": ev.get("entry_angle_deg", ""),
                "clip_start_ms": ev["clip_start_ms"],
                "clip_end_ms": ev["clip_end_ms"],
                "source": ev["source"],
                "is_putback": ev["is_putback"],
                "review_reason": ev.get("review_reason") or "",
                "model_outcome": raw.get("model_outcome", ""),
                "model_confidence": raw.get("model_confidence", ""),
                "net_occluded_frames": raw.get("net_occluded_frames", 0),
                "rim_bounces": raw.get("rim_bounces", 0),
            }
        )
    return buf.getvalue()


def write_csv_telemetry(
    payload: ShotTelemetryPayload, output_path: Path | str, *, is_youth: bool = False
) -> Path:
    path = Path(output_path)
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(export_csv_string(payload, is_youth=is_youth), encoding="utf-8")
    return path
