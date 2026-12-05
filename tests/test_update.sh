#!/usr/bin/env bash
# Tests for update.sh, the weekly self-update. Run with: bash tests/test_update.sh
#
# Builds a throwaway "GitHub" (a local bare repo) and a "Pi" clone of it, with
# a stand-in installer, then runs the real kiosk/update.sh in several
# situations: releases, unreleased work, pre-releases, a withdrawn release,
# system package updates, and failures.
# The reboot, apt-get and dpkg are replaced with stand-ins, so this is safe to
# run anywhere.

set -uo pipefail

PROJECT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

export DPWT_UPDATE_LOG="$WORK/update.log"
export DPWT_REBOOT_CMD=true
# Stand-in apt-get and dpkg: they record how they were called. A dry run (-s)
# prints the plan in $WORK/plan. They fail when told to: APT_FAIL=update,
# full-upgrade, upgrade, or -s (the dry run).
export DPWT_APT_GET="$WORK/apt-get" DPWT_DPKG="$WORK/dpkg" DPWT_APT_TIMEOUT=10
cat > "$DPWT_APT_GET" <<STUB
#!/usr/bin/env bash
echo "apt-get \$* (DEBIAN_FRONTEND=\${DEBIAN_FRONTEND:-})" >> "$WORK/packages.calls"
dry=no
for arg in "\$@"; do [ "\$arg" = -s ] && dry=yes; done
if [ "\$dry" = yes ]; then
  [ "\${APT_FAIL:-}" = -s ] && { echo "stand-in dry run failing" >&2; exit 100; }
  cat "$WORK/plan" 2>/dev/null
  exit 0
fi
for arg in "\$@"; do [ "\$arg" = "\${APT_FAIL:-}" ] && { echo "stand-in apt-get failing"; exit 100; }; done
exit 0
STUB
printf '#!/usr/bin/env bash\necho "dpkg $*" >> "%s/packages.calls"\n' "$WORK" > "$DPWT_DPKG"
chmod +x "$DPWT_APT_GET" "$DPWT_DPKG"
export GIT_AUTHOR_NAME=test GIT_AUTHOR_EMAIL=test@example.com
export GIT_COMMITTER_NAME=test GIT_COMMITTER_EMAIL=test@example.com

failures=0
pass() { echo "  ok    $1"; }
fail() { echo "  FAIL  $1"; failures=$((failures + 1)); }
expect_log() { # description, pattern
  if grep -q -- "$2" "$DPWT_UPDATE_LOG"; then pass "$1"; else fail "$1 (log: $(tr '\n' '|' < "$DPWT_UPDATE_LOG"))"; fi
}
expect_no_log() {
  if grep -q -- "$2" "$DPWT_UPDATE_LOG"; then fail "$1"; else pass "$1"; fi
}
expect_on() { # description, pi folder, dev folder, what the Pi should be on
  if [ "$(git -C "$2" rev-parse HEAD)" = "$(git -C "$3" rev-parse "$4^{commit}")" ]; then
    pass "$1"
  else
    fail "$1 (on $(git -C "$2" describe --tags --always))"
  fi
}

STUB_INSTALLER='#!/usr/bin/env bash
echo "stand-in installer ran with: $*"'

# A "GitHub" and a developer's copy that publishes to it, starting with the
# given updater at the given path.
make_github() { # name, updater source file, updater path in the repo
  git init -q --bare -b main "$WORK/$1.git"
  git clone -q "$WORK/$1.git" "$WORK/$1-dev" 2>/dev/null
  mkdir -p "$(dirname "$WORK/$1-dev/$3")"
  cp "$2" "$WORK/$1-dev/$3"
  printf '%s\n' "$STUB_INSTALLER" > "$WORK/$1-dev/install.sh"
  chmod +x "$WORK/$1-dev/install.sh" "$WORK/$1-dev/$3"
  git -C "$WORK/$1-dev" add -A
  git -C "$WORK/$1-dev" commit -qm "first version"
  git -C "$WORK/$1-dev" push -q origin main
}
publish() { # dev folder, message: commit a change to main and push it
  echo "$2" >> "$1/CHANGES"
  git -C "$1" add -A
  git -C "$1" commit -qm "$2"
  git -C "$1" push -q origin main
}
release() { # dev folder, tag: tag main's tip as a release and push the tag
  git -C "$1" tag "$2"
  git -C "$1" push -q origin "$2"
}
run_update() { : > "$DPWT_UPDATE_LOG"; : > "$WORK/packages.calls"; "$@"; }
set_plan() { printf '%s\n' "$@" > "$WORK/plan"; } # lines of a dry run
expect_call() { # description, pattern for a line in packages.calls
  if grep -q -- "$2" "$WORK/packages.calls"; then pass "$1"; else fail "$1 (calls: $(tr '\n' '|' < "$WORK/packages.calls"))"; fi
}
expect_no_call() {
  if grep -q -- "$2" "$WORK/packages.calls"; then fail "$1"; else pass "$1"; fi
}

make_github hub "$PROJECT_DIR/kiosk/update.sh" kiosk/update.sh
DEV="$WORK/hub-dev"
PI="$WORK/pi"
git clone -q "$WORK/hub.git" "$PI"
UPDATE="$PI/kiosk/update.sh"

echo "Before any release is published:"
first="$(git -C "$PI" rev-parse HEAD)"
run_update "$UPDATE"
expect_log "says there's nothing to install" "no releases published yet"
expect_no_log "doesn't run the installer" "re-running installer"
expect_log "still reboots" "rebooting"
expect_on "stays where it is" "$PI" "$DEV" "$first"

echo "When a release is published:"
publish "$DEV" "second version"
release "$DEV" v1.0.0
run_update "$UPDATE"
expect_log "switches to it" "updated .* -> v1.0.0"
expect_log "re-runs the installer" "stand-in installer ran with:"
expect_log "reports the installer finished" "installer finished"
expect_log "reboots" "rebooting"
expect_on "ends up on the release" "$PI" "$DEV" v1.0.0

echo "When nothing new has been released:"
run_update "$UPDATE"
expect_log "reports it's up to date" "already up to date (v1.0.0)"
expect_no_log "doesn't run the installer" "re-running installer"
expect_log "still reboots" "rebooting"

echo "System packages, every week:"
expect_call "first finishes any interrupted package update" "^dpkg --configure -a$"
expect_call "downloads the package list" "^apt-get -q -o DPkg::Lock::Timeout=300 update "
expect_call "checks the full update with a dry run first" " -s full-upgrade "
expect_call "installs every update, without asking questions" " -y .* full-upgrade (DEBIAN_FRONTEND=noninteractive)"
expect_call "keeps the Pi's own settings files" "force-confold"
expect_no_call "never runs autoremove" "autoremove"
expect_log "logs it" "system packages updated (full-upgrade)"
if [ "$(grep -n "system packages updated" "$DPWT_UPDATE_LOG" | cut -d: -f1)" -lt "$(grep -n "rebooting" "$DPWT_UPDATE_LOG" | cut -d: -f1)" ]; then
  pass "before rebooting"
else
  fail "before rebooting"
fi

echo "When the package list can't be downloaded:"
APT_FAIL=update run_update "$UPDATE"
expect_log "logs the failure" "downloading the package list FAILED"
expect_no_call "skips installing updates" " upgrade "
expect_log "still reboots" "rebooting"

echo "When an update replaces a library with a newer version of it:"
set_plan "Inst libcamera-ipa [0.7.2] (0.8.0 Raspberry Pi:stable [arm64])" \
  "Inst libcamera0.8 (0.8.0 Raspberry Pi:stable [arm64])" \
  "Remv libcamera0.7 [0.7.2]"
run_update "$UPDATE"
expect_call "installs the full update" " -y .* full-upgrade "
expect_log "logs what it replaces" "replacing older versions: libcamera0.7"

echo "When the full update would remove something else:"
for removed in "Remv chromium:arm64 [156.0]" "Remv libgone1 [1.0]"; do
  set_plan "Inst libcamera0.8 (0.8.0 Raspberry Pi:stable [arm64])" "Remv libcamera0.7 [0.7.2]" "$removed"
  run_update "$UPDATE"
  name="$(echo "$removed" | cut -d' ' -f2 | cut -d: -f1)"
  expect_no_call "skips the full update ($name)" " -y .* full-upgrade "
  expect_call "installs only updates that remove nothing ($name)" " -y --with-new-pkgs .* upgrade "
  expect_log "logs what it would have removed ($name)" "would remove: $name"
done
expect_no_log "doesn't count the replaced library" "would remove: libcamera0.7"
set_plan "Remv python3 [3.13]" "Inst python3.14 (3.14)"
run_update "$UPDATE"
expect_log "only libraries count as replaced by a newer version" "would remove: python3"
rm -f "$WORK/plan"

echo "When the dry run fails:"
APT_FAIL=-s run_update "$UPDATE"
expect_log "logs it" "checking the full update FAILED"
expect_call "installs only updates that remove nothing" " -y --with-new-pkgs .* upgrade "
expect_log "still reboots" "rebooting"

echo "When installing package updates fails:"
APT_FAIL=full-upgrade run_update "$UPDATE"
expect_log "logs the failure" "updating system packages FAILED"
expect_log "still reboots" "rebooting"

echo "When package updates take too long:"
printf '#!/usr/bin/env bash\nsleep 30\n' > "$WORK/slow-apt-get"
chmod +x "$WORK/slow-apt-get"
start=$SECONDS
DPWT_APT_GET="$WORK/slow-apt-get" DPWT_APT_TIMEOUT=1 run_update "$UPDATE"
if [ $((SECONDS - start)) -lt 15 ]; then pass "gives up on them"; else fail "gives up on them (took $((SECONDS - start))s)"; fi
expect_log "and still reboots" "rebooting"

echo "When the log has grown long:"
seq 1 6000 > "$DPWT_UPDATE_LOG"
: > "$WORK/packages.calls"
"$UPDATE"
if [ "$(wc -l < "$DPWT_UPDATE_LOG")" -le 5100 ] && ! grep -qx 1 "$DPWT_UPDATE_LOG"; then
  pass "keeps only the latest lines"
else
  fail "keeps only the latest lines ($(wc -l < "$DPWT_UPDATE_LOG") lines)"
fi
expect_log "and still logs this week's update" "rebooting"

echo "When there's unreleased work on main, and a pre-release:"
publish "$DEV" "work in progress"
publish "$DEV" "more work in progress"
release "$DEV" v1.1.0-beta.1
run_update "$UPDATE"
expect_log "ignores both" "already up to date (v1.0.0)"
expect_on "stays on the release" "$PI" "$DEV" v1.0.0

echo "When the next release comes out:"
release "$DEV" v1.1.0
run_update "$UPDATE"
expect_log "switches to it" "updated .* -> v1.1.0"
expect_on "ends up on it" "$PI" "$DEV" v1.1.0

echo "Versions compare as numbers, not text (1.10 is newer than 1.9):"
publish "$DEV" "version 1.10"
release "$DEV" v1.10.0
publish "$DEV" "a fix, mislabeled as 1.9"
release "$DEV" v1.9.0
run_update "$UPDATE"
expect_on "picks 1.10.0" "$PI" "$DEV" v1.10.0

echo "When a bad release is withdrawn (its tag deleted on GitHub):"
git -C "$DEV" push -q origin :refs/tags/v1.10.0
git -C "$DEV" tag -d v1.10.0 > /dev/null
run_update "$UPDATE"
expect_log "goes back to the newest remaining release" "updated .* -> v1.9.0"
expect_on "ends up on it" "$PI" "$DEV" v1.9.0

echo "When the Pi's copy was edited and the edit is in the way:"
echo "edited on the Pi" >> "$PI/CHANGES"
publish "$DEV" "version 1.11"
release "$DEV" v1.11.0
run_update "$UPDATE"
expect_log "logs that it couldn't switch" "switching to v1.11.0 FAILED"
expect_log "still reboots" "rebooting"
expect_on "keeps its current version" "$PI" "$DEV" v1.9.0
git -C "$PI" checkout -q -- CHANGES

echo "When GitHub can't be reached:"
git -C "$PI" remote set-url origin "$WORK/nowhere.git"
run_update "$UPDATE"
expect_log "logs the failure" "git fetch FAILED"
expect_log "still reboots" "rebooting"
expect_on "keeps its current version" "$PI" "$DEV" v1.9.0
git -C "$PI" remote set-url origin "$WORK/hub.git"

echo "When the installer fails:"
printf '#!/usr/bin/env bash\necho "stand-in installer failing"; exit 1\n' > "$DEV/install.sh"
publish "$DEV" "version with a failing installer"
release "$DEV" v1.12.0
run_update "$UPDATE"
expect_log "logs the failure" "installer FAILED"
expect_log "still reboots" "rebooting"
expect_on "keeps the new version" "$PI" "$DEV" v1.12.0

echo
if [ "$failures" -eq 0 ]; then
  echo "All update.sh tests passed."
else
  echo "$failures update.sh test(s) failed."
  exit 1
fi
