"""Pluggable object & pose detectors (Apache-2.0 / MIT friendly — zero AGPL lock-in).

Supports:
  1. `OnnxRfDetrDetector`: RF-DETR / ONNX Runtime with Apple Silicon CoreML
     ExecutionProvider on MacBook Air (`CoreMLExecutionProvider` -> `CPUExecutionProvider`).
  2. `OpenCVFallbackDetector`: Lightweight HSV basketball + static rim ROI fallback
     for zero-weight smoke tests and calibration previews.
  3. COCO-keypoint release cue helper (`detect_pose_release_cue`) checking shooting-hand
     wrist-above-shoulder + elbow extension angle (>= 135 deg).
"""

from __future__ import annotations

import math
from dataclasses import dataclass, field
from typing import Dict, List, Optional, Protocol, Sequence, Tuple

from .shot_fsm import RimBox


@dataclass
class BBox:
    x1: float
    y1: float
    x2: float
    y2: float
    confidence: float
    label: str
    track_id: Optional[int] = None

    @property
    def cx(self) -> float:
        return (self.x1 + self.x2) * 0.5

    @property
    def cy(self) -> float:
        return (self.y1 + self.y2) * 0.5

    @property
    def width(self) -> float:
        return max(1.0, self.x2 - self.x1)

    @property
    def height(self) -> float:
        return max(1.0, self.y2 - self.y1)

    @property
    def bottom_center(self) -> Tuple[float, float]:
        return (self.cx, self.y2)


@dataclass
class PoseKeypoints:
    """Subset of COCO-17 upper-body joints used for shot release confirmation."""

    player_track_id: Optional[int]
    left_shoulder: Optional[Tuple[float, float]] = None
    right_shoulder: Optional[Tuple[float, float]] = None
    left_elbow: Optional[Tuple[float, float]] = None
    right_elbow: Optional[Tuple[float, float]] = None
    left_wrist: Optional[Tuple[float, float]] = None
    right_wrist: Optional[Tuple[float, float]] = None
    feet_center: Optional[Tuple[float, float]] = None


@dataclass
class FrameDetections:
    frame_idx: int
    timestamp_ms: int
    ball: Optional[BBox] = None
    rim: Optional[RimBox] = None
    players: List[BBox] = field(default_factory=list)
    poses: List[PoseKeypoints] = field(default_factory=list)


def _joint_angle_deg(
    a: Tuple[float, float], b: Tuple[float, float], c: Tuple[float, float]
) -> float:
    """Angle ABC in degrees."""
    v1 = (a[0] - b[0], a[1] - b[1])
    v2 = (c[0] - b[0], c[1] - b[1])
    n1 = math.hypot(*v1)
    n2 = math.hypot(*v2)
    if n1 < 1e-6 or n2 < 1e-6:
        return 0.0
    cos_val = max(-1.0, min(1.0, (v1[0] * v2[0] + v1[1] * v2[1]) / (n1 * n2)))
    return math.degrees(math.acos(cos_val))


def detect_pose_release_cue(
    poses: Sequence[PoseKeypoints],
    ball_center: Optional[Tuple[float, float]],
    *,
    max_wrist_ball_dist_px: float = 95.0,
    min_elbow_ext_deg: float = 135.0,
) -> Tuple[bool, Optional[Tuple[float, float]]]:
    """Check if any player shows shooting release posture near the basketball.

    Returns `(release_cue_detected, shooter_feet_px)`.
    """
    if ball_center is None:
        return (False, None)
    bx, by = ball_center
    for pose in poses:
        for sh, el, wr in (
            (pose.right_shoulder, pose.right_elbow, pose.right_wrist),
            (pose.left_shoulder, pose.left_elbow, pose.left_wrist),
        ):
            if sh is None or el is None or wr is None:
                continue
            # Image +y is downward -> wrist above shoulder means wr[1] < sh[1]
            wrist_above_shoulder = wr[1] < sh[1]
            elbow_deg = _joint_angle_deg(sh, el, wr)
            dist = math.hypot(wr[0] - bx, wr[1] - by)
            if wrist_above_shoulder and elbow_deg >= min_elbow_ext_deg and dist <= max_wrist_ball_dist_px:
                return (True, pose.feet_center)
    return (False, None)


class DetectorBackend(Protocol):
    def detect(self, frame_bgr, frame_idx: int, timestamp_ms: int) -> FrameDetections: ...


class OnnxRfDetrDetector:
    """Apache-2.0 RF-DETR ONNX Runtime detector (CoreML-accelerated on Apple Silicon)."""

    def __init__(
        self,
        model_path: str,
        *,
        class_map: Optional[Dict[int, str]] = None,
        conf_threshold: float = 0.35,
        input_size: int = 560,
    ) -> None:
        try:
            import onnxruntime as ort  # type: ignore
        except ImportError as exc:
            raise RuntimeError(
                "onnxruntime is required for OnnxRfDetrDetector. Install via `pip install onnxruntime`."
            ) from exc

        providers = []
        avail = ort.get_available_providers()
        if "CoreMLExecutionProvider" in avail:
            providers.append("CoreMLExecutionProvider")
        providers.append("CPUExecutionProvider")

        self.session = ort.InferenceSession(model_path, providers=providers)
        self.input_name = self.session.get_inputs()[0].name
        self.class_map = class_map or {0: "ball", 1: "rim", 2: "player"}
        self.conf_threshold = conf_threshold
        self.input_size = input_size

    def detect(self, frame_bgr, frame_idx: int, timestamp_ms: int) -> FrameDetections:
        import cv2  # type: ignore
        import numpy as np  # type: ignore

        h, w = frame_bgr.shape[:2]
        rgb = cv2.cvtColor(frame_bgr, cv2.COLOR_BGR2RGB)
        resized = cv2.resize(rgb, (self.input_size, self.input_size))
        blob = resized.astype(np.float32) / 255.0
        mean = np.array([0.485, 0.456, 0.406], dtype=np.float32)
        std = np.array([0.229, 0.224, 0.225], dtype=np.float32)
        blob = ((blob - mean) / std).transpose(2, 0, 1)[None, ...]

        outputs = self.session.run(None, {self.input_name: blob})
        # Supports standard [boxes, scores, labels] or [dets] ONNX export layouts
        boxes, scores, labels = outputs[0][0], outputs[1][0], outputs[2][0]

        best_ball: Optional[BBox] = None
        best_rim: Optional[RimBox] = None
        best_rim_conf = 0.0
        players: List[BBox] = []

        for box, score, cls_id in zip(boxes, scores, labels):
            conf = float(score)
            if conf < self.conf_threshold:
                continue
            label = self.class_map.get(int(cls_id))
            if not label:
                continue
            x1, y1, x2, y2 = [float(v) for v in box]
            # Handle normalized [0..1] boxes automatically
            if max(x2, y2) <= 1.5:
                x1, x2 = x1 * w, x2 * w
                y1, y2 = y1 * h, y2 * h
            else:
                sx, sy = w / self.input_size, h / self.input_size
                x1, x2, y1, y2 = x1 * sx, x2 * sx, y1 * sy, y2 * sy

            if label == "ball":
                if best_ball is None or conf > best_ball.confidence:
                    best_ball = BBox(x1, y1, x2, y2, conf, "ball")
            elif label == "rim":
                if conf > best_rim_conf:
                    best_rim_conf = conf
                    best_rim = RimBox(x1, y1, x2, y2)
            elif label == "player":
                players.append(BBox(x1, y1, x2, y2, conf, "player"))

        return FrameDetections(
            frame_idx=frame_idx,
            timestamp_ms=timestamp_ms,
            ball=best_ball,
            rim=best_rim,
            players=players,
        )


class OpenCVFallbackDetector:
    """Zero-model OpenCV orange-ball + motion detector for local smoke tests."""

    def __init__(self, rim_box: RimBox) -> None:
        self.rim_box = rim_box
        self._prev_gray = None

    def detect(self, frame_bgr, frame_idx: int, timestamp_ms: int) -> FrameDetections:
        import cv2  # type: ignore
        import numpy as np  # type: ignore

        hsv = cv2.cvtColor(frame_bgr, cv2.COLOR_BGR2HSV)
        # Standard indoor leather/composite basketball orange band
        mask = cv2.inRange(hsv, np.array([5, 90, 70]), np.array([22, 255, 255]))
        gray = cv2.cvtColor(frame_bgr, cv2.COLOR_BGR2GRAY)
        if self._prev_gray is not None:
            diff = cv2.absdiff(gray, self._prev_gray)
            _, motion = cv2.threshold(diff, 18, 255, cv2.THRESH_BINARY)
            mask = cv2.bitwise_and(mask, cv2.dilate(motion, None, iterations=2))
        self._prev_gray = gray

        contours, _ = cv2.findContours(mask, cv2.RETR_EXTERNAL, cv2.CHAIN_APPROX_SIMPLE)
        best_ball: Optional[BBox] = None
        best_score = 0.0
        for cnt in contours:
            area = cv2.contourArea(cnt)
            if area < 90 or area > 12000:
                continue
            perim = cv2.arcLength(cnt, True)
            if perim <= 0:
                continue
            circularity = (4.0 * math.pi * area) / (perim * perim)
            if circularity < 0.52:
                continue
            x, y, bw, bh = cv2.boundingRect(cnt)
            aspect = bw / max(1.0, float(bh))
            if not (0.65 <= aspect <= 1.45):
                continue
            score = min(0.85, circularity * 0.9)
            if score > best_score:
                best_score = score
                best_ball = BBox(float(x), float(y), float(x + bw), float(y + bh), score, "ball")

        return FrameDetections(
            frame_idx=frame_idx,
            timestamp_ms=timestamp_ms,
            ball=best_ball,
            rim=self.rim_box,
            players=[],
        )
