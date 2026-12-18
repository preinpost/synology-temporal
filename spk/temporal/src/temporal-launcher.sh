#!/bin/sh
# Multi-process supervisor for Synology Temporal:
#   1. Runs SQLite schema setup / upgrade migrations via temporal-sql-tool
#   2. Generates runtime temporal.yaml and ui-server.yaml
#   3. Starts temporal-server, waits for gRPC readiness, ensures default namespace
#   4. Starts ui-server
#   5. Optionally starts litestream replicate (with isolated credential loading)
#   6. Supervises all child processes and shuts down cleanly in reverse order
#      (ui-server -> temporal-server -> litestream) on SIGTERM/SIGINT.
set -eu

# ---------------------------------------------------------------------------
# Paths and defaults
# ---------------------------------------------------------------------------
SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST:-$(cd "$(dirname "$0")/.." && pwd)}"
SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR:-${SYNOPKG_PKGDEST}/var}"
SHARE_PATH="${SHARE_PATH:-}"

BIN_DIR="${SYNOPKG_PKGDEST}/bin"
SCHEMA_ROOT="${SYNOPKG_PKGDEST}/share/temporal/schema/sqlite/v3"
RUNTIME_DIR="${SYNOPKG_PKGVAR}/run"

TEMPORAL_BIND_IP="${TEMPORAL_BIND_IP:-0.0.0.0}"
TEMPORAL_INTERNAL_IP="${TEMPORAL_INTERNAL_IP:-127.0.0.1}"
TEMPORAL_GRPC_PORT="${TEMPORAL_GRPC_PORT:-7233}"
TEMPORAL_HTTP_PORT="${TEMPORAL_HTTP_PORT:-7243}"
TEMPORAL_INTERNAL_FRONTEND_PORT="${TEMPORAL_INTERNAL_FRONTEND_PORT:-7236}"
TEMPORAL_MATCHING_PORT="${TEMPORAL_MATCHING_PORT:-7235}"
TEMPORAL_HISTORY_PORT="${TEMPORAL_HISTORY_PORT:-7234}"
TEMPORAL_WORKER_PORT="${TEMPORAL_WORKER_PORT:-7239}"
TEMPORAL_FRONTEND_MEMBERSHIP_PORT="${TEMPORAL_FRONTEND_MEMBERSHIP_PORT:-6933}"
TEMPORAL_INTERNAL_FRONTEND_MEMBERSHIP_PORT="${TEMPORAL_INTERNAL_FRONTEND_MEMBERSHIP_PORT:-6936}"
TEMPORAL_MATCHING_MEMBERSHIP_PORT="${TEMPORAL_MATCHING_MEMBERSHIP_PORT:-6935}"
TEMPORAL_HISTORY_MEMBERSHIP_PORT="${TEMPORAL_HISTORY_MEMBERSHIP_PORT:-6934}"
TEMPORAL_WORKER_MEMBERSHIP_PORT="${TEMPORAL_WORKER_MEMBERSHIP_PORT:-6939}"

TEMPORAL_AUTH_MODE="${TEMPORAL_AUTH_MODE:-none}"
TEMPORAL_UI_USE_INTERNAL_FRONTEND="${TEMPORAL_UI_USE_INTERNAL_FRONTEND:-true}"
TEMPORAL_JWT_JWKS_URIS="${TEMPORAL_JWT_JWKS_URIS:-}"
TEMPORAL_JWT_REFRESH_INTERVAL="${TEMPORAL_JWT_REFRESH_INTERVAL:-1m}"
JWT_DIR="${SYNOPKG_PKGVAR}/jwt"
JWT_PRIVATE_KEY_FILE="${JWT_DIR}/private-key.pem"
JWT_JWKS_FILE="${JWT_DIR}/jwks.json"

TEMPORAL_UI_BIND_IP="${TEMPORAL_UI_BIND_IP:-0.0.0.0}"
TEMPORAL_UI_PORT="${TEMPORAL_UI_PORT:-8233}"
TEMPORAL_UI_PUBLIC_PATH="${TEMPORAL_UI_PUBLIC_PATH:-}"
TEMPORAL_UI_COOKIE_INSECURE="${TEMPORAL_UI_COOKIE_INSECURE:-true}"

TEMPORAL_LOG_LEVEL="${TEMPORAL_LOG_LEVEL:-info}"

TEMPORAL_SQLITE_SYNCHRONOUS="${TEMPORAL_SQLITE_SYNCHRONOUS:-2}"
TEMPORAL_SQLITE_BUSY_TIMEOUT="${TEMPORAL_SQLITE_BUSY_TIMEOUT:-10000}"
TEMPORAL_SQLITE_CACHE="${TEMPORAL_SQLITE_CACHE:-private}"
TEMPORAL_SQLITE_MAX_CONNS="${TEMPORAL_SQLITE_MAX_CONNS:-1}"
TEMPORAL_SQLITE_MAX_IDLE_CONNS="${TEMPORAL_SQLITE_MAX_IDLE_CONNS:-1}"
TEMPORAL_HISTORY_SHARDS="${TEMPORAL_HISTORY_SHARDS:-1}"

TEMPORAL_DEFAULT_NAMESPACE="${TEMPORAL_DEFAULT_NAMESPACE:-default}"
TEMPORAL_DEFAULT_NAMESPACE_RETENTION="${TEMPORAL_DEFAULT_NAMESPACE_RETENTION:-72h}"
TEMPORAL_STARTUP_TIMEOUT="${TEMPORAL_STARTUP_TIMEOUT:-60}"

TEMPORAL_DYNAMIC_CONFIG="${TEMPORAL_DYNAMIC_CONFIG:-${SYNOPKG_PKGVAR}/dynamicconfig.yaml}"
TEMPORAL_CUSTOM_CONFIG="${TEMPORAL_CUSTOM_CONFIG:-}"
TEMPORAL_UI_CUSTOM_CONFIG="${TEMPORAL_UI_CUSTOM_CONFIG:-}"

LITESTREAM_ENABLED="${LITESTREAM_ENABLED:-false}"
LITESTREAM_CONFIG="${LITESTREAM_CONFIG:-${SYNOPKG_PKGVAR}/litestream.yml}"
LITESTREAM_ENV_FILE="${LITESTREAM_ENV_FILE:-${SYNOPKG_PKGVAR}/litestream.env}"
LITESTREAM_LOG_LEVEL="${LITESTREAM_LOG_LEVEL:-info}"

log ()
{
   printf '%s [temporal-launcher] %s\n' "$(date +'%Y-%m-%dT%H:%M:%S%z')" "$*"
}

if [ -z "${SHARE_PATH}" ] || [ ! -d "${SHARE_PATH}" ]; then
   log "ERROR: SHARE_PATH is not set or not a directory: '${SHARE_PATH}'"
   exit 1
fi

case "${TEMPORAL_AUTH_MODE}" in
   none|jwt) ;;
   *)
      log "ERROR: invalid TEMPORAL_AUTH_MODE '${TEMPORAL_AUTH_MODE}' (expected 'none' or 'jwt')."
      exit 1
      ;;
esac

if [ "${TEMPORAL_AUTH_MODE}" = "jwt" ]; then
   BOOTSTRAP_GRPC_PORT="${TEMPORAL_INTERNAL_FRONTEND_PORT}"
   if [ "${TEMPORAL_UI_USE_INTERNAL_FRONTEND}" = "true" ]; then
      UI_GRPC_PORT="${TEMPORAL_INTERNAL_FRONTEND_PORT}"
   else
      UI_GRPC_PORT="${TEMPORAL_GRPC_PORT}"
   fi
else
   BOOTSTRAP_GRPC_PORT="${TEMPORAL_GRPC_PORT}"
   UI_GRPC_PORT="${TEMPORAL_GRPC_PORT}"
fi

TEMPORAL_DB="${SHARE_PATH}/temporal.db"
VISIBILITY_DB="${SHARE_PATH}/temporal_visibility.db"
SQLITE_CONNECT_ATTRS="journal_mode=wal&busy_timeout=${TEMPORAL_SQLITE_BUSY_TIMEOUT}&synchronous=${TEMPORAL_SQLITE_SYNCHRONOUS}&cache=${TEMPORAL_SQLITE_CACHE}"

mkdir -p "${RUNTIME_DIR}"

# ---------------------------------------------------------------------------
# Child process supervision & graceful shutdown
# ---------------------------------------------------------------------------
TEMPORAL_PID=""
UI_PID=""
LITESTREAM_PID=""
SLEEP_PID=""
SHUTTING_DOWN=0
STOP_REQUESTED=0

stop_child ()
{
   _name="$1"
   _pid="$2"
   _timeout="$3"

   [ -n "${_pid}" ] || return 0
   if ! kill -0 "${_pid}" 2>/dev/null; then
      wait "${_pid}" 2>/dev/null || true
      return 0
   fi

   log "Stopping ${_name} (pid ${_pid})..."
   kill -TERM "${_pid}" 2>/dev/null || true

   _i=0
   while [ "${_i}" -lt "${_timeout}" ]; do
      if ! kill -0 "${_pid}" 2>/dev/null; then
         wait "${_pid}" 2>/dev/null || true
         log "${_name} stopped cleanly."
         return 0
      fi
      sleep 1
      _i=$((_i + 1))
   done

   log "WARNING: ${_name} (pid ${_pid}) did not exit within ${_timeout}s; sending SIGKILL."
   kill -KILL "${_pid}" 2>/dev/null || true
   wait "${_pid}" 2>/dev/null || true
}

shutdown_all ()
{
   if [ "${SHUTTING_DOWN}" = "1" ]; then
      return 0
   fi
   SHUTTING_DOWN=1

   if [ -n "${SLEEP_PID}" ]; then
      kill -TERM "${SLEEP_PID}" 2>/dev/null || true
      SLEEP_PID=""
   fi

   # Reverse shutdown order:
   #   1. ui-server (stop incoming UI requests)
   #   2. temporal-server (flush active SQLite writes cleanly)
   #   3. litestream (final WAL sync to replica after DB writes finish)
   stop_child "ui-server" "${UI_PID}" 5
   UI_PID=""
   stop_child "temporal-server" "${TEMPORAL_PID}" 15
   TEMPORAL_PID=""
   stop_child "litestream" "${LITESTREAM_PID}" 10
   LITESTREAM_PID=""
}

on_signal ()
{
   log "Received shutdown signal."
   STOP_REQUESTED=1
   if [ -n "${SLEEP_PID}" ]; then
      kill -TERM "${SLEEP_PID}" 2>/dev/null || true
   fi
}

trap 'on_signal' TERM INT

# ---------------------------------------------------------------------------
# Step 1: SQLite schema setup and upgrade-safe migrations
# ---------------------------------------------------------------------------
run_migrations ()
{
   _temporal_schema_sql="${SCHEMA_ROOT}/temporal/schema.sql"
   _temporal_versioned="${SCHEMA_ROOT}/temporal/versioned"
   _temporal_ver_file="${SCHEMA_ROOT}/temporal/VERSION"
   _vis_schema_sql="${SCHEMA_ROOT}/visibility/schema.sql"
   _vis_versioned="${SCHEMA_ROOT}/visibility/versioned"
   _vis_ver_file="${SCHEMA_ROOT}/visibility/VERSION"

   if [ ! -r "${_temporal_schema_sql}" ] || [ ! -r "${_temporal_ver_file}" ]; then
      log "ERROR: SQLite temporal schema files missing under ${SCHEMA_ROOT}/temporal"
      return 1
   fi
   if [ ! -r "${_vis_schema_sql}" ] || [ ! -r "${_vis_ver_file}" ]; then
      log "ERROR: SQLite visibility schema files missing under ${SCHEMA_ROOT}/visibility"
      return 1
   fi

   _temporal_ver="$(tr -d '[:space:]' < "${_temporal_ver_file}")"
   _vis_ver="$(tr -d '[:space:]' < "${_vis_ver_file}")"

   # Execution / default store
   if [ ! -s "${TEMPORAL_DB}" ]; then
      rm -f "${TEMPORAL_DB}"
      log "Initializing SQLite execution database ${TEMPORAL_DB} (schema v${_temporal_ver})..."
      if ! "${BIN_DIR}/temporal-sql-tool" \
         --plugin sqlite \
         --database "${TEMPORAL_DB}" \
         --connect-attributes "${SQLITE_CONNECT_ATTRS}" \
         setup-schema -v "${_temporal_ver}" -f "${_temporal_schema_sql}"; then
         rm -f "${TEMPORAL_DB}" "${TEMPORAL_DB}-wal" "${TEMPORAL_DB}-shm"
         log "ERROR: failed to initialize ${TEMPORAL_DB}"
         return 1
      fi
   else
      log "Checking SQLite execution schema migrations for ${TEMPORAL_DB}..."
      "${BIN_DIR}/temporal-sql-tool" \
         --plugin sqlite \
         --database "${TEMPORAL_DB}" \
         --connect-attributes "${SQLITE_CONNECT_ATTRS}" \
         update-schema -d "${_temporal_versioned}"
   fi

   # Visibility store
   if [ ! -s "${VISIBILITY_DB}" ]; then
      rm -f "${VISIBILITY_DB}"
      log "Initializing SQLite visibility database ${VISIBILITY_DB} (schema v${_vis_ver})..."
      if ! "${BIN_DIR}/temporal-sql-tool" \
         --plugin sqlite \
         --database "${VISIBILITY_DB}" \
         --connect-attributes "${SQLITE_CONNECT_ATTRS}" \
         setup-schema -v "${_vis_ver}" -f "${_vis_schema_sql}"; then
         rm -f "${VISIBILITY_DB}" "${VISIBILITY_DB}-wal" "${VISIBILITY_DB}-shm"
         log "ERROR: failed to initialize ${VISIBILITY_DB}"
         return 1
      fi
   else
      if [ -d "${_vis_versioned}" ]; then
         log "Checking SQLite visibility schema migrations for ${VISIBILITY_DB}..."
         "${BIN_DIR}/temporal-sql-tool" \
            --plugin sqlite \
            --database "${VISIBILITY_DB}" \
            --connect-attributes "${SQLITE_CONNECT_ATTRS}" \
            update-schema -d "${_vis_versioned}"
      else
         log "SQLite visibility database ${VISIBILITY_DB} already initialized (v${_vis_ver}; no versioned migrations)."
      fi
   fi
}

# ---------------------------------------------------------------------------
# Step 2: Generate runtime YAML configurations
# ---------------------------------------------------------------------------
yaml_escape_dq ()
{
   printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g' | tr -d '\r\n'
}

build_jwt_key_uris_yaml ()
{
   _jwks_raw="$(printf '%s' "${TEMPORAL_JWT_JWKS_URIS}" | tr -d '\r\n')"
   _jwks_trimmed="$(printf '%s' "${_jwks_raw}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
   _jwks_yaml=""

   if [ -n "${_jwks_trimmed}" ]; then
      _old_ifs="${IFS}"
      IFS=','
      for _uri in ${_jwks_trimmed}; do
         _u="$(printf '%s' "${_uri}" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//')"
         [ -n "${_u}" ] || continue
         case "${_u}" in
            file://*)
               _fpath="${_u#file://}"
               if [ "${_fpath}" = "${JWT_JWKS_FILE}" ] && [ ! -s "${JWT_JWKS_FILE}" ] && [ -s "${JWT_PRIVATE_KEY_FILE}" ] && [ -x "${BIN_DIR}/temporal-token" ]; then
                  log "WARNING: ${JWT_JWKS_FILE} missing; regenerating from existing private key..."
                  SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST}" SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR}" "${BIN_DIR}/temporal-token" init --quiet
               fi
               if [ ! -r "${_fpath}" ]; then
                  IFS="${_old_ifs}"
                  log "ERROR: configured JWKS file URI is not readable: ${_u}"
                  return 1
               fi
               ;;
         esac
         _u_esc="$(yaml_escape_dq "${_u}")"
         _jwks_yaml="${_jwks_yaml}        - \"${_u_esc}\"
"
      done
      IFS="${_old_ifs}"
   fi

   if [ -z "${_jwks_yaml}" ]; then
      # Default to local NAS JWKS file
      if [ ! -s "${JWT_JWKS_FILE}" ] && [ -s "${JWT_PRIVATE_KEY_FILE}" ] && [ -x "${BIN_DIR}/temporal-token" ]; then
         log "WARNING: ${JWT_JWKS_FILE} missing; regenerating from existing private key..."
         SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST}" SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR}" "${BIN_DIR}/temporal-token" init --quiet
      fi
      if [ ! -s "${JWT_JWKS_FILE}" ] || [ ! -r "${JWT_JWKS_FILE}" ]; then
         log "ERROR: TEMPORAL_AUTH_MODE=jwt but no external TEMPORAL_JWT_JWKS_URIS is configured and local JWKS is missing: ${JWT_JWKS_FILE}"
         log "ERROR: Re-run the DSM upgrade wizard with JWT enabled, or run 'sudo -u sc-temporal temporal-token init'."
         return 1
      fi
      if [ -f "${JWT_PRIVATE_KEY_FILE}" ]; then
         _kmode="$(ls -ld "${JWT_PRIVATE_KEY_FILE}" 2>/dev/null | awk '{print $1}')"
         case "${_kmode}" in
            ????r*|???????r*)
               log "WARNING: ${JWT_PRIVATE_KEY_FILE} is readable by group/others (${_kmode}); recommend chmod 600."
               ;;
         esac
      fi
      _u_esc="$(yaml_escape_dq "file://${JWT_JWKS_FILE}")"
      _jwks_yaml="        - \"${_u_esc}\"
"
   fi

   JWT_KEY_URIS_YAML="${_jwks_yaml}"
}

generate_configs ()
{
   if [ ! -f "${TEMPORAL_DYNAMIC_CONFIG}" ]; then
      mkdir -p "$(dirname "${TEMPORAL_DYNAMIC_CONFIG}")"
      cat > "${TEMPORAL_DYNAMIC_CONFIG}" <<'EOF'
system.forceSearchAttributesCacheRefreshOnRead:
  - value: true
    constraints: {}
EOF
   fi

   if [ -n "${TEMPORAL_CUSTOM_CONFIG}" ]; then
      if [ ! -r "${TEMPORAL_CUSTOM_CONFIG}" ]; then
         log "ERROR: TEMPORAL_CUSTOM_CONFIG is not readable: ${TEMPORAL_CUSTOM_CONFIG}"
         return 1
      fi
      log "Using custom Temporal config: ${TEMPORAL_CUSTOM_CONFIG}"
      cp "${TEMPORAL_CUSTOM_CONFIG}" "${RUNTIME_DIR}/temporal.yaml"
   else
      JWT_KEY_URIS_YAML=""
      if [ "${TEMPORAL_AUTH_MODE}" = "jwt" ]; then
         build_jwt_key_uris_yaml
      fi

      {
         cat <<EOF
log:
  stdout: true
  level: "${TEMPORAL_LOG_LEVEL}"

persistence:
  defaultStore: sqlite-default
  visibilityStore: sqlite-visibility
  numHistoryShards: ${TEMPORAL_HISTORY_SHARDS}
  datastores:
    sqlite-default:
      sql:
        user: ""
        password: ""
        pluginName: "sqlite"
        databaseName: "${TEMPORAL_DB}"
        connectAddr: "localhost"
        connectProtocol: "tcp"
        connectAttributes:
          cache: "${TEMPORAL_SQLITE_CACHE}"
          journal_mode: "wal"
          busy_timeout: "${TEMPORAL_SQLITE_BUSY_TIMEOUT}"
          synchronous: "${TEMPORAL_SQLITE_SYNCHRONOUS}"
        maxConns: ${TEMPORAL_SQLITE_MAX_CONNS}
        maxIdleConns: ${TEMPORAL_SQLITE_MAX_IDLE_CONNS}
        maxConnLifetime: "1h"

    sqlite-visibility:
      sql:
        user: ""
        password: ""
        pluginName: "sqlite"
        databaseName: "${VISIBILITY_DB}"
        connectAddr: "localhost"
        connectProtocol: "tcp"
        connectAttributes:
          cache: "${TEMPORAL_SQLITE_CACHE}"
          journal_mode: "wal"
          busy_timeout: "${TEMPORAL_SQLITE_BUSY_TIMEOUT}"
          synchronous: "${TEMPORAL_SQLITE_SYNCHRONOUS}"
        maxConns: ${TEMPORAL_SQLITE_MAX_CONNS}
        maxIdleConns: ${TEMPORAL_SQLITE_MAX_IDLE_CONNS}
        maxConnLifetime: "1h"

global:
  membership:
    maxJoinDuration: 30s
    broadcastAddress: "${TEMPORAL_INTERNAL_IP}"
EOF
         if [ "${TEMPORAL_AUTH_MODE}" = "jwt" ]; then
            cat <<EOF
  authorization:
    authorizer: "default"
    claimMapper: "default"
    jwtKeyProvider:
      keySourceURIs:
${JWT_KEY_URIS_YAML}      refreshInterval: "${TEMPORAL_JWT_REFRESH_INTERVAL}"
EOF
         fi
         cat <<EOF

services:
  frontend:
    rpc:
      grpcPort: ${TEMPORAL_GRPC_PORT}
      membershipPort: ${TEMPORAL_FRONTEND_MEMBERSHIP_PORT}
      bindOnIP: "${TEMPORAL_BIND_IP}"
      httpPort: ${TEMPORAL_HTTP_PORT}
EOF
         if [ "${TEMPORAL_AUTH_MODE}" = "jwt" ]; then
            cat <<EOF

  internal-frontend:
    rpc:
      grpcPort: ${TEMPORAL_INTERNAL_FRONTEND_PORT}
      membershipPort: ${TEMPORAL_INTERNAL_FRONTEND_MEMBERSHIP_PORT}
      bindOnLocalHost: true
EOF
         fi
         cat <<EOF

  matching:
    rpc:
      grpcPort: ${TEMPORAL_MATCHING_PORT}
      membershipPort: ${TEMPORAL_MATCHING_MEMBERSHIP_PORT}
      bindOnIP: "${TEMPORAL_INTERNAL_IP}"

  history:
    rpc:
      grpcPort: ${TEMPORAL_HISTORY_PORT}
      membershipPort: ${TEMPORAL_HISTORY_MEMBERSHIP_PORT}
      bindOnIP: "${TEMPORAL_INTERNAL_IP}"

  worker:
    rpc:
      grpcPort: ${TEMPORAL_WORKER_PORT}
      membershipPort: ${TEMPORAL_WORKER_MEMBERSHIP_PORT}
      bindOnIP: "${TEMPORAL_INTERNAL_IP}"

clusterMetadata:
  enableGlobalNamespace: false
  failoverVersionIncrement: 10
  masterClusterName: "active"
  currentClusterName: "active"
  clusterInformation:
    active:
      enabled: true
      initialFailoverVersion: 1
      rpcName: "frontend"
      rpcAddress: "${TEMPORAL_INTERNAL_IP}:${TEMPORAL_GRPC_PORT}"
      httpAddress: "${TEMPORAL_INTERNAL_IP}:${TEMPORAL_HTTP_PORT}"

dcRedirectionPolicy:
  policy: "noop"

dynamicConfigClient:
  filepath: "${TEMPORAL_DYNAMIC_CONFIG}"
  pollInterval: "10s"
EOF
      } > "${RUNTIME_DIR}/temporal.yaml.tmp"
      mv -f "${RUNTIME_DIR}/temporal.yaml.tmp" "${RUNTIME_DIR}/temporal.yaml"
   fi

   if [ -n "${TEMPORAL_UI_CUSTOM_CONFIG}" ]; then
      if [ ! -r "${TEMPORAL_UI_CUSTOM_CONFIG}" ]; then
         log "ERROR: TEMPORAL_UI_CUSTOM_CONFIG is not readable: ${TEMPORAL_UI_CUSTOM_CONFIG}"
         return 1
      fi
      log "Using custom UI server config: ${TEMPORAL_UI_CUSTOM_CONFIG}"
      cp "${TEMPORAL_UI_CUSTOM_CONFIG}" "${RUNTIME_DIR}/ui-server.yaml"
   else
      cat > "${RUNTIME_DIR}/ui-server.yaml.tmp" <<EOF
temporalGrpcAddress: "127.0.0.1:${UI_GRPC_PORT}"
host: "${TEMPORAL_UI_BIND_IP}"
port: ${TEMPORAL_UI_PORT}
publicPath: "${TEMPORAL_UI_PUBLIC_PATH}"
enableUi: true
defaultNamespace: "${TEMPORAL_DEFAULT_NAMESPACE}"
cors:
  cookieInsecure: ${TEMPORAL_UI_COOKIE_INSECURE}
refreshInterval: 1m
notifyOnNewVersion: false
distribution: server
forwardHeaders:
  - X-Forwarded-For
EOF
      mv -f "${RUNTIME_DIR}/ui-server.yaml.tmp" "${RUNTIME_DIR}/ui-server.yaml"
   fi
}

# ---------------------------------------------------------------------------
# Step 3: Wait for gRPC readiness & ensure default namespace
# ---------------------------------------------------------------------------
wait_for_temporal ()
{
   _elapsed=0
   log "Waiting for temporal-server gRPC on 127.0.0.1:${BOOTSTRAP_GRPC_PORT} (timeout ${TEMPORAL_STARTUP_TIMEOUT}s)..."
   while [ "${_elapsed}" -lt "${TEMPORAL_STARTUP_TIMEOUT}" ]; do
      if [ "${STOP_REQUESTED}" = "1" ]; then
         return 1
      fi
      if ! kill -0 "${TEMPORAL_PID}" 2>/dev/null; then
         log "ERROR: temporal-server exited during startup."
         return 1
      fi
      if "${BIN_DIR}/temporal" operator cluster health --address "127.0.0.1:${BOOTSTRAP_GRPC_PORT}" >/dev/null 2>&1; then
         if [ "${BOOTSTRAP_GRPC_PORT}" = "${TEMPORAL_GRPC_PORT}" ] || \
            "${BIN_DIR}/temporal" operator cluster health --address "127.0.0.1:${TEMPORAL_GRPC_PORT}" >/dev/null 2>&1; then
            log "temporal-server is serving."
            return 0
         fi
      fi
      sleep 1
      _elapsed=$((_elapsed + 1))
   done
   log "ERROR: temporal-server did not become ready within ${TEMPORAL_STARTUP_TIMEOUT}s."
   return 1
}

ensure_default_namespace ()
{
   [ -n "${TEMPORAL_DEFAULT_NAMESPACE}" ] || return 0
   if "${BIN_DIR}/temporal" operator namespace describe \
      --address "127.0.0.1:${BOOTSTRAP_GRPC_PORT}" \
      -n "${TEMPORAL_DEFAULT_NAMESPACE}" >/dev/null 2>&1; then
      log "Namespace '${TEMPORAL_DEFAULT_NAMESPACE}' already exists."
      return 0
   fi

   log "Creating namespace '${TEMPORAL_DEFAULT_NAMESPACE}' (retention ${TEMPORAL_DEFAULT_NAMESPACE_RETENTION})..."
   if "${BIN_DIR}/temporal" operator namespace create \
      --address "127.0.0.1:${BOOTSTRAP_GRPC_PORT}" \
      --retention "${TEMPORAL_DEFAULT_NAMESPACE_RETENTION}" \
      -n "${TEMPORAL_DEFAULT_NAMESPACE}"; then
      log "Namespace '${TEMPORAL_DEFAULT_NAMESPACE}' created."
      return 0
   fi

   # Handle benign race if namespace already exists
   if "${BIN_DIR}/temporal" operator namespace describe \
      --address "127.0.0.1:${BOOTSTRAP_GRPC_PORT}" \
      -n "${TEMPORAL_DEFAULT_NAMESPACE}" >/dev/null 2>&1; then
      log "Namespace '${TEMPORAL_DEFAULT_NAMESPACE}' is available."
      return 0
   fi

   log "ERROR: failed to ensure namespace '${TEMPORAL_DEFAULT_NAMESPACE}'."
   return 1
}

# ---------------------------------------------------------------------------
# Step 4: Isolated Litestream launcher (secrets stay scoped to litestream)
# ---------------------------------------------------------------------------
load_env_file ()
{
   [ -n "$1" ] && [ -r "$1" ] || return 0
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         ''|'#'*|[[:space:]]*'#'*) continue ;;
         *=*) ;;
         *) continue ;;
      esac
      _key="${_line%%=*}"
      _key="$(printf '%s' "${_key}" | tr -d '[:space:]')"
      _value="${_line#*=}"
      case "${_value}" in
         \"*\") _value="${_value#\"}"; _value="${_value%\"}" ;;
         \'*\') _value="${_value#\'}"; _value="${_value%\'}" ;;
      esac
      [ -n "${_key}" ] && export "${_key}=${_value}"
   done < "$1"
}

start_litestream ()
{
   if [ ! -r "${LITESTREAM_CONFIG}" ]; then
      log "ERROR: LITESTREAM_ENABLED=true but config is not readable: ${LITESTREAM_CONFIG}"
      return 1
   fi

   _ak_file="${SYNOPKG_PKGVAR}/litestream_access_key"
   _sk_file="${SYNOPKG_PKGVAR}/litestream_secret_key"

   for _sec_file in "${LITESTREAM_ENV_FILE}" "${_ak_file}" "${_sk_file}"; do
      if [ -f "${_sec_file}" ]; then
         _mode="$(ls -ld "${_sec_file}" 2>/dev/null | awk '{print $1}')"
         case "${_mode}" in
            ????r*|???????r*)
               log "WARNING: ${_sec_file} is readable by group/others (${_mode}); recommend chmod 600."
               ;;
         esac
      fi
   done

   log "Starting litestream replicate (${LITESTREAM_CONFIG})..."
   (
      # 1. Load optional litestream.env (preserves manual setup & extra env vars)
      load_env_file "${LITESTREAM_ENV_FILE}"
      # 2. Load wizard-managed mode 600 key files when non-empty (overrides S3 keys)
      if [ -r "${_ak_file}" ] && [ -s "${_ak_file}" ]; then
         LITESTREAM_ACCESS_KEY_ID="$(tr -d '\r\n' < "${_ak_file}")"
         export LITESTREAM_ACCESS_KEY_ID
      fi
      if [ -r "${_sk_file}" ] && [ -s "${_sk_file}" ]; then
         LITESTREAM_SECRET_ACCESS_KEY="$(tr -d '\r\n' < "${_sk_file}")"
         export LITESTREAM_SECRET_ACCESS_KEY
      fi
      export SHARE_PATH
      exec "${BIN_DIR}/litestream" replicate \
         -config "${LITESTREAM_CONFIG}" \
         -log-level "${LITESTREAM_LOG_LEVEL}"
   ) &
   LITESTREAM_PID=$!
   log "litestream started (pid ${LITESTREAM_PID})."
}

# ---------------------------------------------------------------------------
# Main
# ---------------------------------------------------------------------------
run_migrations
generate_configs

if [ "${TEMPORAL_AUTH_MODE}" = "jwt" ]; then
   log "Starting temporal-server (gRPC ${TEMPORAL_BIND_IP}:${TEMPORAL_GRPC_PORT}, HTTP ${TEMPORAL_BIND_IP}:${TEMPORAL_HTTP_PORT}, internal-frontend 127.0.0.1:${TEMPORAL_INTERNAL_FRONTEND_PORT}, auth=jwt)..."
   "${BIN_DIR}/temporal-server" \
      --root "${RUNTIME_DIR}" \
      --config . \
      --env temporal \
      start \
      --service frontend \
      --service internal-frontend \
      --service matching \
      --service history \
      --service worker &
else
   log "Starting temporal-server (gRPC ${TEMPORAL_BIND_IP}:${TEMPORAL_GRPC_PORT}, HTTP ${TEMPORAL_BIND_IP}:${TEMPORAL_HTTP_PORT}, auth=none)..."
   "${BIN_DIR}/temporal-server" \
      --root "${RUNTIME_DIR}" \
      --config . \
      --env temporal \
      --allow-no-auth \
      start &
fi
TEMPORAL_PID=$!
log "temporal-server started (pid ${TEMPORAL_PID})."

if ! wait_for_temporal; then
   shutdown_all
   if [ "${STOP_REQUESTED}" = "1" ]; then
      exit 0
   fi
   exit 1
fi

if ! ensure_default_namespace; then
   shutdown_all
   exit 1
fi

log "Starting ui-server (${TEMPORAL_UI_BIND_IP}:${TEMPORAL_UI_PORT} -> 127.0.0.1:${UI_GRPC_PORT})..."
"${BIN_DIR}/ui-server" \
   --root "${RUNTIME_DIR}" \
   --config . \
   --env ui-server \
   start &
UI_PID=$!
log "ui-server started (pid ${UI_PID})."

if [ "${LITESTREAM_ENABLED}" = "true" ]; then
   if ! start_litestream; then
      shutdown_all
      exit 1
   fi
fi

# Supervise children until a shutdown signal arrives or any child dies unexpectedly
EXIT_CODE=0
while [ "${STOP_REQUESTED}" = "0" ]; do
   if ! kill -0 "${TEMPORAL_PID}" 2>/dev/null; then
      log "ERROR: temporal-server (pid ${TEMPORAL_PID}) exited unexpectedly."
      TEMPORAL_PID=""
      EXIT_CODE=1
      break
   fi
   if ! kill -0 "${UI_PID}" 2>/dev/null; then
      log "ERROR: ui-server (pid ${UI_PID}) exited unexpectedly."
      UI_PID=""
      EXIT_CODE=1
      break
   fi
   if [ -n "${LITESTREAM_PID}" ] && ! kill -0 "${LITESTREAM_PID}" 2>/dev/null; then
      log "ERROR: litestream (pid ${LITESTREAM_PID}) exited unexpectedly."
      LITESTREAM_PID=""
      EXIT_CODE=1
      break
   fi
   sleep 2 &
   SLEEP_PID=$!
   wait "${SLEEP_PID}" 2>/dev/null || true
   SLEEP_PID=""
done

shutdown_all
exit "${EXIT_CODE}"
