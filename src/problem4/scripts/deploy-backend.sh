#!/usr/bin/env bash
set -euo pipefail

: "${CODEDEPLOY_APPLICATION:?}" "${CODEDEPLOY_GROUP:?}" "${ARTIFACT_BUCKET:?}" "${VERSION:?}"
timeout=${DEPLOY_TIMEOUT_SECONDS:-1800}
poll=${DEPLOY_POLL_SECONDS:-15}

if ! [[ "$VERSION" =~ ^[0-9a-f]{40}$ ]]; then
  echo "VERSION must be a full commit SHA" >&2
  exit 2
fi

deployment=$(aws deploy create-deployment \
  --application-name "$CODEDEPLOY_APPLICATION" \
  --deployment-group-name "$CODEDEPLOY_GROUP" \
  --deployment-config-name CodeDeployDefault.OneAtATime \
  --s3-location "bucket=$ARTIFACT_BUCKET,key=backend/$VERSION.tar.gz,bundleType=tgz" \
  --auto-rollback-configuration "enabled=true,events=DEPLOYMENT_FAILURE,DEPLOYMENT_STOP_ON_ALARM" \
  --description "$VERSION" \
  --query deploymentId --output text)

echo "deployment $deployment started for $VERSION"

while true; do
  status=$(aws deploy get-deployment --deployment-id "$deployment" --query deploymentInfo.status --output text)

  case "$status" in
    Succeeded)
      echo "deployment $deployment succeeded"
      exit 0
      ;;
    Failed | Stopped)
      aws deploy get-deployment --deployment-id "$deployment" \
        --query 'deploymentInfo.{status:status,error:errorInformation,rollback:rollbackInfo}' --output json
      exit 1
      ;;
  esac

  if [ "$SECONDS" -ge "$timeout" ]; then
    echo "deployment $deployment timed out in status $status, stopping it" >&2
    aws deploy stop-deployment --deployment-id "$deployment" --auto-rollback-enabled >/dev/null || true
    exit 1
  fi

  sleep "$poll"
done
