#!/bin/sh
set -eu
d=${0%/*}
. "$d/common.sh"
record "$$" probe
exec "$d/../probe.bin" "$@"
