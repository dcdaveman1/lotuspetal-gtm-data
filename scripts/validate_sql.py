"""Build a one-shot SQL script that recreates every compiled dbt model in throwaway validation schemas
and diffs each one against the live view of the same name.

Usage (after `dbt compile` with a target whose schema is `dbt_validate`):
    python scripts/validate_sql.py > /tmp/validate.sql
The script it prints:
    1. drops and recreates the validation schemas (dbt_validate_analytics, dbt_validate_bi)
    2. creates every model as a view there, in dependency order
    3. returns one row per model: live rows, dbt rows, rows only in live, rows only in dbt
Nothing outside the validation schemas is changed. Drop them afterwards with --drop.
"""
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
manifest = json.loads((ROOT / "target" / "manifest.json").read_text())
models = {k: v for k, v in manifest["nodes"].items() if v["resource_type"] == "model"}

if "--drop" in sys.argv:
    schemas = sorted({m["schema"] for m in models.values()})
    print("\n".join(f"drop schema if exists {s} cascade;" for s in schemas))
    sys.exit(0)

# topological order over model -> model dependencies
order, seen = [], set()
def visit(uid):
    if uid in seen:
        return
    seen.add(uid)
    for dep in models[uid]["depends_on"]["nodes"]:
        if dep in models:
            visit(dep)
    order.append(uid)
for uid in sorted(models):
    visit(uid)

schemas = sorted({m["schema"] for m in models.values()})
out = [f"drop schema if exists {s} cascade;\ncreate schema {s};" for s in schemas]
for uid in order:
    m = models[uid]
    sql = (ROOT / "target" / "compiled" / m["package_name"] / m["original_file_path"]).read_text().strip().rstrip(";")
    out.append(f'create view "{m["schema"]}"."{m["alias"]}" as\n{sql};')

diffs = []
for uid in order:
    m = models[uid]
    live_schema = m["schema"].removeprefix("dbt_validate_")
    live = f'"{live_schema}"."{m["alias"]}"'
    dev = f'"{m["schema"]}"."{m["alias"]}"'
    diffs.append(
        f"select '{live_schema}.{m['alias']}' as model,"
        f" (select count(*) from {live}) as live_rows,"
        f" (select count(*) from {dev}) as dbt_rows,"
        f" (select count(*) from (select * from {live} except all select * from {dev}) x) as only_in_live,"
        f" (select count(*) from (select * from {dev} except all select * from {live}) x) as only_in_dbt,"
        # Postgres stores a normalized definition; identical logic gives identical text once the
        # validation schema names are mapped back to the live ones.
        f" regexp_replace(pg_get_viewdef('{dev}'::regclass), 'dbt_validate_', '', 'g')"
        f" = pg_get_viewdef('{live}'::regclass) as same_definition"
    )
out.append("\nunion all\n".join(diffs) + "\norder by 1;")
print("\n\n".join(out))
