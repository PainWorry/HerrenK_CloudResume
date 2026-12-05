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


def _mine(voter):
    item = ddb.get_item(TableName=TABLE, Key={"pk": {"S": voter}}).get("Item", {})
    return item.get("r", {}).get("S")


def _state(voter):
    counts = ddb.get_item(TableName=TABLE, Key={"pk": {"S": "counts"}}).get("Item", {})
    return {
        "counts": {r: int(counts.get(r, {}).get("N", "0")) for r in REACTIONS},
        "mine": _mine(voter),
    }


def _count(changes):
    """One update on the counts item: {"like": -1, "love": 1}."""
    names = {f"#c{i}": r for i, r in enumerate(changes)}
    values = {f":v{i}": {"N": str(d)} for i, d in enumerate(changes.values())}
    expr = "ADD " + ", ".join(f"#c{i} :v{i}" for i in range(len(changes)))
    return {
        "Update": {
            "TableName": TABLE,
            "Key": {"pk": {"S": "counts"}},
            "UpdateExpression": expr,
            "ExpressionAttributeNames": names,
            "ExpressionAttributeValues": values,
        }
    }


def _vote_ops(voter, old, new):
    """Writes for: add (old None), remove (new None), or switch. Conditions on
    the vote item keep one reaction per IP even with parallel clicks."""
    key = {"pk": {"S": voter}}
    if old is None:
        vote = {
            "Put": {
                "TableName": TABLE,
                "Item": {**key, "r": {"S": new}},
                "ConditionExpression": "attribute_not_exists(pk)",
            }
        }
        return [vote, _count({new: 1})]
    cond = {"ConditionExpression": "#r = :old", "ExpressionAttributeNames": {"#r": "r"}}
    if new is None:
        vote = {
            "Delete": {
                "TableName": TABLE,
                "Key": key,
                **cond,
                "ExpressionAttributeValues": {":old": {"S": old}},
            }
        }
        return [vote, _count({old: -1})]
    vote = {
        "Update": {
            "TableName": TABLE,
            "Key": key,
            "UpdateExpression": "SET #r = :new",
            **cond,
            "ExpressionAttributeValues": {":old": {"S": old}, ":new": {"S": new}},
        }
    }
    return [vote, _count({old: -1, new: 1})]


def lambda_handler(event, context):
    """GET: counts + this IP's reaction.
    POST {"r": "like"}: add, switch, or (same reaction again) remove.
    POST {"r": null}: remove. One reaction per IP at any time."""
    voter = _voter_key(event)
    method = event.get("requestContext", {}).get("http", {}).get("method", "GET")
    try:
        if method == "POST":
            try:
                r = json.loads(event.get("body") or "{}").get("r")
            except (ValueError, AttributeError):
                return _resp(400, {"error": "bad request"})
            if r is not None and r not in REACTIONS:
                return _resp(400, {"error": "unknown reaction"})
            old = _mine(voter)
            new = None if r == old else r  # same button again = unclick
            if old != new:
                try:
                    ddb.transact_write_items(TransactItems=_vote_ops(voter, old, new))
                except ClientError as exc:
                    if exc.response["Error"]["Code"] == "TransactionCanceledException":
                        return _resp(409, {"error": "changed meanwhile, retry", **_state(voter)})
                    raise
        return _resp(200, _state(voter))
    except Exception as exc:  # log the real error, return a generic one
        print(f"reactions failed: {exc}")
        return _resp(500, {"error": "reactions unavailable"})
