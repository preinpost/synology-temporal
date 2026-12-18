#!/bin/sh
# Test Litestream configuration syntax and live S3/replica connectivity for
# Synology Temporal.
#
# Can be run:
#   - Automatically from service_postinst during DSM install/upgrade
#   - Manually over SSH anytime (`temporal-litestream-test`)
#
# Uses `litestream databases` (config validation + DB path expansion) and
# `litestream ltx` (live ListObjectsV2 per configured database). Works even on
# fresh installs where the local SQLite .db files do not exist yet, and avoids
# GetBucketLocation so Cloudflare R2, Synology RustFS, MinIO, and bucket-scoped
# API tokens never false-fail.
set -eu

SYNOPKG_PKGNAME="${SYNOPKG_PKGNAME:-temporal}"
QUIET=0
CLI_CONFIG=""
TIMEOUT="${LITESTREAM_TEST_TIMEOUT:-25}"

usage ()
{
   cat <<'EOF'
Usage: temporal-litestream-test [OPTIONS]

Validate Litestream configuration and test live S3/replica connectivity for
all configured Temporal databases.

Options:
  -c, --config PATH     Path to litestream.yml (default: package var/litestream.yml)
  -t, --timeout SEC     Network timeout in seconds per database (default: 25)
  -q, --quiet           Suppress progress/OK output; print errors only
  -h, --help            Show this help message
EOF
}

while [ $# -gt 0 ]; do
   case "$1" in
      -c|--config)
         [ $# -ge 2 ] || { echo "ERROR: $1 requires a path argument." >&2; exit 2; }
         CLI_CONFIG="$2"
         shift 2
         ;;
      --config=*)
         CLI_CONFIG="${1#*=}"
         shift
         ;;
      -t|--timeout)
         [ $# -ge 2 ] || { echo "ERROR: $1 requires a numeric argument." >&2; exit 2; }
         TIMEOUT="$2"
         shift 2
         ;;
      --timeout=*)
         TIMEOUT="${1#*=}"
         shift
         ;;
      -q|--quiet)
         QUIET=1
         shift
         ;;
      -h|--help)
         usage
         exit 0
         ;;
      *)
         echo "ERROR: unknown option: $1" >&2
         usage >&2
         exit 2
         ;;
   esac
done

case "${TIMEOUT}" in
   ''|*[!0-9]*)
      echo "ERROR: timeout must be a positive integer (got '${TIMEOUT}')." >&2
      exit 2
      ;;
   0)
      echo "ERROR: timeout must be greater than 0." >&2
      exit 2
      ;;
esac

# ---------------------------------------------------------------------------
# Auto-discover package paths (handles /usr/local/bin symlink + direct calls)
# ---------------------------------------------------------------------------
if [ -z "${SYNOPKG_PKGDEST:-}" ]; then
   _self="$0"
   if command -v readlink >/dev/null 2>&1; then
      _resolved="$(readlink -f "${_self}" 2>/dev/null || true)"
      [ -n "${_resolved}" ] && _self="${_resolved}"
   fi
   _cand="$(cd "$(dirname "${_self}")/.." 2>/dev/null && pwd || true)"
   if [ -n "${_cand}" ] && [ -x "${_cand}/bin/litestream" ]; then
      SYNOPKG_PKGDEST="${_cand}"
   elif [ -x "/var/packages/${SYNOPKG_PKGNAME}/target/bin/litestream" ]; then
      SYNOPKG_PKGDEST="/var/packages/${SYNOPKG_PKGNAME}/target"
   else
      SYNOPKG_PKGDEST="${_cand:-/var/packages/${SYNOPKG_PKGNAME}/target}"
   fi
fi

if [ -z "${SYNOPKG_PKGVAR:-}" ]; then
   if [ -d "/var/packages/${SYNOPKG_PKGNAME}/var" ]; then
      SYNOPKG_PKGVAR="/var/packages/${SYNOPKG_PKGNAME}/var"
   else
      SYNOPKG_PKGVAR="${SYNOPKG_PKGDEST}/var"
   fi
fi

INST_ETC="${INST_ETC:-/var/packages/${SYNOPKG_PKGNAME}/etc}"
INST_VARIABLES="${INST_ETC}/installer-variables"
ENV_VARIABLES="${SYNOPKG_PKGVAR}/environment-variables"
LITESTREAM_BIN="${SYNOPKG_PKGDEST}/bin/litestream"

info ()
{
   [ "${QUIET}" = "0" ] && printf '%s\n' "$*" || true
}

# Read non-secret KEY=VALUE settings without shell expansion.
read_var_from_file ()
{
   _rv_file="$1"
   _rv_target="$2"
   [ -r "${_rv_file}" ] || return 0
   _rv_found=""
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         ''|'#'*|[[:space:]]*'#'*) continue ;;
         *=*) ;;
         *) continue ;;
      esac
      _k="${_line%%=*}"
      _k="$(printf '%s' "${_k}" | tr -d '[:space:]')"
      [ "${_k}" = "${_rv_target}" ] || continue
      _v="${_line#*=}"
      case "${_v}" in
         \"*\") _v="${_v#\"}"; _v="${_v%\"}" ;;
         \'*\') _v="${_v#\'}"; _v="${_v%\'}" ;;
      esac
      _rv_found="${_v}"
   done < "${_rv_file}"
   printf '%s' "${_rv_found}"
}

# Same env-file loader as temporal-launcher.sh (used only inside isolated subshell).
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

# Auto-load SHARE_PATH from installer-variables if not passed by caller
if [ -z "${SHARE_PATH:-}" ]; then
   SHARE_PATH="$(read_var_from_file "${INST_VARIABLES}" "SHARE_PATH")"
fi
if [ -z "${SHARE_PATH:-}" ]; then
   _share_name="$(read_var_from_file "${INST_VARIABLES}" "SHARE_NAME")"
   if [ -n "${_share_name}" ] && [ -d "/var/packages/${SYNOPKG_PKGNAME}/shares/${_share_name}" ]; then
      SHARE_PATH="$(realpath "/var/packages/${SYNOPKG_PKGNAME}/shares/${_share_name}" 2>/dev/null || true)"
   fi
fi

# Load LITESTREAM_CONFIG / LITESTREAM_ENV_FILE from environment-variables if unset
if [ -z "${LITESTREAM_CONFIG:-}" ]; then
   _env_cfg="$(read_var_from_file "${ENV_VARIABLES}" "LITESTREAM_CONFIG")"
   LITESTREAM_CONFIG="${_env_cfg:-${SYNOPKG_PKGVAR}/litestream.yml}"
fi
if [ -z "${LITESTREAM_ENV_FILE:-}" ]; then
   _env_ls_env="$(read_var_from_file "${ENV_VARIABLES}" "LITESTREAM_ENV_FILE")"
   LITESTREAM_ENV_FILE="${_env_ls_env:-${SYNOPKG_PKGVAR}/litestream.env}"
fi
[ -n "${CLI_CONFIG}" ] && LITESTREAM_CONFIG="${CLI_CONFIG}"

# ---------------------------------------------------------------------------
# Pre-flight checks
# ---------------------------------------------------------------------------
if [ ! -x "${LITESTREAM_BIN}" ]; then
   echo "ERROR: litestream binary not found or not executable: ${LITESTREAM_BIN}" >&2
   exit 1
fi

if [ ! -e "${LITESTREAM_CONFIG}" ]; then
   echo "ERROR: Litestream config file not found: ${LITESTREAM_CONFIG}" >&2
   exit 1
fi
if [ ! -r "${LITESTREAM_CONFIG}" ]; then
   echo "ERROR: Cannot read Litestream config: ${LITESTREAM_CONFIG} (permission denied)." >&2
   echo "Hint: run as root or service user: sudo -u sc-${SYNOPKG_PKGNAME} temporal-litestream-test" >&2
   exit 1
fi

if [ -z "${SHARE_PATH:-}" ]; then
   echo "ERROR: SHARE_PATH is not set and could not be read from ${INST_VARIABLES}." >&2
   exit 1
fi

AK_FILE="${SYNOPKG_PKGVAR}/litestream_access_key"
SK_FILE="${SYNOPKG_PKGVAR}/litestream_secret_key"

for _sec_file in "${AK_FILE}" "${SK_FILE}" "${LITESTREAM_ENV_FILE}"; do
   if [ -e "${_sec_file}" ] && [ ! -r "${_sec_file}" ]; then
      echo "ERROR: Cannot read credential file ${_sec_file} (permission denied)." >&2
      echo "Hint: key files are mode 600 owned by sc-${SYNOPKG_PKGNAME}. Run with: sudo -u sc-${SYNOPKG_PKGNAME} temporal-litestream-test" >&2
      exit 1
   fi
done

# ---------------------------------------------------------------------------
# Temp workspace with cleanup trap
# ---------------------------------------------------------------------------
TMP_BASE="${TMPDIR:-/tmp}"
[ -d "${TMP_BASE}" ] && [ -w "${TMP_BASE}" ] || TMP_BASE="${SYNOPKG_PKGVAR}"
WORK_DIR="${TMP_BASE}/temporal-ls-test.$$"
(umask 077; mkdir -p "${WORK_DIR}")
cleanup ()
{
   rm -rf "${WORK_DIR}" 2>/dev/null || true
}
trap 'cleanup' EXIT INT TERM

# Portable POSIX timeout wrapper (cleans up watchdog sleep immediately on finish)
run_with_timeout ()
{
   _t_sec="$1"
   _t_out="$2"
   shift 2

   _t_flag="${_t_out}.timeout"
   rm -f "${_t_flag}"

   "$@" > "${_t_out}" 2>&1 &
   _cmd_pid=$!

   (
      sleep "${_t_sec}" &
      _sleep_pid=$!
      trap 'kill -TERM "${_sleep_pid}" 2>/dev/null || true; exit 0' TERM INT
      wait "${_sleep_pid}" 2>/dev/null || true
      if kill -0 "${_cmd_pid}" 2>/dev/null; then
         : > "${_t_flag}"
         kill -TERM "${_cmd_pid}" 2>/dev/null || true
         sleep 1
         kill -KILL "${_cmd_pid}" 2>/dev/null || true
      fi
   ) &
   _wd_pid=$!

   _rc=0
   wait "${_cmd_pid}" 2>/dev/null || _rc=$?

   kill -TERM "${_wd_pid}" 2>/dev/null || true
   wait "${_wd_pid}" 2>/dev/null || true

   if [ -f "${_t_flag}" ]; then
      rm -f "${_t_flag}"
      return 124
   fi
   return "${_rc}"
}

# Literal-substring redactor (immune to regex metacharacters in secret keys)
sanitize_text ()
{
   _REDACT_AK1="${LITESTREAM_ACCESS_KEY_ID:-}" \
   _REDACT_SK1="${LITESTREAM_SECRET_ACCESS_KEY:-}" \
   _REDACT_AK2="${AWS_ACCESS_KEY_ID:-}" \
   _REDACT_SK2="${AWS_SECRET_ACCESS_KEY:-}" \
   awk '
      function redact(str, pat,    i, out, plen) {
         if (pat == "") return str
         plen = length(pat)
         out = ""
         while ((i = index(str, pat)) > 0) {
            out = out substr(str, 1, i - 1) "[REDACTED]"
            str = substr(str, i + plen)
         }
         return out str
      }
      {
         line = $0
         line = redact(line, ENVIRON["_REDACT_SK1"])
         line = redact(line, ENVIRON["_REDACT_SK2"])
         line = redact(line, ENVIRON["_REDACT_AK1"])
         line = redact(line, ENVIRON["_REDACT_AK2"])
         print line
      }
   '
}

hint_for_error ()
{
   _rc_code="$1"
   _err_body="$2"

   if [ "${_rc_code}" = "124" ]; then
      printf 'Check the S3 Endpoint URL, port, firewall rules, and whether the S3 service is reachable.'
      return 0
   fi
   case "${_err_body}" in
      *InvalidAccessKeyId*|*SignatureDoesNotMatch*|*AccessDenied*|*"StatusCode: 403"*|*InvalidToken*|*ExpiredToken*)
         printf 'Check your S3 Access Key ID, Secret Access Key, and bucket permissions (ListBucket).'
         ;;
      *NoSuchBucket*|*"StatusCode: 404"*)
         printf 'Verify that the S3 bucket exists, its name is spelled correctly, and the endpoint/path-style settings match your provider.'
         ;;
      *AuthorizationHeaderMalformed*|*PermanentRedirect*|*IllegalLocationConstraintException*|*region*)
         printf "Check the S3 Region setting (e.g. 'auto' for Cloudflare R2, or the bucket's actual AWS region) and endpoint URL."
         ;;
      *"connection refused"*|*"no such host"*|*"dial tcp"*|*x509*|*tls*|*TLS*|*EOF*|*timeout*)
         printf 'Check the S3 Endpoint URL, port, TLS certificate, and path-style setting (path-style is recommended for RustFS / MinIO / Cloudflare R2).'
         ;;
      *)
         printf 'Check your S3 endpoint, bucket, region, path-style setting, and credentials.'
         ;;
   esac
}

# ---------------------------------------------------------------------------
# Run validation & live connectivity checks inside an isolated credential env
# ---------------------------------------------------------------------------
(
   # Load credentials using the exact same precedence as temporal-launcher.sh:
   # 1. Optional litestream.env
   # 2. Mode 600 key files override S3 keys when non-empty
   load_env_file "${LITESTREAM_ENV_FILE}"
   if [ -r "${AK_FILE}" ] && [ -s "${AK_FILE}" ]; then
      LITESTREAM_ACCESS_KEY_ID="$(tr -d '\r\n' < "${AK_FILE}")"
      export LITESTREAM_ACCESS_KEY_ID
   fi
   if [ -r "${SK_FILE}" ] && [ -s "${SK_FILE}" ]; then
      LITESTREAM_SECRET_ACCESS_KEY="$(tr -d '\r\n' < "${SK_FILE}")"
      export LITESTREAM_SECRET_ACCESS_KEY
   fi
   export SHARE_PATH

   # Step 1: Validate litestream.yml syntax and discover configured databases
   _db_out="${WORK_DIR}/databases.out"
   _db_rc=0
   run_with_timeout "${TIMEOUT}" "${_db_out}" \
      "${LITESTREAM_BIN}" databases -config "${LITESTREAM_CONFIG}" || _db_rc=$?

   if [ "${_db_rc}" != "0" ]; then
      _clean_err="$(sanitize_text < "${_db_out}" | tr '\r' ' ' | sed '/^[[:space:]]*$/d' | head -n 5)"
      echo "FAIL: Invalid Litestream configuration (${LITESTREAM_CONFIG})." >&2
      [ -n "${_clean_err}" ] && printf '%s\n' "${_clean_err}" >&2
      exit 1
   fi

   _db_list="${WORK_DIR}/dbs.tsv"
   awk 'NR > 1 && NF >= 2 { r = $NF; sub(/[[:space:]]+[^[:space:]]+[[:space:]]*$/, ""); print r "\t" $0 }' \
      "${_db_out}" > "${_db_list}"

   if [ ! -s "${_db_list}" ]; then
      echo "FAIL: No databases with an active replica are configured in ${LITESTREAM_CONFIG}." >&2
      exit 1
   fi

   info "Config OK: ${LITESTREAM_CONFIG}"

   # Step 2: Test live replica connectivity for each configured database via `litestream ltx`
   _tested=0
   while IFS="$(printf '\t')" read -r _replica_type _db_path || [ -n "${_db_path:-}" ]; do
      [ -n "${_db_path:-}" ] || continue
      _tested=$((_tested + 1))
      _ltx_out="${WORK_DIR}/ltx-${_tested}.out"
      _ltx_rc=0
      run_with_timeout "${TIMEOUT}" "${_ltx_out}" \
         "${LITESTREAM_BIN}" ltx -config "${LITESTREAM_CONFIG}" "${_db_path}" || _ltx_rc=$?

      if [ "${_ltx_rc}" != "0" ]; then
         if [ "${_ltx_rc}" = "124" ]; then
            _clean_err="Error: S3 connection timed out after ${TIMEOUT}s."
         else
            _clean_err="$(sanitize_text < "${_ltx_out}" | tr '\r' ' ' | sed '/^[[:space:]]*$/d' | head -n 5)"
         fi
         _hint="$(hint_for_error "${_ltx_rc}" "${_clean_err}")"
         echo "FAIL [${_replica_type}] ${_db_path}" >&2
         [ -n "${_clean_err}" ] && printf '%s\n' "${_clean_err}" >&2
         printf 'Hint: %s\n' "${_hint}" >&2
         exit 1
      fi

      info "OK   [${_replica_type}] ${_db_path}"
   done < "${_db_list}"

   info "All ${_tested} Litestream replica connection(s) succeeded."
)
