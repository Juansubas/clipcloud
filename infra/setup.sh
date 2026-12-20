#!/usr/bin/env bash
# ClipCloud - creates the AWS infrastructure with the AWS CLI (AWS Academy Learner Lab, us-east-1).
# Safe to run again: existing resources are reused.
set -euo pipefail
export MSYS_NO_PATHCONV=1
AWS=${AWS:-aws}
REGION=us-east-1
ACCOUNT=$($AWS sts get-caller-identity --query Account --output text)
ROLE=arn:aws:iam::$ACCOUNT:role/LabRole        # Learner Lab: we can't create IAM roles, we reuse LabRole
BUCKET=clipcloud-$ACCOUNT
QUEUE=clipcloud-jobs
DLQ=clipcloud-jobs-dlq
TABLE=clipcloud-jobs
REPO=clipcloud-worker
CLUSTER=clipcloud
SERVICE=clipcloud-worker
LOGS=/ecs/clipcloud
TMP=infra/.tmp; mkdir -p "$TMP"   # relative path: works for Windows Python too

echo "== S3 bucket (videos in uploads/, clips in outputs/)"
$AWS s3api head-bucket --bucket "$BUCKET" 2>/dev/null || $AWS s3api create-bucket --bucket "$BUCKET" >/dev/null
$AWS s3api put-public-access-block --bucket "$BUCKET" --public-access-block-configuration \
  BlockPublicAcls=true,IgnorePublicAcls=true,BlockPublicPolicy=true,RestrictPublicBuckets=true

echo "== SQS dead-letter queue + job queue (visibility 15 min, 3 tries, then DLQ)"
DLQ_URL=$($AWS sqs create-queue --queue-name "$DLQ" --attributes MessageRetentionPeriod=1209600 --query QueueUrl --output text)
DLQ_ARN=$($AWS sqs get-queue-attributes --queue-url "$DLQ_URL" --attribute-names QueueArn --query Attributes.QueueArn --output text)
QUEUE_URL=$($AWS sqs create-queue --queue-name "$QUEUE" --query QueueUrl --output text)
QUEUE_ARN=$($AWS sqs get-queue-attributes --queue-url "$QUEUE_URL" --attribute-names QueueArn --query Attributes.QueueArn --output text)
cat > "$TMP/q.json" <<EOF
{"VisibilityTimeout":"900","ReceiveMessageWaitTimeSeconds":"20",
 "RedrivePolicy":"{\"deadLetterTargetArn\":\"$DLQ_ARN\",\"maxReceiveCount\":\"3\"}",
 "Policy":"{\"Version\":\"2012-10-17\",\"Statement\":[{\"Effect\":\"Allow\",\"Principal\":{\"Service\":\"s3.amazonaws.com\"},\"Action\":\"sqs:SendMessage\",\"Resource\":\"$QUEUE_ARN\",\"Condition\":{\"ArnLike\":{\"aws:SourceArn\":\"arn:aws:s3:::$BUCKET\"}}}]}"}
EOF
$AWS sqs set-queue-attributes --queue-url "$QUEUE_URL" --attributes "file://$TMP/q.json"

echo "== S3 -> SQS notification for uploads/*.mp4"
cat > "$TMP/n.json" <<EOF
{"QueueConfigurations":[{"QueueArn":"$QUEUE_ARN","Events":["s3:ObjectCreated:*"],
 "Filter":{"Key":{"FilterRules":[{"Name":"prefix","Value":"uploads/"},{"Name":"suffix","Value":".mp4"}]}}}]}
EOF
$AWS s3api put-bucket-notification-configuration --bucket "$BUCKET" --notification-configuration "file://$TMP/n.json"

echo "== DynamoDB table (job status, pay per request)"
$AWS dynamodb describe-table --table-name "$TABLE" >/dev/null 2>&1 || \
  $AWS dynamodb create-table --table-name "$TABLE" --billing-mode PAY_PER_REQUEST \
    --attribute-definitions AttributeName=job_id,AttributeType=S --key-schema AttributeName=job_id,KeyType=HASH >/dev/null

echo "== ECR repository (worker image)"
$AWS ecr describe-repositories --repository-names "$REPO" >/dev/null 2>&1 || \
  $AWS ecr create-repository --repository-name "$REPO" >/dev/null
REPO_URI=$ACCOUNT.dkr.ecr.$REGION.amazonaws.com/$REPO

echo "== ECS cluster + logs"
$AWS ecs create-cluster --cluster-name "$CLUSTER" --capacity-providers FARGATE >/dev/null
$AWS logs create-log-group --log-group-name "$LOGS" 2>/dev/null || true
$AWS logs put-retention-policy --log-group-name "$LOGS" --retention-in-days 14

cat > infra/outputs.env <<EOF
ACCOUNT=$ACCOUNT
ROLE=$ROLE
BUCKET=$BUCKET
QUEUE_URL=$QUEUE_URL
QUEUE_NAME=$QUEUE
DLQ_URL=$DLQ_URL
TABLE=$TABLE
REPO_URI=$REPO_URI
CLUSTER=$CLUSTER
SERVICE=$SERVICE
LOGS=$LOGS
EOF
echo "== done -> infra/outputs.env"
cat infra/outputs.env
