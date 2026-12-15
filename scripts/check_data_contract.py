#!/usr/bin/env python3
"""Assert that public/data/*.json carries the columns public/app.js indexes on.

Nothing else in this repo checks that a build script's output and the front-end
loader still agree, and the failure mode is silent on both sides. build_stations.sql
emitted taxon_coverage.json without a dataset_key column while app.js indexed it as
`r.dataset_key + '::' + r.aphia_id`; every one of 27,909 rows landed under the
literal string "undefined::<aphia_id>", no lookup ever matched, and the page loaded
clean while fetching 3.4 MB to do nothing. No test, no console error, no visual
symptom — every taxon just quietly reported dataset-wide station counts, which is
the exact bug the file was added to fix.

So: name the contract, and fail the build when either side drifts from it. This is
deliberately a shape check, not a data-quality check — it answers "can app.js index
this file?", not "are the numbers right".

    python3 scripts/check_data_contract.py

Exits non-zero and prints every violation (not just the first) on failure.
"""

import gzip
import json
import sys
from pathlib import Path

DATA = Path(__file__).resolve().parent.parent / "public" / "data"

# file -> (required keys, whether app.js can run without the file at all).
# `optional` mirrors app.js's tolerant `.then(r => r.ok ? r.json() : [])` pattern:
# those files may be absent (a fork, a preview, a deploy predating the artifact),
# but when present they must carry the full column set.
CONTRACT = {
    "stations.json": {
        "keys": {"grid_key", "station_id", "lat", "lon", "datasets"},
        "optional": False,
    },
    # source_order / taxon_group / source_names: the source's own list order,
    # functional group and names, which the phytoplankton browse list sorts,
    # groups and labels on (null for most rows, but the column must exist).
    # taxon_key: the key of a taxon with no WoRMS id, which is what its coverage
    # is filed under (app.js taxonCovId) and what its download filters obs by
    "variables.json": {
        "keys": {"variable_id", "dataset_key", "variable_type", "name",
                 "display_name", "aphia_id", "source_order", "taxon_group",
                 "source_names", "taxon_key"},
        "optional": False,
    },
    # indexed by app.js taxonCovId(): dataset_key + '::' + aphia_id, or
    # dataset_key + '::tk:' + taxon_key for a taxon with no WoRMS id (every row
    # carries one of the two, see EITHER_KEY), with `years` feeding the year slider
    "taxon_coverage.json.gz": {
        "keys": {"dataset_key", "grid_key", "aphia_id", "taxon_key", "years"},
        "optional": True,
    },
    # sample_types drives isRegionPooled() in app.js — without it a region-pooled
    # dataset silently reverts to advertising "0 stations"
    "datasets_meta.json": {
        "keys": {"dataset_key", "dataset_name", "url", "sample_types"},
        "optional": True,
    },
    "decades.json": {
        "keys": {"dataset_key", "station_id", "decade"},
        "optional": True,
    },
    # one row per cruise; the lookup side of the bare cruise_key lists nested in
    # stations.json datasets[].cruises (surveysExpandBlock joins via CRUISE_REF)
    "cruises.json": {
        "keys": {"cruise_key", "date_min", "ship_name"},
        "optional": True,
    },
    "bottle_cast_coverage.json": {
        "keys": {"grid_key", "subset"},
        "optional": True,
    },
    "bathymetry.json": {
        "keys": {"grid_key"},
        "optional": True,
    },
    # pooled-region polygons + coverage for datasets with no grid_key at all
    # (build_regions.sql). `geometry` is what L.geoJSON draws; the nested
    # datasets[]/taxa[] are what regionsForVar() indexes — see NESTED below.
    "regions.json": {
        "keys": {"region_key", "description", "n_stations", "station_codes", "lat",
                 "lon", "geometry", "datasets", "taxa", "groups"},
        "optional": True,
    },
}

# Nested-array contracts: a top-level column can be present and correctly shaped
# while the structs inside it are missing the key the loader indexes on. That is
# the same class of bug as the taxon_coverage `undefined::` failure, one level
# down, and column-presence checking alone cannot see it.
NESTED = {
    "regions.json": [
        # app.js: (DS_REGIONS[d.dataset_key] ||= new Set()).add(r.region_key);
        # n_samples / sample_years are regionStats()'s denominator
        ("datasets", {"dataset_key", "n_obs", "n_obs_undated", "n_samples",
                      "sample_years", "years"}),
        # app.js: REGION_TAXA[t.dataset_key + '::' + taxonCovId(t)], which is the
        # aphia_id, or 'tk:' + taxon_key for a taxon with no WoRMS id; sum_value is
        # what marks the presence build (DS_REGION_PRESENCE) and feeds the mean
        # cells/100 mL
        ("taxa", {"dataset_key", "aphia_id", "taxon_key", "n_obs", "n_obs_undated",
                  "sum_value", "years"}),
        # app.js: REGION_TAXA[g.dataset_key + '::group:' + g.taxon_group]
        ("groups", {"dataset_key", "taxon_group", "n_obs", "sum_value", "years"}),
    ],
}

# Rows the app files under one of two keys: a null `aphia_id` is the
# 'undefined' bug only when there is no `taxon_key` to fall back to (app.js
# taxonCovId). Checked on every row, with or without the taxon_key column: a
# file built before the column has an aphia_id on every row.
EITHER_KEY = {
    "taxon_coverage.json.gz": ("aphia_id", "taxon_key"),
}

# Keys the build scripts emit but the COMMITTED json does not carry yet.
# public/data/*.json is CI-owned: refresh.yml is its only writer, so a PR that
# changes a build script cannot ship the regenerated file. The contract above is
# the full shape app.js indexes on; this table is the part of it the committed
# files catch up to at the next refresh. All-or-none per file: while EVERY
# pending key of a file is absent the check notes it (app.js degrades: a taxon
# with no WoRMS id is not listed, or shows its dataset's whole coverage); a
# file carrying SOME of them is half-built and fails.
#
# This is the table deleted 2026-10-04 (db-viz-station#21), brought back from
# git history for `taxon_key` (db-viz-station#25: taxa with no WoRMS id). The
# committed files were built on v2026.12.08 before the column existed. Once a
# refresh.yml run has regenerated the three files, delete both tables again and
# the contract is unconditional.
PENDING = {
    "variables.json": {"taxon_key"},
    "taxon_coverage.json.gz": {"taxon_key"},
}
PENDING_NESTED = {
    ("regions.json", "taxa"): {"taxon_key"},
}

# Cross-file referential checks: a key in one file that must resolve in another.
# Catches the drift that column presence alone cannot — e.g. a coverage file
# frozen under a dataset_key the release has since renamed, which reads as a
# perfectly well-formed file whose every lookup misses.
JOINS = [
    ("taxon_coverage.json.gz", "grid_key", "stations.json", "grid_key"),
    ("decades.json", "station_id", "stations.json", "station_id"),
    ("bottle_cast_coverage.json", "grid_key", "stations.json", "grid_key"),
]


def load(name):
    p = DATA / name
    if not p.exists():
        return None
    raw = gzip.decompress(p.read_bytes()) if name.endswith(".gz") else p.read_bytes()
    return json.loads(raw)


def main():
    errors, notes = [], []
    loaded = {}

    for name, spec in CONTRACT.items():
        rows = load(name)
        if rows is None:
            if spec["optional"]:
                notes.append(f"absent (optional): {name}")
            else:
                errors.append(f"{name}: MISSING — app.js cannot start without it")
            continue
        if not isinstance(rows, list) or not rows:
            errors.append(f"{name}: expected a non-empty JSON array")
            continue
        loaded[name] = rows
        present = set(rows[0].keys())
        missing = spec["keys"] - present
        pend = PENDING.get(name, set())
        if pend and pend <= missing:
            notes.append(
                f"{name}: committed before {sorted(pend)} were built; the next "
                f"refresh.yml run regenerates it (PENDING)"
            )
            missing -= pend
        if missing:
            errors.append(
                f"{name}: missing {sorted(missing)} — present: {sorted(present)}"
            )
        # a column that is present but null on every row indexes just as badly
        for key in spec["keys"] & present:
            if all(r.get(key) is None for r in rows):
                errors.append(f"{name}: column '{key}' is null on all {len(rows)} rows")
        # a row with neither of its two possible keys lands under 'undefined'
        if name in EITHER_KEY:
            a, b = EITHER_KEY[name]
            n = sum(1 for r in rows if r.get(a) is None and not r.get(b))
            if n:
                errors.append(
                    f"{name}: {n} row(s) have neither {a} nor {b}, which app.js "
                    f"would index as the literal string 'undefined'"
                )

    for name, specs in NESTED.items():
        rows = loaded.get(name)
        if not rows:
            continue
        for col, keys in specs:
            entries = [e for r in rows for e in (r.get(col) or [])]
            pend = PENDING_NESTED.get((name, col), set())
            if entries and pend and not (pend & set(entries[0].keys())):
                # all-or-none, as above: the file still awaits its regeneration
                notes.append(
                    f"{name}.{col}[]: committed before {sorted(pend)} were built; "
                    f"the next refresh.yml run regenerates it (PENDING)"
                )
                keys = keys - pend
            if not entries:
                # an empty nested array is legitimate (a region with no data yet),
                # but ALL of them empty means the join in the build script found
                # nothing — the silent-miss case, not a quiet success
                errors.append(
                    f"{name}: '{col}' is empty on all {len(rows)} rows — the "
                    f"build script's join matched nothing"
                )
                continue
            missing = keys - set(entries[0].keys())
            if missing:
                errors.append(
                    f"{name}.{col}[]: missing {sorted(missing)} — present: "
                    f"{sorted(entries[0].keys())}"
                )
            for key in ("dataset_key", "aphia_id"):
                # a taxon with no WoRMS id is filed by taxon_key instead
                # (app.js taxonCovId) — a null aphia_id is only the
                # 'undefined' bug when there is no taxon_key to fall back to
                bad = [e for e in entries if e.get(key) is None
                       and not (key == "aphia_id" and e.get("taxon_key"))]
                if key in keys and bad:
                    n = len(bad)
                    errors.append(
                        f"{name}.{col}[]: {n} entr(ies) have a null {key}, which "
                        f"app.js would index as the literal string 'undefined'"
                    )

    # geometry must be a GeoJSON OBJECT, not the string ST_AsGeoJSON returns.
    # L.geoJSON() throws on a string, which takes the whole map down rather than
    # degrading — the one failure here that is not silent, and still worth failing
    # the build for instead of the page.
    for r in loaded.get("regions.json") or []:
        g = r.get("geometry")
        if not isinstance(g, dict) or "type" not in g or "coordinates" not in g:
            errors.append(
                f"regions.json: region '{r.get('region_key')}' geometry is "
                f"{type(g).__name__}, not a GeoJSON object — L.geoJSON() will throw"
            )
            break

    # stations.json nests bare cruise_key strings (datasets[].cruises); each must
    # resolve in cruises.json or surveysExpandBlock renders "—" for its date/ship.
    # Same silent-miss class as JOINS, but the source key lives two levels down in
    # a list of scalars, which the row-shaped JOINS loop cannot express.
    if "stations.json" in loaded and "cruises.json" in loaded:
        known = {r.get("cruise_key") for r in loaded["cruises.json"]}
        used = {
            ck
            for s in loaded["stations.json"]
            for d in (s.get("datasets") or [])
            for ck in (d.get("cruises") or [])
        }
        if used and not any(isinstance(ck, str) for ck in used):
            errors.append(
                "stations.json: datasets[].cruises[] entries are not strings — "
                "app.js indexes CRUISE_REF by bare cruise_key"
            )
        orphans = used - known
        if orphans:
            sample = sorted(str(o) for o in orphans)[:5]
            errors.append(
                f"stations.json: {len(orphans)} nested cruise_key(s) absent from "
                f"cruises.json, e.g. {sample}"
            )

    for src, src_key, dst, dst_key in JOINS:
        if src not in loaded or dst not in loaded:
            continue
        # A null join key and a mismatched one are different bugs — the first is a
        # row that was never gridded, the second a row keyed to something the
        # release renamed — so report them apart rather than as one "e.g. None".
        n_null = sum(1 for r in loaded[src] if r.get(src_key) is None)
        if n_null:
            errors.append(
                f"{src}: {n_null} row(s) have a null {src_key} and can never "
                f"match a {dst} record"
            )
        target = {r.get(dst_key) for r in loaded[dst]}
        orphans = {r.get(src_key) for r in loaded[src] if r.get(src_key) is not None} - target
        if orphans:
            sample = sorted(str(o) for o in orphans)[:5]
            errors.append(
                f"{src}.{src_key} has {len(orphans)} value(s) absent from "
                f"{dst}.{dst_key}, e.g. {sample}"
            )

    # version.json is not a row array, so it sits outside CONTRACT — but it is
    # what every data URL's cache-busting key is built from (app.js dataUrl()).
    # Missing `built` silently degrades the key back to release-only, which is
    # the stale-data bug it exists to prevent.
    ver = DATA / "version.json"
    if not ver.exists():
        notes.append("absent (optional): version.json — data URLs will not be cache-busted")
    else:
        v = json.loads(ver.read_text())
        for field in ("release", "built"):
            if not v.get(field):
                errors.append(f"version.json: missing '{field}' — dataUrl() cache key degrades")

    for n in notes:
        print(f"  note: {n}")
    if errors:
        print(f"\nFAIL — {len(errors)} data-contract violation(s):", file=sys.stderr)
        for e in errors:
            print(f"  - {e}", file=sys.stderr)
        return 1
    print(f"\nOK — {len(loaded)} data file(s) match the contract app.js indexes on")
    return 0


if __name__ == "__main__":
    sys.exit(main())
