#!/usr/bin/env bash
# test-rpc.sh — Integration tests for openmediavault-rsnapshot RPC methods.
#
# Usage: sudo ./tests/test-rpc.sh <sharedfolder>
#
# Exercises all RSnapshot RPC methods (getList, get, set, delete, execute):
# job CRUD, input validation, the generated job configs, cron script and cron
# file, and real backups — content, rotation, hard links, excludes, pre/post
# scripts, backup level selection, disabled jobs and failing jobs. Also checks
# that changing a shared folder used by a job marks the module dirty.
#
# Prerequisites:
#   <sharedfolder> — name or UUID of an existing OMV shared folder. It only
#                    selects the filesystem to test on; its content is never
#                    touched.
#   No pending configuration changes in OMV.
#
# Find shared folders with:
#   omv-rpc -u admin ShareMgmt getList \
#     '{"start":0,"limit":25,"sortfield":null,"sortdir":null}'
#
# WARNING: Creates temporary shared folders and rsnapshot jobs (all named
# omvtest_rsnapshot_*) and deploys the configuration several times. All of it
# is deleted again on exit. Existing jobs are never executed or modified.
# Run on a test system or during a maintenance window.

set -uo pipefail

# ---------------------------------------------------------------------------
# Arguments
# ---------------------------------------------------------------------------
if [ $# -lt 1 ]; then
    echo "Usage: $(basename "$0") <sharedfolder>" >&2
    echo "" >&2
    echo "  <sharedfolder>  name or UUID of an OMV shared folder; temporary" >&2
    echo "                  test folders are created on the same filesystem" >&2
    echo "" >&2
    echo "  Find shared folders:" >&2
    echo "    omv-rpc -u admin ShareMgmt getList" \
         "'{\"start\":0,\"limit\":25,\"sortfield\":null,\"sortdir\":null}'" >&2
    exit 1
fi

if [ "$(id -u)" -ne 0 ]; then
    echo "Must be run as root." >&2
    exit 1
fi

SF_ARG="$1"

# ---------------------------------------------------------------------------
# Colours / counters  (display → stderr)
# ---------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'

PASS=0
FAIL=0
SKIP=0
declare -a FAILED_TESTS=()

section() { echo -e "\n${CYAN}${BOLD}=== $* ===${NC}" >&2; }
info()    { echo -e "  ${YELLOW}»${NC} $*" >&2; }
abort()   { echo -e "\n${RED}$* — aborting.${NC}" >&2; exit 1; }

_pass() { echo -e "  ${GREEN}PASS${NC}  $1" >&2; ((PASS++)) || true; }
_fail() {
    echo -e "  ${RED}FAIL${NC}  $1" >&2
    [ -n "${2:-}" ] && echo -e "         ${RED}→${NC} $2" >&2
    ((FAIL++)) || true
    FAILED_TESTS+=("$1")
}
_skip() { echo -e "  ${YELLOW}SKIP${NC}  $1${2:+  ($2)}" >&2; ((SKIP++)) || true; }

# ---------------------------------------------------------------------------
# RPC helpers
# ---------------------------------------------------------------------------

# Output of the last assert_rpc / background job. Never call the assert_*
# functions inside $(), that would lose the PASS/FAIL counter updates.
RPC_OUT=""
BG_OUT=""
BG_ERR=""

rpc() {
    local svc=$1 method=$2 params=${3:-'{}'}
    omv-rpc -u admin "$svc" "$method" "$params"
}

# Assert RPC succeeds. The result is available in $RPC_OUT.
assert_rpc() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'} out
    RPC_OUT=""
    if ! out=$(rpc "$svc" "$method" "$params" 2>&1); then
        _fail "$desc" "${out:0:300}"
        return 1
    fi
    RPC_OUT="$out"
    _pass "$desc"
}

# Assert RPC fails.
assert_rpc_fails() {
    local desc=$1 svc=$2 method=$3 params=${4:-'{}'} out
    if out=$(rpc "$svc" "$method" "$params" 2>&1); then
        _fail "$desc" "Expected failure but RPC succeeded: ${out:0:200}"
        return 1
    fi
    _pass "$desc"
}

# Start a background RPC and wait for it. Sets BG_OUT to its output and
# BG_ERR to the error, if any. Returns non-zero if it failed or timed out.
run_bg() {
    local svc=$1 method=$2 params=$3 timeout=${4:-300}
    local out filename start=$SECONDS
    BG_OUT=""
    BG_ERR=""
    if ! out=$(rpc "$svc" "$method" "$params" 2>&1); then
        BG_ERR="${out:0:300}"
        return 1
    fi
    if ! filename=$(jq -er 'strings' <<<"$out" 2>/dev/null); then
        BG_ERR="not a background job: ${out:0:200}"
        return 1
    fi
    # Poll with getOutput, not isRunning: the latter removes the status file
    # on completion.
    while :; do
        if ! out=$(rpc "Exec" "getOutput" \
                "$(jq -n --arg f "$filename" '{filename:$f,pos:0}')" 2>&1); then
            BG_ERR=$(jq -r '.error.message // empty' <<<"$out" 2>/dev/null)
            BG_ERR=${BG_ERR:-${out:0:300}}
            return 1
        fi
        BG_OUT=$(jq -r '.output // ""' <<<"$out" 2>/dev/null)
        [ "$(jq -r '.running' <<<"$out" 2>/dev/null)" = "true" ] || return 0
        if (( SECONDS - start > timeout )); then
            BG_ERR="timed out after ${timeout}s"
            return 1
        fi
        sleep 1
    done
}

# Execute a job and assert that the RPC reports success.
assert_execute() {
    if run_bg "RSnapshot" "execute" "{\"uuid\":\"$2\"}"; then
        _pass "$1"
    else
        _fail "$1" "$BG_ERR"
        return 1
    fi
}

assert_eq() {
    if [ "$2" = "$3" ]; then
        _pass "$1"
    else
        _fail "$1" "got '$2', expected '$3'"
    fi
}

assert_contains() {
    if grep -qF -- "$3" <<<"$2"; then
        _pass "$1"
    else
        _fail "$1" "'$3' not found in: ${2:0:300}"
    fi
}

# Assert that a file contains exactly the given line.
assert_line() {
    if grep -qxF -- "$3" "$2" 2>/dev/null; then
        _pass "$1"
    else
        _fail "$1" "line '$3' not found in $2"
    fi
}

assert_exists() {
    if [ -e "$2" ]; then _pass "$1"; else _fail "$1" "missing: $2"; fi
}

assert_absent() {
    if [ -e "$2" ]; then _fail "$1" "exists: $2"; else _pass "$1"; fi
}

# Is the rsnapshot module marked dirty?
is_dirty() {
    [ "$(rpc "Config" "isDirty" '{"modules":["rsnapshot"]}' 2>/dev/null)" = "true" ]
}

# Apply pending changes the way the web UI does, for the rsnapshot module only.
apply_rsnapshot() {
    if run_bg "Config" "applyChangesBg" \
            "{\"modules\":[\"rsnapshot\"],\"force\":${2:-false}}" 600; then
        _pass "$1"
    else
        _fail "$1" "$BG_ERR"
        return 1
    fi
}

# Print rpc.rsnapshot.set parameters for a new job, modified by a jq filter,
# e.g. job_params '.daily = 1'.
job_params() {
    jq -n --arg uuid "$OMV_NEW_UUID" --arg src "$SRC_UUID" \
        --arg dest "$DEST_UUID" --arg comment "$TAG" --arg gid "$TEST_GROUP" '
        {uuid:$uuid, enable:true, comment:$comment,
         srcsharedfolderref:$src, destsharedfolderref:$dest,
         onefs:false, hourly:0, daily:0, weekly:0, monthly:0, yearly:0,
         numtries:1, gid:$gid, erroroutputonly:true,
         rsyncargs:"", cmd_preexec:"", cmd_postexec:""} | '"${1:-.}"
}

# Create a job. Sets JOB_UUID, empty on failure.
create_job() {
    JOB_UUID=""
    assert_rpc "$1" "RSnapshot" "set" "$(job_params "$2")" || return 1
    JOB_UUID=$(jq -r '.uuid // ""' <<<"$RPC_OUT")
    if [ -z "$JOB_UUID" ] || [ "$JOB_UUID" = "$OMV_NEW_UUID" ]; then
        _fail "$1 — new UUID assigned" "got '$JOB_UUID'"
        JOB_UUID=""
        return 1
    fi
}

# Print one job as returned by getList.
list_row() {
    rpc "RSnapshot" "getList" "$LIST_PARAMS" 2>/dev/null \
        | jq -c --arg u "$1" '.data[] | select(.uuid == $u)' 2>/dev/null
}

# UUIDs of all jobs that belong to this test run.
test_jobs() {
    rpc "RSnapshot" "getList" "$LIST_PARAMS" 2>/dev/null \
        | jq -r --arg t "$TAG" --arg s "$SRC_UUID" --arg d "$DEST_UUID" \
            '.data[] | select((.comment | startswith($t))
                or ($s != "" and .src.sharedfolderref == $s)
                or ($d != "" and .dest.sharedfolderref == $d)) | .uuid' 2>/dev/null
}

# Jobs that existed before the test run, in a comparable form.
other_jobs() {
    rpc "RSnapshot" "getList" "$LIST_PARAMS" 2>/dev/null \
        | jq -Sc --arg t "$TAG" '[.data[]
            | select(.comment | startswith($t) | not) | del(.running)]
            | sort_by(.uuid)' 2>/dev/null
}

# Create a shared folder below $TAG on the test filesystem. Prints its UUID.
create_folder() {
    rpc "ShareMgmt" "set" "$(jq -n --arg uuid "$OMV_NEW_UUID" \
        --arg name "${TAG}_$1" --arg dir "$TAG/$1" --arg mnt "$MNTENTREF" \
        '{uuid:$uuid,name:$name,reldirpath:$dir,comment:"",
          mntentref:$mnt,mode:"775"}')" | jq -r '.uuid // ""'
}

conf_file() { echo "$CONFS_DIR/rsnapshot-$1.conf"; }

# ---------------------------------------------------------------------------
# State
# ---------------------------------------------------------------------------
TAG="omvtest_rsnapshot_$$"
STARTED=false
SRC_UUID=""
DEST_UUID=""
MNTENTREF=""
BASE_DIR=""
WORK_DIR=""
PID_FILE=""
JOB_UUID=""

LIST_PARAMS='{"start":0,"limit":null,"sortfield":null,"sortdir":null}'
BAD_UUID="00000000-0000-4000-8000-000000000000"

env_default() {
    ( . /etc/default/openmediavault 2>/dev/null; echo "${!1:-$2}" )
}
OMV_NEW_UUID=$(env_default OMV_CONFIGOBJECT_NEW_UUID "fa4b1c66-ef79-11e5-87a0-0002b3a176b4")
TEST_GROUP=$(env_default OMV_USERMGMT_DEFAULT_GROUP "users")
CONFS_DIR=$(env_default OMV_RSNAPSHOT_CONFS_DIR "/var/lib/openmediavault/rsnapshot.d")
CRONSCRIPT=$(env_default OMV_RSNAPSHOT_CRONSCRIPT "/var/lib/openmediavault/cron.d/rsnapshot")
DIRS_MASK=$(env_default OMV_RSNAPSHOT_DIRS_MASK "2775")
CRON_FILE="/etc/cron.d/openmediavault-rsnapshot"

# ---------------------------------------------------------------------------
# Cleanup — always runs on exit
# ---------------------------------------------------------------------------
cleanup() {
    $STARTED || return 0
    section "Cleanup"

    local uuid
    [ -n "$PID_FILE" ] && rm -f "$PID_FILE"
    for uuid in $(test_jobs); do
        info "Deleting test job $uuid"
        rpc "RSnapshot" "delete" "{\"uuid\":\"$uuid\"}" &>/dev/null \
            || info "Could not delete job $uuid — remove it manually"
    done
    for uuid in "$SRC_UUID" "$DEST_UUID"; do
        [ -n "$uuid" ] || continue
        info "Deleting test shared folder $uuid"
        rpc "ShareMgmt" "delete" "{\"uuid\":\"$uuid\",\"recursive\":false}" \
            &>/dev/null \
            || info "Could not delete shared folder $uuid — remove it manually"
    done
    if [ -n "$BASE_DIR" ] && [ -d "$BASE_DIR" ]; then
        info "Removing $BASE_DIR"
        rm -rf "$BASE_DIR"
    fi
    [ -n "$WORK_DIR" ] && rm -rf "$WORK_DIR"

    # Nothing was pending when the tests started, so everything that is dirty
    # now was caused by them.
    info "Applying pending configuration changes"
    run_bg "Config" "applyChangesBg" '{"modules":[],"force":false}' 600 \
        || info "Applying the changes failed: $BG_ERR"
    info "Done."
}
trap cleanup EXIT
trap 'exit 130' INT TERM

# ===========================================================================
section "Pre-flight"
# ===========================================================================

for cmd in omv-rpc omv-salt jq rsnapshot rsync; do
    command -v "$cmd" &>/dev/null || abort "Required command '$cmd' not found"
    _pass "command available: $cmd"
done

DIRTY=$(rpc "Config" "isDirty" '{}' 2>/dev/null) || abort "omv-rpc not functional"
_pass "omv-rpc functional"
[ "$DIRTY" = "false" ] \
    || abort "There are pending configuration changes, apply or revert them first"
_pass "no pending configuration changes"

SF_JSON=$(rpc "ShareMgmt" "getList" "$LIST_PARAMS" 2>/dev/null \
    | jq -c --arg n "$SF_ARG" \
        'first(.data[] | select(.uuid == $n or .name == $n))' 2>/dev/null)
[ -n "$SF_JSON" ] || abort "Shared folder '$SF_ARG' not found"
MNTENTREF=$(jq -r '.mntentref // ""' <<<"$SF_JSON")
MNT_DIR=$(jq -r '.mntent.dir // ""' <<<"$SF_JSON")
if [ -z "$MNTENTREF" ] || [ ! -d "$MNT_DIR" ]; then
    abort "Filesystem of shared folder '$SF_ARG' is not available"
fi
BASE_DIR="${MNT_DIR%/}/$TAG"
[ -e "$BASE_DIR" ] && { BASE_DIR=""; abort "$MNT_DIR/$TAG already exists"; }
_pass "shared folder found: $SF_ARG"
info "Test filesystem: $MNT_DIR"

OTHER_JOBS=$(other_jobs)
[ -n "$OTHER_JOBS" ] || abort "RSnapshot.getList failed"
info "Existing jobs: $(jq length <<<"$OTHER_JOBS")"

# ===========================================================================
section "Setup"
# ===========================================================================

STARTED=true
WORK_DIR=$(mktemp -d /tmp/omvtest_rsnapshot.XXXXXX)
SRC_UUID=$(create_folder "source")
DEST_UUID=$(create_folder "dest")
if [ -z "$SRC_UUID" ] || [ -z "$DEST_UUID" ]; then
    abort "Could not create the temporary shared folders"
fi
SRC_DIR="$BASE_DIR/source"
DEST_DIR="$BASE_DIR/dest"
if [ ! -d "$SRC_DIR" ] || [ ! -d "$DEST_DIR" ]; then
    abort "Shared folder directories were not created"
fi
_pass "temporary shared folders created"

mkdir "$SRC_DIR/sub dir"
echo "one"  >"$SRC_DIR/unchanged.txt"
echo "one"  >"$SRC_DIR/changed.txt"
echo "one"  >"$SRC_DIR/deleted.txt"
echo "deep" >"$SRC_DIR/sub dir/nested.txt"
echo "skip" >"$SRC_DIR/excluded.skip"

# Pre/post script: logs its argument, or fails if that is 'fail'.
HOOK="$WORK_DIR/hook.sh"
HOOK_LOG="$WORK_DIR/hook.log"
cat >"$HOOK" <<HOOKEOF
#!/bin/sh
echo "\$1" >>"$HOOK_LOG"
[ "\$1" != "fail" ]
HOOKEOF
chmod 755 "$HOOK"

# ===========================================================================
section "Job — CRUD"
# ===========================================================================

assert_rpc "getList" "RSnapshot" "getList" "$LIST_PARAMS"

create_job "set (create)" ".daily = 7 | .weekly = 4" \
    || abort "Cannot continue without a test job"
MAIN="$JOB_UUID"
if is_dirty; then
    _pass "set — module marked dirty"
else
    _fail "set — module marked dirty"
fi

assert_rpc_fails "execute rejected while changes are pending" \
    "RSnapshot" "execute" "{\"uuid\":\"$MAIN\"}"

if assert_rpc "get" "RSnapshot" "get" "{\"uuid\":\"$MAIN\"}"; then
    assert_eq "get — srcsharedfolderref" \
        "$(jq -r '.srcsharedfolderref' <<<"$RPC_OUT")" "$SRC_UUID"
    assert_eq "get — destsharedfolderref" \
        "$(jq -r '.destsharedfolderref' <<<"$RPC_OUT")" "$DEST_UUID"
    assert_eq "get — retention" \
        "$(jq -c '[.hourly,.daily,.weekly,.monthly,.yearly]' <<<"$RPC_OUT")" \
        "[0,7,4,0,0]"
fi

# Change every remaining field and read it back.
EDIT=$(job_params "
    .uuid = \"$MAIN\" | .comment += \" & <edited>\" | .onefs = true
    | .daily = 2 | .weekly = 1 | .numtries = 3 | .erroroutputonly = false
    | .rsyncargs = \"--delete --numeric-ids --delete-excluded --exclude=*.skip\"
    | .cmd_preexec = \"$HOOK pre\" | .cmd_postexec = \"$HOOK post\"")
if assert_rpc "set (edit)" "RSnapshot" "set" "$EDIT"; then
    assert_eq "set (edit) — UUID kept" "$(jq -r '.uuid' <<<"$RPC_OUT")" "$MAIN"
    assert_rpc "get (after edit)" "RSnapshot" "get" "{\"uuid\":\"$MAIN\"}"
    assert_eq "get — all fields stored" \
        "$(jq -Sc 'del(.src, .dest)' <<<"$RPC_OUT")" "$(jq -Sc . <<<"$EDIT")"
fi

ROW=$(list_row "$MAIN")
assert_eq "getList — sourcefoldername" \
    "$(jq -r '.sourcefoldername' <<<"$ROW")" "${TAG}_source"
assert_eq "getList — targetfoldername" \
    "$(jq -r '.targetfoldername' <<<"$ROW")" "${TAG}_dest"

# 'running' reflects the lock file that rsnapshot holds during a backup.
PID_FILE="/var/run/rsnapshot-$MAIN.pid"
assert_eq "getList — running is false for an idle job" \
    "$(jq -r '.running' <<<"$ROW")" "false"
echo $$ >"$PID_FILE"
assert_eq "getList — running is true while the lock file exists" \
    "$(list_row "$MAIN" | jq -r '.running')" "true"
rm -f "$PID_FILE"
PID_FILE=""

# Optional fields may be omitted.
if create_job "set (create, required fields only)" \
        "del(.erroroutputonly, .rsyncargs, .cmd_preexec, .cmd_postexec) | .daily = 1"; then
    assert_eq "set — defaults of omitted fields" \
        "$(jq -c '[.erroroutputonly,.rsyncargs,.cmd_preexec,.cmd_postexec]' <<<"$RPC_OUT")" \
        '[true,"","",""]'

    if assert_rpc "getList (limit 1)" "RSnapshot" "getList" \
            '{"start":0,"limit":1,"sortfield":"comment","sortdir":"ASC"}'; then
        assert_eq "getList — limit honoured" "$(jq '.data | length' <<<"$RPC_OUT")" "1"
        assert_eq "getList — total counts all jobs" "$(jq '.total' <<<"$RPC_OUT")" \
            "$(( $(jq length <<<"$OTHER_JOBS") + 2 ))"
    fi

    assert_rpc "delete" "RSnapshot" "delete" "{\"uuid\":\"$JOB_UUID\"}"
    assert_rpc_fails "get after delete" "RSnapshot" "get" "{\"uuid\":\"$JOB_UUID\"}"
    assert_eq "getList — deleted job gone" "$(list_row "$JOB_UUID")" ""
fi

# ===========================================================================
section "Job — negative tests"
# ===========================================================================
# Jobs created by an unexpected success are removed by the cleanup.

for level in hourly daily weekly monthly yearly; do
    assert_rpc_fails "set — $level 51 rejected" "RSnapshot" "set" \
        "$(job_params ".$level = 51")"
    assert_rpc_fails "set — $level -1 rejected" "RSnapshot" "set" \
        "$(job_params ".$level = -1")"
done
assert_rpc_fails "set — numtries 0 rejected" "RSnapshot" "set" \
    "$(job_params '.numtries = 0')"
assert_rpc_fails "set — numtries 65536 rejected" "RSnapshot" "set" \
    "$(job_params '.numtries = 65536')"
assert_rpc_fails "set — non-numeric retention rejected" "RSnapshot" "set" \
    "$(job_params '.daily = "abc"')"
assert_rpc_fails "set — invalid source reference rejected" "RSnapshot" "set" \
    "$(job_params '.srcsharedfolderref = "not-a-uuid"')"
assert_rpc_fails "set — invalid destination reference rejected" "RSnapshot" "set" \
    "$(job_params '.destsharedfolderref = "not-a-uuid"')"
for field in uuid enable comment srcsharedfolderref destsharedfolderref onefs \
        hourly daily weekly monthly yearly numtries gid; do
    assert_rpc_fails "set — missing $field rejected" "RSnapshot" "set" \
        "$(job_params "del(.$field)")"
done

for method in get delete; do
    assert_rpc_fails "$method — unknown UUID rejected" \
        "RSnapshot" "$method" "{\"uuid\":\"$BAD_UUID\"}"
    assert_rpc_fails "$method — malformed UUID rejected" \
        "RSnapshot" "$method" '{"uuid":"not-a-uuid"}'
    assert_rpc_fails "$method — missing UUID rejected" "RSnapshot" "$method" '{}'
done
assert_rpc_fails "getList — missing parameters rejected" "RSnapshot" "getList" '{}'

assert_rpc_fails "shared folder used by a job cannot be deleted" \
    "ShareMgmt" "delete" "{\"uuid\":\"$SRC_UUID\",\"recursive\":false}"

# ===========================================================================
section "Deploy"
# ===========================================================================

declare -A LEVEL_JOBS=()
for level in hourly weekly monthly yearly; do
    create_job "set (create $level job)" ".comment += \" $level\" | .$level = 1" \
        && LEVEL_JOBS[$level]="$JOB_UUID"
done
create_job "set (create disabled job)" \
    '.comment += " disabled" | .enable = false | .daily = 1'
DISABLED="$JOB_UUID"
create_job "set (create failing job)" \
    ".comment += \" failing\" | .daily = 1 | .cmd_preexec = \"$HOOK fail\""
FAILING="$JOB_UUID"

apply_rsnapshot "apply changes" || abort "Cannot continue without a deployed config"
if is_dirty; then
    _fail "module clean after applying changes"
else
    _pass "module clean after applying changes"
fi

CONF=$(conf_file "$MAIN")
assert_exists "job config created" "$CONF"
assert_line "config — backup source"      "$CONF" $'backup\t'"$SRC_DIR/"$'\t./'
assert_line "config — retain daily"       "$CONF" $'retain\tdaily\t2'
assert_line "config — retain weekly"      "$CONF" $'retain\tweekly\t1'
assert_line "config — one_fs"             "$CONF" $'one_fs\t1'
assert_line "config — rsync_numtries"     "$CONF" $'rsync_numtries\t3'
assert_line "config — rsync arguments"    "$CONF" \
    $'rsync_long_args\t--delete --numeric-ids --delete-excluded --exclude=*.skip'
assert_line "config — cmd_preexec"        "$CONF" $'cmd_preexec\t\t'"$HOOK pre"
assert_line "config — cmd_postexec"       "$CONF" $'cmd_postexec\t\t'"$HOOK post"
assert_line "config — lockfile"           "$CONF" \
    $'lockfile\t/var/run/rsnapshot-'"$MAIN.pid"
if grep -qP '^retain\t(hourly|monthly|yearly)\t' "$CONF"; then
    _fail "config — levels set to 0 are omitted"
else
    _pass "config — levels set to 0 are omitted"
fi
if [ -n "${LEVEL_JOBS[hourly]:-}" ]; then
    assert_line "config — default rsync arguments" \
        "$(conf_file "${LEVEL_JOBS[hourly]}")" \
        $'rsync_long_args\t--delete --numeric-ids --delete-excluded'
fi

SNAP_ROOT=$(sed -n 's/^snapshot_root\t//p' "$CONF")
SNAP_ROOT="${SNAP_ROOT%/}"
case "$SNAP_ROOT" in
    "$DEST_DIR"/*"$TAG/source") _pass "config — snapshot_root below the destination" ;;
    *) _fail "config — snapshot_root below the destination" "$SNAP_ROOT"
       abort "Refusing to run backups to an unexpected destination" ;;
esac

if OUT=$(bash -n "$CRONSCRIPT" 2>&1); then
    _pass "cron script — valid syntax"
else
    _fail "cron script — valid syntax" "$OUT"
fi
if OUT=$("$CRONSCRIPT" 2>&1); then
    _fail "cron script — fails without arguments"
else
    _pass "cron script — fails without arguments"
fi
assert_contains "cron script — enabled job present" \
    "$(cat "$CRONSCRIPT")" "rsnapshot-$MAIN.conf"
if [ -n "$DISABLED" ]; then
    if grep -qF "$DISABLED" "$CRONSCRIPT"; then
        _fail "cron script — disabled job omitted"
    else
        _pass "cron script — disabled job omitted"
    fi
fi

if [ -e "$CRON_FILE" ]; then
    for level in hourly daily weekly monthly yearly; do
        if grep -qE "^[0-9*]+( +[0-9*]+){4} +root +$CRONSCRIPT $level\$" "$CRON_FILE"; then
            _pass "cron file — $level entry"
        else
            _fail "cron file — $level entry"
        fi
    done
else
    _skip "cron file entries" "$CRON_FILE missing, OMV_RSNAPSHOT_DISABLE_CRON set?"
fi

# ===========================================================================
section "Execute — backups"
# ===========================================================================

assert_rpc_fails "execute — malformed UUID rejected" \
    "RSnapshot" "execute" '{"uuid":"not-a-uuid"}'
assert_rpc_fails "execute — unknown UUID rejected" \
    "RSnapshot" "execute" "{\"uuid\":\"$BAD_UUID\"}"

if assert_execute "execute (first run)" "$MAIN"; then
    # The smallest configured level is used, here daily.
    assert_contains "execute — smallest level selected" "$BG_OUT" "starting daily backup for $MAIN"
    assert_contains "execute — completion reported" "$BG_OUT" "Backups finished."
    if diff -r --exclude='*.skip' "$SRC_DIR" "$SNAP_ROOT/daily.0" &>/dev/null; then
        _pass "daily.0 matches the source"
    else
        _fail "daily.0 matches the source" \
            "$(diff -r --exclude='*.skip' "$SRC_DIR" "$SNAP_ROOT/daily.0" 2>&1 | head -3)"
    fi
    assert_absent "excluded file not backed up" "$SNAP_ROOT/daily.0/excluded.skip"
    assert_eq "pre and post scripts executed in order" \
        "$(paste -sd, "$HOOK_LOG" 2>/dev/null)" "pre,post"
    assert_eq "target directory group" "$(stat -c %G "$SNAP_ROOT")" "$TEST_GROUP"
    assert_eq "target directory mode" "$(stat -c %a "$SNAP_ROOT")" "$DIRS_MASK"
    assert_absent "lock file removed" "/var/run/rsnapshot-$MAIN.pid"
    if OUT=$(rsnapshot -c "$CONF" configtest 2>&1); then
        _pass "rsnapshot configtest"
    else
        _fail "rsnapshot configtest" "$OUT"
    fi
fi

echo "two, changed" >"$SRC_DIR/changed.txt"
rm "$SRC_DIR/deleted.txt"
echo "new" >"$SRC_DIR/added.txt"
if assert_execute "execute (second run)" "$MAIN"; then
    assert_eq "daily.0 has the new content" \
        "$(cat "$SNAP_ROOT/daily.0/changed.txt" 2>/dev/null)" "two, changed"
    assert_eq "daily.1 keeps the old content" \
        "$(cat "$SNAP_ROOT/daily.1/changed.txt" 2>/dev/null)" "one"
    assert_exists "daily.0 has the added file" "$SNAP_ROOT/daily.0/added.txt"
    assert_absent "daily.0 lacks the deleted file" "$SNAP_ROOT/daily.0/deleted.txt"
    assert_exists "daily.1 keeps the deleted file" "$SNAP_ROOT/daily.1/deleted.txt"
    if [ "$SNAP_ROOT/daily.0/unchanged.txt" -ef "$SNAP_ROOT/daily.1/unchanged.txt" ]; then
        _pass "unchanged file is hard linked between snapshots"
    else
        _fail "unchanged file is hard linked between snapshots"
    fi
fi

if assert_execute "execute (third run)" "$MAIN"; then
    assert_exists "daily.1 present after rotation" "$SNAP_ROOT/daily.1"
    assert_absent "retention of 2 honoured" "$SNAP_ROOT/daily.2"
fi

# ===========================================================================
section "Execute — levels, disabled and failing jobs"
# ===========================================================================

for level in hourly weekly monthly yearly; do
    uuid="${LEVEL_JOBS[$level]:-}"
    [ -n "$uuid" ] || continue
    if assert_execute "execute ($level job)" "$uuid"; then
        assert_exists "$level.0 created" "$SNAP_ROOT/$level.0/unchanged.txt"
        assert_eq "$level job — no output with 'only errors' enabled" "$BG_OUT" ""
    fi
done

if [ -n "$DISABLED" ]; then
    BEFORE=$(stat -c %i "$SNAP_ROOT/daily.0" 2>/dev/null)
    if assert_execute "execute (disabled job)" "$DISABLED"; then
        assert_eq "disabled job — no backup created" \
            "$(stat -c %i "$SNAP_ROOT/daily.0" 2>/dev/null)" "$BEFORE"
    fi
fi

if [ -n "$FAILING" ]; then
    # The pre script fails, so rsnapshot exits with an error.
    if run_bg "RSnapshot" "execute" "{\"uuid\":\"$FAILING\"}"; then
        _fail "execute — failed backup reported as error" \
            "RPC succeeded, output: ${BG_OUT:0:300}"
    elif grep -q "timed out" <<<"$BG_ERR"; then
        _fail "execute — failed backup reported as error" "$BG_ERR"
    else
        _pass "execute — failed backup reported as error"
    fi
    assert_contains "execute — rsnapshot error message shown" \
        "$BG_OUT$BG_ERR" "cmd_preexec"
fi

# ===========================================================================
section "Shared folder change"
# ===========================================================================
# The job configs contain the shared folder paths, so they must be deployed
# again if a shared folder is modified.

if is_dirty; then
    _fail "module clean before the shared folder change"
elif assert_rpc "change path of the source shared folder" "ShareMgmt" "set" \
        "$(jq -n --arg uuid "$SRC_UUID" --arg name "${TAG}_source" \
            --arg dir "$TAG/moved" --arg mnt "$MNTENTREF" \
            '{uuid:$uuid,name:$name,reldirpath:$dir,comment:"",
              mntentref:$mnt,mode:"775"}')"; then
    if is_dirty; then
        _pass "shared folder change marks the module dirty"
    else
        _fail "shared folder change marks the module dirty" \
            "job configs keep using the old path"
    fi
    # Forced, so the new path is tested even if the module is not dirty.
    if apply_rsnapshot "apply changes (new source path)" true; then
        assert_line "config — backup source updated" "$CONF" \
            $'backup\t'"$BASE_DIR/moved/"$'\t./'
    fi
fi

# ===========================================================================
section "Delete"
# ===========================================================================

declare -a DELETED=()
for uuid in "$MAIN" "${LEVEL_JOBS[@]}" "$DISABLED" "$FAILING"; do
    [ -n "$uuid" ] || continue
    assert_rpc "delete $uuid" "RSnapshot" "delete" "{\"uuid\":\"$uuid\"}" \
        && DELETED+=("$uuid")
done
if is_dirty; then
    _pass "delete — module marked dirty"
else
    _fail "delete — module marked dirty"
fi

if apply_rsnapshot "apply changes (after delete)"; then
    LEFT=""
    for uuid in "${DELETED[@]}"; do
        [ -e "$(conf_file "$uuid")" ] && LEFT+=" $(conf_file "$uuid")"
        grep -qF "$uuid" "$CRONSCRIPT" && LEFT+=" $CRONSCRIPT:$uuid"
    done
    assert_eq "configs and cron script entries of deleted jobs removed" "$LEFT" ""
    assert_exists "existing backups kept after deleting the job" \
        "$SNAP_ROOT/daily.0"
fi

assert_eq "pre-existing jobs unchanged" "$(other_jobs)" "$OTHER_JOBS"
MISSING=""
for uuid in $(jq -r '.[].uuid' <<<"$OTHER_JOBS"); do
    [ -e "$(conf_file "$uuid")" ] || MISSING+=" $uuid"
done
assert_eq "configs of pre-existing jobs present" "$MISSING" ""

# ===========================================================================
# Summary
# ===========================================================================
section "Summary"
TOTAL=$((PASS + FAIL + SKIP))
echo -e "  ${GREEN}PASS${NC}: $PASS   ${RED}FAIL${NC}: $FAIL   ${YELLOW}SKIP${NC}: $SKIP   (of $TOTAL)" >&2
if [ "$FAIL" -gt 0 ]; then
    echo -e "\n${RED}${BOLD}Failed tests:${NC}" >&2
    for t in "${FAILED_TESTS[@]}"; do
        echo -e "  ${RED}✗${NC} $t" >&2
    done
    exit 1
fi
exit 0
