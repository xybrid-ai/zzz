#!/bin/sh
set -eu
d=${0%/*}
. "$d/common.sh"
record "$$" "${CHECK_ROLE:-child}"
case "${1:-quiet}" in
    ignore) trap '' TERM ;;
    fork)
        trap '' TERM
        "$d/child" ignore &
        child=$!
        n=0
        while test ! -f "$d/pids/$child"; do
            n=$((n + 1)); test "$n" -lt 200 || exit 4
            sleep 0.01
        done
        ;;
    flood|flood-gated)
        # A blocked write must not defeat the fixture's independent lifetime.
        # The nested child records its own identity before announcing readiness.
        exec timeout --foreground --signal=KILL 85 "$d/child" flood-inner "$1"
        ;;
    flood-inner)
        : > "$d/ready"
        # The controller stops draining before releasing the flood, so an
        # output-limit exit cannot precede the intended backpressure fault.
        if test "${2:-}" = flood-gated; then
            while test ! -f "$d/flood-go"; do sleep 0.01; done
        fi
        # exec preserves the recorded PID/start time and the probe's death signal.
        exec awk 'BEGIN { getline line < "/proc/uptime"; close("/proc/uptime"); split(line, a); end=a[1]+85; s=sprintf("%4096s", "x"); do { for(i=0;i<64;i++) printf "%s",s; fflush(); getline line < "/proc/uptime"; close("/proc/uptime"); split(line,a) } while(a[1]<end) }'
        ;;
esac
: > "$d/ready"
exec sleep 85
