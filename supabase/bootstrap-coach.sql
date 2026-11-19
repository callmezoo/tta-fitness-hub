-- Create and confirm the coach in Supabase Authentication first.
-- Replace the email before running this in the Supabase SQL Editor.
do $bootstrap$
declare
  coach_email text := 'coach@example.com';
  coach_name text := 'Coach Z';
  workspace_name text := 'Rehoboth Barbell';
  login_id uuid;
  workspace_id uuid;
begin
  select id into login_id from auth.users
  where lower(email) = lower(coach_email) and email_confirmed_at is not null;
  if login_id is null then
    raise exception 'Create and confirm the coach email in Supabase Authentication first.';
  end if;
  if exists (select 1 from public.tta_profiles where auth_id = login_id) then
    raise exception 'This Supabase account is already linked to a TTA profile.';
  end if;
  insert into public.tta_tenants (name) values (workspace_name) returning id into workspace_id;
  insert into public.tta_profiles (tenant_id, auth_id, email, full_name, role, status, payload)
  values (workspace_id, login_id, lower(coach_email), coach_name, 'coach', 'active',
    jsonb_build_object('color', 'amber', 'week', 1));
end;
$bootstrap$;
