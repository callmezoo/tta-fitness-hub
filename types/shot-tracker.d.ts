/**
 * TTA Fitness Hub — Automated Basketball Shot Tracker TypeScript Contracts
 * Shared schema between Python CV telemetry engine, Browser Review UI, and Supabase.
 */

export type CameraPreset =
  | "baseline_rim"
  | "wing_45"
  | "top_key"
  | "handheld_pan";

export type ShotZone =
  | "paint"
  | "midrange"
  | "corner_3"
  | "wing_3"
  | "top_3"
  | "free_throw"
  | "unknown";

export type ShotType = "2PT" | "3PT" | "FT";

export type ShotOutcome = "made" | "missed" | "needs_review";

export type ShotEventSource = "ai" | "manual_override";

export type PrivacyMode = "local_only" | "blurred_clip" | "standard";

export type VideoRetention = "none" | "local_only" | "cloud_link";

export type ShotSessionStatus =
  | "processing"
  | "in_review"
  | "verified"
  | "archived";

export type ReviewReason =
  | "rattle_ambiguity"
  | "front_rim_occlusion"
  | "low_confidence"
  | "multi_bounce"
  | "net_occlusion_timeout"
  | "camera_pan_blur"
  | string;

export interface Point2D {
  x: number;
  y: number;
}

export interface RimAnchorBox {
  x1: number;
  y1: number;
  x2: number;
  y2: number;
}

export interface CourtCalibration {
  method: "auto" | "manual_4pt";
  camera_preset: CameraPreset;
  frame_width: number;
  frame_height: number;
  rim_box: RimAnchorBox;
  /** Four image-space anchors mapped to canonical half-court feet coordinates */
  image_points?: [Point2D, Point2D, Point2D, Point2D];
  court_points_ft?: [Point2D, Point2D, Point2D, Point2D];
  /** Row-major 3x3 homography matrix (image px -> half-court ft) */
  homography_matrix?: number[];
}

export interface RawModelShotOutput {
  fsm_state_trace: string[];
  model_outcome: ShotOutcome;
  model_confidence: number;
  model_version: string;
  net_occluded_frames: number;
  rim_bounces: number;
  release_velocity_px_s: number | null;
  arc_fit_r2: number | null;
  attribution_method: "jersey_ocr" | "proximity" | "single_athlete" | "unassigned";
  attribution_confidence: number;
  detected_jersey: string | null;
  is_putback: boolean;
  review_reason: ReviewReason | null;
}

export interface ShotSessionRow {
  id: string;
  tenant_id: string;
  created_by: string;
  athlete_id: string | null;
  title: string;
  camera_preset: CameraPreset;
  calibration: CourtCalibration | Record<string, unknown>;
  privacy_mode: PrivacyMode;
  video_retention: VideoRetention;
  source_video_ref: string | null;
  model_version: string;
  raw_telemetry: Record<string, unknown>;
  status: ShotSessionStatus;
  recorded_at: string;
  created_at: string;
  updated_at: string;
}

export interface ShotEventRow {
  id: string;
  tenant_id: string;
  session_id: string;
  athlete_id: string; // profile ID or "team_or_unassigned"
  timestamp_ms: number;
  court_x: number | null;
  court_y: number | null;
  distance_ft: number | null;
  zone: ShotZone;
  shot_type: ShotType;
  outcome: ShotOutcome;
  confidence: number;
  arc_peak_px: number | null;
  entry_angle_deg: number | null;
  clip_start_ms: number;
  clip_end_ms: number;
  source: ShotEventSource;
  is_putback: boolean;
  review_reason: ReviewReason | null;
  verified: boolean;
  verified_by: string | null;
  verified_at: string | null;
  deleted_at: string | null;
  raw_model_output: RawModelShotOutput;
  created_at: string;
  updated_at: string;
}

export interface ShotEventAuditRow {
  id: string;
  tenant_id: string;
  session_id: string;
  event_id: string;
  actor_id: string;
  action:
    | "ai_ingested"
    | "verified"
    | "override_outcome"
    | "reassigned_athlete"
    | "soft_deleted"
    | "restored";
  previous_outcome: ShotOutcome | null;
  new_outcome: ShotOutcome | null;
  previous_athlete_id: string | null;
  new_athlete_id: string | null;
  note: string | null;
  created_at: string;
}

export interface VerifiedTotalsRow {
  tenant_id: string;
  session_id: string;
  athlete_id: string;
  verified_makes: number;
  verified_attempts: number;
  verified_fg_pct: number | null;
  pending_ai_makes: number;
  pending_ai_attempts: number;
  needs_review_count: number;
  total_with_pending_makes: number;
  total_with_pending_attempts: number;
  verified_2pt_makes: number;
  verified_2pt_attempts: number;
  verified_3pt_makes: number;
  verified_3pt_attempts: number;
  verified_ft_makes: number;
  verified_ft_attempts: number;
  verified_putback_attempts: number;
  avg_entry_angle_deg: number | null;
  avg_confidence: number | null;
}

/** Strict JSON payload emitted by Python `shot-tracker/exporter.py` */
export interface ShotTelemetryPayloadV1 {
  schema_version: "1.0";
  model_version: string;
  session: {
    title: string;
    recorded_at: string;
    camera_preset: CameraPreset;
    fps: number;
    duration_ms: number;
    privacy_mode: PrivacyMode;
    video_retention: VideoRetention;
    source_video_ref: string | null;
    calibration: CourtCalibration;
  };
  events: Array<{
    event_uid: string;
    athlete_id: string;
    timestamp_ms: number;
    court_x: number | null;
    court_y: number | null;
    distance_ft: number | null;
    zone: ShotZone;
    shot_type: ShotType;
    outcome: ShotOutcome;
    confidence: number;
    arc_peak_px: number | null;
    entry_angle_deg: number | null;
    clip_start_ms: number;
    clip_end_ms: number;
    source: ShotEventSource;
    is_putback: boolean;
    review_reason: ReviewReason | null;
    raw_model_output: RawModelShotOutput;
  }>;
}
