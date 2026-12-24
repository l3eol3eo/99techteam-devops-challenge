#!/usr/bin/env bash
set -euo pipefail

incoming=/opt/backend/releases/incoming
version=$(cat "$incoming/VERSION")
release=/opt/backend/releases/$version

id -u backend >/dev/null 2>&1 || useradd --system --no-create-home --shell /usr/sbin/nologin backend

rm -rf "$release"
mv "$incoming" "$release"
chown -R root:root "$release"
ln -sfn "$release" /opt/backend/current

install -m 0644 "$release/deploy/backend.service" /etc/systemd/system/backend.service
systemctl daemon-reload
systemctl enable backend

find /opt/backend/releases -mindepth 1 -maxdepth 1 -type d -printf '%T@ %p\n' | sort -rn | tail -n +6 | cut -d' ' -f2- | xargs -r rm -rf
