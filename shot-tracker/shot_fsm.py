"""Deterministic Basketball Shot Attempt Finite-State Machine (FSM).

Designed from first-principles projectile kinematics and single-camera basketball
occlusion physics:
  1. Anti-false-positive attempt trigger: upward release velocity and/or pose
     extension cue + parabolic arc fit (a > 0 gravity, apex above rim, approaching rim).
  2. Net-occlusion grace window: ball enters rim cylinder downward, disappears for
     a brief grace window inside/behind the net, then exits downward inside the net
     cylinder without a rim-top upward rebound -> MADE (high confidence).
  3. Rim-bounce / rattle state: pauses verdict during multi-bounce interactions;
     clean downward exit -> MADE (rattle-in); rebound outside cylinder -> MISSED;
     ambiguous multi-bounce / front-rim occlusion -> NEEDS_REVIEW with a 6–10s clip window.
  4. Putback / tip-in separation: separates offensive-rebound putbacks within a short
     window after a miss as distinct events with `is_putback=True`.
"""

from __future__ import annotations

import math
import uuid
from dataclasses import dataclass, field
from typing import Callable, Dict, List, Optional, Sequence, Tuple

from .homography import CourtCalibrator
from .schema import DEFAULT_MODEL_VERSION, RawModelShotOutput, ShotEventRecord


@dataclass(frozen=True)
class RimBox:
    x1: float
    y1: float
    x2: float
    y2: float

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


@dataclass
class BallObservation:
    """Single-frame ball observation in image pixel coordinates (origin top-left, +y down)."""

    frame_idx: int
    timestamp_ms: int
    x: Optional[float]  # None when occluded / undetected in this frame
    y: Optional[float]
    confidence: float = 0.9
    radius_px: float = 14.0
    pose_release_cue: bool = False
    shooter_feet_px: Optional[Tuple[float, float]] = None
    is_free_throw_cue: bool = False


@dataclass
class ShotFSMConfig:
    fps: float = 30.0
    camera_preset: str = "wing_45"
    model_version: str = DEFAULT_MODEL_VERSION
    # Release trigger thresholds (image +y is downward, so upward velocity is negative)
    min_upward_vy_px_s: float = 180.0
    min_putback_upward_vy_px_s: float = 95.0
    min_apex_above_rim_px: float = 18.0
    min_arc_points: int = 5
    min_arc_r2: float = 0.72
    # Rim & net cylinder geometry multipliers relative to rim width/height
    rim_entry_x_pad_ratio: float = 0.25
    rim_zone_x_pad_ratio: float = 0.85
    rim_zone_y_pad_ratio: float = 1.6
    net_exit_depth_ratio: float = 1.35
    net_cylinder_half_width_ratio: float = 0.65
    # Grace & timeout windows
    net_occlusion_grace_frames: int = 12
    rim_interaction_max_frames: int = 24
    max_flight_ms: int = 2800
    putback_window_ms: int = 2600
    putback_max_dist_rim_widths: float = 3.2
    # Review clip padding (produces 6–10s review window around shot)
    clip_pre_ms: int = 3500
    clip_post_ms: int = 4000
    high_conf_threshold: float = 0.82


def fit_parabola_y(points: Sequence[Tuple[float, float]]) -> Tuple[Optional[float], Optional[float], Optional[float], float]:
    """Fit y(t) = a*t^2 + b*t + c via least squares; returns (a, b, c, r2).

    In image coordinates (+y downward), gravity corresponds to a > 0.
    """
    n = len(points)
    if n < 3:
        return (None, None, None, 0.0)
    t0 = points[0][0]
    ts = [p[0] - t0 for p in points]
    ys = [p[1] for p in points]
    if max(ts) - min(ts) < 1e-4:
        return (None, None, None, 0.0)

    s0 = float(n)
    s1 = sum(ts)
    s2 = sum(t * t for t in ts)
    s3 = sum(t * t * t for t in ts)
    s4 = sum(t * t * t * t for t in ts)
    sy0 = sum(ys)
    sy1 = sum(t * y for t, y in zip(ts, ys))
    sy2 = sum(t * t * y for t, y in zip(ts, ys))

    # Solve 3x3 normal equations for [c, b, a]
    m = [
        [s0, s1, s2, sy0],
        [s1, s2, s3, sy1],
        [s2, s3, s4, sy2],
    ]
    for col in range(3):
        pivot = max(range(col, 3), key=lambda r: abs(m[r][col]))
        if abs(m[pivot][col]) < 1e-12:
            return (None, None, None, 0.0)
        m[col], m[pivot] = m[pivot], m[col]
        pv = m[col][col]
        for j in range(col, 4):
            m[col][j] /= pv
        for r in range(3):
            if r == col:
                continue
            f = m[r][col]
            for j in range(col, 4):
                m[r][j] -= f * m[col][j]

    c, b, a = m[0][3], m[1][3], m[2][3]
    mean_y = sy0 / s0
    ss_tot = sum((y - mean_y) ** 2 for y in ys)
    ss_res = sum((y - (a * t * t + b * t + c)) ** 2 for t, y in zip(ts, ys))
    r2 = 1.0 - (ss_res / ss_tot) if ss_tot > 1e-9 else 0.0
    return (a, b, c, max(0.0, min(1.0, r2)))


@dataclass
class _ActiveAttempt:
    start_frame: int
    start_ms: int
    release_px: Tuple[float, float]
    shooter_feet_px: Optional[Tuple[float, float]]
    release_vy_px_s: float
    is_putback: bool
    is_free_throw_cue: bool
    state: str = "ATTEMPT_STARTED"
    state_trace: List[str] = field(default_factory=lambda: ["ATTEMPT_STARTED"])
    points: List[Tuple[float, float, float]] = field(default_factory=list)  # (t_sec, x, y)
    apex_y: float = 1e9
    entered_rim_top: bool = False
    rim_entry_frame: Optional[int] = None
    rim_entry_vel: Optional[Tuple[float, float]] = None
    net_occluded_frames: int = 0
    rim_bounces: int = 0
    last_vy: float = 0.0
    rim_interaction_frames: int = 0
    ambiguous_rim_contact: bool = False
    max_rim_top_rebound_y: Optional[float] = None
    last_visible: Optional[Tuple[float, float, float]] = None  # (t_sec, x, y)

    def transition(self, next_state: str) -> None:
        if self.state != next_state:
            self.state = next_state
            self.state_trace.append(next_state)


class ShotAttemptFSM:
    """Deterministic frame-by-frame shot detector and outcome evaluator."""

    def __init__(
        self,
        rim: RimBox,
        config: Optional[ShotFSMConfig] = None,
        calibrator: Optional[CourtCalibrator] = None,
        attribution_fn: Optional[Callable[[int, Tuple[float, float]], Tuple[str, str, float, Optional[str]]]] = None,
    ) -> None:
        self.rim = rim
        self.cfg = config or ShotFSMConfig()
        self.calibrator = calibrator
        self.attribution_fn = attribution_fn

        self._active: Optional[_ActiveAttempt] = None
        self._prev_vis: Optional[BallObservation] = None
        self._last_miss_ms: Optional[int] = None
        self._events: List[ShotEventRecord] = []
        self._cooldown_until_ms: int = -1

    @property
    def events(self) -> List[ShotEventRecord]:
        return list(self._events)

    def _in_rim_entry_x(self, x: float) -> bool:
        pad = self.rim.width * self.cfg.rim_entry_x_pad_ratio
        return (self.rim.x1 - pad) <= x <= (self.rim.x2 + pad)

    def _in_net_cylinder_x(self, x: float) -> bool:
        half = self.rim.width * self.cfg.net_cylinder_half_width_ratio
        return abs(x - self.rim.cx) <= half

    def _in_rim_zone(self, x: float, y: float) -> bool:
        x_pad = self.rim.width * self.cfg.rim_zone_x_pad_ratio
        y_pad = self.rim.height * self.cfg.rim_zone_y_pad_ratio + self.rim.width * 0.45
        return (
            (self.rim.x1 - x_pad) <= x <= (self.rim.x2 + x_pad)
            and (self.rim.y1 - y_pad) <= y <= (self.rim.y2 + self.rim.width * 1.4)
        )

    def _below_net_exit(self, y: float) -> bool:
        return y >= self.rim.y2 + self.rim.width * self.cfg.net_exit_depth_ratio

    def _is_approaching_rim(self, att: _ActiveAttempt) -> bool:
        if len(att.points) < 3:
            return False
        x_start = att.points[0][1]
        x_end = att.points[-1][1]
        dist_start = abs(x_start - self.rim.cx)
        dist_end = abs(x_end - self.rim.cx)
        # Either ball moved significantly closer to rim x, or was released close to rim (paint/putback)
        return (dist_end <= dist_start - self.rim.width * 0.25) or (dist_end <= self.rim.width * 2.2)

    def _verify_arc(self, att: _ActiveAttempt) -> Tuple[bool, float, Optional[float]]:
        """Verify parabolic gravity flight toward rim; returns (valid, r2, entry_angle_deg)."""
        # Use pre-rim flight segment up to rim entry if available
        flight_pts = [(t, y) for t, _, y in att.points]
        if len(flight_pts) < self.cfg.min_arc_points and not att.is_putback:
            return (False, 0.0, None)
        if att.is_putback and len(flight_pts) >= 3:
            a, b, _, r2 = fit_parabola_y(flight_pts)
            # Putbacks can have short quick arcs; require apex near/above rim top
            apex_ok = att.apex_y <= self.rim.y1 - 4.0
            return (apex_ok and self._is_approaching_rim(att), r2, self._compute_entry_angle(att))

        a, b, _, r2 = fit_parabola_y(flight_pts)
        if a is None or a <= 20.0:  # Must curve downward under gravity (+y down)
            return (False, r2, None)
        if r2 < self.cfg.min_arc_r2:
            return (False, r2, None)
        if att.apex_y > self.rim.y1 - self.cfg.min_apex_above_rim_px:
            return (False, r2, None)
        if not self._is_approaching_rim(att):
            return (False, r2, None)
        return (True, r2, self._compute_entry_angle(att))

    def _compute_entry_angle(self, att: _ActiveAttempt) -> Optional[float]:
        if att.rim_entry_vel is not None:
            vx, vy = att.rim_entry_vel
            if vy > 1.0:
                return round(math.degrees(math.atan2(vy, max(abs(vx), 1e-3))), 1)
        if len(att.points) >= 2:
            t1, x1, y1 = att.points[-2]
            t2, x2, y2 = att.points[-1]
            dt = max(1e-3, t2 - t1)
            vx, vy = (x2 - x1) / dt, (y2 - y1) / dt
            if vy > 1.0:
                return round(math.degrees(math.atan2(vy, max(abs(vx), 1e-3))), 1)
        return None

    def _finalize(
        self,
        att: _ActiveAttempt,
        outcome: str,
        confidence: float,
        end_ms: int,
        *,
        r2: Optional[float] = None,
        entry_angle: Optional[float] = None,
        review_reason: Optional[str] = None,
    ) -> ShotEventRecord:
        verdict_state = {
            "made": "VERDICT_MAKE",
            "missed": "VERDICT_MISS",
            "needs_review": "VERDICT_NEEDS_REVIEW",
        }[outcome]
        att.transition(verdict_state)

        # Downgrade handheld_pan borderline decisions to needs_review instead of guessing
        if self.cfg.camera_preset == "handheld_pan" and outcome in ("made", "missed") and confidence < 0.78:
            outcome = "needs_review"
            review_reason = review_reason or "camera_pan_blur"
            att.transition("VERDICT_NEEDS_REVIEW")

        # Map release point (prefer shooter feet if available, else release point)
        anchor_px = att.shooter_feet_px or att.release_px
        if self.calibrator is not None:
            cx, cy, dist_ft, zone, shot_type = self.calibrator.map_release(
                anchor_px, is_free_throw_cue=att.is_free_throw_cue
            )
        else:
            cx, cy, dist_ft = None, None, None
            zone = "free_throw" if att.is_free_throw_cue else ("paint" if att.is_putback else "unknown")
            shot_type = "FT" if att.is_free_throw_cue else "2PT"

        # Attribution at release frame
        if self.attribution_fn is not None:
            athlete_id, attr_method, attr_conf, jersey = self.attribution_fn(att.start_frame, att.release_px)
        else:
            athlete_id, attr_method, attr_conf, jersey = ("team_or_unassigned", "unassigned", 0.0, None)

        clip_start_ms = max(0, att.start_ms - self.cfg.clip_pre_ms)
        clip_end_ms = max(clip_start_ms + 6000, end_ms + self.cfg.clip_post_ms)
        # Keep review clips cleanly in the 6–10s window around the attempt
        if clip_end_ms - clip_start_ms > 10000:
            clip_end_ms = clip_start_ms + 10000

        arc_peak_px = round(max(0.0, self.rim.y1 - att.apex_y), 2) if att.apex_y < 1e8 else None
        conf_clamped = round(max(0.0, min(1.0, confidence)), 3)

        raw = RawModelShotOutput(
            fsm_state_trace=list(att.state_trace),
            model_outcome=outcome,
            model_confidence=conf_clamped,
            model_version=self.cfg.model_version,
            net_occluded_frames=att.net_occluded_frames,
            rim_bounces=att.rim_bounces,
            release_velocity_px_s=round(abs(att.release_vy_px_s), 1),
            arc_fit_r2=round(r2, 3) if r2 is not None else None,
            attribution_method=attr_method,
            attribution_confidence=round(attr_conf, 3),
            detected_jersey=jersey,
            is_putback=att.is_putback,
            review_reason=review_reason,
        )
        ev = ShotEventRecord(
            event_uid=f"shot-{uuid.uuid4().hex[:12]}",
            athlete_id=athlete_id,
            timestamp_ms=att.start_ms,
            court_x=cx,
            court_y=cy,
            distance_ft=dist_ft,
            zone=zone,
            shot_type=shot_type,
            outcome=outcome,
            confidence=conf_clamped,
            arc_peak_px=arc_peak_px,
            entry_angle_deg=entry_angle,
            clip_start_ms=clip_start_ms,
            clip_end_ms=clip_end_ms,
            source="ai",
            is_putback=att.is_putback,
            review_reason=review_reason,
            raw_model_output=raw,
        )
        self._events.append(ev)
        if outcome == "missed":
            self._last_miss_ms = end_ms
        elif outcome == "made":
            self._last_miss_ms = None
        # Allow immediate putback detection after a miss; brief cooldown after a make
        self._cooldown_until_ms = end_ms + (150 if outcome == "missed" else 450)
        self._active = None
        return ev

    def update(self, obs: BallObservation) -> Optional[ShotEventRecord]:
        """Process one frame observation; returns a finalized ShotEventRecord if a shot resolved."""
        t_sec = obs.timestamp_ms / 1000.0
        has_ball = obs.x is not None and obs.y is not None

        # 1. If IDLE, watch for a valid shot release trigger
        if self._active is None:
            if not has_ball:
                return None
            prev = self._prev_vis
            self._prev_vis = obs
            if prev is None or prev.x is None or prev.y is None:
                return None
            if obs.timestamp_ms < self._cooldown_until_ms:
                return None
            dt = (obs.timestamp_ms - prev.timestamp_ms) / 1000.0
            if dt <= 0 or dt > 0.35:
                return None

            vy = (obs.y - prev.y) / dt  # Negative = moving upward
            dist_to_rim = math.hypot(obs.x - self.rim.cx, obs.y - self.rim.cy)
            in_putback_window = (
                self._last_miss_ms is not None
                and (obs.timestamp_ms - self._last_miss_ms) <= self.cfg.putback_window_ms
                and dist_to_rim <= self.rim.width * self.cfg.putback_max_dist_rim_widths
            )

            upward_thresh = (
                self.cfg.min_putback_upward_vy_px_s if in_putback_window else self.cfg.min_upward_vy_px_s
            )
            if vy <= -upward_thresh or (obs.pose_release_cue and vy <= -upward_thresh * 0.6):
                att = _ActiveAttempt(
                    start_frame=prev.frame_idx,
                    start_ms=prev.timestamp_ms,
                    release_px=(prev.x, prev.y),
                    shooter_feet_px=obs.shooter_feet_px or prev.shooter_feet_px,
                    release_vy_px_s=vy,
                    is_putback=in_putback_window,
                    is_free_throw_cue=obs.is_free_throw_cue and not in_putback_window,
                )
                att.points.append((prev.timestamp_ms / 1000.0, prev.x, prev.y))
                att.points.append((t_sec, obs.x, obs.y))
                att.apex_y = min(prev.y, obs.y)
                att.last_vy = vy
                att.last_visible = (t_sec, obs.x, obs.y)
                self._active = att
            return None

        # 2. Active attempt state machine
        att = self._active

        # Timeout check for runaway non-shot flight
        if (obs.timestamp_ms - att.start_ms) > self.cfg.max_flight_ms:
            if att.entered_rim_top or att.rim_interaction_frames > 0:
                _, r2, angle = self._verify_arc(att)
                return self._finalize(
                    att,
                    "needs_review",
                    0.48,
                    obs.timestamp_ms,
                    r2=r2,
                    entry_angle=angle,
                    review_reason="net_occlusion_timeout",
                )
            # Never approached rim -> discard false alarm (e.g., high lob pass)
            self._active = None
            return None

        # Handle occluded / missing ball frame
        if not has_ball:
            if att.state in ("RIM_INTERACTION", "NET_OCCLUDED") or att.entered_rim_top:
                att.transition("NET_OCCLUDED")
                att.net_occluded_frames += 1
                if att.net_occluded_frames > self.cfg.net_occlusion_grace_frames:
                    _, r2, angle = self._verify_arc(att)
                    return self._finalize(
                        att,
                        "needs_review",
                        0.52,
                        obs.timestamp_ms,
                        r2=r2,
                        entry_angle=angle,
                        review_reason="net_occlusion_timeout",
                    )
            return None

        # Visible ball frame during active attempt
        assert obs.x is not None and obs.y is not None
        self._prev_vis = obs
        prev_t, prev_x, prev_y = att.last_visible or (t_sec, obs.x, obs.y)
        dt = max(1e-3, t_sec - prev_t)
        vx = (obs.x - prev_x) / dt
        vy = (obs.y - prev_y) / dt

        if att.state in ("ATTEMPT_STARTED", "IN_FLIGHT"):
            att.points.append((t_sec, obs.x, obs.y))
        att.apex_y = min(att.apex_y, obs.y)
        att.last_visible = (t_sec, obs.x, obs.y)

        # Promote ATTEMPT_STARTED -> IN_FLIGHT once we have >= 3 frames
        if att.state == "ATTEMPT_STARTED" and len(att.points) >= 3:
            att.transition("IN_FLIGHT")

        # Early false-positive rejection: ball dropped far below release without ever rising above rim
        if att.state == "IN_FLIGHT" and vy > 120.0 and obs.y > self.rim.y2 + self.rim.width * 2.0:
            if att.apex_y > self.rim.y1 - self.cfg.min_apex_above_rim_px and not att.is_putback:
                # Pass / dribble / pump fake that never reached rim height
                self._active = None
                return None

        # Check rim-plane downward entry
        crossed_rim_plane_down = (
            prev_y <= self.rim.y1 + self.rim.height * 0.6
            and obs.y >= self.rim.y1 - self.rim.height * 0.2
            and vy > 0
            and self._in_rim_entry_x(obs.x)
        )
        if crossed_rim_plane_down and not att.entered_rim_top:
            arc_ok, r2, angle = self._verify_arc(att)
            if not arc_ok:
                # Not a valid parabolic shot arc (e.g., pass across background)
                self._active = None
                return None
            att.entered_rim_top = True
            att.rim_entry_frame = obs.frame_idx
            att.rim_entry_vel = (vx, vy)
            att.transition("RIM_INTERACTION")

        # Also enter RIM_INTERACTION if ball strikes front/back rim near rim zone while descending
        if att.state == "IN_FLIGHT" and self._in_rim_zone(obs.x, obs.y) and (
            (att.last_vy > 40.0 and vy < -40.0)  # sudden upward bounce off rim
            or (obs.y >= self.rim.y1 and att.apex_y <= self.rim.y1 - (4.0 if att.is_putback else self.cfg.min_apex_above_rim_px))
        ):
            arc_ok, _, _ = self._verify_arc(att)
            if arc_ok:
                att.rim_entry_vel = att.rim_entry_vel or (vx, max(vy, att.last_vy))
                att.transition("RIM_INTERACTION")

        # Process RIM_INTERACTION and NET_OCCLUDED states
        if att.state in ("RIM_INTERACTION", "NET_OCCLUDED"):
            att.rim_interaction_frames += 1

            # Detect bounce / rattle (vertical velocity flip near rim plane)
            near_rim_plane = (self.rim.y1 - self.rim.width * 1.1) <= obs.y <= (self.rim.y2 + self.rim.width * 0.6)
            if near_rim_plane and att.last_vy > 35.0 and vy < -35.0:
                att.rim_bounces += 1
                att.max_rim_top_rebound_y = min(att.max_rim_top_rebound_y or obs.y, obs.y)

            # Track upward rebound above rim top
            if obs.y < self.rim.y1 - self.rim.height * 0.8 and vy < -45.0:
                att.max_rim_top_rebound_y = min(att.max_rim_top_rebound_y or obs.y, obs.y)

            # CASE A: Clean downward exit through the net cylinder below rim
            if self._below_net_exit(obs.y) and vy > 30.0 and self._in_net_cylinder_x(obs.x):
                _, r2, angle = self._verify_arc(att)
                if att.rim_bounces == 0:
                    # Pure swish or net-occluded swish!
                    conf = 0.94 if att.net_occluded_frames == 0 else max(0.84, 0.92 - 0.008 * att.net_occluded_frames)
                    return self._finalize(att, "made", conf, obs.timestamp_ms, r2=r2, entry_angle=angle)
                if att.rim_bounces == 1:
                    # Single rim bounce -> clean drop through net cylinder (rattle-in)
                    conf = 0.82 if att.entered_rim_top else 0.74
                    return self._finalize(att, "made", conf, obs.timestamp_ms, r2=r2, entry_angle=angle)
                # Multi-bounce rattle (>= 2 bounces): flag for 1-tap review if off-center or high drift
                if abs(obs.x - self.rim.cx) > self.rim.width * 0.42:
                    return self._finalize(
                        att,
                        "needs_review",
                        0.61,
                        obs.timestamp_ms,
                        r2=r2,
                        entry_angle=angle,
                        review_reason="rattle_ambiguity",
                    )
                return self._finalize(att, "made", 0.76, obs.timestamp_ms, r2=r2, entry_angle=angle)

            # CASE B: Clear miss — ball exits well outside net cylinder horizontally or rebounds high away from rim
            horiz_dist = abs(obs.x - self.rim.cx)
            bounced_away = (
                horiz_dist > self.rim.width * 1.15
                and (obs.y >= self.rim.y2 or vy < -60.0 or att.rim_bounces >= 1)
            )
            front_rim_drop_outside = (
                self._below_net_exit(obs.y)
                and not self._in_net_cylinder_x(obs.x)
            )
            if bounced_away or front_rim_drop_outside:
                _, r2, angle = self._verify_arc(att)
                # Single-camera front-rim ambiguity check: if bounced multiple times right in front of rim
                if att.rim_bounces >= 2 and horiz_dist <= self.rim.width * 1.35:
                    return self._finalize(
                        att,
                        "needs_review",
                        0.55,
                        obs.timestamp_ms,
                        r2=r2,
                        entry_angle=angle,
                        review_reason="multi_bounce",
                    )
                conf = 0.90 if horiz_dist > self.rim.width * 1.4 else 0.83
                return self._finalize(att, "missed", conf, obs.timestamp_ms, r2=r2, entry_angle=angle)

            # CASE C: Prolonged rim rattle / occlusion without decisive exit -> needs_review
            if att.rim_interaction_frames >= self.cfg.rim_interaction_max_frames:
                _, r2, angle = self._verify_arc(att)
                reason = "rattle_ambiguity" if att.rim_bounces >= 1 else "front_rim_occlusion"
                return self._finalize(
                    att,
                    "needs_review",
                    0.50,
                    obs.timestamp_ms,
                    r2=r2,
                    entry_angle=angle,
                    review_reason=reason,
                )

        att.last_vy = vy
        return None

    def flush(self, final_timestamp_ms: int) -> Optional[ShotEventRecord]:
        """Resolve any dangling attempt at end-of-clip (flags as needs_review if mid-rim)."""
        if self._active is None:
            return None
        att = self._active
        if att.entered_rim_top or att.state in ("RIM_INTERACTION", "NET_OCCLUDED"):
            _, r2, angle = self._verify_arc(att)
            return self._finalize(
                att,
                "needs_review",
                0.45,
                final_timestamp_ms,
                r2=r2,
                entry_angle=angle,
                review_reason="front_rim_occlusion",
            )
        self._active = None
        return None
