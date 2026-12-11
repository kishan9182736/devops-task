#!/usr/bin/env bash
#
# deploy.sh - deploy a container image, smoke test /health, roll back on failure.
# Usage: deploy.sh <image>
# Optional environment variables: CONTAINER_NAME, HOST_PORT, ENVIRONMENT, LOG_LEVEL,
#   SKIP_PULL (true for local images), HEALTH_RETRIES, HEALTH_DELAY,
#   AWSLOGS_GROUP and AWS_REGION (ship container logs to CloudWatch).
# Exit codes: 0 deployed, 1 failed (rolled back if possible), 3 usage error.
set -euo pipefail

IMAGE=${1:-}
if [[ -z $IMAGE ]]; then
  echo "Usage: $0 <image>" >&2
  exit 3
fi

NAME=${CONTAINER_NAME:-devops-task}
PORT=${HOST_PORT:-8080}
ENVIRONMENT=${ENVIRONMENT:-staging}
LOG_LEVEL=${LOG_LEVEL:-INFO}
SKIP_PULL=${SKIP_PULL:-false}
RETRIES=${HEALTH_RETRIES:-15}
DELAY=${HEALTH_DELAY:-2}

log_args=()
if [[ -n ${AWSLOGS_GROUP:-} ]]; then
  log_args=(--log-driver awslogs
    --log-opt "awslogs-region=${AWS_REGION:?AWS_REGION is required with AWSLOGS_GROUP}"
    --log-opt "awslogs-group=$AWSLOGS_GROUP")
fi

start_container() {
  docker rm -f "$NAME" > /dev/null 2>&1 || true
  docker run -d --name "$NAME" --restart unless-stopped \
    -p "$PORT:8000" \
    -e "ENVIRONMENT=$ENVIRONMENT" -e "LOG_LEVEL=$LOG_LEVEL" \
    "${log_args[@]}" "$1" > /dev/null
}

smoke_test() {
  local i
  for (( i = 1; i <= RETRIES; i++ )); do
    if curl -fsS --max-time 3 "http://127.0.0.1:$PORT/health" > /dev/null 2>&1; then
      echo "Smoke test passed (attempt $i)"
      return 0
    fi
    sleep "$DELAY"
  done
  echo "Smoke test FAILED after $RETRIES attempts" >&2
  return 1
}

PREVIOUS=$(docker inspect -f '{{.Config.Image}}' "$NAME" 2> /dev/null || true)
echo "Previous image: ${PREVIOUS:-none}"
echo "New image:      $IMAGE"

if [[ $SKIP_PULL != true ]]; then
  docker pull "$IMAGE"
fi
start_container "$IMAGE"

if smoke_test; then
  echo "Deployed $IMAGE"
  exit 0
fi

echo "Deployment of $IMAGE failed; rolling back" >&2
docker logs --tail 20 "$NAME" >&2 || true
if [[ -z $PREVIOUS ]]; then
  echo "No previous image to roll back to" >&2
  exit 1
fi
start_container "$PREVIOUS"
if smoke_test; then
  echo "Rolled back to $PREVIOUS" >&2
else
  echo "ROLLBACK FAILED" >&2
fi
exit 1
