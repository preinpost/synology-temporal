#!/bin/sh
# Update one or more upstream components in cross/* and spk/temporal and regenerate digests.
#
# usage:
#   scripts/update-version.sh [--temporal VER] [--ui-server VER] [--cli VER] [--litestream VER]
#   scripts/update-version.sh <temporal-version>   (shorthand for --temporal)
#
# Downloads the upstream release tarballs, verifies them against upstream checksums,
# regenerates cross/*/digests, updates PKG_VERS / SPK_VERS / SPK_REV / CHANGELOG.
set -eu

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
trap 'rm -rf "${TMP}"' EXIT

NEW_TEMPORAL=""
NEW_UI=""
NEW_CLI=""
NEW_LITESTREAM=""

if [ $# -eq 0 ]; then
   echo "usage: $0 [--temporal VER] [--ui-server VER] [--cli VER] [--litestream VER]" >&2
   exit 1
fi

while [ $# -gt 0 ]; do
   case "$1" in
      --temporal)   NEW_TEMPORAL="${2#v}"; shift 2 ;;
      --ui-server)  NEW_UI="${2#v}"; shift 2 ;;
      --cli)        NEW_CLI="${2#v}"; shift 2 ;;
      --litestream) NEW_LITESTREAM="${2#v}"; shift 2 ;;
      -*)
         echo "unknown option: $1" >&2
         exit 1
         ;;
      *)
         NEW_TEMPORAL="${1#v}"
         shift
         ;;
   esac
done

sha256() { if command -v sha256sum >/dev/null 2>&1; then sha256sum "$1"; else shasum -a 256 "$1"; fi | awk '{print $1}'; }
sha1()   { if command -v sha1sum   >/dev/null 2>&1; then sha1sum "$1";   else shasum -a 1 "$1";   fi | awk '{print $1}'; }
md5()    { if command -v md5sum    >/dev/null 2>&1; then md5sum "$1" | awk '{print $1}'; else md5 -q "$1"; fi; }

verify_and_append_digest() {
   _file="$1"
   _checksums="$2"
   _digests="$3"
   _name="$(basename "${_file}")"
   _s256="$(sha256 "${_file}")"
   if [ -n "${_checksums}" ]; then
      if ! awk -v h="${_s256}" -v n="${_name}" '{ sub(/\r$/, "") } $1 == h && ($2 == n || $2 == "*" n) { f = 1 } END { exit !f }' "${_checksums}"; then
         echo "SHA256 mismatch with upstream checksums for ${_name}" >&2
         exit 1
      fi
   fi
   {
      echo "${_name} SHA1 $(sha1 "${_file}")"
      echo "${_name} SHA256 ${_s256}"
      echo "${_name} MD5 $(md5 "${_file}")"
   } >> "${_digests}"
}

set_pkg_vers() {
   _mk="$1"
   _ver="$2"
   sed -i.bak "s/^PKG_VERS = .*/PKG_VERS = ${_ver}/" "${_mk}"
   rm -f "${_mk}.bak"
}

CHANGED=0

if [ -n "${NEW_TEMPORAL}" ]; then
   BASE="https://github.com/temporalio/temporal/releases/download/v${NEW_TEMPORAL}"
   curl -fsSL -o "${TMP}/temporal-checksums.txt" "${BASE}/checksums.txt"
   : > "${TMP}/temporal.digests"
   for arch in amd64 arm64; do
      f="temporal_${NEW_TEMPORAL}_linux_${arch}.tar.gz"
      echo "downloading ${f}"
      curl -fsSL -o "${TMP}/${f}" "${BASE}/${f}"
      verify_and_append_digest "${TMP}/${f}" "${TMP}/temporal-checksums.txt" "${TMP}/temporal.digests"
   done

   src="temporal-v${NEW_TEMPORAL}.tar.gz"
   echo "downloading ${src} (LICENSE + SQLite schemas)"
   curl -fsSL -o "${TMP}/${src}" "https://github.com/temporalio/temporal/archive/refs/tags/v${NEW_TEMPORAL}.tar.gz"
   : > "${TMP}/temporal-assets.digests"
   verify_and_append_digest "${TMP}/${src}" "" "${TMP}/temporal-assets.digests"

   cp "${TMP}/temporal.digests" "${ROOT}/cross/temporal/digests"
   cp "${TMP}/temporal-assets.digests" "${ROOT}/cross/temporal-assets/digests"
   set_pkg_vers "${ROOT}/cross/temporal/Makefile" "${NEW_TEMPORAL}"
   set_pkg_vers "${ROOT}/cross/temporal-assets/Makefile" "${NEW_TEMPORAL}"
   CHANGED=1
fi

if [ -n "${NEW_UI}" ]; then
   BASE="https://github.com/temporalio/ui-server/releases/download/v${NEW_UI}"
   curl -fsSL -o "${TMP}/ui-checksums.txt" "${BASE}/ui-server_${NEW_UI}_checksums.txt"
   : > "${TMP}/ui.digests"
   for arch in amd64 arm64; do
      f="ui-server_${NEW_UI}_linux_${arch}.tar.gz"
      echo "downloading ${f}"
      curl -fsSL -o "${TMP}/${f}" "${BASE}/${f}"
      verify_and_append_digest "${TMP}/${f}" "${TMP}/ui-checksums.txt" "${TMP}/ui.digests"
   done
   cp "${TMP}/ui.digests" "${ROOT}/cross/temporal-ui-server/digests"
   set_pkg_vers "${ROOT}/cross/temporal-ui-server/Makefile" "${NEW_UI}"
   CHANGED=1
fi

if [ -n "${NEW_CLI}" ]; then
   BASE="https://github.com/temporalio/cli/releases/download/v${NEW_CLI}"
   curl -fsSL -o "${TMP}/cli-checksums.txt" "${BASE}/checksums.txt"
   : > "${TMP}/cli.digests"
   for arch in amd64 arm64; do
      f="temporal_cli_${NEW_CLI}_linux_${arch}.tar.gz"
      echo "downloading ${f}"
      curl -fsSL -o "${TMP}/${f}" "${BASE}/${f}"
      verify_and_append_digest "${TMP}/${f}" "${TMP}/cli-checksums.txt" "${TMP}/cli.digests"
   done
   cp "${TMP}/cli.digests" "${ROOT}/cross/temporal-cli/digests"
   set_pkg_vers "${ROOT}/cross/temporal-cli/Makefile" "${NEW_CLI}"
   CHANGED=1
fi

if [ -n "${NEW_LITESTREAM}" ]; then
   BASE="https://github.com/benbjohnson/litestream/releases/download/v${NEW_LITESTREAM}"
   curl -fsSL -o "${TMP}/litestream-checksums.txt" "${BASE}/checksums.txt"
   : > "${TMP}/litestream.digests"
   for arch in x86_64 arm64; do
      f="litestream-${NEW_LITESTREAM}-linux-${arch}.tar.gz"
      echo "downloading ${f}"
      curl -fsSL -o "${TMP}/${f}" "${BASE}/${f}"
      verify_and_append_digest "${TMP}/${f}" "${TMP}/litestream-checksums.txt" "${TMP}/litestream.digests"
   done
   cp "${TMP}/litestream.digests" "${ROOT}/cross/litestream/digests"
   set_pkg_vers "${ROOT}/cross/litestream/Makefile" "${NEW_LITESTREAM}"
   CHANGED=1
fi

if [ "${CHANGED}" = "0" ]; then
   echo "no versions specified" >&2
   exit 1
fi

CUR_TEMPORAL="$(sed -n 's/^PKG_VERS = //p' "${ROOT}/cross/temporal/Makefile")"
CUR_UI="$(sed -n 's/^PKG_VERS = //p' "${ROOT}/cross/temporal-ui-server/Makefile")"
CUR_CLI="$(sed -n 's/^PKG_VERS = //p' "${ROOT}/cross/temporal-cli/Makefile")"
CUR_LITESTREAM="$(sed -n 's/^PKG_VERS = //p' "${ROOT}/cross/litestream/Makefile")"

SPK_MK="${ROOT}/spk/temporal/Makefile"
OLD_SPK_VERS="$(sed -n 's/^SPK_VERS = //p' "${SPK_MK}")"
OLD_SPK_REV="$(sed -n 's/^SPK_REV = //p' "${SPK_MK}")"

if [ "${CUR_TEMPORAL}" != "${OLD_SPK_VERS}" ]; then
   NEW_SPK_REV=1
else
   NEW_SPK_REV=$((OLD_SPK_REV + 1))
fi

sed -i.bak \
   -e "s/^SPK_VERS = .*/SPK_VERS = ${CUR_TEMPORAL}/" \
   -e "s/^SPK_REV = .*/SPK_REV = ${NEW_SPK_REV}/" \
   -e "s|^CHANGELOG = .*|CHANGELOG = \"Update package: Temporal ${CUR_TEMPORAL}, UI Server ${CUR_UI}, Temporal CLI ${CUR_CLI}, Litestream ${CUR_LITESTREAM}.<br/>Changelog: <a target=\\\\\"_blank\\\\\" href=\\\\\"https://github.com/temporalio/temporal/releases/tag/v${CUR_TEMPORAL}\\\\\">https://github.com/temporalio/temporal/releases/tag/v${CUR_TEMPORAL}</a>\"|" \
   "${SPK_MK}"
rm -f "${SPK_MK}.bak"

echo "updated to Temporal ${CUR_TEMPORAL}-${NEW_SPK_REV} (ui-server ${CUR_UI}, cli ${CUR_CLI}, litestream ${CUR_LITESTREAM})"
