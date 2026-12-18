# shellcheck shell=sh
# shellcheck disable=SC2034  # variables are consumed by the spksrc framework
# Temporal service setup (sourced by the spksrc generic installer and start-stop-status)

INST_ETC="/var/packages/${SYNOPKG_PKGNAME}/etc"
INST_VARIABLES="${INST_ETC}/installer-variables"
ENV_VARIABLES="${SYNOPKG_PKGVAR}/environment-variables"

SVC_BACKGROUND=y
SVC_WRITE_PID=y
SVC_WAIT_TIMEOUT=30
SVC_CWD="${SYNOPKG_PKGVAR}"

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
   _data_path="${SHARE_PATH}"

   # user configuration
   export_variables_from_file "${ENV_VARIABLES}"

   # the wizard shared folder is the only source of the data folder
   if [ -n "${SHARE_PATH}" ] && [ "${SHARE_PATH}" != "${_data_path}" ]; then
      echo "WARNING: SHARE_PATH=${SHARE_PATH} in ${ENV_VARIABLES} is ignored, using the wizard shared folder"
   fi
   if [ -n "${TEMPORAL_DATA_DIR}" ] && [ "${TEMPORAL_DATA_DIR}" != "${_data_path}" ]; then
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
