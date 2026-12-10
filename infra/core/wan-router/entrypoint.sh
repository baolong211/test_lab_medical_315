#!/usr/bin/env bash
set -euo pipefail

/usr/local/bin/wan-ctl.sh apply

trap 'exit 0' TERM INT
while true; do
  sleep 3600 &
  wait $!
done
