"""Court keypoint homography and shot zone classification.

Pure-Python 8-DOF DLT homography solver (compatible with OpenCV 4-point anchors)
mapping image pixels `(x, y)` into canonical half-court feet coordinates:
  - Baseline: y = 0.0 ft
  - Hoop center: (0.0, 5.25) ft
  - Sidelines: x = -25.0 .. +25.0 ft
  - Paint: |x| <= 8.0 ft, y <= 19.0 ft
  - Free-throw line: y = 19.0 ft (circle center at (0, 19.0))
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import List, Optional, Sequence, Tuple

HOOP_X_FT = 0.0
HOOP_Y_FT = 5.25
PAINT_HALF_WIDTH_FT = 8.0
FT_LINE_Y_FT = 19.0
CORNER_Y_BREAK_FT = 14.0

# Canonical 4-point half-court anchors (feet) used by the browser 4-point calibrator:
#   1. Left baseline paint block (-8, 0)
#   2. Right baseline paint block (+8, 0)
#   3. Right free-throw elbow (+8, 19)
#   4. Left free-throw elbow (-8, 19)
CANONICAL_PAINT_ANCHORS_FT: Tuple[Tuple[float, float], ...] = (
    (-8.0, 0.0),
    (8.0, 0.0),
    (8.0, 19.0),
    (-8.0, 19.0),
)


def _solve_linear_system(a: List[List[float]], b: List[float]) -> List[float]:
    """Solve Ax = b using Gaussian elimination with partial pivoting."""
    n = len(b)
    m = [row[:] + [b[i]] for i, row in enumerate(a)]
    for col in range(n):
        pivot = max(range(col, n), key=lambda r: abs(m[r][col]))
        if abs(m[pivot][col]) < 1e-12:
            raise ValueError("Degenerate calibration points: anchors must not be collinear.")
        m[col], m[pivot] = m[pivot], m[col]
        piv_val = m[col][col]
        for j in range(col, n + 1):
            m[col][j] /= piv_val
        for r in range(n):
            if r == col:
                continue
            factor = m[r][col]
            for j in range(col, n + 1):
                m[r][j] -= factor * m[col][j]
    return [m[i][n] for i in range(n)]


def compute_homography(
    image_points: Sequence[Tuple[float, float]],
    court_points_ft: Sequence[Tuple[float, float]] = CANONICAL_PAINT_ANCHORS_FT,
) -> List[float]:
    """Compute a 3x3 row-major homography mapping image (x, y) -> court (X, Y) ft."""
    if len(image_points) != 4 or len(court_points_ft) != 4:
        raise ValueError("Exactly 4 anchor point pairs are required for homography.")

    a: List[List[float]] = []
    b: List[float] = []
    for (x, y), (u, v) in zip(image_points, court_points_ft):
        a.append([x, y, 1.0, 0.0, 0.0, 0.0, -u * x, -u * y])
        b.append(u)
        a.append([0.0, 0.0, 0.0, x, y, 1.0, -v * x, -v * y])
        b.append(v)

    h = _solve_linear_system(a, b)
    return [h[0], h[1], h[2], h[3], h[4], h[5], h[6], h[7], 1.0]


def project_point(h: Sequence[float], x: float, y: float) -> Tuple[float, float]:
    """Project an image pixel (x, y) through a 3x3 row-major homography into court feet."""
    if len(h) != 9:
        raise ValueError("Homography matrix must have 9 entries.")
    denom = h[6] * x + h[7] * y + h[8]
    if abs(denom) < 1e-9:
        raise ValueError("Point projects to infinity.")
    cx = (h[0] * x + h[1] * y + h[2]) / denom
    cy = (h[3] * x + h[4] * y + h[5]) / denom
    return (round(cx, 2), round(cy, 2))


def classify_zone(
    court_x: Optional[float],
    court_y: Optional[float],
    *,
    three_pt_arc_ft: float = 19.75,
    corner_3_x_ft: float = 19.75,
    is_free_throw_cue: bool = False,
) -> Tuple[str, str, Optional[float]]:
    """Classify canonical half-court (x, y) ft into (zone, shot_type, distance_ft).

    Defaults to NFHS/High-School 3PT arc (19.75 ft); pass `three_pt_arc_ft=23.75, corner_3_x_ft=22.0`
    for NBA/pro spacing or `22.15, 21.65` for NCAA spacing.
    """
    if court_x is None or court_y is None:
        return ("free_throw", "FT", 15.0) if is_free_throw_cue else ("unknown", "2PT", None)

    dx = court_x - HOOP_X_FT
    dy = court_y - HOOP_Y_FT
    dist = round(math.hypot(dx, dy), 2)

    if is_free_throw_cue or (abs(court_x) <= 2.0 and abs(court_y - FT_LINE_Y_FT) <= 1.25):
        if is_free_throw_cue:
            return ("free_throw", "FT", dist)

    # Check 3-point territory first (corner 3 or arc 3)
    in_corner_y = court_y <= CORNER_Y_BREAK_FT
    is_three = (in_corner_y and abs(court_x) >= corner_3_x_ft) or (not in_corner_y and dist >= three_pt_arc_ft)

    if is_three:
        if in_corner_y:
            return ("corner_3", "3PT", dist)
        angle_from_center = abs(math.degrees(math.atan2(dx, max(dy, 0.1))))
        if angle_from_center <= 24.0:
            return ("top_3", "3PT", dist)
        return ("wing_3", "3PT", dist)

    # Inside the arc: paint vs midrange
    if abs(court_x) <= PAINT_HALF_WIDTH_FT and 0.0 <= court_y <= FT_LINE_Y_FT:
        return ("paint", "2PT", dist)

    return ("midrange", "2PT", dist)


@dataclass
class CourtCalibrator:
    """Holds rim anchor and optional 4-point court homography for zone projection."""

    camera_preset: str
    frame_width: int
    frame_height: int
    rim_box: Tuple[float, float, float, float]
    homography_matrix: Optional[List[float]] = None
    image_points: Optional[List[Tuple[float, float]]] = None
    court_points_ft: Optional[List[Tuple[float, float]]] = None
    method: str = "auto"
    three_pt_arc_ft: float = 19.75
    corner_3_x_ft: float = 19.75

    @classmethod
    def from_manual_4pt(
        cls,
        *,
        camera_preset: str,
        frame_width: int,
        frame_height: int,
        rim_box: Tuple[float, float, float, float],
        image_points: Sequence[Tuple[float, float]],
        court_points_ft: Sequence[Tuple[float, float]] = CANONICAL_PAINT_ANCHORS_FT,
        three_pt_arc_ft: float = 19.75,
        corner_3_x_ft: float = 19.75,
    ) -> "CourtCalibrator":
        h = compute_homography(image_points, court_points_ft)
        return cls(
            camera_preset=camera_preset,
            frame_width=frame_width,
            frame_height=frame_height,
            rim_box=rim_box,
            homography_matrix=h,
            image_points=[(float(x), float(y)) for x, y in image_points],
            court_points_ft=[(float(u), float(v)) for u, v in court_points_ft],
            method="manual_4pt",
            three_pt_arc_ft=three_pt_arc_ft,
            corner_3_x_ft=corner_3_x_ft,
        )

    def map_release(
        self,
        release_px: Optional[Tuple[float, float]],
        *,
        is_free_throw_cue: bool = False,
    ) -> Tuple[Optional[float], Optional[float], Optional[float], str, str]:
        if release_px is None or self.homography_matrix is None:
            zone, shot_type, dist = classify_zone(None, None, is_free_throw_cue=is_free_throw_cue)
            return (None, None, dist, zone, shot_type)
        cx, cy = project_point(self.homography_matrix, release_px[0], release_px[1])
        # Clamp wild perspective outliers to half-court bounds
        cx = max(-25.0, min(25.0, cx))
        cy = max(0.0, min(47.0, cy))
        zone, shot_type, dist = classify_zone(
            cx,
            cy,
            three_pt_arc_ft=self.three_pt_arc_ft,
            corner_3_x_ft=self.corner_3_x_ft,
            is_free_throw_cue=is_free_throw_cue,
        )
        return (cx, cy, dist, zone, shot_type)

    def to_dict(self) -> dict:
        x1, y1, x2, y2 = self.rim_box
        out = {
            "method": self.method,
            "camera_preset": self.camera_preset,
            "frame_width": self.frame_width,
            "frame_height": self.frame_height,
            "rim_box": {"x1": x1, "y1": y1, "x2": x2, "y2": y2},
        }
        if self.image_points:
            out["image_points"] = [{"x": x, "y": y} for x, y in self.image_points]
        if self.court_points_ft:
            out["court_points_ft"] = [{"x": u, "y": v} for u, v in self.court_points_ft]
        if self.homography_matrix:
            out["homography_matrix"] = [round(v, 8) for v in self.homography_matrix]
        return out
