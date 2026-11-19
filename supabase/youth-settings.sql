-- Optional. Run only after your practice has approved its privacy notice, direct
-- notice, signed consent form, guardian verification process, and data policy.
-- Find the workspace ID with: select id, name from public.tta_tenants;
-- Replace every angle-bracket value with the practice's reviewed information.
do $settings$
declare
  workspace_id uuid := '<workspace UUID>';
  reviewed_notice jsonb := jsonb_build_object(
    'version', '<notice version>',
    'operator', '<business legal name>',
    'contactEmail', '<practice email address>',
    'contactAddress', '<business mailing address>',
    'collection', '<information you collect>',
    'use', '<how the practice uses that information>',
    'disclosure', '<how and when the practice shares information>',
    'retention', '<retention and deletion practices>',
    'parentRights', '<instructions for reviewing, withdrawing consent, and deleting data>',
    'directNotice', '<approved direct notice to send to the guardian>',
    'verification', '<instructions for returning the signed guardian consent form>'
  );
begin
  if exists (select 1 from jsonb_each_text(reviewed_notice) as field where btrim(value) like '<%') then
    raise exception 'Replace each sample field with your approved notice before enabling enrollment.';
  end if;
  insert into private.tta_youth_privacy_settings (tenant_id, enabled, notice, published_at)
  values (workspace_id, true, reviewed_notice, now())
  on conflict (tenant_id) do update set enabled = true, notice = excluded.notice, published_at = excluded.published_at;
end;
$settings$;
