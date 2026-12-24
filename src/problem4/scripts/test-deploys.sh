#!/usr/bin/env bash
set -euo pipefail

root=$(cd "$(dirname "$0")/.." && pwd)
network=problem4-test
emulator=problem4-aws
emulator_image=motoserver/moto@sha256:9d6a02f85c40484818cece7a5f54cb27ca4a5eabcfe395c8da1462dcd4997219
cli_image=amazon/aws-cli@sha256:907b541299a1205cec6fb80ac7c4aec3c7bff7159b1cf5e2241a03fe253e60a1
work="$root/dist/test"
v1=1111111111111111111111111111111111111111
v2=2222222222222222222222222222222222222222
pass=0
fail=0

cleanup() {
  docker rm -f "$emulator" >/dev/null 2>&1 || true
  docker network rm "$network" >/dev/null 2>&1 || true
}
trap cleanup EXIT

aws_shell() {
  docker run --rm --network "$network" -v "$root:/work" -w /work \
    -e AWS_ENDPOINT_URL="http://$emulator:5000" -e AWS_ACCESS_KEY_ID=test -e AWS_SECRET_ACCESS_KEY=test \
    -e AWS_DEFAULT_REGION=ap-southeast-1 -e SITE_BUCKET=site -e ARTIFACT_BUCKET=artifacts \
    --entrypoint bash "$cli_image" -c "$1"
}

check() {
  local name=$1
  shift
  if "$@" >/dev/null 2>&1; then
    pass=$((pass + 1))
    echo "PASS  $name"
  else
    fail=$((fail + 1))
    echo "FAIL  $name"
  fi
}

site_has() { aws_shell "aws s3 cp s3://site/$1 - | grep -q '$2'"; }
object_exists() { aws_shell "aws s3api head-object --bucket $1 --key $2"; }
cache_control_is() { aws_shell "[ \"\$(aws s3api head-object --bucket site --key $1 --query CacheControl --output text)\" = '$2' ]"; }

rm -rf "$work"
mkdir -p "$work/v1" "$work/v2"
"$root/scripts/package.sh" frontend "$v1" >/dev/null
tar -xzf "$root/dist/frontend-$v1.tar.gz" -C "$work/v1"
cp -R "$root/frontend" "$work/frontend-v2"
echo 'console.log("second release");' >>"$work/frontend-v2/src/app.js"
VERSION="$v2" node "$work/frontend-v2/build.mjs"
cp -R "$work/frontend-v2/dist/." "$work/v2/"
"$root/scripts/package.sh" backend "$v1" >/dev/null
script1=$(grep -oE 'assets/app\.[0-9a-f]{12}\.js' "$work/v1/index.html")
script2=$(grep -oE 'assets/app\.[0-9a-f]{12}\.js' "$work/v2/index.html")

docker network create "$network" >/dev/null
docker run -d --rm --name "$emulator" --network "$network" "$emulator_image" >/dev/null
for _ in $(seq 1 30); do
  aws_shell 'aws s3 ls' >/dev/null 2>&1 && break
  sleep 1
done
aws_shell 'aws s3 mb s3://site >/dev/null && aws s3 mb s3://artifacts >/dev/null'
distribution=$(aws_shell 'aws cloudfront create-distribution --origin-domain-name site.s3.amazonaws.com --query Distribution.Id --output text')

echo "# AWS API emulator: moto | $(aws_shell 'aws --version' | cut -d' ' -f1) | $(date -u +%Y-%m-%dT%H:%M:%SZ)"

echo "## Frontend: first release"
aws_shell "DISTRIBUTION_ID=$distribution scripts/deploy-frontend.sh dist/test/v1" >/dev/null
check "index.html references the first release's script" site_has index.html "$script1"
check "version.json reports the first release" site_has version.json "$v1"
check "assets are cached for a year and marked immutable" cache_control_is "$script1" "public,max-age=31536000,immutable"
check "index.html is never served from cache without revalidation" cache_control_is index.html "no-cache"
check "CloudFront was asked to invalidate index.html and version.json" \
  aws_shell "id=\$(aws cloudfront list-invalidations --distribution-id $distribution --query 'InvalidationList.Items[0].Id' --output text) && aws cloudfront get-invalidation --distribution-id $distribution --id \$id --query 'Invalidation.InvalidationBatch.Paths.Items' --output text | grep -q '/index.html.*/version.json'"

echo "## Frontend: second release"
aws_shell "DISTRIBUTION_ID=$distribution scripts/deploy-frontend.sh dist/test/v2" >/dev/null
check "index.html references the second release's script" site_has index.html "$script2"
check "the first release's script is still there for pages already open" object_exists site "$script1"

echo "## Frontend: rollback is a deploy of the earlier build"
aws_shell "DISTRIBUTION_ID=$distribution scripts/deploy-frontend.sh dist/test/v1" >/dev/null
check "index.html references the first release's script again" site_has index.html "$script1"
check "version.json reports the first release again" site_has version.json "$v1"
check "the second release's script was not deleted" object_exists site "$script2"

echo "## Artifact store: one immutable artifact per commit"
check "a new artifact is published" aws_shell "scripts/publish-artifact.sh backend $v1 | grep -q published"
check "publishing the same commit again keeps the stored artifact" aws_shell "scripts/publish-artifact.sh backend $v1 | grep -q 'already exists'"
check "a direct overwrite is refused by the conditional write" \
  aws_shell "! aws s3api put-object --bucket artifacts --key backend/$v1.tar.gz --body dist/backend-$v1.tar.gz --if-none-match '*'"

echo "## Backend: the CodeDeploy request"
aws_shell 'aws deploy create-application --application-name backend >/dev/null && aws deploy create-deployment-group --application-name backend --deployment-group-name staging --service-role-arn arn:aws:iam::123456789012:role/codedeploy --ec2-tag-filters Key=app,Value=backend,Type=KEY_AND_VALUE >/dev/null'
check "a version that is not a commit SHA is refused" \
  aws_shell "! CODEDEPLOY_APPLICATION=backend CODEDEPLOY_GROUP=staging VERSION=latest scripts/deploy-backend.sh"
status=0
output=$(aws_shell "CODEDEPLOY_APPLICATION=backend CODEDEPLOY_GROUP=staging VERSION=$v1 DEPLOY_TIMEOUT_SECONDS=6 DEPLOY_POLL_SECONDS=2 scripts/deploy-backend.sh" 2>&1) || status=$?
deployment=$(sed -n 's/^deployment \([^ ]*\) started.*/\1/p' <<<"$output")
check "CodeDeploy receives a one-at-a-time rollout of this commit's artifact with automatic rollback" \
  aws_shell "aws deploy get-deployment --deployment-id $deployment --query 'deploymentInfo.[deploymentConfigName,revision.s3Location.key,autoRollbackConfiguration.enabled]' --output text | grep -q \"CodeDeployDefault.OneAtATime.*backend/$v1.tar.gz.*True\""
check "a rollout that never finishes fails the job after its timeout" grep -q "timed out" <<<"$output"
check "and the script exits with an error" test "$status" -ne 0

echo "result: $pass passed, $fail failed"
[ "$fail" -eq 0 ]
