#!/bin/sh
# Pure POSIX + OpenSSL RSA-2048 JWKS & RS256 JWT API key utility for Synology Temporal.
#
# Designed for bare Synology DSM 7 without xxd, jq, or python3 — requires only
# /usr/bin/openssl (or openssl in PATH) and standard POSIX shell utilities.
#
# Storage layout under ${SYNOPKG_PKGVAR}/jwt/:
#   private-key.pem   RSA-2048 signing key (mode 0600, owned by sc-temporal)
#   jwks.json         JWK Set loaded by temporal-server via file:// URI
#   kid               Active key ID
set -eu

SYNOPKG_PKGNAME="${SYNOPKG_PKGNAME:-temporal}"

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
   if [ -n "${_cand}" ] && [ -x "${_cand}/bin/temporal-server" ]; then
      SYNOPKG_PKGDEST="${_cand}"
   elif [ -x "/var/packages/${SYNOPKG_PKGNAME}/target/bin/temporal-server" ]; then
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

if [ -z "${OPENSSL_BIN:-}" ]; then
   if [ -x "/usr/bin/openssl" ]; then
      OPENSSL_BIN="/usr/bin/openssl"
   elif command -v openssl >/dev/null 2>&1; then
      OPENSSL_BIN="$(command -v openssl)"
   else
      echo "ERROR: openssl binary not found (checked /usr/bin/openssl and PATH)." >&2
      exit 1
   fi
fi

JWT_DIR="${TEMPORAL_JWT_DIR:-${SYNOPKG_PKGVAR}/jwt}"
PRIVATE_KEY_FILE="${JWT_DIR}/private-key.pem"
JWKS_FILE="${JWT_DIR}/jwks.json"
KID_FILE="${JWT_DIR}/kid"

usage ()
{
   cat <<'EOF'
Usage: temporal-token <command> [OPTIONS]

Pure POSIX + OpenSSL JWT signing key and API key manager for Synology Temporal.

Commands:
  init [--quiet]
      Idempotently generate RSA-2048 private-key.pem, kid, and jwks.json under
      ${SYNOPKG_PKGVAR}/jwt/ if missing.

  rotate [OPTIONS]
      Generate a new RSA-2048 signing key and kid, atomically replacing
      private-key.pem and jwks.json (revoking all previously issued tokens).
      Options:
        --emit                 Print a freshly minted JWT to stdout
        --write-file PATH      Write a freshly minted JWT to PATH
        --sub SUBJECT          JWT subject claim (default: synology-temporal)
        --perm PERMISSION      Permission entry, repeatable (default: default:admin)
        --ttl DURATION         Token lifetime: e.g. 365d, 30d, 24h, 3600s (default: 365d)
        --quiet                Suppress informational messages

  create [OPTIONS]
      Sign and print an RS256 JWT API key (header.payload.signature).
      Options:
        --sub SUBJECT          JWT subject claim (default: synology-temporal)
        --perm PERMISSION      Permission entry, repeatable (default: default:admin)
        --ttl DURATION         Token lifetime: e.g. 365d, 30d, 24h, 3600s (default: 365d)

      Valid Temporal v1.33+ default permission strings:
        <namespace>:admin      Full admin on a namespace (e.g. default:admin)
        <namespace>:write      Start/signal/update workflows in a namespace
        <namespace>:worker     Poll task queues and complete tasks
        <namespace>:read       Read-only access to a namespace
        temporal-system:admin  Full cluster admin across all namespaces

  status
      Show active key ID, JWKS path, and private key file permissions.
EOF
}

# ---------------------------------------------------------------------------
# Pure POSIX + OpenSSL encoding helpers (no xxd, jq, or python3)
# ---------------------------------------------------------------------------
b64url_encode ()
{
   "${OPENSSL_BIN}" base64 -A | tr -- '+/' '-_' | tr -d '=\r\n'
}

# RFC 7518 Section 2 Base64urlUInt: unsigned big-endian minimal octet sequence.
hex_to_b64url ()
{
   _hb_hex="$(printf '%s' "$1" | tr 'abcdef' 'ABCDEF' | tr -cd '0-9A-F')"
   if [ -z "${_hb_hex}" ]; then
      echo "ERROR: empty hex input for Base64urlUInt conversion." >&2
      return 1
   fi
   # Left-pad odd hex length with a leading 0
   if [ $(( ${#_hb_hex} % 2 )) -ne 0 ]; then
      _hb_hex="0${_hb_hex}"
   fi
   # Strip leading 00 octets, keeping at least one octet for zero
   while [ "${#_hb_hex}" -gt 2 ]; do
      case "${_hb_hex}" in
         00*) _hb_hex="${_hb_hex#00}" ;;
         *) break ;;
      esac
   done
   _hb_octal="$(printf '%s\n' "${_hb_hex}" | LC_ALL=C awk '
      BEGIN {
         h["0"]=0;  h["1"]=1;  h["2"]=2;  h["3"]=3;
         h["4"]=4;  h["5"]=5;  h["6"]=6;  h["7"]=7;
         h["8"]=8;  h["9"]=9;  h["A"]=10; h["B"]=11;
         h["C"]=12; h["D"]=13; h["E"]=14; h["F"]=15;
      }
      {
         out = ""
         n = length($0)
         for (i = 1; i <= n; i += 2) {
            v = h[substr($0, i, 1)] * 16 + h[substr($0, i + 1, 1)]
            out = out sprintf("\\%03o", v)
         }
         print out
      }
   ')"
   # _hb_octal contains only \ and octal digits 0-7 (never %), safe as printf format.
   # shellcheck disable=SC2059
   LC_ALL=C printf "${_hb_octal}" | b64url_encode
}

# Escape a string for safe inclusion inside a JSON string literal.
json_escape ()
{
   printf '%s' "$1" | LC_ALL=C awk '
      BEGIN { ORS = "" }
      {
         if (NR > 1) printf "\\n"
         n = length($0)
         for (i = 1; i <= n; i++) {
            c = substr($0, i, 1)
            if (c == "\\") printf "\\\\"
            else if (c == "\"") printf "\\\""
            else if (c == "\t") printf "\\t"
            else if (c == "\r") printf "\\r"
            else printf "%s", c
         }
      }
   '
}

parse_ttl_seconds ()
{
   _pt_ttl="$1"
   case "${_pt_ttl}" in
      *[!0-9dhms]*|'')
         echo "ERROR: invalid TTL '${_pt_ttl}'. Use a positive duration like 365d, 30d, 24h, 60m, or 3600s." >&2
         return 1
         ;;
   esac
   _pt_unit=""
   _pt_num=""
   case "${_pt_ttl}" in
      *d) _pt_unit="d"; _pt_num="${_pt_ttl%d}" ;;
      *h) _pt_unit="h"; _pt_num="${_pt_ttl%h}" ;;
      *m) _pt_unit="m"; _pt_num="${_pt_ttl%m}" ;;
      *s) _pt_unit="s"; _pt_num="${_pt_ttl%s}" ;;
      *)  _pt_unit="s"; _pt_num="${_pt_ttl}" ;;
   esac
   case "${_pt_num}" in
      ''|0|*[!0-9]*)
         echo "ERROR: invalid TTL '${_pt_ttl}'. Duration must be a positive integer followed by d, h, m, or s." >&2
         return 1
         ;;
   esac
   # Strip leading zeros safely (avoid octal interpretation in POSIX sh arithmetic)
   while [ "${#_pt_num}" -gt 1 ]; do
      case "${_pt_num}" in
         0*) _pt_num="${_pt_num#0}" ;;
         *) break ;;
      esac
   done
   if [ "${_pt_num}" -le 0 ] 2>/dev/null; then
      echo "ERROR: TTL must be greater than zero (got '${_pt_ttl}')." >&2
      return 1
   fi
   case "${_pt_unit}" in
      d) printf '%s' $(( _pt_num * 86400 )) ;;
      h) printf '%s' $(( _pt_num * 3600 )) ;;
      m) printf '%s' $(( _pt_num * 60 )) ;;
      s) printf '%s' "${_pt_num}" ;;
   esac
}

generate_kid ()
{
   _gk_ts="$(date -u +'%Y%m%d%H%M%S')"
   _gk_rand="$("${OPENSSL_BIN}" rand -hex 4)"
   printf 'temporal-%s-%s' "${_gk_ts}" "${_gk_rand}"
}

build_jwks_from_key ()
{
   _bj_key="$1"
   _bj_kid="$2"
   _bj_out="$3"

   _bj_mod_hex="$("${OPENSSL_BIN}" rsa -in "${_bj_key}" -noout -modulus 2>/dev/null | sed -n 's/^Modulus=//p' | tr -d '[:space:]')"
   if [ -z "${_bj_mod_hex}" ]; then
      echo "ERROR: failed to extract RSA modulus from ${_bj_key}." >&2
      return 1
   fi
   _bj_exp_hex="$("${OPENSSL_BIN}" rsa -in "${_bj_key}" -noout -text 2>/dev/null | sed -n 's/.*publicExponent:.*(0x\([0-9a-fA-F]*\)).*/\1/p' | head -n 1)"
   [ -n "${_bj_exp_hex}" ] || _bj_exp_hex="010001"

   _bj_n_b64="$(hex_to_b64url "${_bj_mod_hex}")"
   _bj_e_b64="$(hex_to_b64url "${_bj_exp_hex}")"
   _bj_kid_json="$(json_escape "${_bj_kid}")"

   _bj_tmp="${_bj_out}.tmp.$$"
   cat > "${_bj_tmp}" <<EOF
{
  "keys": [
    {
      "kty": "RSA",
      "kid": "${_bj_kid_json}",
      "use": "sig",
      "alg": "RS256",
      "n": "${_bj_n_b64}",
      "e": "${_bj_e_b64}"
    }
  ]
}
EOF
   chmod 644 "${_bj_tmp}"
   mv -f "${_bj_tmp}" "${_bj_out}"
}

ensure_jwt_dir ()
{
   mkdir -p "${JWT_DIR}"
   chmod 700 "${JWT_DIR}"
}

# Generate a fresh RSA-2048 keypair, kid, and jwks.json atomically.
generate_keypair ()
{
   ensure_jwt_dir
   _kp_kid="$(generate_kid)"
   _kp_key="${PRIVATE_KEY_FILE}.tmp.$$"
   _kp_kid_tmp="${KID_FILE}.tmp.$$"
   _kp_jwks="${JWKS_FILE}.stage.$$"

   rm -f "${_kp_key}" "${_kp_kid_tmp}" "${_kp_jwks}"
   (
      umask 077
      "${OPENSSL_BIN}" genrsa 2048 > "${_kp_key}" 2>/dev/null
   )
   chmod 600 "${_kp_key}"

   build_jwks_from_key "${_kp_key}" "${_kp_kid}" "${_kp_jwks}"
   printf '%s\n' "${_kp_kid}" > "${_kp_kid_tmp}"
   chmod 644 "${_kp_kid_tmp}"

   # Atomic swaps: private key, kid, then JWKS
   mv -f "${_kp_key}" "${PRIVATE_KEY_FILE}"
   chmod 600 "${PRIVATE_KEY_FILE}"
   mv -f "${_kp_kid_tmp}" "${KID_FILE}"
   mv -f "${_kp_jwks}" "${JWKS_FILE}"
}

# Build RS256 JWT from current private-key.pem and kid.
# Args: $1=subject, $2=ttl, $3=newline-delimited permissions list
sign_jwt ()
{
   _sj_sub="$1"
   _sj_ttl="$2"
   _sj_perms_nl="$3"

   if [ ! -r "${PRIVATE_KEY_FILE}" ]; then
      echo "ERROR: signing key not found or unreadable: ${PRIVATE_KEY_FILE}" >&2
      echo "Run 'temporal-token init' first." >&2
      return 1
   fi
   if [ ! -r "${KID_FILE}" ]; then
      echo "ERROR: key ID file not found or unreadable: ${KID_FILE}" >&2
      echo "Run 'temporal-token init' first." >&2
      return 1
   fi

   _sj_kid="$(tr -d '\r\n' < "${KID_FILE}")"
   if [ -z "${_sj_kid}" ]; then
      echo "ERROR: key ID file is empty: ${KID_FILE}" >&2
      return 1
   fi

   _sj_ttl_secs="$(parse_ttl_seconds "${_sj_ttl}")"
   _sj_now="$(date -u +'%s')"
   _sj_exp=$(( _sj_now + _sj_ttl_secs ))

   _sj_kid_json="$(json_escape "${_sj_kid}")"
   _sj_sub_json="$(json_escape "${_sj_sub}")"

   # Build JSON array of permissions safely with escaping
   _sj_perms_json=""
   _sj_first=1
   _sj_old_ifs="${IFS}"
   IFS='
'
   for _sj_p in ${_sj_perms_nl}; do
      [ -n "${_sj_p}" ] || continue
      _sj_p_esc="$(json_escape "${_sj_p}")"
      if [ "${_sj_first}" = "1" ]; then
         _sj_perms_json="\"${_sj_p_esc}\""
         _sj_first=0
      else
         _sj_perms_json="${_sj_perms_json},\"${_sj_p_esc}\""
      fi
   done
   IFS="${_sj_old_ifs}"

   if [ -z "${_sj_perms_json}" ]; then
      echo "ERROR: at least one permission is required." >&2
      return 1
   fi

   _sj_header="{\"alg\":\"RS256\",\"typ\":\"JWT\",\"kid\":\"${_sj_kid_json}\"}"
   _sj_payload="{\"sub\":\"${_sj_sub_json}\",\"iat\":${_sj_now},\"exp\":${_sj_exp},\"permissions\":[${_sj_perms_json}]}"

   _sj_b64_header="$(printf '%s' "${_sj_header}" | b64url_encode)"
   _sj_b64_payload="$(printf '%s' "${_sj_payload}" | b64url_encode)"
   _sj_input="${_sj_b64_header}.${_sj_b64_payload}"
   _sj_sig="$(printf '%s' "${_sj_input}" | "${OPENSSL_BIN}" dgst -sha256 -sign "${PRIVATE_KEY_FILE}" -binary | b64url_encode)"

   if [ -z "${_sj_sig}" ]; then
      echo "ERROR: failed to sign JWT with ${PRIVATE_KEY_FILE}." >&2
      return 1
   fi

   printf '%s.%s\n' "${_sj_input}" "${_sj_sig}"
}

# ---------------------------------------------------------------------------
# Subcommands
# ---------------------------------------------------------------------------
cmd_init ()
{
   _quiet=0
   while [ $# -gt 0 ]; do
      case "$1" in
         -q|--quiet) _quiet=1; shift ;;
         -h|--help) usage; exit 0 ;;
         *) echo "ERROR: unknown option for init: $1" >&2; exit 2 ;;
      esac
   done

   ensure_jwt_dir

   if [ -s "${PRIVATE_KEY_FILE}" ]; then
      chmod 600 "${PRIVATE_KEY_FILE}"
      if [ -s "${KID_FILE}" ]; then
         _kid="$(tr -d '\r\n' < "${KID_FILE}")"
      else
         _kid="$(generate_kid)"
         _tmp_kid="${KID_FILE}.tmp.$$"
         printf '%s\n' "${_kid}" > "${_tmp_kid}"
         chmod 644 "${_tmp_kid}"
         mv -f "${_tmp_kid}" "${KID_FILE}"
      fi
      if [ ! -s "${JWKS_FILE}" ]; then
         build_jwks_from_key "${PRIVATE_KEY_FILE}" "${_kid}" "${JWKS_FILE}"
         if [ "${_quiet}" = "0" ]; then
            echo "Regenerated JWKS from existing signing key (kid=${_kid})."
         fi
      else
         if [ "${_quiet}" = "0" ]; then
            echo "JWT signing key already initialized (kid=${_kid})."
         fi
      fi
      return 0
   fi

   generate_keypair
   _kid="$(tr -d '\r\n' < "${KID_FILE}")"
   if [ "${_quiet}" = "0" ]; then
      echo "Initialized JWT RSA-2048 signing key and JWKS (kid=${_kid})."
   fi
}

cmd_create ()
{
   _sub="synology-temporal"
   _ttl="365d"
   _perms_nl=""
   _perm_count=0

   while [ $# -gt 0 ]; do
      case "$1" in
         --sub)
            [ $# -ge 2 ] || { echo "ERROR: --sub requires an argument." >&2; exit 2; }
            _sub="$2"; shift 2 ;;
         --sub=*)
            _sub="${1#*=}"; shift ;;
         --perm)
            [ $# -ge 2 ] || { echo "ERROR: --perm requires an argument." >&2; exit 2; }
            if [ "${_perm_count}" = "0" ]; then
               _perms_nl="$2"
            else
               _perms_nl="${_perms_nl}
$2"
            fi
            _perm_count=$((_perm_count + 1))
            shift 2 ;;
         --perm=*)
            _v="${1#*=}"
            if [ "${_perm_count}" = "0" ]; then
               _perms_nl="${_v}"
            else
               _perms_nl="${_perms_nl}
${_v}"
            fi
            _perm_count=$((_perm_count + 1))
            shift ;;
         --ttl)
            [ $# -ge 2 ] || { echo "ERROR: --ttl requires an argument." >&2; exit 2; }
            _ttl="$2"; shift 2 ;;
         --ttl=*)
            _ttl="${1#*=}"; shift ;;
         -h|--help)
            usage; exit 0 ;;
         *)
            echo "ERROR: unknown option for create: $1" >&2; exit 2 ;;
      esac
   done

   if [ "${_perm_count}" = "0" ]; then
      _perms_nl="default:admin"
   fi

   # Helpful warning if user passes system:* instead of temporal-system:*
   case "${_perms_nl}" in
      system:*|*"
system:"*)
         echo "WARNING: Temporal's default JWT claim mapper uses 'temporal-system:<role>' (not 'system:<role>') for cluster-wide system permissions." >&2
         ;;
   esac

   sign_jwt "${_sub}" "${_ttl}" "${_perms_nl}"
}

cmd_rotate ()
{
   _emit=0
   _write_file=""
   _quiet=0
   _sub="synology-temporal"
   _ttl="365d"
   _perms_nl=""
   _perm_count=0

   while [ $# -gt 0 ]; do
      case "$1" in
         --emit)
            _emit=1; shift ;;
         --write-file)
            [ $# -ge 2 ] || { echo "ERROR: --write-file requires a path argument." >&2; exit 2; }
            _write_file="$2"; shift 2 ;;
         --write-file=*)
            _write_file="${1#*=}"; shift ;;
         --sub)
            [ $# -ge 2 ] || { echo "ERROR: --sub requires an argument." >&2; exit 2; }
            _sub="$2"; shift 2 ;;
         --sub=*)
            _sub="${1#*=}"; shift ;;
         --perm)
            [ $# -ge 2 ] || { echo "ERROR: --perm requires an argument." >&2; exit 2; }
            if [ "${_perm_count}" = "0" ]; then
               _perms_nl="$2"
            else
               _perms_nl="${_perms_nl}
$2"
            fi
            _perm_count=$((_perm_count + 1))
            shift 2 ;;
         --perm=*)
            _v="${1#*=}"
            if [ "${_perm_count}" = "0" ]; then
               _perms_nl="${_v}"
            else
               _perms_nl="${_perms_nl}
${_v}"
            fi
            _perm_count=$((_perm_count + 1))
            shift ;;
         --ttl)
            [ $# -ge 2 ] || { echo "ERROR: --ttl requires an argument." >&2; exit 2; }
            _ttl="$2"; shift 2 ;;
         --ttl=*)
            _ttl="${1#*=}"; shift ;;
         -q|--quiet)
            _quiet=1; shift ;;
         -h|--help)
            usage; exit 0 ;;
         *)
            echo "ERROR: unknown option for rotate: $1" >&2; exit 2 ;;
      esac
   done

   if [ "${_perm_count}" = "0" ]; then
      _perms_nl="default:admin"
   fi

   generate_keypair
   _kid="$(tr -d '\r\n' < "${KID_FILE}")"

   if [ "${_emit}" = "1" ] || [ -n "${_write_file}" ]; then
      _token="$(sign_jwt "${_sub}" "${_ttl}" "${_perms_nl}")"
      if [ -n "${_write_file}" ]; then
         _tmp_tok="${_write_file}.tmp.$$"
         printf '%s\n' "${_token}" > "${_tmp_tok}"
         mv -f "${_tmp_tok}" "${_write_file}"
      fi
      if [ "${_emit}" = "1" ]; then
         printf '%s\n' "${_token}"
      elif [ "${_quiet}" = "0" ]; then
         echo "Rotated JWT signing key (kid=${_kid}) and wrote new token to ${_write_file}."
      fi
   else
      if [ "${_quiet}" = "0" ]; then
         echo "Rotated JWT signing key and JWKS (kid=${_kid}). All previous tokens will be rejected after JWKS refresh or service restart."
      fi
   fi
}

cmd_status ()
{
   while [ $# -gt 0 ]; do
      case "$1" in
         -h|--help) usage; exit 0 ;;
         *) echo "ERROR: unknown option for status: $1" >&2; exit 2 ;;
      esac
   done

   echo "JWT directory:  ${JWT_DIR}"
   if [ -r "${KID_FILE}" ]; then
      echo "Active kid:     $(tr -d '\r\n' < "${KID_FILE}")"
   else
      echo "Active kid:     (not initialized)"
   fi
   if [ -f "${JWKS_FILE}" ]; then
      echo "JWKS file:      ${JWKS_FILE} (present)"
   else
      echo "JWKS file:      ${JWKS_FILE} (missing)"
   fi
   if [ -f "${PRIVATE_KEY_FILE}" ]; then
      _key_perm="$(ls -ld "${PRIVATE_KEY_FILE}" 2>/dev/null | awk '{print $1, $3, $4}')"
      echo "Private key:    ${PRIVATE_KEY_FILE} (${_key_perm})"
   else
      echo "Private key:    ${PRIVATE_KEY_FILE} (missing)"
   fi
}

if [ $# -lt 1 ]; then
   usage >&2
   exit 2
fi

_cmd="$1"
shift
case "${_cmd}" in
   init)   cmd_init "$@" ;;
   rotate) cmd_rotate "$@" ;;
   create) cmd_create "$@" ;;
   status) cmd_status "$@" ;;
   -h|--help|help) usage; exit 0 ;;
   *)
      echo "ERROR: unknown command: ${_cmd}" >&2
      usage >&2
      exit 2
      ;;
esac
