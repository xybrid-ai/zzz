# Sourced by the fixtures in a private checker directory, and sent ahead of
# the control script, so both read a process identity the same way.
umask 077

# now_state, now_pgid and now_start for pid $1, from /proc/$1/stat. The
# command name may hold spaces or ") ", so fields count from its last ") ".
proc_identity() {
    test -r "/proc/$1/stat" || return 1
    read -r stat < "/proc/$1/stat" || return 1
    set -- ${stat##*) }
    now_state=$1 now_pgid=$3 now_start=${20}
}

record() {
    proc_identity "$1" || return 1
    printf '%s %s %s %s\n' "$1" "$now_pgid" "$now_start" "$2" > "$d/pids/$1.tmp"
    mv "$d/pids/$1.tmp" "$d/pids/$1"
}
