"""Lightweight ball & player tracker with candidate-window extraction.

Explicitly avoids running full-video SAM 2 segmentation on long gym sessions:
  - Runs fast IoU + constant-velocity tracking across all frames.
  - Emits compact `CandidateWindow` slices around release/rebound frames so
    targeted jersey OCR or fine re-ID only executes on ~1–2% of total frames.
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Tuple

from .detector import BBox


def bbox_iou(a: BBox, b: BBox) -> float:
    ix1, iy1 = max(a.x1, b.x1), max(a.y1, b.y1)
    ix2, iy2 = min(a.x2, b.x2), min(a.y2, b.y2)
    iw, ih = max(0.0, ix2 - ix1), max(0.0, iy2 - iy1)
    inter = iw * ih
    if inter <= 0:
        return 0.0
    union = a.width * a.height + b.width * b.height - inter
    return inter / max(union, 1e-6)


@dataclass
class TrackedPlayer:
    track_id: int
    box: BBox
    last_frame: int
    misses: int = 0


class SimplePlayerTracker:
    """Fast IoU-based multi-player tracker for release-frame proximity & targeted re-ID."""

    def __init__(self, *, iou_threshold: float = 0.25, max_age_frames: int = 20) -> None:
        self.iou_threshold = iou_threshold
        self.max_age_frames = max_age_frames
        self._next_id = 1
        self._tracks: Dict[int, TrackedPlayer] = {}

    def update(self, detections: List[BBox], frame_idx: int) -> List[BBox]:
        matched_tracks = set()
        assigned: List[BBox] = []

        for det in detections:
            best_tid = None
            best_iou = self.iou_threshold
            for tid, tr in self._tracks.items():
                if tid in matched_tracks:
                    continue
                iou = bbox_iou(det, tr.box)
                if iou >= best_iou:
                    best_iou = iou
                    best_tid = tid
            if best_tid is None:
                best_tid = self._next_id
                self._next_id += 1
            matched_tracks.add(best_tid)
            out = BBox(det.x1, det.y1, det.x2, det.y2, det.confidence, det.label, track_id=best_tid)
            self._tracks[best_tid] = TrackedPlayer(best_tid, out, frame_idx, misses=0)
            assigned.append(out)

        stale = []
        for tid, tr in self._tracks.items():
            if tid not in matched_tracks:
                tr.misses += 1
                if tr.misses > self.max_age_frames:
                    stale.append(tid)
        for tid in stale:
            del self._tracks[tid]

        return assigned


@dataclass
class BallFilterState:
    x: float
    y: float
    vx: float = 0.0
    vy: float = 0.0
    last_ms: int = 0
    missed_frames: int = 0


class BallMotionTracker:
    """Outlier-rejecting constant-velocity + gravity ball smoother."""

    def __init__(self, *, max_jump_px: float = 240.0, gravity_px_s2: float = 950.0) -> None:
        self.max_jump_px = max_jump_px
        self.gravity_px_s2 = gravity_px_s2
        self._state: Optional[BallFilterState] = None

    def update(
        self, raw_xy: Optional[Tuple[float, float]], timestamp_ms: int
    ) -> Optional[Tuple[float, float]]:
        if raw_xy is None:
            if self._state is not None:
                self._state.missed_frames += 1
                if self._state.missed_frames > 15:
                    self._state = None
            return None

        rx, ry = raw_xy
        if self._state is None:
            self._state = BallFilterState(rx, ry, 0.0, 0.0, timestamp_ms, 0)
            return (rx, ry)

        dt = max(1e-3, (timestamp_ms - self._state.last_ms) / 1000.0)
        pred_x = self._state.x + self._state.vx * dt
        pred_y = self._state.y + self._state.vy * dt + 0.5 * self.gravity_px_s2 * dt * dt

        # Reject wild single-frame detector teleports (e.g. orange shoe/cone false positive)
        allowed = self.max_jump_px * max(1.0, dt * 30.0)
        if math.hypot(rx - pred_x, ry - pred_y) > allowed and self._state.missed_frames < 4:
            self._state.missed_frames += 1
            return None

        # Alpha-beta update
        alpha = 0.78
        nx = alpha * rx + (1.0 - alpha) * pred_x
        ny = alpha * ry + (1.0 - alpha) * pred_y
        nvx = (nx - self._state.x) / dt
        nvy = (ny - self._state.y) / dt
        self._state = BallFilterState(nx, ny, nvx, nvy, timestamp_ms, 0)
        return (nx, ny)


@dataclass
class CandidateWindow:
    start_frame: int
    end_frame: int
    release_frame: int
    reason: str = "shot_candidate"
