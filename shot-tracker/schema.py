"""Strict telemetry schema and validator for TTA Fitness Hub Shot Tracker.

Matches `types/shot-tracker.d.ts` and Supabase `shot_sessions` / `shot_events`.
"""

from __future__ import annotations

from dataclasses import asdict, dataclass, field
from typing import Any, Dict, List, Optional

SCHEMA_VERSION = "1.0"
DEFAULT_MODEL_VERSION = "tta-shot-fsm-v1"

CAMERA_PRESETS = ("baseline_rim", "wing_45", "top_key", "handheld_pan")
SHOT_ZONES = ("paint", "midrange", "corner_3", "wing_3", "top_3", "free_throw", "unknown")
SHOT_TYPES = ("2PT", "3PT", "FT")
SHOT_OUTCOMES = ("made", "missed", "needs_review")
SHOT_SOURCES = ("ai", "manual_override")
PRIVACY_MODES = ("local_only", "blurred_clip", "standard")
VIDEO_RETENTIONS = ("none", "local_only", "cloud_link")
ATTRIBUTION_METHODS = ("jersey_ocr", "proximity", "single_athlete", "unassigned")


@dataclass
class RawModelShotOutput:
    fsm_state_trace: List[str]
    model_outcome: str
    model_confidence: float
    model_version: str = DEFAULT_MODEL_VERSION
    net_occluded_frames: int = 0
    rim_bounces: int = 0
    release_velocity_px_s: Optional[float] = None
    arc_fit_r2: Optional[float] = None
    attribution_method: str = "unassigned"
    attribution_confidence: float = 0.0
    detected_jersey: Optional[str] = None
    is_putback: bool = False
    review_reason: Optional[str] = None


@dataclass
class ShotEventRecord:
    event_uid: str
    athlete_id: str
    timestamp_ms: int
    court_x: Optional[float]
    court_y: Optional[float]
    distance_ft: Optional[float]
    zone: str
    shot_type: str
    outcome: str
    confidence: float
    arc_peak_px: Optional[float]
    entry_angle_deg: Optional[float]
    clip_start_ms: int
    clip_end_ms: int
    source: str = "ai"
    is_putback: bool = False
    review_reason: Optional[str] = None
    raw_model_output: RawModelShotOutput = field(
        default_factory=lambda: RawModelShotOutput(
            fsm_state_trace=[],
            model_outcome="needs_review",
            model_confidence=0.0,
        )
    )

    def to_dict(self) -> Dict[str, Any]:
        return asdict(self)


@dataclass
class ShotTelemetryPayload:
    session: Dict[str, Any]
    events: List[ShotEventRecord]
    schema_version: str = SCHEMA_VERSION
    model_version: str = DEFAULT_MODEL_VERSION

    def to_dict(self) -> Dict[str, Any]:
        return {
            "schema_version": self.schema_version,
            "model_version": self.model_version,
            "session": self.session,
            "events": [e.to_dict() for e in self.events],
        }


class SchemaValidationError(ValueError):
    """Raised when a telemetry payload fails contract validation."""


def validate_telemetry_payload(payload: Dict[str, Any], *, is_youth: bool = False) -> List[str]:
    """Validate a ShotTelemetryPayloadV1 dict; returns a list of errors (empty = valid)."""
    errors: List[str] = []
    if not isinstance(payload, dict):
        return ["Payload must be a JSON object."]

    if payload.get("schema_version") != SCHEMA_VERSION:
        errors.append(f"schema_version must be '{SCHEMA_VERSION}'.")

    if not isinstance(payload.get("model_version"), str) or not payload["model_version"].strip():
        errors.append("model_version must be a non-empty string.")

    session = payload.get("session")
    if not isinstance(session, dict):
        errors.append("session must be an object.")
    else:
        if not isinstance(session.get("title"), str) or not (1 <= len(session["title"].strip()) <= 140):
            errors.append("session.title must be 1..140 characters.")
        if session.get("camera_preset") not in CAMERA_PRESETS:
            errors.append(f"session.camera_preset must be one of {CAMERA_PRESETS}.")
        if session.get("privacy_mode") not in PRIVACY_MODES:
            errors.append(f"session.privacy_mode must be one of {PRIVACY_MODES}.")
        if session.get("video_retention") not in VIDEO_RETENTIONS:
            errors.append(f"session.video_retention must be one of {VIDEO_RETENTIONS}.")
        if is_youth and session.get("video_retention") == "cloud_link" and session.get("privacy_mode") == "standard":
            errors.append("Youth athlete sessions cannot retain unblurred cloud_link video.")
        fps = session.get("fps")
        if not isinstance(fps, (int, float)) or fps <= 0 or fps > 240:
            errors.append("session.fps must be in (0, 240].")
        dur = session.get("duration_ms")
        if not isinstance(dur, int) or dur < 0:
            errors.append("session.duration_ms must be a non-negative integer.")

    events = payload.get("events")
    if not isinstance(events, list):
        errors.append("events must be a list.")
        return errors

    seen_uids = set()
    for idx, ev in enumerate(events):
        prefix = f"events[{idx}]"
        if not isinstance(ev, dict):
            errors.append(f"{prefix} must be an object.")
            continue
        uid = ev.get("event_uid")
        if not isinstance(uid, str) or not uid.strip() or uid in seen_uids:
            errors.append(f"{prefix}.event_uid must be a unique non-empty string.")
        else:
            seen_uids.add(uid)
        aid = ev.get("athlete_id")
        if not isinstance(aid, str) or not aid.strip():
            errors.append(f"{prefix}.athlete_id must be a non-empty string (or 'team_or_unassigned').")
        ts = ev.get("timestamp_ms")
        c_start = ev.get("clip_start_ms")
        c_end = ev.get("clip_end_ms")
        if not isinstance(ts, int) or ts < 0:
            errors.append(f"{prefix}.timestamp_ms must be an integer >= 0.")
        if not isinstance(c_start, int) or c_start < 0 or not isinstance(c_end, int) or c_end < c_start:
            errors.append(f"{prefix}.clip_start_ms..clip_end_ms must be valid integers with clip_end_ms >= clip_start_ms.")
        if ev.get("zone") not in SHOT_ZONES:
            errors.append(f"{prefix}.zone must be one of {SHOT_ZONES}.")
        if ev.get("shot_type") not in SHOT_TYPES:
            errors.append(f"{prefix}.shot_type must be one of {SHOT_TYPES}.")
        if ev.get("outcome") not in SHOT_OUTCOMES:
            errors.append(f"{prefix}.outcome must be one of {SHOT_OUTCOMES}.")
        if ev.get("source") not in SHOT_SOURCES:
            errors.append(f"{prefix}.source must be one of {SHOT_SOURCES}.")
        conf = ev.get("confidence")
        if not isinstance(conf, (int, float)) or not (0.0 <= float(conf) <= 1.0):
            errors.append(f"{prefix}.confidence must be in [0.0, 1.0].")
        raw = ev.get("raw_model_output")
        if not isinstance(raw, dict):
            errors.append(f"{prefix}.raw_model_output must be an object for auditability.")
        else:
            if raw.get("model_outcome") not in SHOT_OUTCOMES:
                errors.append(f"{prefix}.raw_model_output.model_outcome invalid.")
            if raw.get("attribution_method") not in ATTRIBUTION_METHODS:
                errors.append(f"{prefix}.raw_model_output.attribution_method invalid.")
            if not isinstance(raw.get("fsm_state_trace"), list):
                errors.append(f"{prefix}.raw_model_output.fsm_state_trace must be a list.")

    return errors


def assert_valid_telemetry(payload: Dict[str, Any], *, is_youth: bool = False) -> None:
    errs = validate_telemetry_payload(payload, is_youth=is_youth)
    if errs:
        raise SchemaValidationError("Invalid shot telemetry payload:\n- " + "\n- ".join(errs))
