#!/usr/bin/env bash
# ClipCloud - ECS Fargate service + Auto Scaling driven by the SQS queue.
# Run after infra/setup.sh and after pushing the image to ECR.
set -euo pipefail
export MSYS_NO_PATHCONV=1
AWS=${AWS:-aws}
source infra/outputs.env
IMAGE_TAG=${IMAGE_TAG:-latest}
MAX_WORKERS=${MAX_WORKERS:-5}
TMP=infra/.tmp; mkdir -p "$TMP"

# Two subnets in two Availability Zones (fault tolerance). Public subnets + public IP = no NAT Gateway cost.
SUBNETS=$($AWS ec2 describe-subnets --filters Name=default-for-az,Values=true \
  Name=availability-zone,Values=us-east-1a,us-east-1b --query "Subnets[].SubnetId" --output text | tr '\t' ',')
echo "subnets: $SUBNETS"

echo "== Task definition: 2 vCPU, 4 GB, LabRole for pulling the image and for S3/SQS/DynamoDB"
cat > "$TMP/task.json" <<EOF
{"family":"clipcloud-worker","networkMode":"awsvpc","requiresCompatibilities":["FARGATE"],
 "cpu":"2048","memory":"4096","executionRoleArn":"$ROLE","taskRoleArn":"$ROLE",
 "runtimePlatform":{"cpuArchitecture":"X86_64","operatingSystemFamily":"LINUX"},
 "containerDefinitions":[{"name":"worker","image":"$REPO_URI:$IMAGE_TAG","essential":true,
   "environment":[{"name":"QUEUE_URL","value":"$QUEUE_URL"},{"name":"TABLE_NAME","value":"$TABLE"},
                  {"name":"AWS_REGION","value":"us-east-1"}],
   "logConfiguration":{"logDriver":"awslogs","options":{"awslogs-group":"$LOGS",
     "awslogs-region":"us-east-1","awslogs-stream-prefix":"worker"}}}]}
EOF
TD=$($AWS ecs register-task-definition --cli-input-json "file://$TMP/task.json" \
  --query taskDefinition.taskDefinitionArn --output text)
echo "task definition: $TD"

echo "== Service (starts with 0 workers: Auto Scaling turns them on when videos arrive)"
NET="awsvpcConfiguration={subnets=[$SUBNETS],assignPublicIp=ENABLED}"
if [ "$($AWS ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query "services[0].status" --output text)" = "ACTIVE" ]; then
  $AWS ecs update-service --cluster "$CLUSTER" --service "$SERVICE" --task-definition "$TD" >/dev/null
else
  $AWS ecs create-service --cluster "$CLUSTER" --service-name "$SERVICE" --task-definition "$TD" \
    --desired-count 0 --launch-type FARGATE --network-configuration "$NET" \
    --deployment-configuration "minimumHealthyPercent=0,maximumPercent=200" >/dev/null
fi

echo "== Auto Scaling: 0..$MAX_WORKERS workers"
RID="service/$CLUSTER/$SERVICE"
$AWS application-autoscaling register-scalable-target --service-namespace ecs \
  --scalable-dimension ecs:service:DesiredCount --resource-id "$RID" \
  --min-capacity 0 --max-capacity "$MAX_WORKERS"

# Scale OUT: while videos are waiting, add workers in proportion to the backlog:
#   1-2 waiting -> +1, 3-5 -> +3, 6+ -> +5  (v2, after load test 1 showed +1/+2 was too slow)
# Cooldown 120 s: a new worker needs ~1-2 min to download the 4 GB image before it helps.
cat > "$TMP/out.json" <<EOF
{"AdjustmentType":"ChangeInCapacity","Cooldown":120,"MetricAggregationType":"Maximum",
 "StepAdjustments":[{"MetricIntervalLowerBound":0,"MetricIntervalUpperBound":2,"ScalingAdjustment":1},
                    {"MetricIntervalLowerBound":2,"MetricIntervalUpperBound":5,"ScalingAdjustment":3},
                    {"MetricIntervalLowerBound":5,"ScalingAdjustment":5}]}
EOF
OUT_ARN=$($AWS application-autoscaling put-scaling-policy --service-namespace ecs \
  --scalable-dimension ecs:service:DesiredCount --resource-id "$RID" --policy-name clipcloud-scale-out \
  --policy-type StepScaling --step-scaling-policy-configuration "file://$TMP/out.json" --query PolicyARN --output text)
$AWS cloudwatch put-metric-alarm --alarm-name clipcloud-queue-has-videos \
  --namespace AWS/SQS --metric-name ApproximateNumberOfMessagesVisible --dimensions Name=QueueName,Value="$QUEUE_NAME" \
  --statistic Maximum --period 60 --evaluation-periods 1 --threshold 1 \
  --comparison-operator GreaterThanOrEqualToThreshold --treat-missing-data notBreaching --alarm-actions "$OUT_ARN"

# Scale IN: when nothing is waiting AND nothing is being processed for 3 minutes, go back to 0 workers
cat > "$TMP/in.json" <<EOF
{"AdjustmentType":"ExactCapacity","Cooldown":60,"MetricAggregationType":"Maximum",
 "StepAdjustments":[{"MetricIntervalUpperBound":0,"ScalingAdjustment":0}]}
EOF
IN_ARN=$($AWS application-autoscaling put-scaling-policy --service-namespace ecs \
  --scalable-dimension ecs:service:DesiredCount --resource-id "$RID" --policy-name clipcloud-scale-in \
  --policy-type StepScaling --step-scaling-policy-configuration "file://$TMP/in.json" --query PolicyARN --output text)
cat > "$TMP/in-metrics.json" <<EOF
[{"Id":"visible","ReturnData":false,"MetricStat":{"Metric":{"Namespace":"AWS/SQS","MetricName":"ApproximateNumberOfMessagesVisible","Dimensions":[{"Name":"QueueName","Value":"$QUEUE_NAME"}]},"Period":60,"Stat":"Maximum"}},
 {"Id":"inflight","ReturnData":false,"MetricStat":{"Metric":{"Namespace":"AWS/SQS","MetricName":"ApproximateNumberOfMessagesNotVisible","Dimensions":[{"Name":"QueueName","Value":"$QUEUE_NAME"}]},"Period":60,"Stat":"Maximum"}},
 {"Id":"total","Expression":"visible + inflight","Label":"videos waiting + in process","ReturnData":true}]
EOF
$AWS cloudwatch put-metric-alarm --alarm-name clipcloud-queue-empty \
  --metrics "file://$TMP/in-metrics.json" --evaluation-periods 3 --threshold 0 \
  --comparison-operator LessThanOrEqualToThreshold --treat-missing-data breaching --alarm-actions "$IN_ARN"

echo "== done. Upload a video with:  aws s3 cp video.mp4 s3://$BUCKET/uploads/"
