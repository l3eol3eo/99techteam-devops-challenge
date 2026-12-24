#!/usr/bin/env bash
set -euo pipefail

app=${1:?usage: package.sh <backend|frontend> <version>}
version=${2:?usage: package.sh <backend|frontend> <version>}
root=$(cd "$(dirname "$0")/.." && pwd)
stage=$(mktemp -d)
trap 'rm -rf "$stage"' EXIT

case "$app" in
  backend)
    cp -R "$root/backend/src" "$root/backend/deploy" "$root/backend/package.json" "$root/backend/package-lock.json" "$stage/"
    cp "$root/backend/deploy/appspec.yml" "$stage/appspec.yml"
    printf '%s\n' "$version" >"$stage/VERSION"
    ;;
  frontend)
    VERSION="$version" node "$root/frontend/build.mjs"
    cp -R "$root/frontend/dist/." "$stage/"
    ;;
  *)
    echo "unknown app: $app" >&2
    exit 2
    ;;
esac

mkdir -p "$root/dist"
tar -czf "$root/dist/$app-$version.tar.gz" -C "$stage" .
echo "$root/dist/$app-$version.tar.gz"
