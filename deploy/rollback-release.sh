#!/usr/bin/env bash
set -euo pipefail

if (( EUID == 0 )); then
  root=/opt/geo-api
  lock_file=/run/lock/geo-api-deploy.lock
  systemctl_bin=/usr/bin/systemctl
  health_check=/usr/local/lib/geo-api/health-check.py
elif [[ "${GEO_API_TESTING:-}" == true ]]; then
  root=${GEO_API_ROOT:?GEO_API_ROOT must be set for isolated deployment tests}
  lock_file=${GEO_API_DEPLOY_LOCK:?GEO_API_DEPLOY_LOCK must be set for isolated deployment tests}
  systemctl_bin=${GEO_API_SYSTEMCTL:?GEO_API_SYSTEMCTL must be set for isolated deployment tests}
  health_check=${GEO_API_HEALTH_CHECK:?GEO_API_HEALTH_CHECK must be set for isolated deployment tests}
else
  echo "This rollback entrypoint must run as root through its restricted sudoers rule." >&2
  exit 1
fi

if (( $# != 0 )); then
  echo "Usage: rollback-release.sh" >&2
  exit 2
fi
if [[ ! -d "${root}" || -L "${root}" || ! -d "${root}/releases" || -L "${root}/releases" ]]; then
  echo "Release root is missing or is not a real directory." >&2
  exit 1
fi
cd /
if (( EUID == 0 )); then
  for directory in "${root}" "${root}/releases" "${root}/state"; do
    permission_mask=0022
    if [[ "${directory}" == "${root}/state" ]]; then
      permission_mask=0077
    fi
    if [[ "$(stat -c '%u' -- "${directory}")" != 0 ]] ||
      (( (8#$(stat -c '%a' -- "${directory}") & permission_mask) != 0 )); then
      echo "Deployment directory has unsafe ownership or permissions: ${directory}." >&2
      exit 1
    fi
  done
  geo_api_gid=$(getent group geo-api | cut -d: -f3)
  if [[ -z "${geo_api_gid}" ]]; then
    echo "The geo-api runtime group does not exist." >&2
    exit 1
  fi
fi

exec 9>"${lock_file}"
if ! flock -n 9; then
  echo "Another activation or cleanup operation is in progress." >&2
  exit 1
fi

success_file="${root}/state/validated-releases"
validated_ids=()
if [[ -e "${success_file}" || -L "${success_file}" ]]; then
  if [[ ! -f "${success_file}" || -L "${success_file}" ]]; then
    echo "Validated-release state must be a regular file, not a symbolic link." >&2
    exit 1
  fi
  if (( EUID == 0 )) &&
    { [[ "$(stat -c '%u' -- "${success_file}")" != 0 ]] ||
      (( (8#$(stat -c '%a' -- "${success_file}") & 0077) != 0 )); }; then
    echo "Validated-release state must be root-owned and inaccessible to other users." >&2
    exit 1
  fi
  mapfile -t validated_ids < "${success_file}"
  if (( ${#validated_ids[@]} > 2 )); then
    echo "Validated-release state exceeds the two-release retention limit." >&2
    exit 1
  fi
  for index in "${!validated_ids[@]}"; do
    if [[ ! "${validated_ids[index]}" =~ ^[a-f0-9]{40}$ ]]; then
      echo "Validated-release state contains an invalid release identifier." >&2
      exit 1
    fi
    if (( index > 0 )) && [[ "${validated_ids[index]}" == "${validated_ids[0]}" ]]; then
      echo "Validated-release state contains a duplicate release identifier." >&2
      exit 1
    fi
  done
fi

current="${root}/current"
if [[ ! -L "${current}" ]]; then
  echo "Cannot roll back: there is no active release symbolic link." >&2
  exit 1
fi
previous=$(readlink -- "${current}")
if [[ ! "${previous}" =~ ^releases/[a-f0-9]{40}$ ]] || [[ ! -d "${root}/${previous}" ]] || [[ -L "${root}/${previous}" ]]; then
  echo "Cannot roll back: the current release target is invalid." >&2
  exit 1
fi

validate_release() {
  local directory=$1
  local actual_names expected_names file_mode
  if [[ ! -d "${directory}" || -L "${directory}" ]]; then
    return 1
  fi
  actual_names=$(find "${directory}" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort)
  expected_names=$(printf '%s\n' SHA256SUMS geo-api geo.db)
  if [[ "${actual_names}" != "${expected_names}" ]]; then
    return 1
  fi
  for file in "${directory}/geo-api" "${directory}/geo.db" "${directory}/SHA256SUMS"; do
    if [[ ! -f "${file}" || -L "${file}" ]]; then
      return 1
    fi
  done
  if (( EUID == 0 )) &&
    { [[ "$(stat -c '%u' -- "${directory}")" != 0 ]] ||
      [[ "$(stat -c '%u' -- "${directory}/geo-api")" != 0 ]] ||
      [[ "$(stat -c '%u' -- "${directory}/geo.db")" != 0 ]] ||
      [[ "$(stat -c '%u' -- "${directory}/SHA256SUMS")" != 0 ]]; }; then
    return 1
  fi
  if (( EUID == 0 )) && [[ "$(stat -c '%g' -- "${directory}")" != "${geo_api_gid}" ]]; then
    return 1
  fi
  directory_mode=$(stat -c '%a' -- "${directory}")
  if (( (8#${directory_mode} & 0050) != 0050 || (8#${directory_mode} & 0022) != 0 )); then
    return 1
  fi
  for file in "${directory}/geo-api" "${directory}/geo.db" "${directory}/SHA256SUMS"; do
    file_mode=$(stat -c '%a' -- "${file}")
    if (( (8#${file_mode} & 0022) != 0 )) ||
      (( EUID == 0 )) && [[ "$(stat -c '%g' -- "${file}")" != "${geo_api_gid}" ]]; then
      return 1
    fi
    if [[ "${file}" == "${directory}/geo-api" ]]; then
      if (( (8#${file_mode} & 0110) != 0110 )); then
        return 1
      fi
    elif (( (8#${file_mode} & 0440) != 0440 )); then
      return 1
    fi
  done
  if ! python3 - "${directory}/SHA256SUMS" <<'PY'
import re
import sys

with open(sys.argv[1], encoding="ascii") as manifest:
    lines = manifest.read().splitlines()
if len(lines) != 2 or not all(
    re.fullmatch(r"[a-f0-9]{64}  (geo-api|geo\.db)", line) for line in lines
) or {line.rsplit("  ", 1)[1] for line in lines} != {"geo-api", "geo.db"}:
    raise SystemExit(1)
PY
  then
    return 1
  fi
  if ! (cd "${directory}" && sha256sum --check --strict --status SHA256SUMS); then
    return 1
  fi
}

is_validated_release() {
  local directory=$1 candidate
  for candidate in "${validated_ids[@]}"; do
    if [[ "${candidate}" == "$(basename -- "${directory}")" ]]; then
      return 0
    fi
  done
  return 1
}

if ! validate_release "${root}/${previous}"; then
  echo "Cannot roll back: the current release failed validation." >&2
  exit 1
fi

target=
for candidate in "${validated_ids[@]}"; do
  if [[ "${candidate}" != "${previous#releases/}" ]] &&
    is_validated_release "${root}/releases/${candidate}" &&
    validate_release "${root}/releases/${candidate}"; then
    target=$candidate
    break
  fi
done
if [[ -z "${target}" ]]; then
  echo "Cannot roll back: no previous release is retained." >&2
  exit 1
fi
state_secondary=
for candidate in "${validated_ids[@]}"; do
  if [[ "${candidate}" != "${target}" ]] &&
    validate_release "${root}/releases/${candidate}"; then
    state_secondary=${candidate}
    break
  fi
done
temporary="${root}/.current-rollback-$$"
state_tmp=
cleanup_temporary() {
  if [[ -n "${state_tmp}" && ( -e "${state_tmp}" || -L "${state_tmp}" ) ]]; then
    rm -f -- "${state_tmp}"
  fi
  if [[ -e "${temporary}" || -L "${temporary}" ]]; then
    rm -f -- "${temporary}"
  fi
}
trap cleanup_temporary EXIT
switch_current() {
  local target_path=$1
  if [[ -e "${temporary}" || -L "${temporary}" ]]; then
    echo "Unexpected temporary release link already exists." >&2
    return 1
  fi
  if ! ln -s -- "${target_path}" "${temporary}"; then
    return 1
  fi
  if ! mv -Tf -- "${temporary}" "${current}"; then
    rm -f -- "${temporary}"
    return 1
  fi
}

write_success_state() {
  local tmp
  if ! tmp=$(mktemp "${root}/state/.validated-releases.XXXXXXXX"); then
    return 1
  fi
  state_tmp=${tmp}
  if ! {
    printf '%s\n' "${target}"
    if [[ -n "${state_secondary}" ]]; then
      printf '%s\n' "${state_secondary}"
    fi
  } > "${tmp}"; then
    return 1
  fi
  if (( EUID == 0 )) && ! chown root:root "${tmp}"; then
    return 1
  fi
  if ! chmod 0600 "${tmp}" || ! mv -fT -- "${tmp}" "${success_file}"; then
    return 1
  fi
  state_tmp=
  validated_ids=("${target}")
  if [[ -n "${state_secondary}" ]]; then
    validated_ids+=("${state_secondary}")
  fi
}

prune_releases() {
  local candidate active_target
  local installed_releases=()
  active_target=$(readlink -- "${current}" 2>/dev/null || true)
  mapfile -t installed_releases < <(
    find "${root}/releases" -mindepth 1 -maxdepth 1 -type d -regextype posix-extended \
      -regex '.*/[a-f0-9]{40}' -printf '%f\n'
  )
  for candidate in "${installed_releases[@]}"; do
    if is_validated_release "${root}/releases/${candidate}" ||
      [[ "${active_target}" == "releases/${candidate}" ]]; then
      continue
    fi
    if (( EUID != 0 )); then
      chmod u+w -- "${root}/releases/${candidate}"
    fi
    if ! rm -rf -- "${root}/releases/${candidate}"; then
      echo "Failed to clean up inactive release ${candidate}." >&2
      return 1
    fi
  done
}

if ! "${systemctl_bin}" stop geo-api.service; then
  echo "ROLLBACK FAILED: could not stop geo-api.service; the active release was not switched." >&2
  exit 1
fi

rollback_error=
if ! switch_current "releases/${target}"; then
  rollback_error="could not atomically activate ${target}"
elif ! "${systemctl_bin}" restart geo-api.service; then
  rollback_error="could not restart ${target}"
elif ! "${systemctl_bin}" is-active --quiet geo-api.service; then
  rollback_error="${target} is not active"
elif ! "${health_check}" "${target}"; then
  rollback_error="${target} failed health validation"
elif ! write_success_state; then
  rollback_error="could not record validated-release state for ${target}"
fi

if [[ -n "${rollback_error}" ]]; then
  echo "Rollback failed: ${rollback_error}; restoring ${previous#releases/}." >&2
  recovery_stopped=true
  if [[ "$(readlink -- "${current}")" != "${previous}" ]] &&
    ! "${systemctl_bin}" stop geo-api.service; then
    echo "ROLLBACK FAILED: could not stop ${target} before restoring the original target." >&2
    recovery_stopped=false
  fi
  if [[ "${recovery_stopped}" == true ]] &&
    [[ "$(readlink -- "${current}")" != "${previous}" ]] &&
    ! switch_current "${previous}"; then
    echo "ROLLBACK FAILED: could not restore the originally active release." >&2
    recovery_stopped=false
  fi
  if [[ "${recovery_stopped}" != true ]]; then
    if ! prune_releases; then
      echo "Rollback recovery also encountered inactive-release cleanup errors." >&2
    fi
    exit 1
  fi
  if ! "${systemctl_bin}" restart geo-api.service ||
    ! "${systemctl_bin}" is-active --quiet geo-api.service ||
    ! "${health_check}" "${previous#releases/}"; then
    echo "ROLLBACK FAILED: the restored release could not be restarted and validated." >&2
    if ! prune_releases; then
      echo "Rollback recovery also encountered inactive-release cleanup errors." >&2
    fi
    exit 1
  fi
  echo "Restored and validated the originally active release ${previous#releases/}." >&2
  if ! prune_releases; then
    echo "Rollback recovery restored service but inactive-release cleanup failed." >&2
  fi
  exit 1
fi

if ! prune_releases; then
  echo "Rollback succeeded but inactive-release cleanup failed." >&2
  exit 1
fi
echo "Rollback successful: ${target} is active and validated."
