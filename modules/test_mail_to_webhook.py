"""Host-free unit and loopback TLS tests for mail_to_webhook."""

from __future__ import annotations

import http.server
import os
import ssl
import subprocess
import threading
from typing import TYPE_CHECKING, override

import pytest

import mail_to_webhook
from mail_to_webhook import (
    EX_DATAERR,
    EX_OK,
    EX_TEMPFAIL,
    Settings,
    WebhookTarget,
    deliver_mail,
    main,
    parse_recipient,
    post_to_webhook,
    status_to_exit_code,
)

if TYPE_CHECKING:
    from pathlib import Path

VALID_HASH = "0123456789abcdef0123456789ABCDEF"
VALID_RECIPIENT = f"{VALID_HASH}_sat-tracker@hooks.freopen.org"
TEST_SETTINGS = Settings(host="hooks.freopen.org", connect_host="::1", port=443, timeout=30.0)


@pytest.mark.parametrize(
    ("recipient", "expected"),
    [
        (VALID_RECIPIENT, WebhookTarget(hash_hex=VALID_HASH, tag="sat-tracker")),
        (
            f"{VALID_HASH}_my.tag-1@hooks.freopen.org",
            WebhookTarget(hash_hex=VALID_HASH, tag="my.tag-1"),
        ),
        # Regression: 32-hex local part without underscore must NOT match.
        (f"{VALID_HASH}@hooks.freopen.org", None),
        ("bad_recipient@hooks.freopen.org", None),
        (f"{VALID_HASH}_bad/tag@hooks.freopen.org", None),
        (f"{VALID_HASH}_@hooks.freopen.org", None),
        ("", None),
        ("no-at-sign", None),
    ],
)
def test_parse_recipient(recipient: str, expected: WebhookTarget | None) -> None:
    assert parse_recipient(recipient) == expected


@pytest.mark.parametrize(
    ("status", "expected_rc"),
    [
        (200, EX_OK),
        (204, EX_OK),
        (429, EX_TEMPFAIL),
        (400, EX_OK),
        (404, EX_OK),
        (500, EX_TEMPFAIL),
        (503, EX_TEMPFAIL),
        (302, EX_DATAERR),
        (100, EX_DATAERR),
    ],
)
def test_status_to_exit_code(status: int, expected_rc: int) -> None:
    assert status_to_exit_code(status) == expected_rc


def test_deliver_mail_valid_recipient(monkeypatch: pytest.MonkeyPatch) -> None:
    calls: list[tuple[WebhookTarget, bytes]] = []

    def fake_post(
        target: WebhookTarget,
        body: bytes,
        *,
        settings: Settings,
    ) -> int:
        _ = settings
        calls.append((target, body))
        return 200

    monkeypatch.setattr(mail_to_webhook, "post_to_webhook", fake_post)
    rc = deliver_mail(VALID_RECIPIENT, b"Subject: Test\r\n", settings=TEST_SETTINGS)
    assert rc == EX_OK
    assert calls == [
        (WebhookTarget(hash_hex=VALID_HASH, tag="sat-tracker"), b"Subject: Test\r\n"),
    ]


def test_deliver_mail_invalid_recipient_drops_without_posting(
    monkeypatch: pytest.MonkeyPatch,
) -> None:
    called = False

    def fake_post(
        _target: WebhookTarget,
        _body: bytes,
        *,
        settings: Settings,
    ) -> int:
        nonlocal called
        _ = settings
        called = True
        return 200

    monkeypatch.setattr(mail_to_webhook, "post_to_webhook", fake_post)
    rc = deliver_mail("bad_recipient@hooks.freopen.org", b"ignored", settings=TEST_SETTINGS)
    assert rc == EX_OK
    assert not called


def test_deliver_mail_network_error_returns_tempfail(monkeypatch: pytest.MonkeyPatch) -> None:
    def failing_post(
        _target: WebhookTarget,
        _body: bytes,
        *,
        settings: Settings,
    ) -> int:
        _ = settings
        raise ConnectionRefusedError("connection refused")

    monkeypatch.setattr(mail_to_webhook, "post_to_webhook", failing_post)
    rc = deliver_mail(VALID_RECIPIENT, b"body", settings=TEST_SETTINGS)
    assert rc == EX_TEMPFAIL


def test_main_returns_tempfail_on_broken_settings(
    tmp_path: Path,
    monkeypatch: pytest.MonkeyPatch,
    capsys: pytest.CaptureFixture[str],
) -> None:
    bad_settings = tmp_path / "bad.json"
    _ = bad_settings.write_text("{not valid json", encoding="utf-8")
    monkeypatch.setenv("MAIL_TO_WEBHOOK_SETTINGS", str(bad_settings))

    assert main() == EX_TEMPFAIL
    assert "webhook settings error" in capsys.readouterr().err


def test_post_to_webhook_loopback_tls(tmp_path: Path) -> None:
    """Verify SNI, Host header, path, and raw body against a local TLS server."""
    cert_file = tmp_path / "cert.pem"
    key_file = tmp_path / "key.pem"
    _ = subprocess.run(
        [
            "openssl",
            "req",
            "-x509",
            "-newkey",
            "rsa:2048",
            "-keyout",
            str(key_file),
            "-out",
            str(cert_file),
            "-days",
            "1",
            "-nodes",
            "-subj",
            "/CN=hooks.freopen.org",
            "-addext",
            "subjectAltName=DNS:hooks.freopen.org",
        ],
        check=True,
        capture_output=True,
    )

    received: dict[str, object] = {}

    class _Handler(http.server.BaseHTTPRequestHandler):
        def do_POST(self) -> None:
            length = int(self.headers.get("Content-Length", "0"))
            received["path"] = self.path
            received["host"] = self.headers.get("Host")
            received["content_type"] = self.headers.get("Content-Type")
            received["body"] = self.rfile.read(length)
            self.send_response(204)
            self.end_headers()

        @override
        def log_message(self, format: str, *args: object) -> None:
            return

    server_ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    server_ctx.load_cert_chain(certfile=str(cert_file), keyfile=str(key_file))

    server = http.server.HTTPServer(("127.0.0.1", 0), _Handler)
    server.socket = server_ctx.wrap_socket(server.socket, server_side=True)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()

    try:
        client_ctx = ssl.create_default_context(cafile=str(cert_file))
        target = WebhookTarget(hash_hex=VALID_HASH, tag="sat-tracker")
        status = post_to_webhook(
            target,
            b"Subject: Hello\n\nBody\x00bytes",
            settings=Settings(
                host="hooks.freopen.org",
                connect_host="127.0.0.1",
                port=port,
                timeout=30.0,
            ),
            ssl_context=client_ctx,
        )
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5.0)

    assert status == 204
    assert received == {
        "path": f"/h/{VALID_HASH}/sat-tracker",
        "host": "hooks.freopen.org",
        "content_type": "message/rfc822",
        "body": b"Subject: Hello\n\nBody\x00bytes",
    }


@pytest.mark.integration
def test_packaged_binary_drops_invalid_recipient() -> None:
    """Exercise the wrapped mail-to-webhook binary inside NixOS system.checks."""
    binary = os.environ["MAIL_TO_WEBHOOK_BIN"]
    env = {**os.environ, "ORIGINAL_RECIPIENT": "invalid@hooks.freopen.org"}
    result = subprocess.run(
        [binary],
        input=b"Subject: ignored\n",
        env=env,
        capture_output=True,
        check=True,
    )
    assert b"invalid webhook recipient" in result.stderr
