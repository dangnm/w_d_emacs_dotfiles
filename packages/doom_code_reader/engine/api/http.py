"""A small HTTPS client for the model APIs, on the Python standard library only.

The API backend needs no provider SDK, so a device with nothing but Python can run it. A call is one POST of
JSON, and its reply is one JSON object. The call runs in a worker thread, so the event loop is not blocked.

TLS uses the default verify paths of OpenSSL. On Android there are no system CA files, so the app points
``SSL_CERT_FILE`` at the CA bundle it ships.
"""

from __future__ import annotations

import asyncio
import json
import logging
import os
import socket
import time
import urllib.error
import urllib.parse
import urllib.request
from typing import Any

# The most of an error reply that is kept. A provider's error text is short; this keeps a bad reply small.
_ERROR_BODY_LIMIT = 4096

# A proxy for the model API calls, as http://host:port. Only these calls use it; git and other tools do not.
PROXY_VAR = "DOOM_CODE_READER_PROXY"

log = logging.getLogger(__name__)


class HttpError(Exception):
    """A call that failed.

    ``kind`` is "status" (the provider answered with an HTTP error), "timeout", "connection" (no answer,
    or a TLS failure), "protocol" (the answer was not a JSON object) or "settings" (a setting is malformed,
    so no call was made). ``status_code`` is the HTTP status, or None. ``str(error)`` is the provider's error
    text, which may contain the request's details but never the key: the key is only in a header.
    """

    def __init__(self, kind: str, status_code: int | None, detail: str) -> None:
        super().__init__(detail)
        self.kind = kind
        self.status_code = status_code
        self.detail = detail


async def post_json(url: str, headers: dict[str, str], body: dict[str, Any], timeout: float) -> dict[str, Any]:
    """POST BODY as JSON to URL with HEADERS, and return the JSON object in the reply. Raise HttpError on failure."""
    return await asyncio.to_thread(_post, url, headers, body, timeout)


def _post(url: str, headers: dict[str, str], body: dict[str, Any], timeout: float) -> dict[str, Any]:
    parts = urllib.parse.urlsplit(url)
    host = parts.hostname or "?"
    # The log names the host and the path only: never a key, a header or the request body.
    where = f"{host}{parts.path}"
    started = time.monotonic()
    try:
        proxy = _proxy_setting()
    except HttpError as error:
        raise _failed(where, started, error) from None
    via = f" via proxy {urllib.parse.urlsplit(proxy).netloc}" if proxy else ""
    log.info("model API POST %s%s, waiting up to %.0f s", where, via, timeout)
    data = json.dumps(body).encode("utf-8")
    request = urllib.request.Request(
        url, data=data, method="POST",
        headers={"Content-Type": "application/json", "Accept": "application/json", **headers},
    )
    try:
        with _opener(proxy).open(request, timeout=timeout) as response:
            status = response.status
            raw = response.read()
    except urllib.error.HTTPError as exc:
        text = exc.read(_ERROR_BODY_LIMIT).decode("utf-8", "replace")
        raise _failed(where, started, HttpError("status", exc.code, text or exc.reason)) from None
    except urllib.error.URLError as exc:
        # urllib wraps an error while connecting or sending, but not one while waiting for the reply.
        if isinstance(exc.reason, (TimeoutError, socket.timeout)):
            detail = f"could not connect to {host} within {timeout:.0f} s"
            raise _failed(where, started, HttpError("timeout", None, detail)) from None
        raise _failed(where, started, HttpError("connection", None, str(exc.reason))) from None
    except (TimeoutError, socket.timeout):
        detail = f"connected to {host}, but it sent no reply within {timeout:.0f} s"
        raise _failed(where, started, HttpError("timeout", None, detail)) from None
    except OSError as exc:
        raise _failed(where, started, HttpError("connection", None, str(exc))) from None
    log.info("model API reply from %s: status %s after %.1f s", where, status, time.monotonic() - started)
    try:
        value = json.loads(raw.decode("utf-8"))
    except ValueError:
        raise _failed(where, started, HttpError("protocol", None, "the reply was not JSON")) from None
    if not isinstance(value, dict):
        raise _failed(where, started, HttpError("protocol", None, "the reply was not a JSON object"))
    return value


def _failed(where: str, started: float, error: HttpError) -> HttpError:
    """Log a failed call and return ERROR. A provider's error text is not logged: it may echo the request."""
    elapsed = time.monotonic() - started
    if error.kind == "status":
        log.warning("model API call to %s failed after %.1f s: HTTP status %s", where, elapsed, error.status_code)
    else:
        log.warning("model API call to %s failed after %.1f s: %s", where, elapsed, error.detail)
    return error


def _proxy_setting() -> str | None:
    """The proxy named by DOOM_CODE_READER_PROXY, or None when it is not set. Raise HttpError when it is malformed.

    The value must be ``http://host:port``. It may not carry a path, a user name or a password: the engine sends
    no proxy credentials, and a password must never reach the log.
    """
    value = os.environ.get(PROXY_VAR, "").strip()
    if not value:
        return None
    try:
        parts = urllib.parse.urlsplit(value)
        parts.port  # raises ValueError for a port that is not a number
        valid = (
            parts.scheme == "http"
            and bool(parts.hostname)
            and parts.username is None
            and parts.password is None
            and parts.path in ("", "/")
            and not parts.query
            and not parts.fragment
        )
    except ValueError:
        valid = False
    if not valid:
        raise HttpError("settings", None, f"{PROXY_VAR} must look like http://host:port")
    return value


def _opener(proxy: str | None) -> urllib.request.OpenerDirector:
    """The opener for one call: it sends the call through PROXY when one is named, and otherwise uses the proxy
    variables of the environment, as urlopen does. A new opener is made for each call, so the proxy is read then.
    """
    if proxy is None:
        return urllib.request.build_opener()
    return urllib.request.build_opener(urllib.request.ProxyHandler({"http": proxy, "https": proxy}))
