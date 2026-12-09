"""A small HTTPS client for the model APIs, on the Python standard library only.

The API backend needs no provider SDK, so a device with nothing but Python can run it. A call is one POST of
JSON, and its reply is one JSON object. The call runs in a worker thread, so the event loop is not blocked.

TLS uses the default verify paths of OpenSSL. On Android there are no system CA files, so the app points
``SSL_CERT_FILE`` at the CA bundle it ships.
"""

from __future__ import annotations

import asyncio
import json
import socket
import urllib.error
import urllib.request
from typing import Any

# The most of an error reply that is kept. A provider's error text is short; this keeps a bad reply small.
_ERROR_BODY_LIMIT = 4096


class HttpError(Exception):
    """A call that failed.

    ``kind`` is "status" (the provider answered with an HTTP error), "timeout", "connection" (no answer,
    or a TLS failure) or "protocol" (the answer was not a JSON object). ``status_code`` is the HTTP status,
    or None. ``str(error)`` is the provider's error text, which may contain the request's details but never
    the key: the key is only in a header.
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
    data = json.dumps(body).encode("utf-8")
    request = urllib.request.Request(
        url, data=data, method="POST",
        headers={"Content-Type": "application/json", "Accept": "application/json", **headers},
    )
    try:
        with urllib.request.urlopen(request, timeout=timeout) as response:
            raw = response.read()
    except urllib.error.HTTPError as exc:
        text = exc.read(_ERROR_BODY_LIMIT).decode("utf-8", "replace")
        raise HttpError("status", exc.code, text or exc.reason) from None
    except urllib.error.URLError as exc:
        if isinstance(exc.reason, (TimeoutError, socket.timeout)):
            raise HttpError("timeout", None, "no answer in time") from None
        raise HttpError("connection", None, str(exc.reason)) from None
    except (TimeoutError, socket.timeout):
        raise HttpError("timeout", None, "no answer in time") from None
    except OSError as exc:
        raise HttpError("connection", None, str(exc)) from None
    try:
        value = json.loads(raw.decode("utf-8"))
    except ValueError:
        raise HttpError("protocol", None, "the reply was not JSON") from None
    if not isinstance(value, dict):
        raise HttpError("protocol", None, "the reply was not a JSON object")
    return value
