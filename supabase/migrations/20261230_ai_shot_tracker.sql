-- Automated Basketball Shot Tracker Schema (TTA Fitness Hub)
-- Supports: shot_sessions, shot_events, immutable raw_model_output + append-only shot_event_audits,
-- and security_invoker verified_totals view.

create table if not exists public.shot_sessions (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  created_by text not null,
  athlete_id text,
  title text not null check (char_length(btrim(title)) between 1 and 140),
  camera_preset text not null default 'wing_45'
    check (camera_preset in ('baseline_rim', 'wing_45', 'top_key', 'handheld_pan')),
  calibration jsonb not null default '{}'::jsonb,
  privacy_mode text not null default 'local_only'
    check (privacy_mode in ('local_only', 'blurred_clip', 'standard')),
  video_retention text not null default 'none'
    check (video_retention in ('none', 'local_only', 'cloud_link')),
  source_video_ref text,
  model_version text not null default 'tta-shot-fsm-v1',
  raw_telemetry jsonb not null default '{}'::jsonb,
  status text not null default 'in_review'
    check (status in ('processing', 'in_review', 'verified', 'archived')),
  recorded_at timestamptz not null default now(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.shot_events (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  session_id uuid not null references public.shot_sessions(id) on delete cascade,
  athlete_id text not null default 'team_or_unassigned',
  timestamp_ms integer not null check (timestamp_ms >= 0),
  court_x numeric(6,2),
  court_y numeric(6,2),
  distance_ft numeric(5,2),
  zone text not null default 'unknown'
    check (zone in ('paint', 'midrange', 'corner_3', 'wing_3', 'top_3', 'free_throw', 'unknown')),
  shot_type text not null default '2PT'
    check (shot_type in ('2PT', '3PT', 'FT')),
  outcome text not null
    check (outcome in ('made', 'missed', 'needs_review')),
  confidence numeric(4,3) not null check (confidence >= 0 and confidence <= 1),
  arc_peak_px numeric(8,2),
  entry_angle_deg numeric(5,2),
  clip_start_ms integer not null check (clip_start_ms >= 0),
  clip_end_ms integer not null check (clip_end_ms >= clip_start_ms),
  source text not null default 'ai'
    check (source in ('ai', 'manual_override')),
  is_putback boolean not null default false,
  review_reason text,
  verified boolean not null default false,
  verified_by text,
  verified_at timestamptz,
  deleted_at timestamptz,
  raw_model_output jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.shot_event_audits (
  id uuid primary key default gen_random_uuid(),
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  session_id uuid not null references public.shot_sessions(id) on delete cascade,
  event_id uuid not null references public.shot_events(id) on delete cascade,
  actor_id text not null,
  action text not null
    check (action in ('ai_ingested', 'verified', 'override_outcome', 'reassigned_athlete', 'soft_deleted', 'restored')),
  previous_outcome text,
  new_outcome text,
  previous_athlete_id text,
  new_athlete_id text,
  note text,
  created_at timestamptz not null default now()
);

-- Covering indexes for tenant-isolated queries, review queue filtering, and audit lookups
create index if not exists shot_sessions_tenant_recorded_idx
  on public.shot_sessions (tenant_id, recorded_at desc);

create index if not exists shot_sessions_tenant_athlete_idx
  on public.shot_sessions (tenant_id, athlete_id)
  where athlete_id is not null;

create index if not exists shot_events_session_ts_idx
  on public.shot_events (session_id, timestamp_ms asc)
  where deleted_at is null;

create index if not exists shot_events_tenant_athlete_verified_idx
  on public.shot_events (tenant_id, athlete_id, verified)
  where deleted_at is null;

create index if not exists shot_events_session_review_idx
  on public.shot_events (session_id, outcome)
  where deleted_at is null and outcome = 'needs_review';

create index if not exists shot_event_audits_event_idx
  on public.shot_event_audits (tenant_id, event_id, created_at desc);

create index if not exists shot_event_audits_session_idx
  on public.shot_event_audits (tenant_id, session_id, created_at desc);

-- Immutability & automatic audit trail trigger on shot_events
create or replace function private.tta_shot_event_guard_and_audit()
returns trigger language plpgsql set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
  v_actor_id text := coalesce(actor.id, new.verified_by, 'system');
  v_action text;
begin
  if tg_op = 'INSERT' then
    -- Youth athlete privacy guardrail: never allow cloud_link raw video retention on youth profiles
    if new.athlete_id <> 'team_or_unassigned' and exists (
      select 1 from public.tta_profiles p
      where p.tenant_id = new.tenant_id and p.id = new.athlete_id and p.role = 'youth_athlete'
    ) and exists (
      select 1 from public.shot_sessions s
      where s.id = new.session_id and s.video_retention = 'cloud_link' and s.privacy_mode = 'standard'
    ) then
      raise insufficient_privilege using message = 'Youth athlete sessions require local_only or blurred_clip privacy mode.';
    end if;
    return new;
  end if;

  -- Preserve raw_model_output and tenant/session identity immutably
  new.tenant_id := old.tenant_id;
  new.session_id := old.session_id;
  new.raw_model_output := old.raw_model_output;
  new.created_at := old.created_at;
  new.updated_at := now();

  if new.outcome is distinct from old.outcome then
    new.source := 'manual_override';
    if new.outcome in ('made', 'missed') then
      new.verified := true;
      new.verified_by := coalesce(actor.id, new.verified_by);
      new.verified_at := now();
    end if;
    v_action := 'override_outcome';
  elsif new.deleted_at is not null and old.deleted_at is null then
    v_action := 'soft_deleted';
  elsif new.deleted_at is null and old.deleted_at is not null then
    v_action := 'restored';
  elsif new.athlete_id is distinct from old.athlete_id then
    v_action := 'reassigned_athlete';
  elsif new.verified = true and old.verified = false then
    new.verified_by := coalesce(actor.id, new.verified_by);
    new.verified_at := coalesce(new.verified_at, now());
    v_action := 'verified';
  end if;

  if v_action is not null then
    insert into public.shot_event_audits (
      tenant_id, session_id, event_id, actor_id, action,
      previous_outcome, new_outcome, previous_athlete_id, new_athlete_id
    ) values (
      old.tenant_id, old.session_id, old.id, v_actor_id, v_action,
      old.outcome, new.outcome, old.athlete_id, new.athlete_id
    );
  end if;

  return new;
end;
$$;

create or replace trigger trg_shot_events_guard_audit
before insert or update on public.shot_events
for each row execute function private.tta_shot_event_guard_and_audit();

create or replace function private.tta_shot_event_after_insert_audit()
returns trigger language plpgsql set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
begin
  insert into public.shot_event_audits (
    tenant_id, session_id, event_id, actor_id, action,
    previous_outcome, new_outcome, previous_athlete_id, new_athlete_id, note
  ) values (
    new.tenant_id, new.session_id, new.id, coalesce(actor.id, 'ai_pipeline'), 'ai_ingested',
    null, new.outcome, null, new.athlete_id,
    case when new.review_reason is not null then 'review_reason:' || new.review_reason else null end
  );
  return new;
end;
$$;

create or replace trigger trg_shot_events_after_insert_audit
after insert on public.shot_events
for each row execute function private.tta_shot_event_after_insert_audit();

-- Keep session updated_at fresh on edits
create or replace function private.tta_shot_sessions_touch()
returns trigger language plpgsql set search_path = '' as $$
begin
  new.tenant_id := old.tenant_id;
  new.created_by := old.created_by;
  new.raw_telemetry := old.raw_telemetry;
  new.created_at := old.created_at;
  new.updated_at := now();
  return new;
end;
$$;

create or replace trigger trg_shot_sessions_touch
before update on public.shot_sessions
for each row execute function private.tta_shot_sessions_touch();

-- Verified totals view (security_invoker = true so RLS on shot_events is strictly enforced)
create or replace view public.verified_totals
with (security_invoker = true) as
select
  e.tenant_id,
  e.session_id,
  e.athlete_id,
  count(*) filter (where e.verified and e.outcome = 'made')::integer as verified_makes,
  count(*) filter (where e.verified and e.outcome in ('made', 'missed'))::integer as verified_attempts,
  case
    when count(*) filter (where e.verified and e.outcome in ('made', 'missed')) > 0 then
      round(
        (count(*) filter (where e.verified and e.outcome = 'made')::numeric * 100.0)
        / count(*) filter (where e.verified and e.outcome in ('made', 'missed'))::numeric,
        1
      )
    else null
  end as verified_fg_pct,
  count(*) filter (where not e.verified and e.outcome = 'made')::integer as pending_ai_makes,
  count(*) filter (where not e.verified and e.outcome in ('made', 'missed'))::integer as pending_ai_attempts,
  count(*) filter (where e.outcome = 'needs_review')::integer as needs_review_count,
  count(*) filter (where e.outcome = 'made')::integer as total_with_pending_makes,
  count(*) filter (where e.outcome in ('made', 'missed'))::integer as total_with_pending_attempts,
  count(*) filter (where e.verified and e.shot_type = '2PT' and e.outcome = 'made')::integer as verified_2pt_makes,
  count(*) filter (where e.verified and e.shot_type = '2PT' and e.outcome in ('made', 'missed'))::integer as verified_2pt_attempts,
  count(*) filter (where e.verified and e.shot_type = '3PT' and e.outcome = 'made')::integer as verified_3pt_makes,
  count(*) filter (where e.verified and e.shot_type = '3PT' and e.outcome in ('made', 'missed'))::integer as verified_3pt_attempts,
  count(*) filter (where e.verified and e.shot_type = 'FT' and e.outcome = 'made')::integer as verified_ft_makes,
  count(*) filter (where e.verified and e.shot_type = 'FT' and e.outcome in ('made', 'missed'))::integer as verified_ft_attempts,
  count(*) filter (where e.verified and e.is_putback and e.outcome in ('made', 'missed'))::integer as verified_putback_attempts,
  round(avg(e.entry_angle_deg) filter (where e.entry_angle_deg is not null), 1) as avg_entry_angle_deg,
  round(avg(e.confidence), 3) as avg_confidence
from public.shot_events e
where e.deleted_at is null
group by e.tenant_id, e.session_id, e.athlete_id;

-- Enable RLS on all new public tables
alter table public.shot_sessions enable row level security;
alter table public.shot_events enable row level security;
alter table public.shot_event_audits enable row level security;

-- Helper predicate: can current actor access a shot_session?
create or replace function private.tta_can_access_shot_session(p_tenant uuid, p_athlete_id text, p_created_by text)
returns boolean language plpgsql stable set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
begin
  if actor.id is null or actor.tenant_id <> p_tenant then
    return false;
  end if;
  if actor.role = 'coach' then
    return true;
  end if;
  if p_created_by = actor.id then
    return true;
  end if;
  if p_athlete_id is not null and p_athlete_id <> 'team_or_unassigned' then
    return private.tta_scope_owner(actor, p_athlete_id);
  end if;
  return false;
end;
$$;

-- Idempotent RLS Policies: shot_sessions, shot_events, shot_event_audits
do $$
begin
  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_sessions' and policyname = 'shot_sessions_select') then
    create policy shot_sessions_select on public.shot_sessions
      for select to authenticated
      using (private.tta_can_access_shot_session(tenant_id, athlete_id, created_by));
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_sessions' and policyname = 'shot_sessions_insert') then
    create policy shot_sessions_insert on public.shot_sessions
      for insert to authenticated
      with check (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and created_by = (select a.id from private.tta_actor() a)
        and (
          (select a.role from private.tta_actor() a) = 'coach'
          or (
            coalesce(((select a.payload from private.tta_actor() a)->>'shotLogEnabled')::boolean, false) = true
            and (athlete_id is null or private.tta_scope_owner((select a from private.tta_actor() a), athlete_id))
          )
        )
      );
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_sessions' and policyname = 'shot_sessions_update') then
    create policy shot_sessions_update on public.shot_sessions
      for update to authenticated
      using (private.tta_can_access_shot_session(tenant_id, athlete_id, created_by))
      with check (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and private.tta_can_access_shot_session(tenant_id, athlete_id, created_by)
      );
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_events' and policyname = 'shot_events_select') then
    create policy shot_events_select on public.shot_events
      for select to authenticated
      using (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and (
          (select a.role from private.tta_actor() a) = 'coach'
          or (athlete_id <> 'team_or_unassigned' and private.tta_scope_owner((select a from private.tta_actor() a), athlete_id))
          or exists (
            select 1 from public.shot_sessions s
            where s.id = session_id and s.tenant_id = tenant_id
              and private.tta_can_access_shot_session(s.tenant_id, s.athlete_id, s.created_by)
          )
        )
      );
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_events' and policyname = 'shot_events_insert') then
    create policy shot_events_insert on public.shot_events
      for insert to authenticated
      with check (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and exists (
          select 1 from public.shot_sessions s
          where s.id = session_id and s.tenant_id = tenant_id
            and private.tta_can_access_shot_session(s.tenant_id, s.athlete_id, s.created_by)
        )
      );
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_events' and policyname = 'shot_events_update') then
    create policy shot_events_update on public.shot_events
      for update to authenticated
      using (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and (
          (select a.role from private.tta_actor() a) = 'coach'
          or (athlete_id <> 'team_or_unassigned' and private.tta_scope_owner((select a from private.tta_actor() a), athlete_id))
          or exists (
            select 1 from public.shot_sessions s
            where s.id = session_id and s.tenant_id = tenant_id and s.created_by = (select a.id from private.tta_actor() a)
          )
        )
      )
      with check (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and (
          (select a.role from private.tta_actor() a) = 'coach'
          or (athlete_id <> 'team_or_unassigned' and private.tta_scope_owner((select a from private.tta_actor() a), athlete_id))
          or exists (
            select 1 from public.shot_sessions s
            where s.id = session_id and s.tenant_id = tenant_id and s.created_by = (select a.id from private.tta_actor() a)
          )
        )
      );
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_event_audits' and policyname = 'shot_event_audits_select') then
    create policy shot_event_audits_select on public.shot_event_audits
      for select to authenticated
      using (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and (
          (select a.role from private.tta_actor() a) = 'coach'
          or exists (
            select 1 from public.shot_sessions s
            where s.id = session_id and s.tenant_id = tenant_id
              and private.tta_can_access_shot_session(s.tenant_id, s.athlete_id, s.created_by)
          )
        )
      );
  end if;

  if not exists (select 1 from pg_policies where schemaname = 'public' and tablename = 'shot_event_audits' and policyname = 'shot_event_audits_insert') then
    create policy shot_event_audits_insert on public.shot_event_audits
      for insert to authenticated
      with check (
        tenant_id = (select a.tenant_id from private.tta_actor() a)
        and exists (
          select 1 from public.shot_sessions s
          where s.id = session_id and s.tenant_id = tenant_id
            and private.tta_can_access_shot_session(s.tenant_id, s.athlete_id, s.created_by)
        )
      );
  end if;
end $$;

-- Explicit Data API grants (no DELETE grant on shot_events or shot_event_audits to preserve audit history)
grant select, insert, update on public.shot_sessions to authenticated;
grant select, insert, update on public.shot_events to authenticated;
grant select, insert on public.shot_event_audits to authenticated;
grant select on public.verified_totals to authenticated;

revoke execute on function
  private.tta_shot_event_guard_and_audit(),
  private.tta_shot_event_after_insert_audit(),
  private.tta_shot_sessions_touch()
from public, anon, authenticated;
