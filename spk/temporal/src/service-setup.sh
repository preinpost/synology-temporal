# shellcheck shell=sh
# shellcheck disable=SC2034  # variables are consumed by the spksrc framework
# Temporal service setup (sourced by the spksrc generic installer and start-stop-status)

INST_ETC="${INST_ETC:-/var/packages/${SYNOPKG_PKGNAME}/etc}"
INST_VARIABLES="${INST_ETC}/installer-variables"
ENV_VARIABLES="${SYNOPKG_PKGVAR}/environment-variables"
JWT_WIZARD_CONF="${SYNOPKG_PKGVAR}/jwt-wizard.conf"
JWT_DIR="${SYNOPKG_PKGVAR}/jwt"
JWT_PRIVATE_KEY_FILE="${JWT_DIR}/private-key.pem"
JWT_KID_FILE="${JWT_DIR}/kid"
JWT_JWKS_FILE="${JWT_DIR}/jwks.json"
LITESTREAM_CONFIG="${SYNOPKG_PKGVAR}/litestream.yml"
LITESTREAM_WIZARD_CONF="${SYNOPKG_PKGVAR}/litestream-wizard.conf"
LITESTREAM_ACCESS_KEY_FILE="${SYNOPKG_PKGVAR}/litestream_access_key"
LITESTREAM_SECRET_KEY_FILE="${SYNOPKG_PKGVAR}/litestream_secret_key"
LITESTREAM_WIZARD_MARKER="# Managed by Synology Temporal wizard"

SVC_BACKGROUND=y
SVC_WRITE_PID=y
SVC_WAIT_TIMEOUT=30
SVC_CWD="${SYNOPKG_PKGVAR}"

# spksrc's installer.dsm7 executes `eval ${FUNC} 2>&1 | install_log`, which runs
# service_postinst in a pipeline subshell and discards its non-zero exit code
# (and postinst unconditionally ends with `exit 0`). Override call_func when
# sourced by installer.dsm7 (identified by install_log being a function) so a
# failing service_postinst still logs via install_log AND aborts postinst with
# its real non-zero exit code, allowing DSM Package Center to display the error
# written to SYNOPKG_TEMP_LOGFILE and roll back cleanly.
if type install_log 2>/dev/null | grep -q 'function' 2>/dev/null; then
   call_func ()
   {
      FUNC=$1
      if type "${FUNC}" 2>/dev/null | grep -q 'function' 2>/dev/null; then
         install_log "Begin ${FUNC}"
         LOG=$2
         ARG=$3
         if [ -z "${LOG}" ]; then
            if [ -z "${ARG}" ]; then
               eval "${FUNC}"
            else
               eval "${FUNC}" "${ARG}"
            fi
         elif [ "${FUNC}" = "service_postinst" ]; then
            _rc_dir="${SYNOPKG_PKGVAR:-/tmp}"
            [ -d "${_rc_dir}" ] && [ -w "${_rc_dir}" ] || _rc_dir="/tmp"
            _rc_file="${_rc_dir}/.postinst-rc.$$"
            rm -f "${_rc_file}" 2>/dev/null || true
            {
               (
                  if [ -z "${ARG}" ]; then
                     eval "${FUNC}"
                  else
                     eval "${FUNC}" "${ARG}"
                  fi
               )
               echo "$?" > "${_rc_file}"
            } 2>&1 | ${LOG}
            _rc=0
            if [ -r "${_rc_file}" ]; then
               _rc="$(cat "${_rc_file}" 2>/dev/null || echo 0)"
               rm -f "${_rc_file}" 2>/dev/null || true
            fi
            if [ "${_rc}" != "0" ]; then
               install_log "End ${FUNC} (failed with exit code ${_rc})"
               exit "${_rc}"
            fi
         else
            if [ -z "${ARG}" ]; then
               eval "${FUNC}" 2>&1 | ${LOG}
            else
               eval "${FUNC}" "${ARG}" 2>&1 | ${LOG}
            fi
         fi
         install_log "End ${FUNC}"
      fi
   }
fi

# Write a credential file readable by the service user only (mode 600, no
# trailing newline). Storing bare secrets in dedicated files avoids shell/YAML
# escaping issues for special characters ($, ", ', =, #, \) and keeps them out
# of installer-variables and process arguments.
write_secret_file ()
{
   _file="$1"
   _value="$2"
   _tmp="${_file}.tmp.$$"
   (umask 077; printf '%s' "${_value}" > "${_tmp}")
   chmod 600 "${_tmp}"
   mv -f "${_tmp}" "${_file}"
   chmod 600 "${_file}"
}

# Strip CR/LF and wrap a string in YAML single quotes (doubling any internal ').
yaml_quote ()
{
   _val="$(printf '%s' "$1" | tr -d '\r\n')"
   _out=""
   while :; do
      case "${_val}" in
         *\'*)
            _out="${_out}${_val%%\'*}''"
            _val="${_val#*\'}"
            ;;
         *)
            _out="${_out}${_val}"
            break
            ;;
      esac
   done
   printf "'%s'" "${_out}"
}

# Update or append a single KEY=VALUE line in an environment file without
# clobbering any other user settings or comments (POSIX sh, portable).
set_env_var ()
{
   _file="$1"
   _key="$2"
   _val="$3"
   [ -f "${_file}" ] || return 0
   _tmp="${_file}.tmp.$$"
   _found=0
   : > "${_tmp}"
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         "${_key}="*|[[:space:]]*"${_key}="*|"${_key}"[[:space:]]*=*|[[:space:]]*"${_key}"[[:space:]]*=*)
            if [ "${_found}" = "0" ]; then
               printf '%s=%s\n' "${_key}" "${_val}" >> "${_tmp}"
               _found=1
            fi
            ;;
         *)
            printf '%s\n' "${_line}" >> "${_tmp}"
            ;;
      esac
   done < "${_file}"
   if [ "${_found}" = "0" ]; then
      printf '\n%s=%s\n' "${_key}" "${_val}" >> "${_tmp}"
   fi
   mv -f "${_tmp}" "${_file}"
}

write_jwt_wizard_conf ()
{
   _jw_ttl="$1"
   _jw_scope="$2"
   _jw_ext_jwks="$3"
   _jw_tmp="${JWT_WIZARD_CONF}.tmp.$$"
   {
      printf '# Non-secret JWT wizard settings (used to pre-fill the upgrade wizard).\n'
      printf 'JWT_TTL=%s\n' "${_jw_ttl}"
      printf 'JWT_SCOPE=%s\n' "${_jw_scope}"
      printf 'JWT_EXTERNAL_JWKS=%s\n' "${_jw_ext_jwks}"
   } > "${_jw_tmp}"
   chmod 644 "${_jw_tmp}"
   mv -f "${_jw_tmp}" "${JWT_WIZARD_CONF}"
}

parse_ttl_to_secs ()
{
   _pts_ttl="$1"
   _pts_unit=""
   _pts_num=""
   case "${_pts_ttl}" in
      *d) _pts_unit="d"; _pts_num="${_pts_ttl%d}" ;;
      *h) _pts_unit="h"; _pts_num="${_pts_ttl%h}" ;;
      *m) _pts_unit="m"; _pts_num="${_pts_ttl%m}" ;;
      *s) _pts_unit="s"; _pts_num="${_pts_ttl%s}" ;;
      *)  _pts_unit="s"; _pts_num="${_pts_ttl}" ;;
   esac
   case "${_pts_num}" in
      ''|*[!0-9]*) printf '0'; return 0 ;;
   esac
   while [ "${#_pts_num}" -gt 1 ]; do
      case "${_pts_num}" in
         0*) _pts_num="${_pts_num#0}" ;;
         *) break ;;
      esac
   done
   case "${_pts_unit}" in
      d) printf '%s' $(( _pts_num * 86400 )) ;;
      h) printf '%s' $(( _pts_num * 3600 )) ;;
      m) printf '%s' $(( _pts_num * 60 )) ;;
      s) printf '%s' "${_pts_num}" ;;
   esac
}

format_utc_epoch ()
{
   _fe_epoch="$1"
   _fe_out="$(date -u -d "@${_fe_epoch}" +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)"
   if [ -z "${_fe_out}" ]; then
      _fe_out="$(date -u -r "${_fe_epoch}" +'%Y-%m-%dT%H:%M:%SZ' 2>/dev/null || true)"
   fi
   if [ -z "${_fe_out}" ]; then
      _fe_out="epoch:${_fe_epoch}"
   fi
   printf '%s' "${_fe_out}"
}

# Deliver the minted JWT API key to the user's DSM shared folder so it can be
# retrieved via File Station without SSH. Deleting this file later does NOT
# revoke the token.
write_api_key_file ()
{
   _ak_dest="$1"
   _ak_token="$2"
   _ak_kid="$3"
   _ak_perm="$4"
   _ak_ttl="$5"

   _ak_now="$(date -u +'%s')"
   _ak_issued="$(format_utc_epoch "${_ak_now}")"
   _ak_ttl_secs="$(parse_ttl_to_secs "${_ak_ttl}")"
   if [ "${_ak_ttl_secs}" -gt 0 ] 2>/dev/null; then
      _ak_exp_epoch=$(( _ak_now + _ak_ttl_secs ))
      _ak_expires="$(format_utc_epoch "${_ak_exp_epoch}") (${_ak_ttl})"
   else
      _ak_expires="${_ak_ttl}"
   fi

   _ak_tmp="${_ak_dest}.tmp.$$"
   {
      printf '# Synology Temporal JWT API Key\n'
      printf '#\n'
      printf '# Issued:   %s\n' "${_ak_issued}"
      printf '# Expires:  %s\n' "${_ak_expires}"
      printf '# Key ID:   %s\n' "${_ak_kid}"
      printf '# Scope:    %s\n' "${_ak_perm}"
      printf '#\n'
      printf '# NEXT STEPS (No SSH required):\n'
      printf '#   1. Copy the JWT token on the line below into your worker/client TEMPORAL_API_KEY.\n'
      printf '#   2. Delete this temporal-api-key.txt file in DSM File Station after copying.\n'
      printf '#      (Deleting this file does NOT revoke the token.)\n'
      printf '#   3. To revoke all tokens and generate a new one, reinstall the SPK (upgrade wizard)\n'
      printf '#      and check "Rotate signing key and issue a new temporal-api-key.txt".\n'
      printf '#\n'
      printf '# SECURITY REMINDER:\n'
      printf '#   A JWT is a bearer token. Expose ports 7233/7243 externally ONLY behind TLS\n'
      printf '#   (for example, Cloudflare Tunnel gRPC or DSM Reverse Proxy HTTPS).\n'
      printf '#   The Web UI (port 8233) continues to work locally via loopback internal-frontend.\n'
      printf '#\n'
      printf '# EXAMPLES:\n'
      printf '#   # Worker / SDK environment variable:\n'
      printf '#   export TEMPORAL_API_KEY="<PASTE_TOKEN_BELOW>"\n'
      printf '#\n'
      printf '#   # Temporal CLI over TLS (Cloudflare Tunnel / DSM Reverse Proxy):\n'
      printf '#   temporal workflow list --address temporal.example.com:443 --api-key "<PASTE_TOKEN_BELOW>"\n'
      printf '#\n'
      printf '#   # Temporal CLI on local LAN (plaintext port 7233; --api-key auto-enables TLS unless --tls=false):\n'
      printf '#   temporal workflow list --address <NAS>:7233 --tls=false --api-key "<PASTE_TOKEN_BELOW>"\n'
      printf '#\n'
      printf '#   # Temporal HTTP API (port 7243):\n'
      printf '#   curl -H "Authorization: Bearer <PASTE_TOKEN_BELOW>" http://<NAS>:7243/api/v1/namespaces/default\n'
      printf '\n'
      printf '%s\n' "${_ak_token}"
   } > "${_ak_tmp}"
   chmod 644 "${_ak_tmp}"
   mv -f "${_ak_tmp}" "${_ak_dest}"
}

write_litestream_wizard_conf ()
{
   _endpoint="$1"
   _bucket="$2"
   _path="$3"
   _region="$4"
   _force_path_style="$5"
   _tmp="${LITESTREAM_WIZARD_CONF}.tmp.$$"
   {
      printf '# Non-secret Litestream S3 wizard settings (used to pre-fill the upgrade wizard).\n'
      printf 'LITESTREAM_S3_ENDPOINT=%s\n' "${_endpoint}"
      printf 'LITESTREAM_S3_BUCKET=%s\n' "${_bucket}"
      printf 'LITESTREAM_S3_PATH=%s\n' "${_path}"
      printf 'LITESTREAM_S3_REGION=%s\n' "${_region}"
      printf 'LITESTREAM_S3_FORCE_PATH_STYLE=%s\n' "${_force_path_style}"
   } > "${_tmp}"
   chmod 644 "${_tmp}"
   mv -f "${_tmp}" "${LITESTREAM_WIZARD_CONF}"
}

write_litestream_yml ()
{
   _endpoint="$1"
   _bucket="$2"
   _path="$3"
   _region="$4"
   _force_path_style="$5"

   if [ -n "${_path}" ]; then
      _db_path="${_path}/temporal.db"
      _vis_path="${_path}/temporal_visibility.db"
   else
      _db_path="temporal.db"
      _vis_path="temporal_visibility.db"
   fi

   _q_bucket="$(yaml_quote "${_bucket}")"
   _q_db_path="$(yaml_quote "${_db_path}")"
   _q_vis_path="$(yaml_quote "${_vis_path}")"
   _q_region="$(yaml_quote "${_region}")"
   _q_endpoint=""
   [ -n "${_endpoint}" ] && _q_endpoint="$(yaml_quote "${_endpoint}")"

   # Back up a hand-edited litestream.yml (active replica, without wizard marker)
   if [ -f "${LITESTREAM_CONFIG}" ]; then
      _first_line="$(head -n 1 "${LITESTREAM_CONFIG}" 2>/dev/null || true)"
      if [ "${_first_line}" != "${LITESTREAM_WIZARD_MARKER}" ] && grep -qE '^[[:space:]]*type:[[:space:]]*[^#[:space:]]' "${LITESTREAM_CONFIG}" 2>/dev/null; then
         cp -f "${LITESTREAM_CONFIG}" "${LITESTREAM_CONFIG}.bak"
         echo "Backed up existing custom ${LITESTREAM_CONFIG} to ${LITESTREAM_CONFIG}.bak"
      fi
   fi

   _tmp="${LITESTREAM_CONFIG}.tmp.$$"
   {
      printf '%s\n' "${LITESTREAM_WIZARD_MARKER}"
      printf '# Re-run the upgrade wizard (reinstall the same SPK) to update S3 settings,\n'
      printf '# or remove the header line above to manage this file manually.\n'
      printf '# Credentials are loaded from mode 600 files (litestream_access_key /\n'
      printf '# litestream_secret_key) or litestream.env in /var/packages/temporal/var/.\n'
      printf '# ${SHARE_PATH} is exported by temporal-launcher.sh at runtime.\n'
      printf '\n'
      printf 'dbs:\n'
      printf '  - path: ${SHARE_PATH}/temporal.db\n'
      printf '    replica:\n'
      printf '      type: s3\n'
      printf '      bucket: %s\n' "${_q_bucket}"
      printf '      path: %s\n' "${_q_db_path}"
      printf '      region: %s\n' "${_q_region}"
      if [ -n "${_q_endpoint}" ]; then
         printf '      endpoint: %s\n' "${_q_endpoint}"
      fi
      printf '      force-path-style: %s\n' "${_force_path_style}"
      printf '      sync-interval: 10s\n'
      printf '\n'
      printf '  - path: ${SHARE_PATH}/temporal_visibility.db\n'
      printf '    replica:\n'
      printf '      type: s3\n'
      printf '      bucket: %s\n' "${_q_bucket}"
      printf '      path: %s\n' "${_q_vis_path}"
      printf '      region: %s\n' "${_q_region}"
      if [ -n "${_q_endpoint}" ]; then
         printf '      endpoint: %s\n' "${_q_endpoint}"
      fi
      printf '      force-path-style: %s\n' "${_force_path_style}"
      printf '      sync-interval: 10s\n'
   } > "${_tmp}"
   chmod 644 "${_tmp}"
   mv -f "${_tmp}" "${LITESTREAM_CONFIG}"
}

# Runs on both fresh install and upgrade (after save_wizard_variables and
# syno_sync_var_folder in spksrc's installer.dsm7).
service_postinst ()
{
   # SHARE_PATH is resolved by spksrc from wizard_data_directory and saved to
   # installer-variables right before service_postinst; litestream.yml uses
   # ${SHARE_PATH} which Litestream expands dynamically at startup.
   if [ "${wizard_litestream_enable:-}" = "true" ]; then
      set_env_var "${ENV_VARIABLES}" "LITESTREAM_ENABLED" "true"

      # Store wizard-provided credentials in mode 600 files (blank on upgrade
      # keeps existing key files untouched).
      if [ -n "${wizard_litestream_access_key:-}" ]; then
         write_secret_file "${LITESTREAM_ACCESS_KEY_FILE}" "${wizard_litestream_access_key}"
      fi
      if [ -n "${wizard_litestream_secret_key:-}" ]; then
         write_secret_file "${LITESTREAM_SECRET_KEY_FILE}" "${wizard_litestream_secret_key}"
      fi

      _ls_bucket="$(printf '%s' "${wizard_litestream_bucket:-}" | tr -d '\r\n')"
      if [ -n "${_ls_bucket}" ]; then
         _ls_endpoint="$(printf '%s' "${wizard_litestream_endpoint:-}" | tr -d '\r\n')"
         _ls_path="$(printf '%s' "${wizard_litestream_path:-}" | tr -d '\r\n')"
         while [ "${_ls_path#/}" != "${_ls_path}" ]; do _ls_path="${_ls_path#/}"; done
         while [ "${_ls_path%/}" != "${_ls_path}" ]; do _ls_path="${_ls_path%/}"; done
         _ls_region="$(printf '%s' "${wizard_litestream_region:-}" | tr -d '\r\n')"
         [ -z "${_ls_region}" ] && _ls_region="us-east-1"
         if [ "${wizard_litestream_force_path_style:-}" = "true" ]; then
            _ls_fps="true"
         else
            _ls_fps="false"
         fi

         write_litestream_wizard_conf "${_ls_endpoint}" "${_ls_bucket}" "${_ls_path}" "${_ls_region}" "${_ls_fps}"
         write_litestream_yml "${_ls_endpoint}" "${_ls_bucket}" "${_ls_path}" "${_ls_region}" "${_ls_fps}"
         echo "Configured Litestream S3 backup (bucket=${_ls_bucket}, path=${_ls_path:-<root>}, region=${_ls_region}, force-path-style=${_ls_fps})."
      else
         echo "Litestream enabled; keeping existing ${LITESTREAM_CONFIG} (no S3 bucket specified in wizard)."
      fi

      if [ "${wizard_litestream_test:-}" = "true" ]; then
         _test_bin="${SYNOPKG_PKGDEST}/bin/temporal-litestream-test"
         if [ -x "${_test_bin}" ]; then
            echo "Testing Litestream S3 connection..."
            _test_out_dir="${SYNOPKG_PKGVAR:-/tmp}"
            [ -d "${_test_out_dir}" ] && [ -w "${_test_out_dir}" ] || _test_out_dir="/tmp"
            _test_out_file="${_test_out_dir}/.litestream-test-out.$$"
            _test_rc=0
            SHARE_PATH="${SHARE_PATH:-}" \
            SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST}" \
            SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR}" \
            INST_ETC="${INST_ETC}" \
               "${_test_bin}" --quiet > "${_test_out_file}" 2>&1 || _test_rc=$?
            if [ "${_test_rc}" != "0" ]; then
               _err_msg="$(cat "${_test_out_file}" 2>/dev/null || true)"
               rm -f "${_test_out_file}" 2>/dev/null || true
               echo "ERROR: Litestream S3 connection test failed (exit code ${_test_rc})."
               [ -n "${_err_msg}" ] && printf '%s\n' "${_err_msg}"
               if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
                  {
                     printf 'Litestream S3 connection test failed. Installation aborted.\n'
                     [ -n "${_err_msg}" ] && printf '%s\n' "${_err_msg}"
                     printf 'Uncheck "Test S3 connection during installation" to skip this check when offline.\n'
                  } >> "${SYNOPKG_TEMP_LOGFILE}"
               fi
               exit 1
            fi
            rm -f "${_test_out_file}" 2>/dev/null || true
            echo "Litestream S3 connection test passed."
         else
            echo "WARNING: ${_test_bin} not found; skipping S3 connection test."
         fi
      fi
   elif [ "${wizard_litestream_enable:-}" = "false" ]; then
      # Explicitly unchecked in wizard: disable Litestream while preserving
      # existing litestream.yml, litestream-wizard.conf, and key files.
      set_env_var "${ENV_VARIABLES}" "LITESTREAM_ENABLED" "false"
      echo "Litestream continuous S3 backup is disabled (existing config/keys preserved if any)."
   fi

   # Resolve SHARE_PATH fallback from installer-variables if not already set
   _post_share_path="${SHARE_PATH:-}"
   if [ -z "${_post_share_path}" ] && [ -r "${INST_VARIABLES}" ]; then
      while IFS= read -r _iv_line || [ -n "${_iv_line}" ]; do
         case "${_iv_line}" in
            SHARE_PATH=*) _post_share_path="${_iv_line#SHARE_PATH=}" ;;
         esac
      done < "${INST_VARIABLES}"
   fi

   # Configure optional JWT API key authentication
   if [ "${wizard_jwt_enable:-}" = "true" ]; then
      set_env_var "${ENV_VARIABLES}" "TEMPORAL_AUTH_MODE" "jwt"

      _jwt_ttl="$(printf '%s' "${wizard_jwt_ttl:-365d}" | tr -d '\r\n[:space:]')"
      [ -z "${_jwt_ttl}" ] && _jwt_ttl="365d"
      if [ "${wizard_jwt_scope_system:-}" = "true" ]; then
         _jwt_scope="system"
         _jwt_perm="temporal-system:admin"
      else
         _jwt_scope="default"
         _jwt_perm="default:admin"
      fi
      _jwt_ext_jwks="$(printf '%s' "${wizard_jwt_external_jwks:-}" | tr -d '\r\n[:space:]')"

      write_jwt_wizard_conf "${_jwt_ttl}" "${_jwt_scope}" "${_jwt_ext_jwks}"

      if [ -n "${_jwt_ext_jwks}" ]; then
         set_env_var "${ENV_VARIABLES}" "TEMPORAL_JWT_JWKS_URIS" "${_jwt_ext_jwks}"
         echo "Configured JWT API key authentication with external JWKS URI (${_jwt_ext_jwks})."
      else
         if grep -qE '^[[:space:]]*TEMPORAL_JWT_JWKS_URIS[[:space:]]*=' "${ENV_VARIABLES}" 2>/dev/null; then
            set_env_var "${ENV_VARIABLES}" "TEMPORAL_JWT_JWKS_URIS" ""
         fi

         _token_bin="${SYNOPKG_PKGDEST}/bin/temporal-token"
         if [ ! -x "${_token_bin}" ]; then
            echo "ERROR: ${_token_bin} not found or not executable."
            if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
               printf 'JWT setup failed: %s not found.\n' "${_token_bin}" >> "${SYNOPKG_TEMP_LOGFILE}"
            fi
            exit 1
         fi

         _jwt_should_mint=0
         _jwt_action=""
         if [ "${wizard_jwt_rotate:-}" = "true" ]; then
            _jwt_action="rotate"
            _jwt_should_mint=1
         elif [ ! -s "${JWT_PRIVATE_KEY_FILE}" ]; then
            _jwt_action="init"
            _jwt_should_mint=1
         else
            _jwt_action="keep"
            _jwt_should_mint=0
         fi

         if [ "${_jwt_action}" = "rotate" ]; then
            if ! SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST}" SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR}" \
               "${_token_bin}" rotate --quiet; then
               echo "ERROR: failed to rotate JWT signing key."
               if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
                  printf 'JWT key rotation failed during installation. See /var/log/packages/temporal.log.\n' >> "${SYNOPKG_TEMP_LOGFILE}"
               fi
               exit 1
            fi
         else
            if ! SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST}" SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR}" \
               "${_token_bin}" init --quiet; then
               echo "ERROR: failed to initialize JWT signing key."
               if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
                  printf 'JWT key initialization failed during installation. See /var/log/packages/temporal.log.\n' >> "${SYNOPKG_TEMP_LOGFILE}"
               fi
               exit 1
            fi
         fi

         _jwt_kid="$(tr -d '\r\n' < "${JWT_KID_FILE}" 2>/dev/null || true)"
         if [ "${_jwt_should_mint}" = "1" ]; then
            _jwt_token="$(SYNOPKG_PKGDEST="${SYNOPKG_PKGDEST}" SYNOPKG_PKGVAR="${SYNOPKG_PKGVAR}" \
               "${_token_bin}" create --sub "synology-temporal" --perm "${_jwt_perm}" --ttl "${_jwt_ttl}")" || {
               echo "ERROR: failed to mint initial JWT API key."
               if [ -n "${SYNOPKG_TEMP_LOGFILE:-}" ]; then
                  printf 'Failed to generate JWT API key during installation.\n' >> "${SYNOPKG_TEMP_LOGFILE}"
               fi
               exit 1
            }

            if [ -n "${_post_share_path}" ] && [ -d "${_post_share_path}" ] && [ -w "${_post_share_path}" ]; then
               _key_out="${_post_share_path}/temporal-api-key.txt"
               write_api_key_file "${_key_out}" "${_jwt_token}" "${_jwt_kid}" "${_jwt_perm}" "${_jwt_ttl}"
               if [ "${_jwt_action}" = "rotate" ]; then
                  echo "Rotated JWT signing key (kid=${_jwt_kid}, scope=${_jwt_perm}, ttl=${_jwt_ttl}) and wrote new token to ${_key_out}."
               else
                  echo "Initialized JWT signing key (kid=${_jwt_kid}, scope=${_jwt_perm}, ttl=${_jwt_ttl}) and wrote initial token to ${_key_out}."
               fi
            else
               echo "WARNING: shared folder '${_post_share_path}' is not writable during postinst; could not write temporal-api-key.txt."
               echo "WARNING: run 'sudo -u sc-temporal temporal-token create --perm ${_jwt_perm} --ttl ${_jwt_ttl}' over SSH to mint a token."
            fi
            unset _jwt_token
         else
            echo "JWT authentication enabled; preserving existing signing key (kid=${_jwt_kid}) without recreating temporal-api-key.txt."
         fi
      fi
   elif [ "${wizard_jwt_enable:-}" = "false" ]; then
      set_env_var "${ENV_VARIABLES}" "TEMPORAL_AUTH_MODE" "none"
      echo "JWT API key authentication is disabled (existing signing keys preserved if any)."
   fi
}

# Read and export variables from a text file (KEY=VALUE).
# Empty lines and lines starting with # are ignored; surrounding quotes are stripped.
# No shell expansion is performed.
export_variables_from_file ()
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

# The service runs as the package user (sc-temporal) on DSM 7, so plain
# test/touch checks the effective permissions of the service.
check_data_folder ()
{
   _dir="$1"
   _user="$(id -un 2>/dev/null)"
   _uid="$(id -u 2>/dev/null)"
   if [ -z "${_dir}" ]; then
      echo "ERROR: data folder is not set (SHARE_PATH missing in ${INST_VARIABLES})."
      echo "ERROR: run the upgrade wizard (install the same SPK again) and choose the data shared folder."
      return 1
   fi
   if [ ! -d "${_dir}" ]; then
      echo "ERROR: data folder ${_dir} does not exist."
      echo "ERROR: the shared folder may have been deleted, renamed or its volume is not mounted."
      echo "ERROR: restore the shared folder or run the upgrade wizard and choose another one."
      return 1
   fi
   _probe="${_dir}/.temporal-write-test.$$"
   if [ -w "${_dir}" ] && [ -x "${_dir}" ] && (: > "${_probe}") 2>/dev/null; then
      rm -f "${_probe}"
      return 0
   fi
   echo "ERROR: data folder ${_dir} is not writable by the service user ${_user} (uid ${_uid})."
   echo "ERROR: current owner/permissions: $(ls -ld "${_dir}" 2>&1)"
   echo "ERROR: if the package was reinstalled, ${_user} may have a new UID and files still belong to the old one."
   echo "ERROR: fix: Control Panel > Shared Folder > (folder) > Edit > Permissions > System internal user ${_user}: Read/Write,"
   echo "ERROR: then Advanced permissions / 'Apply to this folder, sub-folders and files' (or: chown -R ${_user} ${_dir} as root)."
   return 1
}

service_prestart ()
{
   # SHARE_PATH is stored by the generic installer
   export_variables_from_file "${INST_VARIABLES}"
   _data_path="${SHARE_PATH:-}"

   # user configuration
   export_variables_from_file "${ENV_VARIABLES}"

   # the wizard shared folder is the only source of the data folder
   if [ -n "${SHARE_PATH:-}" ] && [ "${SHARE_PATH:-}" != "${_data_path}" ]; then
      echo "WARNING: SHARE_PATH=${SHARE_PATH} in ${ENV_VARIABLES} is ignored, using the wizard shared folder"
   fi
   if [ -n "${TEMPORAL_DATA_DIR:-}" ] && [ "${TEMPORAL_DATA_DIR:-}" != "${_data_path}" ]; then
      echo "WARNING: TEMPORAL_DATA_DIR=${TEMPORAL_DATA_DIR} in ${ENV_VARIABLES} is ignored, using the wizard shared folder"
   fi
   export SHARE_PATH="${_data_path}"
   unset TEMPORAL_DATA_DIR
   check_data_folder "${SHARE_PATH}" || exit 1

   # Never allow secrets in environment-variables to leak to temporal-server or ui-server;
   # Litestream credentials are loaded in an isolated subshell from litestream.env / key files.
   unset LITESTREAM_ACCESS_KEY_ID LITESTREAM_SECRET_ACCESS_KEY AWS_ACCESS_KEY_ID AWS_SECRET_ACCESS_KEY

   export SYNOPKG_PKGDEST SYNOPKG_PKGVAR
   export HOME="${SYNOPKG_PKGVAR}"

   SERVICE_COMMAND="${SYNOPKG_PKGDEST}/bin/temporal-launcher.sh"
}
