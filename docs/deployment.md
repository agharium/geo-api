# Geo API deployment

Geo API runs as a native Linux AMD64 binary on the existing Debian VM. systemd starts the binary and opens the SQLite database from the same immutable release directory. The application listens on `127.0.0.1:8080`; the existing Cloudflare Tunnel handles external traffic.

## Production directory layout

```text
/opt/geo-api/
├── bin/
│   ├── activate-release.sh
│   └── rollback-release.sh
├── shared/
│   └── .env
├── releases/
│   ├── <commit-sha>/
│   │   ├── geo-api
│   │   ├── geo.db
│   │   └── SHA256SUMS
│   └── <previous-commit-sha>/
│       ├── geo-api
│       ├── geo.db
│       └── SHA256SUMS
├── state/
│   └── validated-releases  # root-only list of the current and previous successful commits
└── current -> releases/<active-commit-sha>
```

Additional root-owned deployment tooling is installed at `/opt/geo-api/bin/rollback-release.sh`, `/usr/local/lib/geo-api/health-check.py`, and `/etc/systemd/system/geo-api.service`. Uploads are staged under `/var/lib/geo-api-deploy/incoming`; they are not production releases.

## Initial VM provisioning

An authorized administrator installs and reviews the deployment scripts from a trusted checkout. This does not connect to or modify the VM automatically:

```bash
sudo bash deploy/install-geo-api-vm.sh
```

Provisioning requires the standard Debian Python 3 runtime for safe archive/health checks and `visudo` for sudoers validation. It creates the `geo-api` runtime user and `geo-api-deploy` deployment group, creates root-owned release, state, and tooling directories, installs the service and restricted sudoers rule, validates that rule with `visudo -cf`, reloads systemd, and enables (but does not start) the service. It does not install Go, Git, Docker, or another background service.

Use a dedicated Geo SSH account and key rather than reusing WhatsApp credentials. If the account does not already exist, an administrator can create `geo-api-deploy` as follows:

```bash
sudo useradd --create-home --shell /bin/bash geo-api-deploy
sudo usermod -aG geo-api-deploy geo-api-deploy
sudo install -d -o geo-api-deploy -g geo-api-deploy -m 0700 /home/geo-api-deploy/.ssh
sudoedit /home/geo-api-deploy/.ssh/authorized_keys
sudo chown geo-api-deploy:geo-api-deploy /home/geo-api-deploy/.ssh/authorized_keys
sudo chmod 0600 /home/geo-api-deploy/.ssh/authorized_keys
```

Install only the Geo-specific public key in `authorized_keys`. If an approved dedicated account already exists, add it to the upload group instead:

```bash
sudo usermod -aG geo-api-deploy <authorized-deployment-account>
```

Group membership takes effect in a new login session. Set `GEO_DEPLOY_SSH_USER` to that account.

Provisioning creates `/opt/geo-api/shared/.env` with restrictive permissions if it is missing. If it already exists, provisioning preserves its contents and enforces the expected owner and mode.

For initial secret provisioning, edit the file using the approved secret-management process:

```bash
sudoedit /opt/geo-api/shared/.env
```

Set production values; provision a real key through an approved secret-management process, never by copying this documentation:

```dotenv
GEO_HOST=127.0.0.1
PORT=8080
GEO_BASE_PATH=/geo
GEO_ENV=production
GEO_DATABASE_PATH=/opt/geo-api/current/geo.db
LOG_LEVEL=info
GEO_TRUST_PROXY_HEADERS=true
GEO_INTERNAL_API_KEY=<PROVISION_A_REAL_SECRET>
GEO_TRUSTED_API_KEYS=
```

Confirm ownership and modes:

```bash
sudo chown root:geo-api /opt/geo-api/shared/.env
sudo chmod 0640 /opt/geo-api/shared/.env
sudo stat -c '%U:%G %a %n' /opt/geo-api /opt/geo-api/releases /opt/geo-api/shared /opt/geo-api/shared/.env
```

The deployment script verifies the complete distribution. CI and the workflow validate the catalog's SQLite integrity before release packaging; archive checksums then protect the catalog through transfer and activation. Initially the workflow's versioned catalog artifact is the installation source; do not make a separate writable catalog under `shared/`. After enabling and approving the protected GitHub `production` environment, run `Production deployment` manually to install the first complete release.

For later production configuration changes, use `sudoedit /opt/geo-api/shared/.env`; do not recreate or truncate this file. Keep its ownership as `root:geo-api` and mode `0640`.

The initial deployment has no rollback target. If its activation, service restart, or local health checks fail, the service is stopped, `current` is removed only after a successful stop, and the script reports explicitly that no previous release was available. Investigate before retrying.

## Immutable releases and rollback behavior

The workflow builds the Linux AMD64 binary with `CGO_ENABLED=0`, strictly inspects the catalog, and uploads a checksum-manifest archive. The root-owned deployment entrypoint:

1. Acquires an exclusive host-wide lock shared with manual activations and cleanup.
2. Checks the strict 40-character lowercase commit-ID allowlist and uploaded archive.
3. Extracts only the three expected regular files into a private, securely created directory. It rejects symlinks, traversal, extra members, oversized archives, and invalid manifests/checksums.
4. Publishes the fully validated, root-owned release without modifying an existing release.
5. Stops `geo-api.service` successfully before atomically switching `current` using a temporary symlink and same-filesystem rename.
6. Restarts and checks the new systemd process, build Git commit, dataset metadata, and a representative authenticated country search.
7. Atomically records the release as successfully validated only after all local checks pass. The root-owned `/opt/geo-api/state/validated-releases` file lists at most the current and previous successful releases; only listed releases may be rollback targets. Release artifact directories themselves remain unchanged after publication.
8. On activation, restart, or local health failure, stops the candidate service before restoring the most recent validated release, then restarts and validates it. Rollback failures are explicitly reported; an unvalidated candidate is never used as a rollback target.
9. After successful activation, retains the active release and most recent other validated release, and removes older inactive or failed releases.

Repeat deployments of a commit are idempotent: the existing immutable artifacts must have exactly the same checksums as the new archive. A release identifier can never overwrite a release containing different artifacts.

The service is stopped successfully before each automatic or manual symlink switch, so no running process can resolve a mixed binary/database pair. The executable and database resolve from one immutable release, and the application never writes to the database. systemd uses:

```text
ExecStart=/opt/geo-api/current/geo-api
GEO_DATABASE_PATH=/opt/geo-api/current/geo.db
```

Inspect deployment results and service logs:

```bash
sudo readlink /opt/geo-api/current
sudo systemctl status geo-api.service --no-pager
sudo journalctl -u geo-api.service -n 100 --no-pager
```

Rollback is normally automatic for failed deployments. To intentionally activate the retained prior successfully validated release, invoke the root-owned, lock-protected rollback entrypoint:

```bash
sudo /opt/geo-api/bin/rollback-release.sh
sudo readlink /opt/geo-api/current
sudo systemctl status geo-api.service --no-pager
```

The script selects only a release listed in the root-owned validated-release state, verifies its immutable artifacts, stops the service, and atomically replaces `current`. It then restarts and checks service status and health. If the switch or health validation fails, it stops the candidate before restoring and validating the originally active target. The deployment account may invoke this one specific rollback operation through its sudoers rule. Do not copy binaries or databases over the active release.

## Filesystem permissions and sudo

- Release directories, files, deployment state, service configuration, and privileged deployment scripts are owned by root. Release directories are not writable by the runtime user and are not modified after publication.
- `/opt/geo-api/state` is root-only; its atomically updated `validated-releases` file records no more than the active and previous successful commit IDs. Failed releases never enter this state and cannot be selected for rollback.
- The runtime identity is `geo-api`. It can read/traverse its binary, database, and environment file, but cannot modify them or replace `/opt/geo-api/current`.
- `/opt/geo-api/shared/.env` is `root:geo-api` mode `0640`; the parent is `root:geo-api` mode `0750`.
- `/var/lib/geo-api-deploy/incoming` is `root:geo-api-deploy` mode `0730`, allowing authorized upload-group members to create named uploads without listing or changing production releases.
- `geo-api-deploy.sudoers` grants members of `geo-api-deploy` permission only for the two fixed, root-owned `/opt/geo-api/bin/` activation and rollback scripts. The activation entrypoint validates every release argument. Neither rule grants unrestricted root shells, `bash`, `cp`, `install`, or `systemctl`.
- Provision the sudoers entry only through the trusted administrator setup, then validate it with `sudo visudo -cf /etc/sudoers.d/geo-api-deploy` and review `sudo -l -U <authorized-deployment-account>`.
- Permission to deploy arbitrary application binaries inherently grants control over the application runtime, even though deployment users cannot directly edit privileged scripts or runtime configuration.

The deployment entrypoint uses a host lock, securely created in-tree staging directories, strict archive limits, and exit cleanup traps. Successful workflow uploads are removed by both the privileged entrypoint and the SSH wrapper. The active release and rollback target are never removed by retention cleanup.

## GitHub Actions configuration

The deployment workflow is manual-only (`workflow_dispatch`), restricted to `main`, gated by `GEO_DEPLOY_ENABLED=true`, serialized with a concurrency lock, and protected by the GitHub Actions environment named `production`. Configure required reviewers and deployment branch restrictions on that environment in GitHub before granting it secrets. Its actions are pinned to immutable commit SHAs. The pull-request CI workflow never receives production deployment secrets.

Set these GitHub **environment secrets** on the protected `production` environment:

| Secret | Purpose |
|---|---|
| `GEO_DEPLOY_SSH_HOST` | Existing Cloudflare Tunnel SSH hostname, confirmed by the owner (expected: `ssh.agharium.dev`) |
| `GEO_DEPLOY_SSH_USER` | Geo-specific SSH account, added to `geo-api-deploy` |
| `GEO_DEPLOY_SSH_PRIVATE_KEY` | Geo-specific private SSH key for that account |
| `GEO_DEPLOY_SSH_KNOWN_HOSTS` | Out-of-band verified `ssh-ed25519` host-key entry for the exact hostname |
| `GEO_TUNNEL_SERVICE_TOKEN_ID` | Dedicated Geo Cloudflare Access service-token client ID authorized for the SSH application |
| `GEO_TUNNEL_SERVICE_TOKEN_SECRET` | Dedicated Geo Cloudflare Access service-token client secret |
| `GEO_SMOKE_API_KEY` | Optional key for authenticated external smoke testing |

Set this **repository variable**:

| Variable | Purpose |
|---|---|
| `GEO_DEPLOY_ENABLED` | Must explicitly be `true` to enable manual deployment |

Optional **production environment variable**:

| Variable | Purpose |
|---|---|
| `GEO_EXTERNAL_API_BASE_URL` | Complete API base URL, including `/geo`, for example `https://api.agharium.dev/geo`; the workflow appends `/health`, `/version`, and API paths, not another `/geo` |

Keep the Geo SSH key and Cloudflare Access service token independent from WhatsApp credentials. The workflow maps the Geo-scoped secrets to the `TUNNEL_SERVICE_TOKEN_ID` and `TUNNEL_SERVICE_TOKEN_SECRET` environment variables expected by cloudflared. Restrict the SSH key to the Geo deployment account. Verify the host-key entry out of band and keep `StrictHostKeyChecking=yes`. The workflow installs `cloudflared` 2026.5.1 on the ephemeral runner and verifies its published SHA-256 before use; keep this version pinned until a newer client is verified to preserve service-token authentication for Access SSH. The VM's existing tunnel connector is not changed. The service-token values are exposed only to the transfer/activation step and are never echoed.

### Cloudflare Access SSH prerequisites

The workflow connects through the existing `ssh.agharium.dev` Cloudflare Tunnel route using `ProxyCommand cloudflared access ssh --hostname %h`; it does not attempt direct runner-to-VM SSH. This reuses the established Cloudflare Access SSH topology and requires no additional public SSH port.

Before enabling deployment, the owner must verify the existing tunnel route for `ssh.agharium.dev`, an Access self-hosted application for that hostname, and a matching Service Auth policy that permits the dedicated Geo service token. Confirm that GitHub-hosted runners can authenticate using the already approved service-token configuration with cloudflared 2026.5.1. The SSH public key must belong to the separate Geo deployment account, and `GEO_DEPLOY_SSH_KNOWN_HOSTS` must contain the independently verified `sshd` host key. The workflow retains strict SSH host-key checking.

The neighboring WhatsApp workflow uses the same service-token environment names and cloudflared 2026.5.1 checksum-verified installation. Its account key, host-key secret, and application deployment permissions are not reused. The repository does not verify the live Tunnel route or Access policy; owner verification of those existing production settings remains a prerequisite. Do not modify Cloudflare or open SSH publicly as part of this deployment.

## Local and external health checks

After each activation, the root-owned local checker has bounded retries and short request timeouts. It verifies:

- The local systemd service is active.
- `/geo/health` reports a healthy response.
- `/geo/version` reports the expected deployed Git commit.
- `/geo/v1/version` contains dataset version and schema metadata.
- A representative country search returns Brazil. If an internal API key is configured, the request authenticates with that key read from the protected `.env` file.

The workflow runs a separate, best-effort external smoke test only after local deployment and rollback protection complete. An external DNS, Cloudflare, or network outage does not roll back a healthy local release; its smoke-test step is allowed to fail independently.

Diagnose local process/service failures first:

```bash
sudo systemctl status geo-api.service --no-pager
sudo journalctl -u geo-api.service -n 100 --no-pager
curl --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/geo/health
curl --connect-timeout 2 --max-time 5 http://127.0.0.1:8080/geo/version
```

Only after local checks pass, investigate external Cloudflare routing and DNS.

## Cloudflare Tunnel

Add this route manually to the existing `agharium-api` tunnel, preserving WhatsApp, SSH, and all other routes:

| Field | Value |
|---|---|
| Hostname | `api.agharium.dev` |
| Path | `^/geo(/.*)?$` |
| Origin | `http://localhost:8080` |

Cloudflare forwards the original `/geo` path. The Geo API itself uses `GEO_BASE_PATH=/geo`. Do not modify the live Tunnel configuration through the repository.

## Trusted proxy and IP rate limits

`GEO_TRUST_PROXY_HEADERS` defaults to `false`. When enabled, the application honors `CF-Connecting-IP` only if the immediate HTTP peer is loopback, and ignores `X-Forwarded-For` entirely. With the local `cloudflared` connector proxying to `localhost:8080`, the immediate peer is expected to be loopback. Missing or invalid Cloudflare client-IP headers fall back to the immediate peer.

The localhost trust boundary is not cryptographic: any process that can connect locally to port 8080 can also forge `CF-Connecting-IP`. Keep the listener bound to loopback, control local machine access, and do not enable this setting if requests can reach it from untrusted network peers. Do not widen trusted peers without a separately reviewed proxy trust design.

## VM resource and service settings

The unit uses filesystem and privilege hardening and does not set an aggressive `MemoryMax`. Observe memory use alongside WhatsApp and Cloudflare services before selecting any additional memory limit. The service requires no Docker, Go compiler, Git installation, or additional VM service.
