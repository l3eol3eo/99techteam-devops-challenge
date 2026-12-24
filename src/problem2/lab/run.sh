#!/usr/bin/env bash
set -eu

cd "$(dirname "$0")"

docker build -q -t problem2-disk-lab . >/dev/null

echo "# a 64 MB tmpfs with 4096 inodes stands in for the 64 GB disk | $(date -u +%Y-%m-%dT%H:%M:%SZ)"

for scenario in baseline logs deleted inodes; do
  docker run --rm --tmpfs /disk:rw,size=64m,nr_inodes=4096 problem2-disk-lab "$scenario"
done
