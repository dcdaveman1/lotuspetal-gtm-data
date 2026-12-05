# LotusPetal lead database: dbt project

The lead master database (Supabase Postgres) and the dbt project that builds, tests and documents its analytics.

## Who owns what

| Layer | Schema | Owned by | Changed how |
|---|---|---|---|
| Delivered files, as received | `raw` | `migrations/` + `raw.ingest_file()` (automated) / `raw.ingest_staged_file()` (manual) | New numbered migration |
| Clean, related tables (source of truth) | `core` | `migrations/` + `core.load_list()` | New numbered migration |
| Views for reporting and the HubSpot write-back | `analytics` | **dbt** (`models/marts/`) | Edit a model, `dbt build` |
| Team-facing views for Metabase | `bi` | **dbt** (`models/bi/`) | Edit a model, `dbt build` |
| HubSpot pull, transform and write-back | `raw.hubspot_*`, `core.*` | `supabase/functions/hubspot-sync` + `core.apply_hubspot_sync()` | Migration / function deploy |
| Tests on all of the above | n/a | **dbt** (`models/*.yml`, `tests/`) | Edit YAML or add a `tests/*.sql` |

dbt builds only `SELECT`-based views. The loader (`core.load_list`) matches people and companies row by row, upserts, suppresses and assigns owners; that stateful work stays in the database function, and dbt reads its output as a *source*.

**Never edit an `analytics` or `bi` view in Supabase, DBeaver or a migration.** The next `dbt build` overwrites it. Change the model file instead.

**Anything that reads a dbt view must itself be a dbt model.** On Postgres, dbt replaces a view by renaming the old one and dropping it with CASCADE, so a view built outside dbt on top of a dbt view is silently dropped on the next run. Two readers are safe because they look views up by name when they run: the `hubspot-sync` Edge Function (reads `analytics.hubspot_writeback_plan`) and Metabase (reads `bi.*` as `bi_reader`; `models/bi` re-grants access on every run).

## One-time setup (Mac)

Needs Python 3.10 or newer (`python3 --version`).

```bash
cd lotuspetal_dbt
python3 -m venv .venv
source .venv/bin/activate
pip install -r requirements.txt

mkdir -p ~/.dbt
cp profiles.yml.example ~/.dbt/profiles.yml

# The Supabase database password (Project Settings -> Database). Add this line to ~/.zshrc so it persists.
export SUPABASE_DB_PASSWORD='your-database-password'

dbt debug          # should end with "All checks passed!"
```

## First run

```bash
dbt build                  # dev: builds into dev_analytics and runs every test
dbt build --target prod    # prod: takes over the 13 views in analytics and the 6 in bi
```

The prod build replaces the existing hand-made views with dbt-built ones. Before handing over, every model was built in a throwaway schema on the live database and compared with the live view: all 19 had identical definitions (as Postgres stores them) and identical rows, and all 98 tests passed (`scripts/validate_sql.py`).

Run the first prod build just after a sync run (minutes :01 to :08): for a moment during the build, views are being swapped, and a sync reading the write-back plan at that instant would skip its writes until the next run.

## Who runs dbt, as which role

Every run acts as **`dbt_runner`** (`role: dbt_runner` in the profile), the role that owns all dbt-built views
(migrations 022 and 023). Only a view's owner can replace it, so mixing roles breaks later runs.

- **GitHub Actions** signs in as `dbt_ci` (a member of `dbt_runner`, nothing else) and does the prod deploys.
- **Your laptop** signs in as `postgres` and switches to `dbt_runner`. Use it for `dev`; run `prod` only if Actions is down.
- `raw` and `core` tables have row-level security. `dbt_runner` reads them through SELECT-only policies named
  `dbt_runner_read`. **A new table with RLS needs the same policy**, or views built on it see zero rows;
  the test `assert_dbt_runner_can_read_rls_tables` fails until it has one:
  `create policy dbt_runner_read on core.<table> for select to dbt_runner using (true);`

## GitHub Actions (`.github/workflows/dbt.yml`)

| When | What runs | Where it builds |
|---|---|---|
| A pull request changes models, macros, tests or project config | `dbt build --target ci` | `ci_analytics`, `ci_bi` (live views untouched) |
| A merge or push to `main` | `dbt build --target prod` | `analytics`, `bi` |
| Every morning, 6:17 am Eastern | `dbt test` and `dbt source freshness` on prod | read-only |
| "Run workflow" button | `dbt build --target prod` | `analytics`, `bi` |

A failed run emails you. Setup, once:

1. In DBeaver, give the CI login a password (keep it in a password manager; it never goes in a file):
   `alter role dbt_ci with login password '<long random password>';`
2. In GitHub, Settings -> Secrets and variables -> Actions:
   - **Secret** `DBT_CI_PASSWORD`: that password.
   - **Variable** `SUPABASE_POOLER_HOST`: the session pooler host from Supabase -> Connect (the same host as your profile).
3. Actions tab -> dbt -> **Run workflow** once to check the connection.

Day to day: make a branch, change a model, open a pull request, read the check, merge. The merge deploys.

## Metabase dashboard (`metabase/`)

The GTM dashboard is defined in the repo and built by GitHub Actions (`.github/workflows/metabase.yml`):

- `metabase/dashboard.yml`: tabs, cards, chart types, sizes and filters.
- `metabase/cards/*.sql`: one query per card, reading only the `bi` schema.
- `scripts/metabase_deploy.py`: creates or updates the **GTM Dashboard** collection, its cards and the
  **LotusPetal GTM** dashboard through Metabase's API. `--validate` checks the definition offline.

| When | What runs |
|---|---|
| A pull request changes `metabase/` | Offline validation only |
| A merge to `main` | Validation, then deploy to Metabase |
| Actions -> metabase -> Run workflow | Deploy from `main` (use it to undo hand edits) |

**Change the dashboard here, not in Metabase.** Cards and the dashboard named in `dashboard.yml` are
overwritten on the next deploy. Other questions people save in the collection are left alone.

To add a card: write `metabase/cards/NN_name.sql`, add an entry under the right tab in `dashboard.yml`
(name, sql, display, size, and chart settings), open a pull request. A filter reaches a card when its SQL
contains `{{slug}}`; wrap the condition in `[[ ]]` so the card still works with the filter empty.

The **Date range** filter (`period`) is different: it's a Metabase field filter tied to a column
(`bi.daily_activity.activity_date` by default), which is what gives the picker its Last 7 days / This week /
specific day / range options. In a card write `and {{period}}` with no column and no `[[ ]]`, and don't alias
that table; Metabase fills in the condition, or `1 = 1` when the filter is empty. To read another date column
on one card, add `fields: {period: bi.deals.created_at}` to that card. It defaults to the last 30 days.

## List drop (`upload-page/`, `supabase/functions/list-ingest/`)

The list team uploads delivery CSVs on the upload page (`upload-page/index.html`, a static page on any
host). Files land in the private Storage bucket `lead-lists` (migration 030):

- `inbox/<file>.csv` is assigned by rotation; `inbox/<sdr email>/<file>.csv` goes to that SDR.
- `list-ingest` (Edge Function) claims each file, runs `raw.ingest_file` (027) and
  `core.assign_and_load` (029), moves it to `processed/` or `rejected/`, writes `reports/<file>.json`
  (shown on the page) and posts to Teams if the `TEAMS_WEBHOOK_URL` secret is set. The page calls it
  right after an upload; the pg_cron job `list-ingest` runs it every 5 minutes as a backstop (created
  from the `hubspot-sync` job's command so the key is never written down).
- Assignment: next SDR in rotation (`core.reps`: role `sdr`, no `ended_on`, `in_rotation`) with fewer
  undialed leads than `assignment_backlog_cap` (300, in `core.sync_settings`); if all are over, the one
  with the smallest backlog, flagged `all_over_cap`.
- Who may upload: emails in `core.list_uploaders`, signed in with a Supabase Auth account (email +
  password, created in Authentication → Users). To add someone:
  `insert into core.list_uploaders (email, name) values ('name@lotuspetal.ai', 'Name');`

## Everyday commands

| Command | What it does |
|---|---|
| `dbt build --target prod` | Rebuild every view and run every test. Run after loading a list or syncing HubSpot. |
| `dbt test --target prod` | Tests only. |
| `dbt source freshness --target prod` | Warns if no list has arrived in 14 days, errors after 30. |
| `dbt build -s list_performance+` | Rebuild one model **and everything downstream of it**. Always keep the `+`: without it, the model's dependents are dropped (the run then fails on purpose and names them; `dbt build` restores them). |
| `dbt docs generate && dbt docs serve` | Opens a site with every table, column, test and the lineage graph from `raw` to each view. |

## What the tests guard

Every `core` and `raw` key is checked for uniqueness, nulls, valid references and allowed values. On top of that, business rules the database can't enforce on its own:

| Test | Fails when | Level |
|---|---|---|
| `assert_every_list_has_an_owner` | A loaded list has no SDR | error |
| `assert_workable_leads_are_assigned` | An unsuppressed lead has no current owner, so nobody will dial it | error |
| `assert_no_ownership_conflicts` | A lead isn't with its list's owner, or a list has no owner | error |
| `unique_hubspot_import_queue_lp_lead_id` | The HubSpot queue has duplicate rows (e.g. a rep mapped to two HubSpot owner IDs) | error |
| `assert_touches_resolve_to_a_rep` | Synced activity names someone not in `core.reps` (their calls are missing from scorecards) | warn |
| `assert_hubspot_owner_mapped` | A lead is ready for HubSpot but its owner has no HubSpot owner ID | warn |
| `assert_people_are_reachable` | A person has no working email or phone | warn |
| `assert_deliveries_get_loaded` | A file was ingested over a day ago but never loaded | warn |
| `assert_writeback_never_touches_protected_statuses` | The write-back would change Bad Timing, Unqualified or Open, or In Progress to anything but Open Deal | error |
| `assert_writeback_only_moves_forward` | The write-back would move a Lead Status backward | error |
| `assert_writeback_rows_are_complete` | A planned write is missing its contact, or a deal its contact, company, name, pipeline or stage | error |
| `assert_one_new_deal_per_company` | One run would create two deals for the same company | error |
| `assert_unresponsive_leads_were_never_reached` | A lead someone picked up, or with a deal, is marked unresponsive | error |
| `assert_bi_lists_match_list_performance` | The dashboard's list numbers differ from the analytics view they come from | error |
| `assert_daily_activity_grain` | `bi.daily_activity` has two rows for one day x SDR x list (would double-count) | error |
| `assert_new_deals_have_an_owner` | A planned deal has no HubSpot owner | warn |
| `assert_hubspot_writes_succeed` | A write to HubSpot failed, or hung for over an hour, in the last 7 days | warn |
| `assert_all_models_exist` (runs after every run) | A model's view is missing after a run, e.g. dropped by a partial run | error |
| source freshness on `raw.sync_runs` | No HubSpot sync in 30 minutes (warn) or 2 hours (error) | warn / error |

## Changing things

**An analytics view:** edit `models/marts/<view>.sql`, run `dbt build -s <view>+` (dev), check `dev_analytics.<view>`, then `dbt build --target prod`, then commit.

**A new rule to test:** add a `tests/assert_<rule>.sql` that selects the rows that break the rule. Zero rows = pass. Add `{{ config(severity = 'warn') }}` at the top for a warning instead of a failure.

**A `raw` or `core` table:** write `migrations/006_<what>.sql`, apply it in Supabase, then update `models/sources.yml` if columns changed.

## Version control

```bash
git init && git add . && git commit -m "Lead database: migrations + dbt project"
```

Push to a **private** GitHub repo. `profiles.yml`, `.env`, `target/` and `.venv/` are git-ignored; never commit the database password.

## Notes

- `dbt build` may print a line about "dbt State" credentials. It's informational for dbt's paid platform; ignore it.
- Pinned to dbt Core 1.12 and the Postgres adapter 1.11 (`requirements.txt`).
