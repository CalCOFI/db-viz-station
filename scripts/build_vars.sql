-- build_vars.sql — hybrid variables catalog -> public/data/variables.json
--
-- Spine is DB-authoritative: every measurement_type (env + bio) from the
-- CalCOFI/workflows registry + every taxon from the DB taxon tables. Harvested
-- extras (keywords, science_concepts, source URLs) are LEFT-JOINed from the
-- preserved metadata/variables_harvested.json via the dataset/variable crosswalk.
--
-- Station highlighting is derived client-side from stations.json + dataset_key,
-- so no per-variable station list is baked in here.
--
--   python3 scripts/resolve_release.py      # renders this template -> build/build_vars.sql
--   duckdb -c ".read build/build_vars.sql"  (needs duckdb CLI + network)

INSTALL httpfs; LOAD httpfs;
CREATE TEMP MACRO u(p) AS 'https://storage.googleapis.com/calcofi-db/ingest/' || p;

-- authoritative measurement-type registry
--
-- `_source_datasets` is a ';'-separated LIST, not a single key — `abundance` is
-- recorded as 'swfsc_ichthyo;sio_mesopelagic-fish'. Taking the column verbatim
-- emitted that whole string as a dataset_key, which matches nothing in
-- stations.json or datasets_meta.json, so the variable reached the portal
-- labelled with the raw compound string, in fallback grey, highlighting zero
-- stations. Split it so the measurement is attributed to each dataset that
-- actually records it, and derive realm from the split key (the compound string
-- was never in the env list, so it also silently defaulted to 'bio').
CREATE TEMP TABLE mt AS
WITH split AS (
  SELECT measurement_type, description, units, (is_canonical = 'TRUE') AS is_canonical,
         trim(unnest(string_split(_source_datasets, ';'))) AS dataset_key
  FROM read_csv_auto('https://raw.githubusercontent.com/CalCOFI/workflows/main/metadata/measurement_type.csv')
  WHERE _source_datasets IS NOT NULL
)
SELECT measurement_type, description, units, is_canonical, dataset_key,
       CASE WHEN dataset_key IN ('calcofi_bottle','calcofi_ctd-cast','calcofi_dic')
            THEN 'env' ELSE 'bio' END AS realm
FROM split;

-- authoritative taxa spine — the unified `taxon` (one deduped row per taxon)
-- joined to the `dataset_taxon` crosswalk (dataset_key) from the LATEST frozen
-- release, read through its catalog: the `__TBL:<table>__` tokens are rendered
-- by scripts/resolve_release.py, the same mechanism build_stations.sql uses.
-- Supersedes the per-dataset ingest parquet UNION (species/zoodb_taxon/
-- zooscan_taxon/phyto_taxon); now also covers seabirds/mammals + resolves
-- coarse taxa to real WoRMS/ITIS.
-- DISTINCT is load-bearing. dataset_taxon is grained by `ds_taxon_key` — the
-- PROVIDER's own taxon record, carrying its spelling, common name and taxa code
-- — and many of those resolve to one consolidated taxon_key, so the join fans
-- out. calcofi_phytoplankton is the extreme case: 393 provider rows for 25
-- consolidated taxa. Without DISTINCT that fan-out reached variables.json as
-- 511 byte-identical duplicate records (380 phytoplankton rows for 12 distinct
-- variables), which app.js's buildCanonicalVars() then silently deduped with its
-- `seenExact` pass — so the file shipped ~30% redundant and the UI looked fine.
--
-- Known limitation, unchanged by this fix: variable_id is keyed on
-- scientific_name, so the several taxa that share a name across distinct
-- taxon_keys (Hydrozoa, Salpida, Siphonophorae, Ctenophora are all confirmed
-- duplicated — see build_stations.sql's header) still collapse into one
-- variable. Fixing that means keying variable_id on taxon_key, which changes
-- every variable_id in the catalog and is deliberately out of scope here.
--
-- source_order + taxon_group (2026-09-28, phytoplankton review with Pooh via
-- Erin): the portal listed the 299 phytoplankton taxa A-Z, which is not how
-- anyone who works with this dataset reads it. Venrick's own species list —
-- definitions.xlsx sheet "Species Codes" (EDI knb-lter-cce.254.4), which every
-- data sheet in the three abundance workbooks follows row for row — runs by
-- functional group (centric diatoms, pennate diatoms, thecate dinoflagellates,
-- athecate dinoflagellates, coccolithophores, silicoflagellates, other) and
-- then by name. The release does not carry that order (ds_taxa_code is a code,
-- not a position), so it is read from the workflows copy of the sheet,
-- metadata/calcofi/phytoplankton/taxon_worms.csv — verified identical in row
-- order to the EDI sheet (384 of 384 codes) — the same way measurement_type.csv
-- is read above. The row number IS the datum: preserve_insertion_order (on by
-- default) keeps a single small CSV in file order, and row_number() over that
-- scan is its line number. (read_text + generate_subscripts would say so more
-- explicitly, but DuckDB-WASM rejects this file's bytes as non-UTF-8 though it is
-- plain ASCII, and the same SQL should run in the browser for checking.)
--
-- source_names (2026-09-28, Betty): the name the source itself uses for each
-- code, the sheet's `species` column, with runs of spaces collapsed. The item's
-- label is the release's WoRMS name, and 64 phytoplankton species differ from
-- Venrick's (Ceratium fusus -> Tripos fusus, Emiliania huxleyi -> Gephyrocapsa
-- huxleyi, ...), so the source's own names travel with the item: shown under its
-- WoRMS name and searchable. A list, since several codes can key one taxon.
CREATE TEMP TABLE src_order AS
SELECT 'calcofi_phytoplankton' AS dataset_key,
       trim(species_code) AS ds_taxa_code,
       CAST(row_number() OVER () AS INTEGER) AS source_order,   -- 1 = first species
       regexp_replace(trim(species), '\s+', ' ', 'g') AS source_name
FROM read_csv('https://raw.githubusercontent.com/CalCOFI/workflows/main/metadata/calcofi/phytoplankton/taxon_worms.csv',
              all_varchar = true, header = true);

CREATE TEMP TABLE tgrp AS
SELECT dataset_key, taxon_key,
       CASE WHEN count(DISTINCT fine) = 1   THEN any_value(fine)
            WHEN count(DISTINCT coarse) = 1 THEN any_value(coarse) END AS taxon_group
FROM (
  SELECT split_part(taxon_group_key, ':', 1) AS dataset_key, taxon_key,
         trim(regexp_extract(description, ':\s*(.+)$', 1)) AS fine,
         trim(split_part(regexp_extract(description, ':\s*(.+)$', 1), ',', 1)) AS coarse
  FROM __TBL:taxon_group__
  -- the source's own "undefined (code not in source definitions; Q05)" bucket
  -- is a data-quality flag, not a group anyone browses by
  WHERE description NOT ILIKE '%undefined%'
)
WHERE fine <> ''
GROUP BY 1, 2;

-- dataset-local taxa (2026-10-07, Betty): a class the source counts that no
-- authority can key -- picoplankton's heterotrophic bacteria and picoeukaryotes,
-- ZooScan's eggs / multiples / nauplii / others, phytoplankton 232 (named, no
-- WoRMS record) -- takes a key like `cce-lter_picoplankton-bacteria:het_bacteria`
-- (workflows release_database.qmd TAXON_LOCAL_ALLOW). The release leaves that
-- key's taxon.scientific_name AND taxon.common_name NULL on purpose: it is not a
-- taxon, and apply_taxon_common() refuses an operational-class label as a common
-- name. The dataset's own label survives only in dataset_taxon.ds_scientific_name
-- / ds_common_name, which is exactly where calcofi4db's taxa catalog reads a
-- local key's name from. The old `WHERE t.scientific_name IS NOT NULL` therefore
-- dropped every one of them: the portal listed 2 of picoplankton's 4 populations
-- and hid Danasphaera indica. Only the classes in tx_local_show below are let
-- back in. Authority-keyed taxa are unchanged --
-- t.scientific_name is always set for them, so the coalesce never reaches the
-- dataset label. The common-name fallback is title-cased ("heterotrophic
-- bacteria" -> "Heterotrophic Bacteria", the source CSV's own column header);
-- a scientific name is left as written. The source's own species list
-- (src_order.source_name) comes before the dataset_taxon labels: on v2026.12.08
-- phytoplankton 232 has no ds_scientific_name and ds_common_name "other", while
-- its species list names it Danasphaera indica, so without source_name the row
-- listed as "Other" and resolved to no data (2026-10-22).
--
-- taxon_key is emitted for a taxon with no WoRMS id, the rule
-- build_stations.sql and build_regions.sql key their coverage rows by, so the
-- variable and its coverage meet in app.js's taxonCovId(). That is these
-- name-less rows, whose download would otherwise come back empty (app.js
-- resolves a taxon to its obs.taxon_key by taxon.scientific_name, NULL here),
-- and the ITIS-keyed taxa: farallon_bird-mammal's Larus brachyrhynchus
-- (itis:1192602) and Hydrobates leucorhous chapmani (itis:1255264) on
-- v2026.12.08. When the key was emitted only `WHEN t.scientific_name IS NULL`,
-- those two had coverage rows no variable could reach and showed the whole
-- dataset's 115 stations. A WoRMS-keyed row keeps NULL, so the Hydrozoa/Salpida
-- name-collapse (see the DISTINCT note) is not split into duplicate variable_ids.
--
-- Which dataset-local classes the portal lists is an ALLOWLIST (2026-10-07,
-- Betty), not a blocklist: a blocklist lets any class a future release adds slip
-- into the species lists unreviewed, and most local classes are not things a
-- user browses -- ZooScan's eggs / multiples / others (eggs of any animal,
-- several organisms in one image, the residual class) and
-- phytoplankton's nine codes with no name at all were reviewed and left out.
-- A class not listed here stays hidden until someone adds it, one key at a time
-- with the reason -- the same discipline as the release's TAXON_LOCAL_ALLOW in
-- workflows release_database.qmd, which every new local key must already pass.
CREATE TEMP TABLE tx_local_show AS
SELECT * FROM (VALUES
  ('cce-lter_picoplankton-bacteria:het_bacteria',   'a flow-cytometry population counted beside the two genera'),
  ('cce-lter_picoplankton-bacteria:picoeukaryotes', 'a flow-cytometry population counted beside the two genera'),
  ('cce-lter_zooscan:16',                           'nauplii: crustacean (mostly copepod) first larval stage, a tracked group'),
  ('calcofi_phytoplankton:232',                     'Danasphaera indica: a real species, no WoRMS record')
) v(taxon_key, why);

CREATE TEMP TABLE tx AS
SELECT dataset_key, scientific_name, aphia_id, rank, common_name, taxon_key,
       min(source_order) AS source_order,
       CASE WHEN count(DISTINCT taxon_group) = 1 THEN any_value(taxon_group) END AS taxon_group,
       list(DISTINCT source_name ORDER BY source_name) FILTER (WHERE source_name IS NOT NULL) AS source_names
FROM (
  SELECT dt.dataset_key,
         coalesce(t.scientific_name, so.source_name, dt.ds_scientific_name,
                  array_to_string(list_transform(string_split(trim(dt.ds_common_name), ' '),
                                                 lambda w: upper(w[1]) || w[2:]), ' ')) AS scientific_name,
         CAST(t.worms_id AS VARCHAR) AS aphia_id, t.rank, t.common_name,
         CASE WHEN t.worms_id IS NULL THEN dt.taxon_key END AS taxon_key,
         so.source_order, tg.taxon_group, so.source_name
  FROM __TBL:dataset_taxon__ dt
  JOIN __TBL:taxon__ t USING (taxon_key)
  LEFT JOIN src_order so ON so.dataset_key = dt.dataset_key AND so.ds_taxa_code = dt.ds_taxa_code
  LEFT JOIN tgrp tg ON tg.dataset_key = dt.dataset_key AND tg.taxon_key = dt.taxon_key
  -- an authority-keyed taxon always lists; a dataset-local one only if allowlisted
  WHERE t.scientific_name IS NOT NULL
     OR dt.taxon_key IN (SELECT taxon_key FROM tx_local_show)
)
WHERE scientific_name IS NOT NULL
-- GROUP BY replaces the old SELECT DISTINCT over these same five columns (plus
-- taxon_key, NULL for every WoRMS-keyed row), so the row set is unchanged for
-- them; it only lets the aggregates span the provider rows a taxon fans out to
-- (see the DISTINCT note above)
GROUP BY dataset_key, scientific_name, aphia_id, rank, common_name, taxon_key;

-- harvested catalog (extras source) + crosswalks
CREATE TEMP TABLE hv AS
SELECT dataset_id AS portal_dataset_id, variable_name, display_name,
       keywords, science_concepts, source, description AS h_description
FROM read_json_auto('metadata/variables_harvested.json');

CREATE TEMP TABLE xv AS
SELECT portal_dataset_id, variable_name, db_provider_dataset, measurement_type_match
FROM read_csv_auto('metadata/crosswalk_variables.csv')
WHERE db_provider_dataset IS NOT NULL;

-- extras keyed to a measurement_type (via crosswalk): pick one harvested row
CREATE TEMP TABLE mt_extras AS
SELECT db_provider_dataset AS dataset_key, measurement_type_match AS measurement_type,
       any_value(h.keywords) AS keywords, any_value(h.science_concepts) AS science_concepts,
       any_value(h."source") AS src, any_value(h.h_description) AS h_description
FROM xv JOIN hv AS h USING (portal_dataset_id, variable_name)
WHERE measurement_type_match IS NOT NULL
GROUP BY 1,2;

-- extras keyed to a taxon (by scientific name, best-effort across harvested)
CREATE TEMP TABLE tx_extras AS
SELECT lower(coalesce(display_name, variable_name)) AS name_key,
       any_value(keywords) AS keywords, any_value(science_concepts) AS science_concepts,
       any_value("source") AS src
FROM hv GROUP BY 1;

COPY (
  -- measurement-type variables
  SELECT mt.dataset_key || '::' || mt.measurement_type AS variable_id,
         mt.dataset_key, mt.realm, 'measurement_type' AS variable_type,
         mt.measurement_type AS name, mt.measurement_type AS display_name,
         mt.units, coalesce(mt.description, e.h_description) AS description,
         mt.is_canonical, NULL AS aphia_id, NULL AS rank, NULL AS common_name,
         CAST(NULL AS INTEGER) AS source_order, CAST(NULL AS VARCHAR) AS taxon_group,
         CAST(NULL AS VARCHAR[]) AS source_names, CAST(NULL AS VARCHAR) AS taxon_key,
         e.keywords, e.science_concepts, e.src AS "source"
  FROM mt LEFT JOIN mt_extras e USING (dataset_key, measurement_type)
  UNION ALL BY NAME
  -- taxon variables
  SELECT tx.dataset_key || '::' || tx.scientific_name AS variable_id,
         tx.dataset_key, 'bio' AS realm, 'taxon' AS variable_type,
         tx.scientific_name AS name, coalesce(tx.common_name, tx.scientific_name) AS display_name,
         NULL AS units, NULL AS description, NULL AS is_canonical,
         tx.aphia_id, tx.rank, tx.common_name,
         tx.source_order, tx.taxon_group,
         CASE WHEN len(tx.source_names) > 0 THEN tx.source_names END AS source_names,
         tx.taxon_key,
         e.keywords, e.science_concepts, e.src AS "source"
  FROM tx LEFT JOIN tx_extras e ON lower(tx.scientific_name) = e.name_key
  ORDER BY dataset_key, variable_type, name
) TO 'public/data/variables.json' (FORMAT JSON, ARRAY true);
