-- Approved Team Threat Athletics (ROA LLC) youth privacy notice and enrollment enablement.
-- Workspace: Team Threat Athletics (c01b0461-c28b-4f9b-870f-448011f85f26)
do $settings$
declare
  workspace_id uuid := 'c01b0461-c28b-4f9b-870f-448011f85f26';
  reviewed_notice jsonb := jsonb_build_object(
    'version', '2026-12-02',
    'operator', 'Team Threat Athletics (ROA LLC)',
    'contactEmail', 'info@thethreatbrand.com',
    'contactAddress', '20819 Coastal Highway Unit B, Rehoboth Beach, DE 19971',
    'collection', 'Only the details needed to run youth athletic coaching: the youth athlete''s name, invited sign-in email, household link to a verified parent/guardian, assigned training program, completed workout logs, basic nutrition habit check-ins (without youth notes or photos), coaching guide progress, and session attendance/bookings.',
    'use', 'Solely to deliver safe, age-appropriate training programs, track workout progress, and coordinate coaching sessions between Coach Z, the youth athlete, and their verified parent or guardian. Youth data is never used for advertising or profiling.',
    'disclosure', 'Youth records are visible only to the youth athlete, their linked parent/guardian, and Team Threat Athletics coaching staff. Data is hosted through our infrastructure providers (Supabase and Cloudflare) strictly to operate the Hub and is never sold or shared with third-party marketers. External media embeds are restricted on youth accounts.',
    'retention', 'Youth records are kept only while the athlete participates with Team Threat Athletics or as needed for safety, scheduling, or legal recordkeeping. When a guardian withdraws consent or requests erasure, the youth athlete''s Hub records are deleted and app access is blocked immediately, and remaining Auth credentials and backups are handled under our deletion policy.',
    'parentRights', 'Parents and guardians can review or export their child''s records, withdraw consent, or request permanent deletion at any time from the Hub''s family privacy controls or by emailing info@thethreatbrand.com.',
    'directNotice', 'Team Threat Athletics (ROA LLC) requests your verifiable parental consent before creating a TTA Fitness Hub account for your child. The Hub collects only training, habit check-in, and booking records needed for coaching, does not show ads or sell data, and lets you export data, withdraw consent, or request deletion at any time. Please review the full privacy notice at https://tta-fitness-hub.pages.dev/privacy before returning your signed consent form.',
    'verification', 'Complete and submit the signed Team Threat Athletics guardian consent form (sent to info@thethreatbrand.com via our consent sheet). Coach Z verifies the returned signed consent with the parent/guardian before recording the verification reference and issuing the youth athlete''s one-time Hub invitation.'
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
