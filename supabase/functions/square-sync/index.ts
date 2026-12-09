import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2";

const ALLOWED_ORIGINS = [
  "https://tta-fitness-hub.pages.dev",
  "http://127.0.0.1:4174",
  "http://localhost:4174",
];

function corsHeaders(req: Request): Record<string, string> {
  const origin = req.headers.get("origin") || "";
  const allowed =
    ALLOWED_ORIGINS.includes(origin) ||
    /^https:\/\/[a-z0-9-]+\.tta-fitness-hub\.pages\.dev$/i.test(origin)
      ? origin
      : ALLOWED_ORIGINS[0];
  return {
    "Access-Control-Allow-Origin": allowed,
    "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
    "Access-Control-Allow-Methods": "POST, OPTIONS",
    "Vary": "Origin",
    "Content-Type": "application/json",
  };
}

function toEasternDateAndTime(iso: string): { date: string; time: string } {
  const d = new Date(iso);
  if (Number.isNaN(d.getTime())) return { date: "", time: "" };
  const date = new Intl.DateTimeFormat("en-CA", {
    timeZone: "America/New_York",
    year: "numeric",
    month: "2-digit",
    day: "2-digit",
  }).format(d);
  const parts = new Intl.DateTimeFormat("en-US", {
    timeZone: "America/New_York",
    hour: "2-digit",
    minute: "2-digit",
    hour12: false,
  }).formatToParts(d);
  const hh = parts.find((p) => p.type === "hour")?.value || "00";
  const mm = parts.find((p) => p.type === "minute")?.value || "00";
  return { date, time: `${hh === "24" ? "00" : hh}:${mm}` };
}

async function squareFetch(baseUrl: string, token: string, path: string) {
  const res = await fetch(`${baseUrl}${path}`, {
    headers: {
      "Authorization": `Bearer ${token}`,
      "Square-Version": "2024-10-17",
      "Accept": "application/json",
    },
  });
  const data = await res.json().catch(() => ({}));
  if (!res.ok) {
    const detail = data?.errors?.[0]?.detail || `Square API HTTP ${res.status}`;
    throw new Error(detail);
  }
  return data;
}

Deno.serve(async (req: Request) => {
  const headers = corsHeaders(req);
  if (req.method === "OPTIONS") {
    return new Response(null, { status: 204, headers });
  }
  if (req.method !== "POST") {
    return new Response(JSON.stringify({ error: "Use POST to sync Square bookings." }), { status: 405, headers });
  }

  try {
    const supabaseUrl = Deno.env.get("SUPABASE_URL") || "";
    const anonKey = Deno.env.get("SUPABASE_ANON_KEY") || "";
    const serviceRoleKey = Deno.env.get("SUPABASE_SERVICE_ROLE_KEY") || "";
    const authHeader = req.headers.get("authorization") || "";

    if (!authHeader.toLowerCase().startsWith("bearer ")) {
      return new Response(JSON.stringify({ error: "Missing coach authorization header." }), { status: 401, headers });
    }

    const userClient = createClient(supabaseUrl, anonKey, {
      global: { headers: { Authorization: authHeader } },
    });
    const { data: userData, error: userErr } = await userClient.auth.getUser();
    if (userErr || !userData?.user) {
      return new Response(JSON.stringify({ error: "Invalid or expired session. Sign in again." }), { status: 401, headers });
    }

    const admin = createClient(supabaseUrl, serviceRoleKey);
    const { data: coach, error: coachErr } = await admin
      .from("tta_profiles")
      .select("id, tenant_id, role, status, payload")
      .eq("auth_id", userData.user.id)
      .eq("status", "active")
      .eq("role", "coach")
      .maybeSingle();

    if (coachErr || !coach) {
      return new Response(JSON.stringify({ error: "Coach access is required to sync Square bookings." }), { status: 403, headers });
    }

    const squareToken = (Deno.env.get("SQUARE_ACCESS_TOKEN") || "").trim();
    if (!squareToken) {
      return new Response(
        JSON.stringify({
          error: "SQUARE_ACCESS_TOKEN is not configured yet. Add your Square Production Access Token in Supabase Dashboard → Edge Functions → Secrets.",
        }),
        { status: 400, headers },
      );
    }

    const sqEnv = (Deno.env.get("SQUARE_ENVIRONMENT") || "production").toLowerCase();
    const sqBase = sqEnv === "sandbox" ? "https://connect.squareupsandbox.com" : "https://connect.squareup.com";

    const body = await req.json().catch(() => ({}));
    let locationId = String(body?.locationId || coach.payload?.squareConfig?.locationId || "").trim();

    // Auto-discover the primary active Square location if none was provided
    if (!locationId) {
      const locData = await squareFetch(sqBase, squareToken, "/v2/locations");
      const activeLoc = (locData.locations || []).find((l: { status?: string }) => l.status === "ACTIVE") || locData.locations?.[0];
      locationId = activeLoc?.id || "";
    }
    if (!locationId) {
      return new Response(JSON.stringify({ error: "Could not find an active Square Location ID. Enter it in Square Settings." }), { status: 400, headers });
    }

    const now = new Date();
    const startMin = new Date(now.getTime() - 24 * 60 * 60 * 1000).toISOString();
    const startMax = new Date(now.getTime() + 60 * 24 * 60 * 60 * 1000).toISOString();

    const bookings: Array<Record<string, unknown>> = [];
    let cursor = "";
    for (let page = 0; page < 5; page++) {
      const qs = new URLSearchParams({
        location_id: locationId,
        start_at_min: startMin,
        start_at_max: startMax,
        limit: "100",
      });
      if (cursor) qs.set("cursor", cursor);
      const pageData = await squareFetch(sqBase, squareToken, `/v2/bookings?${qs.toString()}`);
      if (Array.isArray(pageData.bookings)) bookings.push(...pageData.bookings);
      cursor = String(pageData.cursor || "");
      if (!cursor) break;
    }

    // Load tenant profiles so we can match bookings by email or full name
    const { data: profiles } = await admin
      .from("tta_profiles")
      .select("id, email, full_name, role, status")
      .eq("tenant_id", coach.tenant_id)
      .neq("role", "coach")
      .neq("status", "inactive");

    const byEmail = new Map<string, string>();
    const byName = new Map<string, string>();
    for (const p of profiles || []) {
      if (p.email) byEmail.set(String(p.email).trim().toLowerCase(), p.id);
      if (p.full_name) byName.set(String(p.full_name).trim().toLowerCase(), p.id);
    }

    const customerCache = new Map<string, { email: string; name: string }>();
    const catalogCache = new Map<string, string>();

    async function getCustomer(cid: string) {
      if (!cid) return { email: "", name: "" };
      if (customerCache.has(cid)) return customerCache.get(cid)!;
      try {
        const res = await squareFetch(sqBase, squareToken, `/v2/customers/${encodeURIComponent(cid)}`);
        const c = res.customer || {};
        const name = [c.given_name, c.family_name].filter(Boolean).join(" ").trim() || c.company_name || "";
        const info = { email: String(c.email_address || "").trim().toLowerCase(), name };
        customerCache.set(cid, info);
        return info;
      } catch {
        const fallback = { email: "", name: "" };
        customerCache.set(cid, fallback);
        return fallback;
      }
    }

    async function getServiceName(varId: string) {
      if (!varId) return "";
      if (catalogCache.has(varId)) return catalogCache.get(varId)!;
      try {
        const res = await squareFetch(sqBase, squareToken, `/v2/catalog/object/${encodeURIComponent(varId)}?include_related_objects=true`);
        const parent = (res.related_objects || []).find((o: { type?: string }) => o.type === "ITEM");
        const itemName = parent?.item_data?.name || res.object?.item_variation_data?.name || "";
        catalogCache.set(varId, itemName);
        return itemName;
      } catch {
        catalogCache.set(varId, "");
        return "";
      }
    }

    const upserts: Array<{ tenant_id: string; kind: string; id: string; owner_id: string; payload: Record<string, unknown> }> = [];
    let matchedClients = 0;
    let unmatchedWalkins = 0;

    for (const b of bookings) {
      const bookingId = String(b.id || "");
      const startAt = String(b.start_at || "");
      if (!bookingId || !startAt) continue;

      const { date, time } = toEasternDateAndTime(startAt);
      if (!date) continue;

      const sqStatus = String(b.status || "ACCEPTED").toUpperCase();
      let status = "scheduled";
      if (sqStatus === "NO_SHOW" || sqStatus.startsWith("CANCELLED")) status = "missed";
      else if (Date.parse(startAt) < now.getTime() && sqStatus === "ACCEPTED") status = "completed";

      const customer = await getCustomer(String(b.customer_id || ""));
      const segments = Array.isArray(b.appointment_segments) ? (b.appointment_segments as Array<Record<string, unknown>>) : [];
      const firstSeg = segments[0] || {};
      const serviceName = (await getServiceName(String(firstSeg.service_variation_id || ""))) || "Square Session";
      const durationMin = Number(firstSeg.duration_minutes) || 45;

      const matchedProfileId =
        (customer.email && byEmail.get(customer.email)) ||
        (customer.name && byName.get(customer.name.toLowerCase())) ||
        "";

      const ownerId = matchedProfileId || coach.id;
      if (matchedProfileId) matchedClients++;
      else unmatchedWalkins++;

      const title = matchedProfileId
        ? serviceName
        : customer.name
          ? `${serviceName} (${customer.name})`
          : serviceName;

      const noteParts = [
        String(b.customer_note || "").trim(),
        !matchedProfileId && customer.email ? `Square email: ${customer.email}` : "",
      ].filter(Boolean);

      upserts.push({
        tenant_id: coach.tenant_id,
        kind: "schedule_events",
        id: `sq-${bookingId}`,
        owner_id: ownerId,
        payload: {
          date,
          time,
          source: "square",
          status,
          title: title.slice(0, 160),
          minutes: durationMin,
          squareBookingId: bookingId,
          squareStatus: sqStatus,
          squareCustomerName: customer.name,
          notes: noteParts.join(" · ").slice(0, 1500),
          updatedAt: now.toISOString(),
        },
      });
    }

    if (upserts.length) {
      const { error: upErr } = await admin
        .from("tta_records")
        .upsert(upserts, { onConflict: "tenant_id,kind,id" });
      if (upErr) throw new Error("Failed saving synced bookings: " + upErr.message);
    }

    return new Response(
      JSON.stringify({
        ok: true,
        locationId,
        synced: upserts.length,
        matchedClients,
        unmatchedWalkins,
        range: { startMin, startMax },
      }),
      { status: 200, headers },
    );
  } catch (err) {
    const msg = err instanceof Error ? err.message : "Square sync failed.";
    return new Response(JSON.stringify({ error: msg }), { status: 500, headers });
  }
});
