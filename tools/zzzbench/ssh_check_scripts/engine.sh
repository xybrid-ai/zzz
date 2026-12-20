#!/bin/sh
set -eu
d=${0%/*}
mode=$(cat "$d/mode")
case "$1" in
    bench-info)
        case "$mode" in
            startup*)
                export CHECK_ROLE=engine-info
                if test "$mode" = startup_fork; then
                    exec "$d/child" fork
                fi
                exec "$d/child" ignore
                ;;
        esac
        printf '%s\n' '{"engine":"zzz","benchmark_protocol":1,"command":"bench-run","backend":"cpu","target":"aarch64-linux-musl"}'
        ;;
    bench-run)
        export CHECK_ROLE=engine
        exec "$d/child" quiet
        ;;
    *) exit 2 ;;
esac
