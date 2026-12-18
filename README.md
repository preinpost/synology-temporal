# synology-temporal

[한국어](README.ko.md)

> **Unofficial community package, not affiliated with Temporal Technologies, Litestream, or Synology.**
> It is not provided or supported by Synology, SynoCommunity, Temporal Technologies, or Litestream.

An **unofficial** DSM package (SPK) to run [Temporal](https://temporal.io/) (durable execution platform: `temporal-server`, Web UI `ui-server`, `temporal` CLI, `tdbg`, `temporal-sql-tool`, and optional `litestream` SQLite streaming backup) natively on Synology DSM 7.1 or later — with **zero Docker** and **zero cross-compilation**.

- All upstream binaries are **unmodified official `CGO_ENABLED=0` static Linux binaries** downloaded from upstream GitHub Releases and verified against `cross/*/digests` (SHA1/SHA256/MD5).
- Packaging uses the [spksrc](https://github.com/SynoCommunity/spksrc) framework (pinned git submodule + overlay copy strategy, modeled on [synology-rustfs](https://github.com/preinpost/synology-rustfs)).
- Upstream license files are shipped in the SPK under `/var/packages/temporal/target/share/doc/temporal/` (`LICENSE`, `LICENSE-ui-server`, `LICENSE-cli`, `LICENSE-litestream`).

| Component | Version | License | Installed binaries |
|---|---|---|---|
| [temporalio/temporal](https://github.com/temporalio/temporal) | 1.33.0 | MIT | `temporal-server`, `temporal-sql-tool`, `tdbg` |
| [temporalio/ui-server](https://github.com/temporalio/ui-server) | 2.61.0 | MIT | `ui-server` |
| [temporalio/cli](https://github.com/temporalio/cli) | 1.11.0 | MIT | `temporal` |
| [benbjohnson/litestream](https://github.com/benbjohnson/litestream) | 0.5.21 | Apache-2.0 | `litestream` |

| Item | Value |
|---|---|
| Minimum DSM | 7.1 (`os_min_ver="7.1-42661"`) |
| Architectures | `x64` (Intel/AMD 64-bit), `aarch64` (ARMv8: rtd1296, rtd1619b, armada37xx) |
| Service account | `sc-temporal` (DSM 7 package user) |
| CLI symlinks (`/usr/local/bin`) | `temporal`, `tdbg`, `temporal-sql-tool`, `litestream`, `temporal-litestream-test` |

## Architecture

A single POSIX supervisor (`bin/temporal-launcher.sh`, started by DSM under `sc-temporal`) manages the stack cleanly:

1. **Upgrade-safe SQLite migrations**: runs `temporal-sql-tool --plugin sqlite` against two separate WAL-mode SQLite databases inside the wizard-selected shared folder (`${SHARE_PATH}`):
   - `${SHARE_PATH}/temporal.db` (execution / default store)
   - `${SHARE_PATH}/temporal_visibility.db` (visibility store)
   - On first boot, initializes both databases using the exact upstream `schema/sqlite/v3/` schema files shipped in `share/temporal/schema/sqlite/v3/` and records the schema version in `schema_version`.
   - On every restart or Temporal upgrade, runs `temporal-sql-tool update-schema` idempotently against `versioned/` migrations rather than relying on `connectAttributes.setup: true` (which does not apply versioned migrations).
2. **Runtime configuration generation**: renders `${SYNOPKG_PKGVAR}/run/temporal.yaml` and `ui-server.yaml` from `${SYNOPKG_PKGVAR}/environment-variables` and `SHARE_PATH` (or uses user-supplied `TEMPORAL_CUSTOM_CONFIG` / `TEMPORAL_UI_CUSTOM_CONFIG`).
   - Frontend binds to `0.0.0.0` (gRPC `7233`, HTTP `7243`), while internal single-node services (`matching`, `history`, `worker`, membership) stay bound to `127.0.0.1`.
3. **Default namespace bootstrap**: starts `temporal-server`, waits for gRPC readiness (`temporal operator cluster health`), and ensures the `default` namespace exists (`TEMPORAL_DEFAULT_NAMESPACE_RETENTION=72h`, idempotent on restart).
4. **Web UI**: starts `ui-server` on `0.0.0.0:8233` pointing to `127.0.0.1:7233`.
5. **Optional Litestream replication**: if `LITESTREAM_ENABLED=true`, launches `litestream replicate` in an isolated subshell that loads S3 credentials from `${SYNOPKG_PKGVAR}/litestream.env` (or mode `600` key files) so secrets are never exposed to `temporal-server` or `ui-server`.
6. **Supervision & graceful shutdown**: if any managed child exits unexpectedly, the remaining children are stopped cleanly and the launcher exits non-zero so DSM marks the package stopped. On `SIGTERM`/`SIGINT`, processes shut down in reverse order: `ui-server` → `temporal-server` → `litestream` (allowing a clean final WAL flush).

## Installation (manual install)

> ⚠️ **Trust level warning**
> This SPK does not come from the Synology Package Center repository and is not signed. Only install it if you have reviewed the sources in this repository (`spk/temporal/src/service-setup.sh`, `spk/temporal/src/temporal-launcher.sh`, wizards) or built the SPK yourself. The service runs as `sc-temporal`, not as root.

1. Check your NAS architecture via Control Panel → Info Center or `uname -m` over SSH (`x86_64` → `x64`, `aarch64` → `aarch64`).
2. Download the matching SPK from the [Releases page](https://github.com/preinpost/synology-temporal/releases) (or `dist/` if built locally):
   - `temporal_x64-7.1_<ver>-<rev>.spk`
   - `temporal_aarch64-7.1_<ver>-<rev>.spk`
   - Verify before installing (see [Verifying a download](#verifying-a-download)).
3. In DSM **Package Center → Manual Install**, select the SPK.
4. In the install wizard:
   - Choose the **Data shared folder** (default `temporal`).
     - If the shared folder does not exist, DSM creates it on the installation volume and grants `sc-temporal` read/write access.
     - To use another volume, create the shared folder in Control Panel first and enter its name.
     - The wizard share (`SHARE_PATH` in `/var/packages/temporal/etc/installer-variables`) is the sole source of the SQLite data directory.
   - Optionally check **Enable Litestream continuous S3 backup (optional)** to configure continuous SQLite replication to an S3-compatible store (such as local Synology RustFS, Cloudflare R2, or AWS S3) directly in Step 2 of the wizard. Leave it unchecked to skip Step 2 cleanly.
5. After installation, click **Temporal** in the DSM main menu or open `http://<NAS>:8233/`.

## Ports

| Port | Purpose | Setting |
|---|---|---|
| `7233/tcp` | Temporal gRPC Frontend | `TEMPORAL_GRPC_PORT=7233` |
| `7243/tcp` | Temporal HTTP API | `TEMPORAL_HTTP_PORT=7243` |
| `8233/tcp` | Temporal Web UI | `TEMPORAL_UI_PORT=8233` |

All three ports are registered in the DSM firewall service list (`spk/temporal/src/temporal.sc`).

Quick verification over SSH or from your workstation:

```sh
temporal operator cluster health --address <NAS>:7233
temporal operator namespace list --address <NAS>:7233
curl -s http://<NAS>:7243/api/v1/namespaces/default
```

## Configuration

User settings live in `/var/packages/temporal/var/environment-variables` (`KEY=VALUE`, one per line, no shell expansion). Restart the package after editing.

Key defaults:

```sh
TEMPORAL_BIND_IP=0.0.0.0
TEMPORAL_GRPC_PORT=7233
TEMPORAL_HTTP_PORT=7243
TEMPORAL_INTERNAL_IP=127.0.0.1
TEMPORAL_UI_BIND_IP=0.0.0.0
TEMPORAL_UI_PORT=8233
TEMPORAL_LOG_LEVEL=info
TEMPORAL_SQLITE_SYNCHRONOUS=2
TEMPORAL_SQLITE_BUSY_TIMEOUT=10000
TEMPORAL_SQLITE_CACHE=private
TEMPORAL_SQLITE_MAX_CONNS=1
TEMPORAL_SQLITE_MAX_IDLE_CONNS=1
TEMPORAL_HISTORY_SHARDS=1
TEMPORAL_DEFAULT_NAMESPACE=default
TEMPORAL_DEFAULT_NAMESPACE_RETENTION=72h
LITESTREAM_ENABLED=false
```

- **Dynamic config**: `/var/packages/temporal/var/dynamicconfig.yaml` (polled every 10s without restart).
- **Custom YAML override**: set `TEMPORAL_CUSTOM_CONFIG` or `TEMPORAL_UI_CUSTOM_CONFIG` in `environment-variables` to take full control over `temporal.yaml` or `ui-server.yaml`.
- **Do not change `TEMPORAL_HISTORY_SHARDS`** after `temporal.db` is initialized.
- **Permissions after reinstall**: if you reinstall the package and `sc-temporal` gets a new UID, `service-setup.sh` detects unwritable data folders and logs an `ERROR:` with exact recovery instructions (Control Panel → Shared Folder → Permissions → `sc-temporal` Read/Write → Apply to sub-folders and files).
- **Logs**:
  - Service log: `/var/packages/temporal/var/temporal.log`
  - Installer log: `/var/log/packages/temporal.log`

## Optional Litestream Continuous Backup (S3 / R2 / Synology RustFS)

Litestream (`litestream` v0.5.21) is bundled and **disabled by default** (`LITESTREAM_ENABLED=false`).

### Option 1: Configure via the DSM Install / Upgrade Wizard (recommended)

You can enable, update, or disable Litestream S3 backup directly during installation or anytime later via the **upgrade wizard** (reinstall the same SPK in Package Center → Manual Install):

1. On Step 1 (**Temporal configuration**), check **Enable Litestream continuous S3 backup (optional)**.
2. On Step 2 (**Litestream S3 backup**), enter your S3 settings:

| Field | Local Synology RustFS (`synology-rustfs`) | Cloudflare R2 | AWS S3 |
|---|---|---|---|
| **S3 Endpoint URL** | `http://127.0.0.1:9200` | `https://<account>.r2.cloudflarestorage.com` | *(leave empty)* |
| **S3 Bucket name** | `temporal-backup` *(must exist)* | `my-temporal-backups` | `my-temporal-backups` |
| **Path prefix** | `temporal` *(or empty)* | `temporal` | `temporal` |
| **S3 Region** | `us-east-1` | `auto` | `us-east-1` *(your region)* |
| **Path-style S3 URLs** | Checked (`true`) | Checked (`true`, recommended) | Unchecked (`false`) |
| **S3 Access Key ID / Secret** | Your RustFS credentials | Your R2 API token keys | Your IAM keys |
| **Test S3 connection during installation** | Checked (`true`, default) | Checked (`true`, default) | Checked (`true`, default) |

- The wizard generates `/var/packages/temporal/var/litestream.yml` for both `${SHARE_PATH}/temporal.db` and `${SHARE_PATH}/temporal_visibility.db`, updates `LITESTREAM_ENABLED=true` in `environment-variables`, and stores non-secret S3 fields in `litestream-wizard.conf` to pre-fill future upgrades.
- Credentials are written to mode `600` files (`/var/packages/temporal/var/litestream_access_key` and `litestream_secret_key`, readable only by `sc-temporal`) and are **never** written to `litestream.yml`, `installer-variables`, or `environment-variables`.
- When **Test S3 connection during installation** is checked (default), the installer validates `litestream.yml` and performs a live S3 check (`ListObjectsV2`, compatible with Cloudflare R2, RustFS, MinIO, and AWS S3) before completing installation. If S3 is unreachable or the bucket/credentials are invalid, Package Center displays the exact S3 error (with credentials redacted) and aborts cleanly. Uncheck this option to skip the check when installing offline.
- On upgrades, leave the credential fields blank to keep existing keys. Unchecking **Enable Litestream** sets `LITESTREAM_ENABLED=false` while preserving `litestream.yml` and your key files so you can re-enable later without re-entering credentials.

#### Testing S3 connectivity anytime via SSH

You can test your Litestream config and live S3 connectivity at any time using the bundled `temporal-litestream-test` CLI command:

```sh
sudo -u sc-temporal temporal-litestream-test
```

Options: `--config <path>` (custom `litestream.yml`), `--timeout <sec>` (per-database network timeout, default `25`), `--quiet` (errors only). It automatically loads `SHARE_PATH` from `installer-variables`, reads `litestream.env` and mode `600` key files in an isolated subshell (matching `temporal-launcher.sh`), validates YAML syntax, and verifies live replica access for each configured database without printing secrets.

### Option 2: Manual / Advanced `litestream.yml` Setup

For non-S3 replicas (such as local NAS folder replication) or custom Litestream options, edit `/var/packages/temporal/var/litestream.yml` manually (remove the `# Managed by Synology Temporal wizard` header if present).

1. Create a bucket (e.g. `temporal-backup`) in RustFS (or AWS S3 / Cloudflare R2).
2. Store credentials in `/var/packages/temporal/var/litestream.env` with mode `600` owned by `sc-temporal` (never put secrets directly in `litestream.yml` or `environment-variables`):
   ```sh
   sudo install -o sc-temporal -g synocommunity -m 600 /dev/null /var/packages/temporal/var/litestream.env
   sudo tee /var/packages/temporal/var/litestream.env >/dev/null <<'EOF'
   LITESTREAM_ACCESS_KEY_ID=<your-access-key>
   LITESTREAM_SECRET_ACCESS_KEY=<your-secret-key>
   EOF
   ```
   *(Note: if wizard-managed `litestream_access_key` / `litestream_secret_key` files exist and are non-empty, they take precedence over `LITESTREAM_ACCESS_KEY_ID` / `LITESTREAM_SECRET_ACCESS_KEY` in `litestream.env`, while any other variables in `litestream.env` such as `HTTPS_PROXY` are still loaded.)*
3. Edit `/var/packages/temporal/var/litestream.yml` and uncomment the replica blocks for both `${SHARE_PATH}/temporal.db` and `${SHARE_PATH}/temporal_visibility.db`:
   ```yaml
   dbs:
     - path: ${SHARE_PATH}/temporal.db
       replica:
         type: s3
         bucket: temporal-backup
         path: temporal/temporal.db
         region: us-east-1
         endpoint: http://127.0.0.1:9200
         force-path-style: true
         sync-interval: 10s
     - path: ${SHARE_PATH}/temporal_visibility.db
       replica:
         type: s3
         bucket: temporal-backup
         path: temporal/temporal_visibility.db
         region: us-east-1
         endpoint: http://127.0.0.1:9200
         force-path-style: true
         sync-interval: 10s
   ```
4. Set `LITESTREAM_ENABLED=true` in `/var/packages/temporal/var/environment-variables` and restart the Temporal package.
   - If you run the upgrade wizard later with a custom hand-edited `litestream.yml`, leaving the S3 bucket blank keeps your custom file untouched; entering a bucket backs up your custom file to `litestream.yml.bak` before writing the wizard-managed config.

To restore from backup (with the Temporal package stopped):

```sh
sudo -u sc-temporal env \
  LITESTREAM_ACCESS_KEY_ID="$(sudo cat /var/packages/temporal/var/litestream_access_key)" \
  LITESTREAM_SECRET_ACCESS_KEY="$(sudo cat /var/packages/temporal/var/litestream_secret_key)" \
  SHARE_PATH=/volume1/temporal \
  litestream restore -config /var/packages/temporal/var/litestream.yml /volume1/temporal/temporal.db
sudo -u sc-temporal env \
  LITESTREAM_ACCESS_KEY_ID="$(sudo cat /var/packages/temporal/var/litestream_access_key)" \
  LITESTREAM_SECRET_ACCESS_KEY="$(sudo cat /var/packages/temporal/var/litestream_secret_key)" \
  SHARE_PATH=/volume1/temporal \
  litestream restore -config /var/packages/temporal/var/litestream.yml /volume1/temporal/temporal_visibility.db
```
*(If using `litestream.env` instead of wizard key files, substitute `env $(sudo cat /var/packages/temporal/var/litestream.env)`.)*

## Upgrade & Uninstall

- **Upgrade**: manual install of a newer (or the same) SPK launches `upgrade_uifile.sh` with the current shared folder and non-secret Litestream S3 settings pre-filled (secrets are never pre-filled; leave blank to keep existing keys). Existing files in `/var/packages/temporal/var/` (`environment-variables`, `dynamicconfig.yaml`, `litestream.yml`, `litestream.env`, key files) are preserved; new defaults are saved alongside as `*.new`. On start, `temporal-sql-tool update-schema` automatically applies any new versioned SQLite migrations.
- **Uninstall**:
  - **Uninstall only** (default): preserves `/var/packages/temporal/var` and `/var/packages/temporal/etc`.
  - **Delete all package data**: removes `/var/packages/temporal/var` and `/var/packages/temporal/etc` (including logs and `litestream.env`).
  - **Either way, the SQLite databases in the data shared folder (`temporal.db`, `temporal_visibility.db`) are never deleted.** Remove them manually if you want a full reset.

## Limitations

- **DSM 7.1+ and 64-bit (`x64`, `aarch64`) only.**
- **Single-node SQLite**: suited for homelab, NAS, and small-to-medium workloads. For high-throughput multi-node clusters, use PostgreSQL or MySQL.
- **No TLS / auth enabled by default**: Temporal runs with `--allow-no-auth` on plain HTTP/gRPC. Restrict ports to your LAN or place behind DSM Reverse Proxy / Tailscale / WireGuard.
- **Package icon**: original artwork generated by `scripts/make-icon.py`, not the official Temporal logo.

## Building

### Requirements

- Docker (the `ghcr.io/synocommunity/spksrc` image runs under `--platform linux/amd64`)
- git (submodule)

### Local build

```sh
git clone --recurse-submodules https://github.com/preinpost/synology-temporal.git synology-temporal
cd synology-temporal
# or if already cloned: git submodule update --init --depth 1

./scripts/build.sh            # x64 + aarch64
./scripts/build.sh x64        # x64 only
ls -l dist/
```

To run inside the `spksrc` container directly (CI): `NO_DOCKER=1 ./scripts/build.sh x64`.

### Updating upstream component versions

```sh
./scripts/update-version.sh --temporal 1.34.0
./scripts/update-version.sh --ui-server 2.62.0 --cli 1.12.0 --litestream 0.5.22
```

Downloads the release tarballs, verifies SHA256 against upstream checksums, regenerates `cross/*/digests`, and updates `PKG_VERS`, `SPK_VERS`, `SPK_REV`, and `CHANGELOG`.

### Verifying a download

```sh
# Build provenance attestation (GitHub CLI)
gh attestation verify temporal_x64-7.1_1.33.0-3.spk -R preinpost/synology-temporal

# Checksums
sha256sum -c SHA256SUMS --ignore-missing
```

## Repository Layout

```
cross/temporal/            temporal-server, temporal-sql-tool, tdbg (digests)
cross/temporal-assets/     upstream LICENSE + schema/sqlite/v3/* (digests)
cross/temporal-ui-server/  ui-server + LICENSE-ui-server (digests)
cross/temporal-cli/        temporal CLI + LICENSE-cli (digests)
cross/litestream/          litestream + LICENSE-litestream (digests)
spk/temporal/              SPK Makefile, service-setup.sh, temporal-launcher.sh, wizards, .sc, icon, defaults
spksrc/                    SynoCommunity/spksrc (git submodule, pinned commit)
scripts/                   build.sh, sync-overlay.sh, update-version.sh, make-icon.py
.github/workflows/         CI (daily upstream checks, x64/aarch64 build, SHA256SUMS, provenance, Release)
```

## License

- This repository is licensed under the [Apache License 2.0](LICENSE). See [NOTICE](NOTICE) for full attributions (`synology-rustfs`, `SynoCommunity/spksrc`, Temporal, UI Server, Temporal CLI, and Litestream).
