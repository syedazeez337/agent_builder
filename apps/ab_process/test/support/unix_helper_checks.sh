#!/usr/bin/env bash
set -o pipefail

helper=$1
tmp=$2

fail() {
    printf 'FAIL: %s\n' "$1" >&2
    exit 1
}

[[ -f $helper && -d $tmp ]] || fail "usage: unix_helper_checks.sh <process.sh> <tmp_dir>"

# shellcheck source=/dev/null
source "$helper"

# 1. Should-fix 3: env overrides (including readonly UID and PERL5OPT) work for
#    an executable path containing '=' without Perl or Python.
eq_script="$tmp/eq=target.sh"
cat > "$eq_script" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$PERL5OPT"
printenv UID
EOF
/bin/chmod 700 "$eq_script"

check_plain_env=$(find_tool env /usr/bin/env /bin/env || :)
check_env=
if [[ -n $check_plain_env ]] && "$check_plain_env" --default-signal=PIPE true 2>/dev/null; then
    check_env=$check_plain_env
fi
check_nice=$(find_tool nice /usr/bin/nice /bin/nice || :)
[[ -n $check_plain_env && -n $check_nice ]] || fail "expected env and nice on Unix host"

out=$(
    env_bin=$check_env
    plain_env_bin=$check_plain_env
    nice_bin=$check_nice
    perl_bin=
    python_bin=
    overrides=("PERL5OPT=-MNoSuchModule" "UID=fixture")
    command=("$eq_script")
    exec_target
) || fail "exec_target failed without perl/python"
expected=$'-MNoSuchModule\nfixture'
[[ $out == "$expected" ]] || fail "unexpected exec_target output: $out"

if [[ -n $check_env ]]; then
    sig_script="$tmp/sig=pipe.sh"
    cat > "$sig_script" <<'EOF'
#!/usr/bin/env bash
trap -p PIPE
printf 'ok\n'
EOF
    /bin/chmod 700 "$sig_script"
    sig_out=$(
        trap '' PIPE
        env_bin=$check_env
        plain_env_bin=$check_env
        nice_bin=$check_nice
        perl_bin=
        python_bin=
        overrides=("UID=fixture")
        command=("$sig_script")
        exec_target
    ) || fail "exec_target failed to restore SIGPIPE with env+nice"
    [[ $sig_out == "ok" ]] || fail "unexpected SIGPIPE probe output: $sig_out"
fi

# 2. Blocker 1: concurrent reapers on the same lease are serialized in both
#    flock mode (when available) and link-lock mode, and stale locks recover.
test_reap_lock_mode() {
    local force_no_flock=$1
    local dir="$tmp/lock-$force_no_flock"
    local id="0123456789abcdef0123456789abcdef"
    local lease="$dir/r-$id"
    local marker="$dir/second-entered"
    /bin/mkdir -p "$dir"
    printf '9999999\nwrong:1\n/process.sh group %s\n' "$id" > "$lease"

    if (( force_no_flock )); then
        reap_flock_init=1
        reap_flock_bin=
    else
        reap_flock_init=0
        reap_flock_bin=
    fi

    acquire_reap_lock "$lease" 3 || fail "first lock acquire failed (mode=$force_no_flock)"

    # Run the second reaper as a separate bash process so it has its own PID
    # on both Linux and macOS Bash 3.2.
    "$BASH" --noprofile --norc -c '
        helper=$1 lease=$2 marker=$3 force_no_flock=$4
        source "$helper"
        if (( force_no_flock )); then
            reap_flock_init=1
            reap_flock_bin=
        else
            reap_flock_init=0
            reap_flock_bin=
        fi
        acquire_reap_lock "$lease" 5 || exit 2
        if [[ -f $lease ]]; then
            printf "STILL_EXISTS\n" > "$marker"
        else
            printf "ALREADY_REAPED\n" > "$marker"
        fi
        release_reap_lock
    ' _ "$helper" "$lease" "$marker" "$force_no_flock" 6>&- &
    local second_pid=$!

    /bin/sleep 0.25
    [[ ! -e $marker ]] || fail "second reaper entered while first held lock (mode=$force_no_flock)"
    /bin/rm -f -- "$lease"
    release_reap_lock

    wait "$second_pid" || fail "second reaper failed (mode=$force_no_flock)"
    [[ -f $marker && $(/bin/cat -- "$marker") == "ALREADY_REAPED" ]] ||
        fail "second reaper did not observe completed reap (mode=$force_no_flock)"
    if (( force_no_flock )); then
        for leftover in "$dir"/.ab-lock-*; do
            [[ ! -e $leftover ]] || fail "bakery lock file leaked: $leftover"
        done
    else
        [[ ! -e "$lease.lock" ]] || fail "lock file leaked (mode=$force_no_flock)"
    fi
}

test_reap_lock_mode 0
stderr_probe=$(
    {
        test_stderr_dir="$tmp/stderr-probe"
        /bin/mkdir -p "$test_stderr_dir"
        acquire_reap_lock "$test_stderr_dir/r-0123456789abcdef0123456789abcdef" 2 || exit 1
        release_reap_lock
        printf 'STDERR_INTACT\n' >&2
    } 2>&1
)
[[ $stderr_probe == "STDERR_INTACT" ]] || fail "acquire_reap_lock redirected caller stderr"
test_reap_lock_mode 1

stale_dir="$tmp/lock-stale"
stale_id="abcdef0123456789abcdef0123456789"
stale_lease="$stale_dir/r-$stale_id"
/bin/mkdir -p "$stale_dir"
printf '9999999\nwrong:1\n/bin/bash /process.sh guardian\n' > "$stale_dir/.ab-lock-r-${stale_id}.t.0000000001.9999999-1-1-1"
printf '9999999\nwrong:1\n/bin/bash /process.sh guardian\n' > "$stale_dir/.ab-lock-r-${stale_id}.c.9999999-1-1-1"
reap_flock_init=1
reap_flock_bin=
acquire_reap_lock "$stale_lease" 3 || fail "failed to recover stale bakery lock"
release_reap_lock
for leftover in "$stale_dir"/.ab-lock-*; do
    [[ ! -e $leftover ]] || fail "stale bakery lock not cleaned: $leftover"
done
reap_flock_init=0
reap_flock_bin=

# Blocker 2: a paused stale-lock breaker in no-flock mode cannot unlink a live
# reaper's lock or admit two reapers simultaneously.
race_dir="$tmp/lock-race"
race_id="fedcba9876543210fedcba9876543210"
race_lease="$race_dir/r-$race_id"
/bin/mkdir -p "$race_dir"
printf '9999999\nwrong:1\n/process.sh group %s\n' "$race_id" > "$race_lease"
stale_ticket="$race_dir/.ab-lock-r-${race_id}.t.0000000001.9999999-1-1-1"
printf '9999999\nwrong:1\n/bin/bash /process.sh guardian\n' > "$stale_ticket"

"$BASH" --noprofile --norc -c '
    helper=$1 lease=$2 race_dir=$3
    source "$helper"
    reap_flock_init=1
    reap_flock_bin=
    acquire_reap_lock "$lease" 5 || exit 2
    printf "HELD\n" > "$race_dir/b-held"
    /bin/sleep 1.2
    [[ -f $reap_lock_held ]] || exit 3
    [[ ! -e "$race_dir/a-entered" && ! -e "$race_dir/c-entered" ]] || exit 4
    release_reap_lock
' _ "$helper" "$race_lease" "$race_dir" &
b_pid=$!

for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
    [[ -f "$race_dir/b-held" ]] && break
    /bin/sleep 0.05
done
[[ -f "$race_dir/b-held" ]] || fail "breaker B did not acquire lock"

# Re-plant the dead ticket so paused breaker A sees it and unlinks it after sleeping
# while B still holds its live lock and contender C waits.
printf '9999999\nwrong:1\n/bin/bash /process.sh guardian\n' > "$stale_ticket"

"$BASH" --noprofile --norc -c '
    helper=$1 lease=$2 race_dir=$3 stale=$4
    source "$helper"
    reap_flock_init=1
    reap_flock_bin=
    orig_lhs=$(declare -f lock_holder_status)
    eval "${orig_lhs/lock_holder_status/real_lock_holder_status}"
    paused=0
    lock_holder_status() {
        local rc=0
        real_lock_holder_status "$@" || rc=$?
        if (( rc == 1 && ! paused )) && [[ $1 == "$stale" ]]; then
            paused=1
            /bin/sleep 0.4
        fi
        return "$rc"
    }
    acquire_reap_lock "$lease" 5 || exit 5
    printf "A\n" > "$race_dir/a-entered"
    /bin/sleep 0.2
    [[ -f $reap_lock_held ]] || exit 6
    release_reap_lock
' _ "$helper" "$race_lease" "$race_dir" "$stale_ticket" &
a_pid=$!

/bin/sleep 0.2
"$BASH" --noprofile --norc -c '
    helper=$1 lease=$2 race_dir=$3
    source "$helper"
    reap_flock_init=1
    reap_flock_bin=
    acquire_reap_lock "$lease" 5 || exit 7
    printf "C\n" > "$race_dir/c-entered"
    release_reap_lock
' _ "$helper" "$race_lease" "$race_dir" &
c_pid=$!

wait "$b_pid" || fail "live holder B lost exclusivity during paused breaker race (rc=$?)"
wait "$a_pid" || fail "paused breaker A failed (rc=$?)"
wait "$c_pid" || fail "contender C failed (rc=$?)"
[[ -f "$race_dir/a-entered" && -f "$race_dir/c-entered" ]] || fail "waiting reapers never entered after B released"
for leftover in "$race_dir"/.ab-lock-*; do
    [[ ! -e $leftover ]] || fail "bakery lock leaked after race test: $leftover"
done

# 3. Should-fix 2: per-session lease cursor advances past budget-consuming
#    unresolved leases inside one dead session so later leases are reaped.
cursor_root="$tmp/cursor-root"
dead_sess="$cursor_root/s-11111111111111111111111111111111"
cur_sess="$cursor_root/s-22222222222222222222222222222222"
/bin/mkdir -p "$dead_sess" "$cur_sess"
printf '9999999\nwrong:1\n/bin/bash\n' > "$dead_sess/owner"

id1="00000000000000000000000000000001"
id2="00000000000000000000000000000002"
id3="00000000000000000000000000000003"
printf '9999999\nwrong:1\n/process.sh group %s\n' "$id1" > "$dead_sess/r-$id1"
printf '9999999\nwrong:1\n/process.sh group %s\n' "$id2" > "$dead_sess/r-$id2"
printf '9999999\nwrong:1\n/process.sh group %s\n' "$id3" > "$dead_sess/r-$id3"
printf 'clean\n' > "$dead_sess/r-$id3.done"

(
    checks=0
    boot_start_timer() { checks=0; }
    boot_expired() { (( checks >= 1 )); }
    orig_valid_receipt=$(declare -f valid_receipt)
    eval "${orig_valid_receipt/valid_receipt/real_valid_receipt}"
    valid_receipt() {
        checks=$((checks + 1))
        real_valid_receipt "$@"
    }
    sweep_cursor=
    lease_cursor_sessions=()
    lease_cursor_names=()

    reap_dead_sessions "$cursor_root" "$cur_sess" 5 >/dev/null || :
    [[ -f "$dead_sess/r-$id3" ]] || exit 11

    reap_dead_sessions "$cursor_root" "$cur_sess" 5 >/dev/null || :
    [[ -f "$dead_sess/r-$id3" ]] || exit 12

    reap_dead_sessions "$cursor_root" "$cur_sess" 5 >/dev/null || :
    [[ ! -f "$dead_sess/r-$id3" ]] || exit 13
) || fail "per-session lease cursor did not advance past unresolved leases (rc=$?)"

# 4. Blocker 3: coordinator verifies full controller identity (parent, start time,
#    command) before signaling, so an unrelated or recycled PID is never killed.
/bin/sleep 30 &
bystander_pid=$!
bystander_start=$(start_time "$bystander_pid") || fail "failed to read bystander start_time"
bystander_cmd=$(LC_ALL=C /bin/ps -ww -p "$bystander_pid" -o command=) || fail "failed to read bystander command"
my_shell_pid=
current_shell_pid_into my_shell_pid
[[ -n $my_shell_pid ]] || fail "current_shell_pid_into failed"
stop_controller "$my_shell_pid" "$bystander_pid" "wrong-start" "$bystander_cmd"
kill -0 "$bystander_pid" 2>/dev/null || fail "stop_controller killed process with mismatched start time"
stop_controller "$my_shell_pid" "$bystander_pid" "$bystander_start" "wrong-command"
kill -0 "$bystander_pid" 2>/dev/null || fail "stop_controller killed process with mismatched command"
stop_controller "9999999" "$bystander_pid" "$bystander_start" "$bystander_cmd"
kill -0 "$bystander_pid" 2>/dev/null || fail "stop_controller killed process with mismatched parent PID"
kill -KILL "$bystander_pid" 2>/dev/null || :
wait "$bystander_pid" 2>/dev/null || :

# Also verify run_worker finishes cleanly when controller stays blocked on a FIFO
# and when controller exits early on STOP before group_pid terminates.
(
    fake_script="$tmp/fake-group.sh"
    cat > "$fake_script" <<'EOF'
#!/usr/bin/env bash
printf 'START %s fake-start\n' "$$"
printf 'EXIT 0\n'
exec /bin/sleep 60
EOF
    /bin/chmod 700 "$fake_script"
    mkfifo_bin=$(find_tool mkfifo /usr/bin/mkfifo /bin/mkfifo) || exit 20
    ctrl_fifo="$tmp/ctrl.fifo"
    "$mkfifo_bin" "$ctrl_fifo" || exit 20

    AB_PROCESS_SCRIPT=$fake_script
    AB_PROCESS_LEASE=
    orig_st=$(declare -f start_time)
    eval "${orig_st/start_time/real_start_time}"
    start_time() {
        if [[ $1 == "${ctrl_pid:-}" ]]; then
            real_start_time "$@"
        else
            return 1
        fi
    }
    freeze_and_kill_tree() {
        kill -KILL -- "-$1" 2>/dev/null || :
        kill -KILL "$1" 2>/dev/null || :
        return 0
    }

    exec 9<>"$ctrl_fifo"
    out=$(run_worker "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" <&9)
    rc=$?
    exec 9>&-
    /bin/rm -f -- "$ctrl_fifo"
    [[ $rc -eq 137 && $out == "EXIT 0" ]] || exit 21
) || fail "run_worker hung or failed when controller was live and group start_time failed (rc=$?)"

(
    stop_script="$tmp/stop-group.sh"
    stop_ready="$tmp/stop-group.ready"
    cat > "$stop_script" <<EOF
#!/usr/bin/env bash
printf 'START %s fake-start\n' "\$\$"
printf 'ready\n' > "$stop_ready"
exec /bin/sleep 60
EOF
    /bin/chmod 700 "$stop_script"
    mkfifo_bin=$(find_tool mkfifo /usr/bin/mkfifo /bin/mkfifo) || exit 22
    stop_fifo="$tmp/stop.fifo"
    "$mkfifo_bin" "$stop_fifo" || exit 22
    stop_out="$tmp/stop.out"

    AB_PROCESS_SCRIPT=$stop_script
    AB_PROCESS_LEASE=
    freeze_and_kill_tree() {
        kill -KILL -- "-$1" 2>/dev/null || :
        kill -KILL "$1" 2>/dev/null || :
        return 0
    }
    exec 9<>"$stop_fifo"
    run_worker "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" <&9 >"$stop_out" &
    rw_pid=$!
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        [[ -f $stop_ready ]] && break
        /bin/sleep 0.05
    done
    [[ -f $stop_ready ]] || { kill -KILL "$rw_pid" 2>/dev/null || :; exit 23; }
    printf 'stop\n' >&9
    wait "$rw_pid"
    rc=$?
    exec 9>&-
    out=$(/bin/cat -- "$stop_out")
    /bin/rm -f -- "$stop_fifo" "$stop_out" "$stop_ready"
    [[ $rc -eq 137 && $out == "CLEAN" ]] || exit 24
) || fail "run_worker failed when controller exited early on STOP (rc=$?)"

# 5. Blocker 4: real worker() missing-identity failure exits promptly without
#    stranding the group helper or coordinator.
(
    missing_id_script="$tmp/missing-id-group.sh"
    missing_id_ran="$tmp/missing-id-ran"
    coord_file="$tmp/missing-id-coord"
    ctrl_file="$tmp/missing-id-ctrl"
    cat > "$missing_id_script" <<EOF
#!/usr/bin/env bash
source "$helper"
start_time() { printf 'ran\n' > "$missing_id_ran"; return 1; }
worker "\$2"
EOF
    /bin/chmod 700 "$missing_id_script"
    mkfifo_bin=$(find_tool mkfifo /usr/bin/mkfifo /bin/mkfifo) || exit 30
    ctrl_fifo2="$tmp/ctrl2.fifo"
    "$mkfifo_bin" "$ctrl_fifo2" || exit 30

    AB_PROCESS_SCRIPT=$missing_id_script
    AB_PROCESS_LEASE=
    orig_st=$(declare -f start_time)
    eval "${orig_st/start_time/real_start_time}"
    start_time() {
        if [[ $1 == "${ctrl_pid:-}" ]]; then
            local st c_st
            st=$(real_start_time "$@") || return 1
            if [[ -n ${coord_pid:-} && ! -e $coord_file ]]; then
                c_st=$(real_start_time "$coord_pid" 2>/dev/null || :)
                if [[ -n $c_st ]]; then
                    printf '%s\n%s\n' "$coord_pid" "$c_st" > "$coord_file"
                fi
            fi
            if [[ ! -e $ctrl_file ]]; then
                printf '%s\n%s\n' "$1" "$st" > "$ctrl_file"
            fi
            printf '%s\n' "$st"
        else
            return 1
        fi
    }
    pid_alive_with_start() {
        local pid=$1 expected=$2 pm_pp= pm_pg= pm_start= pm_state= st=
        if [[ -n $linux_boot_id ]]; then
            proc_meta_into "$pid" 2>/dev/null || return 1
            [[ $pm_state != Z* && $pm_start == "$expected" ]]
        else
            kill -0 "$pid" 2>/dev/null || return 1
            proc_meta_into "$pid" 2>/dev/null || return 1
            [[ $pm_start == "$expected" ]] || return 1
            st=$(LC_ALL=C /bin/ps -p "$pid" -o stat= 2>/dev/null || :)
            [[ ${st// /} != Z* ]]
        fi
    }

    exec 9<>"$ctrl_fifo2"
    rc=0
    ( run_worker "cccccccccccccccccccccccccccccccc" <&9 9>&- >/dev/null ) || rc=$?

    ran_ok=0
    [[ -f $missing_id_ran ]] && ran_ok=1
    coord_pid_rec= coord_start_rec= ctrl_pid_rec= ctrl_start_rec=
    if [[ -f $coord_file ]]; then
        { IFS= read -r coord_pid_rec && IFS= read -r coord_start_rec; } < "$coord_file" || :
    fi
    if [[ -f $ctrl_file ]]; then
        { IFS= read -r ctrl_pid_rec && IFS= read -r ctrl_start_rec; } < "$ctrl_file" || :
    fi

    # Wait briefly for the coordinator process substitution to finish exiting
    # while fd 9 still holds the control FIFO open, proving stop_controller
    # killed the controller rather than FIFO EOF unblocking it.
    coord_live=0
    ctrl_live=0
    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20; do
        coord_live=0
        ctrl_live=0
        if [[ -n $coord_pid_rec ]] && pid_alive_with_start "$coord_pid_rec" "$coord_start_rec"; then
            coord_live=1
        fi
        if [[ -n $ctrl_pid_rec ]] && pid_alive_with_start "$ctrl_pid_rec" "$ctrl_start_rec"; then
            ctrl_live=1
        fi
        (( coord_live == 0 && ctrl_live == 0 )) && break
        /bin/sleep 0.05
    done

    exec 9>&-
    /bin/rm -f -- "$ctrl_fifo2" "$missing_id_ran" "$coord_file" "$ctrl_file"
    [[ $rc -eq 125 ]] || exit 31
    (( ran_ok )) || exit 32
    [[ -n $coord_pid_rec && -n $ctrl_pid_rec ]] || exit 33
    (( coord_live == 0 && ctrl_live == 0 )) || exit 34
    ps_out=$(LC_ALL=C /bin/ps -axo command= 2>/dev/null || :)
    [[ $ps_out != *"$missing_id_script"* ]] || exit 35
) || fail "real worker() missing-identity path stranded helper or failed (rc=$?)"

# Also verify prelaunch_abort (no target launched) exits cleanly without sleeping.
(
    pre_script="$tmp/prelaunch-group.sh"
    cat > "$pre_script" <<EOF
#!/usr/bin/env bash
source "$helper"
AB_PROCESS_PORT=1
AB_PROCESS_TOKEN=unused
worker "\$2"
EOF
    /bin/chmod 700 "$pre_script"
    mkfifo_bin=$(find_tool mkfifo /usr/bin/mkfifo /bin/mkfifo) || exit 33
    ctrl_fifo3="$tmp/ctrl3.fifo"
    "$mkfifo_bin" "$ctrl_fifo3" || exit 33
    AB_PROCESS_SCRIPT=$pre_script
    AB_PROCESS_LEASE=
    exec 9<>"$ctrl_fifo3"
    out=$(run_worker "dddddddddddddddddddddddddddddddd" <&9)
    rc=$?
    exec 9>&-
    /bin/rm -f -- "$ctrl_fifo3"
    [[ $rc -eq 137 && $out == "CLEAN" ]] || exit 34
) || fail "prelaunch_abort did not exit cleanly (rc=$?)"

# 6. Confirming review Blocker 1: Bash 3.2 fallback_shell_pid returns the live
#    current subshell PID (not an exited command-substitution subshell) for
#    both bakery locking and run_worker coordinator controller cleanup.
(
    got_pid=
    fallback_shell_pid got_pid
    direct_ppid_file="$tmp/direct-ppid"
    /bin/sh -c 'printf "%s\n" "$PPID"' > "$direct_ppid_file" || exit 40
    IFS= read -r expected_pid < "$direct_ppid_file" || exit 40
    /bin/rm -f -- "$direct_ppid_file"
    [[ -n $got_pid && $got_pid == "$expected_pid" && $got_pid != "$$" ]] || exit 41
    kill -0 "$got_pid" 2>/dev/null || exit 42
    identity "$got_pid" >/dev/null || exit 43
    if [[ -n ${BASHPID:-} ]]; then
        [[ $got_pid == "$BASHPID" ]] || exit 44
    fi

    current_shell_pid_into() { fallback_shell_pid "$1"; }
    fb_dir="$tmp/lock-fallback"
    fb_id="11223344556677889900aabbccddeeff"
    fb_lease="$fb_dir/r-$fb_id"
    /bin/mkdir -p "$fb_dir"
    reap_flock_init=1
    reap_flock_bin=
    acquire_reap_lock "$fb_lease" 3 || exit 45
    read_lease "$reap_lock_held" || exit 46
    [[ $lease_pid == "$got_pid" ]] || exit 47
    release_reap_lock
    for leftover in "$fb_dir"/.ab-lock-*; do
        [[ ! -e $leftover ]] || exit 48
    done
) || fail "fallback_shell_pid did not return live subshell PID for bakery lock (rc=$?)"

(
    current_shell_pid_into() { fallback_shell_pid "$1"; }
    fb_group="$tmp/fb-group.sh"
    cat > "$fb_group" <<'EOF'
#!/usr/bin/env bash
printf 'START %s fake-start\n' "$$"
printf 'EXIT 0\n'
exec /bin/sleep 60
EOF
    /bin/chmod 700 "$fb_group"
    mkfifo_bin=$(find_tool mkfifo /usr/bin/mkfifo /bin/mkfifo) || exit 49
    fb_fifo="$tmp/fb-ctrl.fifo"
    "$mkfifo_bin" "$fb_fifo" || exit 49
    fb_ctrl_file="$tmp/fb-ctrl.pid"

    AB_PROCESS_SCRIPT=$fb_group
    AB_PROCESS_LEASE=
    orig_st=$(declare -f start_time)
    eval "${orig_st/start_time/real_start_time}"
    start_time() {
        if [[ $1 == "${ctrl_pid:-}" ]]; then
            local st
            st=$(real_start_time "$@") || return 1
            if [[ ! -e $fb_ctrl_file ]]; then
                printf '%s\n%s\n' "$1" "$st" > "$fb_ctrl_file"
            fi
            printf '%s\n' "$st"
        else
            return 1
        fi
    }
    freeze_and_kill_tree() {
        kill -KILL -- "-$1" 2>/dev/null || :
        kill -KILL "$1" 2>/dev/null || :
        return 0
    }

    exec 9<>"$fb_fifo"
    rc=0
    out=$(run_worker "eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee" <&9 9>&-) || rc=$?
    ctrl_rec_pid= ctrl_rec_start=
    if [[ -f $fb_ctrl_file ]]; then
        { IFS= read -r ctrl_rec_pid && IFS= read -r ctrl_rec_start; } < "$fb_ctrl_file" || :
    fi
    ctrl_still_live=0
    if [[ -n $ctrl_rec_pid ]]; then
        pm_pp= pm_pg= pm_start= pm_state=
        if kill -0 "$ctrl_rec_pid" 2>/dev/null && proc_meta_into "$ctrl_rec_pid" 2>/dev/null &&
            [[ $pm_state != Z* && $pm_start == "$ctrl_rec_start" ]]; then
            ctrl_still_live=1
        fi
    fi
    exec 9>&-
    /bin/rm -f -- "$fb_fifo" "$fb_ctrl_file"
    [[ $rc -eq 137 && $out == "EXIT 0" ]] || exit 50
    [[ -n $ctrl_rec_pid && $ctrl_still_live -eq 0 ]] || exit 51
) || fail "fallback_shell_pid broke coordinator parent verification or controller stop (rc=$?)"

# 7. Confirming review Blocker 3: transient owner lookup failures (ps error or
#    empty output) mean unknown, never dead, so live sessions are skipped and
#    retried later rather than reaped.
(
    owner_root="$tmp/owner-lookup"
    live_sess="$owner_root/s-33333333333333333333333333333333"
    dead_sess="$owner_root/s-44444444444444444444444444444444"
    cur_sess="$owner_root/s-55555555555555555555555555555555"
    /bin/mkdir -p "$live_sess" "$dead_sess" "$cur_sess"

    /bin/sleep 30 &
    live_owner_pid=$!
    cleanup_owner_test() {
        kill -KILL "$live_owner_pid" 2>/dev/null || :
        wait "$live_owner_pid" 2>/dev/null || :
    }
    live_owner_id=$(identity "$live_owner_pid") || { cleanup_owner_test; exit 52; }
    live_owner_start=$(start_time "$live_owner_pid") || { cleanup_owner_test; exit 52; }
    printf '%s\n' "$live_owner_id" > "$live_sess/owner"
    live_lease_id="10000000000000000000000000000001"
    printf 'clean\n' > "$live_sess/r-$live_lease_id.done"
    printf '9999999\nwrong:1\n/process.sh group %s\n' "$live_lease_id" > "$live_sess/r-$live_lease_id"

    printf '%s\n%s\n%s\n' "$live_owner_pid" "$live_owner_start" "/wrong/guardian/command" > "$dead_sess/owner"
    dead_lease_id="20000000000000000000000000000002"
    printf 'clean\n' > "$dead_sess/r-$dead_lease_id.done"
    printf '9999999\nwrong:1\n/process.sh group %s\n' "$dead_lease_id" > "$dead_sess/r-$dead_lease_id"

    ps_mode_file="$tmp/flaky-ps-mode"
    flaky_ps="$tmp/flaky-ps.sh"
    cat > "$flaky_ps" <<EOF
#!/bin/sh
mode=
if [ -f "$ps_mode_file" ]; then
    IFS= read -r mode < "$ps_mode_file" || mode=
    /bin/rm -f -- "$ps_mode_file"
fi
if [ "\$mode" = "fail" ]; then
    exit 1
elif [ "\$mode" = "empty" ]; then
    exit 0
fi
exec /bin/ps "\$@"
EOF
    /bin/chmod 700 "$flaky_ps"

    ps_bin=$flaky_ps
    sweep_cursor=
    lease_cursor_sessions=()
    lease_cursor_names=()

    # Fail ps once while inspecting live_sess; ps succeeds immediately afterward.
    printf 'fail\n' > "$ps_mode_file"
    rc=0
    out=$(reap_dead_sessions "$owner_root" "$cur_sess" 5) || rc=$?
    if [[ $rc -eq 0 || $out != *"PENDING"* || ! -d $live_sess || ! -f "$live_sess/r-$live_lease_id" || -d $dead_sess ]]; then
        cleanup_owner_test
        exit 53
    fi

    # Next sweep with working ps verifies live_sess is alive and returns 0.
    rc=0
    out=$(reap_dead_sessions "$owner_root" "$cur_sess" 5) || rc=$?
    if [[ $rc -ne 0 || -n $out || ! -d $live_sess || ! -f "$live_sess/r-$live_lease_id" ]]; then
        cleanup_owner_test
        exit 54
    fi

    # Empty ps stdout (exit 0) also means unknown, never dead.
    printf 'empty\n' > "$ps_mode_file"
    rc=0
    out=$(reap_dead_sessions "$owner_root" "$cur_sess" 5) || rc=$?
    if [[ $rc -eq 0 || $out != *"PENDING"* || ! -d $live_sess || ! -f "$live_sess/r-$live_lease_id" ]]; then
        cleanup_owner_test
        exit 55
    fi

    # A mismatched owner session also waits across a failed lookup, then reaps on retry.
    /bin/rm -rf -- "$live_sess"
    /bin/mkdir -p "$dead_sess"
    printf '%s\n%s\n%s\n' "$live_owner_pid" "$live_owner_start" "/wrong/guardian/command" > "$dead_sess/owner"
    printf 'clean\n' > "$dead_sess/r-$dead_lease_id.done"
    printf '9999999\nwrong:1\n/process.sh group %s\n' "$dead_lease_id" > "$dead_sess/r-$dead_lease_id"
    sweep_cursor=
    printf 'fail\n' > "$ps_mode_file"
    rc=0
    out=$(reap_dead_sessions "$owner_root" "$cur_sess" 5) || rc=$?
    if [[ $rc -eq 0 || $out != *"PENDING"* || ! -d $dead_sess || ! -f "$dead_sess/r-$dead_lease_id" ]]; then
        cleanup_owner_test
        exit 56
    fi
    rc=0
    out=$(reap_dead_sessions "$owner_root" "$cur_sess" 5) || rc=$?
    cleanup_owner_test
    [[ $rc -eq 0 && -z $out && ! -d $dead_sess ]] || exit 57
) || fail "transient owner lookup failure was treated as dead instead of unknown (rc=$?)"

# 8. Confirming review Should-fix 2: if the controller exits between command
#    verification and signaling, stop_controller catches it on the final
#    pre-kill re-check and does not call kill -KILL.
(
    /bin/sleep 30 &
    race_ctrl=$!
    race_coord=
    current_shell_pid_into race_coord
    race_start=$(start_time "$race_ctrl") || { kill -KILL "$race_ctrl" 2>/dev/null || :; exit 60; }
    race_cmd=$(LC_ALL=C /bin/ps -ww -p "$race_ctrl" -o command=) || { kill -KILL "$race_ctrl" 2>/dev/null || :; exit 60; }

    race_kill_flag="$tmp/race-kill-called"
    race_ps_script="$tmp/race-ps.sh"
    cat > "$race_ps_script" <<EOF
#!/bin/sh
if [ "\$1" = "-ww" ]; then
    /bin/kill -KILL "$race_ctrl" 2>/dev/null || :
    i=0
    while [ "\$i" -lt 20 ]; do
        st=\$(LC_ALL=C /bin/ps -p "$race_ctrl" -o stat= 2>/dev/null || :)
        case \$st in
            ""|*Z*) break ;;
        esac
        /bin/sleep 0.02
        i=\$((i + 1))
    done
    printf '%s\n' "$race_cmd"
    exit 0
fi
exec /bin/ps "\$@"
EOF
    /bin/chmod 700 "$race_ps_script"

    ps_bin=$race_ps_script
    tracked_ctrl=$race_ctrl
    kill() {
        if [[ $1 == "-KILL" && $2 == "$tracked_ctrl" ]]; then
            printf 'killed\n' > "$race_kill_flag"
        fi
        builtin kill "$@"
    }

    stop_controller "$race_coord" "$race_ctrl" "$race_start" "$race_cmd"
    wait "$race_ctrl" 2>/dev/null || :
    killed_after_exit=0
    [[ -f $race_kill_flag ]] && killed_after_exit=1
    /bin/rm -f -- "$race_kill_flag" "$race_ps_script"
    ps_bin=/bin/ps

    # Also verify a PID-reuse mismatch right on the final pre-kill re-check is caught.
    /bin/sleep 30 &
    reuse_ctrl=$!
    tracked_ctrl=$reuse_ctrl
    reuse_start=$(start_time "$reuse_ctrl") || { builtin kill -KILL "$reuse_ctrl" 2>/dev/null || :; exit 61; }
    reuse_cmd=$(LC_ALL=C /bin/ps -ww -p "$reuse_ctrl" -o command=) || { builtin kill -KILL "$reuse_ctrl" 2>/dev/null || :; exit 61; }
    orig_pmi=$(declare -f proc_meta_into)
    eval "${orig_pmi/proc_meta_into/real_pmi_race}"
    pmi_calls=0
    proc_meta_into() {
        pmi_calls=$((pmi_calls + 1))
        real_pmi_race "$@" || return 1
        if (( pmi_calls == 2 )) && [[ $1 == "$reuse_ctrl" ]]; then
            pm_start="reused-start"
        fi
        return 0
    }
    stop_controller "$race_coord" "$reuse_ctrl" "$reuse_start" "$reuse_cmd"
    killed_reused=0
    [[ -f $race_kill_flag ]] && killed_reused=1
    builtin kill -KILL "$reuse_ctrl" 2>/dev/null || :
    wait "$reuse_ctrl" 2>/dev/null || :
    /bin/rm -f -- "$race_kill_flag"
    eval "$orig_pmi"

    # Positive control: a live matching controller IS signaled through the same hook.
    /bin/sleep 30 &
    live_ctrl=$!
    tracked_ctrl=$live_ctrl
    live_start=$(start_time "$live_ctrl") || { builtin kill -KILL "$live_ctrl" 2>/dev/null || :; exit 61; }
    live_cmd=$(LC_ALL=C /bin/ps -ww -p "$live_ctrl" -o command=) || { builtin kill -KILL "$live_ctrl" 2>/dev/null || :; exit 61; }
    stop_controller "$race_coord" "$live_ctrl" "$live_start" "$live_cmd"
    killed_live=0
    [[ -f $race_kill_flag ]] && killed_live=1
    /bin/rm -f -- "$race_kill_flag"
    (( killed_after_exit == 0 && killed_reused == 0 && killed_live == 1 )) || exit 62
) || fail "stop_controller signaled controller after mid-verification exit (rc=$?)"

# 9. Confirming review Blocker 2: failed start_time lookup for a tracked parent
#    means unknown, never gone. freeze_and_kill_tree retries discovery within
#    budget, never kills the parent while a child in another PGID cannot be
#    verified, and recovers if the lookup failure is transient.
(
    b2_dir="$tmp/blocker2"
    /bin/mkdir -p "$b2_dir"
    parent_pid_file="$b2_dir/parent.pid"
    gc_pid_file="$b2_dir/gc.pid"
    b2_script="$b2_dir/tree.sh"
    cat > "$b2_script" <<EOF
#!/usr/bin/env bash
"$BASH" --noprofile --norc -c '
    printf "%s\n" "\$\$" > "$parent_pid_file.tmp"
    /bin/mv -f -- "$parent_pid_file.tmp" "$parent_pid_file"
    set -m
    /bin/sleep 60 </dev/null >/dev/null 2>&1 &
    gc=\$!
    set +m
    printf "%s\n" "\$gc" > "$gc_pid_file.tmp"
    /bin/mv -f -- "$gc_pid_file.tmp" "$gc_pid_file"
    wait "\$gc"
' &
wait
EOF
    /bin/chmod 700 "$b2_script"

    set -m
    "$BASH" --noprofile --norc "$b2_script" </dev/null >/dev/null 2>&1 &
    b2_root=$!
    set +m

    b2_cleanup() {
        local p f
        for f in "$gc_pid_file" "$parent_pid_file"; do
            if [[ -f $f ]]; then
                IFS= read -r p < "$f" || p=
                [[ -n $p ]] && kill -CONT "$p" 2>/dev/null || :
                [[ -n $p ]] && kill -KILL "$p" 2>/dev/null || :
            fi
        done
        kill -CONT -- "-$b2_root" 2>/dev/null || :
        kill -KILL -- "-$b2_root" 2>/dev/null || :
        kill -KILL "$b2_root" 2>/dev/null || :
        wait "$b2_root" 2>/dev/null || :
    }

    pid_is_live() {
        local p=$1 st=
        kill -0 "$p" 2>/dev/null || return 1
        st=$(LC_ALL=C /bin/ps -p "$p" -o stat= 2>/dev/null || :)
        st=${st// /}
        [[ -n $st && $st != Z* ]]
    }

    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        [[ -f $parent_pid_file && -f $gc_pid_file ]] && break
        /bin/sleep 0.05
    done
    if [[ ! -f $parent_pid_file || ! -f $gc_pid_file ]]; then
        b2_cleanup
        exit 70
    fi
    IFS= read -r b2_parent < "$parent_pid_file"
    IFS= read -r b2_gc < "$gc_pid_file"

    b2_ps_count="$b2_dir/ps-count"
    b2_ps_mode="$b2_dir/ps-mode"
    b2_ps="$b2_dir/fail-one-pid-ps.sh"
    cat > "$b2_ps" <<EOF
#!/bin/sh
if [ "\$1" = "-p" ] && [ "\$2" = "$b2_parent" ]; then
    n=0
    [ -f "$b2_ps_count" ] && IFS= read -r n < "$b2_ps_count" || :
    n=\$((n + 1))
    printf '%s\n' "\$n" > "$b2_ps_count"
    mode=
    [ -f "$b2_ps_mode" ] && IFS= read -r mode < "$b2_ps_mode" || :
    if [ "\$mode" = "persist" ] && [ "\$n" -ge 3 ]; then
        exit 1
    fi
    if [ "\$mode" = "once" ] && [ "\$n" -eq 3 ]; then
        exit 1
    fi
fi
exec /bin/ps "\$@"
EOF
    /bin/chmod 700 "$b2_ps"

    if TZ=UTC LC_ALL=C /bin/ps -p "$$" -o stat=,ppid=,pgid=,lstart= >/dev/null 2>&1; then
        linux_boot_id=
        ps_bin=$b2_ps
    else
        orig_b2_st=$(declare -f start_time)
        eval "${orig_b2_st/start_time/real_b2_start_time}"
        start_time() {
            if [[ $1 == "$b2_parent" ]]; then
                local n=0 mode=
                [[ -f $b2_ps_count ]] && IFS= read -r n < "$b2_ps_count" || :
                n=$((n + 1))
                printf '%s\n' "$n" > "$b2_ps_count"
                [[ -f $b2_ps_mode ]] && IFS= read -r mode < "$b2_ps_mode" || :
                if [[ $mode == persist ]] && (( n >= 1 )); then
                    return 1
                fi
                if [[ $mode == once ]] && (( n == 1 )); then
                    return 1
                fi
            fi
            real_b2_start_time "$@"
        }
    fi

    b2_root_start=$(start_time "$b2_root") || { b2_cleanup; exit 71; }

    # 9a. Persistent per-PID ps failure after b2_parent is tracked: must not kill
    #     b2_parent, must not report clean, and b2_gc stays attached to b2_parent.
    printf '0\n' > "$b2_ps_count"
    printf 'persist\n' > "$b2_ps_mode"
    rc=0
    freeze_and_kill_tree "$b2_root" "" "$b2_root_start" || rc=$?
    gc_ppid=$(LC_ALL=C /bin/ps -p "$b2_gc" -o ppid= 2>/dev/null || :)
    gc_ppid=${gc_ppid// /}
    if [[ $rc -eq 0 ]] || ! pid_is_live "$b2_parent" || ! pid_is_live "$b2_gc" || [[ $gc_ppid != "$b2_parent" ]]; then
        b2_cleanup
        exit 72
    fi

    # 9b. Transient per-PID ps failure once: discovery retries within budget and
    #     kills b2_gc, b2_parent, and b2_root cleanly.
    printf '0\n' > "$b2_ps_count"
    printf 'once\n' > "$b2_ps_mode"
    rc=0
    freeze_and_kill_tree "$b2_root" "" "$b2_root_start" || rc=$?
    wait "$b2_root" 2>/dev/null || :
    if [[ $rc -ne 0 ]] || pid_is_live "$b2_gc" || pid_is_live "$b2_parent" || pid_is_live "$b2_root"; then
        b2_cleanup
        exit 73
    fi
) || fail "freeze_and_kill_tree lost descendant or failed recovery on per-PID ps failure (rc=$?)"

# 10. Confirming review Blocker 6: losing the Unix group leader still reaps the
#     recorded group members and descendants via freeze_and_kill_orphaned_group
#     and reap_single_lease (including sharded lease paths) while sparing any
#     bystander whose start_time does not match.
(
    b6_sess="$tmp/blocker6-sess"
    b6_id="aa11223344556677889900aabbccddee"
    b6_shard="$b6_sess/aa"
    b6_lease="$b6_shard/r-$b6_id"
    /bin/mkdir -p "$b6_shard"
    ch_pid_file="$b6_sess/ch.pid"
    gc_pid_file="$b6_sess/gc.pid"
    b6_script="$b6_sess/group.sh"
    cat > "$b6_script" <<EOF
#!/usr/bin/env bash
"$BASH" --noprofile --norc -c '
    printf "%s\n" "\$\$" > "$ch_pid_file.tmp"
    /bin/mv -f -- "$ch_pid_file.tmp" "$ch_pid_file"
    /bin/sleep 60 </dev/null >/dev/null 2>&1 &
    gc=\$!
    printf "%s\n" "\$gc" > "$gc_pid_file.tmp"
    /bin/mv -f -- "$gc_pid_file.tmp" "$gc_pid_file"
    wait "\$gc"
' &
wait
EOF
    /bin/chmod 700 "$b6_script"

    /bin/sleep 30 &
    b6_bystander=$!

    set -m
    "$BASH" --noprofile --norc "$b6_script" </dev/null >/dev/null 2>&1 &
    b6_leader=$!
    set +m

    b6_cleanup() {
        local p f
        for f in "$gc_pid_file" "$ch_pid_file"; do
            if [[ -f $f ]]; then
                IFS= read -r p < "$f" || p=
                [[ -n $p ]] && kill -CONT "$p" 2>/dev/null || :
                [[ -n $p ]] && kill -KILL "$p" 2>/dev/null || :
            fi
        done
        kill -KILL -- "-$b6_leader" 2>/dev/null || :
        kill -KILL "$b6_leader" 2>/dev/null || :
        kill -KILL "$b6_bystander" 2>/dev/null || :
        wait "$b6_leader" 2>/dev/null || :
        wait "$b6_bystander" 2>/dev/null || :
    }

    pid_live_non_z() {
        local p=$1 st=
        kill -0 "$p" 2>/dev/null || return 1
        st=$(LC_ALL=C /bin/ps -p "$p" -o stat= 2>/dev/null || :)
        st=${st// /}
        [[ -n $st && $st != Z* ]]
    }

    for _ in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30; do
        [[ -f $ch_pid_file && -f $gc_pid_file ]] && break
        /bin/sleep 0.05
    done
    if [[ ! -f $ch_pid_file || ! -f $gc_pid_file ]]; then
        b6_cleanup
        exit 80
    fi
    IFS= read -r b6_ch < "$ch_pid_file"
    IFS= read -r b6_gc < "$gc_pid_file"
    b6_leader_start=$(start_time "$b6_leader") || { b6_cleanup; exit 81; }
    b6_ch_start=$(start_time "$b6_ch") || { b6_cleanup; exit 81; }

    printf '%s\n%s\n/bin/bash /process.sh group %s\n' "$b6_leader" "$b6_leader_start" "$b6_id" > "$b6_lease"
    printf '%s %s\n%s wrong-start\n' "$b6_ch" "$b6_ch_start" "$b6_bystander" > "$b6_lease.child"

    # Hard-kill only the group leader; child and grandchild remain alive in PGID $b6_leader.
    kill -KILL "$b6_leader" 2>/dev/null || :
    wait "$b6_leader" 2>/dev/null || :

    if ! pid_live_non_z "$b6_ch" || ! pid_live_non_z "$b6_gc"; then
        b6_cleanup
        exit 82
    fi

    rc=0
    reap_single_lease "$b6_lease" || rc=$?
    bystander_ok=0
    pid_live_non_z "$b6_bystander" && bystander_ok=1
    ch_still_live=0
    pid_live_non_z "$b6_ch" && ch_still_live=1
    gc_still_live=0
    pid_live_non_z "$b6_gc" && gc_still_live=1
    b6_cleanup

    [[ $rc -eq 0 ]] || exit 83
    (( ch_still_live == 0 && gc_still_live == 0 )) || exit 84
    (( bystander_ok == 1 )) || exit 85
    [[ ! -e $b6_lease && ! -e $b6_lease.child && ! -d $b6_shard ]] || exit 86
) || fail "orphaned Unix group cleanup failed after group leader loss (rc=$?)"

# 11. Reaping one lease in a shared shard leaves sibling leases and the shard
#     directory intact, and removes the shard once the last lease is retired.
(
    sh_sess="$tmp/shared-shard-sess"
    sh_shard="$sh_sess/ab"
    sh_id1="ab11223344556677889900aabbccddee"
    sh_id2="ab99887766554433221100ffeeddccbb"
    sh_lease1="$sh_shard/r-$sh_id1"
    sh_lease2="$sh_shard/r-$sh_id2"
    /bin/mkdir -p "$sh_shard"
    printf '9999999\nold\n/bin/bash /process.sh group %s\n' "$sh_id1" > "$sh_lease1"
    printf 'clean\n' > "$sh_lease1.done"
    printf '9999998\nold\n/bin/bash /process.sh group %s\n' "$sh_id2" > "$sh_lease2"

    reap_single_lease "$sh_lease1" || exit 90
    [[ ! -e $sh_lease1 && -f $sh_lease2 && -d $sh_shard ]] || exit 91

    printf 'clean\n' > "$sh_lease2.done"
    reap_single_lease "$sh_lease2" || exit 92
    [[ ! -e $sh_lease2 && ! -d $sh_shard ]] || exit 93
) || fail "shared shard cleanup check failed (rc=$?)"

# 12. Blocker 3: failing to delete lease files (e.g. an unwritable shard) causes
#     remove_lease and reap_single_lease to fail so guardian reports pending
#     instead of ok, and succeeds once permissions are restored.
if [[ $(id -u) -eq 0 ]]; then
    printf 'SKIP: unwritable shard reap check requires non-root user (uid 0 ignores chmod)\n'
else
(
    ro_root="$tmp/ro-reap-root"
    ro_sess_id="cd000000000000000000000000000001"
    ro_sess="$ro_root/s-$ro_sess_id"
    ro_id="cd11223344556677889900aabbccddee"
    ro_shard="$ro_sess/cd"
    ro_lease="$ro_shard/r-$ro_id"
    ro_in="$tmp/ro-guardian.in"
    ro_out="$tmp/ro-guardian.out"
    g_pid=

    ro_cleanup() {
        /bin/chmod 700 "$ro_shard" 2>/dev/null || :
        if [[ -n $g_pid ]]; then
            kill -KILL "$g_pid" 2>/dev/null || :
            wait "$g_pid" 2>/dev/null || :
        fi
        { exec 8>&- 9>&-; } 2>/dev/null || :
        /bin/rm -f -- "$ro_in" "$ro_out"
    }

    mkfifo_bin=$(find_tool mkfifo /usr/bin/mkfifo /bin/mkfifo) || exit 94
    "$mkfifo_bin" "$ro_in" "$ro_out" || exit 94
    exec 8<>"$ro_in"
    exec 9<>"$ro_out"

    ( AB_PROCESS_ROOT=$ro_root guardian "$ro_sess_id" ) <&8 >&9 8>&- 9>&- &
    g_pid=$!

    line=
    IFS= read -r -t 10 line <&9 || { ro_cleanup; exit 95; }
    [[ $line == READY ]] || { ro_cleanup; exit 95; }

    /bin/mkdir -p "$ro_shard" || { ro_cleanup; exit 96; }
    printf '9999999\nold\n/bin/bash /process.sh group %s\n' "$ro_id" > "$ro_lease"
    printf 'clean\n' > "$ro_lease.done"
    /bin/chmod 500 "$ro_shard" || { ro_cleanup; exit 96; }

    printf 'REAP %s\n' "$ro_id" >&8
    reap_reply=
    IFS= read -r -t 10 reap_reply <&9 || { ro_cleanup; exit 97; }
    if [[ $reap_reply != "REAPED $ro_id pending" || ! -f $ro_lease || ! -f $ro_lease.done ]]; then
        ro_cleanup
        exit 98
    fi

    /bin/chmod 700 "$ro_shard" || { ro_cleanup; exit 99; }

    printf 'REAP %s\n' "$ro_id" >&8
    reap_reply=
    IFS= read -r -t 10 reap_reply <&9 || { ro_cleanup; exit 100; }
    if [[ $reap_reply != "REAPED $ro_id ok" || -e $ro_lease || -e $ro_lease.done || -d $ro_shard ]]; then
        ro_cleanup
        exit 101
    fi

    printf 'QUIT\n' >&8
    wait "$g_pid" 2>/dev/null || :
    g_pid=
    ro_cleanup
) || fail "unwritable shard reap reported ok instead of pending (rc=$?)"
fi

# 13. Working directory, clean environment, absolute tool lookup, PERL5OPT
#     isolation, live helper vs target cwd, and failed cd launch error.
(
    cwd_dir="$tmp/target cwd dir"
    helper_dir="$tmp/helper-dir"
    /bin/mkdir -p "$cwd_dir" "$helper_dir"
    cwd_real=$(cd -- "$cwd_dir" && pwd -P)
    helper_real=$(cd -- "$helper_dir" && pwd -P)

    # 13a. find_tool ignores relative PATH entries and always returns an absolute path.
    rel_dir="$tmp/rel-path-test"
    /bin/mkdir -p "$rel_dir/tools"
    cat > "$rel_dir/tools/env" <<'EOF'
#!/usr/bin/env bash
exit 99
EOF
    /bin/chmod 700 "$rel_dir/tools/env"
    resolved_env=$(
        cd -- "$rel_dir" || exit 1
        PATH="tools:/usr/bin:/bin"
        find_tool env /usr/bin/env /bin/env
    ) || exit 108
    [[ $resolved_env == /* && $resolved_env != "$rel_dir/tools/env" ]] || exit 109

    gc_script="$tmp/cwd_env_grandchild.sh"
    cat > "$gc_script" <<'EOF'
#!/usr/bin/env bash
printf 'ok:%s' "${AB_TEST_SECRET:-UNSET}"
EOF
    /bin/chmod 700 "$gc_script"

    probe_script="$tmp/cwd_env_probe.sh"
    cat > "$probe_script" <<'EOF'
#!/usr/bin/env bash
printf 'cwd=%s\n' "$(pwd -P)"
printf 'secret=%s\n' "${AB_TEST_SECRET:-UNSET}"
printf 'override=%s\n' "${AB_OVERRIDE:-UNSET}"
if [[ -n ${PATH:-} ]]; then
    printf 'has_path=yes\n'
else
    printf 'has_path=no\n'
fi
child_out=$("$1") || exit 2
printf 'grandchild=%s\n' "$child_out"
EOF
    /bin/chmod 700 "$probe_script"

    expected_clean=$(printf 'cwd=%s\nsecret=UNSET\noverride=kept\nhas_path=yes\ngrandchild=ok:UNSET' "$cwd_real")
    expected_inherit=$(printf 'cwd=%s\nsecret=unix-secret\noverride=kept\nhas_path=yes\ngrandchild=ok:unix-secret' "$cwd_real")

    # 13b. exec_target with env -i in clean mode.
    out=$(
        export AB_TEST_SECRET=unix-secret
        env_bin=$check_env
        plain_env_bin=$check_plain_env
        nice_bin=$check_nice
        perl_bin=
        python_bin=
        target_cwd=$cwd_dir
        env_mode=clean
        overrides=("AB_OVERRIDE=kept")
        command=("$probe_script" "$gc_script")
        exec_target
    ) || exit 110
    [[ $out == "$expected_clean" ]] || exit 111

    # 13c. Perl fallback in clean mode clears env before Perl starts so PERL5OPT
    #      cannot abort launch.
    check_perl=$(find_tool perl /usr/bin/perl /usr/local/bin/perl || :)
    check_python=$(find_tool python3 /usr/bin/python3 /usr/local/bin/python3 || :)
    if [[ -n $check_perl ]]; then
        out_perl=$(
            export AB_TEST_SECRET=unix-secret
            export PERL5OPT=-MNoSuchModule
            env_bin=
            plain_env_bin=$check_plain_env
            nice_bin=
            perl_bin=$check_perl
            python_bin=
            target_cwd=$cwd_dir
            env_mode=clean
            overrides=("AB_OVERRIDE=kept")
            command=("$probe_script" "$gc_script")
            exec_target
        ) || exit 112
        [[ $out_perl == "$expected_clean" ]] || exit 113
    fi
    if [[ -n $check_python ]]; then
        out_py=$(
            export AB_TEST_SECRET=unix-secret
            env_bin=
            plain_env_bin=$check_plain_env
            nice_bin=
            perl_bin=
            python_bin=$check_python
            target_cwd=$cwd_dir
            env_mode=clean
            overrides=("AB_OVERRIDE=kept")
            command=("$probe_script" "$gc_script")
            exec_target
        ) || exit 114
        [[ $out_py == "$expected_clean" ]] || exit 115
    fi

    # 13d. inherit mode unchanged.
    out_inh=$(
        export AB_TEST_SECRET=unix-secret
        env_bin=$check_env
        plain_env_bin=$check_plain_env
        nice_bin=$check_nice
        perl_bin=
        python_bin=
        target_cwd=$cwd_dir
        env_mode=inherit
        overrides=("AB_OVERRIDE=kept")
        command=("$probe_script" "$gc_script")
        exec_target
    ) || exit 116
    [[ $out_inh == "$expected_inherit" ]] || exit 117

    # 13e. Live worker helper keeps its own cwd while target runs in target_cwd,
    #      and a non-searchable target_cwd reports SPAWN instead of EXIT 126.
    if [[ -n $check_python ]]; then
        hold_script="$tmp/hold_cwd_target.sh"
        cat > "$hold_script" <<'EOF'
#!/usr/bin/env bash
ready=$1
go=$2
printf '%s\n%s\n' "$$" "$(pwd -P)" > "$ready.tmp"
/bin/mv -f -- "$ready.tmp" "$ready"
i=0
while [[ ! -f $go && $i -lt 300 ]]; do
    /bin/sleep 0.05
    i=$((i + 1))
done
EOF
        /bin/chmod 700 "$hold_script"

        driver_py="$tmp/live_cwd_driver.py"
        cat > "$driver_py" <<'EOF'
import os
import select
import socket
import subprocess
import sys
import time


def live_cwd(pid):
    proc_link = f"/proc/{pid}/cwd"
    if os.path.exists(proc_link):
        return os.path.realpath(proc_link)
    out = subprocess.check_output(
        ["lsof", "-a", "-d", "cwd", "-Fn", "-p", str(pid)], text=True
    )
    for line in out.splitlines():
        if line.startswith("n/"):
            return os.path.realpath(line[1:])
    raise RuntimeError(f"cannot determine cwd for pid {pid}")


def read_lines_with_timeout(proc, timeout=10.0):
    deadline = time.monotonic() + timeout
    fd = proc.stdout.fileno()
    chunks = []
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("timed out waiting for worker stdout")
        ready, _, _ = select.select([fd], [], [], remaining)
        if not ready:
            raise TimeoutError("timed out waiting for worker stdout")
        data = os.read(fd, 4096)
        if not data:
            break
        chunks.append(data)
    remaining = max(0.1, deadline - time.monotonic())
    proc.wait(timeout=remaining)
    text = b"".join(chunks).decode("utf-8", errors="replace")
    return [line.strip() for line in text.splitlines()]


def cleanup_worker(proc, in_sock, out_sock, srv):
    for handle in (out_sock, in_sock, srv):
        if handle is not None:
            try:
                handle.close()
            except OSError:
                pass
    if proc.stdin is not None:
        try:
            proc.stdin.close()
        except OSError:
            pass
    if proc.poll() is None:
        try:
            proc.wait(timeout=5.0)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5.0)


def run_worker(bash_bin, helper, job_id, helper_dir, target, args, target_cwd, mode):
    token = "a" * 32
    srv = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    srv.bind(("127.0.0.1", 0))
    srv.listen(4)
    srv.settimeout(10.0)
    port = srv.getsockname()[1]
    env = os.environ.copy()
    env["AB_PROCESS_PORT"] = str(port)
    env["AB_PROCESS_TOKEN"] = token
    env["AB_PROCESS_LEASE"] = ""
    proc = subprocess.Popen(
        [bash_bin, "--noprofile", "--norc", helper, "worker", job_id],
        cwd=helper_dir,
        stdin=subprocess.PIPE,
        stdout=subprocess.PIPE,
        stderr=subprocess.DEVNULL,
        env=env,
        text=True,
    )
    in_sock = None
    out_sock = None
    try:
        in_sock, _ = srv.accept()
        in_sock.settimeout(10.0)
        in_file = in_sock.makefile("r", encoding="utf-8")
        assert in_file.readline().rstrip("\n") == token
        group_pid = int(in_file.readline().rstrip("\n"))
        assert in_file.readline().rstrip("\n")
        assert in_file.readline().rstrip("\n")
        in_file.close()

        out_sock, _ = srv.accept()
        out_sock.settimeout(10.0)
        out_file = out_sock.makefile("r", encoding="utf-8")
        assert out_file.readline().rstrip("\n") == token
        out_file.close()

        fields = [target, str(len(args))] + args + ["0", target_cwd, mode]
        wire = b"\x00".join(f.encode("utf-8") for f in fields) + b"\x00"
        in_sock.sendall(wire)
        return proc, srv, in_sock, out_sock, group_pid
    except Exception:
        cleanup_worker(proc, in_sock, out_sock, srv)
        raise


mode_cmd = sys.argv[1]
bash_bin = sys.argv[2]
helper = sys.argv[3]
helper_dir = sys.argv[4]
target_cwd = sys.argv[5]

if mode_cmd == "live":
    hold_script = sys.argv[6]
    ready_file = sys.argv[7]
    go_file = sys.argv[8]
    helper_real = os.path.realpath(helper_dir)
    target_real = os.path.realpath(target_cwd)
    proc, srv, in_sock, out_sock, group_pid = run_worker(
        bash_bin,
        helper,
        "1" * 32,
        helper_dir,
        hold_script,
        [ready_file, go_file],
        target_cwd,
        "clean",
    )
    try:
        deadline = time.monotonic() + 10.0
        while not os.path.exists(ready_file):
            if time.monotonic() > deadline:
                raise RuntimeError("target did not become ready")
            time.sleep(0.05)
        with open(ready_file, "r", encoding="utf-8") as fh:
            target_pid = int(fh.readline().strip())
            reported_cwd = fh.readline().strip()
        assert reported_cwd == target_real, f"reported {reported_cwd} != {target_real}"
        helper_live = live_cwd(group_pid)
        target_live = live_cwd(target_pid)
        assert helper_live == helper_real, f"helper cwd {helper_live} != {helper_real}"
        assert target_live == target_real, f"target cwd {target_live} != {target_real}"
        with open(go_file, "w", encoding="utf-8") as fh:
            fh.write("go\n")
        in_sock.shutdown(socket.SHUT_WR)
        lines = read_lines_with_timeout(proc, timeout=10.0)
        assert "EXIT 0" in lines, f"expected EXIT 0 in {lines}"
    finally:
        cleanup_worker(proc, in_sock, out_sock, srv)
elif mode_cmd == "spawn_fail":
    target_bin = sys.argv[6]
    proc, srv, in_sock, out_sock, _group_pid = run_worker(
        bash_bin, helper, "2" * 32, helper_dir, target_bin, [], target_cwd, "clean"
    )
    try:
        lines = read_lines_with_timeout(proc, timeout=10.0)
        assert "SPAWN" in lines, f"expected SPAWN in {lines}"
        assert "EXIT 126" not in lines, f"unexpected EXIT 126 in {lines}"
    finally:
        cleanup_worker(proc, in_sock, out_sock, srv)
EOF
        ready_file="$tmp/live-cwd.ready"
        go_file="$tmp/live-cwd.go"
        "$check_python" "$driver_py" live "$BASH" "$helper" "$helper_dir" "$cwd_dir" \
            "$hold_script" "$ready_file" "$go_file" || exit 118

        if [[ $(id -u) -ne 0 ]]; then
            no_exec_dir="$tmp/no-search-dir"
            /bin/mkdir -p "$no_exec_dir"
            /bin/chmod 600 "$no_exec_dir"
            rc=0
            "$check_python" "$driver_py" spawn_fail "$BASH" "$helper" "$helper_dir" \
                "$no_exec_dir" "$gc_script" || rc=$?
            /bin/chmod 700 "$no_exec_dir"
            [[ $rc -eq 0 ]] || exit 119
        fi
    fi
) || fail "exec_target cwd and env_mode checks failed (rc=$?)"

printf 'Unix helper locking, cursor, controller and env checks passed.\n'
