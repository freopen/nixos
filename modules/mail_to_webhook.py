"""OpenSMTPD MDA that forwards incoming RFC 822 mail to local HTTPS webhooks."""

from __future__ import annotations

import http.client
import os
import re
import socket
import ssl
import sys
from dataclasses import dataclass
from typing import Final, Protocol, override

EX_OK: Final[int] = 0
EX_DATAERR: Final[int] = 65
EX_TEMPFAIL: Final[int] = 75

WEBHOOK_HOST: Final[str] = "hooks.freopen.org"
WEBHOOK_CONNECT_HOST: Final[str] = "::1"
WEBHOOK_PORT: Final[int] = 443
HTTP_TIMEOUT_SECONDS: Final[float] = 30.0

HTTP_OK_MIN: Final[int] = 200
HTTP_OK_MAX: Final[int] = 299
HTTP_TOO_MANY_REQUESTS: Final[int] = 429
HTTP_CLIENT_ERR_MIN: Final[int] = 400
HTTP_CLIENT_ERR_MAX: Final[int] = 499
HTTP_SERVER_ERR_MIN: Final[int] = 500
HTTP_SERVER_ERR_MAX: Final[int] = 599

_RECIPIENT_RE: Final[re.Pattern[str]] = re.compile(
    r"^(?P<hash>[0-9a-fA-F]{32})_(?P<tag>[a-zA-Z0-9.-]+)@[^@\s]+$"
)


@dataclass(frozen=True, slots=True)
class WebhookTarget:
    """Validated webhook path components parsed from an email recipient."""

    hash_hex: str
    tag: str

    @property
    def path(self) -> str:
        """Return the HTTPS request path for this webhook target."""
        return f"/h/{self.hash_hex}/{self.tag}"


class WebhookPoster(Protocol):
    """Callable interface for delivering a raw RFC 822 payload to a webhook."""

    def __call__(self, target: WebhookTarget, body: bytes, /) -> int: ...


class _ResolvedHTTPSConnection(http.client.HTTPSConnection):
    """HTTPSConnection that connects to a pinned IP while verifying the logical SNI hostname."""

    def __init__(
        self,
        *,
        server_hostname: str,
        connect_host: str,
        port: int,
        timeout: float,
        context: ssl.SSLContext,
    ) -> None:
        super().__init__(host=server_hostname, port=port, timeout=timeout, context=context)
        self._connect_host = connect_host
        self._server_hostname = server_hostname
        self._ssl_context = context

    @override
    def connect(self) -> None:
        raw_sock = socket.create_connection((self._connect_host, self.port), self.timeout)
        self.sock = self._ssl_context.wrap_socket(
            raw_sock,
            server_hostname=self._server_hostname,
        )


def parse_recipient(recipient: str) -> WebhookTarget | None:
    """Parse ``<32-hex-hash>_<tag>@<domain>`` or return ``None`` if malformed."""
    match = _RECIPIENT_RE.fullmatch(recipient.strip())
    if match is None:
        return None
    return WebhookTarget(hash_hex=match.group("hash"), tag=match.group("tag"))


def status_to_exit_code(status: int) -> int:
    """Map an HTTP response code to an OpenSMTPD-compatible sysexits code."""
    if HTTP_OK_MIN <= status <= HTTP_OK_MAX:
        return EX_OK
    if status == HTTP_TOO_MANY_REQUESTS:
        return EX_TEMPFAIL
    if HTTP_CLIENT_ERR_MIN <= status <= HTTP_CLIENT_ERR_MAX:
        return EX_OK
    if HTTP_SERVER_ERR_MIN <= status <= HTTP_SERVER_ERR_MAX:
        return EX_TEMPFAIL
    return EX_DATAERR


def post_to_webhook(
    target: WebhookTarget,
    body: bytes,
    *,
    server_hostname: str = WEBHOOK_HOST,
    connect_host: str = WEBHOOK_CONNECT_HOST,
    port: int = WEBHOOK_PORT,
    timeout: float = HTTP_TIMEOUT_SECONDS,
    ssl_context: ssl.SSLContext | None = None,
) -> int:
    """POST ``body`` as ``message/rfc822`` and return the HTTP status code."""
    context = ssl_context if ssl_context is not None else ssl.create_default_context()
    conn = _ResolvedHTTPSConnection(
        server_hostname=server_hostname,
        connect_host=connect_host,
        port=port,
        timeout=timeout,
        context=context,
    )
    try:
        conn.request(
            "POST",
            target.path,
            body=body,
            headers={
                "Host": server_hostname,
                "Content-Type": "message/rfc822",
            },
        )
        response = conn.getresponse()
        _ = response.read()
        return response.status
    finally:
        conn.close()


def deliver_mail(
    recipient: str,
    body: bytes,
    *,
    poster: WebhookPoster = post_to_webhook,
) -> int:
    """Validate ``recipient``, forward ``body``, and return a sysexits status code."""
    target = parse_recipient(recipient)
    if target is None:
        print("invalid webhook recipient", file=sys.stderr)
        return EX_OK

    try:
        status = poster(target, body)
    except (OSError, http.client.HTTPException) as exc:
        print(f"webhook delivery failed: {exc}", file=sys.stderr)
        return EX_TEMPFAIL

    return status_to_exit_code(status)


def main() -> int:
    """Entry point invoked by OpenSMTPD with ``ORIGINAL_RECIPIENT`` and mail on stdin."""
    recipient = os.environ.get("ORIGINAL_RECIPIENT", "")
    body = sys.stdin.buffer.read()
    return deliver_mail(recipient, body)


if __name__ == "__main__":
    raise SystemExit(main())
