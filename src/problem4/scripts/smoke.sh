#!/usr/bin/env bash
set -euo pipefail

url=${1:?usage: smoke.sh <version-url> <version>}
version=${2:?usage: smoke.sh <version-url> <version>}

for _ in $(seq 1 30); do
  if body=$(curl -fsS --max-time 5 "$url" 2>/dev/null) && grep -q "\"$version\"" <<<"$body"; then
    echo "$url serves $version"
    exit 0
  fi
  sleep 5
done

echo "$url did not serve $version within 150 s" >&2
exit 1
