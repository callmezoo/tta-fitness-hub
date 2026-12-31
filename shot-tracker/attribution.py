"""Targeted multi-shooter attribution around release frames.

Avoids full-video SAM 2 overhead by running jersey/appearance matching ONLY on
the release frame window for players near the basketball. Explicitly falls back
to `team_or_unassigned` whenever attribution confidence is ambiguous so stats
are never silently misassigned to the wrong athlete.
"""

from __future__ import annotations

import math
from dataclasses import dataclass
from typing import Callable, Dict, List, Optional, Sequence, Tuple

from .detector import BBox

UNASSIGNED_ATHLETE_ID = "team_or_unassigned"


@dataclass(frozen=True)
class RosterMember:
    athlete_id: str
    full_name: str
    jersey_number: Optional[str] = None
    jersey_color_hint: Optional[str] = None  # e.g. "black", "gold", "white"


@dataclass
class AttributionResult:
    athlete_id: str
    method: str  # "single_athlete" | "jersey_ocr" | "proximity" | "unassigned"
    confidence: float
    detected_jersey: Optional[str] = None
    shooter_feet_px: Optional[Tuple[float, float]] = None


class ShooterAttributor:
    """Assigns `shooter_id` at release using roster + jersey OCR + spatial proximity."""

    def __init__(
        self,
        roster: Sequence[RosterMember],
        *,
        jersey_ocr_fn: Optional[Callable[[BBox, int], Tuple[Optional[str], float]]] = None,
        max_release_dist_px: float = 210.0,
        min_ocr_confidence: float = 0.65,
        ambiguity_ratio: float = 1.25,
    ) -> None:
        self.roster = list(roster)
        self.by_jersey: Dict[str, RosterMember] = {
            m.jersey_number.strip(): m
            for m in self.roster
            if m.jersey_number and m.jersey_number.strip()
        }
        self.jersey_ocr_fn = jersey_ocr_fn
        self.max_release_dist_px = max_release_dist_px
        self.min_ocr_confidence = min_ocr_confidence
        self.ambiguity_ratio = ambiguity_ratio

    def attribute(
        self,
        frame_idx: int,
        release_px: Tuple[float, float],
        players: Sequence[BBox],
        *,
        track_jersey_cache: Optional[Dict[int, Tuple[str, float]]] = None,
    ) -> AttributionResult:
        # Solo workout fast-path: exactly 1 athlete in session roster
        if len(self.roster) == 1:
            feet = self._nearest_player_feet(release_px, players)
            return AttributionResult(
                athlete_id=self.roster[0].athlete_id,
                method="single_athlete",
                confidence=0.95,
                detected_jersey=self.roster[0].jersey_number,
                shooter_feet_px=feet,
            )

        if not players:
            return AttributionResult(UNASSIGNED_ATHLETE_ID, "unassigned", 0.0)

        # Rank players by distance from upper-body/shooting-pocket to ball release
        scored: List[Tuple[float, BBox]] = []
        rx, ry = release_px
        for p in players:
            pocket_x = p.cx
            pocket_y = p.y1 + p.height * 0.28
            d = math.hypot(pocket_x - rx, pocket_y - ry)
            scored.append((d, p))
        scored.sort(key=lambda item: item[0])

        nearest_dist, nearest_box = scored[0]
        if nearest_dist > self.max_release_dist_px:
            return AttributionResult(UNASSIGNED_ATHLETE_ID, "unassigned", 0.0)

        # Check if a second player is too close (crowded release -> require jersey OCR)
        crowded = len(scored) >= 2 and scored[1][0] <= nearest_dist * self.ambiguity_ratio

        # 1. Targeted jersey OCR on the nearest shooter box ONLY (or cached track ID)
        jersey_str: Optional[str] = None
        ocr_conf = 0.0
        if track_jersey_cache and nearest_box.track_id in track_jersey_cache:
            jersey_str, ocr_conf = track_jersey_cache[nearest_box.track_id]
        elif self.jersey_ocr_fn is not None:
            jersey_str, ocr_conf = self.jersey_ocr_fn(nearest_box, frame_idx)
            if track_jersey_cache is not None and nearest_box.track_id is not None and jersey_str:
                track_jersey_cache[nearest_box.track_id] = (jersey_str, ocr_conf)

        if jersey_str and ocr_conf >= self.min_ocr_confidence:
            matched = self.by_jersey.get(jersey_str.strip())
            if matched is not None:
                return AttributionResult(
                    athlete_id=matched.athlete_id,
                    method="jersey_ocr",
                    confidence=round(min(0.98, ocr_conf), 3),
                    detected_jersey=jersey_str.strip(),
                    shooter_feet_px=nearest_box.bottom_center,
                )

        # 2. If crowded or multi-athlete roster without a confirmed jersey -> DO NOT GUESS
        if crowded or len(self.roster) > 1:
            return AttributionResult(
                athlete_id=UNASSIGNED_ATHLETE_ID,
                method="unassigned",
                confidence=0.0,
                detected_jersey=jersey_str,
                shooter_feet_px=nearest_box.bottom_center,
            )

        return AttributionResult(
            athlete_id=UNASSIGNED_ATHLETE_ID,
            method="unassigned",
            confidence=0.0,
            shooter_feet_px=nearest_box.bottom_center,
        )

    def _nearest_player_feet(
        self, release_px: Tuple[float, float], players: Sequence[BBox]
    ) -> Optional[Tuple[float, float]]:
        if not players:
            return None
        rx, ry = release_px
        nearest = min(players, key=lambda p: math.hypot(p.cx - rx, (p.y1 + p.height * 0.28) - ry))
        return nearest.bottom_center
