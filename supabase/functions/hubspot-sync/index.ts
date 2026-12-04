// hubspot-sync: pulls HubSpot records changed since the last run into raw.hubspot_records,
// then runs core.apply_hubspot_sync() to turn them into touches, deals and stage events.
//
//   contacts  only contacts with an LP List ID (delivered leads), plus their company link
//   calls     every logged call, plus the contacts it is on
//   meetings  every meeting, plus its contacts (kept in raw for the no-show work)
//   deals     deals in the Outbound Sales | Demo to Contract pipeline, plus contacts and companies
//
// Each object type keeps its own cursor in raw.sync_cursors. Every run is logged in raw.sync_runs.
//
// Write-backs (016): after the pull, the run reads analytics.hubspot_writeback_plan and sends the actions
// switched on in core.sync_settings (lead_status_writes, deal_creation). Every write is logged in
// core.hubspot_writes before it is sent and marked done or error after. A failed write never fails the pull.
// List segments (028): then, if list_segments is on, it creates, trims, renames and deletes one static
// HubSpot segment per list from analytics.hubspot_list_segment_plan (logged in core.hubspot_writes too).
// POST {"full": true} ignores the cursors and re-pulls everything since DEFAULT_START.
// Secrets: Hubspot_key (or HUBSPOT_TOKEN) = HubSpot Service Key; SUPABASE_DB_URL is provided by Supabase.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import postgres from "npm:postgres@3.4.5";

const BASE = "https://api.hubapi.com";
const OUTBOUND_PIPELINE = "2646531814";
const STAGE_IDS = ["4485665470", "4536114890", "4485665471", "4485665472", "4536114891",
                   "4485665474", "4485665475", "4485665477", "4485665478"];
const DEFAULT_START = "2026-01-01T00:00:00Z";
const CURSOR_LAG_MS = 5 * 60 * 1000;   // HubSpot's search index can lag a little; re-read the last 5 minutes
const SEARCH_CAP = 9900;               // HubSpot search returns at most 10,000 results per query

type Filter = { propertyName: string; operator: string; value?: string };
type Spec = { type: string; modProp: string; properties: string[]; filters: Filter[]; assoc: string[] };

const SPECS: Spec[] = [
  {
    type: "contacts",
    modProp: "lastmodifieddate",
    properties: ["lp_lead_id", "lp_list_id", "lp_company_id", "hs_lead_status", "hubspot_owner_id",
                 "firstname", "lastname", "email", "phone", "lastmodifieddate", "createdate"],
    filters: [{ propertyName: "lp_list_id", operator: "HAS_PROPERTY" }],
    assoc: ["companies"],
  },
  {
    type: "calls",
    modProp: "hs_lastmodifieddate",
    properties: ["hs_timestamp", "hs_call_disposition", "hs_call_duration", "hs_call_direction", "hs_call_status",
                 "hs_call_title", "hubspot_owner_id", "hs_createdate", "hs_lastmodifieddate"],
    filters: [],
    assoc: ["contacts"],
  },
  {
    type: "meetings",
    modProp: "hs_lastmodifieddate",
    properties: ["hs_timestamp", "hs_meeting_title", "hs_meeting_start_time", "hs_meeting_end_time",
                 "hs_meeting_outcome", "hs_activity_type", "hubspot_owner_id", "hs_createdate", "hs_lastmodifieddate"],
    filters: [],
    assoc: ["contacts"],
  },
  {
    type: "deals",
    modProp: "hs_lastmodifieddate",
    properties: ["dealname", "pipeline", "dealstage", "amount", "createdate", "closedate", "hubspot_owner_id",
                 "closed_lost_reason", "hs_lastmodifieddate",
                 ...STAGE_IDS.flatMap((id) => [`hs_v2_date_entered_${id}`, `hs_date_entered_${id}`])],
    filters: [{ propertyName: "pipeline", operator: "EQ", value: OUTBOUND_PIPELINE }],
    assoc: ["contacts", "companies"],
  },
];

const sleep = (ms: number) => new Promise((r) => setTimeout(r, ms));

function token(): string {
  const t = Deno.env.get("Hubspot_key") ?? Deno.env.get("HUBSPOT_TOKEN");
  if (!t) throw new Error("HubSpot key secret (Hubspot_key) is not set");
  return t.trim();
}

class HubSpotError extends Error {
  constructor(message: string, public status: number) { super(message); }
}

async function hsReq(method: string, path: string, body?: unknown): Promise<any> {
  for (let attempt = 1; attempt <= 6; attempt++) {
    const r = await fetch(BASE + path, {
      method,
      headers: { Authorization: `Bearer ${token()}`, "Content-Type": "application/json" },
      ...(body === undefined ? {} : { body: JSON.stringify(body) }),
    });
    if (r.ok) {
      const text = await r.text();
      return text ? JSON.parse(text) : null;
    }
    if (r.status === 429 || r.status >= 500) {
      const wait = Number(r.headers.get("Retry-After")) * 1000 || 1000 * attempt;
      await sleep(wait);
      continue;
    }
    const text = await r.text();
    throw new HubSpotError(`HubSpot ${method} ${path} -> ${r.status}: ${text.slice(0, 300)}`, r.status);
  }
  throw new Error(`HubSpot ${method} ${path}: gave up after repeated 429/5xx responses`);
}

const hs = (path: string, body: unknown) => hsReq("POST", path, body);

async function search(spec: Spec, since: string): Promise<{ id: string; properties: Record<string, unknown> }[]> {
  const out: { id: string; properties: Record<string, unknown> }[] = [];
  let after: string | undefined;
  do {
    const page = await hs(`/crm/v3/objects/${spec.type}/search`, {
      filterGroups: [{ filters: [{ propertyName: spec.modProp, operator: "GTE", value: String(Date.parse(since)) },
                                 ...spec.filters] }],
      sorts: [{ propertyName: spec.modProp, direction: "ASCENDING" }],
      properties: spec.properties,
      limit: 100,
      ...(after ? { after } : {}),
    });
    for (const r of page.results ?? []) out.push({ id: String(r.id), properties: r.properties ?? {} });
    after = page.paging?.next?.after;
    await sleep(250);   // search API allows ~5 requests per second
  } while (after && out.length < SEARCH_CAP);
  return out;
}

async function associations(from: string, to: string, ids: string[]): Promise<Map<string, string[]>> {
  const map = new Map<string, string[]>();
  for (let i = 0; i < ids.length; i += 500) {
    const chunk = ids.slice(i, i + 500);
    const res = await hs(`/crm/v4/associations/${from}/${to}/batch/read`, { inputs: chunk.map((id) => ({ id })) });
    for (const r of res.results ?? []) {
      map.set(String(r.from?.id), (r.to ?? []).map((t: any) => String(t.toObjectId)));
    }
    await sleep(150);
  }
  return map;
}

type PlanRow = { action: string; hubspot_id: string | null; lead_id: string; details: Record<string, any> };

// HubSpot-defined association types: deal -> contact = 3, deal -> company = 341
const DEAL_TO_CONTACT = 3, DEAL_TO_COMPANY = 341;

async function writeBack(sql: any, run_id: number): Promise<Record<string, unknown>> {
  const settings = await sql`select setting, enabled from core.sync_settings`;
  const on = (k: string) => settings.some((s: any) => s.setting === k && s.enabled);
  const plan: PlanRow[] = await sql`select action, hubspot_id, lead_id, details from analytics.hubspot_writeback_plan`;
  const out: Record<string, unknown> = {
    planned: { set_lead_status: plan.filter((p) => p.action === "set_lead_status").length,
               create_deal: plan.filter((p) => p.action === "create_deal").length },
    lead_status_writes: on("lead_status_writes"), deal_creation: on("deal_creation"),
  };

  // Lead Status: batch update, 100 contacts per call
  if (on("lead_status_writes")) {
    // one batch per target status, so a rejected value (e.g. an option missing in HubSpot) can't block the others
    const all = plan.filter((p) => p.action === "set_lead_status");
    const batches: PlanRow[][] = [];
    for (const to of [...new Set(all.map((p) => p.details.to))]) {
      const rows = all.filter((p) => p.details.to === to);
      for (let i = 0; i < rows.length; i += 100) batches.push(rows.slice(i, i + 100));
    }
    let done = 0, failed = 0;
    for (const chunk of batches) {
      const ids: number[] = [];
      for (const r of chunk) {
        const [{ write_id }] = await sql`
          insert into core.hubspot_writes (run_id, action, hubspot_object, hubspot_id, lead_id, details)
          values (${run_id}, 'set_lead_status', 'contacts', ${r.hubspot_id}, ${r.lead_id},
                  ${JSON.stringify(r.details)}::text::jsonb) returning write_id`;
        ids.push(write_id);
      }
      try {
        await hs("/crm/v3/objects/contacts/batch/update", {
          inputs: chunk.map((r) => ({ id: r.hubspot_id, properties: { hs_lead_status: r.details.to } })),
        });
        await sql`update core.hubspot_writes set status = 'done', finished_at = now() where write_id = any(${ids}::bigint[])`;
        done += chunk.length;
      } catch (e) {
        const msg = e instanceof Error ? e.message : String(e);
        await sql`update core.hubspot_writes set status = 'error', error = ${msg}, finished_at = now()
                   where write_id = any(${ids}::bigint[])`;
        failed += chunk.length;
      }
    }
    out.lead_status = { done, failed };
  }

  // Deals: one create call per booked meeting, with the contact and company linked
  if (on("deal_creation")) {
    let done = 0, failed = 0;
    for (const r of plan.filter((p) => p.action === "create_deal")) {
      const d = r.details;
      const [{ write_id }] = await sql`
        insert into core.hubspot_writes (run_id, action, hubspot_object, lead_id, details)
        values (${run_id}, 'create_deal', 'deals', ${r.lead_id}, ${JSON.stringify(d)}::text::jsonb) returning write_id`;
      try {
        const assoc = (id: string | null, typeId: number) => id ? [{
          to: { id }, types: [{ associationCategory: "HUBSPOT_DEFINED", associationTypeId: typeId }] }] : [];
        const created = await hs("/crm/v3/objects/deals", {
          properties: {
            dealname: d.dealname, pipeline: d.pipeline, dealstage: d.dealstage,
            ...(d.hubspot_owner_id ? { hubspot_owner_id: String(d.hubspot_owner_id) } : {}),
          },
          associations: [...assoc(d.contact_id, DEAL_TO_CONTACT), ...assoc(d.company_id, DEAL_TO_COMPANY)],
        });
        await sql`update core.hubspot_writes set status = 'done', hubspot_id = ${String(created.id)}, finished_at = now()
                   where write_id = ${write_id}`;
        done++;
      } catch (e) {
        const msg = e instanceof Error ? e.message : String(e);
        await sql`update core.hubspot_writes set status = 'error', error = ${msg}, finished_at = now()
                   where write_id = ${write_id}`;
        failed++;
      }
    }
    out.deals = { done, failed };
  }
  return out;
}

// ---------------------------------------------------------------------------------------------
// List segments (028): one static HubSpot segment per delivered list, kept equal to the list's
// workable contacts. The plan is analytics.hubspot_list_segment_plan; switch: list_segments.
type SegPlan = {
  list_id: string; action: "create" | "sync" | "delete"; hubspot_list_id: string | null;
  segment_name: string; current_name: string | null; owner_rep_id: string | null;
  workable: number; member_ids: string[];
};

async function segmentMembers(listId: string): Promise<Set<string>> {
  const have = new Set<string>();
  let after: string | undefined;
  do {
    const page = await hsReq("GET",
      `/crm/v3/lists/${listId}/memberships?limit=250${after ? `&after=${encodeURIComponent(after)}` : ""}`);
    for (const m of page?.results ?? []) have.add(String(typeof m === "object" ? m.recordId : m));
    after = page?.paging?.next?.after;
    await sleep(100);
  } while (after);
  return have;
}

async function setSegmentMembers(listId: string, want: string[]): Promise<{ added: number; removed: number }> {
  const have = await segmentMembers(listId);
  const wantSet = new Set(want);
  const add = want.filter((id) => !have.has(id));
  const remove = [...have].filter((id) => !wantSet.has(id));
  for (let i = 0; i < Math.max(add.length, remove.length); i += 1000) {
    await hsReq("PUT", `/crm/v3/lists/${listId}/memberships/add-and-remove`,
                { recordIdsToAdd: add.slice(i, i + 1000), recordIdsToRemove: remove.slice(i, i + 1000) });
    await sleep(100);
  }
  return { added: add.length, removed: remove.length };
}

async function listSegments(sql: any, run_id: number): Promise<Record<string, unknown>> {
  const plan: SegPlan[] = await sql`
    select list_id, action, hubspot_list_id, segment_name, current_name, owner_rep_id::text, workable, member_ids
      from analytics.hubspot_list_segment_plan`;
  const out = { created: 0, synced: 0, renamed: 0, deleted: 0, added: 0, removed: 0, failed: 0, errors: [] as string[] };

  // log first, mark done/error after, like the other writes
  const begin = async (action: string, hubspotId: string | null, details: unknown) => {
    const [{ write_id }] = await sql`
      insert into core.hubspot_writes (run_id, action, hubspot_object, hubspot_id, details)
      values (${run_id}, ${action}, 'lists', ${hubspotId}, ${JSON.stringify(details)}::text::jsonb) returning write_id`;
    return write_id as number;
  };
  const finish = (write_id: number, err?: string, hubspotId?: string) => err
    ? sql`update core.hubspot_writes set status = 'error', error = ${err}, finished_at = now() where write_id = ${write_id}`
    : sql`update core.hubspot_writes set status = 'done', finished_at = now(),
            hubspot_id = coalesce(${hubspotId ?? null}, hubspot_id) where write_id = ${write_id}`;

  for (const p of plan) {
    let write_id: number | null = null;
    try {
      if (p.action === "create") {
        write_id = await begin("segment_create", null, { list_id: p.list_id, name: p.segment_name, members: p.workable });
        let listId: string;
        try {
          const created = await hsReq("POST", "/crm/v3/lists", { name: p.segment_name, objectTypeId: "0-1", processingType: "MANUAL" });
          listId = String(created.list.listId);
        } catch (e) {
          // a segment with this name already exists (e.g. made by hand): adopt it if it's static
          if (!(e instanceof HubSpotError) || e.status >= 500) throw e;
          const found = await hsReq("GET", `/crm/v3/lists/object-type-id/0-1/name/${encodeURIComponent(p.segment_name)}`);
          if (!found?.list?.listId || found.list.processingType !== "MANUAL") throw e;
          listId = String(found.list.listId);
        }
        await sql`insert into core.list_segments (list_id, hubspot_list_id, segment_name, owner_rep_id)
                  values (${p.list_id}, ${listId}, ${p.segment_name}, ${p.owner_rep_id}::uuid)`;
        const moved = await setSegmentMembers(listId, p.member_ids);
        await sql`update core.list_segments set last_synced_at = now(), members = ${p.workable}
                   where hubspot_list_id = ${listId}`;
        await finish(write_id, undefined, listId);
        out.created++; out.added += moved.added;

      } else if (p.action === "sync") {
        const listId = p.hubspot_list_id!;
        if (p.current_name !== p.segment_name) {
          write_id = await begin("segment_rename", listId, { list_id: p.list_id, from: p.current_name, to: p.segment_name });
          await hsReq("PUT", `/crm/v3/lists/${listId}/update-list-name?listName=${encodeURIComponent(p.segment_name)}`);
          await sql`update core.list_segments set segment_name = ${p.segment_name}, owner_rep_id = ${p.owner_rep_id}::uuid
                     where hubspot_list_id = ${listId}`;
          await finish(write_id); write_id = null;
          out.renamed++;
        }
        const moved = await setSegmentMembers(listId, p.member_ids);
        if (moved.added || moved.removed) {   // only log runs that changed something
          write_id = await begin("segment_sync", listId, { list_id: p.list_id, ...moved, members: p.workable });
          await finish(write_id); write_id = null;
        }
        await sql`update core.list_segments set last_synced_at = now(), members = ${p.workable}
                   where hubspot_list_id = ${listId}`;
        out.synced++; out.added += moved.added; out.removed += moved.removed;

      } else if (p.action === "delete") {
        const listId = p.hubspot_list_id!;
        write_id = await begin("segment_delete", listId, { list_id: p.list_id, reason: "no workable leads left" });
        try { await hsReq("DELETE", `/crm/v3/lists/${listId}`); }
        catch (e) { if (!(e instanceof HubSpotError && e.status === 404)) throw e; }
        await sql`update core.list_segments set deleted_at = now(), deleted_reason = 'no workable leads left'
                   where hubspot_list_id = ${listId}`;
        await finish(write_id);
        out.deleted++;
      }
    } catch (e) {
      const msg = e instanceof Error ? e.message : String(e);
      // someone deleted the segment in HubSpot: forget it, so the next run makes a fresh one
      if (e instanceof HubSpotError && e.status === 404 && p.hubspot_list_id) {
        await sql`update core.list_segments set deleted_at = now(), deleted_reason = 'not found in HubSpot'
                   where hubspot_list_id = ${p.hubspot_list_id} and deleted_at is null`;
      }
      if (write_id !== null) await finish(write_id, msg);
      out.failed++; out.errors.push(`${p.list_id}: ${msg.slice(0, 200)}`);
    }
  }
  return out;
}

Deno.serve(async (req) => {
  let full = false;
  try { full = Boolean((await req.json())?.full); } catch (_) { /* no body */ }

  const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1, idle_timeout: 5 });
  const [{ run_id }] = await sql`insert into raw.sync_runs default values returning run_id`;
  const fetched: Record<string, number> = {};

  try {
    for (const spec of SPECS) {
      const [cur] = await sql`select last_modified from raw.sync_cursors where object_type = ${spec.type}`;
      const since = full || !cur ? DEFAULT_START : new Date(cur.last_modified).toISOString();

      const records = await search(spec, since);
      fetched[spec.type] = records.length;
      if (records.length === 0) continue;

      const ids = records.map((r) => r.id);
      const assocMaps: Record<string, Map<string, string[]>> = {};
      for (const to of spec.assoc) assocMaps[to] = await associations(spec.type, to, ids);

      const rows = records.map((r) => ({
        object_type: spec.type,
        hubspot_id: r.id,
        properties: r.properties,
        associations: Object.fromEntries(spec.assoc.map((to) => [to, assocMaps[to].get(r.id) ?? []])),
        hs_lastmodified: (r.properties[spec.modProp] as string) ?? null,
      }));

      for (let i = 0; i < rows.length; i += 200) {
        const batch = JSON.stringify(rows.slice(i, i + 200));
        await sql`
          insert into raw.hubspot_records (object_type, hubspot_id, properties, associations, hs_lastmodified)
          select x.object_type, x.hubspot_id, x.properties, x.associations, x.hs_lastmodified
            from jsonb_to_recordset(${batch}::text::jsonb)
                 as x(object_type text, hubspot_id text, properties jsonb, associations jsonb, hs_lastmodified timestamptz)
          on conflict (object_type, hubspot_id) do update set
            properties = excluded.properties,
            associations = excluded.associations,
            hs_lastmodified = excluded.hs_lastmodified,
            pulled_at = now()`;
      }

      const maxModified = Math.max(...rows.map((r) => Date.parse(r.hs_lastmodified ?? "") || 0));
      if (maxModified > 0) {
        const next = new Date(maxModified - CURSOR_LAG_MS).toISOString();
        await sql`
          insert into raw.sync_cursors (object_type, last_modified) values (${spec.type}, ${next})
          on conflict (object_type) do update set
            last_modified = greatest(raw.sync_cursors.last_modified, excluded.last_modified),
            updated_at = now()`;
      }
    }

    const [{ applied }] = await sql`select core.apply_hubspot_sync() as applied`;
    let written: Record<string, unknown>;
    try { written = await writeBack(sql, run_id); }
    catch (e) { written = { error: e instanceof Error ? e.message : String(e) }; }
    // list segments run after the Lead Status writes, so a lead reached this run leaves its segment now
    const [seg] = await sql`select enabled from core.sync_settings where setting = 'list_segments'`;
    if (seg?.enabled) {
      try { written.list_segments = await listSegments(sql, run_id); }
      catch (e) { written.list_segments = { error: e instanceof Error ? e.message : String(e) }; }
    }
    await sql`update raw.sync_runs set status = 'ok', finished_at = now(),
                fetched = ${JSON.stringify(fetched)}::text::jsonb, applied = ${JSON.stringify(applied)}::text::jsonb,
                written = ${JSON.stringify(written)}::text::jsonb
              where run_id = ${run_id}`;
    await sql.end();
    return Response.json({ ok: true, run_id, fetched, applied, written });
  } catch (e) {
    const msg = e instanceof Error ? e.message : String(e);
    await sql`update raw.sync_runs set status = 'error', finished_at = now(),
                fetched = ${JSON.stringify(fetched)}::text::jsonb, error = ${msg}
              where run_id = ${run_id}`;
    await sql.end();
    return Response.json({ ok: false, run_id, fetched, error: msg }, { status: 500 });
  }
});
