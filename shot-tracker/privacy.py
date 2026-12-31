"""Youth-safe privacy redaction utilities (face blur, background blur, local-only mode).

Enforces TTA Fitness Hub youth guardrails:
  - Default `local_only` mode extracts JSON/CSV telemetry locally on MacBook Air
    and never uploads raw video.
  - Optional `blurred_clip` mode applies Gaussian blur to player head regions
    and non-court background before exporting short review snippets.
"""

from __future__ import annotations

from typing import Optional, Sequence, Tuple

from .detector import BBox


def blur_player_heads_bgr(
    frame_bgr,
    players: Sequence[BBox],
    *,
    head_height_ratio: float = 0.22,
    kernel_size: int = 31,
):
    """Apply Gaussian blur to the upper head region of every detected player."""
    import cv2  # type: ignore

    out = frame_bgr.copy()
    h, w = out.shape[:2]
    k = kernel_size if kernel_size % 2 == 1 else kernel_size + 1

    for box in players:
        x1 = max(0, int(box.x1))
        x2 = min(w, int(box.x2))
        y1 = max(0, int(box.y1))
        y2 = min(h, int(box.y1 + box.height * head_height_ratio))
        if x2 - x1 < 4 or y2 - y1 < 4:
            continue
        roi = out[y1:y2, x1:x2]
        out[y1:y2, x1:x2] = cv2.GaussianBlur(roi, (k, k), 0)
    return out


def blur_background_outside_roi(
    frame_bgr,
    court_roi: Tuple[int, int, int, int],
    *,
    kernel_size: int = 41,
):
    """Keep the calibrated court/rim ROI sharp while blurring spectator/gym backgrounds."""
    import cv2  # type: ignore

    h, w = frame_bgr.shape[:2]
    k = kernel_size if kernel_size % 2 == 1 else kernel_size + 1
    blurred = cv2.GaussianBlur(frame_bgr, (k, k), 0)
    x1, y1, x2, y2 = court_roi
    x1, y1 = max(0, x1), max(0, y1)
    x2, y2 = min(w, x2), min(h, y2)
    if x2 > x1 and y2 > y1:
        blurred[y1:y2, x1:x2] = frame_bgr[y1:y2, x1:x2]
    return blurred


def enforce_youth_privacy(
    privacy_mode: str,
    video_retention: str,
    *,
    is_youth: bool,
) -> Tuple[str, str]:
    """Coerce or reject unsafe video retention settings for youth athletes."""
    if not is_youth:
        return (privacy_mode, video_retention)
    if video_retention == "cloud_link" and privacy_mode == "standard":
        raise ValueError(
            "Youth athlete sessions require privacy_mode='local_only' or 'blurred_clip' "
            "(raw unblurred cloud_link video is blocked)."
        )
    return (privacy_mode, video_retention)
