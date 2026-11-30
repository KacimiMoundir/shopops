import json
import os
import uuid
import datetime

import boto3

dynamodb = boto3.resource("dynamodb")
s3 = boto3.client("s3")


def lambda_handler(event, context):
    table = dynamodb.Table(os.environ["INCIDENTS_TABLE"])
    bucket = os.environ["INCIDENTS_BUCKET"]
    created = []

    for record in event["Records"]:
        alarm = json.loads(record["Sns"]["Message"])
        incident_id = str(uuid.uuid4())
        timestamp = datetime.datetime.now(datetime.timezone.utc).isoformat()

        table.put_item(Item={
            "id": incident_id,
            "timestamp": timestamp,
            "alarm": alarm.get("AlarmName", ""),
            "state": alarm.get("NewStateValue", ""),
            "reason": alarm.get("NewStateReason", ""),
            "region": alarm.get("Region", ""),
        })

        s3.put_object(
            Bucket=bucket,
            Key=f"incidents/{incident_id}.json",
            Body=json.dumps(alarm, indent=2),
            ContentType="application/json",
        )
        created.append(incident_id)

    return {"incidents": created}