"""Initialize PersonHog changelog metadata in etcd if absent and verify invariant partition settings."""
import base64
import http.client
import json
import os
import sys
import time
import urllib.error
import urllib.parse
import urllib.request


def _redact_url(raw_url):
    if "://" in raw_url:
        scheme, rest = raw_url.split("://", 1)
        if "@" in rest:
            return f"{scheme}://***@{rest.rsplit('@', 1)[1]}"
        return raw_url
    if "@" in raw_url:
        return f"***@{raw_url.rsplit('@', 1)[1]}"
    return raw_url


def _parse_endpoint(raw_url):
    if not raw_url.lower().startswith(("http://", "https://")):
        raise SystemExit(f"ETCD_ENDPOINTS entries must be http(s):// URLs, got {_redact_url(raw_url)!r}")
    try:
        parsed = urllib.parse.urlsplit(raw_url)
        port = parsed.port
    except ValueError:
        raise SystemExit(f"ETCD_ENDPOINTS entry is invalid: {_redact_url(raw_url)!r}") from None
    host = parsed.hostname
    if not host:
        raise SystemExit(f"ETCD_ENDPOINTS entries must be http(s):// URLs, got {_redact_url(raw_url)!r}")
    host_fmt = f"[{host}]" if ":" in host else host
    port_fmt = f":{port}" if port is not None else ""
    clean_url = urllib.parse.urlunsplit((parsed.scheme.lower(), f"{host_fmt}{port_fmt}", parsed.path.rstrip("/"), "", ""))
    auth_payload = None
    if parsed.username is not None or parsed.password is not None:
        user = urllib.parse.unquote(parsed.username or "")
        pw = urllib.parse.unquote(parsed.password or "")
        auth_payload = json.dumps({"name": user, "password": pw}).encode("utf-8")
    return clean_url, auth_payload


partitions = int(os.environ.get("PERSONHOG_PARTITIONS", "1"))
raw_endpoints = [e.strip().rstrip("/") for e in os.environ.get("ETCD_ENDPOINTS", "http://etcd:2379").split(",") if e.strip()]
if not raw_endpoints:
    raise SystemExit("ETCD_ENDPOINTS must contain at least one etcd URL")
endpoints = [_parse_endpoint(e) for e in raw_endpoints]
timeout_seconds = int(os.environ.get("INIT_TIMEOUT_SECONDS", "300"))
expected = {
    "topic": "personhog_updates",
    "partitions": partitions,
    "epoch": 1,
    "writer_group": "personhog-writer",
    "retire_groups": ["personhog-changelog-relay"],
    "draining": [],
}
key = base64.b64encode(b"/personhog/config/changelog").decode()
value = base64.b64encode(json.dumps(expected).encode()).decode()
transaction = {
    "compare": [{"key": key, "target": "VERSION", "result": "EQUAL", "version": "0"}],
    "success": [{"request_put": {"key": key, "value": value}}],
    "failure": [{"request_range": {"key": key}}],
}
payload = json.dumps(transaction).encode()
opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
deadline = time.monotonic() + timeout_seconds
result = None
last_log = float("-inf")
last_fatal_log = float("-inf")
while deadline - time.monotonic() > 0:
    fatal_errors = []
    for base_url, auth_payload in endpoints:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            break
        try:
            req_headers = {"Content-Type": "application/json"}
            if auth_payload is not None:
                auth_request = urllib.request.Request(
                    f"{base_url}/v3/auth/authenticate",
                    data=auth_payload,
                    headers={"Content-Type": "application/json"},
                )
                with opener.open(auth_request, timeout=min(10, max(1, remaining))) as auth_response:
                    auth_loaded = json.load(auth_response)
                token = auth_loaded.get("token") if isinstance(auth_loaded, dict) else None
                if not isinstance(token, str) or not token:
                    raise ValueError("Expected non-empty 'token' from etcd /v3/auth/authenticate")
                req_headers["Authorization"] = token
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    break
            request = urllib.request.Request(
                f"{base_url}/v3/kv/txn",
                data=payload,
                headers=req_headers,
            )
            with opener.open(request, timeout=min(10, max(1, remaining))) as response:
                loaded = json.load(response)
            if not isinstance(loaded, dict):
                raise ValueError(f"Expected JSON object from etcd, got {type(loaded).__name__}")
            result = loaded
            break
        except urllib.error.HTTPError as error:
            body = ""
            try:
                if error.fp is not None:
                    body = error.read(512).decode("utf-8", "replace").strip()
            except (OSError, http.client.HTTPException):
                pass
            finally:
                error.close()
            detail = f" ({body})" if body else ""
            if error.code not in (408, 429) and not 500 <= error.code < 600:
                fatal_errors.append(f"{base_url}: HTTP {error.code}{detail}")
            elif time.monotonic() - last_log >= 30:
                print(f"Waiting for etcd {base_url}: HTTP {error.code}{detail}", file=sys.stderr, flush=True)
                last_log = time.monotonic()
        except (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException, ValueError) as error:
            if time.monotonic() - last_log >= 30:
                print(f"Waiting for etcd {base_url}: {type(error).__name__}: {error}", file=sys.stderr, flush=True)
                last_log = time.monotonic()
    if result is not None:
        break
    if len(fatal_errors) == len(endpoints):
        raise SystemExit(f"All etcd endpoints rejected changelog init: {', '.join(fatal_errors)}")
    if fatal_errors and time.monotonic() - last_fatal_log >= 30:
        print(f"Waiting for etcd (partial fatal errors: {', '.join(fatal_errors)})", file=sys.stderr, flush=True)
        last_fatal_log = time.monotonic()
    time.sleep(min(2, max(0, deadline - time.monotonic())))
else:
    raise TimeoutError(f"PersonHog etcd initialization did not complete within {timeout_seconds} seconds")
if not result.get("succeeded"):
    responses = result.get("responses")
    resp0 = responses[0] if isinstance(responses, list) and responses and isinstance(responses[0], dict) else {}
    rng = resp0.get("response_range") or resp0.get("responseRange")
    kvs = rng.get("kvs") if isinstance(rng, dict) else None
    raw_val = kvs[0].get("value") if isinstance(kvs, list) and kvs and isinstance(kvs[0], dict) else None
    if not raw_val:
        raise SystemExit("PersonHog changelog key /personhog/config/changelog in etcd is empty or malformed")
    try:
        current = json.loads(base64.b64decode(raw_val))
    except (ValueError, TypeError) as exc:
        raise SystemExit(f"PersonHog changelog key /personhog/config/changelog in etcd is not valid JSON: {exc}") from None
    if not isinstance(current, dict):
        raise SystemExit("PersonHog changelog key /personhog/config/changelog in etcd must be a JSON object")
    # Validate invariant fields only; runtime epoch/draining transitions are preserved.
    invariants = ("topic", "partitions", "writer_group", "retire_groups")
    mismatches = {k: (current.get(k), expected[k]) for k in invariants if current.get(k) != expected[k]}
    if mismatches:
        raise SystemExit(
            f"PersonHog changelog config in etcd differs on {mismatches}; "
            "personhog_updates partition changes require a coordinated etcd epoch migration"
        )
print("PersonHog changelog configuration ready", flush=True)
