# TTA Fitness Hub — Supabase edition

`index.html` is the finished web app. It includes the interface, exercise catalogue, styles, and Supabase browser SDK. The browser connects directly to Supabase Auth and the Postgres Data API. A static host serves the files. The original Node server and SQLite database stay separate.

This edition starts with a fresh workspace and youth enrollment closed. Its starter catalogue includes five programs, 18 workouts, and 63 movements with descriptions and attributed videos. Existing SQLite accounts, bookings, and personal records remain in the original app.

## Connect a project

1. Create a Supabase project. Open **SQL Editor**, paste the contents of `supabase/setup.sql`, and run it. It installs tenant isolation, booking transactions, the coaching records API, and the starter catalogue. Leave the `private` schema outside your project's exposed API schemas.
2. In **Authentication → Users**, create Coach Z's user with the coach email and a strong password. Confirm the email on that account. Open `supabase/bootstrap-coach.sql`, change `coach@example.com` to the same email, then paste and run that SQL. The SQL creates the workspace and links the verified Auth account as coach.
3. In your Supabase project's **Connect** or **API Keys** settings, get the **Project URL** and **Publishable key**. In the app setup screen, enter those values to connect this browser. To connect the same hosted app for everyone, set the values in `config.js` before uploading the files. Use only a publishable key or the legacy `anon` key.
4. In Supabase **Authentication → URL Configuration**, set the production **Site URL** and allow the exact page URLs you use for Auth redirects, including your local page while testing. Keep **Confirm email** enabled and allow email signups for invited users. Supabase Auth accounts get app access only after redeeming a coach-issued, email-matched invitation. Set up your own SMTP provider before inviting real clients. [Supabase email settings](https://supabase.com/docs/guides/auth/auth-smtp)
5. Enable **Cron** in the Supabase dashboard and run `supabase/schedule.sql` in SQL Editor. Cron replenishes the booking calendar and sends in-app reminders when everyone's browser is closed. The calendar comes with eight weeks of slots at setup. [Supabase Cron](https://supabase.com/docs/guides/cron/quickstart)

## Open the app

For local sign-in and email redirects, run this from the folder containing this README.

```sh
python3 -m http.server 4174 --bind 127.0.0.1
```

Visit [http://127.0.0.1:4174](http://127.0.0.1:4174). Add that URL to the Supabase redirect allowlist for local testing. Python serves the static files only. Auth, queries, writes, and scheduling run in Supabase.

For deployment, upload the browser files from `dist` to an HTTPS static host. Set the hosted URL in Supabase Auth and ensure the project configuration in `config.js` is filled before sharing invitations. Keep the SQL and this README with your setup notes.

## Release Iron Honesty with the Hub

Run `npm run build` from `supabase-edition` and deploy the full `dist` directory to Cloudflare Pages. Include `dist/iron-honesty/`, which contains the browser app and pose model, and `dist/_headers`, which configures same-origin camera access and WebAssembly. The Hub serves both apps from the same origin and uses its existing sign-in. Iron Honesty does not require a database migration.

On the deployed Hub, open **Iron Honesty** from the dashboard as an adult signed into their own profile. Try the sample set to see all three assessment outcomes. Analyze a local clip, save its summary, and verify the summary appears again after a reload. Use a second profile to verify its history is independent. On a browser with camera permission, review a short live set to confirm the hosted camera and model both load. The standalone route is `/iron-honesty/`.

In an adult client's active workout, open **Track with Iron Honesty** from a supported set. After reviewing a recorded set or clip, choose **Apply counted reps to workout**. Confirm the selected row's Reps value updated and finish the workout normally.

## Invite adults and verify the workspace

Sign in as Coach Z, open **Clients & families**, and create an adult profile. Share its one-time invitation privately with the right recipient. They enter the invited email, set a password or sign in, and confirm their email to claim the profile. Password recovery uses Supabase email. Deactivating a profile blocks its TTA access, including for an existing Auth session.

Use fictional accounts to verify coach and client isolation, workout logging, messaging, booking, reminder delivery, and the email recovery redirect on your actual project before importing live data. Youth enrollment defaults to closed.

## Optional youth enrollment

Review the privacy notice, direct notice, signed guardian consent procedure, and data retention policy with your practice before opening youth enrollment. Fill in `supabase/youth-settings.sql` with the approved content and workspace UUID, then run it in SQL Editor as project owner. If your Supabase project has multiple coaching workspaces, set the matching `workspaceId` in `config.js` so the public privacy page knows which notice to show.

A guardian requests access before a youth profile is created. The coach delivers the approved notice, verifies the returned signed form through the practice’s verification channel, and records only its private reference in the app. After verifying consent, the coach uses the unused approval to invite the youth athlete. Guardians can export records, withdraw consent, or request deletion. A change to the approved notice requires renewed consent. [FTC guidance on verifiable parental consent](https://www.ftc.gov/business-guidance/resources/complying-coppa-frequently-asked-questions)

Erasure removes the youth’s app records and blocks app access. When processing a request, review the youth’s remaining Supabase Auth identity through the project’s administrative tools and apply your retention policy to backups and outside records.
