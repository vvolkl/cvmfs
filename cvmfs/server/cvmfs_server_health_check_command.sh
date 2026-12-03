#
# This file is part of the CernVM File System
# This script takes care of creating, removing, and maintaining repositories
# on a Stratum 0/1 server
#
# Implementation of the "cvmfs_server health-check" command

# This file depends on functions implemented in the following files:
# - cvmfs_server_util.sh
# - cvmfs_server_common.sh
# - cvmfs_server_compat.sh


__HCC_DISK_WARN_PERCENT=90
__HCC_DISK_ERROR_PERCENT=98
__HCC_WHITELIST_WARN_DAYS=7
__HCC_TRANSACTION_WARN_HOURS=24
__HCC_TIMEOUT=10


__hcc_error() {
  echo "Error: $*"
}

__hcc_warning() {
  echo "Warning: $*"
}


# prints the mount point of the file system holding the given path
__hcc_fs_of() {
  df -P "$1" 2>/dev/null | awk 'NR == 2 { print $6 }'
}


# checks the space and inode usage of the file system holding the given path
#
# @param label  what the path is, used in the messages
# @param path   the directory to check
__hcc_check_space() {
  local label="$1"
  local path="$2"

  if [ ! -d "$path" ]; then
    __hcc_error "$label $path does not exist"
    return
  fi

  local pct
  local kind
  for kind in space inodes; do
    if [ $kind = space ]; then
      pct=$(df -P  "$path" 2>/dev/null | awk 'NR == 2 { sub("%", "", $5); print $5 }')
    else
      pct=$(df -Pi "$path" 2>/dev/null | awk 'NR == 2 { sub("%", "", $5); print $5 }')
    fi
    # some file systems (e.g. btrfs) report "-" for inodes
    case "$pct" in
      ''|*[!0-9]*) continue ;;
    esac
    if [ $pct -ge $__HCC_DISK_ERROR_PERCENT ]; then
      __hcc_error "$label $path: file system is ${pct}% full ($kind)"
    elif [ $pct -ge $__HCC_DISK_WARN_PERCENT ]; then
      __hcc_warning "$label $path: file system is ${pct}% full ($kind)"
    fi
  done
}


# checks that cvmfs_swissknife and cvmfs_publish have the capabilities that
# `cvmfs_server fix-permissions` grants
__hcc_check_capabilities() {
  local names="$1"
  local name
  local has_stratum0=0
  local has_overlayfs=0
  for name in $names; do
    is_stratum0 $name || continue
    has_stratum0=1
    if grep -q "^CVMFS_UNION_FS_TYPE=overlayfs" \
         /etc/cvmfs/repositories.d/$name/server.conf 2>/dev/null; then
      has_overlayfs=1
    fi
  done
  [ $has_stratum0 -eq 1 ] || return 0

  if [ x"$GETCAP_BIN" = x"" ]; then
    __hcc_warning "getcap not found, cannot check capabilities of $CVMFS_SERVER_SWISSKNIFE"
    return
  fi

  local caps="cap_dac_read_search"
  [ $has_overlayfs -eq 0 ] || caps="$caps cap_sys_admin"

  local binary
  local cap
  local granted
  for binary in /usr/bin/$CVMFS_SERVER_SWISSKNIFE /usr/bin/${CVMFS_SERVER_SWISSKNIFE}_debug \
                /usr/bin/cvmfs_publish /usr/bin/cvmfs_publish_debug; do
    cvmfs_sys_file_is_executable $binary || continue
    granted="$($GETCAP_BIN $binary 2>/dev/null)" || true
    for cap in $caps; do
      # matches both "cap_a,cap_b+p" (old libcap) and "cap_a,cap_b=p"
      if ! echo "$granted" | grep -q "${cap}[^ ]*[=+][a-z]*p"; then
        __hcc_error "$binary lacks $cap (run 'cvmfs_server fix-permissions')"
      fi
    done
  done
}


# Asks the local gateway instead of systemd: the unit can be cvmfs-gateway or
# cvmfs-gateway@<user>, or the gateway can run in a container.
__hcc_check_gateway_service() {
  [ -f /etc/cvmfs/gateway/repo.json ] || return 0
  local port
  port="$(sed -n 's/^[[:space:]]*"port"[[:space:]]*:[[:space:]]*\([0-9]*\).*/\1/p' \
            /etc/cvmfs/gateway/user.json 2>/dev/null | head -n 1)"
  [ x"$port" != x"" ] || port=4929
  local url="http://localhost:${port}/api/v1"
  local reply
  if ! reply="$(curl -sS -f --max-time $__HCC_TIMEOUT "$url" 2>&1)"; then
    __hcc_error "local gateway does not respond at $url: $reply"
  fi
}


__hcc_check_host() {
  local names="$1"

  __hcc_check_capabilities "$names"
  __hcc_check_gateway_service

  local log_dir=/var/log
  [ ! -d /var/log/cvmfs ] || log_dir=/var/log/cvmfs
  __hcc_check_space "log directory" $log_dir
}


__hcc_check_whitelist() {
  local name="$1"

  local expiry
  if ! expiry=$(get_expiry $name $CVMFS_STRATUM0); then
    __hcc_error "$name: cannot read whitelist from $CVMFS_STRATUM0"
    return
  fi
  if [ $expiry -lt 0 ]; then
    __hcc_error "$name: whitelist expired"
  elif [ $expiry -lt $(($__HCC_WHITELIST_WARN_DAYS * 86400)) ]; then
    __hcc_warning "$name: whitelist expires in $(($expiry / 3600)) hours"
  fi
}


__hcc_check_keys() {
  local name="$1"
  local upstream_type="$2"

  local keys="pub crt"
  if [ x"$upstream_type" = x"gw" ]; then
    keys="$keys gw"
  else
    keys="$keys key"
  fi
  local key
  for key in $keys; do
    if [ ! -r /etc/cvmfs/keys/${name}.${key} ]; then
      __hcc_error "$name: /etc/cvmfs/keys/${name}.${key} is missing or not readable"
    fi
  done
}


__hcc_check_gateway() {
  local name="$1"

  local gateway_url
  gateway_url="$(get_upstream_config $CVMFS_UPSTREAM_STORAGE)"
  local reply
  if ! reply="$(curl -sS -f --max-time $__HCC_TIMEOUT "${gateway_url}/repos/${name}" 2>&1)"; then
    __hcc_error "$name: cannot reach gateway at $gateway_url: $reply"
    return
  fi
  if ! echo "$reply" | grep -q '"status": *"ok"'; then
    __hcc_error "$name: gateway at $gateway_url does not serve the repository: $reply"
  elif echo "$reply" | grep -q '"enabled": *false'; then
    __hcc_warning "$name: repository is disabled on the gateway at $gateway_url"
  fi
}


__hcc_check_mounts() {
  local name="$1"
  local upstream_type="$2"

  local rdonly_dir="${CVMFS_SPOOL_DIR}/rdonly"
  local union_dir="/cvmfs/$name"

  if is_mountless $name; then
    if is_mounted "$rdonly_dir" || is_mounted "$union_dir"; then
      __hcc_warning "$name: mounted although CVMFS_MOUNTLESS=true"
    fi
    return
  fi

  if [ x"$CVMFS_MOUNTLESS" = x"" ] && \
     ! is_mounted "$rdonly_dir" && ! is_mounted "$union_dir"; then
    __hcc_error "$name: not mounted (set CVMFS_MOUNTLESS=true in server.conf" \
                "if the repository is meant to be mountless)"
    return
  fi

  local rdonly_ok=1
  if ! is_mounted "$rdonly_dir"; then
    __hcc_error "$name: $rdonly_dir is not mounted"
    rdonly_ok=0
  elif ! timeout $__HCC_TIMEOUT stat "$rdonly_dir/." > /dev/null 2>&1; then
    __hcc_error "$name: $rdonly_dir does not respond"
    rdonly_ok=0
  fi

  if ! is_mounted "$union_dir"; then
    __hcc_error "$name: $union_dir is not mounted"
  elif is_in_transaction $name && is_mounted "$union_dir" "^.* ro[, ].*$"; then
    __hcc_error "$name: in a transaction but $union_dir is mounted read-only"
  elif ! is_in_transaction $name && is_mounted "$union_dir" "^.* rw[, ].*$"; then
    __hcc_error "$name: not in a transaction but $union_dir is mounted read/write"
  fi

  # On a gateway publisher, the read-only mount lags behind whenever another
  # publisher commits, and the next transaction updates it.
  [ x"$upstream_type" != x"gw" ] || return 0
  [ $rdonly_ok -eq 1 ] || return 0
  # not is_publishing: taking the lock, even briefly, can make a concurrent
  # publish fail
  if is_in_transaction $name || is_checked_out $name || \
     [ -f "${CVMFS_SPOOL_DIR}/is_publishing.lock" ]; then
    return 0
  fi
  local mounted_hash
  local published_hash
  mounted_hash="$(get_mounted_root_hash $name)" || true
  published_hash="$(get_published_root_hash $name)" || true
  if [ x"$published_hash" = x"" ]; then
    __hcc_error "$name: cannot read the published manifest from $CVMFS_STRATUM0"
  elif [ x"$mounted_hash" != x"$published_hash" ]; then
    __hcc_warning "$name: $rdonly_dir is not on the published revision" \
                  "(run 'cvmfs_server mount $name')"
  fi
}


__hcc_check_transaction_age() {
  local name="$1"

  is_in_transaction $name || return 0
  local since
  since=$(stat -c %Y "${CVMFS_SPOOL_DIR}/in_transaction.lock" 2>/dev/null) || return 0
  local hours=$(( ($(date +%s) - $since) / 3600 ))
  if [ $hours -ge $__HCC_TRANSACTION_WARN_HOURS ]; then
    __hcc_warning "$name: transaction open for $hours hours"
  fi
}


__hcc_check_repository() {
  local name="$1"

  load_repo_config $name

  if is_stratum1 $name; then
    return 0
  fi

  if ! check_repository_compatibility $name "nokill"; then
    __hcc_error "$name: incompatible layout revision $(repository_creator_version $name)" \
                "(run 'cvmfs_server migrate $name')"
  fi

  local upstream_type
  upstream_type=$(get_upstream_type $CVMFS_UPSTREAM_STORAGE)

  __hcc_check_space "$name: spool area" "$CVMFS_SPOOL_DIR"
  local spool_fs
  spool_fs="$(__hcc_fs_of "$CVMFS_SPOOL_DIR")"
  local tmp_dir
  tmp_dir="$(echo "$CVMFS_UPSTREAM_STORAGE" | cut -d, -f2)"
  # not created for every upstream type
  if [ -d "$tmp_dir" ] && [ x"$(__hcc_fs_of "$tmp_dir")" != x"$spool_fs" ]; then
    __hcc_check_space "$name: temporary directory" "$tmp_dir"
  fi
  if is_local_upstream $CVMFS_UPSTREAM_STORAGE; then
    local storage_dir
    storage_dir="$(get_upstream_config $CVMFS_UPSTREAM_STORAGE)"
    if [ x"$(__hcc_fs_of "$storage_dir")" != x"$spool_fs" ]; then
      __hcc_check_space "$name: storage" "$storage_dir"
    fi
  fi

  __hcc_check_keys $name $upstream_type
  __hcc_check_whitelist $name
  if [ x"$upstream_type" = x"gw" ]; then
    __hcc_check_gateway $name
  fi
  __hcc_check_mounts $name $upstream_type
  __hcc_check_transaction_age $name
}


cvmfs_server_health_check() {
  local names=""

  OPTIND=1
  while getopts "" option; do
    case $option in
      ?)
        shift $(($OPTIND-2))
        usage "Command health-check: Unrecognized option: $1"
      ;;
    esac
  done
  shift $(($OPTIND-1))

  if [ $# -eq 0 ]; then
    names="$(ls /etc/cvmfs/repositories.d 2>/dev/null)"
  else
    names=$(get_or_guess_multiple_repository_names "$@")
    check_multiple_repository_existence "$names"
  fi

  # Each check runs in a subshell: repository configurations must not leak
  # into each other, and a die() or a failing command under `set -e` must not
  # stop the other checks.
  local report
  report="$(__hcc_check_host "$names" 2>&1)" || true
  local name
  local output
  for name in $names; do
    if ! output="$(__hcc_check_repository $name 2>&1)"; then
      output="$output
Error: $name: health check aborted"
    fi
    report="$report
$output"
  done
  report="$(echo "$report" | grep -v '^$')" || true

  if [ x"$report" = x"" ]; then
    echo "OK"
    return 0
  fi
  echo "$report"
  if echo "$report" | grep -q '^Error: '; then
    return 2
  fi
  return 1
}
