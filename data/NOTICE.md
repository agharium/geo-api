# Dataset notice

This notice describes the derived geographical database in `data/geo.db`. It
does not change the license of the Geo API source code or any third-party
dependencies.

## Source and license

- **Dataset provider:** Countries States Cities Database
- **Upstream repository:** <https://github.com/dr5hn/countries-states-cities-database>
- **Upstream release:** `v3.2-export.6`
- **Source artifact:** `csv-cities.csv.gz`
- **Source artifact SHA-256:** `9f4a0c88590ba38a883cfc63e233eb63fd443041dfd790fcb485a6ddd5864dbc`
- **Database license:** Open Database License (ODbL) 1.0; see [LICENSE](./LICENSE).

The SHA-256 is calculated over the downloaded compressed source artifact. The
same value is recorded as `dataset_sha256` in the SQLite metadata.

The upstream attribution requested for this dataset is:

> Data by Countries States Cities Database
> <https://github.com/dr5hn/countries-states-cities-database> | ODbL v1.0

## Transformations

Geo API derives its SQLite catalog from the upstream CSV. The importer:

- Reads the `id`, `name`, `state_id`, `state_code`, `state_name`,
  `country_id`, `country_code`, `country_name`, and `timezone` columns.
- Trims surrounding whitespace and rejects invalid UTF-8, invalid or
  conflicting identifiers, duplicate city identifiers, broken references,
  and invalid IANA timezone names.
- Maps upstream states to the catalog's `regions` table. A city without a
  `state_id` has no region. Source identifiers, names, codes, and timezone
  values are retained after trimming.
- Adds separate normalized search-name fields for countries, regions, and
  cities by lowercasing, Unicode decomposition, removing combining marks, and
  collapsing whitespace. Original names are retained.
- Writes the countries, regions, cities, and metadata tables and their
  indexes. Metadata records the provider, release, compressed-source hash,
  generation time, importer version, and schema version.

The importer does not convert timezone values or provide coordinates,
postcodes, translations, or other fields absent from the imported CSV.

The imported CSV has no per-record license or attribution fields. ODbL
licenses the database rights; it does not necessarily grant rights in
individual contents or clear privacy, trademark, or other rights. See
sections 2.3-2.4 of [the ODbL](./LICENSE), and retain or satisfy any
independently applicable rights and notices.

## Public use and redistribution

When publicly using a Produced Work derived from this database, include an
attribution notice associated with the work and reasonably visible to its
users. For example:

> Contains information from Countries States Cities Database, made available
> under the Open Database License (ODbL) v1.0.
> Upstream: <https://github.com/dr5hn/countries-states-cities-database>
> License: <https://opendatacommons.org/licenses/odbl/1-0/>

This applies to public-facing outputs that contain or present data from the
catalog, including API-backed pages, maps, and reports. The upstream's
requested attribution is also: "Data by Countries States Cities Database"
with a link to the upstream repository and the ODbL version.

ODbL does not itself license a Produced Work. However, under sections 4.4(c)
and 4.6, publicly using a Produced Work from a Derivative Database also
triggers share-alike and database-access requirements for that underlying
Derivative Database. The database is licensed under ODbL 1.0, and the
README's commit-pinned download instructions make this machine-readable
database available. Read the complete license for all applicable terms.

The tracked SQLite database is available to download; the README documents
how to retrieve the exact database corresponding to a deployed build. When
redistributing the database, make this notice and a copy or link to the ODbL
available with the database or its accompanying documentation.

For future dataset updates, publish the updated `data/geo.db` and its matching
release and source SHA-256 in `data/NOTICE.md` in the same public commit.
Deploy that commit so the deployed build metadata points to the exact,
publicly downloadable database.
