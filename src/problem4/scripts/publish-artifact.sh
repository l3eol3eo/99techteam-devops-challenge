#!/usr/bin/env bash
set -euo pipefail

: "${ARTIFACT_BUCKET:?}"
app=${1:?usage: publish-artifact.sh <backend|frontend> <version>}
version=${2:?usage: publish-artifact.sh <backend|frontend> <version>}
root=$(cd "$(dirname "$0")/.." && pwd)
key="$app/$version.tar.gz"

if aws s3api head-object --bucket "$ARTIFACT_BUCKET" --key "$key" >/dev/null 2>&1; then
  echo "s3://$ARTIFACT_BUCKET/$key already exists, keeping it"
  exit 0
fi

aws s3api put-object --bucket "$ARTIFACT_BUCKET" --key "$key" \
  --body "$root/dist/$app-$version.tar.gz" --if-none-match '*' >/dev/null
echo "published s3://$ARTIFACT_BUCKET/$key"
