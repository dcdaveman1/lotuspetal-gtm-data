// list-ingest: loads delivery CSVs dropped in the lead-lists Storage bucket (030).
//
//   inbox/<file>.csv               -> assigned by rotation (core.assign_and_load, 029)
//   inbox/<sdr email>/<file>.csv   -> assigned to that SDR
//
// For each file: claim it (move to processing/, which is also the lock), parse it, raw.ingest_file (027),
// then core.assign_and_load for main/accounts files (or for a signals file whose list already has an
// owner), move it to processed/ or rejected/, write reports/<stamp>__<file>.json and post a Teams notice
// (if TEAMS_WEBHOOK_URL is set). Called by the upload page right after an upload, and by pg_cron every
// few minutes as a backstop. Safe to run twice at once: a file only moves out of inbox/ once.
//
// Secrets: SUPABASE_URL, SUPABASE_SERVICE_ROLE_KEY and SUPABASE_DB_URL are provided by Supabase;
// TEAMS_WEBHOOK_URL (optional) is a Teams Workflows "post to a channel when a webhook request is received" URL.
import "jsr:@supabase/functions-js/edge-runtime.d.ts";
import { createClient } from "npm:@supabase/supabase-js@2.45.4";
import postgres from "npm:postgres@3.4.5";
import { parse } from "npm:csv-parse@5.5.6/sync";

const BUCKET = "lead-lists";
const CORS = {
  "Access-Control-Allow-Origin": "*",
  "Access-Control-Allow-Headers": "authorization, x-client-info, apikey, content-type",
  "Access-Control-Allow-Methods": "POST, OPTIONS",
};

type Inbox = { path: string; file: string; override: string | null; owner_id: string | null };
type Report = Record<string, unknown> & { file: string; outcome: "loaded" | "loaded_with_errors" | "rejected" };

const stamp = () => new Date().toISOString().replace(/[-:]/g, "").replace(/\..*/, "");   // 20261205T163000
const kindOf = (f: string) => {
  const base = f.replace(/\.csv$/i, "").replace(/_v\d+$/, "");
  return base.endsWith("_signals") ? "signals" : base.endsWith("_accounts") ? "accounts" : "main";
};

Deno.serve(async (req) => {
  if (req.method === "OPTIONS") return new Response("ok", { headers: CORS });

  const storage = createClient(Deno.env.get("SUPABASE_URL")!, Deno.env.get("SUPABASE_SERVICE_ROLE_KEY")!).storage.from(BUCKET);
  const sql = postgres(Deno.env.get("SUPABASE_DB_URL")!, { prepare: false, max: 1, idle_timeout: 5 });
  const reports: Report[] = [];

  try {
    // what's waiting: inbox/<file> and inbox/<sdr email>/<file>, main files first
    const waiting: Inbox[] = await sql`
      select o.name as path,
             split_part(o.name, '/', array_length(string_to_array(o.name, '/'), 1)) as file,
             case when array_length(string_to_array(o.name, '/'), 1) = 3 then split_part(o.name, '/', 2) end as override,
             o.owner_id::text as owner_id
        from storage.objects o
       where o.bucket_id = ${BUCKET} and o.name like 'inbox/%'
         and o.name !~ '/\\.emptyFolderPlaceholder$'
         and array_length(string_to_array(o.name, '/'), 1) in (2, 3)
       order by o.created_at`;
    waiting.sort((a, b) => ["main", "accounts", "signals"].indexOf(kindOf(a.file)) - ["main", "accounts", "signals"].indexOf(kindOf(b.file)));

    for (const w of waiting) {
      const st = stamp();
      const claimed = `processing/${st}__${w.file}`;
      const { error: moveErr } = await storage.move(w.path, claimed);
      if (moveErr) continue;   // another run took it

      const [u] = w.owner_id ? await sql`select email from auth.users where id = ${w.owner_id}::uuid` : [];
      const report: Report = { file: w.file, outcome: "rejected", received_at: new Date().toISOString(),
                               uploaded_by: u?.email ?? null, sdr_folder: w.override };
      try {
        if (!/\.csv$/i.test(w.file)) throw new Error("Only .csv files are loaded.");
        const { data: blob, error: dlErr } = await storage.download(claimed);
        if (dlErr || !blob) throw new Error(`Couldn't read the file: ${dlErr?.message ?? "empty"}`);
        let rows: Record<string, string>[];
        try {
          rows = parse(await blob.text(), { columns: true, bom: true, skip_empty_lines: true, relax_quotes: true });
        } catch (e) {
          throw new Error(`The CSV couldn't be read: ${e instanceof Error ? e.message : e}`);
        }
        if (rows.length === 0) throw new Error("The file has a header but no rows.");
        report.rows_in_file = rows.length;

        const [{ r: ingested }] = await sql`select raw.ingest_file(${w.file}, ${JSON.stringify(rows)}::text::jsonb) as r`;
        Object.assign(report, { list_id: ingested.list_id, kind: ingested.kind, version: ingested.version,
                                unknown_columns: ingested.unknown_columns, same_content_as: ingested.same_content_as });

        const [{ owned }] = await sql`select exists (select 1 from core.source_lists
                                         where list_id = ${ingested.list_id} and owner_rep_id is not null) as owned`;
        if (ingested.kind !== "signals" || owned) {
          const [{ r: loaded }] = await sql`select core.assign_and_load(${ingested.list_id}, ${w.override}) as r`;
          Object.assign(report, { owner_name: loaded.owner_name, owner_email: loaded.owner_email,
                                  assigned_by: loaded.reason, owner_backlog_before: loaded.owner_backlog_before,
                                  cap: loaded.cap, load: loaded.metrics });
        } else {
          report.note = "Signals saved; they'll be loaded when the list's main file arrives.";
        }

        const [d] = await sql`select status, row_count, error_count, warning_count from raw.deliveries where file_name = ${w.file}`;
        const problems = await sql`
          select severity, problem, count(*)::int as rows, min(row_number) as first_row,
                 (array_agg(distinct column_name))[1:3] as columns
            from raw.load_errors where file_name = ${w.file}
           group by severity, problem order by severity, count(*) desc limit 25`;
        Object.assign(report, { delivery_status: d?.status ?? null, errors: d?.error_count ?? 0,
                                warnings: d?.warning_count ?? 0, problems });
        report.outcome = d?.status === "rejected" ? "rejected" : (d?.error_count ?? 0) > 0 ? "loaded_with_errors" : "loaded";
      } catch (e) {
        report.error = e instanceof Error ? e.message : String(e);
      }

      const dest = `${report.outcome === "rejected" ? "rejected" : "processed"}/${st}__${w.file}`;
      await storage.move(claimed, dest);
      report.stored_as = dest;
      await storage.upload(`reports/${st}__${w.file}.json`, new Blob([JSON.stringify(report, null, 2)], { type: "application/json" }),
                           { contentType: "application/json", upsert: true });
      await notifyTeams(report);
      reports.push(report);
    }
    await sql.end();
    return Response.json({ ok: true, processed: reports.length, reports }, { headers: CORS });
  } catch (e) {
    await sql.end();
    return Response.json({ ok: false, error: e instanceof Error ? e.message : String(e), reports }, { status: 500, headers: CORS });
  }
});

async function notifyTeams(r: Report) {
  const url = Deno.env.get("TEAMS_WEBHOOK_URL");
  if (!url) return;
  const icon = r.outcome === "loaded" ? "✅" : r.outcome === "loaded_with_errors" ? "⚠️" : "❌";
  const load = (r.load ?? {}) as Record<string, number>;
  const facts = [
    ["List", String(r.list_id ?? r.file)],
    ...(r.owner_name ? [["Assigned to", `${r.owner_name}${r.assigned_by === "override" ? " (chosen by folder)" : r.assigned_by === "all_over_cap" ? " (everyone is over the backlog cap; smallest backlog)" : ""}`]] : []),
    ...(load["leads added this run"] !== undefined ? [["Leads added", String(load["leads added this run"])]] : []),
    ["Rows rejected", String(r.errors ?? 0)],
    ["Values dropped", String(r.warnings ?? 0)],
    ...(r.uploaded_by ? [["Uploaded by", String(r.uploaded_by)]] : []),
  ];
  const card = {
    type: "AdaptiveCard", $schema: "http://adaptivecards.io/schemas/adaptive-card.json", version: "1.4",
    body: [
      { type: "TextBlock", weight: "Bolder", size: "Medium", wrap: true,
        text: `${icon} ${r.outcome === "rejected" ? "List rejected" : "List loaded"}: ${r.file}` },
      ...(r.error ? [{ type: "TextBlock", wrap: true, color: "Attention", text: String(r.error) }] : []),
      { type: "FactSet", facts: facts.map(([title, value]) => ({ title, value })) },
    ],
  };
  try {
    await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" },
      body: JSON.stringify({ type: "message", attachments: [{ contentType: "application/vnd.microsoft.card.adaptive", content: card }] }) });
  } catch (_) { /* a failed notice never fails the load */ }
}
