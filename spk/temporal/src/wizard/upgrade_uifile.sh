#!/bin/bash
# Upgrade wizard: the data shared folder is preset with the current share.

INST_ETC="/var/packages/${SYNOPKG_PKGNAME}/etc"
INST_VARIABLES="${INST_ETC}/installer-variables"
SHARE_NAME=""

# Reload variables stored by the installer (we cannot source the file)
if [ -r "${INST_VARIABLES}" ]; then
   while IFS= read -r _line; do
      _key="${_line%%=*}"
      _value="${_line#*=}"
      case "${_key}" in
         SHARE_NAME) SHARE_NAME="${_value}" ;;
         SHARE_PATH) [ -z "${SHARE_NAME}" ] && SHARE_NAME="$(basename "${_value}")" ;;
      esac
   done < "${INST_VARIABLES}"
fi
[ -z "${SHARE_NAME}" ] && SHARE_NAME="temporal"

cat <<EOW > "${SYNOPKG_TEMP_LOGFILE}"
[
   {
      "step_title": "Temporal configuration",
      "items": [
         {
            "type": "textfield",
            "desc": "Data shared folder. Keep the current value to continue using your existing SQLite databases (temporal.db and temporal_visibility.db). Schema migrations run automatically on startup. If you change the folder, existing databases are not moved.",
            "subitems": [
               {
                  "key": "wizard_data_directory",
                  "desc": "Data shared folder",
                  "defaultValue": "${SHARE_NAME}",
                  "validator": {
                     "allowBlank": false,
                     "regex": {
                        "expr": "/^[^<>: */?\\"]*\$/",
                        "errorText": "Share name must be a folder name only. Path separators, spaces and other special chars are not allowed."
                     }
                  }
               }
            ]
         },
         {
            "desc": "Your existing environment-variables, dynamicconfig.yaml, litestream.yml, and litestream.env files under /var/packages/temporal/var are preserved across upgrades."
         }
      ]
   }
]
EOW
exit 0
