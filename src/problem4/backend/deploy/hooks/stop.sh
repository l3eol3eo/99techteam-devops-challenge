#!/usr/bin/env bash
set -euo pipefail

systemctl stop backend 2>/dev/null || true
