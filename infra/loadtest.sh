#!/usr/bin/env bash
# ClipCloud - load test: upload N videos at once and record how the system scales.
# Output: results/loadtest_<N>.csv (time series) and results/jobs_<N>.csv (per video)
set -euo pipefail
export MSYS_NO_PATHCONV=1
AWS=${AWS:-aws}
source infra/outputs.env
N=${1:-10}
TAG=${3:-}   # optional run label, e.g. "b"
VIDEO=${2:-samples/podcast_demo.mp4}
mkdir -p results
TS=results/loadtest_$N$TAG.csv
JOBS=results/jobs_$N$TAG.csv
echo "t_seconds,waiting,in_process,desired_workers,running_workers,done" > "$TS"

T0=$(date +%s)
for i in $(seq -w 1 "$N"); do
  $AWS s3 cp "$VIDEO" "s3://$BUCKET/uploads/load${N}${TAG}_$i.mp4" --only-show-errors &
done
wait
echo "uploaded $N videos in $(( $(date +%s) - T0 )) s"

while true; do
  read -r W P < <($AWS sqs get-queue-attributes --queue-url "$QUEUE_URL" \
    --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
    --query "Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]" --output text | tr -d "\r")
  read -r D R < <($AWS ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" \
    --query "services[0].[desiredCount,runningCount]" --output text | tr -d "\r")
  DONE=$($AWS dynamodb scan --table-name "$TABLE" --filter-expression "begins_with(job_id,:p) AND #s = :d" \
    --expression-attribute-names '{"#s":"status"}' \
    --expression-attribute-values "{\":p\":{\"S\":\"load${N}${TAG}_\"},\":d\":{\"S\":\"DONE\"}}" --select COUNT --query Count --output text | tr -d "\r")
  T=$(( $(date +%s) - T0 ))
  echo "$T,$W,$P,$D,$R,$DONE" | tee -a "$TS"
  if [ "$DONE" -ge "$N" ] && [ "$R" -eq 0 ]; then break; fi
  if [ "$T" -gt 2400 ]; then echo "timeout"; break; fi
  sleep 15
done

echo "job_id,worker,processing_seconds,finished_epoch" > "$JOBS"
$AWS dynamodb scan --table-name "$TABLE" --filter-expression "begins_with(job_id,:p)" \
  --expression-attribute-values "{\":p\":{\"S\":\"load${N}${TAG}_\"}}" \
  --query "Items[].[job_id.S,worker.S,seconds.S,updated_at.N]" --output text | tr '\t' ',' | sort >> "$JOBS"
echo "start_epoch=$T0" >> "$JOBS.meta"
echo "== done: $TS  $JOBS"
