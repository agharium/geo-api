#!/usr/bin/env bash
set -euo pipefail

release_id=${1:-}
release_pattern='^[a-f0-9]{40}$'
if (( EUID == 0 )); then
  root=/opt/geo-api
  state_dir="${root}/state"
  incoming=/var/lib/geo-api-deploy/incoming
  lock_file=/run/lock/geo-api-deploy.lock
  systemctl_bin=/usr/bin/systemctl
  health_check=/usr/local/lib/geo-api/health-check.py
elif [[ "${GEO_API_TESTING:-}" == true ]]; then
  root=${GEO_API_ROOT:?GEO_API_ROOT must be set for isolated deployment tests}
  state_dir="${root}/state"
  incoming=${GEO_API_INCOMING:?GEO_API_INCOMING must be set for isolated deployment tests}
  lock_file=${GEO_API_DEPLOY_LOCK:?GEO_API_DEPLOY_LOCK must be set for isolated deployment tests}
  systemctl_bin=${GEO_API_SYSTEMCTL:?GEO_API_SYSTEMCTL must be set for isolated deployment tests}
  health_check=${GEO_API_HEALTH_CHECK:?GEO_API_HEALTH_CHECK must be set for isolated deployment tests}
else
  echo "This deployment entrypoint must run as root through its restricted sudoers rule." >&2
  exit 1
fi

if [[ ! "${release_id}" =~ ${release_pattern} ]]; then
  echo "Invalid release identifier; expected a 40-character lowercase Git commit SHA." >&2
  exit 2
fi
if [[ ! -d "${root}" || -L "${root}" || ! -d "${incoming}" || -L "${incoming}" ]]; then
  echo "Deployment root and incoming directory must be existing real directories." >&2
  exit 1
fi
cd /
if (( EUID == 0 )); then
  geo_api_gid=$(getent group geo-api | cut -d: -f3)
  if [[ -z "${geo_api_gid}" ]]; then
    echo "The geo-api runtime group does not exist." >&2
    exit 1
  fi
  for directory in "${root}" "${root}/bin" "${root}/releases" "${state_dir}" "${incoming}"; do
    if [[ ! -d "${directory}" || -L "${directory}" || "$(stat -c '%u' -- "${directory}")" != 0 ]]; then
      echo "Deployment directory is missing, symlinked, or not root-owned: ${directory}." >&2
      exit 1
    fi
    directory_mode=$(stat -c '%a' -- "${directory}")
    writable_mask=0022
    if [[ "${directory}" == "${incoming}" ]]; then
      writable_mask=0002
    elif [[ "${directory}" == "${state_dir}" ]]; then
      writable_mask=0077
    fi
    if (( (8#${directory_mode} & writable_mask) != 0 )); then
      echo "Deployment directory has unsafe group/world permissions: ${directory}." >&2
      exit 1
    fi
  done
fi

archive="${incoming}/${release_id}.tar.gz"
if [[ ! -f "${archive}" || -L "${archive}" ]]; then
  echo "Release archive is missing or is not a regular file." >&2
  exit 1
fi
exec 9>"${lock_file}"
if ! flock -n 9; then
  echo "Another activation or cleanup operation is in progress." >&2
  exit 1
fi

work_dir=
state_tmp=
cleanup_all() {
  local exit_status=$?
  trap - EXIT
  if [[ -n "${work_dir}" && -d "${work_dir}" ]] &&
    ! rm -rf -- "${work_dir}"; then
    echo "Failed to remove temporary release staging directory ${work_dir}." >&2
    exit_status=1
  fi
  if [[ -n "${state_tmp}" && ( -e "${state_tmp}" || -L "${state_tmp}" ) ]] &&
    ! rm -f -- "${state_tmp}"; then
    echo "Failed to remove temporary release-state file ${state_tmp}." >&2
    exit_status=1
  fi
  if [[ -e "${archive}" || -L "${archive}" ]] && ! rm -f -- "${archive}"; then
    echo "Failed to remove uploaded release archive ${archive}." >&2
    exit_status=1
  fi
  exit "${exit_status}"
}
trap cleanup_all EXIT

success_file="${state_dir}/validated-releases"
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
    if [[ ! "${validated_ids[index]}" =~ ${release_pattern} ]]; then
      echo "Validated-release state contains an invalid release identifier." >&2
      exit 1
    fi
    if (( index > 0 )) && [[ "${validated_ids[index]}" == "${validated_ids[0]}" ]]; then
      echo "Validated-release state contains a duplicate release identifier." >&2
      exit 1
    fi
  done
fi

validate_release() {
  local directory=$1
  local expected_names actual_names file file_mode directory_mode
  if [[ ! -d "${directory}" || -L "${directory}" ]]; then
    echo "Release directory is missing or is a symbolic link." >&2
    return 1
  fi
  expected_names=$(printf '%s\n' SHA256SUMS geo-api geo.db)
  actual_names=$(find "${directory}" -mindepth 1 -maxdepth 1 -printf '%f\n' | LC_ALL=C sort)
  if [[ "${actual_names}" != "${expected_names}" ]]; then
    echo "Release directory contains missing or unexpected entries." >&2
    return 1
  fi
  if (( EUID == 0 )) && [[ "$(stat -c '%u' -- "${directory}")" != 0 ]]; then
    echo "Release directory is not root-owned." >&2
    return 1
  fi
  if (( EUID == 0 )) && [[ "$(stat -c '%g' -- "${directory}")" != "${geo_api_gid}" ]]; then
    echo "Release directory is not readable by the geo-api runtime group." >&2
    return 1
  fi
  directory_mode=$(stat -c '%a' -- "${directory}")
  if (( (8#${directory_mode} & 0050) != 0050 || (8#${directory_mode} & 0022) != 0 )); then
    echo "Release directory must be group-readable, traversable, and non-writable." >&2
    return 1
  fi
  for file in "${directory}/geo-api" "${directory}/geo.db" "${directory}/SHA256SUMS"; do
    if [[ ! -f "${file}" || -L "${file}" ]]; then
      echo "Release artifacts must be regular files, not symbolic links." >&2
      return 1
    fi
    if (( EUID == 0 )) && [[ "$(stat -c '%u' -- "${file}")" != 0 ]]; then
      echo "Release artifact is not root-owned: ${file}." >&2
      return 1
    fi
    if (( EUID == 0 )) && [[ "$(stat -c '%g' -- "${file}")" != "${geo_api_gid}" ]]; then
      echo "Release artifact is not readable by the geo-api runtime group: ${file}." >&2
      return 1
    fi
    file_mode=$(stat -c '%a' -- "${file}")
    if (( (8#${file_mode} & 0022) != 0 )); then
      echo "Release artifact must not be group/world writable: ${file}." >&2
      return 1
    fi
    if [[ "${file}" == "${directory}/geo-api" ]]; then
      if (( (8#${file_mode} & 0110) != 0110 )); then
        echo "Release binary must be executable by its owner and group." >&2
        return 1
      fi
    elif (( (8#${file_mode} & 0440) != 0440 )); then
      echo "Release data and manifests must be readable by the runtime group." >&2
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
    echo "Release checksum manifest is invalid." >&2
    return 1
  fi
  if ! (cd "${directory}" && sha256sum --check --strict --status SHA256SUMS); then
    echo "Release artifact checksum validation failed for ${directory}." >&2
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

previous=
current="${root}/current"
current_id=
if [[ -e "${current}" || -L "${current}" ]]; then
  if [[ ! -L "${current}" ]]; then
    echo "Refusing to replace current: it is not a symbolic link." >&2
    exit 1
  fi
  previous=$(readlink -- "${current}")
  if [[ ! "${previous}" =~ ^releases/[a-f0-9]{40}$ ]] ||
    [[ ! -d "${root}/${previous}" ]] || [[ -L "${root}/${previous}" ]]; then
    echo "Refusing to use an invalid current release target." >&2
    exit 1
  fi
  current_id=${previous#releases/}
  if ! validate_release "${root}/${previous}"; then
    echo "Refusing to deploy because the current release artifacts are invalid." >&2
    exit 1
  fi
fi

rollback_target=
if [[ -n "${current_id}" && "${current_id}" != "${release_id}" ]] &&
  is_validated_release "${root}/releases/${current_id}"; then
  rollback_target="releases/${current_id}"
fi
for candidate in "${validated_ids[@]}"; do
  if [[ -z "${rollback_target}" && "${candidate}" != "${release_id}" ]] &&
    is_validated_release "${root}/releases/${candidate}" &&
    validate_release "${root}/releases/${candidate}"; then
    rollback_target="releases/${candidate}"
    break
  fi
done
if [[ -z "${rollback_target}" && "${current_id}" == "${release_id}" ]] &&
  is_validated_release "${root}/releases/${current_id}"; then
  rollback_target="releases/${current_id}"
fi

work_dir=$(mktemp -d "${root}/releases/.staging-${release_id}.XXXXXXXX")
chmod 0700 "${work_dir}"

python3 - "${archive}" "${work_dir}" <<'PY'
import os
import stat
import sys
import tarfile

archive, destination = sys.argv[1:]
allowed = {"geo-api": 64 * 1024 * 1024, "geo.db": 64 * 1024 * 1024, "SHA256SUMS": 4096}
try:
    fd = os.open(archive, os.O_RDONLY | os.O_NOFOLLOW)
    archive_stat = os.fstat(fd)
    if not stat.S_ISREG(archive_stat.st_mode) or archive_stat.st_size > 128 * 1024 * 1024:
        raise ValueError("archive must be a regular file no larger than 128 MiB")
    with os.fdopen(fd, "rb") as stream, tarfile.open(fileobj=stream, mode="r:gz") as bundle:
        members = bundle.getmembers()
        names = [member.name for member in members]
        if len(members) != len(allowed) or set(names) != set(allowed):
            raise ValueError("archive must contain exactly geo-api, geo.db, and SHA256SUMS")
        for member in members:
            if not member.isfile() or member.size <= 0 or member.size > allowed[member.name]:
                raise ValueError("archive contains an invalid or oversized file")
            source = bundle.extractfile(member)
            if source is None:
                raise ValueError("archive member could not be read")
            target = os.path.join(destination, member.name)
            fd = os.open(target, os.O_WRONLY | os.O_CREAT | os.O_EXCL | os.O_NOFOLLOW, 0o600)
            with os.fdopen(fd, "wb") as output:
                while True:
                    chunk = source.read(1024 * 1024)
                    if not chunk:
                        break
                    output.write(chunk)
except (OSError, tarfile.TarError, ValueError, KeyError) as error:
    print(f"Invalid deployment archive: {error}", file=sys.stderr)
    raise SystemExit(1)
PY

if ! python3 - "${work_dir}/SHA256SUMS" <<'PY'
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
  echo "Release checksum manifest must contain exactly binary and catalog SHA-256 entries." >&2
  exit 1
fi
if ! (
  cd "${work_dir}"
  sha256sum --check --strict SHA256SUMS
); then
  echo "Release artifact checksum validation failed." >&2
  exit 1
fi
chmod 0550 "${work_dir}/geo-api"
chmod 0440 "${work_dir}/geo.db" "${work_dir}/SHA256SUMS"

release_dir="${root}/releases/${release_id}"
if [[ -e "${release_dir}" || -L "${release_dir}" ]]; then
  if [[ ! -d "${release_dir}" || -L "${release_dir}" ||
    ! -f "${release_dir}/geo-api" || -L "${release_dir}/geo-api" ||
    ! -f "${release_dir}/geo.db" || -L "${release_dir}/geo.db" ||
    ! -f "${release_dir}/SHA256SUMS" || -L "${release_dir}/SHA256SUMS" ]] ||
    ! cmp -s "${work_dir}/SHA256SUMS" "${release_dir}/SHA256SUMS"; then
    echo "An existing release with this identifier does not match the uploaded artifacts." >&2
    exit 1
  fi
  rm -rf -- "${work_dir}"
  work_dir=
else
  if (( EUID == 0 )); then
    chown -R root:geo-api "${work_dir}"
  fi
  chmod 0550 "${work_dir}"
  mv -T -- "${work_dir}" "${release_dir}"
  work_dir=
fi
if ! validate_release "${release_dir}"; then
  echo "The staged immutable release failed final validation." >&2
  exit 1
fi

switch_current() {
  local target=$1
  local temporary="${root}/.current-${release_id}-$$"
  if [[ -e "${temporary}" || -L "${temporary}" ]]; then
    echo "Unexpected temporary release link already exists." >&2
    return 1
  fi
  if ! ln -s -- "${target}" "${temporary}"; then
    return 1
  fi
  if ! mv -Tf -- "${temporary}" "${current}"; then
    rm -f -- "${temporary}"
    return 1
  fi
}

write_success_state() {
  local primary=$1 secondary=${2:-}
  if [[ ! "${primary}" =~ ${release_pattern} ]] ||
    { [[ -n "${secondary}" ]] && [[ ! "${secondary}" =~ ${release_pattern} ]]; }; then
    echo "Cannot record invalid validated-release state." >&2
    return 1
  fi
  if [[ "${primary}" == "${secondary}" ]]; then
    secondary=
  fi
  if ! state_tmp=$(mktemp "${state_dir}/.validated-releases.XXXXXXXX"); then
    return 1
  fi
  if ! {
    printf '%s\n' "${primary}"
    if [[ -n "${secondary}" ]]; then
      printf '%s\n' "${secondary}"
    fi
  } > "${state_tmp}"; then
    return 1
  fi
  if (( EUID == 0 )); then
    if ! chown root:root "${state_tmp}"; then
      return 1
    fi
  fi
  if ! chmod 0600 "${state_tmp}"; then
    return 1
  fi
  if ! mv -fT -- "${state_tmp}" "${success_file}"; then
    return 1
  fi
  state_tmp=
  validated_ids=("${primary}")
  if [[ -n "${secondary}" ]]; then
    validated_ids+=("${secondary}")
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

deployment_error=
switched=false
if ! "${systemctl_bin}" stop geo-api.service; then
  deployment_error="could not stop geo-api.service before switching releases"
elif ! switch_current "releases/${release_id}"; then
  deployment_error="atomic release activation failed"
else
  switched=true
  if ! "${systemctl_bin}" restart geo-api.service; then
    deployment_error="systemd restart failed for ${release_id}"
  elif ! "${systemctl_bin}" is-active --quiet geo-api.service; then
    deployment_error="systemd service is not active for ${release_id}"
  elif ! "${health_check}" "${release_id}"; then
    deployment_error="local release health validation failed for ${release_id}"
  elif ! write_success_state "${release_id}" "${rollback_target#releases/}"; then
    deployment_error="could not record successful validation for ${release_id}"
  fi
fi

if [[ -n "${deployment_error}" ]]; then
  echo "Deployment failed: ${deployment_error}." >&2
  rollback_ok=false
  if [[ "${deployment_error}" == "could not stop geo-api.service before switching releases" ]]; then
    echo "The current release target was not changed; the service was left untouched." >&2
    rollback_ok=true
  elif [[ -n "${rollback_target}" ]]; then
    previous_id=${rollback_target#releases/}
    recovery_stopped=true
    if [[ "${switched}" == true ]] && ! "${systemctl_bin}" stop geo-api.service; then
      echo "ROLLBACK FAILED: could not stop the newly activated service before restoring ${previous_id}." >&2
      recovery_stopped=false
    fi
    if [[ "${recovery_stopped}" == true ]] &&
      ! switch_current "${rollback_target}"; then
      echo "ROLLBACK FAILED: could not atomically restore ${rollback_target}." >&2
      recovery_stopped=false
    fi
    if [[ "${recovery_stopped}" == true ]] &&
      ! "${systemctl_bin}" restart geo-api.service; then
      echo "ROLLBACK FAILED: could not restart the previous release ${previous_id}." >&2
      recovery_stopped=false
    elif [[ "${recovery_stopped}" == true ]] &&
      ! "${systemctl_bin}" is-active --quiet geo-api.service; then
      echo "ROLLBACK FAILED: the restored release ${previous_id} is not active." >&2
      recovery_stopped=false
    elif [[ "${recovery_stopped}" == true ]] && ! "${health_check}" "${previous_id}"; then
      echo "ROLLBACK FAILED: restored release ${previous_id} did not pass health validation." >&2
      recovery_stopped=false
    elif [[ "${recovery_stopped}" == true ]]; then
      echo "Rollback successful: restored and validated ${previous_id}." >&2
      rollback_ok=true
    fi
  else
    if "${systemctl_bin}" stop geo-api.service; then
      if [[ -L "${current}" ]]; then
        rm -- "${current}"
      fi
      echo "FIRST DEPLOYMENT FAILED: no successfully validated rollback target exists." >&2
      rollback_ok=true
    else
      echo "FIRST DEPLOYMENT FAILED: could not stop the service; the current target was retained." >&2
    fi
  fi
  if [[ "${rollback_ok}" != true ]]; then
    echo "Manual intervention is required to restore service." >&2
  fi
  if ! prune_releases; then
    echo "Deployment recovery completed with inactive-release cleanup errors." >&2
  fi
  exit 1
fi

if ! prune_releases; then
  echo "Deployment succeeded but inactive-release cleanup failed." >&2
  exit 1
fi

echo "Deployment successful: ${release_id} is active; current and previous releases are retained."
