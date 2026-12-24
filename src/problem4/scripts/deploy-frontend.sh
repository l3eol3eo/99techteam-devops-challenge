#!/usr/bin/env bash
set -euo pipefail

: "${SITE_BUCKET:?}"
site=${1:?usage: deploy-frontend.sh <built-site-directory>}

aws s3 sync "$site/assets" "s3://$SITE_BUCKET/assets" \
  --cache-control "public,max-age=31536000,immutable"

aws s3 cp "$site/index.html" "s3://$SITE_BUCKET/index.html" \
  --cache-control "no-cache" --content-type "text/html; charset=utf-8"

aws s3 cp "$site/version.json" "s3://$SITE_BUCKET/version.json" \
  --cache-control "no-cache" --content-type "application/json"

if [ -n "${DISTRIBUTION_ID:-}" ]; then
  aws cloudfront create-invalidation --distribution-id "$DISTRIBUTION_ID" \
    --paths /index.html /version.json --query Invalidation.Id --output text
fi
