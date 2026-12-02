#!/bin/sh
set -eu
here=$(cd "$(dirname "$0")" && pwd)
exec python3 -B "$here/agent-gates/edit-orders/check.py" "$@"
