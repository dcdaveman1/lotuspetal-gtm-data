"""Build the GTM dashboard in Metabase from metabase/dashboard.yml and metabase/cards/*.sql.

    python scripts/metabase_deploy.py --validate     # offline checks only (pull requests)
    python scripts/metabase_deploy.py                # create or update everything in Metabase

Needs METABASE_URL and METABASE_API_KEY in the environment for a deploy.

Safe to re-run: cards and the dashboard are found by name inside the managed collection and updated in
place, so links and card IDs stay the same. The dashboard's tabs, card placement and filters are replaced
on every deploy with what dashboard.yml says. Nothing outside the collection is touched, and nothing in the
collection that dashboard.yml doesn't name is changed or deleted.
"""
import argparse
import json
import os
import re
import sys
import uuid
from pathlib import Path

import yaml

ROOT = Path(__file__).resolve().parent.parent
MB_DIR = ROOT / "metabase"
GRID_WIDTH = 24
DISPLAYS = {"table", "bar", "line", "area", "combo", "row", "pie", "funnel", "scalar", "progress", "gauge"}
FILTER_TYPES = {
    "text": {"type": "string/=", "sectionId": "string", "tag_type": "text"},
    "date": {"type": "date/single", "sectionId": "date", "tag_type": "date"},
    # A Metabase field filter: the picker offers Last 7/30 days, This week, a specific day, a range, etc.
    # It is tied to one column (schema.table.column); write `and {{slug}}` in the SQL, not `col = {{slug}}`,
    # and don't alias that table. Metabase fills in the condition, or 1 = 1 when the filter is empty.
    "date_range": {"type": "date/all-options", "sectionId": "date", "tag_type": "dimension"},
}
TAG_RE = re.compile(r"\{\{\s*(\w+)\s*\}\}")
FIELD_RE = re.compile(r"^(\w+)\.(\w+)\.(\w+)$")
SQL_WORDS = {"where", "join", "left", "right", "inner", "full", "cross", "group", "order", "limit", "on", "union"}
# stable IDs, so template tags and filter wiring keep the same IDs across deploys
NS = uuid.UUID("6f1b8a7e-0c2d-4f5e-9a3b-1a2b3c4d5e6f")


def load():
    cfg = yaml.safe_load((MB_DIR / "dashboard.yml").read_text())
    filters = {f["slug"]: f for f in cfg.get("filters", [])}
    cards = []
    for tab in cfg["tabs"]:
        for c in tab["cards"]:
            sql = (MB_DIR / "cards" / c["sql"]).read_text().strip().rstrip(";").strip()
            cards.append({**c, "tab": tab["name"], "query": sql, "tags": sorted(set(TAG_RE.findall(sql)))})
    return cfg, filters, cards


def validate(cfg, filters, cards):
    errors = []
    names = [c["name"] for c in cards]
    for dup in {n for n in names if names.count(n) > 1}:
        errors.append(f"card name used twice: {dup}")
    for f in filters.values():
        if f.get("type") not in FILTER_TYPES:
            errors.append(f"filter {f['slug']}: type must be one of {sorted(FILTER_TYPES)}")
    for c in cards:
        where = f"card '{c['name']}'"
        if c.get("display") not in DISPLAYS:
            errors.append(f"{where}: display '{c.get('display')}' is not one of {sorted(DISPLAYS)}")
        w, h = c.get("size", [0, 0])
        if not (1 <= w <= GRID_WIDTH and 1 <= h <= 30):
            errors.append(f"{where}: size {c.get('size')} must be [1-{GRID_WIDTH}, 1-30]")
        for tag in c["tags"]:
            if tag not in filters:
                errors.append(f"{where}: uses {{{{{tag}}}}} but no filter with that slug is defined")
                continue
            if filters[tag].get("type") == "date_range":
                field = field_for(c, filters[tag])
                m = FIELD_RE.match(field or "")
                if not m:
                    errors.append(f"{where}: date_range filter '{tag}' needs a column as schema.table.column "
                                  f"(set `field` on the filter or `fields: {{{tag}: ...}}` on the card)")
                else:
                    refs = re.findall(rf"\b(?:from|join)\s+{m[1]}\.{m[2]}\b(?:\s+(?:as\s+)?(\w+))?", c["query"], re.I)
                    if not refs or any(a and a.lower() not in SQL_WORDS for a in refs):
                        errors.append(f"{where}: reads {field} through {{{{{tag}}}}}, so its SQL must select "
                                      f"from {m[1]}.{m[2]} without an alias")
                if re.search(rf"=\s*\{{\{{\s*{tag}\s*\}}\}}", c["query"]):
                    errors.append(f"{where}: write `and {{{{{tag}}}}}`, not `column = {{{{{tag}}}}}` (it's a field filter)")
        settings = c.get("settings") or {}
        for key in ("graph.dimensions", "graph.metrics"):
            for col in settings.get(key, []):
                if not re.search(rf"\b{re.escape(col)}\b", c["query"]):
                    errors.append(f"{where}: {key} column '{col}' doesn't appear in its SQL")
        for key in ("funnel.dimension", "funnel.metric"):
            col = settings.get(key)
            if col and not re.search(rf"\b{re.escape(col)}\b", c["query"]):
                errors.append(f"{where}: {key} column '{col}' doesn't appear in its SQL")
        for col in c.get("links", []):
            if not re.search(rf"\b{re.escape(col)}\b", c["query"]):
                errors.append(f"{where}: link column '{col}' doesn't appear in its SQL")
        if not re.search(r"\bbi\.", c["query"]):
            errors.append(f"{where}: SQL should read from the bi schema")
    return errors


class Metabase:
    def __init__(self, url, key):
        import requests
        self.url = url.rstrip("/")
        self.s = requests.Session()
        self.s.headers.update({"x-api-key": key, "Content-Type": "application/json"})

    def call(self, method, path, body=None, params=None):
        r = self.s.request(method, f"{self.url}/api{path}", json=body, params=params, timeout=60)
        if r.status_code >= 400:
            raise SystemExit(f"Metabase {method} {path} -> {r.status_code}: {r.text[:800]}")
        return r.json() if r.content else None


def data_list(resp):
    return resp["data"] if isinstance(resp, dict) and "data" in resp else resp


def field_for(card, f):
    """The column a date_range filter reads on this card: the card's override, else the filter's default."""
    return (card.get("fields") or {}).get(f["slug"]) or f.get("field")


def template_tags(card, filters, field_ids=None):
    tags = {}
    for slug in card["tags"]:
        f = filters[slug]
        tag = {
            "id": str(uuid.uuid5(NS, f"{card['name']}/{slug}")),
            "name": slug,
            "display-name": f["name"],
            "type": FILTER_TYPES[f["type"]]["tag_type"],
        }
        if f["type"] == "date_range":
            tag["dimension"] = ["field", field_ids[field_for(card, f)], None]
            tag["widget-type"] = FILTER_TYPES["date_range"]["type"]
        tags[slug] = tag
    return tags


def mapping_target(f):
    kind = "dimension" if f["type"] == "date_range" else "variable"
    return [kind, ["template-tag", f["slug"]]]


def lookup_fields(mb, db_id, cards, filters):
    """Metabase field IDs for every schema.table.column a date_range filter reads."""
    wanted = {field_for(c, filters[t]) for c in cards for t in c["tags"] if filters[t]["type"] == "date_range"}
    if not wanted:
        return {}
    meta = mb.call("GET", f"/database/{db_id}/metadata")
    have = {f"{t.get('schema')}.{t['name']}.{fld['name']}": fld["id"]
            for t in meta.get("tables", []) for fld in t.get("fields", [])}
    missing = sorted(wanted - have.keys())
    if missing:
        raise SystemExit(f"Metabase doesn't know these columns yet: {missing}. "
                         "Run Admin > Databases > LotusPetal > Sync database schema, then deploy again.")
    return {w: have[w] for w in wanted}


def viz_settings(card):
    vs = dict(card.get("settings") or {})
    if card.get("links"):
        vs["column_settings"] = {
            json.dumps(["name", col]): {"view_as": "link", "link_text": "Open"} for col in card["links"]
        }
    return vs


def layout(cards_in_tab):
    """Place cards left to right on the 24-column grid, wrapping to a new row when full."""
    x = y = row_h = 0
    out = []
    for c in cards_in_tab:
        w, h = c["size"]
        if x + w > GRID_WIDTH:
            x, y, row_h = 0, y + row_h, 0
        out.append((c, y, x, w, h))
        x, row_h = x + w, max(row_h, h)
    return out


def deploy(cfg, filters, cards):
    mb = Metabase(os.environ["METABASE_URL"], os.environ["METABASE_API_KEY"])

    dbs = data_list(mb.call("GET", "/database"))
    db = next((d for d in dbs if d["name"] == cfg["database"]), None)
    if not db:
        raise SystemExit(f"No Metabase database named '{cfg['database']}'. Found: {[d['name'] for d in dbs]}")
    print(f"database: {db['name']} (id {db['id']})")

    cols = data_list(mb.call("GET", "/collection"))
    col = next((c for c in cols if c.get("name") == cfg["collection"] and not c.get("archived")
                and not c.get("personal_owner_id") and isinstance(c.get("id"), int)), None)
    if not col:
        col = mb.call("POST", "/collection", {
            "name": cfg["collection"], "parent_id": None,
            "description": "Managed by github.com/dcdaveman1/lotuspetal-gtm-data (metabase/). Hand edits are overwritten.",
        })
        print(f"collection: created '{col['name']}' (id {col['id']})")
    else:
        print(f"collection: '{col['name']}' (id {col['id']})")

    items = data_list(mb.call("GET", f"/collection/{col['id']}/items", params={"models": ["card", "dashboard"]}))
    existing_cards = {i["name"]: i["id"] for i in items if i.get("model") == "card"}
    existing_dash = next((i["id"] for i in items if i.get("model") == "dashboard" and i["name"] == cfg["dashboard"]["name"]), None)

    field_ids = lookup_fields(mb, db["id"], cards, filters)
    card_ids = {}
    for c in cards:
        body = {
            "name": c["name"],
            "description": c.get("description"),
            "display": c["display"],
            "visualization_settings": viz_settings(c),
            "collection_id": col["id"],
            "dataset_query": {
                "type": "native",
                "database": db["id"],
                "native": {"query": c["query"], "template-tags": template_tags(c, filters, field_ids)},
            },
        }
        if c["name"] in existing_cards:
            card = mb.call("PUT", f"/card/{existing_cards[c['name']]}", body)
            action = "updated"
        else:
            card = mb.call("POST", "/card", body)
            action = "created"
        card_ids[c["name"]] = card["id"]
        print(f"card {action}: {c['name']} (id {card['id']})")

    d = cfg["dashboard"]
    if existing_dash is None:
        dash = mb.call("POST", "/dashboard", {"name": d["name"], "description": d.get("description"), "collection_id": col["id"]})
        dash_id = dash["id"]
        print(f"dashboard: created '{d['name']}' (id {dash_id})")
    else:
        dash_id = existing_dash
        print(f"dashboard: updating '{d['name']}' (id {dash_id})")

    parameters = []
    for f in cfg.get("filters", []):
        p = {"id": f["slug"], "name": f["name"], "slug": f["slug"],
             "type": FILTER_TYPES[f["type"]]["type"], "sectionId": FILTER_TYPES[f["type"]]["sectionId"]}
        if f.get("default"):
            p["default"] = f["default"]
        parameters.append(p)
    tabs, dashcards = [], []
    next_card = -1
    for t_index, tab in enumerate(cfg["tabs"], start=1):
        tab_id = -t_index
        tabs.append({"id": tab_id, "name": tab["name"]})
        in_tab = [c for c in cards if c["tab"] == tab["name"]]
        for c, row, colx, w, h in layout(in_tab):
            cid = card_ids[c["name"]]
            dashcards.append({
                "id": next_card, "card_id": cid, "dashboard_tab_id": tab_id,
                "row": row, "col": colx, "size_x": w, "size_y": h,
                "series": [], "visualization_settings": {},
                "parameter_mappings": [
                    {"parameter_id": slug, "card_id": cid, "target": mapping_target(filters[slug])}
                    for slug in c["tags"]
                ],
            })
            next_card -= 1

    mb.call("PUT", f"/dashboard/{dash_id}", {
        "name": d["name"], "description": d.get("description"), "width": "full",
        "parameters": parameters, "tabs": tabs, "dashcards": dashcards,
    })
    check = mb.call("GET", f"/dashboard/{dash_id}")
    print(f"dashboard: {len(check.get('tabs') or [])} tabs, {len(check.get('dashcards') or [])} cards, "
          f"{len(check.get('parameters') or [])} filters")
    print(f"open: {mb.url}/dashboard/{dash_id}")


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--validate", action="store_true", help="offline checks only; no Metabase calls")
    args = ap.parse_args()
    cfg, filters, cards = load()
    errors = validate(cfg, filters, cards)
    if errors:
        print("dashboard.yml has problems:\n  - " + "\n  - ".join(errors))
        sys.exit(1)
    print(f"ok: {len(cards)} cards on {len(cfg['tabs'])} tabs, {len(filters)} filters")
    if not args.validate:
        deploy(cfg, filters, cards)


if __name__ == "__main__":
    main()
