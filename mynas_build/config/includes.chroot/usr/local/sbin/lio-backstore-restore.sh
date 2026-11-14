#!/bin/bash
# lio-backstore-restore.sh - runs AFTER rc-local.service (late mounts ready).
#
# Problem: rtslib-fb-targetctl.service restores LIO config before /mnt/backup
# (bcachefs, mounted late by /etc/rc.local -> /app/scripts/auto_start.sh)
# exists. rtslib restore() defaults to abort_on_error=False: a missing backing
# file is logged as "Could not create StorageObject d1581: ... skipped" and the
# process still exits 0, so systemd reports success while StorageObject, LUN
# and MappedLUN are all missing (this is why the target "looks healthy").
#
# This script is an idempotent, zero-side-effect safety net:
#   * no saveconfig.json / no storage_objects  -> exit immediately
#   * all backstores already present           -> exit immediately
#     (deliberately NO `targetctl restore`: it clears existing config and
#      would drop live iSCSI sessions)
#   * otherwise: wait for every backing file to become readable, run
#     `targetctl restore`, then VERIFY the backstores really exist, turning
#     rtslib's silent skip into a visible failed unit.
#
# Independent kernel cmdline switch (does not affect any other boot option):
#   lio-backstore-restore=off      do nothing at all
#   lio-backstore-restore=auto     default: self-check, repair only if needed
#   lio-backstore-restore=force    always wait + restore
#   lio-backstore-restore-timeout=N   seconds to wait for backing files (300)
#
# Never formats, truncates or writes to the backing images. Never calls
# saveconfig, so a half-restored config can never overwrite the good JSON.

set -u

CFG=/etc/rtslib-fb-target/saveconfig.json
CORE=/sys/kernel/config/target/core
TARGETCTL=/usr/bin/targetctl
TAG=lio-backstore-restore

log() {
	echo "[$TAG] $*" >&2
	logger -t "$TAG" -- "$*" 2>/dev/null || true
}

# ---- 1. independent mode / opt-out --------------------------------------
mode=auto
timeout=300
for arg in $(cat /proc/cmdline 2>/dev/null); do
	case "$arg" in
		lio-backstore-restore=*)         mode="${arg#*=}" ;;
		lio-backstore-restore-timeout=*) timeout="${arg#*=}" ;;
	esac
done
case "$mode" in
	off|0|no|false|disabled) log "disabled by kernel cmdline, nothing to do"; exit 0 ;;
	auto|force) ;;
	*) log "unknown mode '$mode', using auto"; mode=auto ;;
esac
case "$timeout" in
	''|*[!0-9]*) timeout=300 ;;
esac

# ---- 2. preconditions: no LIO config => absolutely no side effects ------
if [ ! -r "$CFG" ]; then log "$CFG absent, nothing to do"; exit 0; fi
if [ ! -x "$TARGETCTL" ]; then log "targetctl absent, skip"; exit 0; fi
if [ ! -d "$CORE" ]; then log "configfs target/core absent, skip"; exit 0; fi

# ---- 3. read storage_objects from saveconfig.json -----------------------
# python3 is guaranteed by targetcli-fb / python3-rtslib-fb.
objs=$(python3 - "$CFG" <<'PY'
import json, sys
try:
    cfg = json.load(open(sys.argv[1]))
except Exception as exc:
    print("cannot parse saveconfig.json: %s" % exc, file=sys.stderr)
    sys.exit(1)
for so in cfg.get("storage_objects", []):
    name = so.get("name")
    if name:
        print("%s\t%s" % (name, so.get("dev") or ""))
PY
) || { log "failed to parse $CFG, skip"; exit 0; }

if [ -z "$objs" ]; then
	log "$CFG has no storage_objects, nothing to do"
	exit 0
fi

# ---- 4. self-check: are all backstores already present? ----------------
# Echoes the list of missing names (empty string == all present).
backstores_missing() {
	local name dev found d missing=""
	while IFS=$'\t' read -r name dev; do
		[ -n "$name" ] || continue
		found=0
		for d in "$CORE"/*/"$name"; do
			[ -d "$d" ] && { found=1; break; }
		done
		[ "$found" -eq 1 ] || missing="$missing $name"
	done <<< "$objs"
	printf '%s' "$missing"
}

missing_before=$(backstores_missing)
if [ "$mode" = auto ] && [ -z "$missing_before" ]; then
	log "all backstores already present, no action (no targetctl clear)"
	exit 0
fi
log "backstores needing repair:${missing_before:- (forced by mode=force)}"

# ---- 5. wait for every backing file to become readable ------------------
deadline=$(( $(date +%s) + timeout ))
while :; do
	waiting=""
	while IFS=$'\t' read -r name dev; do
		[ -n "$name" ] || continue
		[ -n "$dev" ] || continue
		[ -r "$dev" ] || waiting="$waiting $dev"
	done <<< "$objs"
	[ -z "$waiting" ] && break
	if [ "$(date +%s)" -ge "$deadline" ]; then
		log "ERROR: timed out after ${timeout}s waiting for:$waiting"
		log "refusing to run targetctl restore (it would clear existing config)"
		exit 1
	fi
	sleep 2
done
log "all backing files readable"

# ---- 6. restore ---------------------------------------------------------
log "running targetctl restore (mode=$mode)"
if out=$("$TARGETCTL" restore 2>&1); then
	[ -n "$out" ] && log "restore output: $out"
else
	log "ERROR: targetctl restore failed: $out"
	exit 1
fi

# ---- 7. verify: rtslib can exit 0 while skipping everything ------------
missing_after=$(backstores_missing)
if [ -n "$missing_after" ]; then
	log "ERROR: backstores still missing after restore:$missing_after"
	log "check journalctl -u rtslib-fb-targetctl.service for 'Could not create StorageObject'"
	exit 1
fi

log "OK: all backstores present"
exit 0
