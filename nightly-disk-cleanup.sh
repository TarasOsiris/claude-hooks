#!/bin/bash
# Nightly aggressive disk cleanup for every Mac (installed by install.sh into ~/.claude/hooks).
# Deletes rebuildable developer data only. Run nightly ~04:00 by a T3 scheduled task on
# ChatGPT Sol 6.2; safe to run by hand.
#
#   nightly-disk-cleanup.sh            run only when the machine is idle (exit 3 = busy, skipped)
#   nightly-disk-cleanup.sh --check    only report whether the machine is busy (exit 0 idle / 3 busy)
#   nightly-disk-cleanup.sh --force    run even if busy (still skips anything running or held open)
#
# Never touches: source code, git-tracked folders, worktree contents other than ignored build
# folders, Archives from the last 30 days, running simulators/emulators, memory/ folders.
set -u
HOOKS="$(cd "$(dirname "$0")" && pwd)"
LOG="$HOME/Library/Logs/nightly-disk-cleanup.log"
mkdir -p "$(dirname "$LOG")"
log() { echo "$(date '+%F %T') $*" | tee -a "$LOG"; }
free_gb() { df -g /System/Volumes/Data | awk 'NR==2{print $4}'; }
L="$HOME/Library"; AS="$L/Application Support"
ROOTS=(); for r in "$HOME/repo" "$HOME/Documents/repo" "$HOME/Documents/Projects" "$HOME/Documents/GitHub" "$HOME/Developer" "$HOME/Projects" "$HOME/projects" "$HOME/code" "$HOME/src" "$HOME/dev" "$HOME/work" "$HOME/.t3/worktrees"; do [ -d "$r" ] && ROOTS+=("$r"); done

# ---- 1. Is anything else working? ------------------------------------------------------
busy=$(pgrep -fl 'xcodebuild|swift-build|GradleDaemon|gradlew|appium|scripts/t\.sh|ffmpeg|simctl io .* recordVideo|npm (install|ci)|pnpm install|brew (install|upgrade)' | grep -v nightly-disk-cleanup | grep -v -- '-tune zerolatency' | head -5)
# Not busy: an emulator kept running (step 6 skips running AVDs) and the ffmpeg that streams its
# screen to T3's Device panel (expo-device-hub: rawvideo from pipe:0, -tune zerolatency).
recent=$(find "$HOME/.claude/projects" "$HOME/.codex/sessions" -type f -name '*.jsonl' -mmin -20 2>/dev/null | grep -vi nightly | head -3)
case "${1:-}" in
  --check) if [ -n "$busy$recent" ]; then echo "BUSY"; echo "$busy"; echo "$recent"; exit 3; else echo "IDLE"; exit 0; fi ;;
  --force) ;;
  *) if [ -n "$busy" ]; then log "SKIPPED — busy: $(echo "$busy" | tr '\n' ';' | cut -c1-300)"; exit 3; fi ;;
esac

LOCK="${TMPDIR:-/tmp}/nightly-disk-cleanup.lock"
mkdir "$LOCK" 2>/dev/null || { log "SKIPPED — another cleanup is running"; exit 3; }
trap 'rmdir "$LOCK"' EXIT

before=$(free_gb); log "START $(scutil --get ComputerName 2>/dev/null) free=${before}G"

# ---- 2. Rebuildable caches ---------------------------------------------------------------
rm -rf "$L/Developer/Xcode/DerivedData/"* \
       "$L/Developer/Xcode/iOS DeviceSupport/"* "$L/Developer/Xcode/watchOS DeviceSupport/"* \
       "$L/Developer/Xcode/macOS DeviceSupport/"* "$L/Developer/Xcode/tvOS DeviceSupport/"* \
       "$L/Developer/Xcode/visionOS DeviceSupport/"* "$L/Developer/Xcode/DocumentationCache" \
       "$L/Developer/CoreSimulator/Caches/"* "$L/Developer/Xcode/Products/"* \
       "$L/Caches/org.swift.swiftpm" "$L/Caches/com.apple.dt.Xcode" \
       "$L/Caches/Homebrew" "$L/Caches/pip" "$L/Caches/node-gyp" "$L/Caches/ms-playwright" \
       "$L/Caches/Google" "$L/Caches/com.google.antigravity" "$L/Caches/com.google.antigravity.ShipIt" \
       "$L/Caches/org.python.python" "$L/Caches/t3code-updater" "$L/Caches/CocoaPods" "$L/Caches/Yarn" \
       "$L/Caches/pnpm" "$L/Caches/typescript" "$L/Caches/go-build" \
       "$HOME/.npm/_cacache" "$HOME/.cache/huggingface" "$HOME/.cache/pip" "$HOME/.cache/uv" \
       "$HOME/.gradle/caches" "$HOME/.gradle/daemon" "$HOME/.gradle/wrapper/dists" "$HOME/.gradle/native" \
       "$HOME/.android/cache" "$HOME/.konan/cache" "$HOME/.cocoapods/repos/trunk" \
       "$AS/Claude/vm_bundles" "$AS/Claude-Account2/vm_bundles" \
       "$AS/Claude/Cache" "$AS/Claude-Account2/Cache" "$AS/Claude/Code Cache" "$AS/Claude-Account2/Code Cache" \
       2>/dev/null
find "$L/Logs" -mindepth 1 -maxdepth 1 ! -name 'nightly-disk-cleanup.log' ! -name 'captionsbro-cache-cleanup.log' -exec rm -rf {} + 2>/dev/null
command -v brew >/dev/null && brew cleanup -s --prune=all >/dev/null 2>&1
log "caches done free=$(free_gb)G"

# ---- 3. Captions Bro shared cache: everything not held open -----------------------------
if [ -x "$HOOKS/captionsbro-cache-cleanup.sh" ]; then "$HOOKS/captionsbro-cache-cleanup.sh" --now
elif [ -d "$L/Caches/captionsbro-cli" ]; then
  for e in "$L/Caches/captionsbro-cli"/*; do
    case "$(basename "$e")" in *.lock|slots|appium-leases|wda-session|sim.log) continue ;; esac
    [ -z "$(lsof -t +D "$e" 2>/dev/null | head -1)" ] && rm -rf "${e:?}"
  done
fi

# ---- 4. Xcode archives older than 30 days ------------------------------------------------
find "$L/Developer/Xcode/Archives" -mindepth 1 -maxdepth 1 -type d -mtime +30 -exec rm -rf {} + 2>/dev/null

# ---- 5. Simulators: delete unavailable, erase every shut-down device, drop unused runtimes -
if command -v xcrun >/dev/null && xcrun simctl help >/dev/null 2>&1; then
  xcrun simctl delete unavailable >/dev/null 2>&1
  xcrun simctl list devices -j 2>/dev/null | python3 -c '
import json,sys
for rt,devs in json.load(sys.stdin)["devices"].items():
    for d in devs:
        if d.get("state")=="Shutdown" and d.get("isAvailable",True): print(d["udid"])' |
  while read -r u; do xcrun simctl erase "$u" >/dev/null 2>&1; done
  # runtime disk images no device uses, except the newest per platform
  python3 - <<'PY' | while read -r id; do xcrun simctl runtime delete "$id" >/dev/null 2>&1; done
import json,subprocess
try:
    imgs=json.loads(subprocess.run(["xcrun","simctl","runtime","list","-j"],capture_output=True,text=True).stdout or "{}")
    devs=json.loads(subprocess.run(["xcrun","simctl","list","devices","-j"],capture_output=True,text=True).stdout)["devices"]
    rts=json.loads(subprocess.run(["xcrun","simctl","list","runtimes","-j"],capture_output=True,text=True).stdout)["runtimes"]
except Exception: raise SystemExit
used={k for k,v in devs.items() if v}
ident_by_build={r.get("buildversion"):r.get("identifier") for r in rts}
newest={}
for i in imgs.values():
    p=i.get("platformIdentifier",""); v=tuple(int(x) for x in str(i.get("version","0")).split(".") if x.isdigit())
    if p not in newest or v>newest[p][0]: newest[p]=(v,i["identifier"])
keep={x[1] for x in newest.values()}
for i in imgs.values():
    if i.get("state")!="Ready" or i["identifier"] in keep: continue
    if ident_by_build.get(i.get("build")) not in used: print(i["identifier"])
PY
fi
log "simulators done free=$(free_gb)G"

# ---- 6. Android emulators: wipe data of every AVD that isn't running ---------------------
for avd in "$HOME/.android/avd"/*.avd; do
  [ -d "$avd" ] || continue
  name=$(basename "$avd" .avd)
  pgrep -f "qemu.*(@|-avd )$name( |$)" >/dev/null && continue
  rm -rf "${avd:?}"/userdata-qemu.img* "${avd:?}"/cache.img* "${avd:?}"/snapshots "${avd:?}"/data "${avd:?}"/*.lock 2>/dev/null
done
log "emulators done free=$(free_gb)G"

# ---- 7. Build folders of all projects (git-ignored only) + stale node_modules ------------
if [ ${#ROOTS[@]} -gt 0 ]; then
  find "${ROOTS[@]}" -maxdepth 6 -type d \
    \( -name build -o -name .gradle -o -name .build -o -name .cxx -o -name DerivedData -o -name .kotlin \
       -o -name .externalNativeBuild -o -name Pods -o -name .dart_tool -o -name .next -o -name .turbo \) \
    -not -path '*/node_modules/*' -prune 2>/dev/null |
  while read -r d; do
    r=$(git -C "$(dirname "$d")" rev-parse --show-toplevel 2>/dev/null)
    if [ -n "$r" ] && git -C "$r" check-ignore -q "$d" 2>/dev/null && [ -z "$(lsof -t +D "$d" 2>/dev/null | head -1)" ]; then
      rm -rf "${d:?}"
    fi
  done
  find "${ROOTS[@]}" -maxdepth 5 -type d -name node_modules -prune 2>/dev/null |
  while read -r d; do
    p=$(dirname "$d")
    [ -z "$(find "$p" -maxdepth 1 -mtime -2 -print -quit)" ] && [ -z "$(find "$d" -maxdepth 1 -mtime -2 -print -quit)" ] && rm -rf "${d:?}"
  done
fi
log "build folders done free=$(free_gb)G"

# ---- 8. Old agent logs and scratch (memory folders untouched) ----------------------------
find "$HOME/.claude/projects" -type f -name '*.jsonl' -mtime +14 -delete 2>/dev/null
find "$HOME/.claude/projects" -type d -name tool-results -mtime +3 -prune -exec rm -rf {} + 2>/dev/null
find "$HOME/.codex/sessions" "$HOME/.codex/archived_sessions" -type f -mtime +14 -delete 2>/dev/null
find "/private/tmp/claude-$(id -u)" /tmp/captionsbro-shots -mindepth 1 -maxdepth 1 -mtime +2 -exec rm -rf {} + 2>/dev/null
rm -rf "$HOME/.Trash/"* 2>/dev/null

after=$(free_gb)
log "DONE free=${after}G (freed $((after - before))G)"
exit 0
