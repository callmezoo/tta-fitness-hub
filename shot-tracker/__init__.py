"""TTA Fitness Hub — Automated Basketball Shot Tracker Python Engine."""

from .schema import (
    CAMERA_PRESETS,
    PRIVACY_MODES,
    SHOT_OUTCOMES,
    SHOT_TYPES,
    SHOT_ZONES,
    VIDEO_RETENTIONS,
    ShotEventRecord,
    ShotTelemetryPayload,
    validate_telemetry_payload,
)
from .homography import CourtCalibrator, classify_zone, compute_homography, project_point
from .shot_fsm import BallObservation, RimBox, ShotAttemptFSM, ShotFSMConfig

__all__ = [
    "CAMERA_PRESETS",
    "PRIVACY_MODES",
    "SHOT_OUTCOMES",
    "SHOT_TYPES",
    "SHOT_ZONES",
    "VIDEO_RETENTIONS",
    "ShotEventRecord",
    "ShotTelemetryPayload",
    "validate_telemetry_payload",
    "CourtCalibrator",
    "classify_zone",
    "compute_homography",
    "project_point",
    "BallObservation",
    "RimBox",
    "ShotAttemptFSM",
    "ShotFSMConfig",
]
