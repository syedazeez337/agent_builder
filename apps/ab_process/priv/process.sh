#!/usr/bin/env bash
# Bash 3.2 supports a separate process group via noninteractive monitor mode.

AB_PROCESS_SCRIPT=${BASH_SOURCE[0]}
ps_bin=/bin/ps
linux_boot_id=
if [[ -r /proc/sys/kernel/random/boot_id ]]; then
    IFS= read -r linux_boot_id < /proc/sys/kernel/random/boot_id || linux_boot_id=
fi
reap_lock_path=
reap_lock_mode=
reap_lock_held=
reap_lock_seq=0
reap_flock_init=0
reap_flock_bin=
sweep_cursor=
lease_cursor_sessions=()
lease_cursor_names=()

valid_id() { [[ $1 =~ ^[0-9a-f]{32}$ ]]; }
valid_pid() { [[ $1 =~ ^[1-9][0-9]{1,9}$ || $1 =~ ^[2-9]$ ]]; }

# On Bash 3.2 (macOS /bin/bash), BASHPID does not exist. Using exec inside
# command substitution replaces the substitution subshell with /bin/sh so its
# PPID is the live calling shell rather than an already-exited subshell.
fallback_shell_pid() {
    local _var=$1 _pid=
    _pid=$(exec /bin/sh -c 'printf "%s\n" "$PPID"' 2>/dev/null) || _pid=
    valid_pid "$_pid" || _pid=
    printf -v "$_var" '%s' "$_pid"
}

current_shell_pid_into() {
    if [[ -n ${BASHPID:-} ]]; then
        printf -v "$1" '%s' "$BASHPID"
    else
        fallback_shell_pid "$1"
    fi
}

find_tool() {
    local name=$1 candidate dir
    local -a path_dirs=()
    shift
    if [[ -n ${PATH:-} ]]; then
        local IFS=:
        read -ra path_dirs <<< "$PATH"
        for dir in "${path_dirs[@]}"; do
            [[ $dir == /* ]] || continue
            candidate="${dir%/}/$name"
            if [[ -f $candidate && -x $candidate ]]; then
                printf '%s\n' "$candidate"
                return 0
            fi
        done
    fi
    for candidate in "$@"; do
        if [[ $candidate == /* && -f $candidate && -x $candidate ]]; then
            printf '%s\n' "$candidate"
            return 0
        fi
    done
    return 1
}

proc_meta_into() {
    local pid=$1 stat line rest
    local -a fields
    pm_pp= pm_pg= pm_start= pm_state=
    if [[ -n $linux_boot_id ]]; then
        # On Linux, /proc/<pid>/stat is authoritative; never fall back to /bin/ps
        # for vanished PIDs because boot sweeps can inspect many dead leases.
        [[ -r /proc/$pid/stat ]] || return 1
        stat=
        IFS= read -r -d '' stat < "/proc/$pid/stat" || :
        [[ -n $stat && $stat == *") "* ]] || return 1
        # Field 22 is boot-relative. Comm in field 2 can contain spaces, parens or newlines.
        # After ") ": 0=state, 1=ppid, 2=pgrp, ..., 19=starttime.
        read -ra fields <<< "${stat##*) }"
        [[ ${fields[1]} =~ ^[0-9]+$ && ${fields[2]} =~ ^[0-9]+$ && ${fields[19]} =~ ^[0-9]+$ ]] || return 1
        pm_state=${fields[0]}
        pm_pp=${fields[1]}
        pm_pg=${fields[2]}
        pm_start="$linux_boot_id:${fields[19]}"
        return 0
    else
        line=$(TZ=UTC LC_ALL=C "$ps_bin" -p "$pid" -o stat=,ppid=,pgid=,lstart= 2>/dev/null) || return 1
        read -r pm_state pm_pp pm_pg rest <<< "$line"
        [[ -n $pm_state && $pm_pp =~ ^[0-9]+$ && $pm_pg =~ ^[0-9]+$ && -n $rest ]] || return 1
        pm_start=$rest
        return 0
    fi
}

proc_meta() {
    local pm_pp pm_pg pm_start pm_state
    proc_meta_into "$1" || return 1
    printf '%s %s %s\n' "$pm_pp" "$pm_pg" "$pm_start"
}

start_time() {
    local pm_pp pm_pg pm_start pm_state
    proc_meta_into "$1" || return 1
    [[ -n $pm_start ]] || return 1
    printf '%s\n' "$pm_start"
}

proc_cmd() {
    local pid=$1 part= out= comm=
    if [[ -n $linux_boot_id && $ps_bin == /bin/ps ]]; then
        [[ -r /proc/$pid/cmdline ]] || return 1
        while IFS= read -r -d '' part; do
            if [[ -n $out ]]; then
                out+=" $part"
            else
                out=$part
            fi
        done < "/proc/$pid/cmdline" 2>/dev/null || :
        if [[ -n $part ]]; then
            if [[ -n $out ]]; then
                out+=" $part"
            else
                out=$part
            fi
        fi
        if [[ -z $out && -r /proc/$pid/comm ]]; then
            IFS= read -r comm < "/proc/$pid/comm" 2>/dev/null || comm=
            [[ -n $comm ]] && out="[$comm]"
        fi
        out=${out//$'\n'/ }
        [[ -n $out ]] || return 1
        printf '%s\n' "$out"
        return 0
    fi
    LC_ALL=C "$ps_bin" -ww -p "$pid" -o command= 2>/dev/null
}

proc_pgid() {
    local pid=$1 pm_pp pm_pg pm_start pm_state
    if [[ -n $linux_boot_id && $ps_bin == /bin/ps ]]; then
        proc_meta_into "$pid" || return 1
        printf '%s\n' "$pm_pg"
        return 0
    fi
    LC_ALL=C "$ps_bin" -p "$pid" -o pgid= 2>/dev/null
}

proc_stat() {
    local pid=$1 pm_pp pm_pg pm_start pm_state
    if [[ -n $linux_boot_id && $ps_bin == /bin/ps ]]; then
        proc_meta_into "$pid" || return 1
        printf '%s\n' "$pm_state"
        return 0
    fi
    LC_ALL=C "$ps_bin" -p "$pid" -o stat= 2>/dev/null
}

proc_list_pgid_stat() {
    local stat_file pid pm_pp pm_pg pm_start pm_state
    if [[ -n $linux_boot_id && $ps_bin == /bin/ps ]]; then
        for stat_file in /proc/[0-9]*/stat; do
            pid=${stat_file#/proc/}
            pid=${pid%/stat}
            valid_pid "$pid" || continue
            proc_meta_into "$pid" 2>/dev/null || continue
            printf '%s %s\n' "$pm_pg" "$pm_state"
        done
        return 0
    fi
    LC_ALL=C "$ps_bin" -axo pgid=,stat=
}

proc_list_all() {
    local stat_file pid pm_pp pm_pg pm_start pm_state
    if [[ -n $linux_boot_id && $ps_bin == /bin/ps ]]; then
        for stat_file in /proc/[0-9]*/stat; do
            pid=${stat_file#/proc/}
            pid=${pid%/stat}
            valid_pid "$pid" || continue
            proc_meta_into "$pid" 2>/dev/null || continue
            printf '%s %s %s %s\n' "$pid" "$pm_pp" "$pm_pg" "$pm_state"
        done
        return 0
    fi
    LC_ALL=C "$ps_bin" -axo pid=,ppid=,pgid=,stat= 2>/dev/null
}

identity() {
    local pid=$1 start command
    start=$(start_time "$pid") || return 1
    command=$(proc_cmd "$pid") || return 1
    [[ -n $start && -n $command && $command != *$'\n'* ]] || return 1
    printf '%s\n%s\n%s\n' "$pid" "$start" "$command"
}

read_lease() {
    local file=$1 extra=
    lease_pid= lease_start= lease_cmd=
    [[ -f $file && ! -L $file ]] || return 1
    {
        IFS= read -r lease_pid &&
        IFS= read -r lease_start &&
        IFS= read -r lease_cmd || return 1
        if IFS= read -r extra || [[ -n $extra ]]; then
            return 1
        fi
    } < "$file"
    valid_pid "$lease_pid" && [[ -n $lease_start && -n $lease_cmd ]]
}

matches_parts() {
    local pid=$1 expected_start=$2 expected_cmd=$3
    local pm_pp pm_pg pm_start pm_state command
    valid_pid "$pid" || return 1
    if [[ -z $linux_boot_id ]]; then
        kill -0 "$pid" 2>/dev/null || return 1
    fi
    proc_meta_into "$pid" || return 1
    [[ $pm_start == "$expected_start" ]] || return 1
    command=$(proc_cmd "$pid") || return 1
    [[ -n $command && $command != *$'\n'* && $command == "$expected_cmd" ]]
}

matches() {
    local lease_pid lease_start lease_cmd
    read_lease "$1" || return 1
    matches_parts "$lease_pid" "$lease_start" "$lease_cmd"
}

# Returns: 0 = owner positively alive, 1 = owner positively gone/reused, 2 = unknown.
# A failed identity lookup (ps error, unreadable output, or transient read error)
# must never be treated as proof that another live node's guardian died.
owner_status() {
    local file=$1 lease_pid lease_start lease_cmd
    local pm_pp pm_pg pm_start pm_state command ps_rc
    read_lease "$file" || return 2
    if ! kill -0 "$lease_pid" 2>/dev/null; then
        return 1
    fi
    if ! proc_meta_into "$lease_pid"; then
        return 2
    fi
    [[ $pm_state != Z* ]] || return 1
    [[ $pm_start == "$lease_start" ]] || return 1
    ps_rc=0
    command=$(proc_cmd "$lease_pid") || ps_rc=$?
    (( ps_rc == 0 )) && [[ -n $command && $command != *$'\n'* ]] || return 2
    [[ $command == "$lease_cmd" ]] && return 0
    return 1
}

lock_holder_status() {
    # Returns: 0 = alive or indeterminate, 1 = definitely dead/stale, 2 = lock gone.
    local lock=$1 lease_pid lease_start lease_cmd pm_pp pm_pg pm_start pm_state cur_st st
    [[ -e $lock ]] || return 2
    if ! read_lease "$lock"; then
        [[ -e $lock ]] || return 2
        return 1
    fi
    if [[ -n $linux_boot_id ]]; then
        [[ -r /proc/$lease_pid/stat ]] || return 1
        if proc_meta_into "$lease_pid"; then
            [[ $pm_state != Z* && $pm_start == "$lease_start" ]] || return 1
        fi
        return 0
    else
        kill -0 "$lease_pid" 2>/dev/null || return 1
        cur_st=$(start_time "$lease_pid" 2>/dev/null || :)
        if [[ -n $cur_st && $cur_st != "$lease_start" ]]; then
            return 1
        fi
        st=$(proc_stat "$lease_pid" || :)
        [[ ${st// /} != Z* ]] || return 1
        return 0
    fi
}

release_reap_lock() {
    local lock=$reap_lock_path mode=$reap_lock_mode held=$reap_lock_held
    reap_lock_path=
    reap_lock_mode=
    reap_lock_held=
    if [[ $mode == flock ]]; then
        if [[ -n $lock && -e $lock && $lock -ef /proc/self/fd/6 ]]; then
            /bin/rm -f -- "$lock" 2>/dev/null || :
        fi
        { exec 6>&-; } 2>/dev/null || :
    elif [[ $mode == bakery ]]; then
        [[ -n $held ]] && /bin/rm -f -- "$held" 2>/dev/null || :
    fi
}

ticket_precedes() {
    local o_num=$1 o_tok=$2 m_num=$3 m_tok=$4
    local o1 o2 o3 o4 m1 m2 m3 m4
    (( 10#$o_num < m_num )) && return 0
    (( 10#$o_num > m_num )) && return 1
    IFS=- read -r o1 o2 o3 o4 <<< "$o_tok"
    IFS=- read -r m1 m2 m3 m4 <<< "$m_tok"
    [[ $o1 =~ ^[0-9]+$ && $o2 =~ ^[0-9]+$ && $o3 =~ ^[0-9]+$ && $o4 =~ ^[0-9]+$ ]] || return 1
    (( 10#$o1 != 10#$m1 )) && { (( 10#$o1 < 10#$m1 )); return $?; }
    (( 10#$o2 != 10#$m2 )) && { (( 10#$o2 < 10#$m2 )); return $?; }
    (( 10#$o3 != 10#$m3 )) && { (( 10#$o3 < 10#$m3 )); return $?; }
    (( 10#$o4 < 10#$m4 ))
}

# Serialize concurrent reapers (outer helper, live guardian REAP, shutdown
# sweep, boot reaper) on the same lease so one reaper cannot kill and recycle
# a PID while another reaper is between start_time verification and SIGKILL.
acquire_reap_lock() {
    local lease=$1 limit_sec=${2:-0}
    local dir lock attempts=0 max_attempts=0
    local old_umask self_pid my_id tok prefix stage choosing ticket
    local max_num=0 my_num num_str f num_part tok_part other_tok rc waiting
    local -a choosing_snap=() remaining_choosing=()
    [[ -n $lease ]] || return 0
    dir=${lease%/*}
    [[ -d $dir && ! -L $dir ]] || return 1
    lock="$lease.lock"
    if (( limit_sec > 0 )); then
        max_attempts=$((limit_sec * 20))
    fi

    if (( ! reap_flock_init )); then
        reap_flock_bin=$(find_tool flock /usr/bin/flock /bin/flock || :)
        reap_flock_init=1
    fi

    if [[ -n $reap_flock_bin && -d /proc/self/fd ]]; then
        old_umask=$(umask)
        umask 077
        while :; do
            if boot_expired || (( max_attempts > 0 && attempts >= max_attempts )); then
                umask "$old_umask"
                return 1
            fi
            if [[ ! -d $dir || -L $dir || -L $lock ]]; then
                umask "$old_umask"
                return 1
            fi
            # Scope stderr suppression to the group so exec does not permanently
            # redirect fd 2 of the calling shell to /dev/null.
            if { exec 6>>"$lock"; } 2>/dev/null; then
                if "$reap_flock_bin" -n 6 2>/dev/null; then
                    if [[ -e $lock && ! -L $lock && $lock -ef /proc/self/fd/6 ]]; then
                        umask "$old_umask"
                        reap_lock_path=$lock
                        reap_lock_mode=flock
                        reap_lock_held=
                        return 0
                    fi
                fi
                { exec 6>&-; } 2>/dev/null || :
            fi
            /bin/sleep 0.05 2>/dev/null || :
            attempts=$((attempts + 1))
        done
    else
        # Lamport bakery lock using unique per-participant immutable files.
        # Stale cleanup only unlinks the dead participant's unique filename, so a
        # paused breaker can never unlink a live reaper's lock.
        if boot_expired || [[ ! -d $dir || -L $dir ]]; then
            return 1
        fi
        current_shell_pid_into self_pid
        [[ -n $self_pid ]] || return 1
        my_id=$(identity "$self_pid") || return 1
        reap_lock_seq=$(( ${reap_lock_seq:-0} + 1 ))
        tok="${self_pid}-${reap_lock_seq}-${RANDOM}-${RANDOM}"
        prefix="$dir/.ab-lock-${lease##*/}"
        stage="${prefix}.s.${tok}"
        choosing="${prefix}.c.${tok}"

        if ! (umask 077; set -C; printf '%s\n' "$my_id" > "$stage") 2>/dev/null ||
            ! /bin/mv -f -- "$stage" "$choosing" 2>/dev/null; then
            /bin/rm -f -- "$stage" "$choosing" 2>/dev/null || :
            return 1
        fi

        max_num=0
        for f in "${prefix}.t."*; do
            [[ -f $f && ! -L $f ]] || continue
            tok_part=${f#"${prefix}.t."}
            num_part=${tok_part%%.*}
            if [[ $num_part =~ ^[0-9]{1,10}$ ]] && (( 10#$num_part > max_num )); then
                max_num=$((10#$num_part))
            fi
        done
        my_num=$((max_num + 1))
        printf -v num_str '%010d' "$my_num"
        ticket="${prefix}.t.${num_str}.${tok}"

        if ! (umask 077; set -C; printf '%s\n' "$my_id" > "$stage") 2>/dev/null ||
            ! /bin/mv -f -- "$stage" "$ticket" 2>/dev/null; then
            /bin/rm -f -- "$stage" "$choosing" "$ticket" 2>/dev/null || :
            return 1
        fi
        /bin/rm -f -- "$choosing" 2>/dev/null || :

        choosing_snap=()
        for f in "${prefix}.c."*; do
            [[ -f $f && ! -L $f && $f != "$choosing" ]] || continue
            choosing_snap+=("$f")
        done

        while (( ${#choosing_snap[@]} > 0 )); do
            if boot_expired || (( max_attempts > 0 && attempts >= max_attempts )) ||
                [[ ! -d $dir || -L $dir ]]; then
                /bin/rm -f -- "$ticket" 2>/dev/null || :
                return 1
            fi
            remaining_choosing=()
            for f in "${choosing_snap[@]}"; do
                rc=0
                lock_holder_status "$f" || rc=$?
                if (( rc == 1 )); then
                    /bin/rm -f -- "$f" 2>/dev/null || :
                elif (( rc == 0 )); then
                    remaining_choosing+=("$f")
                fi
            done
            if (( ${#remaining_choosing[@]} > 0 )); then
                choosing_snap=("${remaining_choosing[@]}")
                /bin/sleep 0.05 2>/dev/null || :
                attempts=$((attempts + 1))
            else
                choosing_snap=()
            fi
        done

        while :; do
            if boot_expired || (( max_attempts > 0 && attempts >= max_attempts )) ||
                [[ ! -d $dir || -L $dir ]]; then
                /bin/rm -f -- "$ticket" 2>/dev/null || :
                return 1
            fi
            waiting=0
            for f in "${prefix}.t."*; do
                [[ -f $f && ! -L $f && $f != "$ticket" ]] || continue
                tok_part=${f#"${prefix}.t."}
                num_part=${tok_part%%.*}
                other_tok=${tok_part#*.}
                [[ $num_part =~ ^[0-9]{10}$ && $other_tok != "$tok_part" ]] || continue
                if ticket_precedes "$num_part" "$other_tok" "$my_num" "$tok"; then
                    rc=0
                    lock_holder_status "$f" || rc=$?
                    if (( rc == 1 )); then
                        /bin/rm -f -- "$f" 2>/dev/null || :
                    elif (( rc == 0 )); then
                        waiting=1
                    fi
                fi
            done
            if (( ! waiting )); then
                reap_lock_path=$ticket
                reap_lock_mode=bakery
                reap_lock_held=$ticket
                return 0
            fi
            /bin/sleep 0.05 2>/dev/null || :
            attempts=$((attempts + 1))
        done
    fi
}

get_lease_cursor() {
    local session=$1 idx
    lease_cursor_val=
    for ((idx = 0; idx < ${#lease_cursor_sessions[@]}; idx++)); do
        if [[ ${lease_cursor_sessions[idx]} == "$session" ]]; then
            lease_cursor_val=${lease_cursor_names[idx]}
            return 0
        fi
    done
    return 1
}

set_lease_cursor() {
    local session=$1 name=$2 idx
    for ((idx = 0; idx < ${#lease_cursor_sessions[@]}; idx++)); do
        if [[ ${lease_cursor_sessions[idx]} == "$session" ]]; then
            lease_cursor_names[idx]=$name
            return 0
        fi
    done
    lease_cursor_sessions+=("$session")
    lease_cursor_names+=("$name")
}

clear_lease_cursor() {
    local session=$1 idx
    local -a next_s=() next_n=()
    for ((idx = 0; idx < ${#lease_cursor_sessions[@]}; idx++)); do
        if [[ ${lease_cursor_sessions[idx]} != "$session" ]]; then
            next_s+=("${lease_cursor_sessions[idx]}")
            next_n+=("${lease_cursor_names[idx]}")
        fi
    done
    if (( ${#next_s[@]} > 0 )); then
        lease_cursor_sessions=("${next_s[@]}")
        lease_cursor_names=("${next_n[@]}")
    else
        lease_cursor_sessions=()
        lease_cursor_names=()
    fi
}

prune_lease_cursors() {
    local idx
    local -a next_s=() next_n=()
    for ((idx = 0; idx < ${#lease_cursor_sessions[@]}; idx++)); do
        if [[ -d ${lease_cursor_sessions[idx]} ]]; then
            next_s+=("${lease_cursor_sessions[idx]}")
            next_n+=("${lease_cursor_names[idx]}")
        fi
    done
    if (( ${#next_s[@]} > 0 )); then
        lease_cursor_sessions=("${next_s[@]}")
        lease_cursor_names=("${next_n[@]}")
    else
        lease_cursor_sessions=()
        lease_cursor_names=()
    fi
}

valid_receipt() {
    local file=$1 line= extra= bytes
    [[ -f $file && ! -L $file ]] || return 1
    {
        # Pure Bash check rejects truncated/malformed receipts with zero subprocesses.
        IFS= read -r -n 33 line || return 1
        [[ ${#line} -le 31 && $line =~ ^(clean|spawn_failed|not_launched|exit\ [0-9]+)$ ]] || return 1
        if IFS= read -r -n 1 extra || [[ -n $extra ]]; then
            return 1
        fi
    } < "$file"
    # Verify exact byte count only on candidate-valid receipts to reject embedded/trailing NULs.
    bytes=$(/usr/bin/wc -c < "$file") || return 1
    bytes=${bytes// /}
    [[ $bytes =~ ^[0-9]+$ && $bytes -eq $(( ${#line} + 1 )) ]]
}

group_present() {
    local wanted=$1 listing pgid status
    kill -0 -- "-$wanted" 2>/dev/null || return 1
    # A zombie can retain the group number after every member has stopped.
    listing=$(proc_list_pgid_stat) || return 0
    while read -r pgid status; do
        if [[ $pgid == "$wanted" && $status != Z* ]]; then return 0; fi
    done <<< "$listing"
    return 1
}

boot_start_timer() {
    local limit=$1 up _
    boot_deadline_active=0
    boot_deadline=0
    boot_limit_sec=$limit
    boot_elapsed=0
    boot_last_sec=$SECONDS
    (( limit > 0 )) || return 0
    boot_deadline_active=1
    if [[ -r /proc/uptime ]]; then
        if IFS=' .' read -r up _ < /proc/uptime && [[ $up =~ ^[0-9]+$ ]]; then
            boot_deadline=$((up + limit))
        fi
    fi
}

boot_expired() {
    (( ${boot_deadline_active:-0} )) || return 1
    local now _ delta
    if [[ -r /proc/uptime ]] && (( ${boot_deadline:-0} > 0 )); then
        IFS=' .' read -r now _ < /proc/uptime || return 0
        [[ $now =~ ^[0-9]+$ ]] || return 0
        (( now >= boot_deadline ))
        return $?
    fi
    now=$SECONDS
    if (( now < boot_last_sec )); then
        # Wall clock stepped backward on systems without /proc/uptime; advance
        # elapsed time instead of extending the boot deadline.
        boot_last_sec=$now
        boot_elapsed=$((boot_elapsed + 1))
    else
        delta=$((now - boot_last_sec))
        boot_elapsed=$((boot_elapsed + delta))
        boot_last_sec=$now
    fi
    (( boot_elapsed >= boot_limit_sec ))
}

resume_frozen_tree() {
    local root=$1 root_start=$2 idx p cur_st
    for ((idx = 0; idx < ${#live_pids[@]}; idx++)); do
        p=${live_pids[idx]}
        cur_st=$(start_time "$p" 2>/dev/null || :)
        # Resume unless start_time proves the PID was reused by a different process;
        # SIGCONT on an unstopped process is harmless, whereas skipping it on lookup
        # failure leaves a frozen descendant suspended.
        if [[ -z $cur_st || $cur_st == "${live_starts[idx]}" ]]; then
            kill -CONT "$p" 2>/dev/null || :
        fi
    done
    kill -CONT -- "-$root" 2>/dev/null || :
    cur_st=$(start_time "$root" 2>/dev/null || :)
    if [[ -z $root_start || -z $cur_st || $cur_st == "$root_start" ]]; then
        kill -CONT "$root" 2>/dev/null || :
    fi
}

# Returns: 0 = verified descendant, 1 = not a verified descendant,
#          2 = unknown (start_time lookup failed for a live root or tracked parent).
ancestry_verified() {
    local pp=$1 pg=$2 root=$3 root_start=$4 k cur_st
    [[ -n $root_start ]] || return 1
    # Never accept PGID or PPID membership unless the verified original leader
    # still holds the PID/PGID (guards against concurrent reaper PGID reuse).
    cur_st=$(start_time "$root" 2>/dev/null || :)
    if [[ -z $cur_st ]]; then
        if kill -0 "$root" 2>/dev/null; then
            return 2
        fi
        return 1
    fi
    [[ $cur_st == "$root_start" ]] || return 1
    if [[ $pg == "$root" || $pp == "$root" ]]; then
        return 0
    fi
    for ((k = 0; k < ${#live_pids[@]}; k++)); do
        if [[ ${live_pids[k]} == "$pp" ]]; then
            cur_st=$(start_time "$pp" 2>/dev/null || :)
            if [[ -z $cur_st ]]; then
                if kill -0 "$pp" 2>/dev/null; then
                    return 2
                fi
                return 1
            fi
            [[ $cur_st == "${live_starts[k]}" ]] && return 0
            return 1
        fi
    done
    return 1
}

# Inspects a candidate descendant, verifies ancestry against currently frozen
# processes before and after SIGSTOP so PID reuse cannot hit an unrelated target.
# Returns: 0 = added to live_pids, 1 = skipped (gone or reused), 2 = live identity error.
freeze_verified_descendant() {
    local p=$1 root=$2 root_start=$3
    local meta meta2 m_pp m_pg st m_pp2 m_pg2 st2 av_rc

    meta=$(proc_meta "$p" 2>/dev/null || :)
    if [[ -z $meta ]]; then
        if kill -0 "$p" 2>/dev/null; then
            return 2
        fi
        return 1
    fi
    read -r m_pp m_pg st <<< "$meta"
    av_rc=0
    ancestry_verified "$m_pp" "$m_pg" "$root" "$root_start" || av_rc=$?
    if (( av_rc == 2 )); then
        return 2
    elif (( av_rc != 0 )); then
        return 1
    fi

    kill -STOP "$p" 2>/dev/null || :

    meta2=$(proc_meta "$p" 2>/dev/null || :)
    if [[ -z $meta2 ]]; then
        if kill -0 "$p" 2>/dev/null; then
            kill -CONT "$p" 2>/dev/null || :
            return 2
        fi
        return 1
    fi
    read -r m_pp2 m_pg2 st2 <<< "$meta2"
    if [[ $st2 == "$st" ]]; then
        av_rc=0
        ancestry_verified "$m_pp2" "$m_pg2" "$root" "$root_start" || av_rc=$?
        if (( av_rc == 0 )); then
            live_pids+=("$p")
            live_starts+=("$st")
            return 0
        elif (( av_rc == 2 )); then
            kill -CONT "$p" 2>/dev/null || :
            return 2
        fi
    fi

    # Always resume $p on post-STOP mismatch (including PID reuse where st2 != st)
    # so we never leave an unrelated replacement process suspended.
    kill -CONT "$p" 2>/dev/null || :
    return 1
}

freeze_and_kill_tree() {
    local root=$1 lease=${2:-} expected_start=${3:-}
    local IFS=$' \t\n'
    local tracked=" $root " my_pgid listing root_start= cur_st= ps_ok
    local round max_rounds=20 i j count p pp pg stat_val changed found retry rc
    local unknown_descendant=0 unknown_retries=0
    local -a pids ppids pgids stats live_pids live_starts next_pids next_starts
    local idx matched alive_descendants

    valid_pid "$root" || return 1
    (( root != $$ )) || return 1
    my_pgid=$(proc_pgid "$$") || return 1
    my_pgid=${my_pgid// /}
    [[ -n $my_pgid && $my_pgid != "$root" ]] || return 1

    # Freeze the entire process group atomically first so the leader and
    # same-group targets cannot fork or reparent while we walk descendants.
    if [[ -n $lease ]]; then
        kill -STOP "$root" 2>/dev/null || :
        if ! matches "$lease"; then
            kill -CONT "$root" 2>/dev/null || :
            return 1
        fi
        root_start=$(start_time "$root") || { kill -CONT "$root" 2>/dev/null || :; return 1; }
        kill -STOP -- "-$root" 2>/dev/null || :
        # Re-verify after stopping -$root in case a concurrent reaper killed $root
        # and the OS reused the PGID before SIGSTOP landed.
        if [[ $(start_time "$root" 2>/dev/null || :) != "$root_start" ]] || ! matches "$lease"; then
            kill -CONT -- "-$root" 2>/dev/null || :
            kill -CONT "$root" 2>/dev/null || :
            return 1
        fi
    else
        # Require a verified start_time before signalling -$root so an already
        # reaped group leader cannot target a reused process group.
        [[ -n $expected_start ]] || return 1
        root_start=$(start_time "$root" 2>/dev/null || :)
        [[ $root_start == "$expected_start" ]] || return 1
        kill -STOP "$root" 2>/dev/null || :
        if [[ $(start_time "$root" 2>/dev/null || :) != "$expected_start" ]]; then
            kill -CONT "$root" 2>/dev/null || :
            return 1
        fi
        kill -STOP -- "-$root" 2>/dev/null || :
        if [[ $(start_time "$root" 2>/dev/null || :) != "$expected_start" ]]; then
            kill -CONT -- "-$root" 2>/dev/null || :
            kill -CONT "$root" 2>/dev/null || :
            return 1
        fi
    fi

    live_pids=()
    live_starts=()

    for ((round = 0; round < max_rounds; round++)); do
        if boot_expired; then
            resume_frozen_tree "$root" "$root_start"
            return 1
        fi
        listing=
        ps_ok=0
        for ((retry = 0; retry < 3; retry++)); do
            if listing=$(proc_list_all) && [[ -n $listing ]]; then
                ps_ok=1
                break
            fi
            /bin/sleep 0.05 2>/dev/null || :
        done
        if (( ! ps_ok )); then
            resume_frozen_tree "$root" "$root_start"
            return 1
        fi

        pids=(); ppids=(); pgids=(); stats=()
        count=0
        while read -r p pp pg stat_val; do
            [[ -z $p || -z $pp || -z $pg || -z $stat_val ]] && continue
            [[ $p == *[!0-9]* || $pp == *[!0-9]* || $pg == *[!0-9]* ]] && continue
            pids[count]=$p
            ppids[count]=$pp
            pgids[count]=$pg
            stats[count]=$stat_val
            count=$((count + 1))
        done <<< "$listing"

        found=0
        unknown_descendant=0
        changed=1
        while (( changed )); do
            changed=0
            for ((i = 0; i < count; i++)); do
                if boot_expired; then
                    resume_frozen_tree "$root" "$root_start"
                    return 1
                fi
                p=${pids[i]}
                (( p > 1 && p != $$ && p != root )) || continue
                [[ $tracked != *" $p "* ]] || continue
                [[ ${stats[i]} != Z* ]] || continue
                pp=${ppids[i]}
                pg=${pgids[i]}
                if [[ $pg == "$root" || $tracked == *" $pp "* ]]; then
                    rc=0
                    freeze_verified_descendant "$p" "$root" "$root_start" || rc=$?
                    if (( rc == 0 )); then
                        tracked="$tracked$p "
                        changed=1
                        found=1
                    elif (( rc == 2 )); then
                        unknown_descendant=1
                    fi
                fi
            done
        done
        if (( unknown_descendant )); then
            if (( unknown_retries >= 3 )) || boot_expired; then
                resume_frozen_tree "$root" "$root_start"
                return 1
            fi
            unknown_retries=$((unknown_retries + 1))
            /bin/sleep 0.05 2>/dev/null || :
            continue
        fi
        unknown_retries=0
        (( found )) || break
    done
    if (( unknown_descendant )); then
        resume_frozen_tree "$root" "$root_start"
        return 1
    fi

    # Kill all descendants leaves-first while $root stays frozen as the boot-reaper anchor.
    for ((i = ${#live_pids[@]} - 1; i >= 0; i--)); do
        p=${live_pids[i]}
        cur_st=$(start_time "$p" 2>/dev/null || :)
        if [[ $cur_st == "${live_starts[i]}" ]]; then
            kill -KILL "$p" 2>/dev/null || :
        elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
            resume_frozen_tree "$root" "$root_start"
            return 1
        fi
    done

    for ((round = 0; round < 40; round++)); do
        if boot_expired; then
            resume_frozen_tree "$root" "$root_start"
            return 1
        fi
        listing=
        ps_ok=0
        for ((retry = 0; retry < 3; retry++)); do
            if listing=$(proc_list_all) && [[ -n $listing ]]; then
                ps_ok=1
                break
            fi
            /bin/sleep 0.05 2>/dev/null || :
        done
        if (( ! ps_ok )); then
            resume_frozen_tree "$root" "$root_start"
            return 1
        fi
        pids=(); ppids=(); pgids=(); stats=()
        count=0
        while read -r p pp pg stat_val; do
            [[ -z $p || -z $pp || -z $pg || -z $stat_val ]] && continue
            [[ $p == *[!0-9]* || $pp == *[!0-9]* || $pg == *[!0-9]* ]] && continue
            pids[count]=$p
            ppids[count]=$pp
            pgids[count]=$pg
            stats[count]=$stat_val
            count=$((count + 1))
        done <<< "$listing"

        # Discover any late descendant still attached to $root or a verified live descendant.
        changed=1
        while (( changed )); do
            changed=0
            for ((i = 0; i < count; i++)); do
                p=${pids[i]}
                (( p > 1 && p != $$ && p != root )) || continue
                [[ ${stats[i]} != Z* ]] || continue
                matched=0
                for ((j = 0; j < ${#live_pids[@]}; j++)); do
                    if [[ ${live_pids[j]} == "$p" ]]; then
                        matched=1
                        break
                    fi
                done
                (( matched )) && continue
                pp=${ppids[i]}
                pg=${pgids[i]}
                if [[ $pg == "$root" || $pp == "$root" ]]; then
                    matched=1
                else
                    for ((j = 0; j < ${#live_pids[@]}; j++)); do
                        if [[ ${live_pids[j]} == "$pp" ]]; then
                            matched=1
                            break
                        fi
                    done
                fi
                if (( matched )); then
                    freeze_verified_descendant "$p" "$root" "$root_start"
                    rc=$?
                    if (( rc == 0 )); then
                        changed=1
                    elif (( rc == 2 )); then
                        resume_frozen_tree "$root" "$root_start"
                        return 1
                    fi
                fi
            done
        done

        # Verify surviving descendants using their recorded start time to prevent PID-reuse kills.
        next_pids=()
        next_starts=()
        for ((j = 0; j < ${#live_pids[@]}; j++)); do
            p=${live_pids[j]}
            idx=-1
            for ((i = 0; i < count; i++)); do
                if [[ ${pids[i]} == "$p" ]]; then
                    idx=$i
                    break
                fi
            done
            (( idx >= 0 )) || continue
            [[ ${stats[idx]} != Z* ]] || continue
            cur_st=$(start_time "$p" 2>/dev/null || :)
            if [[ $cur_st == "${live_starts[j]}" ]]; then
                next_pids+=("$p")
                next_starts+=("${live_starts[j]}")
            elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
                # A live tracked descendant whose identity lookup failed must not be dropped.
                resume_frozen_tree "$root" "$root_start"
                return 1
            fi
        done

        live_pids=("${next_pids[@]}")
        live_starts=("${next_starts[@]}")

        if (( ${#live_pids[@]} == 0 )); then
            break
        fi

        for ((j = ${#live_pids[@]} - 1; j >= 0; j--)); do
            p=${live_pids[j]}
            cur_st=$(start_time "$p" 2>/dev/null || :)
            if [[ $cur_st == "${live_starts[j]}" ]]; then
                kill -KILL "$p" 2>/dev/null || :
            elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
                resume_frozen_tree "$root" "$root_start"
                return 1
            fi
        done
        /bin/sleep 0.05 2>/dev/null || :
    done

    if (( ${#live_pids[@]} > 0 )); then
        resume_frozen_tree "$root" "$root_start"
        return 1
    fi

    # Every non-leader group member and descendant was frozen and confirmed gone
    # while $root held the PGID. Kill only the verified leader PID and never
    # signal -$root after $root can be reaped and its PGID reused.
    cur_st=$(start_time "$root" 2>/dev/null || :)
    if [[ -n $root_start && $cur_st == "$root_start" ]]; then
        kill -KILL "$root" 2>/dev/null || :
    elif [[ -z $cur_st ]] && kill -0 "$root" 2>/dev/null; then
        resume_frozen_tree "$root" "$root_start"
        return 1
    fi

    for ((round = 0; round < 40; round++)); do
        if boot_expired; then
            return 1
        fi
        alive_descendants=0
        cur_st=$(start_time "$root" 2>/dev/null || :)
        if [[ -n $root_start && $cur_st == "$root_start" ]]; then
            listing=$(proc_stat "$root" || :)
            listing=${listing// /}
            if [[ -n $listing && $listing != Z* ]]; then
                alive_descendants=1
                kill -KILL "$root" 2>/dev/null || :
            fi
        elif [[ -z $cur_st ]] && kill -0 "$root" 2>/dev/null; then
            return 1
        fi
        (( alive_descendants == 0 )) && return 0
        /bin/sleep 0.05 2>/dev/null || :
    done

    return 1
}

resume_orphan_tree() {
    local root=$1 idx p cur_st any_anchor=0 pm_pp pm_pg pm_start pm_state
    for ((idx = 0; idx < ${#desc_pids[@]}; idx++)); do
        p=${desc_pids[idx]}
        cur_st=$(start_time "$p" 2>/dev/null || :)
        if [[ -z $cur_st || $cur_st == "${desc_starts[idx]}" ]]; then
            kill -CONT "$p" 2>/dev/null || :
        fi
    done
    for ((idx = 0; idx < ${#other_pids[@]}; idx++)); do
        p=${other_pids[idx]}
        cur_st=$(start_time "$p" 2>/dev/null || :)
        if [[ -z $cur_st || $cur_st == "${other_starts[idx]}" ]]; then
            kill -CONT "$p" 2>/dev/null || :
        fi
    done
    for ((idx = 0; idx < ${#anchor_pids[@]}; idx++)); do
        p=${anchor_pids[idx]}
        if proc_meta_into "$p" 2>/dev/null; then
            if [[ $pm_start == "${anchor_starts[idx]}" ]]; then
                [[ $pm_pg == "$root" ]] && any_anchor=1
                kill -CONT "$p" 2>/dev/null || :
            fi
        else
            any_anchor=1
            kill -CONT "$p" 2>/dev/null || :
        fi
    done
    if (( any_anchor )); then
        kill -CONT -- "-$root" 2>/dev/null || :
    fi
}

# Returns: 0 = verified descendant of orphaned group or recorded members,
#          1 = not verified, 2 = unknown (live lookup failed).
orphan_ancestry_verified() {
    local pp=$1 pg=$2 root=$3 k cur_st saw_unknown=0 pm_pp pm_pg pm_start pm_state
    if [[ $pg == "$root" ]] && (( ${#anchor_pids[@]} > 0 )); then
        for ((k = 0; k < ${#anchor_pids[@]}; k++)); do
            if proc_meta_into "${anchor_pids[k]}" 2>/dev/null; then
                if [[ $pm_state != Z* && $pm_start == "${anchor_starts[k]}" && $pm_pg == "$root" ]]; then
                    return 0
                fi
            elif kill -0 "${anchor_pids[k]}" 2>/dev/null; then
                saw_unknown=1
            fi
        done
        (( saw_unknown )) && return 2
    fi
    for ((k = 0; k < ${#anchor_pids[@]}; k++)); do
        if [[ ${anchor_pids[k]} == "$pp" ]]; then
            cur_st=$(start_time "$pp" 2>/dev/null || :)
            if [[ -z $cur_st ]]; then
                kill -0 "$pp" 2>/dev/null && return 2
                return 1
            fi
            [[ $cur_st == "${anchor_starts[k]}" ]] && return 0
            return 1
        fi
    done
    for ((k = 0; k < ${#other_pids[@]}; k++)); do
        if [[ ${other_pids[k]} == "$pp" ]]; then
            cur_st=$(start_time "$pp" 2>/dev/null || :)
            if [[ -z $cur_st ]]; then
                kill -0 "$pp" 2>/dev/null && return 2
                return 1
            fi
            [[ $cur_st == "${other_starts[k]}" ]] && return 0
            return 1
        fi
    done
    for ((k = 0; k < ${#desc_pids[@]}; k++)); do
        if [[ ${desc_pids[k]} == "$pp" ]]; then
            cur_st=$(start_time "$pp" 2>/dev/null || :)
            if [[ -z $cur_st ]]; then
                kill -0 "$pp" 2>/dev/null && return 2
                return 1
            fi
            [[ $cur_st == "${desc_starts[k]}" ]] && return 0
            return 1
        fi
    done
    return 1
}

freeze_verified_orphan_descendant() {
    local p=$1 root=$2
    local meta meta2 m_pp m_pg st m_pp2 m_pg2 st2 av_rc

    meta=$(proc_meta "$p" 2>/dev/null || :)
    if [[ -z $meta ]]; then
        kill -0 "$p" 2>/dev/null && return 2
        return 1
    fi
    read -r m_pp m_pg st <<< "$meta"
    av_rc=0
    orphan_ancestry_verified "$m_pp" "$m_pg" "$root" || av_rc=$?
    if (( av_rc == 2 )); then
        return 2
    elif (( av_rc != 0 )); then
        return 1
    fi

    kill -STOP "$p" 2>/dev/null || :

    meta2=$(proc_meta "$p" 2>/dev/null || :)
    if [[ -z $meta2 ]]; then
        if kill -0 "$p" 2>/dev/null; then
            kill -CONT "$p" 2>/dev/null || :
            return 2
        fi
        return 1
    fi
    read -r m_pp2 m_pg2 st2 <<< "$meta2"
    if [[ $st2 == "$st" ]]; then
        av_rc=0
        orphan_ancestry_verified "$m_pp2" "$m_pg2" "$root" || av_rc=$?
        if (( av_rc == 0 )); then
            desc_pids+=("$p")
            desc_starts+=("$st")
            return 0
        elif (( av_rc == 2 )); then
            kill -CONT "$p" 2>/dev/null || :
            return 2
        fi
    fi

    kill -CONT "$p" 2>/dev/null || :
    return 1
}

# Walks and kills a process group and its descendants after the group leader died,
# using verified recorded member identities (from memory and $lease.child) to pin
# PGID $root against reuse before discovering and signalling any group member.
freeze_and_kill_orphaned_group() {
    local root=$1 lease=${2:-}
    shift 2 2>/dev/null || shift $#
    local IFS=$' \t\n'
    local my_pgid tracked=" " listing cur_st= ps_ok
    local pm_pp pm_pg pm_start pm_state
    local round max_rounds=20 i j count p pp pg stat_val changed found retry rc
    local unknown_member=0 unknown_descendant=0 unknown_retries=0
    local arg m_pid m_start dup line_count=0 any_anchor=0 alive_anchors=0
    local -a cand_pids=() cand_starts=() anchor_pids=() anchor_starts=()
    local -a other_pids=() other_starts=() desc_pids=() desc_starts=()
    local -a pids=() ppids=() pgids=() stats=() next_pids=() next_starts=()
    local idx matched

    valid_pid "$root" || return 1
    (( root != $$ )) || return 1
    my_pgid=$(proc_pgid "$$") || return 1
    my_pgid=${my_pgid// /}
    [[ -n $my_pgid && $my_pgid != "$root" ]] || return 1

    for arg in "$@"; do
        IFS=' ' read -r m_pid m_start <<< "$arg"
        valid_pid "$m_pid" && [[ -n $m_start ]] && (( m_pid != $$ )) || continue
        dup=0
        for ((i = 0; i < ${#cand_pids[@]}; i++)); do
            if [[ ${cand_pids[i]} == "$m_pid" ]]; then
                dup=1
                break
            fi
        done
        if (( ! dup )); then
            cand_pids+=("$m_pid")
            cand_starts+=("$m_start")
        fi
    done

    if [[ -n $lease && -f $lease.child && ! -L $lease.child ]]; then
        while IFS=' ' read -r m_pid m_start && (( line_count < 64 )); do
            line_count=$((line_count + 1))
            valid_pid "$m_pid" && [[ -n $m_start ]] && (( m_pid != $$ )) || continue
            dup=0
            for ((i = 0; i < ${#cand_pids[@]}; i++)); do
                if [[ ${cand_pids[i]} == "$m_pid" ]]; then
                    dup=1
                    break
                fi
            done
            if (( ! dup )); then
                cand_pids+=("$m_pid")
                cand_starts+=("$m_start")
            fi
        done < "$lease.child"
    fi

    (( ${#cand_pids[@]} > 0 )) || return 1

    for ((i = 0; i < ${#cand_pids[@]}; i++)); do
        p=${cand_pids[i]}
        m_start=${cand_starts[i]}
        if ! proc_meta_into "$p" 2>/dev/null; then
            if kill -0 "$p" 2>/dev/null; then
                unknown_member=1
            fi
            continue
        fi
        [[ $pm_state != Z* && $pm_start == "$m_start" ]] || continue
        kill -STOP "$p" 2>/dev/null || :
        if ! proc_meta_into "$p" 2>/dev/null; then
            if kill -0 "$p" 2>/dev/null; then
                kill -CONT "$p" 2>/dev/null || :
                unknown_member=1
            fi
            continue
        fi
        if [[ $pm_state == Z* ]]; then
            continue
        elif [[ $pm_start != "$m_start" ]]; then
            kill -CONT "$p" 2>/dev/null || :
            continue
        fi
        tracked="$tracked$p "
        if [[ $pm_pg == "$root" ]]; then
            anchor_pids+=("$p")
            anchor_starts+=("$m_start")
        else
            other_pids+=("$p")
            other_starts+=("$m_start")
        fi
    done

    if (( unknown_member )); then
        resume_orphan_tree "$root"
        return 1
    fi

    if (( ${#anchor_pids[@]} == 0 && ${#other_pids[@]} == 0 )); then
        if group_present "$root"; then
            return 1
        fi
        return 0
    fi

    if (( ${#anchor_pids[@]} > 0 )); then
        kill -STOP -- "-$root" 2>/dev/null || :
        any_anchor=0
        for ((i = 0; i < ${#anchor_pids[@]}; i++)); do
            if proc_meta_into "${anchor_pids[i]}" 2>/dev/null &&
                [[ $pm_state != Z* && $pm_start == "${anchor_starts[i]}" && $pm_pg == "$root" ]]; then
                any_anchor=1
                break
            fi
        done
        if (( ! any_anchor )); then
            kill -CONT -- "-$root" 2>/dev/null || :
            resume_orphan_tree "$root"
            return 1
        fi
    fi

    for ((round = 0; round < max_rounds; round++)); do
        if boot_expired; then
            resume_orphan_tree "$root"
            return 1
        fi
        listing=
        ps_ok=0
        for ((retry = 0; retry < 3; retry++)); do
            if listing=$(proc_list_all) && [[ -n $listing ]]; then
                ps_ok=1
                break
            fi
            /bin/sleep 0.05 2>/dev/null || :
        done
        if (( ! ps_ok )); then
            resume_orphan_tree "$root"
            return 1
        fi

        pids=(); ppids=(); pgids=(); stats=()
        count=0
        while read -r p pp pg stat_val; do
            [[ -z $p || -z $pp || -z $pg || -z $stat_val ]] && continue
            [[ $p == *[!0-9]* || $pp == *[!0-9]* || $pg == *[!0-9]* ]] && continue
            pids[count]=$p
            ppids[count]=$pp
            pgids[count]=$pg
            stats[count]=$stat_val
            count=$((count + 1))
        done <<< "$listing"

        found=0
        unknown_descendant=0
        changed=1
        while (( changed )); do
            changed=0
            for ((i = 0; i < count; i++)); do
                if boot_expired; then
                    resume_orphan_tree "$root"
                    return 1
                fi
                p=${pids[i]}
                (( p > 1 && p != $$ && p != root )) || continue
                [[ $tracked != *" $p "* ]] || continue
                [[ ${stats[i]} != Z* ]] || continue
                pp=${ppids[i]}
                pg=${pgids[i]}
                if { (( ${#anchor_pids[@]} > 0 )) && [[ $pg == "$root" ]]; } || [[ $tracked == *" $pp "* ]]; then
                    rc=0
                    freeze_verified_orphan_descendant "$p" "$root" || rc=$?
                    if (( rc == 0 )); then
                        tracked="$tracked$p "
                        changed=1
                        found=1
                    elif (( rc == 2 )); then
                        unknown_descendant=1
                    fi
                fi
            done
        done
        if (( unknown_descendant )); then
            if (( unknown_retries >= 3 )) || boot_expired; then
                resume_orphan_tree "$root"
                return 1
            fi
            unknown_retries=$((unknown_retries + 1))
            /bin/sleep 0.05 2>/dev/null || :
            continue
        fi
        unknown_retries=0
        (( found )) || break
    done
    if (( unknown_descendant )); then
        resume_orphan_tree "$root"
        return 1
    fi

    for ((i = 0; i < ${#other_pids[@]}; i++)); do
        desc_pids+=("${other_pids[i]}")
        desc_starts+=("${other_starts[i]}")
    done
    other_pids=()
    other_starts=()

    for ((i = ${#desc_pids[@]} - 1; i >= 0; i--)); do
        p=${desc_pids[i]}
        cur_st=$(start_time "$p" 2>/dev/null || :)
        if [[ $cur_st == "${desc_starts[i]}" ]]; then
            kill -KILL "$p" 2>/dev/null || :
        elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
            resume_orphan_tree "$root"
            return 1
        fi
    done

    for ((round = 0; round < 40; round++)); do
        if boot_expired; then
            resume_orphan_tree "$root"
            return 1
        fi
        listing=
        ps_ok=0
        for ((retry = 0; retry < 3; retry++)); do
            if listing=$(proc_list_all) && [[ -n $listing ]]; then
                ps_ok=1
                break
            fi
            /bin/sleep 0.05 2>/dev/null || :
        done
        if (( ! ps_ok )); then
            resume_orphan_tree "$root"
            return 1
        fi
        pids=(); ppids=(); pgids=(); stats=()
        count=0
        while read -r p pp pg stat_val; do
            [[ -z $p || -z $pp || -z $pg || -z $stat_val ]] && continue
            [[ $p == *[!0-9]* || $pp == *[!0-9]* || $pg == *[!0-9]* ]] && continue
            pids[count]=$p
            ppids[count]=$pp
            pgids[count]=$pg
            stats[count]=$stat_val
            count=$((count + 1))
        done <<< "$listing"

        changed=1
        while (( changed )); do
            changed=0
            for ((i = 0; i < count; i++)); do
                p=${pids[i]}
                (( p > 1 && p != $$ && p != root )) || continue
                [[ ${stats[i]} != Z* ]] || continue
                matched=0
                for ((j = 0; j < ${#anchor_pids[@]}; j++)); do
                    if [[ ${anchor_pids[j]} == "$p" ]]; then
                        matched=1
                        break
                    fi
                done
                (( matched )) && continue
                for ((j = 0; j < ${#desc_pids[@]}; j++)); do
                    if [[ ${desc_pids[j]} == "$p" ]]; then
                        matched=1
                        break
                    fi
                done
                (( matched )) && continue
                pp=${ppids[i]}
                pg=${pgids[i]}
                if { (( ${#anchor_pids[@]} > 0 )) && [[ $pg == "$root" ]]; }; then
                    matched=1
                else
                    for ((j = 0; j < ${#anchor_pids[@]}; j++)); do
                        if [[ ${anchor_pids[j]} == "$pp" ]]; then
                            matched=1
                            break
                        fi
                    done
                    for ((j = 0; j < ${#desc_pids[@]}; j++)); do
                        if [[ ${desc_pids[j]} == "$pp" ]]; then
                            matched=1
                            break
                        fi
                    done
                fi
                if (( matched )); then
                    rc=0
                    freeze_verified_orphan_descendant "$p" "$root" || rc=$?
                    if (( rc == 0 )); then
                        changed=1
                    elif (( rc == 2 )); then
                        resume_orphan_tree "$root"
                        return 1
                    fi
                fi
            done
        done

        next_pids=()
        next_starts=()
        for ((j = 0; j < ${#desc_pids[@]}; j++)); do
            p=${desc_pids[j]}
            idx=-1
            for ((i = 0; i < count; i++)); do
                if [[ ${pids[i]} == "$p" ]]; then
                    idx=$i
                    break
                fi
            done
            (( idx >= 0 )) || continue
            [[ ${stats[idx]} != Z* ]] || continue
            cur_st=$(start_time "$p" 2>/dev/null || :)
            if [[ $cur_st == "${desc_starts[j]}" ]]; then
                next_pids+=("$p")
                next_starts+=("${desc_starts[j]}")
            elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
                resume_orphan_tree "$root"
                return 1
            fi
        done

        if (( ${#next_pids[@]} > 0 )); then
            desc_pids=("${next_pids[@]}")
            desc_starts=("${next_starts[@]}")
        else
            desc_pids=()
            desc_starts=()
        fi

        (( ${#desc_pids[@]} == 0 )) && break

        for ((j = ${#desc_pids[@]} - 1; j >= 0; j--)); do
            p=${desc_pids[j]}
            cur_st=$(start_time "$p" 2>/dev/null || :)
            if [[ $cur_st == "${desc_starts[j]}" ]]; then
                kill -KILL "$p" 2>/dev/null || :
            elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
                resume_orphan_tree "$root"
                return 1
            fi
        done
        /bin/sleep 0.05 2>/dev/null || :
    done

    if (( ${#desc_pids[@]} > 0 )); then
        resume_orphan_tree "$root"
        return 1
    fi

    for ((i = ${#anchor_pids[@]} - 1; i >= 0; i--)); do
        p=${anchor_pids[i]}
        cur_st=$(start_time "$p" 2>/dev/null || :)
        if [[ $cur_st == "${anchor_starts[i]}" ]]; then
            kill -KILL "$p" 2>/dev/null || :
        elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
            resume_orphan_tree "$root"
            return 1
        fi
    done

    for ((round = 0; round < 40; round++)); do
        if boot_expired; then
            return 1
        fi
        alive_anchors=0
        for ((i = 0; i < ${#anchor_pids[@]}; i++)); do
            p=${anchor_pids[i]}
            cur_st=$(start_time "$p" 2>/dev/null || :)
            if [[ $cur_st == "${anchor_starts[i]}" ]]; then
                listing=$(proc_stat "$p" || :)
                listing=${listing// /}
                if [[ -n $listing && $listing != Z* ]]; then
                    alive_anchors=1
                    kill -KILL "$p" 2>/dev/null || :
                fi
            elif [[ -z $cur_st ]] && kill -0 "$p" 2>/dev/null; then
                return 1
            fi
        done
        (( alive_anchors == 0 )) && return 0
        /bin/sleep 0.05 2>/dev/null || :
    done

    return 1
}

prune_empty_shard() {
    local parent=${1%/*}
    local shard=${parent##*/}
    if [[ $shard =~ ^[0-9a-f]{2}$ ]]; then
        /bin/rmdir -- "$parent" 2>/dev/null || :
    fi
}

remove_lease() {
    local parent=${1%/*}
    local id=${1##*/r-}
    /bin/rm -f -- "$parent/.ab-write-${id}.child" "$1.child" "$1" "$1.done" 2>/dev/null || return 1
    if [[ -z ${reap_lock_mode:-} ]]; then
        prune_empty_shard "$1"
    fi
    return 0
}

reap_session() {
    local session=$1
    local lease id pid group pending= name lease_cursor_val= shard
    local lease_pid lease_start lease_cmd
    local total_leases=0 start_idx=0 i
    local -a leases=() missing_receipts=()

    for lease in "$session"/r-* "$session"/[0-9a-f][0-9a-f]/r-*; do
        [[ -f $lease && ! -L $lease ]] || continue
        id=${lease##*/r-}
        valid_id "$id" || continue
        leases+=("$lease")
    done

    total_leases=${#leases[@]}
    if (( total_leases > 0 )); then
        get_lease_cursor "$session" || :
        if [[ -n $lease_cursor_val ]]; then
            for ((i = 0; i < total_leases; i++)); do
                name=${leases[i]##*/}
                if [[ $name > "$lease_cursor_val" ]]; then
                    start_idx=$i
                    break
                fi
            done
        fi

        for ((i = 0; i < total_leases; i++)); do
            if boot_expired; then
                pending=yes
                break
            fi
            lease=${leases[(start_idx + i) % total_leases]}
            [[ -f $lease && ! -L $lease ]] || continue
            id=${lease##*/r-}
            set_lease_cursor "$session" "${lease##*/}"
            if valid_receipt "$lease.done"; then
                remove_lease "$lease" || pending=yes
            elif read_lease "$lease" && [[ $lease_cmd == *"/process.sh group $id" ]]; then
                if matches_parts "$lease_pid" "$lease_start" "$lease_cmd" ||
                    [[ -f $lease.child && ! -L $lease.child ]]; then
                    if acquire_reap_lock "$lease" 3; then
                        if [[ ! -f $lease || -L $lease ]]; then
                            :
                        elif valid_receipt "$lease.done"; then
                            remove_lease "$lease" || pending=yes
                        elif read_lease "$lease" && [[ $lease_cmd == *"/process.sh group $id" ]]; then
                            pid=$lease_pid
                            if matches_parts "$lease_pid" "$lease_start" "$lease_cmd"; then
                                group=$(proc_pgid "$pid")
                                if [[ ${group// /} == "$pid" ]] && matches "$lease" &&
                                    freeze_and_kill_tree "$pid" "$lease"; then
                                    remove_lease "$lease" || pending=yes
                                elif [[ -f $lease.child && ! -L $lease.child ]] &&
                                    ! matches "$lease" &&
                                    freeze_and_kill_orphaned_group "$pid" "$lease"; then
                                    remove_lease "$lease" || pending=yes
                                elif ! group_present "$pid" && valid_receipt "$lease.done"; then
                                    remove_lease "$lease" || pending=yes
                                elif ! group_present "$pid"; then
                                    missing_receipts+=("$lease")
                                else
                                    pending=yes
                                fi
                            elif [[ -f $lease.child && ! -L $lease.child ]] &&
                                freeze_and_kill_orphaned_group "$pid" "$lease"; then
                                remove_lease "$lease" || pending=yes
                            elif ! group_present "$pid" && valid_receipt "$lease.done"; then
                                remove_lease "$lease" || pending=yes
                            elif ! group_present "$pid"; then
                                missing_receipts+=("$lease")
                            else
                                pending=yes
                            fi
                        elif IFS= read -r pid < "$lease" && valid_pid "$pid" && ! group_present "$pid"; then
                            if valid_receipt "$lease.done"; then
                                remove_lease "$lease" || pending=yes
                            else
                                missing_receipts+=("$lease")
                            fi
                        else
                            pending=yes
                        fi
                        release_reap_lock
                        prune_empty_shard "$lease"
                    else
                        pending=yes
                    fi
                elif ! group_present "$lease_pid"; then
                    if valid_receipt "$lease.done"; then
                        remove_lease "$lease" || pending=yes
                    else
                        missing_receipts+=("$lease")
                    fi
                else
                    pending=yes
                fi
            elif IFS= read -r pid < "$lease" && valid_pid "$pid" && ! group_present "$pid"; then
                if valid_receipt "$lease.done"; then
                    remove_lease "$lease" || pending=yes
                else
                    missing_receipts+=("$lease")
                fi
            else
                # A vanished root without a receipt or member record cannot prove cleanup.
                pending=yes
            fi
        done
    fi

    # Share one bounded receipt wait budget and monotonic deadline across all
    # missing leases so stale leases cannot stall guardian startup.
    if (( ${#missing_receipts[@]} > 0 )); then
        local lease_item
        local -a remaining=("${missing_receipts[@]}") still_missing=()
        while (( receipt_wait_budget > 0 && ${#remaining[@]} > 0 )) && ! boot_expired; do
            /bin/sleep 0.05 2>/dev/null || :
            receipt_wait_budget=$((receipt_wait_budget - 1))
            still_missing=()
            for lease_item in "${remaining[@]}"; do
                if boot_expired; then
                    still_missing+=("$lease_item")
                    pending=yes
                    continue
                fi
                if valid_receipt "$lease_item.done"; then
                    remove_lease "$lease_item" || pending=yes
                else
                    still_missing+=("$lease_item")
                fi
            done
            if (( ${#still_missing[@]} > 0 )); then
                remaining=("${still_missing[@]}")
            else
                remaining=()
            fi
        done
        (( ${#remaining[@]} == 0 )) || pending=yes
    fi
    if [[ -z $pending ]]; then
        for lease in "$session"/r-*.done "$session"/r-*.child "$session"/r-*.lock "$session"/.ab-write-* "$session"/.ab-lock-* \
            "$session"/[0-9a-f][0-9a-f]/r-*.done "$session"/[0-9a-f][0-9a-f]/r-*.child "$session"/[0-9a-f][0-9a-f]/r-*.lock \
            "$session"/[0-9a-f][0-9a-f]/.ab-write-* "$session"/[0-9a-f][0-9a-f]/.ab-lock-*; do
            [[ -f $lease && ! -L $lease ]] || continue
            /bin/rm -f -- "$lease" || pending=yes
        done
        for shard in "$session"/[0-9a-f][0-9a-f]; do
            [[ -d $shard && ! -L $shard ]] || continue
            /bin/rmdir -- "$shard" 2>/dev/null || :
        done
    fi
    if [[ -z $pending ]]; then
        clear_lease_cursor "$session"
        /bin/rm -f -- "$session/owner"
        /bin/rmdir -- "$session" 2>/dev/null || :
        return 0
    else
        printf 'PENDING\n' 2>/dev/null || :
        return 1
    fi
}

reap_single_lease() {
    local lease=$1 id pid group rc=1
    local lease_pid lease_start lease_cmd
    [[ -L $lease ]] && return 1
    id=${lease##*/r-}
    valid_id "$id" || return 1
    if [[ ! -f $lease ]]; then
        if [[ -f $lease.child && ! -L $lease.child ]]; then
            if valid_receipt "$lease.done"; then
                remove_lease "$lease"
                return $?
            fi
            return 1
        fi
        if [[ -f $lease.done && ! -L $lease.done ]]; then
            remove_lease "$lease"
            return $?
        fi
        return 0
    fi
    if valid_receipt "$lease.done"; then
        remove_lease "$lease"
        return $?
    fi
    if ! acquire_reap_lock "$lease" 2; then
        return 1
    fi
    if [[ ! -f $lease || -L $lease ]]; then
        rc=0
    elif valid_receipt "$lease.done"; then
        remove_lease "$lease" && rc=0
    elif read_lease "$lease" && [[ $lease_cmd == *"/process.sh group $id" ]]; then
        pid=$lease_pid
        if matches_parts "$lease_pid" "$lease_start" "$lease_cmd"; then
            group=$(proc_pgid "$pid")
            if [[ ${group// /} == "$pid" ]] && matches "$lease" &&
                freeze_and_kill_tree "$pid" "$lease"; then
                remove_lease "$lease" && rc=0
            elif [[ -f $lease.child && ! -L $lease.child ]] &&
                ! matches "$lease" &&
                freeze_and_kill_orphaned_group "$pid" "$lease"; then
                remove_lease "$lease" && rc=0
            elif ! group_present "$pid" && valid_receipt "$lease.done"; then
                remove_lease "$lease" && rc=0
            fi
        elif [[ -f $lease.child && ! -L $lease.child ]] &&
            freeze_and_kill_orphaned_group "$pid" "$lease"; then
            remove_lease "$lease" && rc=0
        elif ! group_present "$pid" && valid_receipt "$lease.done"; then
            remove_lease "$lease" && rc=0
        fi
    elif IFS= read -r pid < "$lease" && valid_pid "$pid" && ! group_present "$pid" &&
        valid_receipt "$lease.done"; then
        remove_lease "$lease" && rc=0
    fi
    release_reap_lock
    prune_empty_shard "$lease"
    return "$rc"
}

reap_dead_sessions() {
    local root=$1 current_session=$2 limit_sec=$3
    local dir id any_pending=0 start_idx=0 i total name owner_rc
    local -a dirs=()
    receipt_wait_budget=10
    boot_start_timer "$limit_sec"
    prune_lease_cursors

    for dir in "$root"/s-*; do
        [[ -d $dir && ! -L $dir && $dir != "$current_session" && -f $dir/owner && ! -L $dir/owner ]] ||
            continue
        id=${dir##*/s-}
        valid_id "$id" || continue
        dirs+=("$dir")
    done

    total=${#dirs[@]}
    if (( total == 0 )); then
        sweep_cursor=
        return 0
    fi

    # Resume after the last visited session so repeated SWEEP commands cannot
    # get stuck forever on an earlier session with undeletable leases.
    if [[ -n ${sweep_cursor:-} ]]; then
        for ((i = 0; i < total; i++)); do
            name=${dirs[i]##*/}
            if [[ $name > "$sweep_cursor" ]]; then
                start_idx=$i
                break
            fi
        done
    fi

    for ((i = 0; i < total; i++)); do
        if boot_expired; then
            any_pending=1
            printf 'PENDING\n' 2>/dev/null || :
            break
        fi
        dir=${dirs[(start_idx + i) % total]}
        sweep_cursor=${dir##*/}
        owner_rc=0
        owner_status "$dir/owner" || owner_rc=$?
        if (( owner_rc == 1 )); then
            reap_session "$dir" || any_pending=1
        elif (( owner_rc != 0 )); then
            any_pending=1
            printf 'PENDING\n' 2>/dev/null || :
        fi
    done

    return "$any_pending"
}

guardian() {
    local root=$AB_PROCESS_ROOT session cmd reap_id sweep_cursor=
    local -a lease_cursor_sessions=() lease_cursor_names=()
    local receipt_wait_budget=10 boot_deadline_active=0 boot_deadline=0 boot_limit_sec=0 boot_elapsed=0 boot_last_sec=0
    trap '' PIPE
    umask 077
    session=$root/s-$1
    [[ -n $root && ! -L $root ]] || exit 125
    /bin/mkdir -p -- "$root" && [[ -O $root ]] && /bin/mkdir -- "$session" || exit 125
    identity "$$" > "$session/owner.stage" &&
        /bin/mv -- "$session/owner.stage" "$session/owner" || exit 125

    reap_dead_sessions "$root" "$session" 8 || :

    printf 'READY\n' 2>/dev/null || :
    while IFS= read -r cmd; do
        case $cmd in
            SWEEP)
                if reap_dead_sessions "$root" "$session" 5; then
                    printf 'SWEPT\n' 2>/dev/null || :
                fi
                ;;
            "REAP "*)
                reap_id=${cmd#REAP }
                boot_start_timer 4
                if valid_id "$reap_id" &&
                    reap_single_lease "$session/${reap_id:0:2}/r-$reap_id" &&
                    reap_single_lease "$session/r-$reap_id"; then
                    printf 'REAPED %s ok\n' "$reap_id" 2>/dev/null || :
                else
                    printf 'REAPED %s pending\n' "$reap_id" 2>/dev/null || :
                fi
                boot_start_timer 0
                ;;
            *)
                break
                ;;
        esac
    done
    boot_start_timer 0
    receipt_wait_budget=10
    reap_session "$session" || :
}

read_field() { IFS= read -r -d '' -u 3 "$1"; }

stdin_pump() {
    local header count rc stop=0 pump_pid= pump_start=
    trap '' PIPE
    current_shell_pid_into pump_pid
    pump_start=$(start_time "$pump_pid" 2>/dev/null || :)
    if [[ -n $pump_pid && -n $pump_start ]]; then
        printf 'PUMP %s %s\n' "$pump_pid" "$pump_start" >&9 || return 1
    else
        /bin/sh -c 'printf "PUMP %s\n" "$PPID"' >&9 || return 1
    fi
    set -o pipefail
    while (( ! stop )); do
        # Terminate immediately on USR1 when idle between frames; finish the
        # active write and WRITTEN acknowledgement if USR1 arrives mid-frame.
        trap - USR1
        header=$(/bin/dd bs=1 count=8 <&3 2>/dev/null 9>&-) || break
        [[ $header =~ ^[0-9]{8}$ ]] || break
        count=$((10#$header))
        [[ $count -ge 1 && $count -le 1048576 ]] || break
        trap 'stop=1' USR1
        # A single in-flight frame keeps the next header out of head's buffer.
        /usr/bin/head -c "$count" <&3 2>/dev/null 9>&- | /bin/cat 2>/dev/null 9>&-
        rc=$?
        (( rc == 0 )) || break
        printf 'WRITTEN\n' >&3 || break
    done
    trap '' USR1
    printf 'PUMP_EXIT\n' >&9 2>/dev/null || :
}

prelaunch_abort() {
    printf 'NO_TARGET CLEAN\n' 2>/dev/null || :
    { exec 3<&- 5>&-; } 2>/dev/null || :
    exit 0
}

# beam.smp ignores SIGPIPE and POSIX non-interactive shells cannot reset an
# initially ignored signal with `trap - PIPE`. Restore SIG_DFL via an exec-only
# wrapper. Apply env overrides after env starts (or inside perl/python3) so
# overrides such as PERL5OPT never affect the wrapper itself. When command[0]
# contains '=', invoke nice -n 0 -- via env so minimal hosts without perl or
# python3 still handle readonly variables like UID without hitting Bash export.
exec_target() {
    local mode=${env_mode:-inherit}
    local name field
    local -a target_env=()
    if [[ -n ${target_cwd:-} ]]; then
        cd -- "$target_cwd" || exit 126
    fi
    if [[ $mode == clean ]]; then
        for name in PATH SYSTEMROOT COMSPEC PATHEXT TEMP TMP TMPDIR HOME USERPROFILE USER LOGNAME LANG LC_ALL XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_RUNTIME_DIR CARGO_HOME RUSTUP_HOME GOPATH GOMODCACHE GOCACHE GOROOT VIRTUAL_ENV CONDA_PREFIX UV_CACHE_DIR NVM_DIR NODE_PATH NPM_CONFIG_CACHE PNPM_HOME MIX_HOME HEX_HOME ASDF_DIR MISE_DATA_DIR JAVA_HOME MAVEN_HOME GRADLE_USER_HOME DOTNET_ROOT SDKROOT DEVELOPER_DIR CC CXX PKG_CONFIG_PATH; do
            if [[ -n ${!name+x} ]]; then
                target_env+=("$name=${!name}")
            fi
        done
        if (( ${#overrides[@]} > 0 )); then
            target_env+=("${overrides[@]}")
        fi
        if [[ -n $env_bin && ${command[0]} != *=* ]]; then
            exec "$env_bin" -i --default-signal=PIPE -- "${target_env[@]}" "${command[@]}"
        elif [[ -n $env_bin && -n $nice_bin && $nice_bin != *=* ]]; then
            exec "$env_bin" -i --default-signal=PIPE -- "${target_env[@]}" "$nice_bin" -n 0 -- "${command[@]}"
        elif [[ -n $plain_env_bin && -n $perl_bin && $perl_bin != *=* ]]; then
            exec "$plain_env_bin" -i "$perl_bin" -e '$SIG{PIPE} = "DEFAULT"; my $n = shift @ARGV; %ENV = (); for (1..$n) { my ($k, $v) = split(/=/, shift(@ARGV), 2); $ENV{$k} = $v; } my $p = shift @ARGV; exec { $p } $p, @ARGV or exit 126;' -- "${#target_env[@]}" "${target_env[@]}" "${command[@]}"
        elif [[ -n $plain_env_bin && -n $python_bin && $python_bin != *=* ]]; then
            exec "$plain_env_bin" -i "$python_bin" -I -c 'import os, signal, sys; signal.signal(signal.SIGPIPE, signal.SIG_DFL); n = int(sys.argv[1]); os.environ.clear(); [os.environ.__setitem__(*item.split("=", 1)) for item in sys.argv[2:2+n]]; cmd = sys.argv[2+n:]; os.execv(cmd[0], cmd)' "${#target_env[@]}" "${target_env[@]}" "${command[@]}"
        elif [[ -n $plain_env_bin && ${command[0]} != *=* ]]; then
            exec "$plain_env_bin" -i "${target_env[@]}" "${command[@]}"
        elif [[ -n $plain_env_bin && -n $nice_bin && $nice_bin != *=* ]]; then
            exec "$plain_env_bin" -i "${target_env[@]}" "$nice_bin" -n 0 -- "${command[@]}"
        else
            exit 126
        fi
    else
        if [[ -n $env_bin && ${command[0]} != *=* ]]; then
            exec "$env_bin" --default-signal=PIPE -- "${overrides[@]}" "${command[@]}"
        elif [[ -n $env_bin && -n $nice_bin && $nice_bin != *=* ]]; then
            exec "$env_bin" --default-signal=PIPE -- "${overrides[@]}" "$nice_bin" -n 0 -- "${command[@]}"
        elif [[ -n $perl_bin ]]; then
            exec "$perl_bin" -e '$SIG{PIPE} = "DEFAULT"; my $n = shift @ARGV; for (1..$n) { my ($k, $v) = split(/=/, shift(@ARGV), 2); $ENV{$k} = $v; } my $p = shift @ARGV; exec { $p } $p, @ARGV or exit 126;' -- "${#overrides[@]}" "${overrides[@]}" "${command[@]}"
        elif [[ -n $python_bin ]]; then
            exec "$python_bin" -I -c 'import os, signal, sys; signal.signal(signal.SIGPIPE, signal.SIG_DFL); n = int(sys.argv[1]); [os.environ.__setitem__(*item.split("=", 1)) for item in sys.argv[2:2+n]]; cmd = sys.argv[2+n:]; os.execv(cmd[0], cmd)' "${#overrides[@]}" "${overrides[@]}" "${command[@]}"
        elif [[ -n $plain_env_bin && ${command[0]} != *=* ]]; then
            exec "$plain_env_bin" "${overrides[@]}" "${command[@]}"
        elif [[ -n $plain_env_bin && -n $nice_bin && $nice_bin != *=* ]]; then
            exec "$plain_env_bin" "${overrides[@]}" "$nice_bin" -n 0 -- "${command[@]}"
        else
            for field in "${overrides[@]}"; do export "$field" || exit 126; done
            exec "${command[@]}"
        fi
    fi
}

write_child_members() {
    local lease=$1 id=$2 stage
    shift 2
    [[ -n $lease && -f $lease && ! -L $lease ]] || return 0
    stage="${lease%/*}/.ab-write-${id}.child"
    (
        umask 077
        printf '%s\n' "$@" > "$stage"
    ) 2>/dev/null || { /bin/rm -f -- "$stage" 2>/dev/null || :; return 1; }
    /bin/mv -f -- "$stage" "$lease.child" 2>/dev/null || {
        /bin/rm -f -- "$stage" 2>/dev/null || :
        return 1
    }
}

worker() {
    local id=$1 group port token field count i target status=
    local target_cwd= env_mode=inherit spawn_failed=0
    local lease=${AB_PROCESS_LEASE:-}
    local pump_pid= pump_start= pump_done= line= pg= my_start=
    local wrap_pid= wrap_start= target_pid= target_start= mon_pid= mon_start=
    local m_pid= m_start= pump_seen=0 target_seen=0 input_sent=0
    local env_bin= plain_env_bin= nice_bin= true_bin= nice_out= perl_bin= python_bin=
    local -a command overrides members=()
    group=$(proc_pgid "$$")
    [[ ${group// /} == "$$" ]] || exit 125
    # Publish verified group identity to run_worker before registering with BEAM
    # so cancellation can never see an empty group_start for a registered worker.
    my_start=$(start_time "$$" 2>/dev/null || :)
    [[ -n $my_start ]] || exit 125
    printf 'START %s %s\n' "$$" "$my_start" || exit 125
    plain_env_bin=$(find_tool env /usr/bin/env /bin/env || :)
    if [[ -n $plain_env_bin ]] && "$plain_env_bin" --default-signal=PIPE true 2>/dev/null; then
        env_bin=$plain_env_bin
    fi
    perl_bin=$(find_tool perl /usr/bin/perl /usr/local/bin/perl || :)
    python_bin=$(find_tool python3 /usr/bin/python3 /usr/local/bin/python3 || :)
    port=$AB_PROCESS_PORT
    token=$AB_PROCESS_TOKEN
    unset AB_PROCESS_PORT AB_PROCESS_TOKEN AB_PROCESS_LEASE

    exec 3<>"/dev/tcp/127.0.0.1/$port" || prelaunch_abort
    printf '%s\n' "$token" >&3 || prelaunch_abort
    identity "$$" >&3 || prelaunch_abort
    exec 5<>"/dev/tcp/127.0.0.1/$port" || prelaunch_abort
    printf '%s\n' "$token" >&5 || prelaunch_abort

    read_field target && read_field count || prelaunch_abort
    [[ $count =~ ^[0-9]{1,4}$ && $count -le 4096 ]] || prelaunch_abort
    command=("$target")
    for ((i=0; i<count; i++)); do
        read_field field || prelaunch_abort
        command+=("$field")
    done
    read_field count || prelaunch_abort
    [[ $count =~ ^[0-9]{1,4}$ && $count -le 4096 ]] || prelaunch_abort
    overrides=()
    for ((i=0; i<count; i++)); do
        read_field field || prelaunch_abort
        overrides+=("$field")
    done
    read_field target_cwd && read_field env_mode || prelaunch_abort
    [[ $env_mode == inherit || $env_mode == clean ]] || prelaunch_abort

    if [[ ! -f $target || ! -x $target ]]; then
        printf 'NO_TARGET SPAWN\n' 2>/dev/null || :
        { exec 3<&- 5>&-; } 2>/dev/null || :
        exit 0
    fi
    if [[ -n $target_cwd ]] && ! ( cd -- "$target_cwd" ) 2>/dev/null; then
        printf 'NO_TARGET SPAWN\n' 2>/dev/null || :
        { exec 3<&- 5>&-; } 2>/dev/null || :
        exit 0
    fi

    if [[ $target == *=* ]]; then
        nice_bin=$(find_tool nice /usr/bin/nice /bin/nice || :)
        true_bin=$(find_tool true /usr/bin/true /bin/true || :)
        if [[ -n $nice_bin && -n $true_bin ]]; then
            nice_out=$("$nice_bin" -n 0 -- "$true_bin" 2>&1) || nice_bin=
            [[ -z $nice_out ]] || nice_bin=
        else
            nice_bin=
        fi
    fi

    exec 8>&1
    exec 1>/dev/null

    # Plain pipes avoid Bash 3.2 process-substitution reader fd leaks on macOS
    # while keeping /dev/stdin reopenable and letting stdin_pump flush WRITTEN.
    # Record member identities (monitor, wrapper, pump, target) to $lease.child
    # and report them to run_worker before emitting INPUT so a hard kill of the
    # group leader still leaves verified PGID anchors for tree cleanup.
    {
        stdin_pump 5>&- 8>&- | (
            exec 3<&- 8>&-
            wrap_pid=
            current_shell_pid_into wrap_pid
            wrap_start=$(start_time "$wrap_pid" 2>/dev/null || :)
            if [[ -n $wrap_pid && -n $wrap_start ]]; then
                printf 'WRAP %s %s\n' "$wrap_pid" "$wrap_start" >&9 2>/dev/null || :
            fi
            (
                if [[ -n ${target_cwd:-} ]]; then
                    if ! cd -- "$target_cwd" 2>/dev/null; then
                        printf 'TARGET_SPAWN\n' >&9 2>/dev/null || :
                        exit 126
                    fi
                    target_cwd=
                fi
                exec 9>&-
                exec_target
            ) <&0 >&5 2>&1 5>&- &
            target_pid=$!
            target_start=$(start_time "$target_pid" 2>/dev/null || :)
            if [[ -n $target_pid && -n $target_start ]]; then
                printf 'TARGET_PID %s %s\n' "$target_pid" "$target_start" >&9 2>/dev/null || :
            else
                printf 'TARGET_PID %s\n' "$target_pid" >&9 2>/dev/null || :
            fi
            exec 0<&- 5>&-
            wait "$target_pid"
            printf 'TARGET %s\n' "$?" >&9
        ) &
        exec 3<&- 5>&- 8>&- 9>&-
        wait
    } 9>&1 1>/dev/null | (
        exec 3<&- 5>&-
        mon_pid=
        current_shell_pid_into mon_pid
        mon_start=$(start_time "$mon_pid" 2>/dev/null || :)
        if [[ -n $mon_pid && -n $mon_start ]]; then
            members+=("$mon_pid $mon_start")
            write_child_members "$lease" "$id" "${members[@]}" || :
            printf 'MEMBER %s %s\n' "$mon_pid" "$mon_start" >&8 2>/dev/null || :
        fi
        while IFS= read -r line; do
            case $line in
                "PUMP "*)
                    IFS=' ' read -r _ pump_pid pump_start <<< "$line"
                    pump_seen=1
                    if [[ -n $pump_pid && -n $pump_start ]]; then
                        members+=("$pump_pid $pump_start")
                        write_child_members "$lease" "$id" "${members[@]}" || :
                        printf 'MEMBER %s %s\n' "$pump_pid" "$pump_start" >&8 2>/dev/null || :
                    fi
                    if (( ! input_sent && pump_seen && target_seen )); then
                        input_sent=1
                        printf 'INPUT\n' >&8 2>/dev/null || :
                    fi
                    if [[ -n $status || $spawn_failed -eq 1 ]]; then
                        break
                    fi
                    ;;
                "WRAP "*)
                    IFS=' ' read -r _ m_pid m_start <<< "$line"
                    if [[ -n $m_pid && -n $m_start ]]; then
                        members+=("$m_pid $m_start")
                        write_child_members "$lease" "$id" "${members[@]}" || :
                        printf 'MEMBER %s %s\n' "$m_pid" "$m_start" >&8 2>/dev/null || :
                    fi
                    ;;
                "TARGET_PID "*)
                    IFS=' ' read -r _ m_pid m_start <<< "$line"
                    target_seen=1
                    if [[ -n $m_pid && -n $m_start ]]; then
                        members+=("$m_pid $m_start")
                        write_child_members "$lease" "$id" "${members[@]}" || :
                        printf 'MEMBER %s %s\n' "$m_pid" "$m_start" >&8 2>/dev/null || :
                    fi
                    if (( ! input_sent && pump_seen && target_seen )); then
                        input_sent=1
                        printf 'INPUT\n' >&8 2>/dev/null || :
                    fi
                    ;;
                PUMP_EXIT)
                    pump_pid=
                    pump_done=yes
                    pump_seen=1
                    if (( ! input_sent && pump_seen && target_seen )); then
                        input_sent=1
                        printf 'INPUT\n' >&8 2>/dev/null || :
                    fi
                    if [[ -n $status || $spawn_failed -eq 1 ]]; then
                        break
                    fi
                    ;;
                TARGET_SPAWN)
                    spawn_failed=1
                    target_seen=1
                    if (( ! input_sent )); then
                        input_sent=1
                        printf 'INPUT\n' >&8 2>/dev/null || :
                    fi
                    if [[ -n $pump_pid || -n $pump_done ]]; then
                        break
                    fi
                    ;;
                "TARGET "*)
                    status=${line#TARGET }
                    target_seen=1
                    if (( ! input_sent )); then
                        input_sent=1
                        printf 'INPUT\n' >&8 2>/dev/null || :
                    fi
                    if [[ -n $pump_pid || -n $pump_done ]]; then
                        break
                    fi
                    ;;
            esac
        done
        if [[ -n $status || $spawn_failed -eq 1 ]]; then
            if [[ -z $pump_done && -n $pump_pid ]]; then
                pg=$(proc_pgid "$pump_pid")
                if [[ ${pg// /} == "$$" ]]; then
                    kill -USR1 "$pump_pid" 2>/dev/null || :
                    while IFS= read -r -t 1 line; do
                        [[ $line == PUMP_EXIT ]] && break
                    done
                fi
            fi
            if (( spawn_failed )); then
                printf 'SPAWN\n' >&8 2>/dev/null || :
            else
                printf 'EXIT %s\n' "$status" >&8 2>/dev/null || :
            fi
            exec 8>&-
            while :; do /bin/sleep 60; done
        fi
    ) &
    exec 3<&- 5>&- 8>&-
    wait
    while :; do /bin/sleep 60; done
}

record_cleanup() {
    local lease=$AB_PROCESS_LEASE result stage
    [[ -f $lease && ! -L $lease && ! -e $lease.done && ! -L $lease.done ]] || return 0
    case $1 in
        CLEAN) result=clean ;;
        SPAWN) result=spawn_failed ;;
        "EXIT "*) result="exit ${1#EXIT }" ;;
        *) return 0 ;;
    esac
    stage="${lease%/*}/.ab-write-$2"
    (umask 077; set -C; printf '%s\n' "$result" > "$stage") || return 0
    if /bin/ln -- "$stage" "$lease.done" 2>/dev/null; then
        [[ -f $lease ]] || /bin/rm -f -- "$lease.done"
    fi
    /bin/rm -f -- "$stage"
}

stop_controller() {
    local coord_pid=$1 ctrl_pid=$2 ctrl_start=$3 ctrl_cmd=$4
    local pm_pp pm_pg pm_start pm_state cur_cmd
    [[ -n $coord_pid && -n $ctrl_pid && -n $ctrl_start && -n $ctrl_cmd ]] || return 0
    valid_pid "$ctrl_pid" || return 0
    proc_meta_into "$ctrl_pid" 2>/dev/null || return 0
    [[ $pm_pp == "$coord_pid" && $pm_start == "$ctrl_start" && $pm_state != Z* ]] || return 0
    cur_cmd=$(proc_cmd "$ctrl_pid" || :)
    [[ -n $cur_cmd && $cur_cmd == "$ctrl_cmd" ]] || return 0
    # Residual check-to-signal race: pure Bash has no atomic pidfd_send_signal.
    # If ctrl_pid exits, Bash reaps it via SIGCHLD, and the OS recycles that PID
    # between this final proc_meta_into check and kill -KILL, the coordinator can
    # signal the replacement process. Re-checking parent, start time, and
    # non-zombie state here with zero intermediate forks on Linux keeps that
    # window minimal within the pure-Bash constraint.
    proc_meta_into "$ctrl_pid" 2>/dev/null || return 0
    [[ $pm_pp == "$coord_pid" && $pm_start == "$ctrl_start" && $pm_state != Z* ]] || return 0
    kill -KILL "$ctrl_pid" 2>/dev/null || :
    wait "$ctrl_pid" 2>/dev/null || :
}

run_worker() {
    local id=$1 group_pid= group_start= report= terminal= stop_now= outcome=
    local killed=0 locked=0 no_target=
    local start_pid= start_val= mem_pid= mem_start=
    local -a recorded_members=()
    exec 4<&0
    # Start the group before ignoring SIGPIPE so targets inherit default SIGPIPE.
    exec 7< <(
        coord_pid=
        current_shell_pid_into coord_pid
        (
            trap '' PIPE
            IFS= read -r -u 4 _ || :
            printf 'STOP\n' 2>/dev/null || :
        ) &
        ctrl_pid=$!
        if [[ -z $ctrl_pid ]]; then
            exec 0</dev/null 4<&-
            printf 'DONE 125\n'
            exit 125
        fi
        ctrl_start=
        ctrl_cmd=
        for retry in 1 2 3; do
            ctrl_start=$(start_time "$ctrl_pid" 2>/dev/null || :)
            if [[ -n $ctrl_start ]]; then
                ctrl_cmd=$(proc_cmd "$ctrl_pid" || :)
                [[ -n $ctrl_cmd ]] && break
            fi
            /bin/sleep 0.02 2>/dev/null || :
        done
        if [[ -z $coord_pid || -z $ctrl_start || -z $ctrl_cmd ]]; then
            exec 0</dev/null 4<&-
            printf 'DONE 125\n'
            exit 125
        fi

        set -m
        "$BASH" --noprofile --norc "$AB_PROCESS_SCRIPT" group "$id" </dev/null 4<&- &
        group_pid=$!
        set +m
        if [[ -z $group_pid ]]; then
            stop_controller "$coord_pid" "$ctrl_pid" "$ctrl_start" "$ctrl_cmd"
            exec 0</dev/null 4<&-
            printf 'DONE 125\n'
            exit 125
        fi
        # Capture start_time while group_pid is still an unreaped child so its
        # PID cannot be reused before outer cleanup validates it.
        group_start=
        for retry in 1 2 3; do
            group_start=$(start_time "$group_pid" 2>/dev/null || :)
            [[ -n $group_start ]] && break
            /bin/sleep 0.02 2>/dev/null || :
        done
        printf 'PID %s %s\n' "$group_pid" "$group_start"
        exec 0</dev/null 4<&-
        wait "$group_pid" 2>/dev/null
        rc=$?
        # Bash can reap ctrl_pid while waiting on group_pid, so verify its full
        # identity (parent, start time, command) before signaling.
        stop_controller "$coord_pid" "$ctrl_pid" "$ctrl_start" "$ctrl_cmd"
        printf 'DONE %s\n' "$rc"
    )
    trap '' PIPE
    exec 0</dev/null 4<&-

    # Only this outer process writes to the Port. Hold terminal reports until
    # the entire process tree has been frozen, killed and verified gone.
    while IFS= read -r report <&7; do
        case $report in
            "PID "*)
                read -r _ start_pid start_val <<< "$report"
                [[ -n $group_pid ]] || group_pid=$start_pid
                [[ -n $group_start ]] || group_start=$start_val
                [[ -n $stop_now && -n $group_pid && -n $group_start ]] && break
                ;;
            "START "*)
                read -r _ start_pid start_val <<< "$report"
                if [[ -z $group_pid || $group_pid == "$start_pid" ]]; then
                    group_pid=$start_pid
                    [[ -n $group_start ]] || group_start=$start_val
                fi
                [[ -n $stop_now && -n $group_pid && -n $group_start ]] && break
                ;;
            "MEMBER "*)
                IFS=' ' read -r _ mem_pid mem_start <<< "$report"
                if valid_pid "$mem_pid" && [[ -n $mem_start ]]; then
                    recorded_members+=("$mem_pid $mem_start")
                fi
                ;;
            INPUT)
                printf 'INPUT\n' || :
                ;;
            "NO_TARGET "*)
                [[ -n $terminal ]] || terminal=${report#NO_TARGET }
                no_target=yes
                ;;
            STOP|CLEAN)
                [[ -n $terminal ]] || terminal=CLEAN
                stop_now=yes
                [[ -n $group_pid && -n $group_start ]] && break
                ;;
            "EXIT "*|SPAWN)
                terminal=$report
                stop_now=yes
                [[ -n $group_pid && -n $group_start ]] && break
                ;;
            "DONE "*)
                outcome=${report#DONE }
                break
                ;;
        esac
    done

    # Never signal -$group_pid without a verified live leader or recorded PGID
    # anchors. If the leader died unexpectedly after launching, walk and kill
    # the recorded tree instead of skipping cleanup on DONE.
    if [[ -z $outcome && -n $group_pid ]]; then
        if [[ -z ${AB_PROCESS_LEASE:-} ]]; then
            locked=1
        elif acquire_reap_lock "$AB_PROCESS_LEASE" 6; then
            locked=1
        fi
        if (( locked )); then
            if [[ -n $group_start ]] && freeze_and_kill_tree "$group_pid" "" "$group_start"; then
                killed=1
            elif [[ -n ${AB_PROCESS_LEASE:-} && -f $AB_PROCESS_LEASE && ! -L $AB_PROCESS_LEASE ]] &&
                freeze_and_kill_tree "$group_pid" "$AB_PROCESS_LEASE"; then
                killed=1
            elif (( ${#recorded_members[@]} > 0 )) &&
                freeze_and_kill_orphaned_group "$group_pid" "${AB_PROCESS_LEASE:-}" "${recorded_members[@]}"; then
                killed=1
            elif [[ -n ${AB_PROCESS_LEASE:-} && -f $AB_PROCESS_LEASE.child && ! -L $AB_PROCESS_LEASE.child ]] &&
                freeze_and_kill_orphaned_group "$group_pid" "$AB_PROCESS_LEASE"; then
                killed=1
            fi
        fi
    elif [[ -n $outcome && $no_target != yes && -n $group_pid ]]; then
        if (( ${#recorded_members[@]} > 0 )) ||
            [[ -n ${AB_PROCESS_LEASE:-} && -f $AB_PROCESS_LEASE.child && ! -L $AB_PROCESS_LEASE.child ]]; then
            if [[ -z ${AB_PROCESS_LEASE:-} ]]; then
                locked=1
            elif acquire_reap_lock "$AB_PROCESS_LEASE" 6; then
                locked=1
            fi
            if (( locked )); then
                if (( ${#recorded_members[@]} > 0 )); then
                    if freeze_and_kill_orphaned_group "$group_pid" "${AB_PROCESS_LEASE:-}" "${recorded_members[@]}"; then
                        record_cleanup CLEAN "$id"
                    fi
                elif freeze_and_kill_orphaned_group "$group_pid" "$AB_PROCESS_LEASE"; then
                    record_cleanup CLEAN "$id"
                fi
            fi
        fi
    fi

    if (( killed )); then
        while IFS= read -r report <&7; do
            case $report in
                "DONE "*)
                    outcome=${report#DONE }
                    break
                    ;;
            esac
        done
        exec 7<&-
        if [[ -n $terminal && $outcome == 137 ]]; then
            record_cleanup "$terminal" "$id"
            release_reap_lock
            printf '%s\n' "$terminal" 2>/dev/null || :
            exit 137
        fi
        release_reap_lock
        exit 125
    fi

    if [[ -z $outcome ]]; then
        # Group may have exited via NO_TARGET right as STOP triggered cleanup.
        while IFS= read -r -t 1 report <&7; do
            case $report in
                "NO_TARGET "*)
                    [[ -n $terminal ]] || terminal=${report#NO_TARGET }
                    no_target=yes
                    ;;
                "DONE "*)
                    outcome=${report#DONE }
                    break
                    ;;
            esac
        done
    fi

    if [[ $no_target == yes && $outcome == 0 && -n $terminal ]]; then
        if (( ! locked )); then
            if [[ -z ${AB_PROCESS_LEASE:-} ]]; then
                locked=1
            elif acquire_reap_lock "$AB_PROCESS_LEASE" 6; then
                locked=1
            fi
        fi
        if (( locked )); then
            record_cleanup "$terminal" "$id"
            release_reap_lock
            exec 7<&-
            printf '%s\n' "$terminal" 2>/dev/null || :
            exit 137
        fi
    fi

    release_reap_lock
    exec 7<&-
    exit 125
}

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    valid_id "$2" || exit 125
    case $1 in
        guardian) guardian "$2" ;;
        worker) run_worker "$2" ;;
        group) worker "$2" ;;
        *) exit 125 ;;
    esac
fi
