#!/usr/bin/env bash
# Bash 3.2 supports a separate process group via noninteractive monitor mode.
trap '' PIPE

valid_id() { [[ $1 =~ ^[0-9a-f]{32}$ ]]; }
valid_pid() { [[ $1 =~ ^[1-9][0-9]{1,9}$ || $1 =~ ^[2-9]$ ]]; }

start_time() {
    local pid=$1 boot stat
    local -a fields
    if [[ -r /proc/sys/kernel/random/boot_id && -r /proc/$pid/stat ]]; then
        IFS= read -r boot < /proc/sys/kernel/random/boot_id || return 1
        IFS= read -r stat < "/proc/$pid/stat" || return 1
        # Field 22 is boot-relative. The command in field 2 can contain spaces.
        read -ra fields <<< "${stat##*) }"
        [[ ${fields[19]} =~ ^[0-9]+$ ]] || return 1
        printf '%s:%s\n' "$boot" "${fields[19]}"
    else
        TZ=UTC LC_ALL=C /bin/ps -p "$pid" -o lstart=
    fi
}

identity() {
    local pid=$1 start command
    start=$(start_time "$pid") || return 1
    command=$(LC_ALL=C /bin/ps -ww -p "$pid" -o command=) || return 1
    [[ -n $start && -n $command && $command != *$'\n'* ]] || return 1
    printf '%s\n%s\n%s\n' "$pid" "$start" "$command"
}

matches() {
    local file=$1 pid current
    IFS= read -r pid < "$file" || return 1
    valid_pid "$pid" || return 1
    current=$(identity "$pid") || return 1
    [[ $current == "$(/bin/cat -- "$file")" ]]
}

valid_receipt() {
    local file=$1 bytes line
    [[ -f $file && ! -L $file ]] || return 1
    bytes=$(/usr/bin/head -c 33 -- "$file" | /usr/bin/wc -c) || return 1
    [[ $bytes -le 32 ]] && IFS= read -r line < "$file" || return 1
    [[ $bytes -eq $(( ${#line} + 1 )) && $line =~ ^(clean|spawn_failed|not_launched|exit\ [0-9]+)$ ]]
}

group_present() {
    local wanted=$1 listing pgid status
    kill -0 -- "-$wanted" 2>/dev/null || return 1
    # A zombie can retain the group number after every member has stopped.
    listing=$(/bin/ps -axo pgid=,stat=) || return 0
    while read -r pgid status; do
        if [[ $pgid == "$wanted" && $status != Z* ]]; then return 0; fi
    done <<< "$listing"
    return 1
}

remove_lease() {
    /bin/rm -f -- "$1" "$1.done"
}

reap_session() {
    local session=$1 lease id pid group command pending=
    for lease in "$session"/r-*; do
        [[ -f $lease && ! -L $lease ]] || continue
        id=${lease##*/r-}
        valid_id "$id" || continue
        if valid_receipt "$lease.done"; then
            remove_lease "$lease" || pending=yes
        elif command=$(/usr/bin/tail -n 1 -- "$lease") &&
            [[ $command == *"/process.sh group $id" ]] && matches "$lease"; then
            IFS= read -r pid < "$lease"
            group=$(/bin/ps -p "$pid" -o pgid=)
            if [[ ${group// /} == "$pid" ]] && matches "$lease" &&
                kill -KILL -- "-$pid" 2>/dev/null; then
                remove_lease "$lease" || pending=yes
            elif ! group_present "$pid"; then
                remove_lease "$lease" || pending=yes
            else
                pending=yes
            fi
        elif IFS= read -r pid < "$lease" && valid_pid "$pid" &&
            ! group_present "$pid"; then
            remove_lease "$lease" || pending=yes
        else
            pending=yes
        fi
    done
    if [[ -z $pending ]]; then
        for lease in "$session"/r-*.done "$session"/.ab-write-*; do
            [[ -f $lease && ! -L $lease ]] || continue
            /bin/rm -f -- "$lease" || pending=yes
        done
    fi
    if [[ -z $pending ]]; then
        /bin/rm -f -- "$session/owner"
        /bin/rmdir -- "$session" 2>/dev/null || :
    else
        printf 'PENDING\n'
    fi
}

guardian() {
    local root=$AB_PROCESS_ROOT session dir id
    umask 077
    session=$root/s-$1
    [[ -n $root && ! -L $root ]] || exit 125
    /bin/mkdir -p -- "$root" && [[ -O $root ]] && /bin/mkdir -- "$session" || exit 125
    identity "$$" > "$session/owner.stage" &&
        /bin/mv -- "$session/owner.stage" "$session/owner" || exit 125

    for dir in "$root"/s-*; do
        [[ -d $dir && ! -L $dir && $dir != "$session" && -f $dir/owner && ! -L $dir/owner ]] ||
            continue
        id=${dir##*/s-}
        valid_id "$id" || continue
        matches "$dir/owner" || reap_session "$dir"
    done

    printf 'READY\n' || :
    IFS= read -r _ || :
    reap_session "$session"
}

read_field() { IFS= read -r -d '' -u 3 "$1"; }

stdin_pump() {
    local header count
    trap - PIPE
    set -o pipefail
    while header=$(/bin/dd bs=1 count=8 <&3 2>/dev/null) &&
          [[ $header =~ ^[0-9]{8}$ ]]; do
        count=$((10#$header))
        [[ $count -ge 1 && $count -le 1048576 ]] || return 1
        # A single in-flight frame keeps the next header out of head's buffer.
        /usr/bin/head -c "$count" <&3 2>/dev/null | /bin/cat 2>/dev/null || return 1
        printf 'WRITTEN\n' >&3 || return 1
    done
}

kill_group() {
    kill -KILL -- "-$$" 2>/dev/null
    exit 125
}

prelaunch_abort() {
    printf 'CLEAN\n'
    kill_group
}

worker() {
    local id=$1 group port token field count i target status
    local -a command overrides
    group=$(/bin/ps -p "$$" -o pgid=)
    [[ ${group// /} == "$$" ]] || exit 125
    port=$AB_PROCESS_PORT
    token=$AB_PROCESS_TOKEN
    unset AB_PROCESS_PORT AB_PROCESS_TOKEN AB_PROCESS_LEASE

    exec 4<&0
    (
        IFS= read -r -u 4 _ || :
        printf 'CLEAN\n'
        kill_group
    ) &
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

    if [[ ! -f $target || ! -x $target ]]; then
        printf 'SPAWN\n'
        kill_group
    fi

    # The sender waits for this marker before writing the first stdin frame.
    printf 'INPUT\n' || prelaunch_abort

    # Give the target a pipe so programs can open /dev/stdin by path.
    # This reader belongs to the group and cannot delay the exit report.
    exec 6< <(stdin_pump 4<&- 5>&-)
    exec 3<&-
    (
        trap - PIPE
        for field in "${overrides[@]}"; do export "$field" || exit 126; done
        exec "${command[@]}"
    ) <&6 >&5 2>&1 4<&- 5>&- 6<&- &
    exec 6<&-
    wait "$!"
    status=$?
    printf 'EXIT %s\n' "$status"
    kill_group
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
    /bin/ln -- "$stage" "$lease.done" 2>/dev/null || :
    /bin/rm -f -- "$stage"
}

run_worker() {
    local report terminal= outcome=
    exec 4<&0
    # Only this outer process writes to the Port. Hold terminal reports until
    # the process group has been killed, even when the Port pipe is closed.
    while IFS= read -r report; do
        case $report in
            INPUT) printf 'INPUT\n' || : ;;
            CLEAN) [[ -n $terminal ]] || terminal=$report ;;
            "EXIT "*|SPAWN) terminal=$report ;;
            "WRAPPER "*) outcome=${report#WRAPPER } ;;
        esac
    done < <(
        set -m
        "$BASH" --noprofile --norc "$0" group "$1" <&4 4<&- &
        set +m
        wait "$!" 2>/dev/null
        printf 'WRAPPER %s\n' "$?"
    )
    [[ $outcome == 137 ]] || exit 125
    record_cleanup "$terminal" "$1"
    [[ -z $terminal ]] || printf '%s\n' "$terminal"
    exit 137
}

valid_id "$2" || exit 125
case $1 in
    guardian) guardian "$2" ;;
    worker) run_worker "$2" ;;
    group) worker "$2" ;;
    *) exit 125 ;;
esac
