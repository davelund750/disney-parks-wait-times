#!/usr/bin/env bash
# Weekly self-update: switch to the newest release published on GitHub (the
# newest vX.Y.Z tag, never unreleased work on main), re-run the installer if
# that changed anything (so setup changes apply too, not just app files),
# update Raspberry Pi OS's own packages (security fixes, Chromium), then
# reboot. The reboot happens every week, updates or not, which also clears
# Chromium's memory build-up on a small Pi, and starts any updated system
# software.
#
# Run as root by disney-parks-update.timer (installed by install.sh). To run it now:
#   sudo systemctl start disney-parks-update.service
# Log: /var/log/disney-parks-update.log
#
# For tests (tests/test_update.sh), DPWT_UPDATE_LOG changes the log file,
# DPWT_REBOOT_CMD replaces the reboot with another command, DPWT_APT_GET and
# DPWT_DPKG replace apt-get and dpkg, and DPWT_APT_TIMEOUT changes how long
# each package step may take.

set -uo pipefail

# The project folder: this script lives in its kiosk/ folder.
APP_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# Owner of the project folder (GNU stat on the Pi; BSD stat elsewhere).
APP_USER="$(stat -c %U "$APP_DIR" 2>/dev/null || stat -f %Su "$APP_DIR")"
LOG_FILE="${DPWT_UPDATE_LOG:-/var/log/disney-parks-update.log}"

APT_GET="${DPWT_APT_GET:-apt-get}"
DPKG="${DPWT_DPKG:-dpkg}"
APT_TIMEOUT="${DPWT_APT_TIMEOUT:-45m}"

log() { echo "$(date '+%F %T') $*" >> "$LOG_FILE"; }
# git runs as the folder's owner: as root, it refuses a repo someone else owns.
as_owner() {
  if [ "$(id -u)" -eq 0 ] && [ "$APP_USER" != "root" ]; then
    runuser -u "$APP_USER" -- "$@"
  else
    "$@"
  fi
}

# The newest release: the highest vX.Y.Z tag. Pre-releases like v1.1.0-beta.1
# are left out, so they never reach kiosks.
latest_release() {
  as_owner git tag --list 'v*' --sort=-version:refname \
    | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' | sed -n 1p
}

# Runs a package step with a time limit, so a stuck download or install
# can't stop the weekly reboot.
limited() {
  if command -v timeout > /dev/null; then timeout "$APT_TIMEOUT" "$@"; else "$@"; fi
}

# Updates Raspberry Pi OS's own packages. Never blocks the reboot: a failure is
# logged, and next week tries again.
update_packages() {
  log "updating system packages"
  # No questions: there's no one at the kiosk to answer them.
  export DEBIAN_FRONTEND=noninteractive
  # Finish an update that a power cut interrupted; until then, apt refuses to
  # install anything.
  limited "$DPKG" --configure -a >> "$LOG_FILE" 2>&1 \
    || log "finishing an interrupted package update FAILED (see above)"
  # Waits up to 5 minutes if something else is using apt.
  local apt=(limited "$APT_GET" -q -o DPkg::Lock::Timeout=300)
  if ! "${apt[@]}" update >> "$LOG_FILE" 2>&1; then
    log "downloading the package list FAILED (see above); skipping package updates"
    return
  fi
  # "upgrade --with-new-pkgs" installs updates and anything new they need (like
  # a new kernel) but never removes a package, unlike "full-upgrade". When an
  # update changes a settings file, the Pi's own copy is kept.
  if "${apt[@]}" -y --with-new-pkgs \
      -o Dpkg::Options::=--force-confdef -o Dpkg::Options::=--force-confold \
      upgrade >> "$LOG_FILE" 2>&1; then
    log "system packages updated"
  else
    log "updating system packages FAILED (see above); rebooting anyway"
  fi
  "${apt[@]}" clean >> "$LOG_FILE" 2>&1 || true
}

# The log gets the package updates' output too: keep only its last 5000 lines.
trim_log() {
  if [ -f "$LOG_FILE" ] && [ "$(wc -l < "$LOG_FILE")" -gt 5000 ]; then
    tail -n 5000 "$LOG_FILE" > "$LOG_FILE.tmp" && mv "$LOG_FILE.tmp" "$LOG_FILE"
  fi
}

# Everything runs inside main(), so bash has read this whole file before the
# checkout below can replace it.
main() {
  cd "$APP_DIR" || exit 1
  trim_log
  log "checking for updates"

  # Tags deleted on GitHub are dropped here too, so withdrawing a bad release
  # there sends kiosks back to the one before it.
  if ! as_owner git fetch --quiet --tags --prune --prune-tags --force origin >> "$LOG_FILE" 2>&1; then
    log "git fetch FAILED (see above); keeping the current version"
  elif ! release="$(latest_release)" || [ -z "$release" ]; then
    log "no releases published yet; keeping the current version"
  else
    before="$(as_owner git rev-parse HEAD)"
    target="$(as_owner git rev-parse "$release^{commit}")"
    if [ "$before" = "$target" ]; then
      log "already up to date ($release)"
    elif as_owner git -c advice.detachedHead=false checkout --quiet --detach "$release" >> "$LOG_FILE" 2>&1; then
      log "updated ${before:0:7} -> $release; re-running installer"
      # SUDO_USER tells the installer whose desktop and home folder to set up.
      if SUDO_USER="$APP_USER" ./install.sh >> "$LOG_FILE" 2>&1; then
        log "installer finished"
      else
        log "installer FAILED (see above); rebooting anyway"
      fi
    else
      log "switching to $release FAILED (see above); keeping the current version"
    fi
  fi

  update_packages

  log "rebooting"
  if [ -n "${DPWT_REBOOT_CMD:-}" ]; then
    "$DPWT_REBOOT_CMD"
  else
    systemctl reboot
  fi
}

main "$@"
exit
