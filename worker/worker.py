"""ClipCloud worker: reads jobs from SQS, processes the video, saves clips to S3.

Flow:  S3 (uploads/) --event--> SQS --> this worker --> S3 (outputs/<job>/) + DynamoDB
If the worker dies in the middle, the message is NOT deleted, so after the
visibility timeout SQS gives it to another worker (fault tolerance).
"""
from __future__ import annotations

import json
import logging
import os
import socket
import tempfile
import time
import urllib.parse
from pathlib import Path

import boto3

from pipeline import process

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("worker")

REGION = os.getenv("AWS_REGION", "us-east-1")
QUEUE_URL = os.environ["QUEUE_URL"]
TABLE = os.getenv("TABLE_NAME", "clipcloud-jobs")
OUT_PREFIX = os.getenv("OUTPUT_PREFIX", "outputs/")
WORKER_ID = os.getenv("HOSTNAME", socket.gethostname())

sqs = boto3.client("sqs", region_name=REGION)
s3 = boto3.client("s3", region_name=REGION)
table = boto3.resource("dynamodb", region_name=REGION).Table(TABLE)


def set_status(job_id: str, status: str, **extra) -> None:
    item = {"job_id": job_id, "status": status, "worker": WORKER_ID,
            "updated_at": int(time.time()), **extra}
    table.put_item(Item=json.loads(json.dumps(item), parse_float=str))  # DynamoDB: no floats


def handle(bucket: str, key: str) -> None:
    job_id = Path(key).stem
    set_status(job_id, "PROCESSING", input=f"s3://{bucket}/{key}")
    t0 = time.time()
    with tempfile.TemporaryDirectory() as tmp:
        video = Path(tmp) / Path(key).name
        s3.download_file(bucket, key, str(video))
        report = process(video, Path(tmp) / "out")
        for f in (Path(tmp) / "out").iterdir():
            s3.upload_file(str(f), bucket, f"{OUT_PREFIX}{job_id}/{f.name}")
    set_status(job_id, "DONE", seconds=round(time.time() - t0, 1),
               video_seconds=report["video_seconds"],
               clips=[f"s3://{bucket}/{OUT_PREFIX}{job_id}/{c['file']}" for c in report["clips"]])
    log.info("job %s done in %.1fs", job_id, time.time() - t0)


def main() -> None:
    log.info("worker %s listening on %s", WORKER_ID, QUEUE_URL)
    while True:
        resp = sqs.receive_message(QueueUrl=QUEUE_URL, MaxNumberOfMessages=1, WaitTimeSeconds=20)
        for msg in resp.get("Messages", []):
            body = json.loads(msg["Body"])
            ok = True
            for rec in body.get("Records", []):  # S3 event (TestEvent has no Records)
                bucket = rec["s3"]["bucket"]["name"]
                key = urllib.parse.unquote_plus(rec["s3"]["object"]["key"])
                try:
                    handle(bucket, key)
                except Exception:
                    log.exception("job failed: %s", key)
                    set_status(Path(key).stem, "FAILED")
                    ok = False
            if ok:
                sqs.delete_message(QueueUrl=QUEUE_URL, ReceiptHandle=msg["ReceiptHandle"])
            # if not ok, the message stays: SQS retries it later (then dead-letter queue)


if __name__ == "__main__":
    main()
