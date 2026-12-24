#!/usr/bin/env bash
set -euo pipefail

expected=$(cat /opt/backend/current/VERSION)

for _ in $(seq 1 30); do
  if body=$(curl -fsS --max-time 2 http://127.0.0.1:3000/version 2>/dev/null) && grep -q "\"$expected\"" <<<"$body"; then
    exit 0
  fi
  sleep 2
done

echo "the service did not report version $expected within 60 s" >&2
exit 1
