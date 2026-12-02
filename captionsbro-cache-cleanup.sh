#!/bin/bash
# Deletes everything in ~/Library/Caches/captionsbro-cli that no run is using.
# Run by the Stop and SessionEnd hooks in ~/.claude/settings.json, so whatever a
# Captions Bro skill/script left behind (DerivedData, SourcePackages, appium runs,
# tutorial renders, venvs, recordings, results) is gone once the work is done.
#
# "In use" = touched in the last IDLE_MIN minutes (longer while xcodebuild/appium
# is running), or held open by a process. Pool/lease state files are kept (bytes).
#
# Usage: captionsbro-cache-cleanup.sh [--now]   (--now: no idle grace, still skips open files)
set -u
CACHE="$HOME/Library/Caches/captionsbro-cli"
[ -d "$CACHE" ] || exit 0

IDLE_MIN=30
pgrep -q -f 'xcodebuild|appium|t\.sh|run\.sh|simctl io .* recordVideo' && IDLE_MIN=120
[ "${1:-}" = "--now" ] && IDLE_MIN=0

LOCK="${TMPDIR:-/tmp}/captionsbro-cache-cleanup.lock"
mkdir "$LOCK" 2>/dev/null || exit 0          # another cleanup is running
trap 'rmdir "$LOCK"' EXIT

LOG="$HOME/Library/Logs/captionsbro-cache-cleanup.log"
before=$(df -k /System/Volumes/Data | awk 'NR==2{print $4}')

for e in "$CACHE"/* "$CACHE"/.[!.]*; do
  [ -e "$e" ] || continue
  name=$(basename "$e")
  case "$name" in
    *.lock|slots|appium-leases|wda-session|sim.log) continue ;;   # pool/lease state
  esac
  if [ "$IDLE_MIN" -gt 0 ] && [ -n "$(find "$e" -mmin -"$IDLE_MIN" -print -quit 2>/dev/null)" ]; then
    continue                                                     # still being written
  fi
  if [ -n "$(lsof -t +D "$e" 2>/dev/null | head -1)" ]; then
    continue                                                     # a process holds it
  fi
  rm -rf "${e:?}"
  echo "$(date '+%F %T') deleted $name" >> "$LOG"
done

after=$(df -k /System/Volumes/Data | awk 'NR==2{print $4}')
freed=$(( (after - before) / 1024 ))
[ "$freed" -gt 0 ] && echo "$(date '+%F %T') freed ${freed} MB" >> "$LOG"
exit 0
