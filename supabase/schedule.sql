-- Enable Supabase Cron from Integrations, then run this in the SQL Editor.
-- This keeps the calendar and in-app reminders running with every browser closed.
select cron.schedule('tta-fitness-hub-maintenance', '*/5 * * * *', 'select private.tta_run_maintenance()');
select private.tta_run_maintenance();
