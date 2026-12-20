#!/usr/bin/env bash
# ClipCloud - turn the workers on/off to save Learner Lab credits.
#   bash infra/power.sh off   -> 0 workers, Auto Scaling cannot start any (no cost)
#   bash infra/power.sh on    -> Auto Scaling may use 0..5 workers again
set -euo pipefail
export MSYS_NO_PATHCONV=1
AWS=${AWS:-aws}
source infra/outputs.env
RID="service/$CLUSTER/$SERVICE"
case "${1:-}" in
  off) $AWS application-autoscaling register-scalable-target --service-namespace ecs \
         --scalable-dimension ecs:service:DesiredCount --resource-id "$RID" --min-capacity 0 --max-capacity 0
       $AWS ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --desired-count 0 >/dev/null
       echo "workers OFF" ;;
  on)  $AWS application-autoscaling register-scalable-target --service-namespace ecs \
         --scalable-dimension ecs:service:DesiredCount --resource-id "$RID" --min-capacity 0 --max-capacity "${MAX_WORKERS:-5}"
       echo "workers ON (Auto Scaling 0..${MAX_WORKERS:-5})" ;;
  *)   echo "usage: $0 on|off"; exit 1 ;;
esac
