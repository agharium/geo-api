# Geo API

Geo API is a read-only REST service for countries, regions, cities, timezones, and dataset metadata. It uses an immutable SQLite catalog and a pure-Go implementation with no runtime database writes.

Production URL: `https://api.agharium.dev/geo`

## Features

- Countries, regions, and cities with stable identifiers
- Normalized search and bounded pagination
- API-key authentication with public, trusted, and internal tiers
- In-memory per-process rate limiting
- Configurable host, port, environment, proxy trust, and HTTP base path
- Read-only SQLite catalog with integrity and metadata validation
- Dataset download, import, update, inspection, and release tooling

## Technology

- Go
- `modernc.org/sqlite` (pure Go, supports `CGO_ENABLED=0`)
- Linux AMD64 systemd deployment
- GitHub Actions for CI and SSH-based deployment

## Local development

```bash
cp .env.example .env
make tidy
make test
make run
```

The API listens on `GEO_HOST:GEO_PORT` (`127.0.0.1:8080` by default). Set `GEO_BASE_PATH=/geo` to test the production path locally.

```bash
GEO_BASE_PATH=/geo make run
curl http://127.0.0.1:8080/geo/health
curl 'http://127.0.0.1:8080/geo/v1/cities/search?q=tramandai'
```

## Environment

| Variable | Default | Description |
|---|---:|---|
| `GEO_HOST` | `127.0.0.1` | HTTP listen host |
| `PORT` | `8080` | HTTP listen port |
| `GEO_BASE_PATH` | empty | Optional route prefix, for example `/geo` |
| `GEO_ENV` | `development` | `development`, `staging`, `test`, or `production` |
| `GEO_DATABASE_PATH` | `./data/geo.db` | SQLite catalog path |
| `LOG_LEVEL` | `info` | `debug`, `info`, `warn`, or `error` |
| `GEO_TRUST_PROXY_HEADERS` | `false` | Trust `CF-Connecting-IP` from an immediate loopback peer only; `X-Forwarded-For` is ignored |
| `GEO_INTERNAL_API_KEY` | empty | Internal tier API key |
| `GEO_TRUSTED_API_KEYS` | empty | Comma-separated trusted tier keys |

Additional HTTP timeout and rate-limit variables are documented in the source configuration and `.env.example`.

`GEO_BASE_PATH` is normalized without trailing slashes or duplicate separators. A prefixed server will not expose unprefixed routes.

## Authentication and rate limits

Use `Authorization: Bearer <key>` or `X-API-Key: <key>`. `/health`, `/version`, and `/v1/version` remain excluded from authentication and rate limiting.

| Tier | Default limit |
|---|---:|
| Public / anonymous | 60 requests/minute, burst 15 |
| Trusted | 300 requests/minute, burst 60 |
| Internal | 10000 requests/minute, burst 500 |

The limiter is per running process. `GEO_TRUST_PROXY_HEADERS` defaults to `false`. If enabled, only the Cloudflare-managed client IP header is accepted from a loopback peer; `X-Forwarded-For` is ignored. The Cloudflare Tunnel's local origin connection is expected to arrive from loopback, but other local processes could also forge that header.

Never place real keys in source files, logs, or Git. Production keys belong in `/opt/geo-api/shared/.env` or deployment secrets.

## API

| Method | Path |
|---|---|
| GET | `/health` |
| GET | `/version` |
| GET | `/v1/version` |
| GET | `/v1/countries` |
| GET | `/v1/countries/{code-or-id}` |
| GET | `/v1/countries/{code-or-id}/regions` |
| GET | `/v1/countries/search?q=<query>&limit=<1-100>` |
| GET | `/v1/regions/{id}` |
| GET | `/v1/regions/{id}/cities` |
| GET | `/v1/regions/search?q=<query>&limit=<1-100>` |
| GET | `/v1/cities/{id}` |
| GET | `/v1/cities/search?q=<query>&limit=<1-100>` |

With `GEO_BASE_PATH=/geo`, prefix every route above with `/geo`.

Example:

```bash
curl -H "X-API-Key: ${GEO_API_KEY}" \
  'https://api.agharium.dev/geo/v1/cities/search?q=sao%20paulo&limit=10'
```

## Database and dataset

The tracked [`data/geo.db`](./data/geo.db) is a derived SQLite database based
on [`dr5hn/countries-states-cities-database`](https://github.com/dr5hn/countries-states-cities-database),
release `v3.2-export.6`. The source artifact is `csv-cities.csv.gz`, with
SHA-256
`9f4a0c88590ba38a883cfc63e233eb63fd443041dfd790fcb485a6ddd5864dbc`.

The database is licensed under ODbL 1.0. Read the complete
[dataset license](./data/LICENSE) and
[dataset notice](./data/NOTICE.md) for provenance, transformations,
attribution, and redistribution obligations. The catalog metadata and
`/v1/version` identify the provider, release, source hash, and generation
details, but do not include a license or download URL; those details are
documented here and in the notice. The database schema, metadata, and API
contract are unchanged.

Current data endpoints also return catalog records without an associated
attribution notice. Downstream users must add the notice when required for
their public use. Whether the API itself needs an output-associated notice
remains an additional compliance review; response behavior is unchanged here
to preserve the existing API contract.

The database is freely downloadable from the public repository:
[download the current main-branch database](https://raw.githubusercontent.com/agharium/geo-api/main/data/geo.db).
To download the database matching the deployed build, use its `gitCommit`
from the unauthenticated `/version` endpoint:

```bash
API_BASE=https://api.agharium.dev/geo
GIT_COMMIT="$(curl -fsS "$API_BASE/version" |
  jq -er '.gitCommit | select(test("^[0-9a-f]{40}$"))')"
curl -fL \
  "https://raw.githubusercontent.com/agharium/geo-api/${GIT_COMMIT}/data/geo.db" \
  -o geo.db
```

Keep the deployed commit publicly available so this commit-pinned database
URL remains usable. Provide the [ODbL license](./data/LICENSE) and
[dataset notice](./data/NOTICE.md) with database redistributions.

If you publicly use outputs derived from the dataset, include the required
upstream attribution with those outputs. Public use of a Produced Work from
a Derivative Database also triggers ODbL's share-alike and database-access
requirements for that database; this does not itself license the Produced
Work. The notice contains an example attribution and links to the full terms.

For future dataset updates, publish the updated `data/geo.db` and its
matching upstream release and compressed-source SHA-256 in
[`data/NOTICE.md`](./data/NOTICE.md) in the same public commit. Deploy that
commit so its database remains available through the commit-pinned download
URL.

```bash
make inspect DATABASE=./data/geo.db
make inspect-json DATABASE=./data/geo.db
make download
make update DATABASE=./data/geo.db
```

Generate a catalog from an extracted CSV:

```bash
make import INPUT=./data/cities.csv OUTPUT=./data/geo.db \
  DATASET_VERSION=<release-version> DATASET_SHA256=<source-asset-sha256>
make inspect DATABASE=./data/geo.db
```

The application opens SQLite in read-only mode and never repairs or writes the catalog.

## Testing

```bash
make fmt
make vet
make test
go test -race ./...
```

For a production Linux AMD64 binary:

```bash
CGO_ENABLED=0 GOOS=linux GOARCH=amd64 \
  go build -trimpath -ldflags="-s -w \
  -X github.com/agharium/geo-api/internal/buildinfo.Version=<version> \
  -X github.com/agharium/geo-api/internal/buildinfo.GitCommit=<commit> \
  -X github.com/agharium/geo-api/internal/buildinfo.BuildDate=<utc-date>" \
  -o dist/geo-api ./cmd/api
```

Validate the catalog with `go run ./cmd/inspect --database ./data/geo.db --strict`.

## Production deployment

See [deployment documentation](docs/deployment.md). The VM uses a dedicated `geo-api` user, `/opt/geo-api`, a systemd unit, a precompiled CGO-disabled binary, and a separately staged SQLite catalog.

The runtime listens only at `127.0.0.1:8080`. External traffic is handled by the existing Cloudflare Tunnel and must not expose a second public listener.

## Cloudflare Tunnel

Add this route manually to the existing `agharium-api` tunnel, preserving WhatsApp and other routes:

| Field | Value |
|---|---|
| Hostname | `api.agharium.dev` |
| Path | `^/geo(/.*)?$` |
| Service | `http://localhost:8080` |

Validate:

```bash
curl -fsS http://127.0.0.1:8080/geo/health
curl -fsS https://api.agharium.dev/geo/health
```

Do not run a live tunnel change through this repository.

## Rollback

Deployment retains the active and previous working releases under `/opt/geo-api/releases`. Failed activation, restart, or local health checks automatically restore and validate the previous release. An authorized deployment account can request an intentional rollback; the root-owned helper selects and validates the previous immutable release:

```bash
sudo /opt/geo-api/bin/rollback-release.sh
sudo readlink /opt/geo-api/current
sudo systemctl status geo-api.service --no-pager
```

## Security and licenses

- Keep `.env` files out of Git.
- Production secrets must be provisioned out of band.
- Application logs never contain API keys.
- The catalog is read-only to the service.
- Forwarded IP headers are trusted only behind the controlled proxy topology.
- Do not enable an aggressive systemd memory limit without VM measurements.
- Original Geo API source code is licensed under the MIT License in
  [`LICENSE`](./LICENSE).
- The derived geographical database is licensed under ODbL 1.0; the MIT
  license does not apply to the database or other upstream data.
- Third-party dependencies retain their respective licenses; the MIT license
  does not relicense those dependencies.
