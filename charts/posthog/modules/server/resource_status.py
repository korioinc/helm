import http.client
import json
import ssl
import sys
import time
import urllib.error
import urllib.parse
import urllib.request
from pathlib import Path

_RETRY_CODES = (404, 408, 429, 500, 502, 503, 504)
_TRANSIENT_ERRORS = (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException, ValueError)


def _read_http_error(error):
    body = ""
    try:
        if error.fp is not None:
            body = error.read(1024).decode("utf-8", "replace").strip()[:300]
    except (OSError, http.client.HTTPException):
        pass
    finally:
        error.close()
    return body


def _poll(url, credentials, timeout, description, *, paginated=False, limit=50, project=None):
    credentials = Path(credentials)
    context = ssl.create_default_context(cafile=str(credentials / "ca.crt"))
    opener = urllib.request.build_opener(
        urllib.request.ProxyHandler({}), urllib.request.HTTPSHandler(context=context)
    )
    deadline = time.monotonic() + timeout
    consecutive_401 = consecutive_410 = 0
    last_log = float("-inf")
    base_url = f"{url}{'&' if '?' in url else '?'}limit={int(limit)}" if paginated else url

    def log(msg):
        nonlocal last_log
        if time.monotonic() - last_log >= 60:
            print(f"Waiting for {description}: {msg}", file=sys.stderr, flush=True)
            last_log = time.monotonic()

    def get_json(target_url, remaining):
        nonlocal consecutive_401
        # Read the projected token on every GET; long initializations can span rotation.
        token = (credentials / "token").read_text().strip()
        request = urllib.request.Request(target_url, headers={"Authorization": f"Bearer {token}"})
        with opener.open(request, timeout=min(10, remaining)) as response:
            data = json.load(response)
        if not isinstance(data, dict):
            raise ValueError(f"Expected JSON object, got {type(data).__name__}")
        consecutive_401 = 0
        return data

    while (remaining := deadline - time.monotonic()) > 0:
        cont = None
        try:
            if not paginated:
                result = get_json(base_url, remaining)
            else:
                items = []
                result = None
                while (remaining := deadline - time.monotonic()) > 0:
                    page_url = base_url if not cont else f"{base_url}&continue={urllib.parse.quote(cont, safe='')}"
                    page = get_json(page_url, remaining)
                    for raw in (page.get("items") or []):
                        projected = project(raw) if project is not None else raw
                        if projected is not None:
                            items.append(projected)
                    cont = (page.get("metadata") or {}).get("continue") or None
                    if not cont:
                        result = {"items": items}
                        break
        except urllib.error.HTTPError as error:
            body = _read_http_error(error)
            if error.code == 410 and cont:
                consecutive_410 += 1
                if consecutive_410 == 1:
                    continue
                log("HTTP 410 (list continuation expired)")
            elif error.code == 401 and consecutive_401 < 2:
                consecutive_401 += 1
                log("HTTP 401")
            elif error.code in _RETRY_CODES:
                log(f"HTTP {error.code}")
            else:
                detail = f" ({body})" if body else ""
                raise RuntimeError(f"Cannot read {description}: HTTP {error.code}{detail}") from None
        except _TRANSIENT_ERRORS as error:
            log(f"{type(error).__name__}: {error}")
        else:
            if result is not None:
                consecutive_410 = 0
                yield result
        time.sleep(min(5, max(0, deadline - time.monotonic())))


def resource_snapshots(url, credentials, timeout, description):
    """Poll one named Kubernetes resource with its projected credentials."""
    return _poll(url, credentials, timeout, description)


def list_snapshots(url, credentials, timeout, description, limit=50, project=None):
    """Poll a Kubernetes collection using metadata.continue pagination with optional per-item projection."""
    return _poll(url, credentials, timeout, description, paginated=True, limit=limit, project=project)
