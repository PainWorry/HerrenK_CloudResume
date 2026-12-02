import json
import os

import boto3

TABLE = os.environ["TABLE_NAME"]
ALLOWED_ORIGIN = os.environ.get("ALLOWED_ORIGIN", "")

table = boto3.resource("dynamodb").Table(TABLE)


def lambda_handler(event, context):
    """Increment and return the page view counter."""
    try:
        resp = table.update_item(
            Key={"id": "0"},
            UpdateExpression="ADD #v :inc",
            ExpressionAttributeNames={"#v": "views"},  # "views" needs a placeholder
            ExpressionAttributeValues={":inc": 1},
            ReturnValues="UPDATED_NEW",
        )
        body = {"views": int(resp["Attributes"]["views"])}
        status = 200
    except Exception as exc:  # log the real error, return a generic one
        print(f"counter update failed: {exc}")
        body, status = {"error": "counter unavailable"}, 500
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json"},
        "body": json.dumps(body),
    }
