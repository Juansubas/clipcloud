#!/usr/bin/env bash
# ClipCloud - guided demo for the video. Press Enter to go to the next step.
# Usage (Git Bash, from C:\dev\clipcloud):  bash demo.sh samples/podcast_demo.mp4
export MSYS_NO_PATHCONV=1 PYTHONIOENCODING=utf-8
AWS=${AWS:-py -m awscli}
source infra/outputs.env
VIDEO=${1:-samples/podcast_demo.mp4}
JOB=demo-$(date +%H%M%S)
B=$'\e[1;36m'; G=$'\e[1;32m'; N=$'\e[0m'
step() { echo; echo "${B}== $1${N}"; read -r -p "   [Enter]"; }

status() {
  Q=$($AWS sqs get-queue-attributes --queue-url "$QUEUE_URL" --attribute-names ApproximateNumberOfMessages ApproximateNumberOfMessagesNotVisible \
      --query "Attributes.[ApproximateNumberOfMessages,ApproximateNumberOfMessagesNotVisible]" --output text | tr -d '\r')
  S=$($AWS ecs describe-services --cluster "$CLUSTER" --services "$SERVICE" --query "services[0].[desiredCount,runningCount]" --output text | tr -d '\r')
  J=$($AWS dynamodb get-item --table-name "$TABLE" --key "{\"job_id\":{\"S\":\"$JOB\"}}" --query "Item.status.S" --output text 2>/dev/null | tr -d '\r')
  printf "  %s  SQS espera/proceso: %-6s | ECS deseados/corriendo: %-6s | DynamoDB: %s\n" "$(date +%T)" "$(echo $Q | tr ' ' '/')" "$(echo $S | tr ' ' '/')" "${J:-—}"
}

step "1. Estado inicial: 0 trabajadores encendidos (no se paga nada)"
status

step "2. Subo el video a S3 (carpeta uploads/)"
$AWS s3 cp "$VIDEO" "s3://$BUCKET/uploads/$JOB.mp4"

step "3. S3 avisa a SQS; CloudWatch detecta la fila y Auto Scaling enciende trabajadores"
while true; do
  status
  [ "$J" = "DONE" ] && break
  sleep 15
done

step "4. Resultado en S3 (outputs/$JOB/)"
$AWS s3 ls "s3://$BUCKET/outputs/$JOB/"

step "5. Descargo los clips y el reporte"
mkdir -p "demo_out/$JOB"
$AWS s3 cp "s3://$BUCKET/outputs/$JOB/" "demo_out/$JOB/" --recursive --only-show-errors
py -c "
import json,sys
r=json.load(open('demo_out/$JOB/report.json',encoding='utf-8'))
print(f\"  Video de {r['video_seconds']} s -> {r['candidates']} fragmentos evaluados en {r['total_seconds']} s\")
for c in r['clips']:
    print(f\"  {c['file']}: {c['start']:>6}-{c['end']:<6}s  puntaje {c['score']:.2f}  (gancho {c['hook']:.2f}, energía {c['energy']:.2f}, emoción {c['emotion']:.2f})\")
    print('     \"'+c['text'][:110]+'...\"')
"

step "6. Abro los clips"
explorer.exe "demo_out\\$JOB" || true
echo "${G}Listo.${N}"
