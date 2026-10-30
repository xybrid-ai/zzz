# This script is sent through the same production SSH helper as staging,
# after `marker`, the `exit_*` statuses and common.sh.
set -eu
action=$1
token=$2
d=${3:-}
case "$token" in ''|*[!0-9a-f]*) exit 2 ;; esac
test "${#token}" -eq 32 || exit 2

owned() {
    test -d "$1" && test ! -L "$1" && test -f "$1/.owner" &&
        test "$(cat "$1/.owner")" = "$token"
}

# Run "$@" for each recorded process that is still the incarnation recorded.
each_owned() {
    for entry in "$d/pids/"*; do
        test -f "$entry" || continue
        case "$entry" in *.tmp) continue ;; esac
        read -r pid pgid start role < "$entry"
        case "$pid:$start" in *[!0-9:]*|:*) exit 3 ;; esac
        if proc_identity "$pid" && test "$now_start" = "$start"; then "$@"; fi
    done
}

print_owned() {
    printf '%s %s %s %s %s\n' "$role" "$pid" "$pgid" "$start" "$now_state"
}

signal_one() {
    test "$2" = all || test "$role" = "$2" || return 0
    kill -"$1" "$pid" 2>/dev/null || true
}

list() { each_owned print_owned; }
signal_owned() { each_owned signal_one "$1" "$2"; }

cleanup_case() {
    owned "$d" || return 1
    test -n "$(list)" || return 0
    signal_owned CONT all
    signal_owned TERM all
    sleep 0.2
    signal_owned KILL all
    n=0
    while test -n "$(list)"; do
        n=$((n + 1)); test "$n" -lt 20 || return 1
        sleep 0.1
    done
}

printf '%s\n' "$marker"
case "$action" in
    init)
        test "$(uname -s)" = Linux && test "$(uname -m)" = aarch64 || exit "$exit_arch"
        test -r /proc/self/stat || exit "$exit_procfs"
        for tool in sh uname mktemp sha256sum cut awk sleep cat chmod mkdir mv ln rm timeout; do
            command -v "$tool" >/dev/null || exit "$exit_tool"
        done
        d=$(mktemp -d "${TMPDIR:-/tmp}/zzzbench-ssh-check.XXXXXXXXXX")
        printf '%s\n' "$token" > "$d/.owner"
        printf '%s\n%s %s\n' "$d" "$(uname -m)" "$(uname -n)"
        ;;
    prepare)
        owned "$d" || exit 3
        id=$4
        mode=$5
        case "$id" in ''|*[!a-z0-9_-]*) exit 2 ;; esac
        root=$d
        d=$root/$id
        mkdir "$d" "$d/pids"
        printf '%s\n' "$token" > "$d/.owner"
        printf '%s\n' "$mode" > "$d/mode"
        ln -s ../common.sh "$d/common.sh"
        ln -s ../child.sh "$d/child"
        ln -s ../engine.sh "$d/zzz"
        ln -s ../probe.sh "$d/zzzprobe"
        printf '\177not-an-executable\n' > "$d/bad-exec"
        chmod 700 "$d/bad-exec"
        : > "$d/fake.gguf"
        ;;
    status)
        owned "$d" || exit 3
        list
        if test -f "$d/ready"; then echo READY; fi
        ;;
    reset)
        owned "$d" || exit 3
        test -z "$(list)" || exit 4
        rm -f "$d/ready"
        ;;
    release)
        owned "$d" || exit 3
        : > "$d/flood-go"
        ;;
    kill_probe)
        owned "$d" || exit 3
        signal_owned KILL probe
        ;;
    cleanup)
        cleanup_case || exit 4
        ;;
    remove)
        owned "$d" || exit 3
        case "${d##*/}" in zzzbench-ssh-check.*) ;; *) exit 3 ;; esac
        root=$d
        for dir in "$root/"*/; do
            test -d "$dir" || continue
            d=${dir%/}
            cleanup_case || exit 4
        done
        rm -rf -- "$root"
        ;;
    *) exit 2 ;;
esac
