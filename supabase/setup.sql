begin;

-- Keep private out of the Supabase project's exposed schemas. Apply as postgres.
create schema if not exists private;
grant usage on schema private to authenticated, anon;

create table if not exists public.tta_tenants (
  id uuid primary key default pg_catalog.gen_random_uuid(),
  name text not null check (char_length(btrim(name)) between 1 and 120),
  created_at timestamptz not null default now()
);

create table if not exists public.tta_households (
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  id text not null default pg_catalog.gen_random_uuid()::text,
  name text not null check (char_length(btrim(name)) between 1 and 120),
  primary key (tenant_id, id)
);

create table if not exists public.tta_profiles (
  id text primary key default pg_catalog.gen_random_uuid()::text,
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  household_id text,
  auth_id uuid unique references auth.users(id) on delete set null,
  email text not null check (email = lower(email) and char_length(email) between 3 and 254),
  full_name text not null check (char_length(btrim(full_name)) between 1 and 100),
  role text not null check (role in ('coach','client','family_parent','youth_athlete')),
  status text not null default 'invited' check (status in ('invited','active','inactive')),
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload) = 'object'),
  created_at timestamptz not null default now(),
  auth_invalid_before timestamptz,
  unique (tenant_id, id),
  unique (tenant_id, email),
  foreign key (tenant_id, household_id) references public.tta_households(tenant_id, id),
  check (role not in ('family_parent', 'youth_athlete') or household_id is not null)
);
create index if not exists tta_profiles_household_scope on public.tta_profiles(tenant_id, household_id, role);

create table if not exists public.tta_records (
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  kind text not null check (char_length(kind) between 1 and 64),
  id text not null check (char_length(id) between 1 and 240),
  owner_id text,
  payload jsonb not null default '{}'::jsonb check (jsonb_typeof(payload) = 'object'),
  primary key (tenant_id, kind, id)
);
create index if not exists tta_records_owner_scope on public.tta_records(tenant_id, owner_id, kind, id);

create table if not exists public.tta_audit (
  id bigint generated always as identity primary key,
  tenant_id uuid not null references public.tta_tenants(id) on delete cascade,
  actor_id text not null,
  subject_id text not null,
  action text not null check (char_length(action) between 1 and 96),
  detail jsonb not null default '{}'::jsonb check (jsonb_typeof(detail) = 'object'),
  created_at timestamptz not null default now(),
  foreign key (tenant_id, actor_id) references public.tta_profiles(tenant_id, id),
  foreign key (tenant_id, subject_id) references public.tta_profiles(tenant_id, id)
);
create index if not exists tta_audit_subject_scope on public.tta_audit(tenant_id, subject_id, id desc);

create table if not exists private.tta_invites (
  tenant_id uuid not null,
  profile_id text not null,
  token_hash bytea not null unique,
  expires_at timestamptz not null,
  primary key (tenant_id, profile_id),
  foreign key (tenant_id, profile_id) references public.tta_profiles(tenant_id, id) on delete cascade
);

-- There is no browser grant or issuance route for youth enrollment in this edition.
create table if not exists private.tta_youth_grants (
  tenant_id uuid not null,
  profile_id text not null,
  reviewed_at timestamptz not null default now(),
  revoked_at timestamptz,
  primary key (tenant_id, profile_id),
  foreign key (tenant_id, profile_id) references public.tta_profiles(tenant_id, id) on delete cascade
);

alter table public.tta_tenants enable row level security;
alter table public.tta_households enable row level security;
alter table public.tta_profiles enable row level security;
alter table public.tta_records enable row level security;
alter table public.tta_audit enable row level security;
alter table private.tta_invites enable row level security;
alter table private.tta_youth_grants enable row level security;

revoke all on table public.tta_tenants, public.tta_households, public.tta_profiles,
  public.tta_records, public.tta_audit, private.tta_invites, private.tta_youth_grants
from public, anon, authenticated;
grant select on public.tta_tenants, public.tta_households, public.tta_profiles,
  public.tta_records, public.tta_audit to authenticated;

create or replace function private.tta_youth_allowed(p_tenant uuid, p_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from private.tta_youth_grants g
    where g.tenant_id = p_tenant and g.profile_id = p_id and g.revoked_at is null and g.reviewed_at <= now()
  );
$$;

create or replace function private.tta_actor()
returns public.tta_profiles language sql stable security definer set search_path = '' as $$
  select p.*
    from public.tta_profiles p
    join auth.users u on u.id = p.auth_id
   where p.auth_id = (select auth.uid()) and p.status = 'active'
     and u.email_confirmed_at is not null and lower(u.email) = p.email
     and (p.auth_invalid_before is null or exists (
       select 1 from auth.sessions session
       where session.id::text = (select auth.jwt()->>'session_id')
         and session.user_id = u.id and session.created_at >= p.auth_invalid_before
     ))
     and (p.role <> 'youth_athlete' or private.tta_youth_allowed(p.tenant_id, p.id));
$$;

create or replace function private.tta_actor_id()
returns text language sql stable security definer set search_path = '' as $$
  select (private.tta_actor()).id;
$$;

create or replace function private.tta_scope_owner(p_actor public.tta_profiles, p_owner text)
returns boolean language sql stable set search_path = '' as $$
  select (p_actor).id is not null and (
    (p_actor).role = 'coach'
    or p_owner is null
    or p_owner = (p_actor).id
    or ((p_actor).role = 'family_parent' and (p_actor).household_id is not null and (
      p_owner = (p_actor).household_id
      or exists (
        select 1 from public.tta_profiles child
        where child.tenant_id = (p_actor).tenant_id and child.id = p_owner
          and child.household_id = (p_actor).household_id and child.role = 'youth_athlete'
          and child.status <> 'inactive'
          and private.tta_youth_allowed(child.tenant_id, child.id)
      )
    ))
  );
$$;

create or replace function private.tta_can_read_owner(p_tenant uuid, p_owner text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(a.tenant_id = p_tenant and private.tta_scope_owner(a, p_owner), false)
  from private.tta_actor() a;
$$;

create or replace function private.tta_is_coach(p_tenant uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(a.tenant_id = p_tenant and a.role = 'coach', false)
  from private.tta_actor() a;
$$;

create or replace function private.tta_can_read_household(p_tenant uuid, p_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(a.tenant_id = p_tenant and (a.role = 'coach' or
    (a.role = 'family_parent' and a.household_id = p_id)), false)
  from private.tta_actor() a;
$$;

drop policy if exists tta_tenant_select on public.tta_tenants;
create policy tta_tenant_select on public.tta_tenants for select to authenticated
  using (id = (select (private.tta_actor()).tenant_id));

drop policy if exists tta_household_select on public.tta_households;
create policy tta_household_select on public.tta_households for select to authenticated
  using (private.tta_can_read_household(tenant_id, id));

drop policy if exists tta_profile_select on public.tta_profiles;
create policy tta_profile_select on public.tta_profiles for select to authenticated
  using (private.tta_can_read_owner(tenant_id, id));

drop policy if exists tta_record_select on public.tta_records;
create policy tta_record_select on public.tta_records for select to authenticated
  using (private.tta_is_coach(tenant_id));

drop policy if exists tta_audit_select on public.tta_audit;
create policy tta_audit_select on public.tta_audit for select to authenticated
  using (private.tta_is_coach(tenant_id));

create or replace function private.tta_can_read_split(p_actor public.tta_profiles, p_split_id text)
returns boolean language sql stable set search_path = '' as $$
  select p_split_id is not null and (
    (p_actor).payload->>'splitId' = p_split_id
    or ((p_actor).role = 'family_parent' and exists (
      select 1 from public.tta_profiles child
      where child.tenant_id = (p_actor).tenant_id and child.household_id = (p_actor).household_id
        and child.role = 'youth_athlete' and child.status <> 'inactive'
        and child.payload->>'splitId' = p_split_id
        and private.tta_youth_allowed(child.tenant_id, child.id)
    ))
  );
$$;

create or replace function private.tta_can_read_record(p_actor public.tta_profiles, p_item public.tta_records)
returns boolean language plpgsql stable set search_path = '' as $$
begin
  if p_actor.id is null or p_item.tenant_id <> p_actor.tenant_id then return false; end if;
  if p_actor.role = 'coach' then return true; end if;
  if p_item.owner_id is null then
    return case p_item.kind
      when 'trainingExercises' then true
      when 'trainingSplits' then private.tta_can_read_split(p_actor, p_item.id)
      when 'trainingWorkouts' then private.tta_can_read_split(p_actor, p_item.payload->>'splitId')
      when 'ops_slots' then true
      when 'ops_groups' then p_item.payload->>'active' = 'true' and (
        p_item.payload->>'audience' = 'all' or
        (p_actor.role = 'client' and p_item.payload->>'audience' = 'adults') or
        (p_actor.role = 'family_parent' and p_item.payload->>'audience' = 'families') or
        (p_actor.role = 'youth_athlete' and p_item.payload->>'audience' = 'youth')
      )
      when 'ops_resources' then coalesce(p_item.payload->>'archived', 'false') <> 'true'
        and (p_item.payload->>'audience' = 'everyone'
          or (p_item.payload->>'audience' = 'family' and p_actor.household_id is not null))
      else false
    end;
  end if;
  if not private.tta_scope_owner(p_actor, p_item.owner_id) then return false; end if;
  if p_item.kind in ('ops_messages', 'ops_announcements', 'ops_notices', 'ops_enrollments') then
    return p_item.owner_id = p_actor.id;
  end if;
  if p_actor.role = 'youth_athlete' then
    return p_item.kind in ('workoutLogs', 'nutrition-habits', 'ops_bookings', 'ops_resource_progress');
  end if;
  return p_item.kind in ('workoutLogs', 'nutrition-targets', 'nutrition-habits', 'checkins', 'consultations',
    'youth-scorecards', 'ops_bookings', 'ops_plans', 'ops_makeups', 'ops_safety', 'ops_consent',
    'ops_resource_progress');
end;
$$;

create or replace function private.tta_visible_payload(p_actor public.tta_profiles, p_kind text, p_payload jsonb)
returns jsonb language sql immutable set search_path = '' as $$
  select case when (p_actor).role = 'youth_athlete' and p_kind = 'nutrition-habits'
    then p_payload - 'notes' - 'photos' else p_payload end;
$$;

create or replace function private.tta_read_records_impl(p_kinds text[], p_offset integer, p_limit integer, p_owner text)
returns setof public.tta_records language plpgsql stable security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
begin
  if actor.id is null then raise insufficient_privilege using message = 'Sign in to an active TTA account.'; end if;
  if p_kinds is null or cardinality(p_kinds) not between 1 and 60
      or p_offset is null or p_offset < 0 or p_limit is null or p_limit not between 1 and 500 then
    raise invalid_parameter_value using message = 'Choose record types and a valid page.';
  end if;
  return query
  select r.tenant_id, r.kind, r.id, r.owner_id, private.tta_visible_payload(actor, r.kind, r.payload)
  from public.tta_records r
  where r.tenant_id = actor.tenant_id and r.kind = any(p_kinds)
    and (p_owner is null or r.owner_id is null or r.owner_id = p_owner)
    and private.tta_can_read_record(actor, r)
  order by r.kind, r.id
  limit p_limit offset p_offset;
end;
$$;

create or replace function public.tta_read_records(p_kinds text[], p_offset integer default 0,
  p_limit integer default 250, p_owner text default null)
returns setof public.tta_records language sql stable security invoker set search_path = '' as $$
  select * from private.tta_read_records_impl(p_kinds, p_offset, p_limit, p_owner);
$$;

-- Serialize shared tenant updates with the transactional operations RPC.
create or replace function private.tta_lock_tenant(p_tenant uuid)
returns void language sql volatile set search_path = '' as $$
  select pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(p_tenant::text, 673282));
$$;

create or replace function private.tta_may_change_record(
  p_actor public.tta_profiles, p_kind text, p_owner text, p_operation text
)
returns boolean language plpgsql stable set search_path = '' as $$
begin
  if p_owner is null then
    return p_actor.role = 'coach' and p_kind in ('trainingExercises', 'trainingWorkouts', 'trainingSplits', 'ops_resources');
  end if;
  if p_operation <> 'put' then return false; end if;
  if p_actor.role = 'coach' then
    return p_kind in ('checkins', 'consultations', 'youth-scorecards', 'nutrition-targets',
      'nutrition-habits', 'workoutLogs', 'ops_resource_progress');
  end if;
  if not private.tta_scope_owner(p_actor, p_owner) then return false; end if;
  if p_actor.role = 'youth_athlete' then
    return p_owner = p_actor.id and p_kind in ('workoutLogs', 'nutrition-habits', 'ops_resource_progress');
  end if;
  return p_kind in ('workoutLogs', 'checkins', 'consultations', 'nutrition-targets', 'nutrition-habits', 'ops_resource_progress');
end;
$$;

create or replace function private.tta_record_payload(
  p_actor public.tta_profiles, p_subject public.tta_profiles, p_kind text, p_id text,
  p_payload jsonb, p_previous jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  output jsonb := p_payload - 'id' - 'ownerId' - 'owner_id' - 'tenant_id';
  prior jsonb := coalesce(p_previous, '{}'::jsonb);
  should_hold boolean;
begin
  if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text) > 3700000 then
    raise invalid_parameter_value using message = 'Record payload must be a valid object within the upload limit.';
  end if;

  if p_kind = 'workoutLogs' then
    if not exists (
      select 1 from public.tta_records w
      where w.tenant_id = p_actor.tenant_id and w.kind = 'trainingWorkouts' and w.owner_id is null
        and w.id = p_payload->>'workoutId' and w.payload->>'splitId' = p_payload->>'splitId'
        and (p_actor.role = 'coach' or p_subject.payload->>'splitId' = w.payload->>'splitId')
    ) or p_id not like p_subject.id || '-%' or jsonb_typeof(p_payload->'entries') is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose an assigned workout and supply completed sets.';
    end if;
    if jsonb_array_length(p_payload->'entries') not between 1 and 3000 then
      raise invalid_parameter_value using message = 'Include between one and 3000 completed sets.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed workouts cannot be replaced.';
    end if;
  elsif p_kind = 'checkins' then
    if p_actor.role = 'coach' then
      if p_previous is null or (output - 'coachReply' - 'reviewedAt') is distinct from (prior - 'coachReply' - 'reviewedAt') then
        raise insufficient_privilege using message = 'A coach can review an existing check-in.';
      end if;
      if char_length(coalesce(output->>'coachReply', '')) > 2500 then
        raise invalid_parameter_value using message = 'The coach reply is too long.';
      end if;
      output := prior || jsonb_build_object('coachReply', coalesce(output->>'coachReply', ''), 'reviewedAt', now());
    else
      if coalesce(output->>'week', '') !~ '^[1-8]$' or coalesce(output->>'energy', '') !~ '^(10|[1-9])$'
          or p_id <> 'checkin-' || p_subject.id || '-' || (output->>'week')
          or jsonb_typeof(output->'hitTop') is distinct from 'boolean'
          or coalesce(output->>'soreness','') not in ('Energized / Mild', 'Normal 48-Hr DOMS', 'Joint / Knee / Back Tightness')
          or jsonb_typeof(output->'recommendation') is distinct from 'object'
          or char_length(coalesce(output->>'notes', '')) > 2500 then
        raise invalid_parameter_value using message = 'Enter a valid recovery check-in.';
      end if;
      should_hold := output->>'soreness' = 'Joint / Knee / Back Tightness' or output->>'hitTop' = 'false';
      output := (output - 'coachReply' - 'reviewedAt') || jsonb_build_object(
        'submittedAt', now(), 'recommendation', (output->'recommendation') || jsonb_build_object('hold', should_hold)
      );
      if p_subject.role = 'youth_athlete' then output := output || jsonb_build_object('weight', null); end if;
    end if;
  elsif p_kind = 'consultations' and p_actor.role <> 'coach' then
    if p_subject.role = 'youth_athlete' then raise insufficient_privilege using message = 'Youth assessments are managed by coaches.'; end if;
    output := (output - 'action' - 'tier' - 'screen') || jsonb_build_object(
      'action', coalesce(prior->'action', '""'::jsonb),
      'tier', coalesce(prior->'tier', '""'::jsonb),
      'screen', coalesce(prior->'screen', '{}'::jsonb)
    );
  elsif p_kind = 'nutrition-targets' and p_subject.role = 'youth_athlete' then
    if output->>'phase' is distinct from 'performance' then
      raise invalid_parameter_value using message = 'Youth have a maintenance target.';
    end if;
  elsif p_kind = 'nutrition-habits' then
    if p_actor.role = 'youth_athlete' then
      output := prior || coalesce((
        select jsonb_object_agg(key, value) from jsonb_each(output)
        where key in ('water', 'meals', 'tournament')
      ), '{}'::jsonb);
    end if;
    if output ? 'photos' and jsonb_typeof(output->'photos') <> 'array' then
      raise invalid_parameter_value using message = 'Use valid meal photos.';
    end if;
    if output ? 'photos' and (jsonb_array_length(output->'photos') > 5 or exists (
      select 1 from jsonb_array_elements(output->'photos') photo
      where jsonb_typeof(photo) is distinct from 'object'
        or coalesce(photo->>'meal', '') !~ '^[0-4]$'
        or coalesce(photo->>'image', '') !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/]+={0,2}$'
        or char_length(photo->>'image') > 614425
    )) then
      raise invalid_parameter_value using message = 'Pick up to five JPG, PNG, or WebP meal photos.';
    end if;
  end if;
  return output;
end;
$$;

create or replace function private.tta_commit_impl(p_changes jsonb, p_audits jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
  subject public.tta_profiles;
  item jsonb;
  current_row public.tta_records;
  prior jsonb;
  next_payload jsonb;
  v_kind text;
  v_record_id text;
  v_owner_id text;
  v_operation text;
  v_action text;
  v_subject_id text;
  details jsonb;
begin
  if actor.id is null then raise insufficient_privilege using message = 'Sign in to an active TTA account.'; end if;
  if jsonb_typeof(p_changes) is distinct from 'array' or jsonb_typeof(p_audits) is distinct from 'array'
      or jsonb_array_length(p_changes) > 350 or jsonb_array_length(p_audits) > 60
      or octet_length(p_changes::text) > 7500000 then
    raise invalid_parameter_value using message = 'This batch is invalid or too large.';
  end if;
  perform private.tta_lock_tenant(actor.tenant_id);
  actor := private.tta_actor();
  if actor.id is null then raise insufficient_privilege using message = 'Sign in to an active TTA account.'; end if;

  for item in select value from jsonb_array_elements(p_changes) loop
    v_kind := item->>'kind';
    v_record_id := item->>'id';
    v_owner_id := item->>'owner_id';
    v_operation := item->>'operation';
    if jsonb_typeof(item) is distinct from 'object'
        or coalesce(char_length(v_record_id), 0) not between 1 and 240
        or v_kind is null or v_operation is null or v_operation not in ('put', 'delete')
        or not (item ? 'previous')
        or coalesce(jsonb_typeof(item->'previous'), '') not in ('object','null') then
      raise invalid_parameter_value using message = 'Each record change needs an ID, operation, and previous payload.';
    end if;
    if not coalesce(private.tta_may_change_record(actor, v_kind, v_owner_id, v_operation), false) then
      raise insufficient_privilege using message = 'This account cannot change that record.';
    end if;
    if v_owner_id is not null then
      select p.* into subject from public.tta_profiles p
      where p.tenant_id = actor.tenant_id and p.id = v_owner_id;
      if subject.id is null or subject.status = 'inactive'
          or (subject.role = 'youth_athlete' and not private.tta_youth_allowed(actor.tenant_id, subject.id)) then
        raise insufficient_privilege using message = 'This account cannot change that record.';
      end if;
    else subject := null;
    end if;
    select r.* into current_row from public.tta_records r
    where r.tenant_id = actor.tenant_id and r.kind = v_kind and r.id = v_record_id
    for update;
    if found and current_row.owner_id is distinct from v_owner_id then
      raise insufficient_privilege using message = 'This account cannot change that record.';
    end if;
    prior := nullif(item->'previous', 'null'::jsonb);
    if prior is distinct from private.tta_visible_payload(actor, v_kind, current_row.payload) then
      raise sqlstate 'PT409' using message = 'This record changed. Refresh and try again.';
    end if;
    if v_operation = 'delete' then
      if v_kind = 'trainingExercises' and exists (
        select 1 from public.tta_records w
        where w.tenant_id = actor.tenant_id and w.kind = 'trainingWorkouts'
          and coalesce(w.payload->'sections' @> jsonb_build_array(
            jsonb_build_object('exercises', jsonb_build_array(jsonb_build_object('exerciseId', v_record_id)))
          ), false)
      ) then
        raise sqlstate 'PT409' using message = 'Remove the exercise from saved workouts first.';
      end if;
      if v_kind = 'trainingSplits' and (
        exists (select 1 from public.tta_profiles linked where linked.tenant_id = actor.tenant_id and linked.payload->>'splitId' = v_record_id)
        or exists (select 1 from public.tta_records w where w.tenant_id = actor.tenant_id and w.kind = 'trainingWorkouts' and w.payload->>'splitId' = v_record_id)
      ) then
        raise sqlstate 'PT409' using message = 'Remove assignments and workouts from the program first.';
      end if;
      delete from public.tta_records r where r.tenant_id = actor.tenant_id and r.kind = v_kind and r.id = v_record_id;
    else
      next_payload := private.tta_record_payload(actor, subject, v_kind, v_record_id, item->'payload', current_row.payload);
      insert into public.tta_records (tenant_id, kind, id, owner_id, payload)
      values (actor.tenant_id, v_kind, v_record_id, v_owner_id, next_payload)
      on conflict (tenant_id, kind, id) do update set payload = excluded.payload;
    end if;
  end loop;

  for item in select value from jsonb_array_elements(p_audits) loop
    v_action := item->>'action';
    v_subject_id := coalesce(item->>'subject_id', actor.id);
    details := coalesce(item->'detail', '{}'::jsonb);
    if coalesce(v_action,'') not in ('profile.accessed', 'profile.viewed', 'profile.previewed',
        'training.workout_logged', 'checkin.submitted', 'checkin.reviewed', 'scorecard.updated', 'consultation.updated')
        or (v_action = 'profile.previewed' and (actor.role <> 'coach' or actor.id = v_subject_id))
        or jsonb_typeof(details) is distinct from 'object' or char_length(details::text) > 1000
        or not private.tta_scope_owner(actor, v_subject_id)
        or not exists (select 1 from public.tta_profiles p where p.tenant_id = actor.tenant_id and p.id = v_subject_id) then
      raise insufficient_privilege using message = 'This audit action is unavailable.';
    end if;
    v_kind := case v_action
      when 'training.workout_logged' then 'workoutLogs' when 'checkin.submitted' then 'checkins'
      when 'checkin.reviewed' then 'checkins' when 'scorecard.updated' then 'youth-scorecards'
      when 'consultation.updated' then 'consultations'
      else null
    end;
    if v_kind is not null and not exists (
      select 1 from jsonb_array_elements(p_changes) changed
      where changed->>'kind' = v_kind and changed->>'owner_id' = v_subject_id and changed->>'operation' = 'put'
        and (v_action not in ('checkin.reviewed', 'scorecard.updated') or actor.role = 'coach')
        and (v_action <> 'checkin.submitted' or actor.role <> 'coach')
    ) then
      raise insufficient_privilege using message = 'Audit action does not match a record change.';
    end if;
    insert into public.tta_audit (tenant_id, actor_id, subject_id, action, detail)
    values (actor.tenant_id, actor.id, v_subject_id, v_action, details);
  end loop;
  return jsonb_build_object('ok', true);
end;
$$;

create or replace function public.tta_commit(p_changes jsonb, p_audits jsonb default '[]'::jsonb)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_commit_impl(p_changes, p_audits);
$$;

create or replace function private.tta_profile_number(p_value text, p_label text, p_min numeric,
  p_max numeric, p_integer boolean default false)
returns numeric language plpgsql immutable set search_path = '' as $$
declare parsed numeric;
begin
  if p_value is null or btrim(p_value) = '' then return null; end if;
  if length(p_value) > 24 or p_value !~ '^[0-9]+(\.[0-9]+)?$' then
    raise invalid_parameter_value using message = 'Enter a valid ' || p_label || '.';
  end if;
  parsed := p_value::numeric;
  if parsed not between p_min and p_max or (p_integer and trunc(parsed) <> parsed) then
    raise invalid_parameter_value using message = 'Enter a valid ' || p_label || '.';
  end if;
  return parsed;
end;
$$;

create or replace function private.tta_profile_payload(
  p_tenant uuid, p_role text, p_base jsonb, p_input jsonb
)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  profile jsonb := coalesce(p_base, '{}'::jsonb);
  age_years numeric;
  birth_date date;
  birth_text text;
  age_bracket text;
  next_goal text;
  next_sport text;
  next_focus text;
  focus_parts text[];
  next_split text;
  next_notes text;
begin
  if jsonb_typeof(p_input) is distinct from 'object' or octet_length(p_input::text) > 12000 then
    raise invalid_parameter_value using message = 'Enter valid profile details.';
  end if;
  if p_input ? 'age' then
    profile := profile || jsonb_build_object('age', private.tta_profile_number(p_input->>'age', 'age', 1, 120, true));
  end if;
  if p_input ? 'dob' then
    profile := profile || jsonb_build_object('dob', nullif(btrim(p_input->>'dob'), ''));
  end if;
  birth_text := profile->>'dob';
  if birth_text is not null and birth_text <> '' then
    if birth_text !~ '^\d{4}-\d{2}-\d{2}$' then
      raise invalid_parameter_value using message = 'Enter a valid date of birth.';
    end if;
    begin
      birth_date := birth_text::date;
    exception when invalid_datetime_format or datetime_field_overflow then
      raise invalid_parameter_value using message = 'Enter a valid date of birth.';
    end;
    if birth_date >= current_date or extract(year from age(current_date, birth_date)) > 120 then
      raise invalid_parameter_value using message = 'Enter a valid date of birth.';
    end if;
  end if;
  age_years := private.tta_profile_number(profile->>'age', 'age', 1, 120, true);
  if p_input ? 'adultAttested' then
    if jsonb_typeof(p_input->'adultAttested') is distinct from 'boolean' then
      raise invalid_parameter_value using message = 'Confirm whether the account holder is an adult.';
    end if;
    profile := profile || jsonb_build_object('adultAttested', p_input->'adultAttested');
  end if;
  if p_role in ('client', 'family_parent') and (
    coalesce(age_years < 18, false)
    or coalesce(extract(year from age(current_date, birth_date)) < 18, false)
    or (age_years is null and birth_date is null and profile->'adultAttested' is distinct from 'true'::jsonb)
  ) then
    raise insufficient_privilege using message = 'Confirm the account holder is at least 18. Youth enrollment is disabled.';
  end if;
  if p_role = 'youth_athlete' and (
    coalesce(age_years >= 18, false) or coalesce(extract(year from age(current_date, birth_date)) >= 18, false)
  ) then
    raise invalid_parameter_value using message = 'Use an adult account for an athlete who is at least 18.';
  end if;
  if birth_date is not null and age_years is null then
    age_years := extract(year from age(current_date, birth_date));
    profile := profile || jsonb_build_object('age', age_years);
  end if;

  if p_input ? 'ageBracket' or p_input ? 'age' or p_input ? 'dob' then
    age_bracket := case when p_input ? 'ageBracket' then nullif(p_input->>'ageBracket', '') else
      case when age_years >= 40 then '40plus' when age_years >= 30 then '30to39'
        when age_years >= 21 then '21to29' when age_years >= 18 then '18to20'
        when age_years >= 13 then '13to17' when age_years is not null then '8to12' else null end end;
    if age_bracket is not null and age_bracket not in ('8to12', '13to17', '18to20', '21to29', '30to39', '40plus', 'under30') then
      raise invalid_parameter_value using message = 'Choose a valid age bracket.';
    end if;
    profile := profile || jsonb_build_object('ageBracket', age_bracket);
  end if;
  if p_input ? 'goal' then
    next_goal := nullif(p_input->>'goal','');
    if next_goal is not null and next_goal not in ('performance','recomp','bulk','cut','longevity') then
      raise invalid_parameter_value using message = 'Choose a valid goal.';
    end if;
    profile := profile || jsonb_build_object('goal', next_goal);
  end if;
  if p_input ? 'sport' then
    next_sport := nullif(p_input->>'sport','');
    if next_sport is not null and next_sport not in ('basketball_court','boxing_hiit','free_weight','youth_athletic') then
      raise invalid_parameter_value using message = 'Choose a valid sport.';
    end if;
    profile := profile || jsonb_build_object('sport', next_sport);
  end if;
  if p_input ? 'focus' then
    next_focus := nullif(btrim(p_input->>'focus'), '');
    if next_focus is not null then
      focus_parts := string_to_array(next_focus, ',');
      if exists (select 1 from unnest(focus_parts) f where f not in ('upper_body','core','lower_body','glutes','full_body','leg_core','upper_armor')) then
        raise invalid_parameter_value using message = 'Choose a valid training focus.';
      end if;
    end if;
    profile := profile || jsonb_build_object('focus', next_focus);
  end if;
  if p_input ? 'weight' then
    profile := profile || jsonb_build_object('weight', private.tta_profile_number(p_input->>'weight', 'weight', 20, 1500));
  end if;
  if p_input ? 'baseline' then
    profile := profile || jsonb_build_object('baseline', private.tta_profile_number(p_input->>'baseline', 'baseline calories', 300, 20000));
  end if;
  if p_input ? 'week' then
    profile := profile || jsonb_build_object('week', coalesce(private.tta_profile_number(p_input->>'week', 'training week', 1, 8, true), 1));
  end if;
  if p_input ? 'trainingNotes' then
    next_notes := coalesce(btrim(p_input->>'trainingNotes'), '');
    if char_length(next_notes) > 2400 then raise invalid_parameter_value using message = 'Training notes are too long.'; end if;
    profile := profile || jsonb_build_object('trainingNotes', next_notes);
  end if;
  if p_input ? 'splitId' then
    next_split := nullif(btrim(p_input->>'splitId'), '');
    if next_split is not null and not exists (
      select 1 from public.tta_records r where r.tenant_id = p_tenant and r.kind = 'trainingSplits'
        and r.owner_id is null and r.id = next_split
    ) then
      raise invalid_parameter_value using message = 'Choose an existing training program.';
    end if;
    profile := profile || jsonb_build_object('splitId', next_split);
  end if;
  return profile;
end;
$$;

create or replace function private.tta_require_coach()
returns public.tta_profiles language plpgsql volatile security definer set search_path = '' as $$
declare actor public.tta_profiles := private.tta_actor();
begin
  if actor.id is null or actor.role <> 'coach' then
    raise insufficient_privilege using message = 'Coach access required.';
  end if;
  perform private.tta_lock_tenant(actor.tenant_id);
  actor := private.tta_actor();
  if actor.id is null or actor.role <> 'coach' then
    raise insufficient_privilege using message = 'Coach access required.';
  end if;
  return actor;
end;
$$;

create or replace function private.tta_make_invite(p_actor public.tta_profiles, p_target public.tta_profiles)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare
  token text := replace(pg_catalog.gen_random_uuid()::text || pg_catalog.gen_random_uuid()::text, '-', '');
  expiration timestamptz := now() + interval '72 hours';
begin
  if p_target.tenant_id <> p_actor.tenant_id or p_target.status <> 'invited' or p_target.auth_id is not null
      or p_target.role = 'coach'
      or (p_target.role = 'youth_athlete' and not private.tta_youth_allowed(p_target.tenant_id, p_target.id)) then
    raise sqlstate 'PT409' using message = 'This account does not need an invitation.';
  end if;
  insert into private.tta_invites (tenant_id, profile_id, token_hash, expires_at)
  values (p_target.tenant_id, p_target.id, pg_catalog.sha256(convert_to(token, 'UTF8')), expiration)
  on conflict (tenant_id, profile_id)
  do update set token_hash = excluded.token_hash, expires_at = excluded.expires_at;

  insert into public.tta_audit (tenant_id, actor_id, subject_id, action)
  values (p_actor.tenant_id, p_actor.id, p_target.id, 'account.invite_issued');
  return jsonb_build_object('token', token, 'expiresAt', expiration, 'kind', 'invite');
end;
$$;

create or replace function private.tta_profile_create_impl(p_profile jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_require_coach();
  target public.tta_profiles;
  requested_role text := p_profile->>'role';
  account_email text := lower(btrim(p_profile->>'email'));
  account_name text := btrim(p_profile->>'fullName');
  household_name text := btrim(p_profile->>'householdName');
  household_key text;
  profile_payload jsonb;
begin
  if jsonb_typeof(p_profile) is distinct from 'object' then
    raise invalid_parameter_value using message = 'Enter valid profile details.';
  end if;
  if requested_role = 'youth_athlete' then
    raise insufficient_privilege using message = 'Youth enrollment is disabled.';
  end if;
  if requested_role is null or requested_role not in ('client', 'family_parent') then
    raise invalid_parameter_value using message = 'Choose an adult client or family parent role.';
  end if;
  if coalesce(char_length(account_name), 0) not between 1 and 100 then
    raise invalid_parameter_value using message = 'Enter the account holder’s name.';
  end if;
  if coalesce(char_length(account_email),0) not between 3 and 254
      or account_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
    raise invalid_parameter_value using message = 'Enter a valid email address.';
  end if;
  if exists (select 1 from public.tta_profiles p where p.tenant_id = actor.tenant_id and p.email = account_email) then
    raise sqlstate 'PT409' using message = 'That email is already used in this workspace.';
  end if;
  profile_payload := private.tta_profile_payload(actor.tenant_id, requested_role,
    jsonb_build_object('assignedCoachId', actor.id, 'color', 'amber', 'week', 1), p_profile);
  if requested_role = 'family_parent' then
    if coalesce(char_length(household_name), 0) not between 1 and 120 then
      raise invalid_parameter_value using message = 'Enter a household name.';
    end if;
    insert into public.tta_households (tenant_id, name) values (actor.tenant_id, household_name)
    returning id into household_key;
  end if;
  insert into public.tta_profiles (tenant_id, household_id, email, full_name, role, payload)
  values (actor.tenant_id, household_key, account_email, account_name, requested_role, profile_payload)
  returning * into target;
  insert into public.tta_audit (tenant_id, actor_id, subject_id, action)
  values (actor.tenant_id, actor.id, target.id, 'profile.created');
  return jsonb_build_object('profile', to_jsonb(target), 'invitation', private.tta_make_invite(actor, target));
end;
$$;

create or replace function private.tta_profile_patch_impl(p_id text, p_changes jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_require_coach();
  target public.tta_profiles;
  account_name text;
  next_role text;
  next_household_id text;
  requested_household_id text;
  requested_household_name text;
  has_family_change boolean := (p_changes ? 'householdId') or (p_changes ? 'householdName');
  has_youth_links boolean := false;
begin
  if jsonb_typeof(p_changes) is distinct from 'object' then
    raise invalid_parameter_value using message = 'Enter valid profile details.';
  end if;
  select p.* into target from public.tta_profiles p
  where p.tenant_id = actor.tenant_id and p.id = p_id;
  if target.id is null then raise sqlstate 'PT404' using message = 'Profile not found.'; end if;
  if target.role = 'youth_athlete' and not private.tta_youth_allowed(actor.tenant_id, target.id) then
    raise insufficient_privilege using message = 'Youth enrollment is disabled.';
  end if;
  account_name := case when p_changes ? 'fullName' then btrim(p_changes->>'fullName') else target.full_name end;
  if coalesce(char_length(account_name), 0) not between 1 and 100 then
    raise invalid_parameter_value using message = 'Enter the account holder’s name.';
  end if;

  next_role := target.role;
  next_household_id := target.household_id;

  if has_family_change then
    if target.role not in ('client', 'family_parent') then
      raise insufficient_privilege using message = 'Only adult client or family parent profiles can be assigned to a family.';
    end if;

    requested_household_id := nullif(btrim(coalesce(p_changes->>'householdId', '')), '');
    requested_household_name := nullif(btrim(coalesce(p_changes->>'householdName', '')), '');

    if requested_household_id is not null and requested_household_name is not null then
      raise invalid_parameter_value using message = 'Choose an existing family or enter a new family name, not both.';
    end if;

    if target.role = 'family_parent' and (
      requested_household_name is not null
      or requested_household_id is distinct from target.household_id
    ) then
      select (
        exists (
          select 1 from private.tta_guardian_consent_requests r
          where r.tenant_id = actor.tenant_id
            and r.guardian_id = target.id
            and r.status <> 'canceled'
        )
        or exists (
          select 1 from private.tta_youth_privacy_consents c
          where c.tenant_id = actor.tenant_id
            and c.guardian_id = target.id
            and c.withdrawn_at is null
        )
      ) into has_youth_links;

      if has_youth_links then
        raise sqlstate 'PT409' using message = 'This parent has active or pending youth consent records and cannot be moved to a different family.';
      end if;
    end if;

    if requested_household_name is not null then
      if char_length(requested_household_name) not between 1 and 120 then
        raise invalid_parameter_value using message = 'Enter a household name between 1 and 120 characters.';
      end if;
      insert into public.tta_households (tenant_id, name)
      values (actor.tenant_id, requested_household_name)
      returning id into next_household_id;
      next_role := 'family_parent';
    elsif requested_household_id is not null then
      if not exists (
        select 1 from public.tta_households h
        where h.tenant_id = actor.tenant_id and h.id = requested_household_id
      ) then
        raise sqlstate 'PT404' using message = 'Selected family was not found.';
      end if;
      next_household_id := requested_household_id;
      next_role := 'family_parent';
    else
      next_household_id := null;
      next_role := 'client';
    end if;
  end if;

  update public.tta_profiles p
  set full_name = account_name,
      role = next_role,
      household_id = next_household_id,
      payload = private.tta_profile_payload(actor.tenant_id, next_role, p.payload, p_changes)
  where p.tenant_id = actor.tenant_id and p.id = target.id
  returning * into target;

  insert into public.tta_audit (tenant_id, actor_id, subject_id, action, detail)
  values (
    actor.tenant_id,
    actor.id,
    target.id,
    'profile.updated',
    case when has_family_change
      then jsonb_build_object('role', next_role, 'householdId', next_household_id)
      else '{}'::jsonb
    end
  );
  return jsonb_build_object('profile', to_jsonb(target));
end;
$$;

create or replace function private.tta_profile_status_impl(p_id text, p_active boolean)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_require_coach();
  target public.tta_profiles;
  next_status text;
begin
  if p_active is null then raise invalid_parameter_value using message = 'Choose an account status.'; end if;
  select p.* into target from public.tta_profiles p
  where p.tenant_id = actor.tenant_id and p.id = p_id and p.role <> 'coach';
  if target.id is null then raise sqlstate 'PT404' using message = 'Profile not found.'; end if;
  if p_active and target.role = 'youth_athlete' and not private.tta_youth_allowed(actor.tenant_id, target.id) then
    raise insufficient_privilege using message = 'Youth enrollment is disabled.';
  end if;
  next_status := case when not p_active then 'inactive' when target.auth_id is null then 'invited' else 'active' end;
  if next_status <> target.status then
    update public.tta_profiles p set status = next_status,
      auth_invalid_before = case when p.auth_id is not null then clock_timestamp() else null end
    where p.tenant_id = actor.tenant_id and p.id = target.id
    returning * into target;
    delete from private.tta_invites i where i.tenant_id = actor.tenant_id and i.profile_id = target.id;
    insert into public.tta_audit (tenant_id, actor_id, subject_id, action, detail)
    values (actor.tenant_id, actor.id, target.id, 'account.status_changed', jsonb_build_object('status', next_status));
  end if;
  return jsonb_build_object('profile', to_jsonb(target));
end;
$$;

create or replace function private.tta_issue_invite_impl(p_id text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_require_coach();
  target public.tta_profiles;
begin
  select p.* into target from public.tta_profiles p where p.tenant_id = actor.tenant_id and p.id = p_id;
  if target.id is null then raise sqlstate 'PT404' using message = 'Profile not found.'; end if;
  return private.tta_make_invite(actor, target);
end;
$$;

create or replace function private.tta_validate_invite_impl(p_token text, p_email text)
returns boolean language plpgsql stable security definer set search_path = '' as $$
begin
  if p_token is null or length(p_token) <> 64 or p_token !~ '^[a-f0-9]{64}$'
      or p_email is null or char_length(p_email) not between 3 and 254 then return false; end if;
  return exists (
    select 1 from private.tta_invites i
    join public.tta_profiles p on p.tenant_id = i.tenant_id and p.id = i.profile_id
    where i.token_hash = pg_catalog.sha256(convert_to(p_token, 'UTF8')) and i.expires_at > now()
      and p.email = lower(btrim(p_email)) and p.status = 'invited' and p.auth_id is null
      and (p.role <> 'youth_athlete' or private.tta_youth_allowed(p.tenant_id, p.id))
  );
end;
$$;

create or replace function private.tta_claim_invite_impl(p_token text)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  claimant uuid := (select auth.uid());
  verified_email text;
  candidate_hash bytea;
  candidate_tenant uuid;
  target public.tta_profiles;
begin
  if claimant is null then raise insufficient_privilege using message = 'Sign in with the invited email address.'; end if;
  select lower(u.email) into verified_email from auth.users u
  where u.id = claimant and u.email_confirmed_at is not null;
  if verified_email is null or p_token is null or length(p_token) <> 64 or p_token !~ '^[a-f0-9]{64}$' then
    raise invalid_parameter_value using message = 'This invitation is invalid or expired.';
  end if;
  candidate_hash := pg_catalog.sha256(convert_to(p_token, 'UTF8'));
  select i.tenant_id into candidate_tenant from private.tta_invites i where i.token_hash = candidate_hash;
  if candidate_tenant is null then
    raise invalid_parameter_value using message = 'This invitation is invalid or expired.';
  end if;
  perform private.tta_lock_tenant(candidate_tenant);
  select p.* into target
  from private.tta_invites i join public.tta_profiles p on p.tenant_id = i.tenant_id and p.id = i.profile_id
  where i.tenant_id = candidate_tenant and i.token_hash = candidate_hash and i.expires_at > now()
    and p.status = 'invited' and p.auth_id is null and p.email = verified_email
    and (p.role <> 'youth_athlete' or private.tta_youth_allowed(p.tenant_id, p.id));
  if target.id is null or exists (select 1 from public.tta_profiles p where p.auth_id = claimant) then
    raise invalid_parameter_value using message = 'This invitation is invalid or expired.';
  end if;

  begin
    update public.tta_profiles p set auth_id = claimant, status = 'active', auth_invalid_before = null
    where p.tenant_id = target.tenant_id and p.id = target.id returning * into target;
  exception when unique_violation then
    raise invalid_parameter_value using message = 'This invitation is invalid or expired.';
  end;
  delete from private.tta_invites i where i.tenant_id = target.tenant_id and i.profile_id = target.id;
  insert into public.tta_audit (tenant_id, actor_id, subject_id, action)
  values (target.tenant_id, target.id, target.id, 'account.invite_claimed');
  return jsonb_build_object('profile', to_jsonb(target));
end;
$$;

create or replace function public.tta_profile_create(p_profile jsonb)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_profile_create_impl(p_profile);
$$;
create or replace function public.tta_profile_patch(p_id text, p_changes jsonb)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_profile_patch_impl(p_id, p_changes);
$$;
create or replace function public.tta_profile_status(p_id text, p_active boolean)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_profile_status_impl(p_id, p_active);
$$;
create or replace function public.tta_issue_invite(p_id text)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_issue_invite_impl(p_id);
$$;
create or replace function public.tta_validate_invite(p_token text, p_email text)
returns boolean language sql stable security invoker set search_path = '' as $$
  select private.tta_validate_invite_impl(p_token, p_email);
$$;
create or replace function public.tta_claim_invite(p_token text)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_claim_invite_impl(p_token);
$$;

revoke execute on function private.tta_youth_allowed(uuid, text), private.tta_actor(),
  private.tta_actor_id(), private.tta_scope_owner(public.tta_profiles, text), private.tta_can_read_owner(uuid, text),
  private.tta_is_coach(uuid), private.tta_can_read_household(uuid, text),
  private.tta_can_read_split(public.tta_profiles, text),
  private.tta_can_read_record(public.tta_profiles, public.tta_records),
  private.tta_visible_payload(public.tta_profiles, text, jsonb),
  private.tta_read_records_impl(text[], integer, integer, text),
  private.tta_lock_tenant(uuid),
  private.tta_may_change_record(public.tta_profiles, text, text, text),
  private.tta_record_payload(public.tta_profiles, public.tta_profiles, text, text, jsonb, jsonb),
  private.tta_commit_impl(jsonb, jsonb), private.tta_profile_number(text, text, numeric, numeric, boolean),
  private.tta_profile_payload(uuid, text, jsonb, jsonb), private.tta_require_coach(),
  private.tta_make_invite(public.tta_profiles, public.tta_profiles), private.tta_profile_create_impl(jsonb),
  private.tta_profile_patch_impl(text, jsonb), private.tta_profile_status_impl(text, boolean),
  private.tta_issue_invite_impl(text), private.tta_validate_invite_impl(text, text), private.tta_claim_invite_impl(text)
from public, anon, authenticated;
grant execute on function private.tta_actor(), private.tta_can_read_owner(uuid, text),
  private.tta_is_coach(uuid), private.tta_can_read_household(uuid, text),
  private.tta_read_records_impl(text[], integer, integer, text), private.tta_commit_impl(jsonb, jsonb),
  private.tta_profile_create_impl(jsonb), private.tta_profile_patch_impl(text, jsonb),
  private.tta_profile_status_impl(text, boolean), private.tta_issue_invite_impl(text), private.tta_claim_invite_impl(text)
to authenticated;
grant execute on function private.tta_validate_invite_impl(text, text) to anon, authenticated;

revoke execute on function public.tta_read_records(text[], integer, integer, text), public.tta_commit(jsonb, jsonb),
  public.tta_profile_create(jsonb), public.tta_profile_patch(text, jsonb), public.tta_profile_status(text, boolean),
  public.tta_issue_invite(text), public.tta_validate_invite(text, text), public.tta_claim_invite(text)
from public, anon, authenticated;
grant execute on function public.tta_read_records(text[], integer, integer, text), public.tta_commit(jsonb, jsonb),
  public.tta_profile_create(jsonb), public.tta_profile_patch(text, jsonb), public.tta_profile_status(text, boolean),
  public.tta_issue_invite(text), public.tta_claim_invite(text) to authenticated;
grant execute on function public.tta_validate_invite(text, text) to anon, authenticated;

commit;


begin;

-- Private transaction implementation for the shared TTA operations ledger.
create index if not exists tta_ops_booking_slot_idx
  on public.tta_records (tenant_id, (payload->>'slotId'))
  where kind = 'ops_bookings';

create unique index if not exists tta_ops_one_booking_per_athlete
  on public.tta_records (tenant_id, owner_id, (payload->>'slotId'))
  where kind = 'ops_bookings' and (payload->>'status') in ('booked','completed','no_show');

create or replace function private.tta_ops_iso(p_time timestamptz)
returns text language sql stable security invoker set search_path = ''
as $$
  select pg_catalog.to_char(p_time at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
$$;

create or replace function private.tta_ops_value(p_tenant uuid, p_kind text, p_id text)
returns jsonb language sql stable security invoker set search_path = ''
as $$
  select r.payload from public.tta_records r
  where r.tenant_id = p_tenant and r.kind = p_kind and r.id = p_id;
$$;

create or replace function private.tta_ops_put(p_tenant uuid, p_kind text, p_id text, p_owner text, p_payload jsonb)
returns void language sql security invoker set search_path = ''
as $$
  insert into public.tta_records(tenant_id, kind, id, owner_id, payload)
  values (p_tenant, p_kind, p_id, p_owner, p_payload)
  on conflict (tenant_id, kind, id) do update set payload = excluded.payload
  where public.tta_records.owner_id is not distinct from excluded.owner_id;
$$;

create or replace function private.tta_ops_audit(
  p_actor public.tta_profiles, p_subject text, p_action text, p_detail jsonb
)
returns void language sql security invoker set search_path = ''
as $$
  insert into public.tta_audit(tenant_id, actor_id, subject_id, action, detail)
  values ((p_actor).tenant_id, (p_actor).id, p_subject, p_action, p_detail);
$$;

create or replace function private.tta_ops_text(p_value jsonb, p_length int)
returns text language sql immutable security invoker set search_path = ''
as $$
  select case when pg_catalog.jsonb_typeof(p_value) = 'string'
    then pg_catalog.left(pg_catalog.btrim(p_value #>> '{}'), p_length) else '' end;
$$;

create or replace function private.tta_ops_int(p_value jsonb, p_default int)
returns int language plpgsql immutable security invoker set search_path = ''
as $$
declare
  v_value text := pg_catalog.btrim(p_value #>> '{}');
begin
  if p_value is null or p_value = 'null'::jsonb then return p_default; end if;
  if pg_catalog.jsonb_typeof(p_value) not in ('number','string') or v_value !~ '^-?[0-9]{1,9}(\.0+)?$' then return null; end if;
  return v_value::numeric::int;
end;
$$;

create or replace function private.tta_ops_package(p_id text)
returns table(min_price int, max_price int, price int, credits int, group_visits int, private_visits int)
language sql immutable security invoker set search_path = ''
as $$
  select v.min_price, v.max_price, v.price, v.credits, v.group_visits, v.private_visits
  from (values
    ('group-performance', 199, 249, 229, 8, 2, 0),
    ('hybrid',            349, 399, 379, 8, 1, 1),
    ('mastery',           599, 699, 649, 8, 0, 2),
    ('group-foundation',  119, 149, 139, 4, 1, 0),
    ('private-weekly',    299, 349, 329, 4, 0, 1),
    ('class-remote',      179, 199, 189, 4, 1, 0),
    ('private-remote',    349, 399, 379, 4, 0, 1)
  ) v(id, min_price, max_price, price, credits, group_visits, private_visits)
  where v.id = p_id;
$$;

create or replace function private.tta_ops_current_plan(p_plan jsonb, p_day date)
returns jsonb language sql stable security invoker set search_path = ''
as $$
  select case when p_plan is null or (p_plan->>'cycleEnd')::date > p_day then p_plan
    else p_plan || pg_catalog.jsonb_build_object(
      'cycleStart', pg_catalog.date_trunc('month', p_day::timestamp)::date,
      'cycleEnd', (pg_catalog.date_trunc('month', p_day::timestamp) + interval '1 month')::date,
      'credits', coalesce((p_plan->>'monthlyCredits')::int, 0)
    ) end;
$$;

create or replace function private.tta_ops_count(p_tenant uuid, p_slot text)
returns int language sql stable security invoker set search_path = ''
as $$
  select count(*)::int from public.tta_records b
  where b.tenant_id = p_tenant and b.kind = 'ops_bookings' and b.payload->>'slotId' = p_slot
    and b.payload->>'status' in ('booked','completed','no_show');
$$;

create or replace function private.tta_ops_target(p_actor public.tta_profiles, p_id text)
returns public.tta_profiles language plpgsql stable security invoker set search_path = ''
as $$
declare
  v_profile public.tta_profiles;
begin
  select p.* into v_profile from public.tta_profiles p
  where p.tenant_id = p_actor.tenant_id and p.id = coalesce(nullif(p_id, ''), p_actor.id)
    and (
      p_actor.role = 'coach' or p.id = p_actor.id
      or (p_actor.role = 'family_parent' and p.role = 'youth_athlete' and p.household_id = p_actor.household_id)
    );
  if v_profile.id is null then
    raise sqlstate 'PT404' using message = 'That profile is unavailable.';
  end if;
  return v_profile;
end;
$$;

create or replace function private.tta_ops_youth_guard(p_profile public.tta_profiles)
returns void language plpgsql stable security invoker set search_path = ''
as $$
begin
  if p_profile.role = 'youth_athlete' and not coalesce(private.tta_youth_allowed(p_profile.tenant_id, p_profile.id), false) then
    raise sqlstate 'PT403' using message = 'Youth access requires current guardian privacy verification.';
  end if;
end;
$$;

create or replace function private.tta_ops_set_slot(p_actor public.tta_profiles, p_payload jsonb, p_now timestamptz)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_id text := private.tta_ops_text(p_payload->'id', 120);
  v_action text := p_payload->>'action';
  v_kind text := p_payload->>'kind';
  v_old jsonb;
  v_date date;
  v_time time;
  v_start timestamptz;
  v_end timestamptz;
  v_duration int;
  v_capacity int;
  v_day int;
  v_title text;
  v_group boolean;
begin
  if p_actor.role <> 'coach' then raise sqlstate 'PT403' using message = 'Coach access is required.'; end if;
  if v_id <> '' then
    v_old := private.tta_ops_value(p_actor.tenant_id, 'ops_slots', v_id);
    if v_old is null then raise sqlstate 'PT404' using message = 'This session does not exist.'; end if;
  end if;

  if v_action in ('close', 'reopen') then
    if v_old is null then raise sqlstate 'PT404' using message = 'Select a session first.'; end if;
    v_start := (v_old->>'startsAt')::timestamptz;
    v_end := (v_old->>'endsAt')::timestamptz;
    if v_start <= p_now then raise sqlstate 'PT409' using message = 'Only upcoming sessions can change availability.'; end if;
    if v_action = 'close' then
      if private.tta_ops_count(p_actor.tenant_id, v_id) > 0 then
        raise sqlstate 'PT409' using message = 'Cancel attendee bookings before closing this session.';
      end if;
      perform private.tta_ops_put(p_actor.tenant_id, 'ops_slots', v_id, null, v_old || '{"closed": true}'::jsonb);
      perform private.tta_ops_audit(p_actor, p_actor.id, 'slot.availability', pg_catalog.jsonb_build_object('slotId', v_id, 'closed', true));
      return '{"ok":true}'::jsonb;
    end if;
  else
    v_title := case v_kind
      when 'Group_Class' then 'Youth performance'
      when 'Boxing_HIIT' then 'Boxing / HIIT'
      when 'PT_1on1' then 'Private coaching'
      when 'Consultation' then 'Consultation'
      when 'Makeup' then 'Make-up session'
    end;
    if v_title is null or not coalesce(p_payload->>'date' ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$', false)
      or not coalesce(p_payload->>'time' ~ '^([01][0-9]|2[0-3]):[0-5][0-9]$', false)
    then
      raise sqlstate 'PT400' using message = 'Choose a valid Coach Z anchor window and capacity.';
    end if;
    begin
      v_date := (p_payload->>'date')::date;
      v_time := (p_payload->>'time')::time;
    exception when invalid_datetime_format or datetime_field_overflow then
      raise sqlstate 'PT400' using message = 'Choose a valid Coach Z anchor window and capacity.';
    end;
    v_day := extract(isodow from v_date);
    v_group := v_kind in ('Group_Class', 'Boxing_HIIT');
    v_duration := private.tta_ops_int(p_payload->'duration', 60);
    v_capacity := private.tta_ops_int(p_payload->'capacity', case when v_group then 10 else 1 end);
    if v_duration is null or v_capacity is null or (
      v_group and (
        v_duration <> 60 or v_capacity not between 6 and 10
        or not ((v_day in (2, 4) and v_time in (time '17:30', time '18:00'))
          or (v_day = 6 and v_time in (time '09:00', time '10:00')))
      )
    ) or (
      not v_group and (
        v_capacity <> 1 or (v_duration <> 60 and (v_kind <> 'Consultation' or v_duration <> 30))
        or v_day not in (1, 3) or v_time < time '16:30' or v_time > time '18:00'
        or v_time + pg_catalog.make_interval(mins => v_duration) > time '18:30'
        or extract(minute from v_time)::int % 30 <> 0
      )
    ) then
      raise sqlstate 'PT400' using message = 'Choose a valid Coach Z anchor window and capacity.';
    end if;
    v_start := (v_date + v_time) at time zone 'America/New_York';
    if v_start <= p_now then raise sqlstate 'PT400' using message = 'Choose a future start time.'; end if;
    v_end := v_start + pg_catalog.make_interval(mins => v_duration);
    if v_old is not null and private.tta_ops_count(p_actor.tenant_id, v_id) > 0 then
      raise sqlstate 'PT409' using message = 'Cancel attendee bookings before moving this session.';
    end if;
  end if;

  if exists (
    select 1 from public.tta_records r
    where r.tenant_id = p_actor.tenant_id and r.kind = 'ops_slots' and r.id <> v_id
      and coalesce(r.payload->>'closed', 'false') <> 'true'
      and (r.payload->>'startsAt')::timestamptz < v_end and (r.payload->>'endsAt')::timestamptz > v_start
  ) then
    raise sqlstate 'PT409' using message = 'Coach Z already has a session during this window.';
  end if;

  if v_action = 'reopen' then
    perform private.tta_ops_put(p_actor.tenant_id, 'ops_slots', v_id, null, v_old || '{"closed": false}'::jsonb);
    perform private.tta_ops_audit(p_actor, p_actor.id, 'slot.availability', pg_catalog.jsonb_build_object('slotId', v_id, 'closed', false));
    return '{"ok":true}'::jsonb;
  end if;
  v_id := coalesce(nullif(v_id, ''), pg_catalog.gen_random_uuid()::text);
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_slots', v_id, null, pg_catalog.jsonb_build_object(
    'kind', v_kind, 'date', v_date, 'time', pg_catalog.left(v_time::text, 5), 'duration', v_duration,
    'capacity', v_capacity, 'startsAt', private.tta_ops_iso(v_start), 'endsAt', private.tta_ops_iso(v_end),
    'title', coalesce(nullif(private.tta_ops_text(p_payload->'title', 65), ''), v_title), 'closed', false
  ));
  perform private.tta_ops_audit(p_actor, p_actor.id, 'slot.saved', pg_catalog.jsonb_build_object('slotId', v_id));
  return pg_catalog.jsonb_build_object('id', v_id);
end;
$$;

create or replace function private.tta_ops_book(
  p_actor public.tta_profiles, p_target public.tta_profiles, p_payload jsonb, p_now timestamptz
)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_slot_id text := private.tta_ops_text(p_payload->'slotId', 120);
  v_slot jsonb;
  v_kind text;
  v_day date;
  v_today date := (p_now at time zone 'America/New_York')::date;
  v_week date;
  v_owner text := coalesce(p_target.household_id, p_target.id);
  v_plan jsonb;
  v_visit_limit int;
  v_used int;
  v_credits int;
  v_group boolean;
  v_id text := pg_catalog.gen_random_uuid()::text;
  v_makeup public.tta_records;
  v_payment text := 'included';
begin
  if p_actor.role = 'youth_athlete' then raise sqlstate 'PT403' using message = 'A guardian can book sessions for this account.'; end if;
  if p_target.role = 'coach' then raise sqlstate 'PT400' using message = 'Select an athlete or client.'; end if;
  if p_target.status = 'inactive' then raise sqlstate 'PT409' using message = 'This account must be active to book a session.'; end if;
  perform private.tta_ops_youth_guard(p_target);
  v_slot := private.tta_ops_value(p_actor.tenant_id, 'ops_slots', v_slot_id);
  if v_slot is null or coalesce(v_slot->>'closed', 'false') = 'true' or (v_slot->>'startsAt')::timestamptz <= p_now then
    raise sqlstate 'PT404' using message = 'This session is unavailable.';
  end if;
  if p_target.role = 'youth_athlete' and (private.tta_ops_value(p_actor.tenant_id, 'ops_consent', p_target.id)->>'signedAt') is null then
    raise sqlstate 'PT409' using message = 'A parent or legal guardian must sign the participation consent first.';
  end if;
  if exists (
    select 1 from public.tta_records b
    where b.tenant_id = p_actor.tenant_id and b.kind = 'ops_bookings' and b.owner_id = p_target.id
      and b.payload->>'slotId' = v_slot_id and b.payload->>'status' in ('booked','completed','no_show')
  ) then
    raise sqlstate 'PT409' using message = 'This athlete already has a booking for that session.';
  end if;
  if private.tta_ops_count(p_actor.tenant_id, v_slot_id) >= coalesce((v_slot->>'capacity')::int, 0) then
    raise sqlstate 'PT409' using message = 'This session is full.';
  end if;

  v_kind := v_slot->>'kind';
  if v_kind = 'Consultation' then
    if exists (
      select 1 from public.tta_records b
      join public.tta_records s on s.tenant_id = b.tenant_id and s.kind = 'ops_slots' and s.id = b.payload->>'slotId'
      where b.tenant_id = p_actor.tenant_id and b.kind = 'ops_bookings' and b.owner_id = p_target.id
        and b.payload->>'status' = 'booked' and s.payload->>'kind' = 'Consultation'
        and (s.payload->>'startsAt')::timestamptz > p_now
    ) then
      raise sqlstate 'PT409' using message = 'This athlete already has an upcoming consultation.';
    end if;
  else
    v_day := (v_slot->>'date')::date;
    v_plan := private.tta_ops_current_plan(private.tta_ops_value(p_actor.tenant_id, 'ops_plans', v_owner), v_today);
    if v_plan is null or (v_plan->>'cycleEnd')::date <= v_day or (v_plan->>'cycleStart')::date > v_day then
      raise sqlstate 'PT409' using message = 'This session requires an active plan for its billing cycle.';
    end if;
    if v_kind = 'Makeup' then
      select r.* into v_makeup from public.tta_records r
      where r.tenant_id = p_actor.tenant_id and r.kind = 'ops_makeups' and r.owner_id = v_owner
        and (r.payload->>'usedBy') is null and (r.payload->>'expiresAt')::timestamptz > (v_slot->>'startsAt')::timestamptz
      order by (r.payload->>'expiresAt')::timestamptz, r.id limit 1;
      if v_makeup.id is null then raise sqlstate 'PT409' using message = 'No make-up credit is available for this session.'; end if;
      perform private.tta_ops_put(p_actor.tenant_id, 'ops_makeups', v_makeup.id, v_owner,
        v_makeup.payload || pg_catalog.jsonb_build_object('usedBy', v_id));
      v_payment := 'makeup';
    else
      v_group := v_kind in ('Group_Class', 'Boxing_HIIT');
      select case when v_group then pack.group_visits else pack.private_visits end into v_visit_limit
        from private.tta_ops_package(v_plan->>'packageId') pack;
      if coalesce(v_visit_limit, 0) < 1 then raise sqlstate 'PT409' using message = 'Your plan does not include this session type.'; end if;
      v_week := pg_catalog.date_trunc('week', v_day::timestamp)::date;
      select count(*) into v_used from public.tta_records b
      join public.tta_records s on s.tenant_id = b.tenant_id and s.kind = 'ops_slots' and s.id = b.payload->>'slotId'
      join public.tta_profiles p on p.tenant_id = b.tenant_id and p.id = b.owner_id
      where b.tenant_id = p_actor.tenant_id and b.kind = 'ops_bookings'
        and (p.id = p_target.id or (p_target.household_id is not null and p.household_id = p_target.household_id))
        and b.payload->>'status' in ('booked','completed','no_show') and b.payload->>'payment' = 'regular'
        and (s.payload->>'date')::date >= v_week and (s.payload->>'date')::date < v_week + 7
        and ((s.payload->>'kind') in ('Group_Class', 'Boxing_HIIT')) = v_group;
      if v_used >= v_visit_limit then raise sqlstate 'PT409' using message = 'The weekly visit limit for this session type has been reached.'; end if;
      v_credits := coalesce((v_plan->>'credits')::int, 0);
      if v_credits < 1 then raise sqlstate 'PT409' using message = 'Your current billing cycle has no visits remaining.'; end if;
      perform private.tta_ops_put(p_actor.tenant_id, 'ops_plans', v_owner, v_owner,
        v_plan || pg_catalog.jsonb_build_object('credits', v_credits - 1));
      v_payment := 'regular';
    end if;
  end if;

  perform private.tta_ops_put(p_actor.tenant_id, 'ops_bookings', v_id, p_target.id, pg_catalog.jsonb_build_object(
    'slotId', v_slot_id, 'status', 'booked', 'payment', v_payment, 'createdAt', private.tta_ops_iso(p_now), 'canceledAt', null
  ));
  perform private.tta_ops_audit(p_actor, p_target.id, 'booking.created',
    pg_catalog.jsonb_build_object('bookingId', v_id, 'profileId', p_target.id));
  return pg_catalog.jsonb_build_object('id', v_id, 'payment', v_payment);
end;
$$;

create or replace function private.tta_ops_booking_status(p_actor public.tta_profiles, p_payload jsonb, p_now timestamptz)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_id text := private.tta_ops_text(p_payload->'id', 120);
  v_action text := p_payload->>'action';
  v_booking public.tta_records;
  v_target public.tta_profiles;
  v_slot jsonb;
  v_owner text;
  v_plan jsonb;
  v_makeup public.tta_records;
  v_early boolean;
  v_restored boolean := false;
  v_status text;
begin
  if p_actor.role = 'youth_athlete' then raise sqlstate 'PT403' using message = 'A guardian manages your bookings.'; end if;
  select b.* into v_booking from public.tta_records b
  where b.tenant_id = p_actor.tenant_id and b.kind = 'ops_bookings' and b.id = v_id
    and exists (
      select 1 from public.tta_profiles p
      where p.tenant_id = b.tenant_id and p.id = b.owner_id
        and (p_actor.role = 'coach' or p.id = p_actor.id
          or (p_actor.role = 'family_parent' and p.role = 'youth_athlete' and p.household_id = p_actor.household_id))
    );
  if v_booking.id is null then raise sqlstate 'PT404' using message = 'This booking is unavailable.'; end if;
  v_target := private.tta_ops_target(p_actor, v_booking.owner_id);
  v_slot := private.tta_ops_value(p_actor.tenant_id, 'ops_slots', v_booking.payload->>'slotId');
  if v_slot is null then raise sqlstate 'PT404' using message = 'This booking is unavailable.'; end if;
  if v_booking.payload->>'status' <> 'booked' then raise sqlstate 'PT409' using message = 'This booking has already been updated.'; end if;

  if v_action = 'cancel' then
    if (v_slot->>'startsAt')::timestamptz <= p_now then
      raise sqlstate 'PT409' using message = 'A session can only be canceled before it starts.';
    end if;
    v_early := (v_slot->>'startsAt')::timestamptz - p_now >= interval '12 hours';
    v_status := case when v_early then 'canceled' else 'forfeited' end;
    v_owner := coalesce(v_target.household_id, v_target.id);
    perform private.tta_ops_put(p_actor.tenant_id, 'ops_bookings', v_id, v_target.id,
      v_booking.payload || pg_catalog.jsonb_build_object('status', v_status, 'canceledAt', private.tta_ops_iso(p_now)));
    if v_early and v_booking.payload->>'payment' = 'regular' then
      v_plan := private.tta_ops_current_plan(private.tta_ops_value(p_actor.tenant_id, 'ops_plans', v_owner),
        (p_now at time zone 'America/New_York')::date);
      if v_plan is not null then
        perform private.tta_ops_put(p_actor.tenant_id, 'ops_makeups', v_id, v_owner, pg_catalog.jsonb_build_object(
          'createdAt', private.tta_ops_iso(p_now),
          'expiresAt', private.tta_ops_iso((v_plan->>'cycleEnd')::date::timestamp at time zone 'America/New_York'),
          'usedBy', null
        ));
        v_restored := true;
      end if;
    elsif v_early and v_booking.payload->>'payment' = 'makeup' then
      select r.* into v_makeup from public.tta_records r
      where r.tenant_id = p_actor.tenant_id and r.kind = 'ops_makeups' and r.owner_id = v_owner
        and r.payload->>'usedBy' = v_id and (r.payload->>'expiresAt')::timestamptz > p_now limit 1;
      if v_makeup.id is not null then
        perform private.tta_ops_put(p_actor.tenant_id, 'ops_makeups', v_makeup.id, v_owner, v_makeup.payload || '{"usedBy":null}'::jsonb);
        v_restored := true;
      end if;
    end if;
    perform private.tta_ops_audit(p_actor, v_target.id, 'booking.canceled',
      pg_catalog.jsonb_build_object('bookingId', v_id, 'profileId', v_target.id, 'status', v_status));
    return pg_catalog.jsonb_build_object('status', v_status, 'restored', v_restored);
  end if;

  if p_actor.role <> 'coach' then raise sqlstate 'PT403' using message = 'Coach access is required.'; end if;
  if v_action is null or v_action not in ('completed', 'no_show') then raise sqlstate 'PT400' using message = 'Choose an attendance status.'; end if;
  perform private.tta_ops_youth_guard(v_target);
  if (v_slot->>'endsAt')::timestamptz > p_now then raise sqlstate 'PT409' using message = 'Attendance is recorded after the session ends.'; end if;
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_bookings', v_id, v_target.id, v_booking.payload || pg_catalog.jsonb_build_object(
    'status', v_action, 'completedAt', case when v_action = 'completed' then v_slot->>'endsAt' end
  ));
  perform private.tta_ops_audit(p_actor, v_target.id, 'booking.attendance',
    pg_catalog.jsonb_build_object('bookingId', v_id, 'profileId', v_target.id, 'status', v_action));
  return pg_catalog.jsonb_build_object('status', v_action);
end;
$$;

create or replace function private.tta_ops_set_plan(
  p_actor public.tta_profiles, p_target public.tta_profiles, p_payload jsonb, p_now timestamptz
)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_owner text := coalesce(p_target.household_id, p_target.id);
  v_pack_id text := private.tta_ops_text(p_payload->'packageId', 64);
  v_pack record;
  v_plan jsonb;
  v_price int;
  v_credits int;
  v_today date := (p_now at time zone 'America/New_York')::date;
  v_start date := pg_catalog.date_trunc('month', v_today::timestamp)::date;
begin
  if p_actor.role <> 'coach' then raise sqlstate 'PT403' using message = 'Coach access is required.'; end if;
  perform private.tta_ops_youth_guard(p_target);
  select * into v_pack from private.tta_ops_package(v_pack_id);
  if p_target.role = 'coach' or v_pack.price is null then
    raise sqlstate 'PT400' using message = 'Choose an athlete and a valid package.';
  end if;
  v_price := private.tta_ops_int(p_payload->'price', v_pack.price);
  v_credits := private.tta_ops_int(p_payload->'credits', v_pack.credits);
  if v_price is null or v_price not between v_pack.min_price and v_pack.max_price or v_credits is null or v_credits not between 0 and 48 then
    raise sqlstate 'PT400' using message = 'Enter an allowed monthly rate and credit balance.';
  end if;
  v_plan := private.tta_ops_current_plan(private.tta_ops_value(p_actor.tenant_id, 'ops_plans', v_owner), v_today);
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_plans', v_owner, v_owner,
    pg_catalog.jsonb_build_object('cycleStart', v_start, 'cycleEnd', (v_start + interval '1 month')::date) ||
    coalesce(v_plan, '{}'::jsonb) ||
    pg_catalog.jsonb_build_object('packageId', v_pack_id, 'price', v_price, 'monthlyCredits', v_pack.credits, 'credits', v_credits));
  perform private.tta_ops_audit(p_actor, p_target.id, 'plan.saved',
    pg_catalog.jsonb_build_object('ownerId', v_owner, 'profileId', p_target.id, 'packageId', v_pack_id));
  return '{"ok":true}'::jsonb;
end;
$$;

create or replace function private.tta_ops_family(
  p_actor public.tta_profiles, p_target public.tta_profiles, p_action text, p_payload jsonb, p_now timestamptz
)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_name text;
  v_phone text;
  v_relationship text;
  v_record jsonb;
  v_version text := '2026-11-v1';
  v_text text := 'I confirm I am this athlete’s parent or legal guardian and authorize their participation in TTA Fitness training. I will keep their emergency contact details current and share relevant restrictions or changes with the coach.';
begin
  perform private.tta_ops_youth_guard(p_target);
  if p_target.role <> 'youth_athlete' or p_actor.role not in ('coach', 'family_parent') then
    raise sqlstate 'PT403' using message = 'The coach or a linked guardian can update this record.';
  end if;
  if p_action = 'account/safety' then
    v_name := private.tta_ops_text(p_payload->'emergencyName', 100);
    v_phone := private.tta_ops_text(p_payload->'emergencyPhone', 42);
    v_relationship := private.tta_ops_text(p_payload->'emergencyRelationship', 64);
    if v_name = '' or v_relationship = '' or pg_catalog.length(pg_catalog.regexp_replace(v_phone, '[^0-9]', '', 'g')) < 7 then
      raise sqlstate 'PT400' using message = 'Enter the emergency contact’s name, relationship and phone.';
    end if;
    perform private.tta_ops_put(p_actor.tenant_id, 'ops_safety', p_target.id, p_target.id, pg_catalog.jsonb_build_object(
      'emergencyName', v_name, 'emergencyPhone', v_phone, 'emergencyRelationship', v_relationship,
      'injuryNotes', private.tta_ops_text(p_payload->'injuryNotes', 4000), 'updatedAt', private.tta_ops_iso(p_now)
    ));
    perform private.tta_ops_audit(p_actor, p_target.id, 'profile.safeguarding.updated', pg_catalog.jsonb_build_object('profileId', p_target.id));
    return '{"ok":true}'::jsonb;
  end if;

  if p_actor.role <> 'family_parent' or p_actor.household_id is null or p_actor.household_id is distinct from p_target.household_id then
    raise sqlstate 'PT403' using message = 'A linked parent or legal guardian must sign.';
  end if;
  v_name := private.tta_ops_text(p_payload->'typedName', 120);
  if p_payload->'agreed' is distinct from 'true'::jsonb or pg_catalog.lower(v_name) is distinct from pg_catalog.lower(p_actor.full_name) then
    raise sqlstate 'PT400' using message = 'Confirm the consent and enter your full profile name.';
  end if;
  if private.tta_ops_value(p_actor.tenant_id, 'ops_consent', p_target.id)->>'signedAt' is not null then
    raise sqlstate 'PT409' using message = 'This participation consent has already been signed.';
  end if;
  v_record := pg_catalog.jsonb_build_object(
    'signedBy', p_actor.id, 'typedName', v_name, 'signedAt', private.tta_ops_iso(p_now), 'version', v_version, 'text', v_text
  );
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_consent', p_target.id, p_target.id, v_record);
  perform private.tta_ops_audit(p_actor, p_target.id, 'waiver.signed', pg_catalog.jsonb_build_object('profileId', p_target.id, 'version', v_version));
  return pg_catalog.jsonb_build_object('consent', v_record);
end;
$$;

create or replace function private.tta_ops_inbox(
  p_actor public.tta_profiles, p_action text, p_payload jsonb, p_now timestamptz
)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_room_id text := private.tta_ops_text(p_payload->'roomId', 120);
  v_room public.tta_profiles;
  v_id text;
  v_message text;
  v_attachment text;
  v_coach boolean := p_actor.role = 'coach';
  v_updated jsonb := pg_catalog.jsonb_build_object('readAt', private.tta_ops_iso(p_now));
begin
  if v_coach and v_room_id <> '' then
    select p.* into v_room from public.tta_profiles p
    where p.tenant_id = p_actor.tenant_id and p.id = v_room_id and p.role in ('client', 'family_parent');
    if v_room.id is null then raise sqlstate 'PT404' using message = 'This conversation is unavailable.'; end if;
  elsif not v_coach then
    if v_room_id <> '' and v_room_id <> p_actor.id then
      raise sqlstate 'PT404' using message = 'This conversation is unavailable.';
    end if;
    if p_actor.role in ('client', 'family_parent') then v_room := p_actor; end if;
  end if;

  if p_action = 'inbox/read' then
    if v_room.id is not null then
      update public.tta_records r set payload = r.payload || v_updated
      where r.tenant_id = p_actor.tenant_id and r.kind = 'ops_messages' and r.owner_id = v_room.id
        and (r.payload->>'readAt') is null
        and r.payload->>'direction' = case when v_coach then 'member' else 'coach' end;
    end if;
    if not v_coach then
      update public.tta_records r set payload = r.payload || v_updated
      where r.tenant_id = p_actor.tenant_id and r.kind in ('ops_announcements','ops_notices')
        and r.owner_id = p_actor.id and (r.payload->>'readAt') is null;
    end if;
    return '{"ok":true}'::jsonb;
  end if;

  if v_room.id is null then
    raise sqlstate 'PT403' using message = 'Private messaging is available to coaches, adult clients and guardians.';
  end if;
  v_message := private.tta_ops_text(p_payload->'body', 4000);
  v_attachment := nullif(private.tta_ops_text(p_payload->'attachment', 2000), '');
  if v_attachment is not null and (
    v_attachment !~* '^https://([[:alnum:]][[:alnum:].-]*|\[[0-9a-f:.]+\])(:[0-9]{1,5})?([/?#][^[:space:]]*)?$'
    or v_attachment ~ '[[:cntrl:]]' or pg_catalog.strpos(v_attachment, pg_catalog.chr(92)) > 0
  ) then
    raise sqlstate 'PT400' using message = 'Enter a valid HTTPS attachment link.';
  end if;
  if v_message = '' and v_attachment is null then raise sqlstate 'PT400' using message = 'Enter a message or attachment.'; end if;
  v_id := pg_catalog.gen_random_uuid()::text;
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_messages', v_id, v_room.id, pg_catalog.jsonb_build_object(
    'direction', case when v_coach then 'coach' else 'member' end,
    'coachId', case when v_coach then p_actor.id else v_room.payload->>'assignedCoachId' end,
    'author', p_actor.full_name, 'body', v_message, 'attachment', v_attachment, 'createdAt', private.tta_ops_iso(p_now), 'readAt', null
  ));
  return pg_catalog.jsonb_build_object('id', v_id);
end;
$$;

create or replace function private.tta_ops_group_allowed(p_group jsonb, p_role text)
returns boolean language sql immutable security invoker set search_path = ''
as $$
  select coalesce((p_group->>'active') = 'true' and p_role <> 'coach' and (
    p_group->>'audience' = 'all' or (p_group->>'audience' = 'families' and p_role = 'family_parent')
    or (p_group->>'audience' = 'adults' and p_role = 'client')
    or (p_group->>'audience' = 'youth' and p_role = 'youth_athlete')
  ), false);
$$;

create or replace function private.tta_ops_group(p_actor public.tta_profiles, p_payload jsonb, p_now timestamptz)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_id text := private.tta_ops_text(p_payload->'groupId', 120);
  v_action text := p_payload->>'action';
  v_group jsonb := private.tta_ops_value(p_actor.tenant_id, 'ops_groups', v_id);
  v_enrollment text;
  v_title text;
  v_audience text;
begin
  if v_action in ('join','leave') then
    if p_actor.role = 'coach' then raise sqlstate 'PT403' using message = 'The coach manages group availability.'; end if;
    if not private.tta_ops_group_allowed(v_group, p_actor.role) then
      raise sqlstate 'PT404' using message = 'This group is unavailable.';
    end if;
    v_enrollment := p_actor.id || '-' || v_id;
    if v_action = 'join' then
      perform private.tta_ops_put(p_actor.tenant_id, 'ops_enrollments', v_enrollment, p_actor.id,
        pg_catalog.jsonb_build_object('groupId', v_id, 'joinedAt', private.tta_ops_iso(p_now)));
    else
      delete from public.tta_records r
      where r.tenant_id = p_actor.tenant_id and r.kind = 'ops_enrollments' and r.id = v_enrollment and r.owner_id = p_actor.id;
    end if;
    return '{"ok":true}'::jsonb;
  end if;
  if p_actor.role <> 'coach' then raise sqlstate 'PT403' using message = 'Coach access is required.'; end if;
  if v_id <> '' and v_group is null then raise sqlstate 'PT404' using message = 'This group is unavailable.'; end if;
  if v_action in ('archive','restore') then
    if v_group is null then raise sqlstate 'PT404' using message = 'This group is unavailable.'; end if;
    perform private.tta_ops_put(p_actor.tenant_id, 'ops_groups', v_id, null,
      v_group || pg_catalog.jsonb_build_object('active', v_action = 'restore'));
    return '{"ok":true}'::jsonb;
  end if;
  v_title := private.tta_ops_text(p_payload->'title', 100);
  v_audience := private.tta_ops_text(p_payload->'audience', 24);
  if v_title = '' or v_audience not in ('all','families','adults','youth') then
    raise sqlstate 'PT400' using message = 'Enter a group name and select an audience.';
  end if;
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_groups', coalesce(nullif(v_id, ''), pg_catalog.gen_random_uuid()::text), null,
    pg_catalog.jsonb_build_object(
      'title', v_title, 'audience', v_audience, 'description', private.tta_ops_text(p_payload->'description', 300),
      'active', coalesce((v_group->>'active')::boolean, true)
    ));
  return '{"ok":true}'::jsonb;
end;
$$;

create or replace function private.tta_ops_broadcast(p_actor public.tta_profiles, p_payload jsonb, p_now timestamptz)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_id text := pg_catalog.gen_random_uuid()::text;
  v_title text := private.tta_ops_text(p_payload->'title', 100);
  v_body text := private.tta_ops_text(p_payload->'body', 4000);
  v_audience text := private.tta_ops_text(p_payload->'audience', 120);
  v_group_id text;
  v_group jsonb;
  v_item jsonb;
  v_count int;
begin
  if p_actor.role <> 'coach' then raise sqlstate 'PT403' using message = 'Coach access is required.'; end if;
  if v_title = '' or v_body = '' then raise sqlstate 'PT400' using message = 'Enter the announcement title and message.'; end if;
  if pg_catalog.left(v_audience, 6) = 'group:' then
    v_group_id := pg_catalog.substr(v_audience, 7);
    v_group := private.tta_ops_value(p_actor.tenant_id, 'ops_groups', v_group_id);
    if coalesce(v_group->>'active', 'false') <> 'true' then raise sqlstate 'PT404' using message = 'The announcement audience is unavailable.'; end if;
  elsif v_audience not in ('families','adults','all') then
    raise sqlstate 'PT404' using message = 'The announcement audience is unavailable.';
  end if;
  v_item := pg_catalog.jsonb_build_object(
    'title', v_title, 'body', v_body, 'author', p_actor.full_name, 'groupTitle', v_group->>'title',
    'createdAt', private.tta_ops_iso(p_now), 'readAt', null
  );
  insert into public.tta_records(tenant_id, kind, id, owner_id, payload)
  select p_actor.tenant_id, 'ops_announcements', v_id || '-' || p.id, p.id, v_item
  from public.tta_profiles p
  where p.tenant_id = p_actor.tenant_id and p.status = 'active'
    and (p.role <> 'youth_athlete' or private.tta_youth_allowed(p.tenant_id, p.id))
    and (
      (v_group_id is not null and private.tta_ops_group_allowed(v_group, p.role) and exists (
        select 1 from public.tta_records r
        where r.tenant_id = p.tenant_id and r.kind = 'ops_enrollments' and r.owner_id = p.id
          and r.payload->>'groupId' = v_group_id and (r.payload->>'joinedAt') is not null
      ))
      or (v_group_id is null and (
        (v_audience = 'families' and p.role = 'family_parent') or (v_audience = 'adults' and p.role = 'client')
        or (v_audience = 'all' and p.role in ('client','family_parent'))
      ))
    );
  get diagnostics v_count = row_count;
  if v_count = 0 then raise sqlstate 'PT409' using message = 'There are no eligible recipients in that audience.'; end if;
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_broadcasts', v_id, p_actor.id,
    v_item || pg_catalog.jsonb_build_object('audience', v_audience, 'recipientCount', v_count));
  perform private.tta_ops_audit(p_actor, p_actor.id, 'broadcast.sent',
    pg_catalog.jsonb_build_object('id', v_id, 'audience', v_audience, 'recipientCount', v_count));
  return pg_catalog.jsonb_build_object('count', v_count);
end;
$$;

create or replace function private.tta_ops_set_automation(p_actor public.tta_profiles, p_payload jsonb)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_id text := p_payload->>'id';
  v_enabled boolean := p_payload->'enabled' = 'true'::jsonb;
  v_config jsonb := coalesce(private.tta_ops_value(p_actor.tenant_id, 'ops_configuration', 'automations'), '{}'::jsonb);
  v_disabled jsonb := coalesce(v_config->'disabled', '[]'::jsonb);
begin
  if p_actor.role <> 'coach' then raise sqlstate 'PT403' using message = 'Coach access is required.'; end if;
  if v_id is null or v_id not in ('welcome','weekly','recovery','streak') or pg_catalog.jsonb_typeof(p_payload->'enabled') is distinct from 'boolean' then
    raise sqlstate 'PT400' using message = 'Choose an automation and status.';
  end if;
  v_disabled := v_disabled - v_id;
  if not v_enabled then v_disabled := v_disabled || pg_catalog.jsonb_build_array(v_id); end if;
  perform private.tta_ops_put(p_actor.tenant_id, 'ops_configuration', 'automations', null,
    v_config || pg_catalog.jsonb_build_object('disabled', v_disabled));
  perform private.tta_ops_audit(p_actor, p_actor.id, 'autoflow.updated', pg_catalog.jsonb_build_object('id', v_id, 'enabled', v_enabled));
  return '{"ok":true}'::jsonb;
end;
$$;

create or replace function private.tta_operation_impl(p_action text, p_payload jsonb, p_subject text)
returns jsonb language plpgsql security definer set search_path = ''
as $$
declare
  v_actor public.tta_profiles := private.tta_actor();
  v_target public.tta_profiles;
  v_now timestamptz;
begin
  if v_actor.id is null or v_actor.status <> 'active' then raise sqlstate 'PT401' using message = 'Sign in to continue.'; end if;
  if pg_catalog.jsonb_typeof(p_payload) is distinct from 'object' then
    raise sqlstate 'PT400' using message = 'Provide the form details.';
  end if;
  perform private.tta_lock_tenant(v_actor.tenant_id);
  v_actor := private.tta_actor();
  if v_actor.id is null or v_actor.status <> 'active' then raise sqlstate 'PT401' using message = 'Sign in to continue.'; end if;
  v_now := pg_catalog.clock_timestamp();
  if p_action in ('booking', 'account/plan', 'account/safety', 'account/consent') then
    v_target := private.tta_ops_target(v_actor, coalesce(nullif(p_subject, ''), private.tta_ops_text(p_payload->'profileId', 120)));
  end if;
  case p_action
    when 'slot' then return private.tta_ops_set_slot(v_actor, p_payload, v_now);
    when 'booking' then return private.tta_ops_book(v_actor, v_target, p_payload, v_now);
    when 'booking/status' then return private.tta_ops_booking_status(v_actor, p_payload, v_now);
    when 'account/plan' then return private.tta_ops_set_plan(v_actor, v_target, p_payload, v_now);
    when 'account/safety' then return private.tta_ops_family(v_actor, v_target, p_action, p_payload, v_now);
    when 'account/consent' then return private.tta_ops_family(v_actor, v_target, p_action, p_payload, v_now);
    when 'messages' then return private.tta_ops_inbox(v_actor, p_action, p_payload, v_now);
    when 'inbox/read' then return private.tta_ops_inbox(v_actor, p_action, p_payload, v_now);
    when 'groups' then return private.tta_ops_group(v_actor, p_payload, v_now);
    when 'broadcast' then return private.tta_ops_broadcast(v_actor, p_payload, v_now);
    when 'automations' then return private.tta_ops_set_automation(v_actor, p_payload);
    else raise sqlstate 'PT404' using message = 'That operation is unavailable.';
  end case;
end;
$$;

create or replace function private.tta_capacity_impl()
returns jsonb language plpgsql stable security definer set search_path = ''
as $$
declare
  v_actor public.tta_profiles := private.tta_actor();
  v_result jsonb;
begin
  if v_actor.id is null or v_actor.status <> 'active' then raise sqlstate 'PT401' using message = 'Sign in to continue.'; end if;
  select coalesce(pg_catalog.jsonb_object_agg(slots.id, private.tta_ops_count(v_actor.tenant_id, slots.id)), '{}'::jsonb)
  into v_result from public.tta_records slots
  where slots.tenant_id = v_actor.tenant_id and slots.kind = 'ops_slots'
    and (v_actor.role <> 'youth_athlete' or exists (
      select 1 from public.tta_records b
      where b.tenant_id = slots.tenant_id and b.kind = 'ops_bookings' and b.owner_id = v_actor.id
        and b.payload->>'slotId' = slots.id
    ));
  return v_result;
end;
$$;

create or replace function public.tta_operation(p_action text, p_payload jsonb, p_subject text)
returns jsonb language sql security invoker set search_path = ''
as $$
  select private.tta_operation_impl(p_action, p_payload, p_subject);
$$;

create or replace function public.tta_capacity()
returns jsonb language sql stable security invoker set search_path = ''
as $$
  select private.tta_capacity_impl();
$$;

create or replace function private.tta_ops_parse_time(p_value text)
returns timestamptz language plpgsql stable security invoker set search_path = ''
as $$
begin
  if not coalesce(p_value ~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]{1,6})?(Z|[+-][0-9]{2}:[0-9]{2})$', false) then return null; end if;
  return p_value::timestamptz;
exception when datetime_field_overflow or invalid_datetime_format then
  return null;
end;
$$;

create or replace function private.tta_ops_notice(
  p_tenant uuid, p_member text, p_rule text, p_key text, p_title text, p_body text, p_now timestamptz
)
returns int language plpgsql security invoker set search_path = ''
as $$
declare
  v_id text := p_member || '-' || p_rule || '-' || p_key;
  v_inserted int;
begin
  if pg_catalog.char_length(v_id) > 240 then
    v_id := pg_catalog.left(p_member, 120) || '-' || p_rule || '-' ||
      pg_catalog.encode(pg_catalog.sha256(pg_catalog.convert_to(v_id, 'UTF8')), 'hex');
  end if;
  insert into public.tta_records(tenant_id, kind, id, owner_id, payload)
  values (p_tenant, 'ops_notices', v_id, p_member,
    pg_catalog.jsonb_build_object('rule', p_rule, 'title', p_title, 'body', p_body, 'createdAt', private.tta_ops_iso(p_now), 'readAt', null))
  on conflict (tenant_id, kind, id) do nothing;
  get diagnostics v_inserted = row_count;
  return v_inserted;
end;
$$;

create or replace function private.tta_ops_reminders(p_tenant uuid, p_now timestamptz)
returns jsonb language plpgsql security invoker set search_path = ''
as $$
declare
  v_member public.tta_profiles;
  v_enabled jsonb;
  v_today date := (p_now at time zone 'America/New_York')::date;
  v_day date;
  v_week date;
  v_due timestamptz;
  v_onboard timestamptz;
  v_sessions jsonb;
  v_session record;
  v_previous date;
  v_streak int;
  v_delivered int := 0;
  v_renewed int;
begin
  perform private.tta_lock_tenant(p_tenant);
  v_enabled := coalesce(private.tta_ops_value(p_tenant, 'ops_configuration', 'automations')->'disabled', '[]'::jsonb);
  for v_member in
    select p.* from public.tta_profiles p where p.tenant_id = p_tenant and p.status = 'active' and p.role <> 'coach'
      and (p.role <> 'youth_athlete' or private.tta_youth_allowed(p.tenant_id, p.id))
  loop
    v_onboard := least(v_member.created_at, p_now);
    insert into public.tta_records(tenant_id, kind, id, owner_id, payload)
    values (p_tenant, 'ops_onboarding', v_member.id, v_member.id, pg_catalog.jsonb_build_object('createdAt', private.tta_ops_iso(v_onboard)))
    on conflict (tenant_id, kind, id) do nothing;
    v_onboard := coalesce(private.tta_ops_parse_time(private.tta_ops_value(p_tenant, 'ops_onboarding', v_member.id)->>'createdAt'), v_onboard);

    if not (v_enabled ? 'welcome') then
      v_delivered := v_delivered + private.tta_ops_notice(p_tenant, v_member.id, 'welcome', 'init',
        'Welcome to TTA Fitness Hub', 'Open your training calendar to see what’s next. Coach Z will share updates here as you get started.', v_onboard);
      if v_member.role in ('client','family_parent') then
        insert into public.tta_records(tenant_id, kind, id, owner_id, payload)
        values (p_tenant, 'ops_messages', 'welcome-' || v_member.id, v_member.id, pg_catalog.jsonb_build_object(
          'direction', 'coach', 'coachId', v_member.payload->>'assignedCoachId', 'author', 'TTA Fitness Hub',
          'body', 'Welcome to TTA Fitness Hub. You can use this thread to reach Coach Z any time.',
          'attachment', null, 'createdAt', private.tta_ops_iso(v_onboard), 'readAt', null
        )) on conflict (tenant_id, kind, id) do nothing;
      end if;
    end if;

    if v_member.role <> 'family_parent' and not (v_enabled ? 'weekly') then
      for v_day in select v_today - offset_day from pg_catalog.generate_series(0, 6) as dates(offset_day) loop
        if extract(isodow from v_day) not in (5, 7) then continue; end if;
        v_due := (v_day + time '16:00') at time zone 'America/New_York';
        if v_due > p_now or v_due < v_onboard then continue; end if;
        v_week := pg_catalog.date_trunc('week', v_day::timestamp)::date;
        if exists (
          select 1 from public.tta_records r
          where r.tenant_id = p_tenant and r.kind = 'checkins' and r.owner_id = v_member.id
            and pg_catalog.date_trunc('week', private.tta_ops_parse_time(r.payload->>'submittedAt') at time zone 'America/New_York')::date = v_week
        ) then continue; end if;
        v_delivered := v_delivered + private.tta_ops_notice(p_tenant, v_member.id, 'weekly', v_day::text,
          'Weekly check-in', 'Tell Coach Z about your energy, soreness and how your lifts felt this week.', v_due);
      end loop;
    end if;

    if (v_enabled ? 'recovery') and (v_enabled ? 'streak') then continue; end if;
    with sessions as (
      select 'workout-' || w.id as id, private.tta_ops_parse_time(w.payload->>'completedAt') as completed_at
      from public.tta_records w where w.tenant_id = p_tenant and w.kind = 'workoutLogs' and w.owner_id = v_member.id
      union all
      select 'booking-' || b.id, private.tta_ops_parse_time(b.payload->>'completedAt')
      from public.tta_records b
      join public.tta_records slot on slot.tenant_id = b.tenant_id and slot.kind = 'ops_slots' and slot.id = b.payload->>'slotId'
      where b.tenant_id = p_tenant and b.kind = 'ops_bookings' and b.owner_id = v_member.id
        and b.payload->>'status' = 'completed' and slot.payload->>'kind' <> 'Consultation'
    )
    select coalesce(pg_catalog.jsonb_agg(pg_catalog.jsonb_build_object('id', s.id, 'at', s.completed_at)), '[]'::jsonb)
      into v_sessions from sessions s where s.completed_at <= p_now;

    if not (v_enabled ? 'recovery') then
      for v_session in select x.value->>'id' as id, (x.value->>'at')::timestamptz + interval '48 hours' as due
        from pg_catalog.jsonb_array_elements(v_sessions) x
      loop
        if v_session.due <= p_now and v_session.due >= p_now - interval '30 days' then
          v_delivered := v_delivered + private.tta_ops_notice(p_tenant, v_member.id, 'recovery', v_session.id,
            '48-hour recovery check', 'How are you feeling after your session? Log any lingering soreness or tightness in your check-in.', v_session.due);
        end if;
      end loop;
    end if;

    if not (v_enabled ? 'streak') then
      v_previous := null;
      v_streak := 0;
      for v_week in
        select distinct pg_catalog.date_trunc('week', (x.value->>'at')::timestamptz at time zone 'America/New_York')::date as week
        from pg_catalog.jsonb_array_elements(v_sessions) x order by week
      loop
        v_streak := case when v_previous + 7 = v_week then v_streak + 1 else 1 end;
        v_previous := v_week;
        if v_streak in (2, 4, 8) then
          v_delivered := v_delivered + private.tta_ops_notice(p_tenant, v_member.id, 'streak', v_streak::text,
            v_streak || '-week training streak', 'You logged training for ' || v_streak || ' consecutive weeks. Keep building on it.', p_now);
        end if;
      end loop;
    end if;
  end loop;

  update public.tta_records r set payload = private.tta_ops_current_plan(r.payload, v_today)
  where r.tenant_id = p_tenant and r.kind = 'ops_plans' and (r.payload->>'cycleEnd')::date <= v_today;
  get diagnostics v_renewed = row_count;
  return pg_catalog.jsonb_build_object('delivered', v_delivered, 'renewedPlans', v_renewed);
end;
$$;

-- Only the two checked entry points are callable by authenticated users.
revoke all on function
  private.tta_ops_iso(timestamptz),
  private.tta_ops_value(uuid, text, text),
  private.tta_ops_put(uuid, text, text, text, jsonb),
  private.tta_ops_audit(public.tta_profiles, text, text, jsonb),
  private.tta_ops_text(jsonb, int),
  private.tta_ops_int(jsonb, int),
  private.tta_ops_package(text),
  private.tta_ops_current_plan(jsonb, date),
  private.tta_ops_count(uuid, text),
  private.tta_ops_target(public.tta_profiles, text),
  private.tta_ops_youth_guard(public.tta_profiles),
  private.tta_ops_set_slot(public.tta_profiles, jsonb, timestamptz),
  private.tta_ops_book(public.tta_profiles, public.tta_profiles, jsonb, timestamptz),
  private.tta_ops_booking_status(public.tta_profiles, jsonb, timestamptz),
  private.tta_ops_set_plan(public.tta_profiles, public.tta_profiles, jsonb, timestamptz),
  private.tta_ops_family(public.tta_profiles, public.tta_profiles, text, jsonb, timestamptz),
  private.tta_ops_inbox(public.tta_profiles, text, jsonb, timestamptz),
  private.tta_ops_group_allowed(jsonb, text),
  private.tta_ops_group(public.tta_profiles, jsonb, timestamptz),
  private.tta_ops_broadcast(public.tta_profiles, jsonb, timestamptz),
  private.tta_ops_set_automation(public.tta_profiles, jsonb),
  private.tta_ops_parse_time(text),
  private.tta_ops_notice(uuid, text, text, text, text, text, timestamptz),
  private.tta_ops_reminders(uuid, timestamptz)
from public, anon, authenticated;

revoke all on function private.tta_operation_impl(text, jsonb, text), private.tta_capacity_impl(),
  public.tta_operation(text, jsonb, text), public.tta_capacity()
from public, anon, authenticated;
grant execute on function private.tta_operation_impl(text, jsonb, text), private.tta_capacity_impl(),
  public.tta_operation(text, jsonb, text), public.tta_capacity()
to authenticated;
commit;


-- Generated by scripts/catalog-sql.mjs from the TTA movement and program library.
begin;

create table if not exists private.tta_catalogue (
  kind text not null,
  id text not null,
  payload jsonb not null,
  primary key (kind, id)
);
revoke all on private.tta_catalogue from public, anon, authenticated;

insert into private.tta_catalogue (kind, id, payload)
select seed.kind, seed.id, seed.payload
from jsonb_to_recordset($tta_catalogue$[{"kind":"trainingExercises","id":"mini-band-squat","payload":{"name":"Mini-Band Squat","category":"Mobility","primaryMuscle":"Glutes","secondaryMuscles":[],"sports":["basketball","football"],"equipment":"Mini-Band","setup":"Place the band above the knees.","execution":"Track knees over the middle toes as you sit between the hips.","videoUrl":"https://www.youtube.com/watch?v=GtA7R8XTM3c","regressions":[],"progressions":[],"videoDescription":"Squat with a mini-band above your knees, keeping gentle outward pressure as you lower and stand.","videoSource":"QuickCoach","videoVariant":"","muscleGroups":["glutes","abductors","quads"]}},{"kind":"trainingExercises","id":"mini-band-clamshell","payload":{"name":"Mini-Band Clamshell","category":"Mobility","primaryMuscle":"Glutes","secondaryMuscles":[],"sports":["basketball"],"equipment":"Mini-Band","setup":"Lie on your side with knees bent and hips stacked.","execution":"Open the top knee while keeping your pelvis still.","videoUrl":"https://www.youtube.com/watch?v=n2Dzkz6wnRU","regressions":[],"progressions":[],"videoDescription":"Lie on your side with your knees bent and open the top knee while keeping your feet together and hips stacked.","videoSource":"Elite Performance Institute","videoVariant":"","muscleGroups":["glutes","abductors"]}},{"kind":"trainingExercises","id":"90-90-hip-switch","payload":{"name":"90/90 Hip Switch","category":"Mobility","primaryMuscle":"Hips","secondaryMuscles":[],"sports":["basketball","boxing","olympic_lifting","wrestling"],"equipment":"Bodyweight","setup":"Sit tall with both knees bent.","execution":"Let both knees rotate together through a comfortable range.","videoUrl":"https://www.youtube.com/watch?v=GC7YJ217uoU","regressions":[],"progressions":[],"videoDescription":"Sit tall with both knees bent and turn them together from one 90-degree hip position to the other.","videoSource":"JSWFitness Personal Training","videoVariant":"","muscleGroups":["adductors","glutes","hip_flexors"]}},{"kind":"trainingExercises","id":"piriformis-figure-four-stretch","payload":{"name":"Piriformis Figure-Four Stretch","category":"Mobility","primaryMuscle":"Glutes","secondaryMuscles":[],"sports":["basketball","wrestling"],"equipment":"Bodyweight","setup":"Lie on your back and cross one ankle over the opposite knee.","execution":"Gently draw the supporting leg toward you and breathe without forcing range.","videoUrl":"https://www.youtube.com/watch?v=hFBH15tQimA","regressions":[],"progressions":[],"videoDescription":"Cross one ankle over the opposite knee and gently draw the uncrossed leg closer until you feel a stretch.","videoSource":"Physical Therapy First","videoVariant":"","muscleGroups":["glutes"]}},{"kind":"trainingExercises","id":"hip-flexor-stretch","payload":{"name":"Hip Flexor Stretch","category":"Mobility","primaryMuscle":"Hips","secondaryMuscles":[],"sports":["basketball","boxing","olympic_lifting"],"equipment":"Bodyweight","setup":"Start in a half-kneeling stance with ribs stacked.","execution":"Squeeze the rear glute and shift slightly forward.","videoUrl":"https://www.youtube.com/watch?v=F55tzqJggAY","regressions":[],"progressions":[],"videoDescription":"From half kneeling, lightly tuck your pelvis and shift forward until you feel a stretch at the rear hip.","videoSource":"B3 Physical Therapy","videoVariant":"","muscleGroups":["hip_flexors"]}},{"kind":"trainingExercises","id":"ankle-rock","payload":{"name":"Ankle Rock","category":"Mobility","primaryMuscle":"Ankles","secondaryMuscles":[],"sports":["basketball","olympic_lifting","powerlifting"],"equipment":"Bodyweight","setup":"Set one foot flat in front of you.","execution":"Move the knee forward above the toes while keeping the heel down.","videoUrl":"https://www.youtube.com/watch?v=Hm_Iu72bJJg","regressions":[],"progressions":[],"videoDescription":"Rock your knee forward over your toes, then ease back while keeping the front heel grounded.","videoSource":"80/20 Endurance","videoVariant":"The demo uses a half-kneeling setup.","muscleGroups":["calves"]}},{"kind":"trainingExercises","id":"thoracic-open-book","payload":{"name":"Thoracic Open Book","category":"Mobility","primaryMuscle":"Upper back","secondaryMuscles":[],"sports":["boxing","olympic_lifting","wrestling"],"equipment":"Bodyweight","setup":"Lie on your side with hips and knees stacked.","execution":"Sweep the top arm open and rotate through your upper back.","videoUrl":"https://www.youtube.com/watch?v=XwYRaloCdr8","regressions":[],"progressions":[],"videoDescription":"Lie on your side and sweep the top arm open, rotating through your upper back while your knees stay in place.","videoSource":"Physical Therapy First","videoVariant":"The demo supports the top leg on a foam roller.","muscleGroups":["upper_back","obliques","back","core"]}},{"kind":"trainingExercises","id":"deadbug","payload":{"name":"Deadbug","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["boxing","powerlifting"],"equipment":"Bodyweight","setup":"Lie on your back with arms up and knees over hips.","execution":"Exhale as opposite arm and leg extend without arching your back.","videoUrl":"https://www.youtube.com/watch?v=aACUHaCSMzs","regressions":[],"progressions":["Ab Wheel Rollout"],"videoDescription":"Lie on your back and extend the opposite arm and leg together while keeping your trunk steady.","videoSource":"Revival Performance Physical Therapy","videoVariant":"","muscleGroups":["core"]}},{"kind":"trainingExercises","id":"glute-bridge","payload":{"name":"Glute Bridge","category":"Strength","primaryMuscle":"Glutes","secondaryMuscles":["Trunk"],"sports":["basketball","football","powerlifting","wrestling"],"equipment":"Bodyweight","setup":"Lie on your back with feet flat and knees bent.","execution":"Press through your feet and finish with hips extended and ribs down.","videoUrl":"https://youtu.be/qcuepu4dPF4","regressions":[],"progressions":[],"videoDescription":"With both feet planted, squeeze your glutes to lift your hips, then lower slowly without arching your back.","videoSource":"Cornell University Athletics","videoVariant":"","muscleGroups":["glutes","hamstrings"]}},{"kind":"trainingExercises","id":"barbell-back-or-front-squat","payload":{"name":"Barbell Back or Front Squat","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball","football","olympic_lifting","powerlifting"],"equipment":"Barbell","setup":"Set the bar securely and brace before descending.","execution":"Keep foot pressure even and drive up with knees tracking over toes.","videoUrl":"https://www.youtube.com/watch?v=ultWZbUMPL8","regressions":["Goblet Squat to Box"],"progressions":[],"videoDescription":"Brace with the bar racked across your upper back or front shoulders, then squat and stand through both feet.","videoSource":"CrossFit","videoVariant":"The demo shows the barbell back squat.","muscleGroups":["quads","glutes","adductors"]}},{"kind":"trainingExercises","id":"trap-bar-deadlift","payload":{"name":"Trap Bar Deadlift","category":"Strength","primaryMuscle":"Posterior chain","secondaryMuscles":["Trunk"],"sports":["basketball","football","powerlifting","wrestling"],"equipment":"Trap Bar","setup":"Stand inside the bar and grip both handles evenly.","execution":"Brace, push the floor away, and stand tall without leaning back.","videoUrl":"https://www.youtube.com/watch?v=YocbPpmfUeY","regressions":["Elevated Trap Bar Deadlift","Bodyweight Hip Hinge"],"progressions":[],"videoDescription":"Grip the handles from inside the trap bar, brace, and drive through the floor to stand tall.","videoSource":"Rogue Fitness","videoVariant":"The demo uses the low handles.","muscleGroups":["glutes","hamstrings","lower_back","quads","upper_back","forearms","back"]}},{"kind":"trainingExercises","id":"barbell-bench-press","payload":{"name":"Barbell Bench Press","category":"Strength","primaryMuscle":"Chest","secondaryMuscles":["Trunk"],"sports":["football","powerlifting"],"equipment":"Barbell","setup":"Set your feet and pull your shoulder blades against the bench.","execution":"Lower with control and press up while maintaining upper-back tension.","videoUrl":"https://www.youtube.com/watch?v=wzq57DB5Ppg","regressions":[],"progressions":[],"videoDescription":"Plant your feet, lower the bar toward your chest with control, and press while keeping your upper back steady.","videoSource":"Rogue Fitness","videoVariant":"","muscleGroups":["chest","shoulders","triceps"]}},{"kind":"trainingExercises","id":"chest-supported-row","payload":{"name":"Chest-Supported Row","category":"Strength","primaryMuscle":"Upper back","secondaryMuscles":["Trunk"],"sports":["boxing","olympic_lifting","powerlifting"],"equipment":"Dumbbell","setup":"Set your chest on an incline bench and let the arms hang.","execution":"Pull elbows toward the hips without lifting your chest.","videoUrl":"https://www.youtube.com/watch?v=0-DXJiceG-0","regressions":[],"progressions":[],"videoDescription":"Rest your chest on an incline bench and pull the dumbbells toward your hips without lifting your chest.","videoSource":"OPEX Fitness","videoVariant":"","muscleGroups":["upper_back","lats","biceps","forearms","back"]}},{"kind":"trainingExercises","id":"weighted-hanging-leg-raise","payload":{"name":"Weighted Hanging Leg Raise","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["boxing","wrestling"],"equipment":"Bodyweight","setup":"Start from a stable hang with shoulders engaged.","execution":"Tilt your pelvis and lift your legs without swinging.","videoUrl":"https://www.youtube.com/watch?v=8Qe0DsFgILo","regressions":["Bent-Knee Raise"],"progressions":[],"videoDescription":"From a steady hang, lift your legs against added resistance and lower them slowly without swinging.","videoSource":"Bourne Fit","videoVariant":"","muscleGroups":["core","hip_flexors"]}},{"kind":"trainingExercises","id":"ab-wheel-rollout","payload":{"name":"Ab Wheel Rollout","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["olympic_lifting","powerlifting"],"equipment":"Bodyweight","setup":"Begin kneeling with the wheel under your shoulders.","execution":"Roll forward only as far as you can keep your ribs and pelvis stacked.","videoUrl":"https://youtu.be/BOLffwrnfBY","regressions":["Deadbug"],"progressions":[],"videoDescription":"Roll the wheel forward from kneeling while keeping your ribs and pelvis aligned, then draw it back.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["core"]}},{"kind":"trainingExercises","id":"barbell-rdl","payload":{"name":"Barbell RDL","category":"Strength","primaryMuscle":"Hamstrings","secondaryMuscles":["Trunk"],"sports":["basketball","football","olympic_lifting","powerlifting","wrestling"],"equipment":"Barbell","setup":"Stand tall with the bar at the front of your thighs.","execution":"Reach hips back and keep the bar close while maintaining a neutral spine.","videoUrl":"https://youtu.be/n438COsxc5k","regressions":[],"progressions":[],"videoDescription":"Hinge at your hips with soft knees, keeping the bar close to your legs as you lower and stand.","videoSource":"Cornell University Athletics","videoVariant":"","muscleGroups":["hamstrings","glutes","lower_back","back"]}},{"kind":"trainingExercises","id":"db-bulgarian-split-squat","payload":{"name":"DB Bulgarian Split Squat","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball","football","powerlifting","wrestling"],"equipment":"Dumbbell","setup":"Rest the rear foot on a bench and plant the front foot.","execution":"Lower with control and push through the front foot.","videoUrl":"https://www.youtube.com/watch?v=FAN2oQyHgBw","regressions":["Bodyweight Split Squat"],"progressions":[],"videoDescription":"With dumbbells at your sides and the rear foot raised, lower under control and push through the front foot.","videoSource":"Rehab My Patient","videoVariant":"","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"standing-overhead-db-press","payload":{"name":"Standing Overhead DB Press","category":"Strength","primaryMuscle":"Shoulders","secondaryMuscles":["Trunk"],"sports":["boxing","football","olympic_lifting"],"equipment":"Dumbbell","setup":"Hold the dumbbells at shoulder level with ribs stacked.","execution":"Press overhead without leaning backward.","videoUrl":"https://www.youtube.com/watch?v=0blW-ZxEunk","regressions":[],"progressions":[],"videoDescription":"Press the dumbbells from shoulder height to overhead while standing tall, then lower them with control.","videoSource":"FitSW","videoVariant":"","muscleGroups":["shoulders","triceps"]}},{"kind":"trainingExercises","id":"lat-pulldown-or-pull-up","payload":{"name":"Lat Pulldown or Pull-Up","category":"Strength","primaryMuscle":"Lats","secondaryMuscles":["Trunk"],"sports":["powerlifting","wrestling"],"equipment":"Cable","setup":"Set your grip and begin with shoulders controlled.","execution":"Lead with your elbows and lower smoothly.","videoUrl":"https://youtu.be/t_UHWWmZcNI","regressions":[],"progressions":[],"videoDescription":"Drive your elbows down to pull the cable bar toward your chest or raise yourself toward a pull-up bar.","videoSource":"Cornell University Athletics","videoVariant":"The demo shows the neutral-grip pull-up option.","muscleGroups":["lats","biceps","forearms","back"]}},{"kind":"trainingExercises","id":"pallof-press","payload":{"name":"Pallof Press","category":"Core","primaryMuscle":"Rotational stability","secondaryMuscles":[],"sports":["basketball","boxing","football","wrestling"],"equipment":"Cable","setup":"Stand sideways to the cable with soft knees.","execution":"Press straight out and resist rotation through the trunk.","videoUrl":"https://www.youtube.com/watch?v=WLhTS3TXdPw","regressions":[],"progressions":[],"videoDescription":"Stand side-on to the cable and press the handle forward while keeping your chest and hips facing ahead.","videoSource":"Physical Therapy First","videoVariant":"","muscleGroups":["obliques","core"]}},{"kind":"trainingExercises","id":"decline-weighted-sit-up","payload":{"name":"Decline Weighted Sit-Up","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["powerlifting"],"equipment":"Bench","setup":"Secure your feet and hold the load close to your chest.","execution":"Curl up under control without pulling on your neck.","videoUrl":"https://www.youtube.com/watch?v=qjfHLvhgtI4","regressions":[],"progressions":[],"videoDescription":"With your feet secured to a decline bench, hold the weight at your chest as you sit up and lower.","videoSource":"ThriveTraining","videoVariant":"","muscleGroups":["core"]}},{"kind":"trainingExercises","id":"goblet-squat-to-box","payload":{"name":"Goblet Squat to Box","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball","olympic_lifting"],"equipment":"Dumbbell","setup":"Hold the dumbbell at your chest and stand in front of a box.","execution":"Sit back to touch the box lightly and drive through both feet.","videoUrl":"https://www.youtube.com/watch?v=n-r0MZzPt_s","regressions":[],"progressions":["Goblet Squat","Barbell Back or Front Squat"],"videoDescription":"Hold a dumbbell at chest height, squat until you lightly touch the box, then stand through both feet.","videoSource":"Performance Herts","videoVariant":"","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"barbell-hip-thrust","payload":{"name":"Barbell Hip Thrust","category":"Strength","primaryMuscle":"Glutes","secondaryMuscles":["Trunk"],"sports":["football","powerlifting"],"equipment":"Barbell","setup":"Set your upper back against a stable bench and pad the bar.","execution":"Drive through your heels and finish without arching the lower back.","videoUrl":"https://www.youtube.com/watch?v=wnbD-5d8tJM","regressions":[],"progressions":[],"videoDescription":"Rest your upper back against a bench and drive through your feet to lift the bar with your hips.","videoSource":"OPEX Fitness","videoVariant":"","muscleGroups":["glutes","hamstrings"]}},{"kind":"trainingExercises","id":"incline-db-bench-press","payload":{"name":"Incline DB Bench Press","category":"Strength","primaryMuscle":"Chest","secondaryMuscles":["Trunk"],"sports":["football","powerlifting"],"equipment":"Dumbbell","setup":"Set the bench to a moderate incline and plant your feet.","execution":"Lower dumbbells under control and press without shrugging.","videoUrl":"https://www.youtube.com/watch?v=PZecKOpWOrk","regressions":[],"progressions":[],"videoDescription":"Lower the dumbbells beside your upper chest on an incline bench, then press them up without lifting your feet.","videoSource":"Barbell Logic","videoVariant":"","muscleGroups":["chest","shoulders","triceps"]}},{"kind":"trainingExercises","id":"single-arm-db-row","payload":{"name":"Single-Arm DB Row","category":"Strength","primaryMuscle":"Upper back","secondaryMuscles":["Trunk"],"sports":["boxing","powerlifting","wrestling"],"equipment":"Dumbbell","setup":"Support yourself on a bench with hips square.","execution":"Pull the elbow toward the hip while keeping your torso still.","videoUrl":"https://www.youtube.com/watch?v=GdyDPy51URs","regressions":[],"progressions":[],"videoDescription":"Support your free hand on a bench, pull the dumbbell toward your hip, and lower it without twisting.","videoSource":"IRL Performance Coaching","videoVariant":"","muscleGroups":["upper_back","lats","biceps","forearms","back"]}},{"kind":"trainingExercises","id":"weighted-plank-hold","payload":{"name":"Weighted Plank Hold","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["football","olympic_lifting","powerlifting"],"equipment":"Bodyweight","setup":"Set elbows below shoulders and choose a manageable load.","execution":"Breathe behind a steady brace and keep hips level.","videoUrl":"https://www.youtube.com/watch?v=W60ciwlxHsQ","regressions":["Neutral-Spine Plank"],"progressions":[],"videoDescription":"Hold a forearm plank with weight secured on your upper back, keeping your hips level and breathing steadily.","videoSource":"Rehab My Patient","videoVariant":"","muscleGroups":["core"]}},{"kind":"trainingExercises","id":"cable-woodchopper","payload":{"name":"Cable Woodchopper","category":"Core","primaryMuscle":"Rotational core","secondaryMuscles":[],"sports":["boxing","wrestling"],"equipment":"Cable","setup":"Stand side-on to the cable in a stable stance.","execution":"Move the handle diagonally with control and return slowly.","videoUrl":"https://www.youtube.com/watch?v=pNvM8P1grhk","regressions":[],"progressions":[],"videoDescription":"Stand sideways to the pulley and rotate to pull the handle diagonally across your body, then return slowly.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["core","obliques"]}},{"kind":"trainingExercises","id":"db-reverse-lunge","payload":{"name":"DB Reverse Lunge","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball","boxing","football","wrestling"],"equipment":"Dumbbell","setup":"Hold dumbbells at your sides and take a controlled step back.","execution":"Keep front-foot pressure even and stand through that foot.","videoUrl":"https://www.youtube.com/watch?v=Q2k3kYbtOcI","regressions":[],"progressions":[],"videoDescription":"Hold dumbbells at your sides, step backward into a lunge, then push through your front foot to stand.","videoSource":"OPEX Fitness","videoVariant":"","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"boxing-hiit-round","payload":{"name":"Boxing HIIT Round","category":"Conditioning","primaryMuscle":"Full body","secondaryMuscles":[],"sports":["boxing"],"equipment":"Bodyweight","setup":"Start with hands high and feet in your stance.","execution":"Stay light on your feet and reset your guard after every combination.","videoUrl":"https://www.youtube.com/watch?v=38BF27xTkFQ","regressions":[],"progressions":[],"videoDescription":"Shadowbox without contact for the prescribed interval, keeping your stance balanced and your footwork light.","videoSource":"Sylvia Nasser","videoVariant":"The follow-along includes four shadowboxing rounds. Use one round as the example for this exercise.","muscleGroups":["full_body","shoulders","obliques","calves","core"]}},{"kind":"trainingExercises","id":"mini-band-goblet-squat-to-box","payload":{"name":"Mini-Band Goblet Squat to Box","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball"],"equipment":"Mini-Band","setup":"Set the band just above your knees and hold a light dumbbell.","execution":"Keep gentle outward pressure on the band as you touch the box and stand.","videoUrl":"https://vimeo.com/1129972474","regressions":[],"progressions":[],"videoDescription":"Place a mini-band above your knees and hold a dumbbell at your chest as you squat to a box.","videoSource":"Performance Science + Rehab","videoVariant":"","muscleGroups":["quads","glutes","abductors"]}},{"kind":"trainingExercises","id":"neutral-spine-plank","payload":{"name":"Neutral-Spine Plank","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["boxing","wrestling"],"equipment":"Bodyweight","setup":"Place elbows under shoulders and extend your legs.","execution":"Maintain a straight line from shoulders to heels while breathing.","videoUrl":"https://www.youtube.com/watch?v=tjumnY48d2Q","regressions":[],"progressions":["Weighted Plank Hold"],"videoDescription":"Set your elbows beneath your shoulders and hold a straight line from head to heels while breathing evenly.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["core"]}},{"kind":"trainingExercises","id":"db-walking-lunge","payload":{"name":"DB Walking Lunge","category":"Strength","primaryMuscle":"Glutes","secondaryMuscles":["Trunk"],"sports":["football","wrestling"],"equipment":"Dumbbell","setup":"Stand tall and hold the weights at your sides.","execution":"Step into a controlled lunge and keep your knee aligned with your foot.","videoUrl":"https://www.youtube.com/watch?v=OQCwQO_Z4NU","regressions":[],"progressions":[],"videoDescription":"Carry dumbbells at your sides and alternate forward lunges, standing over each front leg before taking the next step.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["glutes","quads"]}},{"kind":"trainingExercises","id":"b-stance-db-rdl","payload":{"name":"B-Stance DB RDL","category":"Strength","primaryMuscle":"Hamstrings","secondaryMuscles":["Trunk"],"sports":["football","olympic_lifting","powerlifting"],"equipment":"Dumbbell","setup":"Set one foot slightly behind the other as a kickstand.","execution":"Load the front leg and reach the hips back with square shoulders.","videoUrl":"https://www.youtube.com/watch?v=0W6slw3s70k","regressions":[],"progressions":[],"videoDescription":"Place one foot slightly behind you for balance, then hinge with most of your weight on the front leg.","videoSource":"Kevin Connolly","videoVariant":"","muscleGroups":["hamstrings","glutes","lower_back","back"]}},{"kind":"trainingExercises","id":"barbell-good-morning","payload":{"name":"Barbell Good Morning","category":"Strength","primaryMuscle":"Hamstrings","secondaryMuscles":["Trunk"],"sports":["olympic_lifting","powerlifting"],"equipment":"Barbell","setup":"Set a manageable bar on your upper back and brace.","execution":"Hinge at the hips with soft knees and return before your back position changes.","videoUrl":"https://www.youtube.com/watch?v=49rgzdBWWj4","regressions":[],"progressions":[],"videoDescription":"Brace with the bar across your upper back, hinge at the hips with soft knees, and return to standing.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["hamstrings","glutes","lower_back","back"]}},{"kind":"trainingExercises","id":"db-frog-pump-on-bench","payload":{"name":"DB Frog Pump on Bench","category":"Strength","primaryMuscle":"Glutes","secondaryMuscles":["Trunk"],"sports":["powerlifting"],"equipment":"Dumbbell","setup":"Start supported on the bench with soles together and load secured.","execution":"Drive through the outside edges of your feet and squeeze your glutes.","videoUrl":"https://www.youtube.com/watch?v=cINMwTKQyEc","regressions":[],"progressions":[],"videoDescription":"Support your upper back on a bench, press your soles together, and lift your hips with the dumbbell secured.","videoSource":"Whitney Johns","videoVariant":"","muscleGroups":["glutes"]}},{"kind":"trainingExercises","id":"db-lateral-raise","payload":{"name":"DB Lateral Raise","category":"Strength","primaryMuscle":"Shoulders","secondaryMuscles":["Trunk"],"sports":["powerlifting"],"equipment":"Dumbbell","setup":"Hold dumbbells by your sides with soft elbows.","execution":"Raise the arms slightly in front of your body without shrugging.","videoUrl":"https://www.youtube.com/watch?v=whusm2iuktU","regressions":[],"progressions":[],"videoDescription":"Raise dumbbells out to about shoulder height with soft elbows, then lower without swinging or shrugging.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["shoulders"]}},{"kind":"trainingExercises","id":"lying-db-skull-crusher","payload":{"name":"Lying DB Skull Crusher","category":"Strength","primaryMuscle":"Triceps","secondaryMuscles":["Trunk"],"sports":["powerlifting"],"equipment":"Dumbbell","setup":"Lie on a bench and extend dumbbells above shoulders.","execution":"Bend your elbows with upper arms steady, then extend smoothly.","videoUrl":"https://www.youtube.com/watch?v=DqG6ZkWZMPs","regressions":[],"progressions":[],"videoDescription":"Lie on a bench, bend your elbows to lower the dumbbells, then straighten your arms while keeping your upper arms steady.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["triceps"]}},{"kind":"trainingExercises","id":"seated-overhead-db-extension","payload":{"name":"Seated Overhead DB Extension","category":"Strength","primaryMuscle":"Triceps","secondaryMuscles":["Trunk"],"sports":["powerlifting"],"equipment":"Dumbbell","setup":"Sit tall with a dumbbell overhead and elbows forward.","execution":"Lower with a controlled bend at the elbows without arching your back.","videoUrl":"https://www.youtube.com/watch?v=whmm-eStKws","regressions":[],"progressions":[],"videoDescription":"Sit tall and hold a dumbbell overhead with both hands, then bend and straighten your elbows without arching.","videoSource":"Live Lean TV","videoVariant":"","muscleGroups":["triceps"]}},{"kind":"trainingExercises","id":"incline-db-chest-fly","payload":{"name":"Incline DB Chest Fly","category":"Strength","primaryMuscle":"Chest","secondaryMuscles":["Trunk"],"sports":["powerlifting"],"equipment":"Dumbbell","setup":"Lie on a moderate incline and keep a soft elbow bend.","execution":"Open until you feel a comfortable stretch, then bring arms together.","videoUrl":"https://www.youtube.com/watch?v=iPSsUsShqZs","regressions":[],"progressions":[],"videoDescription":"Open the dumbbells in a wide arc on an incline bench, then bring them together with your elbows slightly bent.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["chest","shoulders"]}},{"kind":"trainingExercises","id":"paused-goblet-squat-to-box","payload":{"name":"Paused Goblet Squat to Box","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["olympic_lifting","powerlifting"],"equipment":"Dumbbell","setup":"Hold a dumbbell at your chest and set a suitable box height.","execution":"Pause lightly at the box with tension, then drive up.","videoUrl":"https://www.youtube.com/watch?v=7mRIhNrutps","regressions":[],"progressions":[],"videoDescription":"Squat with a dumbbell at chest height, hold tension as you pause on the box, then stand smoothly.","videoSource":"Summit Strength","videoVariant":"The demo uses a five-second descent and a two-count pause. Follow your workout’s prescribed tempo.","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"upright-db-bulgarian-split-squat","payload":{"name":"Upright DB Bulgarian Split Squat","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball"],"equipment":"Dumbbell","setup":"Set the back foot on a low bench and brace tall.","execution":"Let the front knee track above the toes and push through the whole foot.","videoUrl":"https://www.youtube.com/watch?v=DMb1ubW0iFI","regressions":[],"progressions":[],"videoDescription":"Elevate your rear foot, lower with your torso upright, then push through your front foot to return to standing.","videoSource":"Vie Athletics","videoVariant":"","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"barbell-bent-over-row","payload":{"name":"Barbell Bent-Over Row","category":"Strength","primaryMuscle":"Upper back","secondaryMuscles":["Trunk"],"sports":["football","olympic_lifting","powerlifting","wrestling"],"equipment":"Barbell","setup":"Hinge to a stable torso angle and grip the bar evenly.","execution":"Pull to the lower ribs without changing the torso angle.","videoUrl":"https://www.youtube.com/watch?v=Ka-yi9zHp2Q","regressions":[],"progressions":[],"videoDescription":"Hinge forward and hold your torso steady while you pull the bar toward your lower ribs and lower it.","videoSource":"Barbell Logic","videoVariant":"","muscleGroups":["upper_back","lats","biceps","forearms","traps","back"]}},{"kind":"trainingExercises","id":"chest-supported-incline-db-row","payload":{"name":"Chest-Supported Incline DB Row","category":"Strength","primaryMuscle":"Upper back","secondaryMuscles":["Trunk"],"sports":["boxing","powerlifting"],"equipment":"Dumbbell","setup":"Set the chest on an incline bench with feet grounded.","execution":"Lead with the elbows and let the shoulders move under control.","videoUrl":"https://www.youtube.com/watch?v=0-DXJiceG-0","regressions":[],"progressions":[],"videoDescription":"Lie chest-down on an incline bench and pull the dumbbells toward your ribs while keeping your chest supported.","videoSource":"OPEX Fitness","videoVariant":"","muscleGroups":["upper_back","lats","biceps","forearms","back"]}},{"kind":"trainingExercises","id":"incline-rear-delt-db-fly","payload":{"name":"Incline Rear Delt DB Fly","category":"Strength","primaryMuscle":"Rear shoulders","secondaryMuscles":["Trunk"],"sports":["boxing","powerlifting"],"equipment":"Dumbbell","setup":"Lie chest-down on an incline bench with light dumbbells.","execution":"Sweep the arms out while keeping the neck relaxed.","videoUrl":"https://www.youtube.com/watch?v=bMD474hAjDE","regressions":[],"progressions":[],"videoDescription":"Keep your chest on the incline bench and lift the dumbbells out wide with a soft bend in your elbows.","videoSource":"Shane Niemeyer","videoVariant":"","muscleGroups":["shoulders","upper_back","traps","back"]}},{"kind":"trainingExercises","id":"standing-db-bicep-curl","payload":{"name":"Standing DB Bicep Curl","category":"Strength","primaryMuscle":"Biceps","secondaryMuscles":["Trunk"],"sports":["powerlifting","wrestling"],"equipment":"Dumbbell","setup":"Stand tall with elbows close to your sides.","execution":"Curl without swinging and lower fully with control.","videoUrl":"https://www.youtube.com/watch?v=_HF3957vEeE","regressions":[],"progressions":[],"videoDescription":"Stand tall and curl the dumbbells toward your shoulders, then lower them slowly while keeping your upper arms still.","videoSource":"Red Dot Fitness","videoVariant":"","muscleGroups":["biceps"]}},{"kind":"trainingExercises","id":"goblet-squat","payload":{"name":"Goblet Squat","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball","olympic_lifting","wrestling"],"equipment":"Dumbbell","setup":"Hold the load at your chest and balance over the whole foot.","execution":"Sit between your hips and rise with knees tracking over toes.","videoUrl":"https://youtu.be/xQrRzGYsiyo","regressions":[],"progressions":[],"videoDescription":"Hold a dumbbell at chest height, squat between your hips, then stand by pressing through your whole foot.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"10-yard-acceleration","payload":{"name":"10-Yard Acceleration","category":"Speed","primaryMuscle":"Full body","secondaryMuscles":[],"sports":["basketball","football"],"equipment":"Bodyweight","setup":"Use clear space and a balanced split stance.","execution":"Push the ground away on the first steps and increase speed gradually.","videoUrl":"https://www.youtube.com/watch?v=UeF6gU7VJaM","regressions":[],"progressions":[],"videoDescription":"Start in a staggered stance and drive through the first few steps, accelerating all the way through the 10-yard mark.","videoSource":"UOA Sports Agility","videoVariant":"","muscleGroups":["full_body","quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"1-2-jump-stop","payload":{"name":"1-2 Jump Stop","category":"Speed","primaryMuscle":"Lower body","secondaryMuscles":[],"sports":["basketball"],"equipment":"Bodyweight","setup":"Build toward a clear marker at controlled speed.","execution":"Brake through two quick contacts and stick a balanced landing.","videoUrl":"https://www.youtube.com/watch?v=fMWbbBjGjUw","regressions":[],"progressions":["Transition Sprint and 1-2 Jump Stop"],"videoDescription":"Approach your marker, brake over two quick foot contacts, and finish in a balanced stance ready to change direction.","videoSource":"Mike Robertson","videoVariant":"The clip teaches two-contact braking as a basketball stride stop.","muscleGroups":["quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"lateral-shuffle-and-stick","payload":{"name":"Lateral Shuffle and Stick","category":"Speed","primaryMuscle":"Lower body","secondaryMuscles":[],"sports":["basketball","boxing","football","wrestling"],"equipment":"Bodyweight","setup":"Start with feet apart and hips slightly lowered.","execution":"Shuffle without crossing feet and hold a balanced final position.","videoUrl":"https://www.youtube.com/watch?v=UPEJK_h7Zoo","regressions":[],"progressions":[],"videoDescription":"Shuffle sideways without crossing your feet, then absorb your momentum and briefly hold a balanced stance at the marker.","videoSource":"UOA Sports Agility","videoVariant":"","muscleGroups":["quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"box-landing","payload":{"name":"Box Landing","category":"Speed","primaryMuscle":"Lower body","secondaryMuscles":[],"sports":["basketball","football"],"equipment":"Bench","setup":"Use a low stable surface with a clear landing zone.","execution":"Step down, absorb softly, and hold the landing.","videoUrl":"https://www.hertssportsvillage.co.uk/seated-box-jump-drop-landing-training-video-465","regressions":[],"progressions":["Broad Jump and Stick"],"videoDescription":"Step off a low box, land quietly on both feet, and hold your balance with your knees tracking over your toes.","videoSource":"Performance Herts","videoVariant":"The clip adds a seated jump onto the box before the drop. For this drill, start standing on the box.","muscleGroups":["quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"broad-jump-and-stick","payload":{"name":"Broad Jump and Stick","category":"Speed","primaryMuscle":"Lower body","secondaryMuscles":[],"sports":["basketball","football","olympic_lifting","wrestling"],"equipment":"Bodyweight","setup":"Stand with space ahead and feet about hip-width.","execution":"Land quietly with the knees tracking above the feet.","videoUrl":"https://www.youtube.com/watch?v=29g6qpu_lgg","regressions":["Box Landing"],"progressions":[],"videoDescription":"Swing your arms and jump forward from both feet, then absorb the landing and hold still before resetting.","videoSource":"Kaitlin Veigl, CSCS","videoVariant":"","muscleGroups":["quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"db-push-press","payload":{"name":"DB Push Press","category":"Strength","primaryMuscle":"Shoulders","secondaryMuscles":["Trunk"],"sports":["football","olympic_lifting","wrestling"],"equipment":"Dumbbell","setup":"Start with dumbbells at shoulder height and feet grounded.","execution":"Dip slightly, drive through both feet, and finish tall overhead.","videoUrl":"https://www.youtube.com/watch?v=4tCaD42ghlc","regressions":[],"progressions":[],"videoDescription":"Hold the dumbbells at shoulder height, dip slightly, and drive through your legs to press both weights overhead.","videoSource":"CrossFit","videoVariant":"","muscleGroups":["shoulders","triceps"]}},{"kind":"trainingExercises","id":"goblet-reverse-lunge","payload":{"name":"Goblet Reverse Lunge","category":"Strength","primaryMuscle":"Quads","secondaryMuscles":["Trunk"],"sports":["basketball","football","wrestling"],"equipment":"Dumbbell","setup":"Hold one dumbbell close to the chest.","execution":"Step backward and rise smoothly by pushing through the front foot.","videoUrl":"https://vimeo.com/1143276095","regressions":[],"progressions":[],"videoDescription":"Hold a dumbbell close to your chest, step one foot back into a lunge, and stand through your front foot.","videoSource":"Art Rothafel","videoVariant":"","muscleGroups":["quads","glutes"]}},{"kind":"trainingExercises","id":"transition-sprint-and-1-2-jump-stop","payload":{"name":"Transition Sprint and 1-2 Jump Stop","category":"Speed","primaryMuscle":"Full body","secondaryMuscles":[],"sports":["basketball"],"equipment":"Bodyweight","setup":"Set a clear lane and a stopping zone.","execution":"Accelerate, then use two controlled contacts to stop in balance.","videoUrl":"https://www.youtube.com/watch?v=fMWbbBjGjUw","regressions":[],"progressions":[],"videoDescription":"Sprint down a clear lane, then use two controlled steps to brake inside the stopping zone and finish balanced.","videoSource":"Mike Robertson","videoVariant":"The clip demonstrates the stride-stop footwork. Add the transition sprint before braking in Coach Z’s drill.","muscleGroups":["full_body","quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"lateral-cone-weave","payload":{"name":"Lateral Cone Weave","category":"Speed","primaryMuscle":"Lower body","secondaryMuscles":[],"sports":["basketball","boxing","football"],"equipment":"Bodyweight","setup":"Set cones with adequate spacing and a clear lane.","execution":"Lower the hips before each direction change and finish each step under control.","videoUrl":"https://www.youtube.com/watch?v=UArO0JXvYrE","regressions":[],"progressions":[],"videoDescription":"Move sideways through the cone pattern with low hips and plant under control before each change of direction.","videoSource":"AccelerateSP","videoVariant":"The clip uses a seven-cone layout. Follow your coach’s cone spacing and route.","muscleGroups":["quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"bear-crawl","payload":{"name":"Bear Crawl","category":"Core","primaryMuscle":"Trunk","secondaryMuscles":[],"sports":["football","wrestling"],"equipment":"Bodyweight","setup":"Start with hands under shoulders and knees hovering.","execution":"Move opposite limbs while keeping the hips level.","videoUrl":"https://www.youtube.com/watch?v=q0tgPECKOKw","regressions":[],"progressions":[],"videoDescription":"Lift your knees just off the floor and crawl using opposite hands and feet while keeping your hips level.","videoSource":"Rogue Fitness","videoVariant":"","muscleGroups":["core","shoulders"]}},{"kind":"trainingExercises","id":"side-plank","payload":{"name":"Side Plank","category":"Core","primaryMuscle":"Lateral core","secondaryMuscles":[],"sports":["boxing","wrestling"],"equipment":"Bodyweight","setup":"Set your elbow under the shoulder and stack your hips.","execution":"Lift and hold while breathing with the pelvis steady.","videoUrl":"https://youtu.be/rrrxDvyfYN0","regressions":[],"progressions":[],"videoDescription":"Support yourself on one forearm, lift your hips into a straight line, and hold with your shoulders and hips stacked.","videoSource":"TrainingPeaks","videoVariant":"","muscleGroups":["core","obliques"]}},{"kind":"trainingExercises","id":"team-relay-shuttle","payload":{"name":"Team Relay Shuttle","category":"Conditioning","primaryMuscle":"Full body","secondaryMuscles":[],"sports":["basketball","football"],"equipment":"Bodyweight","setup":"Set marked lanes and agree on handoff cues.","execution":"Change direction in control and call your handoff clearly.","videoUrl":"https://www.youtube.com/watch?v=BbE7igbE_is","regressions":[],"progressions":[],"videoDescription":"Run the marked shuttle, change direction under control, and call your handoff cue as your teammate starts their turn.","videoSource":"PhysEdGames","videoVariant":"The clip shows a two-person distance relay. Follow Coach Z’s shuttle markers and handoff cues for your team.","muscleGroups":["full_body","quads","glutes","hamstrings","calves"]}},{"kind":"trainingExercises","id":"hollow-hold","payload":{"name":"Hollow Hold","category":"Core","primaryMuscle":"Anterior core","secondaryMuscles":[],"sports":["boxing","olympic_lifting","wrestling"],"equipment":"Bodyweight","setup":"Lie face up with knees tucked to begin.","execution":"Extend only as far as you can keep the lower back against the floor.","videoUrl":"https://www.youtube.com/watch?v=qcwAB98I2Gc","regressions":[],"progressions":[],"videoDescription":"Lie face up, brace your midsection, and extend only as far as you can keep your lower back against the floor.","videoSource":"Live Lean TV","videoVariant":"The clip shows the full extended hold. Start with your knees tucked if you need a shorter position.","muscleGroups":["core"]}},{"kind":"trainingExercises","id":"nasal-breathing-reset","payload":{"name":"Nasal Breathing Reset","category":"Mobility","primaryMuscle":"Recovery","secondaryMuscles":[],"sports":["basketball","boxing","wrestling"],"equipment":"Bodyweight","setup":"Choose a comfortable seated or lying position.","execution":"Take slow, comfortable breaths and let your breathing settle before standing.","videoUrl":"https://www.youtube.com/watch?v=TezmDRVzGiA","regressions":[],"progressions":[],"videoDescription":"Sit or lie comfortably and take slow, easy breaths through your nose as your breathing settles after training.","videoSource":"Oxygen Advantage","videoVariant":"The video covers nasal breathing between efforts. Use the slow, comfortable pace in Coach Z’s cooldown.","muscleGroups":[]}},{"kind":"trainingExercises","id":"scapular-push-up","payload":{"name":"Scapular Push-Up","category":"Strength","primaryMuscle":"Shoulder girdle","secondaryMuscles":["Trunk"],"sports":["boxing","olympic_lifting","wrestling"],"equipment":"Bodyweight","setup":"Start in a stable hands-and-knees or plank position.","execution":"Keep elbows straight while letting shoulder blades glide together and apart.","videoUrl":"https://www.youtube.com/watch?v=LeMk15TN0No","regressions":[],"progressions":[],"videoDescription":"Keep your elbows straight in a plank, then let your shoulder blades glide together and press them apart.","videoSource":"Children’s Hospital Colorado","videoVariant":"","muscleGroups":["shoulders"]}},{"kind":"trainingExercises","id":"db-floor-press","payload":{"name":"DB Floor Press","category":"Strength","primaryMuscle":"Chest","secondaryMuscles":["Trunk"],"sports":["football","powerlifting"],"equipment":"Dumbbell","setup":"Lie on the floor with dumbbells above your shoulders.","execution":"Let the upper arms touch lightly before pressing back up.","videoUrl":"https://www.youtube.com/watch?v=_zxxD-slYEc","regressions":[],"progressions":[],"videoDescription":"Lie on the floor with two dumbbells, lower until your upper arms touch lightly, then press straight up.","videoSource":"Red Dot Fitness","videoVariant":"","muscleGroups":["chest","shoulders","triceps"]}},{"kind":"trainingExercises","id":"court-shuttle","payload":{"name":"Court Shuttle","category":"Conditioning","primaryMuscle":"Full body","secondaryMuscles":[],"sports":["basketball"],"equipment":"Bodyweight","setup":"Set a short marked lane and leave space to decelerate.","execution":"Build speed gradually, turn under control, and return in balance.","videoUrl":"https://www.youtube.com/watch?v=dxLkGxY5Xwg","regressions":[],"progressions":[],"videoDescription":"Accelerate between court markings, slow down before the line, and change direction under control on each return.","videoSource":"Level Up Basketball","videoVariant":"The clip uses the lane lines. Follow your coach’s marked distance and number of turns.","muscleGroups":["full_body","quads","glutes","hamstrings","calves"]}},{"kind":"trainingSplits","id":"leg-core","payload":{"title":"Leg & Core First","description":"3-day full-body split","frequency":3,"weeks":4}},{"kind":"trainingWorkouts","id":"leg-a","payload":{"dayLabel":"Mon","title":"Quad & Anterior Core","subtitle":"Day A","minutes":55,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"leg-a-s1"},{"type":"Regular","title":"Strength work","minutes":49,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-back-or-front-squat","sets":4,"reps":"6–8","rest":150,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"trap-bar-deadlift","sets":3,"reps":"8–10","rest":120,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"barbell-bench-press","sets":3,"reps":"8–10","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"chest-supported-row","sets":3,"reps":"10–12","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"weighted-hanging-leg-raise","sets":3,"reps":"12–15","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"ab-wheel-rollout","sets":3,"reps":"10–12","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"leg-a-s2"}],"splitId":"leg-core","position":0}},{"kind":"trainingWorkouts","id":"leg-b","payload":{"dayLabel":"Wed","title":"Posterior Chain & Rotational Core","subtitle":"Day B","minutes":55,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"leg-b-s1"},{"type":"Regular","title":"Strength work","minutes":49,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-rdl","sets":4,"reps":"6–8","rest":150,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"db-bulgarian-split-squat","sets":3,"reps":"8–10/leg","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"standing-overhead-db-press","sets":3,"reps":"8–10","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"lat-pulldown-or-pull-up","sets":3,"reps":"8–10","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"pallof-press","sets":3,"reps":"12/side","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"decline-weighted-sit-up","sets":3,"reps":"12–15","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"leg-b-s2"}],"splitId":"leg-core","position":1}},{"kind":"trainingWorkouts","id":"leg-c","payload":{"dayLabel":"Fri","title":"Athletic Lower Volume & Dynamic Core","subtitle":"Day C","minutes":55,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"leg-c-s1"},{"type":"Regular","title":"Strength work","minutes":49,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"goblet-squat-to-box","sets":3,"reps":"10–12","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"barbell-hip-thrust","sets":4,"reps":"8–10","rest":120,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"incline-db-bench-press","sets":3,"reps":"10–12","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":3,"reps":"10/arm","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"weighted-plank-hold","sets":3,"reps":"45–60s","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"cable-woodchopper","sets":3,"reps":"12/side","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"leg-c-s2"}],"splitId":"leg-core","position":2}},{"kind":"trainingSplits","id":"hybrid","payload":{"title":"Hybrid PT + Boxing / HIIT","description":"3-day remote, class and PT split","frequency":3,"weeks":4}},{"kind":"trainingWorkouts","id":"hybrid-a","payload":{"dayLabel":"Mon","title":"Light DBs & Bodyweight","subtitle":"Remote","minutes":33,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"thoracic-open-book","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":1,"reps":"10/arm","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"deadbug","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-a-s1"},{"type":"Regular","title":"Strength work","minutes":27,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"db-reverse-lunge","sets":3,"reps":"10/leg","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":3,"reps":"10/arm","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"deadbug","sets":3,"reps":"10/side","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-a-s2"}],"splitId":"hybrid","position":0}},{"kind":"trainingWorkouts","id":"hybrid-b","payload":{"dayLabel":"Wed","title":"Boxing & HIIT Conditioning","subtitle":"Class","minutes":35,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"thoracic-open-book","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":1,"reps":"10/arm","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"deadbug","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-b-s1"},{"type":"Interval_HIIT","title":"Boxing rounds","minutes":24,"rounds":6,"workSeconds":180,"recoverySeconds":60,"cue":"","exercises":[{"exerciseId":"boxing-hiit-round","sets":6,"reps":"3 min","rest":60,"cue":"Stay relaxed through the shoulders and brace as you move.","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-b-s2"},{"type":"Timed","title":"Thoracic & hip decompression","minutes":5,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"thoracic-open-book","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"hip-flexor-stretch","sets":1,"reps":"45s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-b-s3"}],"splitId":"hybrid","position":1}},{"kind":"trainingWorkouts","id":"hybrid-c","payload":{"dayLabel":"Fri","title":"Knee & Back Foundation","subtitle":"In-person PT","minutes":35,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"thoracic-open-book","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":1,"reps":"10/arm","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"deadbug","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-c-s1"},{"type":"Regular","title":"Strength work","minutes":29,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"mini-band-goblet-squat-to-box","sets":3,"reps":"10–12","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":3,"reps":"12–15","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"neutral-spine-plank","sets":3,"reps":"45–60s","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"hybrid-c-s2"}],"splitId":"hybrid","position":2}},{"kind":"trainingSplits","id":"threat","payload":{"title":"Label Me A Threat","description":"5-day free-weight recomp split","frequency":5,"weeks":4}},{"kind":"trainingWorkouts","id":"threat-1","payload":{"dayLabel":"Mon","title":"Glute Hypertrophy & Density","subtitle":"Day 1","minutes":54,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"threat-1-s1"},{"type":"Regular","title":"Strength work","minutes":48,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-hip-thrust","sets":4,"reps":"12–15","rest":120,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"db-walking-lunge","sets":4,"reps":"20 steps","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"db-bulgarian-split-squat","sets":3,"reps":"10–12/leg","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"b-stance-db-rdl","sets":3,"reps":"12/leg","rest":75,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"barbell-good-morning","sets":3,"reps":"12–15","rest":75,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"db-frog-pump-on-bench","sets":3,"reps":"20","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7}],"id":"threat-1-s2"}],"splitId":"threat","position":0}},{"kind":"trainingWorkouts","id":"threat-2","payload":{"dayLabel":"Tue","title":"Upper Body Armor","subtitle":"Day 2","minutes":54,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"threat-2-s1"},{"type":"Regular","title":"Strength work","minutes":48,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-bench-press","sets":4,"reps":"8–10","rest":120,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"incline-db-bench-press","sets":3,"reps":"10–12","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"db-lateral-raise","sets":4,"reps":"12–15","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"lying-db-skull-crusher","sets":3,"reps":"12–15","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"seated-overhead-db-extension","sets":3,"reps":"12","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"incline-db-chest-fly","sets":3,"reps":"12–15","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7}],"id":"threat-2-s2"}],"splitId":"threat","position":1}},{"kind":"trainingWorkouts","id":"threat-3","payload":{"dayLabel":"Wed","title":"Quad Focus & Anterior Core","subtitle":"Day 3","minutes":54,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"threat-3-s1"},{"type":"Regular","title":"Strength work","minutes":48,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-back-or-front-squat","sets":4,"reps":"8–10","rest":120,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"paused-goblet-squat-to-box","sets":3,"reps":"10–12","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"upright-db-bulgarian-split-squat","sets":3,"reps":"10–12/leg","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"db-walking-lunge","sets":3,"reps":"20 steps","rest":75,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"weighted-plank-hold","sets":3,"reps":"45–60s","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7}],"id":"threat-3-s2"}],"splitId":"threat","position":2}},{"kind":"trainingWorkouts","id":"threat-4","payload":{"dayLabel":"Thu","title":"Upper Sculpt","subtitle":"Day 4","minutes":54,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"threat-4-s1"},{"type":"Regular","title":"Strength work","minutes":48,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-bent-over-row","sets":4,"reps":"8–10","rest":120,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"chest-supported-incline-db-row","sets":3,"reps":"10–12","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":3,"reps":"10–12/arm","rest":75,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"incline-rear-delt-db-fly","sets":3,"reps":"12–15","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"standing-db-bicep-curl","sets":3,"reps":"10–12","rest":60,"cue":"","tempo":"3-1-1-0","rpe":7}],"id":"threat-4-s2"}],"splitId":"threat","position":3}},{"kind":"trainingWorkouts","id":"threat-5","payload":{"dayLabel":"Fri","title":"Hamstrings & Posterior Chain Density","subtitle":"Day 5","minutes":54,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"threat-5-s1"},{"type":"Regular","title":"Strength work","minutes":48,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"trap-bar-deadlift","sets":4,"reps":"6–8","rest":150,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"barbell-rdl","sets":4,"reps":"8–10","rest":120,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"barbell-hip-thrust","sets":3,"reps":"12–15","rest":90,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"b-stance-db-rdl","sets":3,"reps":"12/leg","rest":75,"cue":"","tempo":"3-1-1-0","rpe":7},{"exerciseId":"barbell-good-morning","sets":3,"reps":"12–15","rest":75,"cue":"","tempo":"3-1-1-0","rpe":7}],"id":"threat-5-s2"}],"splitId":"threat","position":4}},{"kind":"trainingSplits","id":"abc","payload":{"title":"Full Body A/B/C","description":"3-day squat, hinge and single-leg split","frequency":3,"weeks":4}},{"kind":"trainingWorkouts","id":"abc-a","payload":{"dayLabel":"Mon","title":"Squat + Horizontal Push","subtitle":"Day A","minutes":50,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"abc-a-s1"},{"type":"Regular","title":"Strength work","minutes":44,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"barbell-back-or-front-squat","sets":4,"reps":"6–8","rest":150,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"barbell-bench-press","sets":4,"reps":"8–10","rest":120,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"chest-supported-row","sets":3,"reps":"10–12","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"deadbug","sets":3,"reps":"10/side","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"abc-a-s2"}],"splitId":"abc","position":0}},{"kind":"trainingWorkouts","id":"abc-b","payload":{"dayLabel":"Wed","title":"Hinge + Vertical Pull","subtitle":"Day B","minutes":50,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"abc-b-s1"},{"type":"Regular","title":"Strength work","minutes":44,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"trap-bar-deadlift","sets":4,"reps":"6–8","rest":150,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"lat-pulldown-or-pull-up","sets":4,"reps":"8–10","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"incline-db-bench-press","sets":3,"reps":"10–12","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"pallof-press","sets":3,"reps":"12/side","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"abc-b-s2"}],"splitId":"abc","position":1}},{"kind":"trainingWorkouts","id":"abc-c","payload":{"dayLabel":"Fri","title":"Single-Leg + Overhead","subtitle":"Day C","minutes":50,"sections":[{"type":"Warmup_Armor","title":"Knee, hip & back armor","minutes":6,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"abc-c-s1"},{"type":"Regular","title":"Strength work","minutes":44,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"","exercises":[{"exerciseId":"db-bulgarian-split-squat","sets":4,"reps":"8–10/leg","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"standing-overhead-db-press","sets":4,"reps":"8–10","rest":90,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":3,"reps":"10–12/arm","rest":75,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"side-plank","sets":3,"reps":"30–45s/side","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"abc-c-s2"}],"splitId":"abc","position":2}},{"kind":"trainingSplits","id":"youth","payload":{"title":"Rehoboth Barbell Youth Rotation","description":"8-week athletic development program","frequency":1,"weeks":8}},{"kind":"trainingWorkouts","id":"youth-a","payload":{"dayLabel":"Slot A","title":"Linear Speed & Lower Activation","subtitle":"Rehoboth Barbell youth rotation","minutes":60,"sections":[{"type":"Warmup_Armor","title":"Knee, back & hip armor","minutes":8,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:00–0:08 • Reinforce quiet foot contact and balanced knee tracking.","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-a-s1"},{"type":"Regular","title":"Strength activation & fundamentals","minutes":14,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:08–0:22 • Prioritize repeatable technique and a manageable load.","exercises":[{"exerciseId":"goblet-squat","sets":3,"reps":"8","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":3,"reps":"10","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-a-s2"},{"type":"Interval_HIIT","title":"Speed, deceleration & game-speed endurance","minutes":23,"rounds":4,"workSeconds":25,"recoverySeconds":35,"cue":"0:22–0:45 • Rehearse the jump stop before increasing speed.","exercises":[{"exerciseId":"10-yard-acceleration","sets":5,"reps":"10 yd","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"1-2-jump-stop","sets":4,"reps":"3","rest":40,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"court-shuttle","sets":3,"reps":"20s","rest":40,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-a-s3"},{"type":"Interval_HIIT","title":"No Self-Inflicted Wounds finisher","minutes":10,"rounds":3,"workSeconds":30,"recoverySeconds":30,"cue":"0:45–0:55 • Score clean transitions and clear teammate communication.","exercises":[{"exerciseId":"team-relay-shuttle","sets":3,"reps":"30s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"deadbug","sets":2,"reps":"8/side","rest":20,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-a-s4"},{"type":"Timed","title":"Nasal breathing reset & fuel takeaway","minutes":5,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:55–1:00 • Regroup and review the next water break and meal plan.","exercises":[{"exerciseId":"nasal-breathing-reset","sets":1,"reps":"2 min","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-a-s5"}],"splitId":"youth","position":0}},{"kind":"trainingWorkouts","id":"youth-b","payload":{"dayLabel":"Slot B","title":"Posterior Chain, Hinge & Trunk Armor","subtitle":"Rehoboth Barbell youth rotation","minutes":60,"sections":[{"type":"Warmup_Armor","title":"Knee, back & hip armor","minutes":8,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:00–0:08 • Reinforce quiet foot contact and balanced knee tracking.","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-b-s1"},{"type":"Regular","title":"Strength activation & fundamentals","minutes":14,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:08–0:22 • Prioritize repeatable technique and a manageable load.","exercises":[{"exerciseId":"trap-bar-deadlift","sets":3,"reps":"6","rest":60,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":3,"reps":"10","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"side-plank","sets":2,"reps":"20s/side","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-b-s2"},{"type":"Interval_HIIT","title":"Speed, deceleration & game-speed endurance","minutes":23,"rounds":4,"workSeconds":25,"recoverySeconds":35,"cue":"0:22–0:45 • Rehearse the jump stop before increasing speed.","exercises":[{"exerciseId":"broad-jump-and-stick","sets":4,"reps":"3","rest":40,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"10-yard-acceleration","sets":5,"reps":"10 yd","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"1-2-jump-stop","sets":4,"reps":"3","rest":40,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-b-s3"},{"type":"Interval_HIIT","title":"No Self-Inflicted Wounds finisher","minutes":10,"rounds":3,"workSeconds":30,"recoverySeconds":30,"cue":"0:45–0:55 • Score clean transitions and clear teammate communication.","exercises":[{"exerciseId":"team-relay-shuttle","sets":3,"reps":"30s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"bear-crawl","sets":3,"reps":"15s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-b-s4"},{"type":"Timed","title":"Nasal breathing reset & fuel takeaway","minutes":5,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:55–1:00 • Regroup and review the next water break and meal plan.","exercises":[{"exerciseId":"nasal-breathing-reset","sets":1,"reps":"2 min","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-b-s5"}],"splitId":"youth","position":1}},{"kind":"trainingWorkouts","id":"youth-c","payload":{"dayLabel":"Slot C","title":"Change of Direction & Upper-Body Fundamentals","subtitle":"Rehoboth Barbell youth rotation","minutes":60,"sections":[{"type":"Warmup_Armor","title":"Knee, back & hip armor","minutes":8,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:00–0:08 • Reinforce quiet foot contact and balanced knee tracking.","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-c-s1"},{"type":"Regular","title":"Strength activation & fundamentals","minutes":14,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:08–0:22 • Prioritize repeatable technique and a manageable load.","exercises":[{"exerciseId":"db-floor-press","sets":3,"reps":"8","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":3,"reps":"8/arm","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"scapular-push-up","sets":2,"reps":"10","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-c-s2"},{"type":"Interval_HIIT","title":"Speed, deceleration & game-speed endurance","minutes":23,"rounds":4,"workSeconds":25,"recoverySeconds":35,"cue":"0:22–0:45 • Rehearse the jump stop before increasing speed.","exercises":[{"exerciseId":"lateral-shuffle-and-stick","sets":4,"reps":"3/side","rest":35,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"lateral-cone-weave","sets":4,"reps":"20s","rest":40,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"1-2-jump-stop","sets":4,"reps":"3","rest":35,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-c-s3"},{"type":"Interval_HIIT","title":"No Self-Inflicted Wounds finisher","minutes":10,"rounds":3,"workSeconds":30,"recoverySeconds":30,"cue":"0:45–0:55 • Score clean transitions and clear teammate communication.","exercises":[{"exerciseId":"team-relay-shuttle","sets":3,"reps":"30s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"hollow-hold","sets":3,"reps":"15s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-c-s4"},{"type":"Timed","title":"Nasal breathing reset & fuel takeaway","minutes":5,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:55–1:00 • Regroup and review the next water break and meal plan.","exercises":[{"exerciseId":"nasal-breathing-reset","sets":1,"reps":"2 min","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-c-s5"}],"splitId":"youth","position":2}},{"kind":"trainingWorkouts","id":"youth-d","payload":{"dayLabel":"Slot D","title":"Athletic Conditioning & Total-Body Integration","subtitle":"Rehoboth Barbell youth rotation","minutes":60,"sections":[{"type":"Warmup_Armor","title":"Knee, back & hip armor","minutes":8,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:00–0:08 • Reinforce quiet foot contact and balanced knee tracking.","exercises":[{"exerciseId":"ankle-rock","sets":1,"reps":"10/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"90-90-hip-switch","sets":1,"reps":"8/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"glute-bridge","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-squat","sets":1,"reps":"10","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"mini-band-clamshell","sets":1,"reps":"12/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"piriformis-figure-four-stretch","sets":1,"reps":"30s/side","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-d-s1"},{"type":"Superset","title":"Strength activation & fundamentals","minutes":14,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:08–0:22 • A1/A2 trap bar + push press. B1/B2 reverse lunge + row.","exercises":[{"exerciseId":"trap-bar-deadlift","sets":3,"reps":"6","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"db-push-press","sets":3,"reps":"8","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"goblet-reverse-lunge","sets":3,"reps":"8/leg","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"single-arm-db-row","sets":3,"reps":"8/arm","rest":45,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-d-s2"},{"type":"Interval_HIIT","title":"Speed, deceleration & game-speed endurance","minutes":23,"rounds":4,"workSeconds":25,"recoverySeconds":35,"cue":"0:22–0:45 • Rehearse the jump stop before increasing speed.","exercises":[{"exerciseId":"transition-sprint-and-1-2-jump-stop","sets":4,"reps":"3","rest":40,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"lateral-cone-weave","sets":3,"reps":"25s","rest":35,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"bear-crawl","sets":3,"reps":"25s","rest":35,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"broad-jump-and-stick","sets":3,"reps":"3","rest":35,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"court-shuttle","sets":3,"reps":"25s","rest":35,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-d-s3"},{"type":"Interval_HIIT","title":"No Self-Inflicted Wounds finisher","minutes":10,"rounds":3,"workSeconds":30,"recoverySeconds":30,"cue":"0:45–0:55 • Score clean transitions and clear teammate communication.","exercises":[{"exerciseId":"team-relay-shuttle","sets":3,"reps":"30s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7},{"exerciseId":"hollow-hold","sets":3,"reps":"20s","rest":30,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-d-s4"},{"type":"Timed","title":"Nasal breathing reset & fuel takeaway","minutes":5,"rounds":1,"workSeconds":30,"recoverySeconds":15,"cue":"0:55–1:00 • Regroup and review the next water break and meal plan.","exercises":[{"exerciseId":"nasal-breathing-reset","sets":1,"reps":"2 min","rest":0,"cue":"","tempo":"2-0-1-0","rpe":7}],"id":"youth-d-s5"}],"splitId":"youth","position":3}},{"kind":"ops_groups","id":"performance","payload":{"title":"Rehoboth Performance Team","description":"Training updates and gym announcements.","audience":"all","active":true}},{"kind":"ops_groups","id":"youth-training","payload":{"title":"Youth Performance Families","description":"Youth training and tournament announcements for guardians.","audience":"families","active":true}}]$tta_catalogue$::jsonb) as seed(kind text, id text, payload jsonb)
on conflict (kind, id) do update set payload = excluded.payload;

create or replace function private.tta_fill_calendar(p_tenant uuid, p_now timestamptz)
returns void language plpgsql security definer set search_path = '' as $$
declare
  local_day date := (p_now at time zone 'America/New_York')::date;
begin
  perform private.tta_lock_tenant(p_tenant);
  insert into public.tta_records (tenant_id, kind, id, owner_id, payload)
  select p_tenant, 'ops_slots', 'anchor-' || scheduled.day::text || '-' || replace(scheduled.clock, ':', ''), null,
    jsonb_build_object('kind', scheduled.kind, 'date', scheduled.day::text, 'time', scheduled.clock,
      'title', scheduled.title, 'duration', scheduled.duration, 'capacity', scheduled.capacity,
      'startsAt', private.tta_ops_iso(scheduled.start_time),
      'endsAt', private.tta_ops_iso(scheduled.start_time + make_interval(mins => scheduled.duration)), 'closed', false)
  from (
    select local_day + offset_day as day, plan.*, ((local_day + offset_day) + plan.clock::time) at time zone 'America/New_York' as start_time
    from generate_series(0, 55) as offset_day
    join (values
      (1, 'PT_1on1', '16:30', 'Private coaching', 60, 1),
      (1, 'Makeup', '17:30', 'Make-up session', 60, 1),
      (2, 'Group_Class', '17:30', 'Youth performance', 60, 10),
      (3, 'Consultation', '16:30', 'Consultation', 30, 1),
      (3, 'PT_1on1', '17:30', 'Private coaching', 60, 1),
      (4, 'Boxing_HIIT', '17:30', 'Boxing / HIIT', 60, 10),
      (6, 'Group_Class', '09:00', 'Youth performance', 60, 10),
      (6, 'Group_Class', '10:00', 'Youth performance', 60, 10)
    ) as plan(weekday, kind, clock, title, duration, capacity)
    on extract(isodow from local_day + offset_day) = plan.weekday
  ) scheduled
  where not exists (
    select 1 from public.tta_records existing
    where existing.tenant_id = p_tenant and existing.kind = 'ops_slots'
      and coalesce((existing.payload->>'closed')::boolean, false) = false
      and (existing.payload->>'startsAt')::timestamptz < scheduled.start_time + make_interval(mins => scheduled.duration)
      and (existing.payload->>'endsAt')::timestamptz > scheduled.start_time
  )
  on conflict (tenant_id, kind, id) do nothing;
end;
$$;

create or replace function private.tta_seed_workspace(p_tenant uuid)
returns void language plpgsql security definer set search_path = '' as $$
begin
  insert into public.tta_records (tenant_id, kind, id, owner_id, payload)
  select p_tenant, seed.kind, seed.id, null, seed.payload from private.tta_catalogue seed
  on conflict (tenant_id, kind, id) do nothing;
  perform private.tta_fill_calendar(p_tenant, now());
end;
$$;

create or replace function private.tta_seed_new_workspace()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  perform private.tta_seed_workspace(new.id);
  return new;
end;
$$;

drop trigger if exists tta_seed_new_workspace on public.tta_tenants;
create trigger tta_seed_new_workspace after insert on public.tta_tenants
for each row execute function private.tta_seed_new_workspace();

create or replace function private.tta_run_maintenance()
returns void language plpgsql security definer set search_path = '' as $$
declare
  workspace uuid;
  run_at timestamptz := now();
begin
  for workspace in select id from public.tta_tenants order by id loop
    perform private.tta_fill_calendar(workspace, run_at);
    perform private.tta_ops_reminders(workspace, run_at);
  end loop;
  delete from private.tta_invites where expires_at <= run_at;
end;
$$;

revoke all on function private.tta_fill_calendar(uuid, timestamptz), private.tta_seed_workspace(uuid),
  private.tta_seed_new_workspace(), private.tta_run_maintenance() from public, anon, authenticated;

do $$
declare workspace uuid;
begin
  for workspace in select id from public.tta_tenants order by id loop
    perform private.tta_seed_workspace(workspace);
  end loop;
end;
$$;

commit;


begin;

-- Apply as the database owner. This migration leaves youth enrollment closed.
-- Only publish an operator-reviewed notice and enable a workspace through the SQL Editor.
create or replace function private.tta_valid_youth_notice(p_notice jsonb)
returns boolean language sql immutable set search_path = '' as $$
  select jsonb_typeof(p_notice) = 'object'
    and octet_length(p_notice::text) <= 180000
    and not exists (
      select 1 from (values
        ('version', 48), ('operator', 120), ('contactEmail', 254), ('contactAddress', 400),
        ('collection', 5000), ('use', 5000), ('disclosure', 5000), ('retention', 5000),
        ('parentRights', 5000), ('directNotice', 5000), ('verification', 5000)
      ) required(field, max_length)
      where jsonb_typeof(p_notice->required.field) is distinct from 'string'
        or char_length(btrim(p_notice->>required.field)) not between 1 and required.max_length
    )
    and (p_notice->>'contactEmail') ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$';
$$;

create table if not exists private.tta_youth_privacy_settings (
  tenant_id uuid primary key references public.tta_tenants(id) on delete cascade,
  enabled boolean not null default false,
  notice jsonb not null check (private.tta_valid_youth_notice(notice)),
  published_at timestamptz not null default now()
);

create table if not exists private.tta_guardian_consent_requests (
  id uuid primary key default pg_catalog.gen_random_uuid(),
  tenant_id uuid not null,
  household_id text not null,
  guardian_id text not null,
  youth_id text,
  version text not null,
  notice_hash bytea not null,
  status text not null check (status in ('requested', 'verified', 'consumed', 'canceled')),
  requested_at timestamptz not null default now(),
  verified_at timestamptz,
  verified_by text,
  evidence_ref text,
  foreign key (tenant_id, household_id) references public.tta_households(tenant_id, id) on delete cascade,
  foreign key (tenant_id, guardian_id) references public.tta_profiles(tenant_id, id) on delete cascade,
  foreign key (tenant_id, youth_id) references public.tta_profiles(tenant_id, id) on delete cascade,
  foreign key (tenant_id, verified_by) references public.tta_profiles(tenant_id, id) on delete set null (verified_by)
);
create index if not exists tta_guardian_consent_scope on private.tta_guardian_consent_requests
  (tenant_id, household_id, status, guardian_id);

create table if not exists private.tta_youth_privacy_consents (
  tenant_id uuid not null,
  youth_id text not null,
  guardian_id text not null,
  version text not null,
  notice_hash bytea not null,
  verified_at timestamptz not null,
  withdrawn_at timestamptz,
  primary key (tenant_id, youth_id),
  foreign key (tenant_id, youth_id) references public.tta_profiles(tenant_id, id) on delete cascade,
  foreign key (tenant_id, guardian_id) references public.tta_profiles(tenant_id, id) on delete cascade
);

create table if not exists private.tta_youth_erasure_requests (
  id uuid primary key default pg_catalog.gen_random_uuid(),
  tenant_id uuid not null,
  household_id text not null,
  guardian_id text not null,
  youth_id text,
  requested_at timestamptz not null default now(),
  completed_at timestamptz,
  -- The project owner clears the remaining identity through Supabase Auth after
  -- confirming that the account is dedicated to this app. Never expose this UUID.
  auth_cleanup_id uuid references auth.users(id) on delete set null,
  foreign key (tenant_id, household_id) references public.tta_households(tenant_id, id) on delete cascade,
  foreign key (tenant_id, guardian_id) references public.tta_profiles(tenant_id, id) on delete cascade,
  foreign key (tenant_id, youth_id) references public.tta_profiles(tenant_id, id) on delete set null (youth_id)
);
create unique index if not exists tta_youth_erasure_pending on private.tta_youth_erasure_requests
  (tenant_id, youth_id) where completed_at is null and youth_id is not null;

alter table private.tta_youth_privacy_settings enable row level security;
alter table private.tta_guardian_consent_requests enable row level security;
alter table private.tta_youth_privacy_consents enable row level security;
alter table private.tta_youth_erasure_requests enable row level security;
revoke all on private.tta_youth_privacy_settings, private.tta_guardian_consent_requests,
  private.tta_youth_privacy_consents, private.tta_youth_erasure_requests from public, anon, authenticated;

create or replace function private.tta_youth_notice_digest(p_notice jsonb)
returns bytea language sql immutable strict set search_path = '' as $$
  select pg_catalog.sha256(pg_catalog.convert_to(p_notice::text, 'UTF8'));
$$;

create or replace function private.tta_public_youth_notice(p_notice jsonb)
returns jsonb language sql immutable strict set search_path = '' as $$
  select jsonb_object_agg(key, value)
  from jsonb_each(p_notice)
  where key in ('version','operator','contactEmail','contactAddress','collection','use','disclosure',
    'retention','parentRights','directNotice','verification');
$$;

create or replace function private.tta_privacy_notice_impl(p_tenant uuid)
returns jsonb language plpgsql stable security definer set search_path = '' as $$
declare
  settings private.tta_youth_privacy_settings;
  candidate uuid;
begin
  candidate := p_tenant;
  if candidate is null then
    select (array_agg(s.tenant_id))[1] into candidate
    from private.tta_youth_privacy_settings s
    where s.enabled and s.published_at <= now()
    having count(*) = 1;
  end if;
  select s.* into settings from private.tta_youth_privacy_settings s
  where s.tenant_id = candidate and s.published_at <= now();
  return jsonb_build_object('notice', private.tta_public_youth_notice(settings.notice),
    'youthEnrollment', coalesce(settings.enabled, false));
end;
$$;

create or replace function public.tta_privacy_notice(p_tenant uuid default null)
returns jsonb language sql stable security invoker set search_path = '' as $$
  select private.tta_privacy_notice_impl(p_tenant);
$$;

create or replace function private.tta_youth_active_guardian(p_tenant uuid, p_household text, p_guardian text)
returns boolean language sql stable set search_path = '' as $$
  select exists (
    select 1 from public.tta_profiles g join auth.users u on u.id = g.auth_id
    where g.tenant_id = p_tenant and g.id = p_guardian and g.household_id = p_household
      and g.role = 'family_parent' and g.status = 'active'
      and u.email_confirmed_at is not null and lower(u.email) = g.email
  );
$$;

-- Replace the preliminary core grant check. A hand-inserted core grant alone is insufficient.
create or replace function private.tta_youth_allowed(p_tenant uuid, p_id text)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from private.tta_youth_privacy_settings s
    join private.tta_youth_privacy_consents c on c.tenant_id = s.tenant_id
    join private.tta_youth_grants g on g.tenant_id = c.tenant_id and g.profile_id = c.youth_id
    join public.tta_profiles p on p.tenant_id = c.tenant_id and p.id = c.youth_id
    where s.tenant_id = p_tenant and c.youth_id = p_id and s.enabled and s.published_at <= now()
      and p.role = 'youth_athlete' and c.withdrawn_at is null and c.verified_at <= now()
      and g.revoked_at is null and g.reviewed_at = c.verified_at
      and c.version = s.notice->>'version' and c.notice_hash = private.tta_youth_notice_digest(s.notice)
      and private.tta_youth_active_guardian(p_tenant, p.household_id, c.guardian_id)
      and not exists (
        select 1 from private.tta_youth_erasure_requests d
        where d.tenant_id = p_tenant and d.youth_id = p_id and d.completed_at is null
      )
  );
$$;

create or replace function private.tta_youth_owner_visible(p_tenant uuid, p_owner text)
returns boolean language sql stable set search_path = '' as $$
  select not exists (
    select 1 from public.tta_profiles p where p.tenant_id = p_tenant and p.id = p_owner
      and p.role = 'youth_athlete' and not private.tta_youth_allowed(p_tenant, p_owner)
  );
$$;

-- Frozen children are handled via the explicit privacy RPC, outside ordinary roster/record reads.
create or replace function private.tta_can_read_owner(p_tenant uuid, p_owner text)
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(a.tenant_id = p_tenant and private.tta_scope_owner(a, p_owner)
    and private.tta_youth_owner_visible(p_tenant, p_owner), false)
  from private.tta_actor() a;
$$;

drop policy if exists tta_record_select on public.tta_records;
create policy tta_record_select on public.tta_records for select to authenticated
  using (private.tta_is_coach(tenant_id) and private.tta_can_read_owner(tenant_id, owner_id));

drop policy if exists tta_audit_select on public.tta_audit;
create policy tta_audit_select on public.tta_audit for select to authenticated
  using (private.tta_is_coach(tenant_id)
    and private.tta_can_read_owner(tenant_id, actor_id) and private.tta_can_read_owner(tenant_id, subject_id));

create or replace function private.tta_read_records_impl(p_kinds text[], p_offset integer, p_limit integer, p_owner text)
returns setof public.tta_records language plpgsql stable security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
begin
  if actor.id is null then raise insufficient_privilege using message = 'Sign in to an active TTA account.'; end if;
  if p_kinds is null or cardinality(p_kinds) not between 1 and 60
      or p_offset is null or p_offset < 0 or p_limit is null or p_limit not between 1 and 500 then
    raise invalid_parameter_value using message = 'Choose record types and a valid page.';
  end if;
  return query
  select r.tenant_id, r.kind, r.id, r.owner_id, private.tta_visible_payload(actor, r.kind, r.payload)
  from public.tta_records r
  where r.tenant_id = actor.tenant_id and r.kind = any(p_kinds)
    and (p_owner is null or r.owner_id is null or r.owner_id = p_owner)
    and private.tta_youth_owner_visible(r.tenant_id, r.owner_id)
    and private.tta_can_read_record(actor, r)
  order by r.kind, r.id
  limit p_limit offset p_offset;
end;
$$;

create or replace function private.tta_privacy_target(p_actor public.tta_profiles, p_id text)
returns public.tta_profiles language plpgsql stable set search_path = '' as $$
declare
  child public.tta_profiles;
begin
  select p.* into child from public.tta_profiles p
  where p.tenant_id = p_actor.tenant_id and p.id = p_id and p.role = 'youth_athlete'
    and (p_actor.role = 'coach' or (p_actor.role = 'family_parent' and p.household_id = p_actor.household_id));
  if child.id is null then raise sqlstate 'PT404' using message = 'Youth profile not found.'; end if;
  return child;
end;
$$;

create or replace function private.tta_privacy_state(p_tenant uuid, p_youth text)
returns text language sql stable set search_path = '' as $$
  select case
    when exists (select 1 from private.tta_youth_erasure_requests d
      where d.tenant_id = p_tenant and d.youth_id = p_youth and d.completed_at is null) then 'deletion_requested'
    when exists (select 1 from private.tta_youth_privacy_consents c
      where c.tenant_id = p_tenant and c.youth_id = p_youth and c.withdrawn_at is not null) then 'withdrawn'
    when private.tta_youth_allowed(p_tenant, p_youth) then 'verified'
    when exists (select 1 from private.tta_youth_privacy_consents c
      where c.tenant_id = p_tenant and c.youth_id = p_youth) then 'renewal_required'
    else 'unverified'
  end;
$$;

create or replace function private.tta_privacy_overview(
  p_actor public.tta_profiles, p_settings private.tta_youth_privacy_settings
)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  consents jsonb;
  requests jsonb;
  children jsonb;
  grants jsonb := '[]';
  eligible_guardians jsonb := '[]';
  pending_guardians jsonb := '[]';
begin
  select coalesce(jsonb_agg(q.item order by q.requested_at desc), '[]') into consents from (
    select r.requested_at, jsonb_build_object(
      'id', r.id, 'householdId', h.id, 'householdName', h.name, 'guardianId', g.id, 'guardianName', g.full_name,
      'youthId', r.youth_id, 'version', r.version, 'status', r.status,
      'requestedAt', r.requested_at, 'verifiedAt', r.verified_at
    ) as item
    from private.tta_guardian_consent_requests r
    join public.tta_households h on h.tenant_id = r.tenant_id and h.id = r.household_id
    join public.tta_profiles g on g.tenant_id = r.tenant_id and g.id = r.guardian_id
    where r.tenant_id = p_actor.tenant_id and (p_actor.role = 'coach' or r.guardian_id = p_actor.id)
      and p_settings.published_at <= now()
      and r.notice_hash = private.tta_youth_notice_digest(p_settings.notice)
      and (r.status = 'requested' or (r.status = 'verified' and r.verified_at > now() - interval '30 days'
        and private.tta_youth_active_guardian(r.tenant_id, r.household_id, r.guardian_id)))
    order by r.requested_at desc limit 200
  ) q;
  if p_actor.role = 'coach' and p_settings.enabled and p_settings.published_at <= now() then
    select coalesce(jsonb_agg(v), '[]') into grants from jsonb_array_elements(consents) v
    where v->>'status' = 'verified' and v->>'youthId' is null;
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', g.id, 'fullName', g.full_name, 'householdId', h.id, 'householdName', h.name
    ) order by h.name, g.full_name, g.id), '[]') into eligible_guardians
    from public.tta_profiles g
    join public.tta_households h on h.tenant_id = g.tenant_id and h.id = g.household_id
    where g.tenant_id = p_actor.tenant_id and g.role = 'family_parent'
      and private.tta_youth_active_guardian(g.tenant_id, g.household_id, g.id);
    select coalesce(jsonb_agg(jsonb_build_object(
      'id', g.id, 'fullName', g.full_name, 'status', g.status, 'householdId', h.id, 'householdName', h.name
    ) order by h.name, g.full_name, g.id), '[]') into pending_guardians
    from public.tta_profiles g
    join public.tta_households h on h.tenant_id = g.tenant_id and h.id = g.household_id
    where g.tenant_id = p_actor.tenant_id and g.role = 'family_parent' and g.status <> 'inactive'
      and not private.tta_youth_active_guardian(g.tenant_id, g.household_id, g.id);
  end if;
  select coalesce(jsonb_agg(q.item order by q.requested_at desc), '[]') into requests from (
    select r.requested_at, jsonb_build_object(
      'id', r.id, 'youthId', r.youth_id, 'requestedAt', r.requested_at, 'completedAt', r.completed_at,
      'householdName', h.name
    ) || case when p_actor.role = 'coach' then jsonb_build_object(
      'authCleanupRequired', r.auth_cleanup_id is not null) else '{}'::jsonb end as item
    from private.tta_youth_erasure_requests r
    join public.tta_households h on h.tenant_id = r.tenant_id and h.id = r.household_id
    where r.tenant_id = p_actor.tenant_id and (p_actor.role = 'coach' or r.guardian_id = p_actor.id)
    order by r.requested_at desc limit 100
  ) q;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id', p.id, 'fullName', p.full_name, 'householdId', p.household_id,
    'state', private.tta_privacy_state(p.tenant_id, p.id)
  ) order by p.full_name, p.id), '[]') into children
  from public.tta_profiles p where p.tenant_id = p_actor.tenant_id and p.role = 'youth_athlete'
    and (p_actor.role = 'coach' or p.household_id = p_actor.household_id);
  return jsonb_build_object('enabled', coalesce(p_settings.enabled and p_settings.published_at <= now(),false),
    'notice', case when p_settings.published_at <= now() then private.tta_public_youth_notice(p_settings.notice) end,
    'consents', consents, 'requests', requests, 'children', children, 'availableGrants', grants,
    'eligibleGuardians', eligible_guardians, 'pendingGuardians', pending_guardians);
end;
$$;

create or replace function private.tta_privacy_audit(
  p_actor public.tta_profiles, p_subject text, p_action text, p_detail jsonb
)
returns void language sql set search_path = '' as $$
  insert into public.tta_audit (tenant_id, actor_id, subject_id, action, detail)
  values ((p_actor).tenant_id, (p_actor).id, p_subject, p_action, p_detail);
$$;

create or replace function private.tta_attach_youth_consent(
  p_child public.tta_profiles, p_request private.tta_guardian_consent_requests
)
returns void language plpgsql set search_path = '' as $$
begin
  insert into private.tta_youth_privacy_consents
    (tenant_id, youth_id, guardian_id, version, notice_hash, verified_at, withdrawn_at)
  values (p_child.tenant_id, p_child.id, p_request.guardian_id, p_request.version,
    p_request.notice_hash, p_request.verified_at, null)
  on conflict (tenant_id, youth_id) do update
    set guardian_id = excluded.guardian_id, version = excluded.version,
      notice_hash = excluded.notice_hash, verified_at = excluded.verified_at, withdrawn_at = null;
  insert into private.tta_youth_grants (tenant_id, profile_id, reviewed_at, revoked_at)
  values (p_child.tenant_id, p_child.id, p_request.verified_at, null)
  on conflict (tenant_id, profile_id) do update
    set reviewed_at = excluded.reviewed_at, revoked_at = null;
end;
$$;

create or replace function private.tta_freeze_youth(p_child public.tta_profiles, p_time timestamptz)
returns void language plpgsql set search_path = '' as $$
begin
  update public.tta_profiles p set auth_invalid_before = p_time
  where p.tenant_id = p_child.tenant_id and p.id = p_child.id and p.role = 'youth_athlete';
  delete from private.tta_invites i where i.tenant_id = p_child.tenant_id and i.profile_id = p_child.id;
  if p_child.auth_id is not null and pg_catalog.has_table_privilege('auth.sessions', 'DELETE') then
    -- Revoke sessions of the uniquely linked youth identity in this Supabase project.
    delete from auth.sessions s where s.user_id = p_child.auth_id;
  end if;
end;
$$;

create or replace function private.tta_withdraw_youth(
  p_actor public.tta_profiles, p_child public.tta_profiles, p_remove boolean
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  stamp timestamptz := clock_timestamp();
  request_id uuid;
begin
  update private.tta_youth_privacy_consents c set withdrawn_at = coalesce(c.withdrawn_at, stamp)
  where c.tenant_id = p_child.tenant_id and c.youth_id = p_child.id;
  update private.tta_youth_grants g set revoked_at = coalesce(g.revoked_at, stamp)
  where g.tenant_id = p_child.tenant_id and g.profile_id = p_child.id;
  update private.tta_guardian_consent_requests r set status = 'canceled'
  where r.tenant_id = p_child.tenant_id and r.youth_id = p_child.id and r.status in ('requested','verified');
  perform private.tta_freeze_youth(p_child, stamp);
  if p_remove then
    select r.id into request_id from private.tta_youth_erasure_requests r
    where r.tenant_id = p_child.tenant_id and r.youth_id = p_child.id and r.completed_at is null;
    if request_id is null then
      insert into private.tta_youth_erasure_requests (tenant_id, household_id, guardian_id, youth_id)
      values (p_child.tenant_id, p_child.household_id, p_actor.id, p_child.id) returning id into request_id;
      perform private.tta_privacy_audit(p_actor, p_child.id, 'privacy.erasure_requested', jsonb_build_object('requestId',request_id));
    end if;
    return jsonb_build_object('id', request_id);
  end if;
  perform private.tta_privacy_audit(p_actor, p_child.id, 'privacy.consent_withdrawn', '{}'::jsonb);
  return '{"ok":true}'::jsonb;
end;
$$;

create or replace function private.tta_erase_youth(
  p_actor public.tta_profiles, p_request private.tta_youth_erasure_requests
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  child public.tta_profiles := private.tta_privacy_target(p_actor, p_request.youth_id);
  stamp timestamptz := clock_timestamp();
begin
  perform private.tta_freeze_youth(child, stamp);
  -- Keep shared credit amounts and remove the link to a deleted booking.
  update public.tta_records makeup set payload = jsonb_set(makeup.payload, '{usedBy}', '"erased-booking"'::jsonb)
  where makeup.tenant_id = child.tenant_id and makeup.kind = 'ops_makeups' and makeup.owner_id = child.household_id
    and exists (
      select 1 from public.tta_records booking where booking.tenant_id = child.tenant_id
        and booking.kind = 'ops_bookings' and booking.owner_id = child.id and booking.id = makeup.payload->>'usedBy'
    );
  delete from public.tta_records r where r.tenant_id = child.tenant_id and r.owner_id = child.id;
  delete from public.tta_audit a where a.tenant_id = child.tenant_id and (a.actor_id = child.id or a.subject_id = child.id);
  update private.tta_youth_erasure_requests r set completed_at = stamp, youth_id = null, auth_cleanup_id = child.auth_id
  where r.tenant_id = child.tenant_id and r.id = p_request.id;
  delete from public.tta_profiles p where p.tenant_id = child.tenant_id and p.id = child.id and p.role = 'youth_athlete';
  perform private.tta_privacy_audit(p_actor, p_request.guardian_id, 'privacy.erasure_completed',
    jsonb_build_object('requestId', p_request.id, 'authCleanupRequired', child.auth_id is not null));
  return jsonb_build_object('ok', true, 'authCleanupRequired', child.auth_id is not null);
end;
$$;

create or replace function private.tta_privacy_request_consent(
  p_actor public.tta_profiles, p_settings private.tta_youth_privacy_settings, p_payload jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  child public.tta_profiles;
  request_id uuid;
  digest bytea := private.tta_youth_notice_digest(p_settings.notice);
begin
  if not coalesce(p_settings.enabled and p_settings.published_at <= now(), false) then
    raise insufficient_privilege using message = 'Youth enrollment is closed.';
  end if;
  if p_payload->>'noticeVersion' is distinct from p_settings.notice->>'version' then
    raise sqlstate 'PT409' using message = 'Read the current privacy notice first.';
  end if;
  if nullif(p_payload->>'youthId','') is not null then
    child := private.tta_privacy_target(p_actor, p_payload->>'youthId');
    if private.tta_privacy_state(child.tenant_id, child.id) in ('deletion_requested','verified') then
      raise sqlstate 'PT409' using message = 'This profile cannot start a new consent request.';
    end if;
  end if;
  select r.id into request_id from private.tta_guardian_consent_requests r
  where r.tenant_id = p_actor.tenant_id and r.guardian_id = p_actor.id
    and r.notice_hash = digest and r.youth_id is not distinct from child.id
    and (r.status = 'requested' or (r.status = 'verified' and r.verified_at > now() - interval '30 days'))
  order by r.requested_at desc limit 1;
  if request_id is null then
    insert into private.tta_guardian_consent_requests
      (tenant_id, household_id, guardian_id, youth_id, version, notice_hash, status)
    values (p_actor.tenant_id, p_actor.household_id, p_actor.id, child.id,
      p_settings.notice->>'version', digest, 'requested')
    returning id into request_id;
    perform private.tta_privacy_audit(p_actor, coalesce(child.id, p_actor.id), 'privacy.consent_requested',
      jsonb_build_object('requestId', request_id, 'version', p_settings.notice->>'version'));
  end if;
  return jsonb_build_object('id', request_id);
end;
$$;

create or replace function private.tta_privacy_verify_consent(
  p_actor public.tta_profiles, p_settings private.tta_youth_privacy_settings, p_payload jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  grant_request private.tta_guardian_consent_requests;
  child public.tta_profiles;
  evidence text := nullif(btrim(coalesce(p_payload->>'reference', '')), '');
begin
  if not coalesce(p_settings.enabled and p_settings.published_at <= now(), false) then
    raise insufficient_privilege using message = 'Youth enrollment is closed.';
  end if;
  if p_payload->'confirmed' is distinct from 'true'::jsonb then
    raise invalid_parameter_value using message = 'Confirm that you verified the guardian’s consent.';
  end if;
  if evidence is null then
    evidence := 'VERIFIED-' || to_char(now() at time zone 'America/New_York', 'YYYY-MM-DD');
  elsif char_length(evidence) > 80 then
    raise invalid_parameter_value using message = 'Reference note must be 80 characters or fewer.';
  end if;
  select r.* into grant_request from private.tta_guardian_consent_requests r
  where r.tenant_id = p_actor.tenant_id and r.id::text = p_payload->>'id' and r.status = 'requested'
    and r.notice_hash = private.tta_youth_notice_digest(p_settings.notice);
  if grant_request.id is null then raise sqlstate 'PT404' using message = 'Consent request not found.'; end if;
  if not private.tta_youth_active_guardian(grant_request.tenant_id, grant_request.household_id, grant_request.guardian_id) then
    raise sqlstate 'PT409' using message = 'The guardian’s account must be active.';
  end if;
  if grant_request.youth_id is not null then
    child := private.tta_privacy_target(p_actor, grant_request.youth_id);
    if child.household_id <> grant_request.household_id
        or private.tta_privacy_state(child.tenant_id, child.id) in ('deletion_requested','verified') then
      raise sqlstate 'PT409' using message = 'This profile cannot renew its consent.';
    end if;
  end if;
  update private.tta_guardian_consent_requests r set
    status = case when child.id is not null then 'consumed' else 'verified' end,
    verified_at = now(), verified_by = p_actor.id, evidence_ref = evidence
  where r.tenant_id = p_actor.tenant_id and r.id = grant_request.id
  returning * into grant_request;
  if child.id is not null then
    perform private.tta_attach_youth_consent(child, grant_request);
    -- Require a fresh Auth session after verification of renewed consent.
    if child.auth_id is not null then
      perform private.tta_freeze_youth(child, clock_timestamp());
    end if;
  end if;
  perform private.tta_privacy_audit(p_actor, coalesce(child.id, grant_request.guardian_id), 'privacy.consent_verified',
    jsonb_build_object('requestId', grant_request.id, 'version', grant_request.version, 'method', 'signed_form'));
  return '{"ok":true}'::jsonb;
end;
$$;

create or replace function private.tta_youth_provision_impl(p_profile jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_require_coach();
  settings private.tta_youth_privacy_settings;
  grant_request private.tta_guardian_consent_requests;
  child public.tta_profiles;
  household_key text := btrim(p_profile->>'householdId');
  raw_email text := lower(nullif(btrim(coalesce(p_profile->>'email', '')), ''));
  account_email text;
  has_own_login boolean;
  account_name text := btrim(coalesce(p_profile->>'fullName', ''));
  raw_dob text := nullif(btrim(coalesce(p_profile->>'dob', '')), '');
  clean_input jsonb;
  profile_payload jsonb;
begin
  if jsonb_typeof(p_profile) is distinct from 'object' or p_profile->>'role' is distinct from 'youth_athlete'
      or coalesce(char_length(account_name), 0) not between 1 and 100 then
    raise invalid_parameter_value using message = 'Enter the youth athlete’s name.';
  end if;
  if raw_email is not null then
    if char_length(raw_email) not between 3 and 254
        or raw_email !~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' then
      raise invalid_parameter_value using message = 'Enter a valid email address, or leave email blank for a parent-managed profile.';
    end if;
    account_email := raw_email;
    has_own_login := true;
  else
    account_email := 'youth-' || replace(pg_catalog.gen_random_uuid()::text, '-', '') || '@no-login.tta.local';
    has_own_login := false;
  end if;
  if raw_dob is not null and raw_dob !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
    raise invalid_parameter_value using message = 'Enter a valid date of birth (YYYY-MM-DD), or leave it blank.';
  end if;

  select s.* into settings from private.tta_youth_privacy_settings s
  where s.tenant_id = actor.tenant_id and s.enabled and s.published_at <= now();
  if settings.tenant_id is null then raise insufficient_privilege using message = 'Youth enrollment is closed.'; end if;

  select r.* into grant_request from private.tta_guardian_consent_requests r
  where r.tenant_id = actor.tenant_id and r.id::text = p_profile->>'privacyGrantId'
    and r.household_id = household_key and r.youth_id is null and r.status = 'verified'
    and r.notice_hash = private.tta_youth_notice_digest(settings.notice)
    and r.verified_at <= now() and r.verified_at > now() - interval '30 days'
    and private.tta_youth_active_guardian(r.tenant_id, r.household_id, r.guardian_id);
  if grant_request.id is null then
    raise sqlstate 'PT409' using message = 'Choose current verified guardian consent for this household.';
  end if;
  if exists (select 1 from public.tta_profiles p where p.tenant_id = actor.tenant_id and p.email = account_email) then
    raise sqlstate 'PT409' using message = 'That email is already used in this workspace.';
  end if;

  clean_input := p_profile - 'ageBracket' - 'baseline' - 'adultAttested';
  if raw_dob is null then
    clean_input := clean_input - 'dob';
  end if;
  if nullif(btrim(coalesce(p_profile->>'age', '')), '') is null then
    clean_input := clean_input - 'age';
  end if;

  profile_payload := private.tta_profile_payload(actor.tenant_id, 'youth_athlete',
    jsonb_build_object('assignedCoachId', actor.id, 'color', 'amber', 'week', 1),
    clean_input);
  insert into public.tta_profiles (tenant_id, household_id, email, full_name, role, status, payload)
  values (
    actor.tenant_id, household_key, account_email, account_name, 'youth_athlete',
    case when has_own_login then 'invited' else 'active' end,
    profile_payload
  )
  returning * into child;
  perform private.tta_attach_youth_consent(child, grant_request);
  update private.tta_guardian_consent_requests r set status = 'consumed', youth_id = child.id
  where r.tenant_id = actor.tenant_id and r.id = grant_request.id;
  perform private.tta_privacy_audit(actor, child.id, 'profile.created', '{}'::jsonb);
  perform private.tta_privacy_audit(actor, child.id, 'privacy.consent_attached',
    jsonb_build_object('requestId', grant_request.id, 'version', grant_request.version));
  return jsonb_build_object(
    'profile', to_jsonb(child),
    'invitation', case when has_own_login then private.tta_make_invite(actor, child) else null end
  );
end;
$$;

create or replace function private.tta_privacy_export(p_actor public.tta_profiles, p_child public.tta_profiles)
returns jsonb language plpgsql set search_path = '' as $$
declare
  records jsonb;
  consent jsonb;
begin
  select coalesce(jsonb_agg(jsonb_build_object('kind',r.kind, 'id',r.id, 'data',r.payload) order by r.kind,r.id),'[]') into records
  from public.tta_records r where r.tenant_id = p_child.tenant_id and r.owner_id = p_child.id;
  select jsonb_build_object('version',c.version,'verifiedAt',c.verified_at,'withdrawnAt',c.withdrawn_at) into consent
  from private.tta_youth_privacy_consents c where c.tenant_id = p_child.tenant_id and c.youth_id = p_child.id;
  perform private.tta_privacy_audit(p_actor, p_child.id, 'privacy.data_exported', '{}'::jsonb);
  return jsonb_build_object('profile', p_child.payload || jsonb_build_object(
    'id',p_child.id,'tenantId',p_child.tenant_id,'householdId',p_child.household_id,'email',p_child.email,
    'fullName',p_child.full_name,'role',p_child.role,'status',p_child.status,'createdAt',p_child.created_at
  ), 'consent', consent, 'records', records);
end;
$$;

create or replace function private.tta_privacy_record_consent(
  p_actor public.tta_profiles, p_settings private.tta_youth_privacy_settings, p_payload jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  guardian public.tta_profiles;
  child public.tta_profiles;
  grant_request private.tta_guardian_consent_requests;
  evidence text := nullif(btrim(coalesce(p_payload->>'reference', '')), '');
  digest bytea;
begin
  if not coalesce(p_settings.enabled and p_settings.published_at <= now(), false) then
    raise insufficient_privilege using message = 'Youth enrollment is closed.';
  end if;
  if p_payload->'confirmed' is distinct from 'true'::jsonb then
    raise invalid_parameter_value using message = 'Confirm that you verified the guardian’s consent.';
  end if;
  if evidence is null then
    evidence := 'COACH-VERIFIED-' || to_char(now() at time zone 'America/New_York', 'YYYY-MM-DD');
  elsif char_length(evidence) > 80 then
    raise invalid_parameter_value using message = 'Reference note must be 80 characters or fewer.';
  end if;
  select g.* into guardian from public.tta_profiles g
  where g.tenant_id = p_actor.tenant_id and g.id = btrim(coalesce(p_payload->>'guardianId', ''))
    and g.role = 'family_parent' and g.household_id is not null;
  if guardian.id is null or not private.tta_youth_active_guardian(guardian.tenant_id, guardian.household_id, guardian.id) then
    raise sqlstate 'PT409' using message = 'Choose an active parent/guardian who has claimed their invitation and confirmed their email.';
  end if;
  if nullif(btrim(coalesce(p_payload->>'youthId', '')), '') is not null then
    child := private.tta_privacy_target(p_actor, btrim(p_payload->>'youthId'));
    if child.household_id <> guardian.household_id
        or private.tta_privacy_state(child.tenant_id, child.id) in ('deletion_requested', 'verified') then
      raise sqlstate 'PT409' using message = 'This profile cannot renew its consent.';
    end if;
  end if;
  digest := private.tta_youth_notice_digest(p_settings.notice);
  insert into private.tta_guardian_consent_requests (
    tenant_id, household_id, guardian_id, youth_id, version, notice_hash,
    status, verified_at, verified_by, evidence_ref
  )
  values (
    p_actor.tenant_id, guardian.household_id, guardian.id, child.id,
    p_settings.notice->>'version', digest,
    case when child.id is not null then 'consumed' else 'verified' end,
    now(), p_actor.id, evidence
  )
  returning * into grant_request;
  if child.id is not null then
    perform private.tta_attach_youth_consent(child, grant_request);
    if child.auth_id is not null then
      perform private.tta_freeze_youth(child, clock_timestamp());
    end if;
  end if;
  perform private.tta_privacy_audit(
    p_actor, coalesce(child.id, guardian.id), 'privacy.consent_verified',
    jsonb_build_object(
      'requestId', grant_request.id,
      'version', grant_request.version,
      'method', 'signed_form',
      'initiatedBy', 'coach'
    )
  );
  return jsonb_build_object('ok', true, 'id', grant_request.id, 'householdId', guardian.household_id);
end;
$$;

create or replace function private.tta_privacy_impl(p_action text, p_payload jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
  settings private.tta_youth_privacy_settings;
  child public.tta_profiles;
  request_id uuid;
  deletion_request private.tta_youth_erasure_requests;
begin
  if actor.id is null or actor.role not in ('coach','family_parent') then
    raise insufficient_privilege using message = 'A coach or linked guardian account is required.';
  end if;
  if p_action is null or p_action not in ('overview','status','request','cancel-consent','verify','record-consent','export','withdraw','request-erasure','erase')
      or jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text) > 24000 then
    raise invalid_parameter_value using message = 'Choose a valid privacy action.';
  end if;
  if p_action not in ('overview','status') then
    perform private.tta_lock_tenant(actor.tenant_id);
    actor := private.tta_actor();
    if actor.id is null or actor.role not in ('coach','family_parent') then
      raise insufficient_privilege using message = 'A coach or linked guardian account is required.';
    end if;
  end if;

  select s.* into settings from private.tta_youth_privacy_settings s where s.tenant_id = actor.tenant_id;
  if p_action = 'overview' then return private.tta_privacy_overview(actor, settings); end if;

  if p_action = 'status' then
    child := private.tta_privacy_target(actor, p_payload->>'youthId');
    return jsonb_build_object('state', private.tta_privacy_state(child.tenant_id, child.id),
      'enabled', coalesce(settings.enabled and settings.published_at <= now(),false));
  end if;
  if p_action in ('verify','record-consent','erase') and actor.role <> 'coach' then
    raise insufficient_privilege using message = 'Coach access required.';
  end if;
  if p_action in ('request','withdraw','request-erasure','export')
      and (actor.role <> 'family_parent' or actor.household_id is null) then
    raise insufficient_privilege using message = 'A linked guardian account is required.';
  end if;
  if p_action = 'cancel-consent' and actor.role <> 'coach'
      and (actor.role <> 'family_parent' or actor.household_id is null) then
    raise insufficient_privilege using message = 'A coach or linked guardian account is required.';
  end if;

  case p_action
    when 'request' then return private.tta_privacy_request_consent(actor, settings, p_payload);
    when 'verify' then return private.tta_privacy_verify_consent(actor, settings, p_payload);
    when 'record-consent' then return private.tta_privacy_record_consent(actor, settings, p_payload);
    when 'cancel-consent' then
      update private.tta_guardian_consent_requests r set status = 'canceled'
      where r.tenant_id = actor.tenant_id and r.id::text = p_payload->>'id'
        and (actor.role = 'coach' or r.guardian_id = actor.id)
        and r.status in ('requested','verified')
      returning id into request_id;
      if request_id is null then raise sqlstate 'PT404' using message = 'Consent request not found.'; end if;
      perform private.tta_privacy_audit(actor, actor.id, 'privacy.consent_request_canceled', jsonb_build_object('requestId', request_id));
      return '{"ok":true}'::jsonb;
    when 'export' then
      child := private.tta_privacy_target(actor, p_payload->>'youthId');
      return private.tta_privacy_export(actor, child);
    when 'withdraw', 'request-erasure' then
      child := private.tta_privacy_target(actor, p_payload->>'youthId');
      return private.tta_withdraw_youth(actor, child, p_action = 'request-erasure');
    when 'erase' then
      if p_payload->>'confirmation' is distinct from 'DELETE' then
        raise invalid_parameter_value using message = 'Type DELETE to confirm permanent removal.';
      end if;
      select r.* into deletion_request from private.tta_youth_erasure_requests r
      where r.tenant_id = actor.tenant_id and r.id::text = p_payload->>'id'
        and r.completed_at is null and r.youth_id is not null;
      if deletion_request.id is null then raise sqlstate 'PT404' using message = 'Pending deletion request not found.'; end if;
      return private.tta_erase_youth(actor, deletion_request);
    else raise invalid_parameter_value using message = 'Choose a valid privacy action.';
  end case;
end;
$$;

create or replace function public.tta_privacy(p_action text, p_payload jsonb default '{}'::jsonb)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_privacy_impl(p_action, p_payload);
$$;

create or replace function public.tta_youth_provision(p_profile jsonb)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_youth_provision_impl(p_profile);
$$;

revoke execute on function
  private.tta_valid_youth_notice(jsonb), private.tta_youth_notice_digest(jsonb), private.tta_public_youth_notice(jsonb),
  private.tta_privacy_notice_impl(uuid), private.tta_youth_active_guardian(uuid,text,text),
  private.tta_youth_owner_visible(uuid,text), private.tta_privacy_target(public.tta_profiles,text),
  private.tta_privacy_state(uuid,text), private.tta_privacy_overview(public.tta_profiles,private.tta_youth_privacy_settings),
  private.tta_privacy_audit(public.tta_profiles,text,text,jsonb),
  private.tta_attach_youth_consent(public.tta_profiles,private.tta_guardian_consent_requests),
  private.tta_freeze_youth(public.tta_profiles,timestamptz),
  private.tta_withdraw_youth(public.tta_profiles,public.tta_profiles,boolean),
  private.tta_erase_youth(public.tta_profiles,private.tta_youth_erasure_requests),
  private.tta_privacy_request_consent(public.tta_profiles,private.tta_youth_privacy_settings,jsonb),
  private.tta_privacy_verify_consent(public.tta_profiles,private.tta_youth_privacy_settings,jsonb),
  private.tta_privacy_record_consent(public.tta_profiles,private.tta_youth_privacy_settings,jsonb),
  private.tta_privacy_export(public.tta_profiles,public.tta_profiles),
  private.tta_youth_provision_impl(jsonb), private.tta_privacy_impl(text,jsonb),
  public.tta_privacy_notice(uuid), public.tta_privacy(text,jsonb), public.tta_youth_provision(jsonb)
from public, anon, authenticated;
grant execute on function private.tta_privacy_notice_impl(uuid), public.tta_privacy_notice(uuid) to anon, authenticated;
grant execute on function private.tta_privacy_impl(text,jsonb), private.tta_youth_provision_impl(jsonb),
  public.tta_privacy(text,jsonb), public.tta_youth_provision(jsonb) to authenticated;

commit;


begin;

create or replace function private.tta_profile_sport_fields(p_sports jsonb, p_current_sport text default null)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  item jsonb;
  label text;
  key text;
  selections text[] := '{}';
  seen text[] := '{}';
  legacy_sport text;
  legacy_presets constant text[] := array['basketball_court','boxing_hiit','free_weight','youth_athletic'];
  additional_presets constant text[] := array['soccer','track','football','olympic_lifting','powerlifting','wrestling'];
begin
  if jsonb_typeof(p_sports) is distinct from 'array' then
    raise invalid_parameter_value using message = 'Enter a list of sports.';
  end if;
  if jsonb_array_length(p_sports) > 12 then
    raise invalid_parameter_value using message = 'Choose up to 12 sports.';
  end if;

  for item in select value from jsonb_array_elements(p_sports) loop
    if jsonb_typeof(item) is distinct from 'string' then
      raise invalid_parameter_value using message = 'Enter each sport as text.';
    end if;
    label := item #>> '{}';
    if label ~ U&'[\0001-\001F\007F-\009F]' then
      raise invalid_parameter_value using message = 'Sports cannot contain control characters.';
    end if;
    label := btrim(regexp_replace(label, U&'[ \00A0\1680\2000-\200A\2028\2029\202F\205F\3000\FEFF]+', ' ', 'g'));
    if char_length(label) not between 1 and 60 then
      raise invalid_parameter_value using message = 'Enter a sport name between 1 and 60 characters.';
    end if;

    key := lower(label);
    if key = any(seen) then continue; end if;
    seen := array_append(seen, key);
    if key = any(legacy_presets) and (key = p_current_sport or legacy_sport is null) then
      legacy_sport := key;
    end if;
    selections := array_append(selections,
      case when key = any(legacy_presets) or key = any(additional_presets) then key else label end);
  end loop;

  return jsonb_build_object('sports', selections, 'sport', legacy_sport);
end;
$$;

-- Preserve the existing validation for every non-sport profile field.
do $migration$
begin
  if to_regprocedure('private.tta_profile_payload_base(uuid,text,jsonb,jsonb)') is null then
    alter function private.tta_profile_payload(uuid, text, jsonb, jsonb) rename to tta_profile_payload_base;
  end if;
end;
$migration$;

create or replace function private.tta_profile_payload(p_tenant uuid, p_role text, p_base jsonb, p_input jsonb)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  profile jsonb;
  sport_fields jsonb;
  legacy_sport text := lower(nullif(btrim(p_input->>'sport'), ''));
begin
  if jsonb_typeof(p_input) is distinct from 'object' or octet_length(p_input::text) > 12000 then
    raise invalid_parameter_value using message = 'Enter valid profile details.';
  end if;
  profile := private.tta_profile_payload_base(p_tenant, p_role, p_base, p_input - 'sport' - 'sports');
  if p_input ? 'sports' then
    return profile || private.tta_profile_sport_fields(p_input->'sports', profile->>'sport');
  end if;

  -- Older forms resend the scalar with unrelated profile changes.
  if not (p_input ? 'sport') or legacy_sport is not distinct from nullif(profile->>'sport', '') then
    return profile;
  end if;
  if legacy_sport is null then
    return profile || private.tta_profile_sport_fields('[]'::jsonb);
  end if;
  sport_fields := private.tta_profile_sport_fields(jsonb_build_array(legacy_sport));
  if sport_fields->>'sport' is null then
    raise invalid_parameter_value using message = 'Choose a valid sport.';
  end if;
  return profile || sport_fields;
end;
$$;

create or replace function private.tta_update_my_sports_impl(p_sports jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
  sports_fields jsonb;
  updated_profile public.tta_profiles;
begin
  if actor.id is null or actor.role not in ('client','youth_athlete') then
    raise insufficient_privilege using message = 'Sign in to an active athlete account to update your sports.';
  end if;

  perform private.tta_lock_tenant(actor.tenant_id);
  actor := private.tta_actor();
  if actor.id is null or actor.role not in ('client','youth_athlete') then
    raise insufficient_privilege using message = 'Sign in to an active athlete account to update your sports.';
  end if;

  sports_fields := private.tta_profile_sport_fields(p_sports, actor.payload->>'sport');
  update public.tta_profiles p set payload = p.payload || sports_fields
  where p.tenant_id = actor.tenant_id and p.id = actor.id and p.auth_id = (select auth.uid())
    and p.status = 'active' and p.role in ('client','youth_athlete')
    and p.payload is distinct from (p.payload || sports_fields)
  returning * into updated_profile;
  if found then
    insert into public.tta_audit (tenant_id, actor_id, subject_id, action)
    values (actor.tenant_id, actor.id, actor.id, 'profile.sports_updated');
    return jsonb_build_object('profile', to_jsonb(updated_profile));
  end if;

  actor := private.tta_actor();
  if actor.id is null or actor.role not in ('client','youth_athlete') then
    raise insufficient_privilege using message = 'Sign in to an active athlete account to update your sports.';
  end if;
  return jsonb_build_object('profile', to_jsonb(actor));
end;
$$;

create or replace function public.tta_update_my_sports(p_sports jsonb)
returns jsonb language sql volatile security invoker set search_path = '' as $$
  select private.tta_update_my_sports_impl(p_sports);
$$;

revoke execute on function private.tta_profile_sport_fields(jsonb, text),
  private.tta_profile_payload_base(uuid, text, jsonb, jsonb), private.tta_profile_payload(uuid, text, jsonb, jsonb),
  private.tta_update_my_sports_impl(jsonb), public.tta_update_my_sports(jsonb)
from public, anon, authenticated;
grant execute on function private.tta_update_my_sports_impl(jsonb), public.tta_update_my_sports(jsonb) to authenticated;

commit;


begin;

create or replace function private.tta_workout_amrap_results(p_results jsonb, p_sections jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  result jsonb;
  definition jsonb;
  section_id text;
  planned_seconds integer;
  logged_seconds integer;
  round_count integer;
  extra_reps jsonb;
  seen text[] := '{}';
  normalized jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_results) is distinct from 'array' then
    raise invalid_parameter_value using message = 'Supply AMRAP results as a list.';
  end if;
  if jsonb_array_length(p_results) > 15 then
    raise invalid_parameter_value using message = 'Include one result per AMRAP section.';
  end if;

  for result in select value from jsonb_array_elements(p_results) loop
    section_id := result->>'sectionId';
    if jsonb_typeof(result) is distinct from 'object'
        or jsonb_typeof(result->'sectionId') is distinct from 'string'
        or coalesce(char_length(section_id), 0) not between 1 and 100
        or section_id = any(seen) then
      raise invalid_parameter_value using message = 'Include one result per AMRAP section.';
    end if;
    if jsonb_typeof(p_sections) is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose an AMRAP section in this workout.';
    end if;
    select candidate.section into definition
    from jsonb_array_elements(p_sections) as candidate(section)
    where candidate.section->>'id' = section_id and candidate.section->>'type' = 'AMRAP'
    limit 1;
    if not found then
      raise invalid_parameter_value using message = 'Choose an AMRAP section in this workout.';
    end if;

    extra_reps := coalesce(result->'extraReps', '0'::jsonb);
    if jsonb_typeof(result->'seconds') is distinct from 'number' or (result->>'seconds') !~ '^[0-9]{1,5}$'
        or jsonb_typeof(result->'rounds') is distinct from 'number' or (result->>'rounds') !~ '^[0-9]{1,4}$'
        or jsonb_typeof(extra_reps) is distinct from 'number' or (extra_reps #>> '{}') !~ '^[0-9]{1,4}$' then
      raise invalid_parameter_value using message = 'Enter a timed AMRAP result with whole rounds and extra reps.';
    end if;
    logged_seconds := (result->>'seconds')::integer;
    round_count := (result->>'rounds')::integer;
    if logged_seconds not between 5 and 10800 or round_count > 1000 or (extra_reps #>> '{}')::integer > 1000 then
      raise invalid_parameter_value using message = 'AMRAP duration, rounds or extra reps are out of range.';
    end if;

    if definition ? 'amrapSeconds' then
      if jsonb_typeof(definition->'amrapSeconds') is distinct from 'number'
          or (definition->>'amrapSeconds') !~ '^[0-9]{1,5}$' then
        raise invalid_parameter_value using message = 'This workout has an invalid AMRAP duration.';
      end if;
      planned_seconds := (definition->>'amrapSeconds')::integer;
    else
      if coalesce(definition->>'minutes', '0') !~ '^[0-9]{1,3}$' then
        raise invalid_parameter_value using message = 'This workout has an invalid AMRAP duration.';
      end if;
      planned_seconds := greatest(coalesce((definition->>'minutes')::integer, 0), 1) * 60;
    end if;
    if logged_seconds <> planned_seconds then
      raise invalid_parameter_value using message = 'The AMRAP duration changed. Reopen the workout and try again.';
    end if;

    normalized := normalized || jsonb_build_array(jsonb_build_object(
      'sectionId', section_id, 'title', coalesce(nullif(btrim(definition->>'title'), ''), 'AMRAP'),
      'seconds', planned_seconds, 'rounds', round_count, 'extraReps', extra_reps
    ));
    seen := array_append(seen, section_id);
  end loop;
  return normalized;
end;
$$;

revoke execute on function private.tta_workout_amrap_results(jsonb, jsonb) from public, anon, authenticated;

create or replace function private.tta_record_payload(
  p_actor public.tta_profiles, p_subject public.tta_profiles, p_kind text, p_id text,
  p_payload jsonb, p_previous jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  output jsonb := p_payload - 'id' - 'ownerId' - 'owner_id' - 'tenant_id';
  prior jsonb := coalesce(p_previous, '{}'::jsonb);
  should_hold boolean;
  prescribed_workout jsonb;
  amrap_results jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text) > 3700000 then
    raise invalid_parameter_value using message = 'Record payload must be a valid object within the upload limit.';
  end if;

  if p_kind = 'workoutLogs' then
    select w.payload into prescribed_workout
    from public.tta_records w
    where w.tenant_id = p_actor.tenant_id and w.kind = 'trainingWorkouts' and w.owner_id is null
      and w.id = p_payload->>'workoutId' and w.payload->>'splitId' = p_payload->>'splitId'
      and (p_actor.role = 'coach' or p_subject.payload->>'splitId' = w.payload->>'splitId');
    if prescribed_workout is null or p_id not like p_subject.id || '-%'
        or jsonb_typeof(p_payload->'entries') is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose an assigned workout and supply completed sets.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed workouts cannot be replaced.';
    end if;
    if p_payload ? 'amrapResults' then
      amrap_results := private.tta_workout_amrap_results(p_payload->'amrapResults', prescribed_workout->'sections');
      output := output || jsonb_build_object('amrapResults', amrap_results);
    end if;
    if jsonb_array_length(p_payload->'entries') > 3000
        or (jsonb_array_length(p_payload->'entries') = 0 and jsonb_array_length(amrap_results) = 0) then
      raise invalid_parameter_value using message = 'Log at least one set or AMRAP result, and no more than 3000 sets.';
    end if;
  elsif p_kind = 'checkins' then
    if p_actor.role = 'coach' then
      if p_previous is null or (output - 'coachReply' - 'reviewedAt') is distinct from (prior - 'coachReply' - 'reviewedAt') then
        raise insufficient_privilege using message = 'A coach can review an existing check-in.';
      end if;
      if char_length(coalesce(output->>'coachReply', '')) > 2500 then
        raise invalid_parameter_value using message = 'The coach reply is too long.';
      end if;
      output := prior || jsonb_build_object('coachReply', coalesce(output->>'coachReply', ''), 'reviewedAt', now());
    else
      if coalesce(output->>'week', '') !~ '^[1-8]$' or coalesce(output->>'energy', '') !~ '^(10|[1-9])$'
          or p_id <> 'checkin-' || p_subject.id || '-' || (output->>'week')
          or jsonb_typeof(output->'hitTop') is distinct from 'boolean'
          or coalesce(output->>'soreness','') not in ('Energized / Mild', 'Normal 48-Hr DOMS', 'Joint / Knee / Back Tightness')
          or jsonb_typeof(output->'recommendation') is distinct from 'object'
          or char_length(coalesce(output->>'notes', '')) > 2500 then
        raise invalid_parameter_value using message = 'Enter a valid recovery check-in.';
      end if;
      should_hold := output->>'soreness' = 'Joint / Knee / Back Tightness' or output->>'hitTop' = 'false';
      output := (output - 'coachReply' - 'reviewedAt') || jsonb_build_object(
        'submittedAt', now(), 'recommendation', (output->'recommendation') || jsonb_build_object('hold', should_hold)
      );
      if p_subject.role = 'youth_athlete' then output := output || jsonb_build_object('weight', null); end if;
    end if;
  elsif p_kind = 'consultations' and p_actor.role <> 'coach' then
    if p_subject.role = 'youth_athlete' then raise insufficient_privilege using message = 'Youth assessments are managed by coaches.'; end if;
    output := (output - 'action' - 'tier' - 'screen') || jsonb_build_object(
      'action', coalesce(prior->'action', '""'::jsonb),
      'tier', coalesce(prior->'tier', '""'::jsonb),
      'screen', coalesce(prior->'screen', '{}'::jsonb)
    );
  elsif p_kind = 'nutrition-targets' and p_subject.role = 'youth_athlete' then
    if output->>'phase' is distinct from 'performance' then
      raise invalid_parameter_value using message = 'Youth have a maintenance target.';
    end if;
  elsif p_kind = 'nutrition-habits' then
    if p_actor.role = 'youth_athlete' then
      output := prior || coalesce((
        select jsonb_object_agg(key, value) from jsonb_each(output)
        where key in ('water', 'meals', 'tournament')
      ), '{}'::jsonb);
    end if;
    if output ? 'photos' and jsonb_typeof(output->'photos') <> 'array' then
      raise invalid_parameter_value using message = 'Use valid meal photos.';
    end if;
    if output ? 'photos' and (jsonb_array_length(output->'photos') > 5 or exists (
      select 1 from jsonb_array_elements(output->'photos') photo
      where jsonb_typeof(photo) is distinct from 'object'
        or coalesce(photo->>'meal', '') !~ '^[0-4]$'
        or coalesce(photo->>'image', '') !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/]+={0,2}$'
        or char_length(photo->>'image') > 614425
    )) then
      raise invalid_parameter_value using message = 'Pick up to five JPG, PNG, or WebP meal photos.';
    end if;
  end if;
  return output;
end;
$$;

commit;


begin;

create or replace function private.tta_threat_vision_int(p_value jsonb, p_allow_null boolean default false)
returns integer language plpgsql immutable set search_path = '' as $$
declare
  raw text;
  parsed integer;
begin
  if p_value is null or jsonb_typeof(p_value) = 'null' then
    if p_allow_null then return null; end if;
    raise invalid_parameter_value using message = 'Game shooting counts must be nonnegative integers. Other game stats may also be null.';
  end if;
  if jsonb_typeof(p_value) is distinct from 'number' then
    raise invalid_parameter_value using message = 'Game shooting counts must be nonnegative integers. Other game stats may also be null.';
  end if;
  raw := p_value #>> '{}';
  if raw !~ '^[0-9]{1,7}$' then
    raise invalid_parameter_value using message = 'Game shooting counts must be nonnegative integers. Other game stats may also be null.';
  end if;
  parsed := raw::integer;
  if parsed < 0 or parsed > 1000000 then
    raise invalid_parameter_value using message = 'Game shooting counts must be nonnegative integers. Other game stats may also be null.';
  end if;
  return parsed;
end;
$$;

create or replace function private.tta_threat_vision_label(p_value jsonb, p_limit integer, p_allow_null boolean default false)
returns text language plpgsql immutable set search_path = '' as $$
declare
  raw text;
  cleaned text;
begin
  if p_value is null or jsonb_typeof(p_value) = 'null' then
    if p_allow_null then return null; end if;
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision label.';
  end if;
  if jsonb_typeof(p_value) is distinct from 'string' then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision label.';
  end if;
  raw := p_value #>> '{}';
  if raw ~ U&'[\0001-\001F\007F-\009F]' then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision label.';
  end if;
  cleaned := btrim(raw);
  if char_length(cleaned) not between 1 and p_limit then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision label.';
  end if;
  return cleaned;
end;
$$;

create or replace function private.tta_threat_vision_iso(p_value jsonb)
returns text language plpgsql immutable set search_path = '' as $$
declare
  raw text;
  parsed timestamptz;
begin
  if jsonb_typeof(p_value) is distinct from 'string' then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision timestamp.';
  end if;
  raw := p_value #>> '{}';
  if raw !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3}Z$' then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision timestamp.';
  end if;
  begin
    parsed := raw::timestamptz;
  exception when others then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision timestamp.';
  end;
  if pg_catalog.to_char(parsed at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"') <> raw then
    raise invalid_parameter_value using message = 'Enter a valid Threat Vision timestamp.';
  end if;
  return raw;
end;
$$;

create or replace function private.tta_threat_vision_payload(p_id text, p_payload jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  athlete_obj jsonb;
  athlete_name text;
  record_exported_at text;
  games_raw jsonb;
  game jsonb;
  game_id text;
  game_date text;
  game_opponent text;
  game_exported_at text;
  stats_obj jsonb;
  fga integer;
  fgm integer;
  two_pa integer;
  two_pm integer;
  three_pa integer;
  three_pm integer;
  unknown_fga integer;
  unknown_fgm integer;
  reb integer;
  ast integer;
  stl integer;
  blk integer;
  tov integer;
  seen text[] := '{}';
  normalized_games jsonb := '[]'::jsonb;
begin
  if p_id is null or p_id !~ '^ath_[0-9a-f]{32}$' then
    raise invalid_parameter_value using message = 'The export is missing a valid Threat Vision athlete identity.';
  end if;
  athlete_obj := p_payload->'athlete';
  if jsonb_typeof(athlete_obj) is distinct from 'object'
      or athlete_obj->>'id' is distinct from p_id then
    raise invalid_parameter_value using message = 'The export is missing a valid Threat Vision athlete identity.';
  end if;
  athlete_name := private.tta_threat_vision_label(athlete_obj->'name', 120, false);
  record_exported_at := private.tta_threat_vision_iso(p_payload->'exportedAt');

  games_raw := p_payload->'games';
  if jsonb_typeof(games_raw) is distinct from 'array'
      or jsonb_array_length(games_raw) not between 1 and 1000 then
    raise invalid_parameter_value using message = 'Choose a version 1 Threat Vision athlete export with 1 to 1,000 games.';
  end if;

  for game in select value from jsonb_array_elements(games_raw) loop
    if jsonb_typeof(game) is distinct from 'object' then
      raise invalid_parameter_value using message = 'Each game must have a unique Threat Vision game ID and a valid game date.';
    end if;
    game_id := game->>'id';
    game_date := game->>'date';
    if jsonb_typeof(game->'id') is distinct from 'string' or game_id !~ '^[0-9a-f]{24}$' or game_id = any(seen)
        or jsonb_typeof(game->'date') is distinct from 'string' or game_date !~ '^[0-9]{4}-[0-9]{2}-[0-9]{2}$' then
      raise invalid_parameter_value using message = 'Each game must have a unique Threat Vision game ID and a valid game date.';
    end if;
    perform private.tta_threat_vision_iso(to_jsonb(game_date || 'T00:00:00.000Z'));
    game_opponent := private.tta_threat_vision_label(game->'opponent', 200, true);
    game_exported_at := private.tta_threat_vision_iso(game->'exportedAt');

    stats_obj := game->'stats';
    if jsonb_typeof(stats_obj) is distinct from 'object' then
      raise invalid_parameter_value using message = 'Game shooting counts must be nonnegative integers. Other game stats may also be null.';
    end if;
    fga := private.tta_threat_vision_int(stats_obj->'fga', false);
    fgm := private.tta_threat_vision_int(stats_obj->'fgm', false);
    two_pa := private.tta_threat_vision_int(stats_obj->'two_pa', false);
    two_pm := private.tta_threat_vision_int(stats_obj->'two_pm', false);
    three_pa := private.tta_threat_vision_int(stats_obj->'three_pa', false);
    three_pm := private.tta_threat_vision_int(stats_obj->'three_pm', false);
    unknown_fga := private.tta_threat_vision_int(stats_obj->'unknown_fga', false);
    unknown_fgm := private.tta_threat_vision_int(stats_obj->'unknown_fgm', false);
    reb := private.tta_threat_vision_int(stats_obj->'reb', true);
    ast := private.tta_threat_vision_int(stats_obj->'ast', true);
    stl := private.tta_threat_vision_int(stats_obj->'stl', true);
    blk := private.tta_threat_vision_int(stats_obj->'blk', true);
    tov := private.tta_threat_vision_int(stats_obj->'tov', true);

    if two_pm > two_pa or three_pm > three_pa or unknown_fgm > unknown_fga
        or fga <> two_pa + three_pa + unknown_fga
        or fgm <> two_pm + three_pm + unknown_fgm then
      raise invalid_parameter_value using message = 'Game shooting totals must agree with the two-point, three-point, and unknown splits.';
    end if;

    seen := array_append(seen, game_id);
    normalized_games := normalized_games || jsonb_build_array(jsonb_build_object(
      'id', game_id,
      'date', game_date,
      'opponent', game_opponent,
      'exportedAt', game_exported_at,
      'stats', jsonb_build_object(
        'fga', fga, 'fgm', fgm,
        'two_pa', two_pa, 'two_pm', two_pm,
        'three_pa', three_pa, 'three_pm', three_pm,
        'unknown_fga', unknown_fga, 'unknown_fgm', unknown_fgm,
        'reb', reb, 'ast', ast, 'stl', stl, 'blk', blk, 'tov', tov
      )
    ));
  end loop;

  return jsonb_build_object(
    'athlete', jsonb_build_object('id', p_id, 'name', athlete_name),
    'exportedAt', record_exported_at,
    'games', normalized_games
  );
end;
$$;

create or replace function private.tta_may_change_record(
  p_actor public.tta_profiles, p_kind text, p_owner text, p_operation text
)
returns boolean language plpgsql stable set search_path = '' as $$
begin
  if p_owner is null then
    return p_actor.role = 'coach' and p_kind in ('trainingExercises', 'trainingWorkouts', 'trainingSplits', 'ops_resources');
  end if;
  if p_actor.role = 'coach' and p_kind = 'threat-vision-progress' then
    return p_operation in ('put', 'delete');
  end if;
  if p_operation <> 'put' then return false; end if;
  if p_actor.role = 'coach' then
    return p_kind in ('checkins', 'consultations', 'youth-scorecards', 'nutrition-targets',
      'nutrition-habits', 'workoutLogs', 'ops_resource_progress');
  end if;
  if not private.tta_scope_owner(p_actor, p_owner) then return false; end if;
  if p_actor.role = 'youth_athlete' then
    return p_owner = p_actor.id and p_kind in ('workoutLogs', 'nutrition-habits', 'ops_resource_progress');
  end if;
  return p_kind in ('workoutLogs', 'checkins', 'consultations', 'nutrition-targets', 'nutrition-habits', 'ops_resource_progress');
end;
$$;

create or replace function private.tta_record_payload(
  p_actor public.tta_profiles, p_subject public.tta_profiles, p_kind text, p_id text,
  p_payload jsonb, p_previous jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  output jsonb := p_payload - 'id' - 'ownerId' - 'owner_id' - 'tenant_id';
  prior jsonb := coalesce(p_previous, '{}'::jsonb);
  should_hold boolean;
  prescribed_workout jsonb;
  amrap_results jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text) > 3700000 then
    raise invalid_parameter_value using message = 'Record payload must be a valid object within the upload limit.';
  end if;

  if p_kind = 'threat-vision-progress' then
    if p_actor.role <> 'coach' or p_subject.id is null or p_subject.status <> 'active'
        or p_subject.role not in ('client', 'youth_athlete') then
      raise insufficient_privilege using message = 'Select an active athlete profile for Threat Vision progress.';
    end if;
    if exists (
      select 1 from public.tta_records other
      where other.tenant_id = p_actor.tenant_id and other.kind = 'threat-vision-progress'
        and other.owner_id = p_subject.id and other.id <> p_id
    ) then
      raise sqlstate 'PT409' using message = 'This profile is already linked to a different Threat Vision athlete.';
    end if;
    return private.tta_threat_vision_payload(p_id, output);
  elsif p_kind = 'workoutLogs' then
    select w.payload into prescribed_workout
    from public.tta_records w
    where w.tenant_id = p_actor.tenant_id and w.kind = 'trainingWorkouts' and w.owner_id is null
      and w.id = p_payload->>'workoutId' and w.payload->>'splitId' = p_payload->>'splitId'
      and (p_actor.role = 'coach' or p_subject.payload->>'splitId' = w.payload->>'splitId');
    if prescribed_workout is null or p_id not like p_subject.id || '-%'
        or jsonb_typeof(p_payload->'entries') is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose an assigned workout and supply completed sets.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed workouts cannot be replaced.';
    end if;
    if p_payload ? 'amrapResults' then
      amrap_results := private.tta_workout_amrap_results(p_payload->'amrapResults', prescribed_workout->'sections');
      output := output || jsonb_build_object('amrapResults', amrap_results);
    end if;
    if jsonb_array_length(p_payload->'entries') > 3000
        or (jsonb_array_length(p_payload->'entries') = 0 and jsonb_array_length(amrap_results) = 0) then
      raise invalid_parameter_value using message = 'Log at least one set or AMRAP result, and no more than 3000 sets.';
    end if;
  elsif p_kind = 'checkins' then
    if p_actor.role = 'coach' then
      if p_previous is null or (output - 'coachReply' - 'reviewedAt') is distinct from (prior - 'coachReply' - 'reviewedAt') then
        raise insufficient_privilege using message = 'A coach can review an existing check-in.';
      end if;
      if char_length(coalesce(output->>'coachReply', '')) > 2500 then
        raise invalid_parameter_value using message = 'The coach reply is too long.';
      end if;
      output := prior || jsonb_build_object('coachReply', coalesce(output->>'coachReply', ''), 'reviewedAt', now());
    else
      if coalesce(output->>'week', '') !~ '^[1-8]$' or coalesce(output->>'energy', '') !~ '^(10|[1-9])$'
          or p_id <> 'checkin-' || p_subject.id || '-' || (output->>'week')
          or jsonb_typeof(output->'hitTop') is distinct from 'boolean'
          or coalesce(output->>'soreness','') not in ('Energized / Mild', 'Normal 48-Hr DOMS', 'Joint / Knee / Back Tightness')
          or jsonb_typeof(output->'recommendation') is distinct from 'object'
          or char_length(coalesce(output->>'notes', '')) > 2500 then
        raise invalid_parameter_value using message = 'Enter a valid recovery check-in.';
      end if;
      should_hold := output->>'soreness' = 'Joint / Knee / Back Tightness' or output->>'hitTop' = 'false';
      output := (output - 'coachReply' - 'reviewedAt') || jsonb_build_object(
        'submittedAt', now(), 'recommendation', (output->'recommendation') || jsonb_build_object('hold', should_hold)
      );
      if p_subject.role = 'youth_athlete' then output := output || jsonb_build_object('weight', null); end if;
    end if;
  elsif p_kind = 'consultations' and p_actor.role <> 'coach' then
    if p_subject.role = 'youth_athlete' then raise insufficient_privilege using message = 'Youth assessments are managed by coaches.'; end if;
    output := (output - 'action' - 'tier' - 'screen') || jsonb_build_object(
      'action', coalesce(prior->'action', '""'::jsonb),
      'tier', coalesce(prior->'tier', '""'::jsonb),
      'screen', coalesce(prior->'screen', '{}'::jsonb)
    );
  elsif p_kind = 'nutrition-targets' and p_subject.role = 'youth_athlete' then
    if output->>'phase' is distinct from 'performance' then
      raise invalid_parameter_value using message = 'Youth have a maintenance target.';
    end if;
  elsif p_kind = 'nutrition-habits' then
    if p_actor.role = 'youth_athlete' then
      output := prior || coalesce((
        select jsonb_object_agg(key, value) from jsonb_each(output)
        where key in ('water', 'meals', 'tournament')
      ), '{}'::jsonb);
    end if;
    if output ? 'photos' and jsonb_typeof(output->'photos') <> 'array' then
      raise invalid_parameter_value using message = 'Use valid meal photos.';
    end if;
    if output ? 'photos' and (jsonb_array_length(output->'photos') > 5 or exists (
      select 1 from jsonb_array_elements(output->'photos') photo
      where jsonb_typeof(photo) is distinct from 'object'
        or coalesce(photo->>'meal', '') !~ '^[0-4]$'
        or coalesce(photo->>'image', '') !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/]+={0,2}$'
        or char_length(photo->>'image') > 614425
    )) then
      raise invalid_parameter_value using message = 'Pick up to five JPG, PNG, or WebP meal photos.';
    end if;
  end if;
  return output;
end;
$$;

create or replace function private.tta_commit_impl(p_changes jsonb, p_audits jsonb)
returns jsonb language plpgsql volatile security definer set search_path = '' as $$
declare
  actor public.tta_profiles := private.tta_actor();
  subject public.tta_profiles;
  item jsonb;
  current_row public.tta_records;
  prior jsonb;
  next_payload jsonb;
  v_kind text;
  v_record_id text;
  v_owner_id text;
  v_operation text;
  v_action text;
  v_subject_id text;
  details jsonb;
begin
  if actor.id is null then raise insufficient_privilege using message = 'Sign in to an active TTA account.'; end if;
  if jsonb_typeof(p_changes) is distinct from 'array' or jsonb_typeof(p_audits) is distinct from 'array'
      or jsonb_array_length(p_changes) > 350 or jsonb_array_length(p_audits) > 60
      or octet_length(p_changes::text) > 7500000 then
    raise invalid_parameter_value using message = 'This batch is invalid or too large.';
  end if;
  perform private.tta_lock_tenant(actor.tenant_id);
  actor := private.tta_actor();
  if actor.id is null then raise insufficient_privilege using message = 'Sign in to an active TTA account.'; end if;

  for item in select value from jsonb_array_elements(p_changes) loop
    v_kind := item->>'kind';
    v_record_id := item->>'id';
    v_owner_id := item->>'owner_id';
    v_operation := item->>'operation';
    if jsonb_typeof(item) is distinct from 'object'
        or coalesce(char_length(v_record_id), 0) not between 1 and 240
        or v_kind is null or v_operation is null or v_operation not in ('put', 'delete')
        or not (item ? 'previous')
        or coalesce(jsonb_typeof(item->'previous'), '') not in ('object','null') then
      raise invalid_parameter_value using message = 'Each record change needs an ID, operation, and previous payload.';
    end if;
    if not coalesce(private.tta_may_change_record(actor, v_kind, v_owner_id, v_operation), false) then
      raise insufficient_privilege using message = 'This account cannot change that record.';
    end if;
    if v_owner_id is not null then
      select p.* into subject from public.tta_profiles p
      where p.tenant_id = actor.tenant_id and p.id = v_owner_id;
      if subject.id is null or subject.status = 'inactive'
          or (subject.role = 'youth_athlete' and not private.tta_youth_allowed(actor.tenant_id, subject.id)) then
        raise insufficient_privilege using message = 'This account cannot change that record.';
      end if;
      if v_kind = 'threat-vision-progress' and (subject.status <> 'active' or subject.role not in ('client', 'youth_athlete')) then
        raise insufficient_privilege using message = 'Select an active athlete profile for Threat Vision progress.';
      end if;
    else subject := null;
    end if;
    select r.* into current_row from public.tta_records r
    where r.tenant_id = actor.tenant_id and r.kind = v_kind and r.id = v_record_id
    for update;
    if found and current_row.owner_id is distinct from v_owner_id then
      if v_kind = 'threat-vision-progress' then
        raise sqlstate 'PT409' using message = 'This Threat Vision athlete is already linked to another profile.';
      end if;
      raise insufficient_privilege using message = 'This account cannot change that record.';
    end if;
    prior := nullif(item->'previous', 'null'::jsonb);
    if prior is distinct from private.tta_visible_payload(actor, v_kind, current_row.payload) then
      raise sqlstate 'PT409' using message = 'This record changed. Refresh and try again.';
    end if;
    if v_operation = 'delete' then
      if v_kind = 'trainingExercises' and exists (
        select 1 from public.tta_records w
        where w.tenant_id = actor.tenant_id and w.kind = 'trainingWorkouts'
          and coalesce(w.payload->'sections' @> jsonb_build_array(
            jsonb_build_object('exercises', jsonb_build_array(jsonb_build_object('exerciseId', v_record_id)))
          ), false)
      ) then
        raise sqlstate 'PT409' using message = 'Remove the exercise from saved workouts first.';
      end if;
      if v_kind = 'trainingSplits' and (
        exists (select 1 from public.tta_profiles linked where linked.tenant_id = actor.tenant_id and linked.payload->>'splitId' = v_record_id)
        or exists (select 1 from public.tta_records w where w.tenant_id = actor.tenant_id and w.kind = 'trainingWorkouts' and w.payload->>'splitId' = v_record_id)
      ) then
        raise sqlstate 'PT409' using message = 'Remove assignments and workouts from the program first.';
      end if;
      delete from public.tta_records r where r.tenant_id = actor.tenant_id and r.kind = v_kind and r.id = v_record_id;
    else
      next_payload := private.tta_record_payload(actor, subject, v_kind, v_record_id, item->'payload', current_row.payload);
      insert into public.tta_records (tenant_id, kind, id, owner_id, payload)
      values (actor.tenant_id, v_kind, v_record_id, v_owner_id, next_payload)
      on conflict (tenant_id, kind, id) do update set payload = excluded.payload;
    end if;
  end loop;

  for item in select value from jsonb_array_elements(p_audits) loop
    v_action := item->>'action';
    v_subject_id := coalesce(item->>'subject_id', actor.id);
    details := coalesce(item->'detail', '{}'::jsonb);
    if coalesce(v_action,'') not in ('profile.accessed', 'profile.viewed', 'profile.previewed',
        'training.workout_logged', 'checkin.submitted', 'checkin.reviewed', 'scorecard.updated', 'consultation.updated',
        'threat_vision.imported', 'threat_vision.game_removed', 'threat_vision.history_removed')
        or (v_action = 'profile.previewed' and (actor.role <> 'coach' or actor.id = v_subject_id))
        or jsonb_typeof(details) is distinct from 'object' or char_length(details::text) > 1000
        or not private.tta_scope_owner(actor, v_subject_id)
        or not exists (select 1 from public.tta_profiles p where p.tenant_id = actor.tenant_id and p.id = v_subject_id) then
      raise insufficient_privilege using message = 'This audit action is unavailable.';
    end if;
    v_kind := case v_action
      when 'training.workout_logged' then 'workoutLogs' when 'checkin.submitted' then 'checkins'
      when 'checkin.reviewed' then 'checkins' when 'scorecard.updated' then 'youth-scorecards'
      when 'consultation.updated' then 'consultations'
      when 'threat_vision.imported' then 'threat-vision-progress'
      when 'threat_vision.game_removed' then 'threat-vision-progress'
      when 'threat_vision.history_removed' then 'threat-vision-progress'
      else null
    end;
    if v_kind is not null and not exists (
      select 1 from jsonb_array_elements(p_changes) changed
      where changed->>'kind' = v_kind and changed->>'owner_id' = v_subject_id
        and (
          (v_action = 'threat_vision.game_removed' and changed->>'operation' in ('put', 'delete'))
          or (v_action = 'threat_vision.history_removed' and changed->>'operation' = 'delete')
          or (v_action not in ('threat_vision.game_removed', 'threat_vision.history_removed') and changed->>'operation' = 'put')
        )
        and (v_action not in ('checkin.reviewed', 'scorecard.updated', 'threat_vision.imported',
          'threat_vision.game_removed', 'threat_vision.history_removed') or actor.role = 'coach')
        and (v_action <> 'checkin.submitted' or actor.role <> 'coach')
    ) then
      raise insufficient_privilege using message = 'Audit action does not match a record change.';
    end if;
    insert into public.tta_audit (tenant_id, actor_id, subject_id, action, detail)
    values (actor.tenant_id, actor.id, v_subject_id, v_action, details);
  end loop;
  return jsonb_build_object('ok', true);
end;
$$;

revoke execute on function
  private.tta_threat_vision_int(jsonb, boolean),
  private.tta_threat_vision_label(jsonb, integer, boolean),
  private.tta_threat_vision_iso(jsonb),
  private.tta_threat_vision_payload(text, jsonb)
from public, anon, authenticated;

commit;



begin;

create or replace function private.tta_shot_drill_list(p_drills jsonb, p_max integer default 30)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  drill jsonb;
  drill_id text;
  drill_name text;
  drill_spot text;
  shot_type text;
  target_makes integer;
  makes_count integer;
  attempts_count integer;
  best_streak integer;
  seen text[] := '{}';
  normalized jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_drills) is distinct from 'array'
      or jsonb_array_length(p_drills) not between 1 and p_max then
    raise invalid_parameter_value using message = 'Include between 1 and ' || p_max || ' shooting drills.';
  end if;

  for drill in select value from jsonb_array_elements(p_drills) loop
    if jsonb_typeof(drill) is distinct from 'object' then
      raise invalid_parameter_value using message = 'Each shooting drill must be a valid object.';
    end if;

    drill_id := btrim(coalesce(drill->>'drillId', ''));
    if jsonb_typeof(drill->'drillId') is distinct from 'string'
        or char_length(drill_id) not between 1 and 100
        or drill_id ~ U&'[\0001-\001F\007F-\009F]'
        or drill_id = any(seen) then
      raise invalid_parameter_value using message = 'Each shooting drill needs a unique identifier.';
    end if;

    drill_name := btrim(coalesce(drill->>'name', ''));
    if jsonb_typeof(drill->'name') is distinct from 'string'
        or char_length(drill_name) not between 1 and 120
        or drill_name ~ U&'[\0001-\001F\007F-\009F]' then
      raise invalid_parameter_value using message = 'Enter a name for each shooting drill.';
    end if;

    if drill->'spot' is null or jsonb_typeof(drill->'spot') = 'null' then
      drill_spot := '';
    elsif jsonb_typeof(drill->'spot') is distinct from 'string' then
      raise invalid_parameter_value using message = 'Enter a valid court spot label.';
    else
      drill_spot := btrim(drill->>'spot');
      if char_length(drill_spot) > 60 or drill_spot ~ U&'[\0001-\001F\007F-\009F]' then
        raise invalid_parameter_value using message = 'Enter a valid court spot label.';
      end if;
    end if;

    shot_type := coalesce(drill->>'shotType', '');
    if shot_type not in ('2PT', '3PT', 'FT') then
      raise invalid_parameter_value using message = 'Choose a valid shot type (2PT, 3PT, or FT).';
    end if;

    if jsonb_typeof(drill->'targetMakes') is distinct from 'number' or (drill->>'targetMakes') !~ '^[0-9]{1,4}$'
        or jsonb_typeof(drill->'makes') is distinct from 'number' or (drill->>'makes') !~ '^[0-9]{1,4}$'
        or jsonb_typeof(drill->'attempts') is distinct from 'number' or (drill->>'attempts') !~ '^[0-9]{1,4}$'
        or jsonb_typeof(coalesce(drill->'bestStreak', '0'::jsonb)) is distinct from 'number'
        or (coalesce(drill->'bestStreak', '0'::jsonb) #>> '{}') !~ '^[0-9]{1,4}$' then
      raise invalid_parameter_value using message = 'Shot counts must be whole numbers.';
    end if;

    target_makes := (drill->>'targetMakes')::integer;
    makes_count := (drill->>'makes')::integer;
    attempts_count := (drill->>'attempts')::integer;
    best_streak := (coalesce(drill->'bestStreak', '0'::jsonb) #>> '{}')::integer;

    if target_makes not between 1 and 500
        or makes_count not between 0 and 5000
        or attempts_count not between 0 and 5000
        or attempts_count < makes_count
        or best_streak < 0 or best_streak > makes_count then
      raise invalid_parameter_value using message = 'Total shots taken must be at least makes, and streak cannot exceed makes.';
    end if;

    seen := array_append(seen, drill_id);
    normalized := normalized || jsonb_build_array(jsonb_build_object(
      'drillId', drill_id,
      'name', drill_name,
      'spot', drill_spot,
      'shotType', shot_type,
      'targetMakes', target_makes,
      'makes', makes_count,
      'attempts', attempts_count,
      'bestStreak', best_streak
    ));
  end loop;

  return normalized;
end;
$$;

create or replace function private.tta_workout_shot_results(p_results jsonb, p_sections jsonb)
returns jsonb language plpgsql immutable set search_path = '' as $$
declare
  result jsonb;
  definition jsonb;
  section_id text;
  normalized_drills jsonb;
  sum_target integer;
  sum_makes integer;
  sum_attempts integer;
  max_streak integer;
  seen text[] := '{}';
  normalized jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_results) is distinct from 'array' then
    raise invalid_parameter_value using message = 'Supply shooting results as a list.';
  end if;
  if jsonb_array_length(p_results) > 15 then
    raise invalid_parameter_value using message = 'Include one result per Shooting section.';
  end if;

  for result in select value from jsonb_array_elements(p_results) loop
    section_id := result->>'sectionId';
    if jsonb_typeof(result) is distinct from 'object'
        or jsonb_typeof(result->'sectionId') is distinct from 'string'
        or coalesce(char_length(section_id), 0) not between 1 and 100
        or section_id = any(seen) then
      raise invalid_parameter_value using message = 'Include one result per Shooting section.';
    end if;
    if jsonb_typeof(p_sections) is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose a Shooting section in this workout.';
    end if;
    select candidate.section into definition
    from jsonb_array_elements(p_sections) as candidate(section)
    where candidate.section->>'id' = section_id and candidate.section->>'type' = 'Shooting'
    limit 1;
    if not found then
      raise invalid_parameter_value using message = 'Choose a Shooting section in this workout.';
    end if;

    normalized_drills := private.tta_shot_drill_list(result->'drills', 25);

    select
      coalesce(sum((d->>'targetMakes')::integer), 0),
      coalesce(sum((d->>'makes')::integer), 0),
      coalesce(sum((d->>'attempts')::integer), 0),
      coalesce(max((d->>'bestStreak')::integer), 0)
    into sum_target, sum_makes, sum_attempts, max_streak
    from jsonb_array_elements(normalized_drills) as d;

    if sum_attempts < 1 then
      raise invalid_parameter_value using message = 'Log at least one shot attempt in a shooting section.';
    end if;

    normalized := normalized || jsonb_build_array(jsonb_build_object(
      'sectionId', section_id,
      'title', coalesce(nullif(btrim(definition->>'title'), ''), 'Shooting'),
      'targetMakes', sum_target,
      'makes', sum_makes,
      'attempts', sum_attempts,
      'bestStreak', max_streak,
      'drills', normalized_drills
    ));
    seen := array_append(seen, section_id);
  end loop;

  return normalized;
end;
$$;

create or replace function private.tta_shot_log_payload(p_payload jsonb)
returns jsonb language plpgsql volatile set search_path = '' as $$
declare
  v_title text;
  v_notes text;
  v_duration integer := 0;
  v_completed_at text;
  v_drills jsonb;
  sum_target integer;
  sum_makes integer;
  sum_attempts integer;
  max_streak integer;
  two_m integer; two_a integer;
  three_m integer; three_a integer;
  ft_m integer; ft_a integer;
begin
  v_title := btrim(coalesce(p_payload->>'title', ''));
  if jsonb_typeof(p_payload->'title') is distinct from 'string'
      or char_length(v_title) not between 1 and 120
      or v_title ~ U&'[\0001-\001F\007F-\009F]' then
    raise invalid_parameter_value using message = 'Enter a title for this shot log.';
  end if;

  if p_payload->'notes' is null or jsonb_typeof(p_payload->'notes') = 'null' then
    v_notes := '';
  elsif jsonb_typeof(p_payload->'notes') is distinct from 'string'
      or char_length(p_payload->>'notes') > 2000 then
    raise invalid_parameter_value using message = 'Shot log notes must be 2,000 characters or fewer.';
  else
    v_notes := btrim(p_payload->>'notes');
  end if;

  if p_payload ? 'durationSeconds' and jsonb_typeof(p_payload->'durationSeconds') <> 'null' then
    if jsonb_typeof(p_payload->'durationSeconds') is distinct from 'number'
        or (p_payload->>'durationSeconds') !~ '^[0-9]{1,5}$' then
      raise invalid_parameter_value using message = 'Enter a valid session duration.';
    end if;
    v_duration := (p_payload->>'durationSeconds')::integer;
    if v_duration not between 0 and 86400 then
      raise invalid_parameter_value using message = 'Session duration is out of range.';
    end if;
  end if;

  v_completed_at := pg_catalog.to_char(now() at time zone 'UTC', 'YYYY-MM-DD"T"HH24:MI:SS.MS"Z"');
  v_drills := private.tta_shot_drill_list(p_payload->'drills', 30);

  select
    coalesce(sum((d->>'targetMakes')::integer), 0),
    coalesce(sum((d->>'makes')::integer), 0),
    coalesce(sum((d->>'attempts')::integer), 0),
    coalesce(max((d->>'bestStreak')::integer), 0),
    coalesce(sum(case when d->>'shotType' = '2PT' then (d->>'makes')::integer else 0 end), 0),
    coalesce(sum(case when d->>'shotType' = '2PT' then (d->>'attempts')::integer else 0 end), 0),
    coalesce(sum(case when d->>'shotType' = '3PT' then (d->>'makes')::integer else 0 end), 0),
    coalesce(sum(case when d->>'shotType' = '3PT' then (d->>'attempts')::integer else 0 end), 0),
    coalesce(sum(case when d->>'shotType' = 'FT' then (d->>'makes')::integer else 0 end), 0),
    coalesce(sum(case when d->>'shotType' = 'FT' then (d->>'attempts')::integer else 0 end), 0)
  into sum_target, sum_makes, sum_attempts, max_streak, two_m, two_a, three_m, three_a, ft_m, ft_a
  from jsonb_array_elements(v_drills) as d;

  if sum_attempts < 1 then
    raise invalid_parameter_value using message = 'Log at least one shot attempt before saving.';
  end if;

  return jsonb_build_object(
    'title', v_title,
    'completedAt', v_completed_at,
    'durationSeconds', v_duration,
    'notes', v_notes,
    'targetMakes', sum_target,
    'makes', sum_makes,
    'attempts', sum_attempts,
    'bestStreak', max_streak,
    'splits', jsonb_build_object(
      '2PT', jsonb_build_object('makes', two_m, 'attempts', two_a),
      '3PT', jsonb_build_object('makes', three_m, 'attempts', three_a),
      'FT', jsonb_build_object('makes', ft_m, 'attempts', ft_a)
    ),
    'drills', v_drills
  );
end;
$$;

create or replace function private.tta_can_read_record(p_actor public.tta_profiles, p_item public.tta_records)
returns boolean language plpgsql stable set search_path = '' as $$
begin
  if p_actor.id is null or p_item.tenant_id <> p_actor.tenant_id then return false; end if;
  if p_actor.role = 'coach' then return true; end if;
  if p_item.owner_id is null then
    return case p_item.kind
      when 'trainingExercises' then true
      when 'trainingSplits' then private.tta_can_read_split(p_actor, p_item.id)
      when 'trainingWorkouts' then private.tta_can_read_split(p_actor, p_item.payload->>'splitId')
      when 'ops_slots' then true
      when 'ops_groups' then p_item.payload->>'active' = 'true' and (
        p_item.payload->>'audience' = 'all' or
        (p_actor.role = 'client' and p_item.payload->>'audience' = 'adults') or
        (p_actor.role = 'family_parent' and p_item.payload->>'audience' = 'families') or
        (p_actor.role = 'youth_athlete' and p_item.payload->>'audience' = 'youth')
      )
      when 'ops_resources' then coalesce(p_item.payload->>'archived', 'false') <> 'true'
        and (p_item.payload->>'audience' = 'everyone'
          or (p_item.payload->>'audience' = 'family' and p_actor.household_id is not null))
      else false
    end;
  end if;
  if not private.tta_scope_owner(p_actor, p_item.owner_id) then return false; end if;
  if p_item.kind in ('ops_messages', 'ops_announcements', 'ops_notices', 'ops_enrollments') then
    return p_item.owner_id = p_actor.id;
  end if;
  if p_actor.role = 'youth_athlete' then
    return p_item.kind in ('workoutLogs', 'shotLogs', 'nutrition-habits', 'ops_bookings', 'ops_resource_progress');
  end if;
  return p_item.kind in ('workoutLogs', 'shotLogs', 'nutrition-targets', 'nutrition-habits', 'checkins', 'consultations',
    'youth-scorecards', 'ops_bookings', 'ops_plans', 'ops_makeups', 'ops_safety', 'ops_consent',
    'ops_resource_progress');
end;
$$;

create or replace function private.tta_may_change_record(
  p_actor public.tta_profiles, p_kind text, p_owner text, p_operation text
)
returns boolean language plpgsql stable set search_path = '' as $$
begin
  if p_owner is null then
    return p_actor.role = 'coach' and p_kind in ('trainingExercises', 'trainingWorkouts', 'trainingSplits', 'ops_resources');
  end if;
  if p_actor.role = 'coach' and p_kind in ('threat-vision-progress', 'shotLogs') then
    return p_operation in ('put', 'delete');
  end if;
  if p_operation <> 'put' then return false; end if;
  if p_actor.role = 'coach' then
    return p_kind in ('checkins', 'consultations', 'youth-scorecards', 'nutrition-targets',
      'nutrition-habits', 'workoutLogs', 'ops_resource_progress');
  end if;
  if not private.tta_scope_owner(p_actor, p_owner) then return false; end if;
  if p_actor.role = 'youth_athlete' then
    return p_owner = p_actor.id and p_kind in ('workoutLogs', 'shotLogs', 'nutrition-habits', 'ops_resource_progress');
  end if;
  return p_kind in ('workoutLogs', 'shotLogs', 'checkins', 'consultations', 'nutrition-targets', 'nutrition-habits', 'ops_resource_progress');
end;
$$;

create or replace function private.tta_record_payload(
  p_actor public.tta_profiles, p_subject public.tta_profiles, p_kind text, p_id text,
  p_payload jsonb, p_previous jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  output jsonb := p_payload - 'id' - 'ownerId' - 'owner_id' - 'tenant_id';
  prior jsonb := coalesce(p_previous, '{}'::jsonb);
  should_hold boolean;
  prescribed_workout jsonb;
  amrap_results jsonb := '[]'::jsonb;
  shot_results jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text) > 3700000 then
    raise invalid_parameter_value using message = 'Record payload must be a valid object within the upload limit.';
  end if;

  if p_kind = 'threat-vision-progress' then
    if p_actor.role <> 'coach' or p_subject.id is null or p_subject.status <> 'active'
        or p_subject.role not in ('client', 'youth_athlete') then
      raise insufficient_privilege using message = 'Select an active athlete profile for Threat Vision progress.';
    end if;
    if exists (
      select 1 from public.tta_records other
      where other.tenant_id = p_actor.tenant_id and other.kind = 'threat-vision-progress'
        and other.owner_id = p_subject.id and other.id <> p_id
    ) then
      raise sqlstate 'PT409' using message = 'This profile is already linked to a different Threat Vision athlete.';
    end if;
    return private.tta_threat_vision_payload(p_id, output);
  elsif p_kind = 'shotLogs' then
    if p_subject.id is null or p_id not like p_subject.id || '-%' then
      raise invalid_parameter_value using message = 'Choose a valid profile and session ID for this shot log.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed shot logs cannot be replaced.';
    end if;
    return private.tta_shot_log_payload(output);
  elsif p_kind = 'workoutLogs' then
    select w.payload into prescribed_workout
    from public.tta_records w
    where w.tenant_id = p_actor.tenant_id and w.kind = 'trainingWorkouts' and w.owner_id is null
      and w.id = p_payload->>'workoutId' and w.payload->>'splitId' = p_payload->>'splitId'
      and (p_actor.role = 'coach' or p_subject.payload->>'splitId' = w.payload->>'splitId');
    if prescribed_workout is null or p_id not like p_subject.id || '-%'
        or jsonb_typeof(p_payload->'entries') is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose an assigned workout and supply completed sets.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed workouts cannot be replaced.';
    end if;
    if p_payload ? 'amrapResults' then
      amrap_results := private.tta_workout_amrap_results(p_payload->'amrapResults', prescribed_workout->'sections');
      output := output || jsonb_build_object('amrapResults', amrap_results);
    end if;
    if p_payload ? 'shotResults' then
      shot_results := private.tta_workout_shot_results(p_payload->'shotResults', prescribed_workout->'sections');
      output := output || jsonb_build_object('shotResults', shot_results);
    end if;
    if jsonb_array_length(p_payload->'entries') > 3000
        or (jsonb_array_length(p_payload->'entries') = 0
          and jsonb_array_length(amrap_results) = 0
          and jsonb_array_length(shot_results) = 0) then
      raise invalid_parameter_value using message = 'Log at least one set, AMRAP result, or shooting drill, and no more than 3000 sets.';
    end if;
  elsif p_kind = 'checkins' then
    if p_actor.role = 'coach' then
      if p_previous is null or (output - 'coachReply' - 'reviewedAt') is distinct from (prior - 'coachReply' - 'reviewedAt') then
        raise insufficient_privilege using message = 'A coach can review an existing check-in.';
      end if;
      if char_length(coalesce(output->>'coachReply', '')) > 2500 then
        raise invalid_parameter_value using message = 'The coach reply is too long.';
      end if;
      output := prior || jsonb_build_object('coachReply', coalesce(output->>'coachReply', ''), 'reviewedAt', now());
    else
      if coalesce(output->>'week', '') !~ '^[1-8]$' or coalesce(output->>'energy', '') !~ '^(10|[1-9])$'
          or p_id <> 'checkin-' || p_subject.id || '-' || (output->>'week')
          or jsonb_typeof(output->'hitTop') is distinct from 'boolean'
          or coalesce(output->>'soreness','') not in ('Energized / Mild', 'Normal 48-Hr DOMS', 'Joint / Knee / Back Tightness')
          or jsonb_typeof(output->'recommendation') is distinct from 'object'
          or char_length(coalesce(output->>'notes', '')) > 2500 then
        raise invalid_parameter_value using message = 'Enter a valid recovery check-in.';
      end if;
      should_hold := output->>'soreness' = 'Joint / Knee / Back Tightness' or output->>'hitTop' = 'false';
      output := (output - 'coachReply' - 'reviewedAt') || jsonb_build_object(
        'submittedAt', now(), 'recommendation', (output->'recommendation') || jsonb_build_object('hold', should_hold)
      );
      if p_subject.role = 'youth_athlete' then output := output || jsonb_build_object('weight', null); end if;
    end if;
  elsif p_kind = 'consultations' and p_actor.role <> 'coach' then
    if p_subject.role = 'youth_athlete' then raise insufficient_privilege using message = 'Youth assessments are managed by coaches.'; end if;
    output := (output - 'action' - 'tier' - 'screen') || jsonb_build_object(
      'action', coalesce(prior->'action', '""'::jsonb),
      'tier', coalesce(prior->'tier', '""'::jsonb),
      'screen', coalesce(prior->'screen', '{}'::jsonb)
    );
  elsif p_kind = 'nutrition-targets' and p_subject.role = 'youth_athlete' then
    if output->>'phase' is distinct from 'performance' then
      raise invalid_parameter_value using message = 'Youth have a maintenance target.';
    end if;
  elsif p_kind = 'nutrition-habits' then
    if p_actor.role = 'youth_athlete' then
      output := prior || coalesce((
        select jsonb_object_agg(key, value) from jsonb_each(output)
        where key in ('water', 'meals', 'tournament')
      ), '{}'::jsonb);
    end if;
    if output ? 'photos' and jsonb_typeof(output->'photos') <> 'array' then
      raise invalid_parameter_value using message = 'Use valid meal photos.';
    end if;
    if output ? 'photos' and (jsonb_array_length(output->'photos') > 5 or exists (
      select 1 from jsonb_array_elements(output->'photos') photo
      where jsonb_typeof(photo) is distinct from 'object'
        or coalesce(photo->>'meal', '') !~ '^[0-4]$'
        or coalesce(photo->>'image', '') !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/]+={0,2}$'
        or char_length(photo->>'image') > 614425
    )) then
      raise invalid_parameter_value using message = 'Pick up to five JPG, PNG, or WebP meal photos.';
    end if;
  end if;
  return output;
end;
$$;

revoke execute on function
  private.tta_shot_drill_list(jsonb, integer),
  private.tta_workout_shot_results(jsonb, jsonb),
  private.tta_shot_log_payload(jsonb)
from public, anon, authenticated;

commit;


begin;

create or replace function private.tta_profile_payload(p_tenant uuid, p_role text, p_base jsonb, p_input jsonb)
returns jsonb language plpgsql stable set search_path = '' as $$
declare
  profile jsonb;
  sport_fields jsonb;
  legacy_sport text := lower(nullif(btrim(p_input->>'sport'), ''));
begin
  if jsonb_typeof(p_input) is distinct from 'object' or octet_length(p_input::text) > 12000 then
    raise invalid_parameter_value using message = 'Enter valid profile details.';
  end if;
  profile := private.tta_profile_payload_base(p_tenant, p_role, p_base, p_input - 'sport' - 'sports' - 'shotLogEnabled');
  if p_input ? 'shotLogEnabled' then
    if jsonb_typeof(p_input->'shotLogEnabled') is distinct from 'boolean' then
      raise invalid_parameter_value using message = 'Choose whether Shot Log is enabled for this profile.';
    end if;
    profile := profile || jsonb_build_object('shotLogEnabled', p_input->'shotLogEnabled');
  end if;
  if p_input ? 'sports' then
    return profile || private.tta_profile_sport_fields(p_input->'sports', profile->>'sport');
  end if;

  -- Older forms resend the scalar with unrelated profile changes.
  if not (p_input ? 'sport') or legacy_sport is not distinct from nullif(profile->>'sport', '') then
    return profile;
  end if;
  if legacy_sport is null then
    return profile || private.tta_profile_sport_fields('[]'::jsonb);
  end if;
  sport_fields := private.tta_profile_sport_fields(jsonb_build_array(legacy_sport));
  if sport_fields->>'sport' is null then
    raise invalid_parameter_value using message = 'Choose a valid sport.';
  end if;
  return profile || sport_fields;
end;
$$;

create or replace function private.tta_record_payload(
  p_actor public.tta_profiles, p_subject public.tta_profiles, p_kind text, p_id text,
  p_payload jsonb, p_previous jsonb
)
returns jsonb language plpgsql set search_path = '' as $$
declare
  output jsonb := p_payload - 'id' - 'ownerId' - 'owner_id' - 'tenant_id';
  prior jsonb := coalesce(p_previous, '{}'::jsonb);
  should_hold boolean;
  prescribed_workout jsonb;
  amrap_results jsonb := '[]'::jsonb;
  shot_results jsonb := '[]'::jsonb;
begin
  if jsonb_typeof(p_payload) is distinct from 'object' or octet_length(p_payload::text) > 3700000 then
    raise invalid_parameter_value using message = 'Record payload must be a valid object within the upload limit.';
  end if;

  if p_kind = 'threat-vision-progress' then
    if p_actor.role <> 'coach' or p_subject.id is null or p_subject.status <> 'active'
        or p_subject.role not in ('client', 'youth_athlete') then
      raise insufficient_privilege using message = 'Select an active athlete profile for Threat Vision progress.';
    end if;
    if exists (
      select 1 from public.tta_records other
      where other.tenant_id = p_actor.tenant_id and other.kind = 'threat-vision-progress'
        and other.owner_id = p_subject.id and other.id <> p_id
    ) then
      raise sqlstate 'PT409' using message = 'This profile is already linked to a different Threat Vision athlete.';
    end if;
    return private.tta_threat_vision_payload(p_id, output);
  elsif p_kind = 'shotLogs' then
    if p_subject.id is null or p_id not like p_subject.id || '-%' then
      raise invalid_parameter_value using message = 'Choose a valid profile and session ID for this shot log.';
    end if;
    if p_actor.role <> 'coach' and coalesce((p_subject.payload->>'shotLogEnabled')::boolean, false) is not true then
      raise insufficient_privilege using message = 'Shot Log is not assigned to this profile.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed shot logs cannot be replaced.';
    end if;
    return private.tta_shot_log_payload(output);
  elsif p_kind = 'workoutLogs' then
    select w.payload into prescribed_workout
    from public.tta_records w
    where w.tenant_id = p_actor.tenant_id and w.kind = 'trainingWorkouts' and w.owner_id is null
      and w.id = p_payload->>'workoutId' and w.payload->>'splitId' = p_payload->>'splitId'
      and (p_actor.role = 'coach' or p_subject.payload->>'splitId' = w.payload->>'splitId');
    if prescribed_workout is null or p_id not like p_subject.id || '-%'
        or jsonb_typeof(p_payload->'entries') is distinct from 'array' then
      raise invalid_parameter_value using message = 'Choose an assigned workout and supply completed sets.';
    end if;
    if p_previous is not null and p_actor.role <> 'coach' then
      raise insufficient_privilege using message = 'Completed workouts cannot be replaced.';
    end if;
    if p_payload ? 'amrapResults' then
      amrap_results := private.tta_workout_amrap_results(p_payload->'amrapResults', prescribed_workout->'sections');
      output := output || jsonb_build_object('amrapResults', amrap_results);
    end if;
    if p_payload ? 'shotResults' then
      shot_results := private.tta_workout_shot_results(p_payload->'shotResults', prescribed_workout->'sections');
      output := output || jsonb_build_object('shotResults', shot_results);
    end if;
    if jsonb_array_length(p_payload->'entries') > 3000
        or (jsonb_array_length(p_payload->'entries') = 0
          and jsonb_array_length(amrap_results) = 0
          and jsonb_array_length(shot_results) = 0) then
      raise invalid_parameter_value using message = 'Log at least one set, AMRAP result, or shooting drill, and no more than 3000 sets.';
    end if;
  elsif p_kind = 'checkins' then
    if p_actor.role = 'coach' then
      if p_previous is null or (output - 'coachReply' - 'reviewedAt') is distinct from (prior - 'coachReply' - 'reviewedAt') then
        raise insufficient_privilege using message = 'A coach can review an existing check-in.';
      end if;
      if char_length(coalesce(output->>'coachReply', '')) > 2500 then
        raise invalid_parameter_value using message = 'The coach reply is too long.';
      end if;
      output := prior || jsonb_build_object('coachReply', coalesce(output->>'coachReply', ''), 'reviewedAt', now());
    else
      if coalesce(output->>'week', '') !~ '^[1-8]$' or coalesce(output->>'energy', '') !~ '^(10|[1-9])$'
          or p_id <> 'checkin-' || p_subject.id || '-' || (output->>'week')
          or jsonb_typeof(output->'hitTop') is distinct from 'boolean'
          or coalesce(output->>'soreness','') not in ('Energized / Mild', 'Normal 48-Hr DOMS', 'Joint / Knee / Back Tightness')
          or jsonb_typeof(output->'recommendation') is distinct from 'object'
          or char_length(coalesce(output->>'notes', '')) > 2500 then
        raise invalid_parameter_value using message = 'Enter a valid recovery check-in.';
      end if;
      should_hold := output->>'soreness' = 'Joint / Knee / Back Tightness' or output->>'hitTop' = 'false';
      output := (output - 'coachReply' - 'reviewedAt') || jsonb_build_object(
        'submittedAt', now(), 'recommendation', (output->'recommendation') || jsonb_build_object('hold', should_hold)
      );
      if p_subject.role = 'youth_athlete' then output := output || jsonb_build_object('weight', null); end if;
    end if;
  elsif p_kind = 'consultations' and p_actor.role <> 'coach' then
    if p_subject.role = 'youth_athlete' then raise insufficient_privilege using message = 'Youth assessments are managed by coaches.'; end if;
    output := (output - 'action' - 'tier' - 'screen') || jsonb_build_object(
      'action', coalesce(prior->'action', '""'::jsonb),
      'tier', coalesce(prior->'tier', '""'::jsonb),
      'screen', coalesce(prior->'screen', '{}'::jsonb)
    );
  elsif p_kind = 'nutrition-targets' and p_subject.role = 'youth_athlete' then
    if output->>'phase' is distinct from 'performance' then
      raise invalid_parameter_value using message = 'Youth have a maintenance target.';
    end if;
  elsif p_kind = 'nutrition-habits' then
    if p_actor.role = 'youth_athlete' then
      output := prior || coalesce((
        select jsonb_object_agg(key, value) from jsonb_each(output)
        where key in ('water', 'meals', 'tournament')
      ), '{}'::jsonb);
    end if;
    if output ? 'photos' and jsonb_typeof(output->'photos') <> 'array' then
      raise invalid_parameter_value using message = 'Use valid meal photos.';
    end if;
    if output ? 'photos' and (jsonb_array_length(output->'photos') > 5 or exists (
      select 1 from jsonb_array_elements(output->'photos') photo
      where jsonb_typeof(photo) is distinct from 'object'
        or coalesce(photo->>'meal', '') !~ '^[0-4]$'
        or coalesce(photo->>'image', '') !~ '^data:image/(jpeg|png|webp);base64,[A-Za-z0-9+/]+={0,2}$'
        or char_length(photo->>'image') > 614425
    )) then
      raise invalid_parameter_value using message = 'Pick up to five JPG, PNG, or WebP meal photos.';
    end if;
  end if;
  return output;
end;
$$;

commit;


begin;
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

commit;
