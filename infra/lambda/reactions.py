import hashlib
import json
import os

import boto3
from botocore.exceptions import ClientError

TABLE = os.environ["TABLE_NAME"]
SALT = os.environ["IP_SALT"]
REACTIONS = ("like", "love", "haha", "wow", "sad", "angry")

ddb = boto3.client("dynamodb")


def _resp(status, body):
    return {
        "statusCode": status,
        "headers": {"Content-Type": "application/json"},
        "body": json.dumps(body),
    }


def _voter_key(event):
    """Salted hash of the caller IP. The raw IP is never stored or logged."""
    ip = event.get("requestContext", {}).get("http", {}).get("sourceIp", "")
    return "vote#" + hashlib.sha256((SALT + ip).encode()).hexdigest()


def _state(voter):
    counts = ddb.get_item(TableName=TABLE, Key={"pk": {"S": "counts"}}).get("Item", {})
    mine = ddb.get_item(TableName=TABLE, Key={"pk": {"S": voter}}).get("Item", {})
    return {
        "counts": {r: int(counts.get(r, {}).get("N", "0")) for r in REACTIONS},
        "mine": mine.get("r", {}).get("S"),
    }


def lambda_handler(event, context):
    """GET: counts + this IP's reaction. POST {"r": "like"}: one reaction per IP."""
    voter = _voter_key(event)
    method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
    try:
        if method == "POST":
            try:
                r = json.loads(event.get("body") or "{}").get("r")
            except (ValueError, AttributeError):
                r = None
            if r not in REACTIONS:
                return _resp(400, {"error": "unknown reaction"})
            try:
                # Both writes succeed together, or neither does.
                ddb.transact_write_items(
                    TransactItems=[
                        {
                            "Put": {
                                "TableName": TABLE,
                                "Item": {"pk": {"S": voter}, "r": {"S": r}},
                                "ConditionExpression": "attribute_not_exists(pk)",
                            }
                        },
                        {
                            "Update": {
                                "TableName": TABLE,
                                "Key": {"pk": {"S": "counts"}},
                                "UpdateExpression": "ADD #r :one",
                                "ExpressionAttributeNames": {"#r": r},
                                "ExpressionAttributeValues": {":one": {"N": "1"}},
                            }
                        },
                    ]
                )
            except ClientError as exc:
                if exc.response["Error"]["Code"] == "TransactionCanceledException":
                    return _resp(409, {"error": "already reacted", **_state(voter)})
                raise
        return _resp(200, _state(voter))
    except Exception as exc:  # log the real error, return a generic one
        print(f"reactions failed: {exc}")
        return _resp(500, {"error": "reactions unavailable"})
