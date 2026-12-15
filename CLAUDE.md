# CLAUDE.md

This file provides guidance to Claude Code (claude.ai/code) when working with code in this repository.

## What this is

`CalCOFI/db-viz-station` — a static, client-side portal for exploring what CalCOFI
collected at each station of the survey grid. Everything ships from `public/`: no
server, no bundler, no npm install, no build step for the app itself. Deployed to
GitHub Pages by `.github/workflows/pages.yml` on every push to `main`.

The user-level `~/.claude/CLAUDE.md` describes R-package conventions; this repo
has no R package. Only its general style guidance (2-space indent, snake_case,
lowercase comments) is relevant, and only to the Python/SQL scripts.

## Local development

Serve `public/` with any static server — there is nothing to compile:

```bash
python -m http.server 8000 --directory public   # or: npx serve public
```

VS Code Live Server is configured on port 5501 (`.vscode/settings.json`).

There is no unit-test suite and no package manifest for the front end;
`requirements.txt` covers the legacy Python scripts only (see below). What does exist,
and what CI runs on every push and PR (`.github/workflows/check.yml`), is:

```bash
python3 scripts/check_data_contract.py   # generated JSON carries what app.js indexes on
node --check public/app.js               # app.js parses
```

Run both before pushing anything that touches a build script, a data file, or `app.js`.

**Never apply a change by uploading a whole file** (GitHub's web "Add files via upload",
or pasting a local copy over the repo's). Six such commits on 2026-08-11 replaced
`app.js` with an older copy — 3,871 → 2,934 lines — silently reverting the data
cache-busting and the Pages deploy dispatch, all of it shipped to production before
`9ee1c0e` restored it. Edit in place and push a diff.

**There is no hand-typed asset version.** `public/index.html` references `app.js` and
`styles.css` bare, and `check.yml` fails any `?v=<int>` there (a counter nobody bumps
shipped v2026.10.01's `app.js` to nobody: the URL stayed `?v=118`). Freshness is the
deploy's job: `pages.yml` stamps `?v=<short SHA>` into the Pages artifact only, and
`app.calcofi.io/station/` sends `Cache-Control: no-cache` from the Caddyfile in the
`server` repo, so browsers revalidate by ETag. Do not re-add a counter.

## Rebuilding the data

`public/data/*.json` is prebuilt, committed, and read directly by the browser. The
current pipeline is DuckDB SQL against the frozen CalCOFI integrated-DB release parquet
on public GCS, read **through the release's `catalog.json`**, orchestrated by
`.github/workflows/refresh.yml` (weekly, manual, and `repository_dispatch: db-release`
from `CalCOFI/workflows` on release promotion).

**The build SQL never names a parquet path.** `scripts/build_*.sql` are templates:
`scripts/resolve_release.py` (stdlib only — it runs in Actions before anything is
installed) resolves the version (`--version`, else `latest.txt`), fetches the catalog and
renders each `__TBL:<table>__` token (or `__TBL:obs:dataset_key=<key>__` for one
partition) into the `read_parquet()` over that table's objects, writing `build/*.sql`
(gitignored). Since the v2026.09 releases those objects are content-addressed — one
immutable file per table or partition under `gs://calcofi-db/ducklake/tables/…`, listed
in the catalog's `objects[]`, read as an explicit https list with `hive_partitioning`;
before that it falls back to the legacy `…/releases/<version>/parquet/` path (a `gs://`
glob for partitioned tables), which is now only guaranteed for the promoted and
consolidated versions. `__RELEASE__` becomes the version. The rule mirrors
`calcofi4py.release.release_sources()` / `calcofi4r::cc_release_sources()` — keep the
three in step — and `scripts/test_resolve_release.py` (run by `check.yml`) pins the exact
URLs for both catalog shapes. The resolver also writes `public/data/tables.json`
(`{version, layout, tables: {obs, taxon}}`), which `app.js` reads so its DuckDB-WASM
queries resolve the same way without fetching the catalog — CI-owned like the rest of
`public/data/`, and it pins the browser to the release the JSON was built from.

Run from the repo root, with `python3`, the `duckdb` CLI and network access:

```bash
python3 scripts/resolve_release.py --tables-json public/data/tables.json --tables obs,taxon   # latest.txt -> build/*.sql (+ --version vYYYY.MM.DD to pin)
duckdb -c ".read scripts/build_crosswalk.sql"          # -> metadata/crosswalk_variables.csv (ingest parquet; no release token)
duckdb -c ".read build/build_stations.sql"             # -> stations.json, cruises.json AND taxon_coverage.json
duckdb -c ".read build/build_vars.sql"                 # -> variables.json
duckdb -c ".read build/build_decades.sql"              # -> decades.json
duckdb -c ".read build/build_datasets.sql"             # -> datasets_meta.json
duckdb -c ".read build/build_regions.sql"              # -> regions.json (needs region.geom, v2026.08.14+; refresh.yml guards it)
duckdb -c ".read build/build_depth_profiles.sql"       # -> depth_profiles.json
gzip -9 -f public/data/depth_profiles.json             # ~76 MB raw; only the .gz is committed/loaded
gzip -9 -f public/data/taxon_coverage.json             # ~8 MB raw -> 0.7 MB; likewise .gz-only
```

Three rules the workflow encodes, each learned from a real failure — preserve them when
adding a build script:

1. **Every generated artifact must be named in refresh.yml's `git add` line.** Anything
   the scripts write but that line omits is regenerated into the runner and silently
   discarded, leaving the committed copy to drift (`taxon_coverage.json` did exactly this).
   `tables.json` is on that list too.
2. **`version.json` is written by the same step** and stamps the release + build time.
   `app.js` reads it and appends `?v=<release>` to every data fetch via `dataUrl()`,
   because Pages serves `public/data/` with `max-age=600` and no header control. It also
   names the release in the About box.
3. **`refresh.yml` must dispatch `pages.yml` itself**, passing the explicit pushed SHA. A
   push authenticated with `GITHUB_TOKEN` never triggers workflows (GitHub's recursion
   guard), and `--ref main` can still resolve to the pre-push commit. Both failure modes
   go green while shipping stale data.

Files with **no committed generator** — treat as committed artifacts, not build outputs:
`bathymetry.json`, `station_groups.json` (tracked in issue #3).
`bottle_cast_coverage.json` is built by `scripts/build_bottle_cast_coverage.sql` in
`refresh.yml` since 2026-10-04: it is keyed by `grid_key`, so it has to move with
`stations.json` when the grid changes. `bathymetry.json` is keyed by `grid_key` too and
is rebuilt by hand after a grid change (GEBCO at each cell's `geom_ctr`, the same values
as ctd-transects' `metadata/station_bathymetry.csv`), or stations lose their seafloor line. The two per-species stand-ins that used to sit here
(`euphausiid_species_coverage.json`, `bird_mammal_species_coverage.json`) were deleted
on 2026-08-13 once `taxon_coverage.json` carried `dataset_key`, which made them
redundant — don't reintroduce a hand-built coverage file when the release can produce it.

### The generated-file ↔ reader contract, and why it's checked

Nothing used to validate that a build script's output columns matched what `app.js`
indexes on, and the failure is invisible from both sides. `build_stations.sql` emitted
`taxon_coverage.json` without a `dataset_key` column while `app.js` keyed it
`r.dataset_key + '::' + r.aphia_id`, so all 27,909 rows landed under the literal string
`undefined::<aphia_id>`. The page loaded, nothing errored, 3.4 MB was fetched per visit,
and every taxon silently reported dataset-wide counts — the precise bug the file was
added to fix. `scripts/check_data_contract.py` now asserts the columns and the
cross-file joins. **When you change a build script's SELECT list or an `app.js` loader,
change the contract too** — and if a column you add isn't in the contract, it isn't
protected.

`scripts/check_local_variant.py` (also run by `check.yml`) guards the other
silent split: `build_stations_local.sql` is a deliberate copy of
`build_stations.sql` (different `grid` derivation for a WDAC-locked dev
machine), and everything from the `obs` table down must stay identical or the
two machines build different data — the check compares the SQL comment-stripped
and fails on drift, so apply changes below the grid table to both files.

`metadata/crosswalk_report.qmd` renders to `public/data/crosswalk_report.html` via Quarto
(`quarto::quarto_render()`), reading the two `crosswalk_*.csv` files.

### Legacy Python pipeline

`scripts/build_{data,search,stations,vars}.py` are from the original UCSB capstone ERDDAP
pipeline. They write to a bare `data/` path, are not run by CI, and their outputs
(`datasets.json`, `search_index.json`, `station_groups.json`) are **not fetched by
`app.js`**. `metadata/variables_harvested.json` survives as the source of harvested extras
(keywords, science concepts, source URLs) that `build_vars.sql` LEFT-JOINs onto the
DB-authoritative spine. Don't extend the Python scripts; extend the SQL ones.

## Front-end architecture (`public/app.js`, ~5800 lines)

One file, plain script tag, everything at global scope. `index.html` wires ~22 inline
`onclick`/`onsubmit` handlers, so any function called from markup must stay a top-level
`function` declaration — no modules, no IIFE wrapper, no bundler. Leaflet and JSZip load
from CDN; DuckDB-WASM is `import()`ed lazily only when someone downloads observations.

The brand head in `public/index.html` (favicons through `theme.js`) is the verbatim block
from `calcofi.io/brand/v2/head.html` and the page opens light; the weekly
`CalCOFI.github.io/scripts/check_brand.py` checks both, so re-paste the block, never edit it.

### Data model

- **`grid_key`** is the join key everywhere (`st-20-ln130_hist`); `station_id` is the
  human label (`"130.0 -20.0"`). Stations *are* the integrated DB's `grid` table.
- **`stations.json`** — one record per grid cell, with a `datasets[]` array carrying
  per-dataset time/depth spans, counts, per-year/per-month histograms, and bare
  `cruise_key` lists (date/ship live once per cruise in the companion
  `cruises.json`, joined at render time — inlining them per station repeated each
  cruise ~78× and grew this file 7×). Loaded on every page view; keep it lean.
- **`variables.json`** — ~2100 rows, `variable_type` of `measurement_type` (~200) or
  `taxon` (~1900), keyed by `variable_id` = `dataset_key::name`.
- **`taxon_coverage.json`** — per-(grid_key, taxon) coverage, split out precisely so the
  taxon dimension doesn't bloat `stations.json`. Joined by `aphia_id` (WoRMS), or by
  `taxon_key` for a taxon with no WoRMS id (every row carries one of the two;
  `taxonCovId()` builds the key and `variables.json` carries the same `taxon_key`),
  **not** scientific name: several taxa share a name across distinct `taxon_key`s, so a
  name-based join silently merges different taxa.

### Two layers worth knowing before editing

**`stationsForVar(v)` is the single source of truth** for which stations a variable was
collected at — the map highlight, the search banner count, and the panel's station
count all call it, so they can't drift. It resolves per-taxon coverage first (by
`aphia_id` or, without one, `taxon_key`; then by normalized name), and falls back to
whole-dataset coverage. Both
paths honor the year slider since `taxon_coverage.json` gained per-year bins;
`stationsForVarIsYearAware(v)` still guards the case where a taxon's rows carry no
`years` at all, and callers must not print a year range next to a count it returns false
for.

**`VARS` is raw; `CANON_VARS` is what the UI browses.** `buildCanonicalVars()` drops
`REMOVE_VARS`, hides measurement-type columns mixed into species-level datasets (except an
explicit `KEEP_MEASUREMENT_TYPE` allowlist), collapses byte-identical duplicate records,
and merges the three bottle/CTD/DIC datasets on a canonical name. Adding a variable to the
browsable list usually means touching one of those sets, not the render code.

**Markers sit at the nominal station, not the cell centroid.** From release v2026.10.04
the grid has one Voronoi cell per official station and `geom_ctr` IS the nominal station
for all 113 official cells, so `placeStation()` (a port of PROJ's `+proj=calcofi`) moves
none of them; it still places the 11 cells whose nominal point is on land
(`STATION_ON_LAND`: slid along their line to water, else the centroid, no panel note).
Grid keys the release retired are never remapped here; the release's `grid_crosswalk` is
the only old -> new mapping. Anything that reads `s.lat`/`s.lon` after load gets the
marker position. Data never follows the marker: it is keyed by `grid_key` /
`station_id`. A region code's CalCOFI line is matched by `regularLineFor()`, never
`Math.round()`: the SCCOOS one-cell lines (93.4, 86.8) round onto 93.3 and 86.7.

**`public/data/*.json` has one writer: `refresh.yml`.** Never commit a regenerated copy
from a laptop to land a build-script change. A PR whose build scripts add a key the
committed json lacks lists it in `check_data_contract.py`'s all-or-none `PENDING` table
(deleted 2026-10-04, db-viz-station#21; back for `taxon_key`, db-viz-station#25); delete
the table once a refresh has regenerated the files, so the contract is unconditional again. Verify a
script change by building into a scratch copy of the repo (`resolve_release.py`, then
`duckdb -c ".read build/build_vars.sql"`) and diffing, never in `public/data/`.

**Pooled regions count presence, not rows.** `regions.json` taxa/groups carry the
number of samples with cells > 0 (`n_obs`) and `sum_value`; a taxon absent from a
region was never counted there. The card divides by the region's `n_samples` (or
`sample_years` inside a narrowed year window). Functional-group totals ("Total
diatoms", the source workbooks' SUM rows in plain words) are synthesized from
`regions.json` `groups[]` as `variable_type: 'taxon_group'`. Phytoplankton labels follow the
source's own groups (`TAXON_GROUP_NAMES`), written out without shorthand.

### Conventions to follow

- **Every optional data file degrades to `[]`** (`.then(r => r.ok ? r.json() : []).catch(() => [])`).
  A missing file must never break the map — that's what lets a new artifact ship before
  the first refresh builds it. Keep the pattern when adding one.
- **Dataset identity is release-driven, with hardcoded fallbacks.** `datasets_meta.json`
  (from `build_datasets.sql`) is the primary source for the official name and the "Open
  Dataset ↗" link; read it through `officialNameFor()` / `datasetUrlFor()`, never by
  indexing `DATASET_OFFICIAL_NAME` / `DATASET_URL_FALLBACK` directly — those are now
  fallback-only, for portal-only split keys and for the file being absent. `DATASET_META`
  still owns label/realm/color (presentation choices with no DB counterpart), and
  `DATASET_KEY_ALIASES` absorbs release-side renames for the obs parquet queries.
- **Comments here carry evidence, not description**: they name the date, the observed
  symptom, and why the alternative was rejected. Match that when you change something
  non-obvious; a substantive fix that lands without its "why" is out of house style.
- Taxonomic name matching goes through `normTaxonName()`, which folds superseded names via
  `TAXON_NAME_SYNONYMS`. Delete a synonym entry once its coverage file is rebuilt.
- Coverage-card PNGs are drawn natively on `<canvas>` (`drawCoverageCardCanvas`), *not*
  screenshotted — html2canvas throws on this page's `color-mix()` CSS. Don't reintroduce it.
