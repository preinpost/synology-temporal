#!/bin/bash
# Upgrade wizard: pre-populates the current data shared folder, non-secret JWT
# authentication settings, and non-secret Litestream S3 settings. Secrets and
# private keys are never read or pre-filled.

INST_ETC="${INST_ETC:-/var/packages/${SYNOPKG_PKGNAME}/etc}"
INST_VARIABLES="${INST_ETC}/installer-variables"
PKG_VAR="${SYNOPKG_PKGVAR:-/var/packages/${SYNOPKG_PKGNAME}/var}"
ENV_VARIABLES="${PKG_VAR}/environment-variables"
JWT_WIZARD_CONF="${PKG_VAR}/jwt-wizard.conf"
LS_WIZARD_CONF="${PKG_VAR}/litestream-wizard.conf"
LS_CONFIG="${PKG_VAR}/litestream.yml"
LS_WIZARD_MARKER="# Managed by Synology Temporal wizard"

SHARE_NAME=""
JWT_ENABLED_BOOL="false"
JWT_TTL="365d"
JWT_SCOPE="default"
JWT_EXTERNAL_JWKS=""
ENV_JWT_JWKS_URIS=""

LS_ENABLED_BOOL="false"
LS_ENDPOINT=""
LS_BUCKET=""
LS_PATH=""
LS_HAS_PATH=0
LS_REGION=""
LS_FORCE_PATH_STYLE_BOOL="true"
HAS_CUSTOM_LS_YML=0

# Escape arbitrary text for safe inclusion in a JSON string literal.
json_escape ()
{
   local s="$1"
   s="${s//\\/\\\\}"
   s="${s//\"/\\\"}"
   s="${s//$'\t'/\\t}"
   s="${s//$'\r'/}"
   s="${s//$'\n'/}"
   printf '%s' "${s}"
}

strip_yaml_scalar ()
{
   local v="$1"
   # trim leading whitespace
   v="${v#"${v%%[![:space:]]*}"}"
   # strip inline comment only if unquoted
   case "${v}" in
      \"*\")
         v="${v#\"}"
         v="${v%\"}"
         ;;
      \'*\')
         v="${v#\'}"
         v="${v%\'}"
         v="${v//\'\'/\'}"
         ;;
      *)
         v="${v%%[[:space:]]#*}"
         v="${v%"${v##*[![:space:]]}"}"
         ;;
   esac
   printf '%s' "${v}"
}

# Reload share name stored by the installer (never source untrusted files)
if [ -r "${INST_VARIABLES}" ]; then
   while IFS= read -r _line || [ -n "${_line}" ]; do
      _key="${_line%%=*}"
      _value="${_line#*=}"
      case "${_key}" in
         SHARE_NAME) SHARE_NAME="${_value}" ;;
         SHARE_PATH) [ -z "${SHARE_NAME}" ] && SHARE_NAME="$(basename "${_value}")" ;;
      esac
   done < "${INST_VARIABLES}"
fi
[ -z "${SHARE_NAME}" ] && SHARE_NAME="temporal"

# Check current JWT & Litestream state in environment-variables
if [ -r "${ENV_VARIABLES}" ]; then
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         ''|'#'*|[[:space:]]*'#'*) continue ;;
         *=*) ;;
         *) continue ;;
      esac
      _key="${_line%%=*}"
      _key="${_key//[[:space:]]/}"
      _value="${_line#*=}"
      case "${_value}" in
         \"*\") _value="${_value#\"}"; _value="${_value%\"}" ;;
         \'*\') _value="${_value#\'}"; _value="${_value%\'}" ;;
      esac
      case "${_key}" in
         TEMPORAL_AUTH_MODE)
            if [ "${_value}" = "jwt" ]; then
               JWT_ENABLED_BOOL="true"
            else
               JWT_ENABLED_BOOL="false"
            fi
            ;;
         TEMPORAL_JWT_JWKS_URIS)
            ENV_JWT_JWKS_URIS="${_value}"
            ;;
         LITESTREAM_ENABLED)
            if [ "${_value}" = "true" ]; then
               LS_ENABLED_BOOL="true"
            else
               LS_ENABLED_BOOL="false"
            fi
            ;;
      esac
   done < "${ENV_VARIABLES}"
fi

# Load non-secret JWT wizard config if present
if [ -r "${JWT_WIZARD_CONF}" ]; then
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         ''|'#'*|[[:space:]]*'#'*) continue ;;
         *=*) ;;
         *) continue ;;
      esac
      _key="${_line%%=*}"
      _key="${_key//[[:space:]]/}"
      _value="${_line#*=}"
      case "${_key}" in
         JWT_TTL)           [ -n "${_value}" ] && JWT_TTL="${_value}" ;;
         JWT_SCOPE)         [ -n "${_value}" ] && JWT_SCOPE="${_value}" ;;
         JWT_EXTERNAL_JWKS) JWT_EXTERNAL_JWKS="${_value}" ;;
      esac
   done < "${JWT_WIZARD_CONF}"
elif [ -n "${ENV_JWT_JWKS_URIS}" ]; then
   # Fallback if user configured a single external http(s) JWKS URL manually
   case "${ENV_JWT_JWKS_URIS}" in
      http://*|https://*)
         case "${ENV_JWT_JWKS_URIS}" in
            *,*) ;;
            *) JWT_EXTERNAL_JWKS="${ENV_JWT_JWKS_URIS}" ;;
         esac
         ;;
   esac
fi

if [ "${JWT_SCOPE}" = "system" ]; then
   JWT_SCOPE_DEFAULT_BOOL="false"
   JWT_SCOPE_SYSTEM_BOOL="true"
else
   JWT_SCOPE_DEFAULT_BOOL="true"
   JWT_SCOPE_SYSTEM_BOOL="false"
fi

# Detect whether litestream.yml is custom hand-edited (non-wizard, active replica)
if [ -r "${LS_CONFIG}" ]; then
   _first_line="$(head -n 1 "${LS_CONFIG}" 2>/dev/null || true)"
   if [ "${_first_line}" != "${LS_WIZARD_MARKER}" ] && grep -qE '^[[:space:]]*type:[[:space:]]*[^#[:space:]]' "${LS_CONFIG}" 2>/dev/null; then
      HAS_CUSTOM_LS_YML=1
   fi
fi

# Load non-secret S3 wizard config if present
if [ -r "${LS_WIZARD_CONF}" ]; then
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         ''|'#'*|[[:space:]]*'#'*) continue ;;
         *=*) ;;
         *) continue ;;
      esac
      _key="${_line%%=*}"
      _key="${_key//[[:space:]]/}"
      _value="${_line#*=}"
      case "${_key}" in
         LITESTREAM_S3_ENDPOINT) LS_ENDPOINT="${_value}" ;;
         LITESTREAM_S3_BUCKET)   LS_BUCKET="${_value}" ;;
         LITESTREAM_S3_PATH)     LS_PATH="${_value}"; LS_HAS_PATH=1 ;;
         LITESTREAM_S3_REGION)   LS_REGION="${_value}" ;;
         LITESTREAM_S3_FORCE_PATH_STYLE)
            if [ "${_value}" = "false" ]; then
               LS_FORCE_PATH_STYLE_BOOL="false"
            else
               LS_FORCE_PATH_STYLE_BOOL="true"
            fi
            ;;
      esac
   done < "${LS_WIZARD_CONF}"
elif [ -r "${LS_CONFIG}" ]; then
   # Fallback: inspect first uncommented S3 replica block in litestream.yml (non-secret fields only)
   _in_replica=0
   _is_s3=0
   while IFS= read -r _line || [ -n "${_line}" ]; do
      case "${_line}" in
         ''|'#'*|[[:space:]]*'#'*) continue ;;
      esac
      case "${_line}" in
         *[[:space:]]replica:*|replica:*)
            if [ "${_in_replica}" = "1" ]; then
               break
            fi
            _in_replica=1
            continue
            ;;
         [[:space:]]*-[[:space:]]path:*)
            if [ "${_in_replica}" = "1" ]; then
               break
            fi
            continue
            ;;
      esac
      if [ "${_in_replica}" = "1" ]; then
         _k="${_line%%:*}"
         _k="${_k//[[:space:]]/}"
         _v="$(strip_yaml_scalar "${_line#*:}")"
         case "${_k}" in
            type)
               if [ "${_v}" = "s3" ]; then
                  _is_s3=1
               else
                  _is_s3=0
                  break
               fi
               ;;
            bucket)
               [ "${_is_s3}" = "1" ] && LS_BUCKET="${_v}"
               ;;
            endpoint)
               [ "${_is_s3}" = "1" ] && LS_ENDPOINT="${_v}"
               ;;
            region)
               [ "${_is_s3}" = "1" ] && LS_REGION="${_v}"
               ;;
            force-path-style)
               if [ "${_is_s3}" = "1" ]; then
                  if [ "${_v}" = "false" ]; then
                     LS_FORCE_PATH_STYLE_BOOL="false"
                  else
                     LS_FORCE_PATH_STYLE_BOOL="true"
                  fi
               fi
               ;;
            path)
               if [ "${_is_s3}" = "1" ]; then
                  case "${_v}" in
                     temporal.db)
                        LS_PATH=""
                        LS_HAS_PATH=1
                        ;;
                     */temporal.db)
                        LS_PATH="${_v%/temporal.db}"
                        LS_HAS_PATH=1
                        ;;
                  esac
               fi
               ;;
         esac
      fi
   done < "${LS_CONFIG}"
fi

[ "${LS_HAS_PATH}" = "0" ] && LS_PATH="temporal"
[ -z "${LS_REGION}" ] && LS_REGION="us-east-1"

if [ "${HAS_CUSTOM_LS_YML}" = "1" ]; then
   BUCKET_ALLOW_BLANK="true"
   BUCKET_REGEX='/^([A-Za-z0-9][A-Za-z0-9._-]{1,62})?$/'
   BUCKET_DESC="Target S3 bucket (leave blank to keep your existing custom litestream.yml untouched; if set, your custom file is backed up to litestream.yml.bak), optional path prefix, and S3 region (use 'auto' for Cloudflare R2)."
else
   BUCKET_ALLOW_BLANK="false"
   BUCKET_REGEX='/^[A-Za-z0-9][A-Za-z0-9._-]{1,62}$/'
   BUCKET_DESC="Target S3 bucket (must already exist), optional path prefix inside the bucket (produces &lt;prefix&gt;/temporal.db and &lt;prefix&gt;/temporal_visibility.db, or temporal.db and temporal_visibility.db if empty), and S3 region (use 'auto' for Cloudflare R2)."
fi

SHARE_NAME_JSON="$(json_escape "${SHARE_NAME}")"
JWT_TTL_JSON="$(json_escape "${JWT_TTL}")"
JWT_EXTERNAL_JWKS_JSON="$(json_escape "${JWT_EXTERNAL_JWKS}")"
LS_ENDPOINT_JSON="$(json_escape "${LS_ENDPOINT}")"
LS_BUCKET_JSON="$(json_escape "${LS_BUCKET}")"
LS_PATH_JSON="$(json_escape "${LS_PATH}")"
LS_REGION_JSON="$(json_escape "${LS_REGION}")"
BUCKET_DESC_JSON="$(json_escape "${BUCKET_DESC}")"
BUCKET_REGEX_JSON="$(json_escape "${BUCKET_REGEX}")"

SHARE_REGEX_JSON="$(json_escape '/^[^<>: */?"]*$/')"
JWT_TTL_REGEX_JSON="$(json_escape '/^[1-9][0-9]*[dhms]$/')"
JWT_JWKS_REGEX_JSON="$(json_escape '/^(https?:\/\/[A-Za-z0-9._~:\/@\[\]?&=%+-]+)?$/')"
ENDPOINT_REGEX_JSON="$(json_escape '/^(https?:\/\/[A-Za-z0-9._~:\/@\[\]-]+)?$/')"
PATH_REGEX_JSON="$(json_escape '/^(?!.*\.\.)[A-Za-z0-9._\/-]*$/')"
REGION_REGEX_JSON="$(json_escape '/^[A-Za-z0-9._-]*$/')"
KEY_OPT_REGEX_JSON="$(json_escape '/^[^\s]*$/')"

STEP1_DEACTIVATE_JS="$(json_escape '{ function findStepByTitle(w, t) { for (var i = 0; i < w.customuiIds.length; i++) { var s = w.getStep(w.customuiIds[i]); if (s && s.headline === t) { return s; } } return null; } function isChecked(s, k) { var c = s ? s.getComponent(k) : null; return !!(c && (c.checked || c.getValue() === true)); } var cur = arguments[0]; var w = cur.owner; var jwtStep = findStepByTitle(w, "JWT API key authentication"); var lsStep = findStepByTitle(w, "Litestream S3 backup"); var notesStep = findStepByTitle(w, "Temporal - Notes"); var jwtOn = isChecked(cur, "wizard_jwt_enable"); var lsOn = isChecked(cur, "wizard_litestream_enable"); if (jwtStep && lsStep && notesStep) { cur.nextId = jwtOn ? jwtStep.itemId : (lsOn ? lsStep.itemId : notesStep.itemId); } }')"

JWT_ACTIVATE_JS="$(json_escape '{ function findStepByTitle(w, t) { for (var i = 0; i < w.customuiIds.length; i++) { var s = w.getStep(w.customuiIds[i]); if (s && s.headline === t) { return s; } } return null; } function isChecked(s, k) { var c = s ? s.getComponent(k) : null; return !!(c && (c.checked || c.getValue() === true)); } var cur = arguments[0]; var w = cur.owner; var step1 = findStepByTitle(w, "Temporal configuration"); var lsStep = findStepByTitle(w, "Litestream S3 backup"); var notesStep = findStepByTitle(w, "Temporal - Notes"); var jwtOn = isChecked(step1, "wizard_jwt_enable"); var lsOn = isChecked(step1, "wizard_litestream_enable"); if (!jwtOn && step1 && lsStep && notesStep) { w.goBack(step1.itemId); w.goNext(lsOn ? lsStep.itemId : notesStep.itemId); } }')"

JWT_DEACTIVATE_JS="$(json_escape '{ function findStepByTitle(w, t) { for (var i = 0; i < w.customuiIds.length; i++) { var s = w.getStep(w.customuiIds[i]); if (s && s.headline === t) { return s; } } return null; } function isChecked(s, k) { var c = s ? s.getComponent(k) : null; return !!(c && (c.checked || c.getValue() === true)); } var cur = arguments[0]; var w = cur.owner; var step1 = findStepByTitle(w, "Temporal configuration"); var lsStep = findStepByTitle(w, "Litestream S3 backup"); var notesStep = findStepByTitle(w, "Temporal - Notes"); var lsOn = isChecked(step1, "wizard_litestream_enable"); if (lsStep && notesStep) { cur.nextId = lsOn ? lsStep.itemId : notesStep.itemId; } }')"

LS_ACTIVATE_JS="$(json_escape '{ function findStepByTitle(w, t) { for (var i = 0; i < w.customuiIds.length; i++) { var s = w.getStep(w.customuiIds[i]); if (s && s.headline === t) { return s; } } return null; } function isChecked(s, k) { var c = s ? s.getComponent(k) : null; return !!(c && (c.checked || c.getValue() === true)); } var cur = arguments[0]; var w = cur.owner; var step1 = findStepByTitle(w, "Temporal configuration"); var jwtStep = findStepByTitle(w, "JWT API key authentication"); var notesStep = findStepByTitle(w, "Temporal - Notes"); var jwtOn = isChecked(step1, "wizard_jwt_enable"); var lsOn = isChecked(step1, "wizard_litestream_enable"); if (!lsOn && step1 && notesStep) { var prev = (jwtOn && jwtStep) ? jwtStep : step1; w.goBack(prev.itemId); w.goNext(notesStep.itemId); } }')"

LS_DEACTIVATE_JS="$(json_escape '{ function findStepByTitle(w, t) { for (var i = 0; i < w.customuiIds.length; i++) { var s = w.getStep(w.customuiIds[i]); if (s && s.headline === t) { return s; } } return null; } var cur = arguments[0]; var w = cur.owner; var notesStep = findStepByTitle(w, "Temporal - Notes"); if (notesStep) { cur.nextId = notesStep.itemId; } }')"

cat <<EOW > "${SYNOPKG_TEMP_LOGFILE}"
[
   {
      "step_title": "Temporal configuration",
      "invalid_next_disabled_v2": true,
      "deactivate_v2": "${STEP1_DEACTIVATE_JS}",
      "items": [
         {
            "type": "textfield",
            "desc": "Data shared folder. Keep the current value to continue using your existing SQLite databases (temporal.db and temporal_visibility.db). Schema migrations run automatically on startup. If you change the folder, existing databases are not moved.",
            "subitems": [
               {
                  "key": "wizard_data_directory",
                  "desc": "Data shared folder",
                  "defaultValue": "${SHARE_NAME_JSON}",
                  "validator": {
                     "allowBlank": false,
                     "regex": {
                        "expr": "${SHARE_REGEX_JSON}",
                        "errorText": "Share name must be a folder name only. Path separators, spaces and other special chars are not allowed."
                     }
                  }
               }
            ]
         },
         {
            "type": "multiselect",
            "desc": "Optional features. Unchecking a feature disables it while preserving existing signing keys, backup config, and credentials on disk.",
            "subitems": [
               {
                  "key": "wizard_jwt_enable",
                  "desc": "Enable JWT API key authentication for gRPC/HTTP (recommended for external workers)",
                  "defaultValue": ${JWT_ENABLED_BOOL}
               },
               {
                  "key": "wizard_litestream_enable",
                  "desc": "Enable Litestream continuous S3 backup (optional)",
                  "defaultValue": ${LS_ENABLED_BOOL}
               }
            ]
         }
      ]
   },
   {
      "step_title": "JWT API key authentication",
      "invalid_next_disabled_v2": true,
      "activate_v2": "${JWT_ACTIVATE_JS}",
      "deactivate_v2": "${JWT_DEACTIVATE_JS}",
      "items": [
         {
            "desc": "When using the local signing key (External JWKS URL left blank), your signing key is preserved across upgrades and temporal-api-key.txt is NOT recreated unless you check key rotation below (or enable local JWT for the first time). Retrieve new keys from temporal-api-key.txt in your chosen shared folder via DSM File Station, copy to TEMPORAL_API_KEY, then delete temporal-api-key.txt (deleting it does not revoke the token)."
         },
         {
            "desc": "Security note: a JWT is a bearer token. Expose ports 7233/7243 externally only behind TLS (for example, Cloudflare Tunnel gRPC or DSM Reverse Proxy HTTPS). The Web UI on port 8233 continues to work locally over loopback internal-frontend (127.0.0.1:7236)."
         },
         {
            "type": "textfield",
            "desc": "API key lifetime used when minting a new initial or rotated key (for example: 30d, 365d, 3650d, or 24h).",
            "subitems": [
               {
                  "key": "wizard_jwt_ttl",
                  "desc": "API key lifetime",
                  "defaultValue": "${JWT_TTL_JSON}",
                  "emptyText": "365d",
                  "validator": {
                     "allowBlank": false,
                     "regex": {
                        "expr": "${JWT_TTL_REGEX_JSON}",
                        "errorText": "Enter a positive integer followed by d, h, m, or s (for example: 30d, 365d, 24h, 3600s)."
                     }
                  }
               }
            ]
         },
         {
            "type": "singleselect",
            "desc": "Permission scope granted when minting a new initial or rotated API key (Temporal v1.33+ default JWT authorizer):",
            "subitems": [
               {
                  "key": "wizard_jwt_scope_default",
                  "desc": "Default namespace admin (default:admin) - Recommended",
                  "defaultValue": ${JWT_SCOPE_DEFAULT_BOOL}
               },
               {
                  "key": "wizard_jwt_scope_system",
                  "desc": "Full cluster admin (temporal-system:admin) - All namespaces",
                  "defaultValue": ${JWT_SCOPE_SYSTEM_BOOL}
               }
            ]
         },
         {
            "type": "textfield",
            "desc": "Optional external JWKS URL (https://...). Leave blank to use the local RSA signing key on the NAS.",
            "subitems": [
               {
                  "key": "wizard_jwt_external_jwks",
                  "desc": "External JWKS URL (optional)",
                  "defaultValue": "${JWT_EXTERNAL_JWKS_JSON}",
                  "emptyText": "Leave blank for local RSA signing key",
                  "validator": {
                     "allowBlank": true,
                     "regex": {
                        "expr": "${JWT_JWKS_REGEX_JSON}",
                        "errorText": "Leave blank for local signing key, or enter a valid https:// (or http://) JWKS URL without spaces or quotes."
                     }
                  }
               }
            ]
         },
         {
            "type": "multiselect",
            "desc": "Key rotation replaces /var/packages/temporal/var/jwt/private-key.pem and jwks.json with a fresh RSA-2048 keypair and writes a new temporal-api-key.txt to your shared folder. Leave unchecked during normal upgrades to keep existing tokens valid.",
            "subitems": [
               {
                  "key": "wizard_jwt_rotate",
                  "desc": "Rotate signing key and issue a new temporal-api-key.txt (revokes all existing tokens)",
                  "defaultValue": false
               }
            ]
         }
      ]
   },
   {
      "step_title": "Litestream S3 backup",
      "invalid_next_disabled_v2": true,
      "activate_v2": "${LS_ACTIVATE_JS}",
      "deactivate_v2": "${LS_DEACTIVATE_JS}",
      "items": [
         {
            "type": "textfield",
            "desc": "S3 Endpoint URL (optional — leave empty for standard AWS S3; e.g. http://127.0.0.1:9200 for local Synology RustFS, or https://&lt;account&gt;.r2.cloudflarestorage.com for Cloudflare R2).",
            "subitems": [
               {
                  "key": "wizard_litestream_endpoint",
                  "desc": "S3 Endpoint URL",
                  "defaultValue": "${LS_ENDPOINT_JSON}",
                  "emptyText": "http://127.0.0.1:9200 (leave empty for AWS S3)",
                  "validator": {
                     "allowBlank": true,
                     "regex": {
                        "expr": "${ENDPOINT_REGEX_JSON}",
                        "errorText": "Leave empty for AWS S3, or enter a valid http:// or https:// URL without spaces or quotes."
                     }
                  }
               }
            ]
         },
         {
            "type": "textfield",
            "desc": "${BUCKET_DESC_JSON}",
            "subitems": [
               {
                  "key": "wizard_litestream_bucket",
                  "desc": "S3 Bucket name",
                  "defaultValue": "${LS_BUCKET_JSON}",
                  "emptyText": "temporal-backup",
                  "validator": {
                     "allowBlank": ${BUCKET_ALLOW_BLANK},
                     "regex": {
                        "expr": "${BUCKET_REGEX_JSON}",
                        "errorText": "Bucket name must be 2-63 characters using only letters, digits, '.', '_', and '-'."
                     }
                  }
               },
               {
                  "key": "wizard_litestream_path",
                  "desc": "Path prefix (optional)",
                  "defaultValue": "${LS_PATH_JSON}",
                  "emptyText": "temporal",
                  "validator": {
                     "allowBlank": true,
                     "regex": {
                        "expr": "${PATH_REGEX_JSON}",
                        "errorText": "Path prefix may only contain letters, digits, '.', '_', '-', and '/' (no '..')."
                     }
                  }
               },
               {
                  "key": "wizard_litestream_region",
                  "desc": "S3 Region (optional)",
                  "defaultValue": "${LS_REGION_JSON}",
                  "emptyText": "us-east-1",
                  "validator": {
                     "allowBlank": true,
                     "regex": {
                        "expr": "${REGION_REGEX_JSON}",
                        "errorText": "Region may only contain letters, digits, '.', '_', and '-'."
                     }
                  }
               }
            ]
         },
         {
            "type": "multiselect",
            "subitems": [
               {
                  "key": "wizard_litestream_force_path_style",
                  "desc": "Use path-style S3 URLs (recommended for RustFS / MinIO / Cloudflare R2)",
                  "defaultValue": ${LS_FORCE_PATH_STYLE_BOOL}
               }
            ]
         },
         {
            "type": "textfield",
            "desc": "Leave S3 credential fields blank to keep existing keys. New credentials are stored in mode 600 files readable only by sc-temporal (never written to litestream.yml or installer-variables).",
            "subitems": [
               {
                  "key": "wizard_litestream_access_key",
                  "desc": "S3 Access Key ID (optional)",
                  "defaultValue": "",
                  "validator": {
                     "allowBlank": true,
                     "regex": {
                        "expr": "${KEY_OPT_REGEX_JSON}",
                        "errorText": "Access Key ID cannot contain whitespace."
                     }
                  }
               }
            ]
         },
         {
            "type": "password",
            "subitems": [
               {
                  "key": "wizard_litestream_secret_key",
                  "desc": "S3 Secret Access Key (optional)",
                  "defaultValue": "",
                  "validator": {
                     "allowBlank": true,
                     "regex": {
                        "expr": "${KEY_OPT_REGEX_JSON}",
                        "errorText": "Secret Access Key cannot contain whitespace."
                     }
                  }
               }
            ]
         },
         {
            "type": "multiselect",
            "desc": "Verify S3 connectivity and credentials before finishing installation. Installation aborts with the S3 error if unreachable or invalid; uncheck to skip when offline.",
            "subitems": [
               {
                  "key": "wizard_litestream_test",
                  "desc": "Test S3 connection during installation",
                  "defaultValue": true
               }
            ]
         }
      ]
   },
   {
      "step_title": "Temporal - Notes",
      "items": [
         {
            "desc": "Default ports: gRPC frontend 7233, HTTP API 7243, Web UI 8233. Existing environment-variables, dynamicconfig.yaml, jwt signing keys, litestream.yml, and credentials under /var/packages/temporal/var are preserved across upgrades (unless updated via this wizard)."
         },
         {
            "desc": "JWT API key authentication (including key rotation) and Litestream S3 backup can be enabled, disabled, or updated anytime via the upgrade wizard (reinstall the same SPK) or manually in /var/packages/temporal/var/."
         },
         {
            "desc": "This is an unofficial package that is not provided by Synology, SynoCommunity, Temporal Technologies, or Litestream."
         }
      ]
   }
]
EOW
exit 0
