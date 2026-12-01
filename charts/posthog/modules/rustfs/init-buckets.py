"""Create the application buckets and apply optional lifecycle policies before migrations start."""
import json
import os
import sys
import time

import boto3
from botocore.config import Config
from botocore.exceptions import (
    ClientError,
    ConnectionError,
    HTTPClientError,
    IncompleteReadError,
    ResponseStreamingError,
)
from botocore.parsers import ResponseParserError


def _http_status(error):
    return int(((error.response or {}).get("ResponseMetadata") or {}).get("HTTPStatusCode") or 0)


def _error_code(error):
    return ((error.response or {}).get("Error") or {}).get("Code") or str(_http_status(error))

BUCKETS = (
    ("general", "posthog"),
    ("aiBlobs", "ai-blobs"),
    ("replay", "posthog-replay"),
    ("dataWarehouse", "data-warehouse"),
    ("dags", "posthog-dags"),
)


def _parse_positive_days(value, field):
    if value is None:
        return None
    if isinstance(value, bool):
        raise ValueError(f"rustfs.lifecycle.{field} must be a positive integer, got {value!r}")
    if isinstance(value, str):
        value = value.strip()
        if not value:
            return None
        if not (value.isascii() and value.isdigit()):
            raise ValueError(f"rustfs.lifecycle.{field} must be a positive integer, got {value!r}")
        value = int(value)
    if not isinstance(value, int) or value <= 0:
        raise ValueError(f"rustfs.lifecycle.{field} must be a positive integer, got {value!r}")
    return value


def lifecycle_rules(config, key):
    if config is None:
        return []
    if not isinstance(config, dict):
        raise ValueError(f"rustfs.lifecycle must be a JSON object, got {type(config).__name__}")
    rules = []
    mpu_days = _parse_positive_days(config.get("abortIncompleteMultipartUploadDays"), "abortIncompleteMultipartUploadDays")
    if mpu_days is not None:
        rules.append({
            "ID": "abort-incomplete-multipart-uploads",
            "Status": "Enabled",
            "Filter": {"Prefix": ""},
            "AbortIncompleteMultipartUpload": {"DaysAfterInitiation": mpu_days},
        })
    extract_days = _parse_positive_days(
        config.get("dataWarehouseExtractExpirationDays"),
        "dataWarehouseExtractExpirationDays",
    )
    if key == "dataWarehouse" and extract_days is not None:
        rules.append({
            "ID": "expire-data-pipelines-extract",
            "Status": "Enabled",
            "Filter": {"Prefix": "data_pipelines_extract/"},
            "Expiration": {"Days": extract_days},
        })
    exp_map = config.get("expirationDays")
    if exp_map is not None and not isinstance(exp_map, dict):
        raise ValueError(f"rustfs.lifecycle.expirationDays must be a JSON object, got {type(exp_map).__name__}")
    exp_days = _parse_positive_days((exp_map or {}).get(key), f"expirationDays.{key}")
    if exp_days is not None:
        rules.append({
            "ID": "expire-objects",
            "Status": "Enabled",
            "Filter": {"Prefix": ""},
            "Expiration": {"Days": exp_days},
        })
    return rules


def ensure_bucket(client, bucket, rules, deadline, skip_lifecycle=False):
    last_log = float("-inf")
    while time.monotonic() < deadline:
        try:
            try:
                client.head_bucket(Bucket=bucket)
            except ClientError as error:
                if _http_status(error) != 404:
                    raise
                try:
                    client.create_bucket(Bucket=bucket)
                except ClientError as create_error:
                    # Another initializer may have created it after our HEAD request.
                    if _error_code(create_error) not in ("BucketAlreadyOwnedByYou", "BucketAlreadyExists"):
                        raise
                client.head_bucket(Bucket=bucket)
            if not skip_lifecycle:
                if rules:
                    client.put_bucket_lifecycle_configuration(
                        Bucket=bucket,
                        LifecycleConfiguration={"Rules": rules},
                    )
                else:
                    try:
                        client.delete_bucket_lifecycle(Bucket=bucket)
                    except ClientError as del_error:
                        if _http_status(del_error) != 404 and _error_code(del_error) != "NoSuchLifecycleConfiguration":
                            raise
            print(f"Bucket ready: {bucket}", flush=True)
            return
        except ClientError as error:
            status = _http_status(error)
            if status and status < 500 and status not in (408, 429):
                raise RuntimeError(f"Bucket initialization rejected for {bucket}: {_error_code(error)}") from None
            if time.monotonic() - last_log >= 30:
                print(f"Waiting for RustFS bucket {bucket}: HTTP {status}", file=sys.stderr, flush=True)
                last_log = time.monotonic()
        except (ConnectionError, HTTPClientError, IncompleteReadError, ResponseParserError, ResponseStreamingError, OSError) as error:
            if time.monotonic() - last_log >= 30:
                print(f"Waiting for RustFS bucket {bucket}: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
                last_log = time.monotonic()
        time.sleep(min(2, max(0, deadline - time.monotonic())))
    raise RuntimeError(f"Object storage did not become ready for bucket {bucket}")


def main():
    for env_var in (
        "HTTP_PROXY", "http_proxy", "HTTPS_PROXY", "https_proxy", "ALL_PROXY", "all_proxy",
        "AWS_PROFILE", "AWS_DEFAULT_PROFILE", "AWS_CONFIG_FILE", "AWS_SHARED_CREDENTIALS_FILE",
        "AWS_USE_FIPS_ENDPOINT", "AWS_USE_DUALSTACK_ENDPOINT",
    ):
        os.environ.pop(env_var, None)
    os.environ["NO_PROXY"] = "*"
    os.environ["no_proxy"] = "*"
    timeout_seconds = int(os.environ.get("INIT_TIMEOUT_SECONDS", "300"))
    skip_lifecycle = os.environ.get("RUSTFS_SKIP_LIFECYCLE", "").lower() == "true"
    lifecycle_cfg = {} if skip_lifecycle else json.loads(os.environ.get("RUSTFS_LIFECYCLE_JSON") or "{}")
    bucket_rules = [(bucket, [] if skip_lifecycle else lifecycle_rules(lifecycle_cfg, key)) for key, bucket in BUCKETS]
    deadline = time.monotonic() + timeout_seconds
    client = boto3.client(
        "s3",
        endpoint_url=os.environ["OBJECT_STORAGE_ENDPOINT"],
        aws_access_key_id=os.environ["OBJECT_STORAGE_ACCESS_KEY_ID"],
        aws_secret_access_key=os.environ["OBJECT_STORAGE_SECRET_ACCESS_KEY"],
        region_name="us-east-1",
        config=Config(signature_version="s3v4", s3={"addressing_style": "path"},
                      connect_timeout=2, read_timeout=5, retries={"max_attempts": 0}),
    )
    for bucket, rules in bucket_rules:
        ensure_bucket(client, bucket, rules, deadline, skip_lifecycle=skip_lifecycle)


if __name__ == "__main__":
    main()
