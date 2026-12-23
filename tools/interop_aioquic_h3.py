#!/usr/bin/env python3
"""Independent HTTP/3 interoperability test client using aioquic.

Tests GET / and POST /echo against tools/h3spec_server.cr over HTTP/3 (QUIC + TLS 1.3).
"""

from __future__ import annotations

import argparse
import asyncio
import ssl
import sys
from collections import deque
from typing import Dict, List, Tuple

from aioquic.asyncio.client import connect
from aioquic.asyncio.protocol import QuicConnectionProtocol
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, H3Event, HeadersReceived
from aioquic.quic.configuration import QuicConfiguration
from aioquic.quic.events import QuicEvent


class Http3ClientProtocol(QuicConnectionProtocol):
    """Minimal aioquic HTTP/3 client protocol."""

    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self._http = H3Connection(self._quic)
        self._request_events: Dict[int, deque[H3Event]] = {}
        self._request_waiters: Dict[int, asyncio.Future[deque[H3Event]]] = {}

    def quic_event_received(self, event: QuicEvent) -> None:
        for http_event in self._http.handle_event(event):
            self._handle_http_event(http_event)

    def _handle_http_event(self, event: H3Event) -> None:
        if isinstance(event, (HeadersReceived, DataReceived)):
            stream_id = event.stream_id
            if stream_id in self._request_events:
                self._request_events[stream_id].append(event)
                if event.stream_ended:
                    waiter = self._request_waiters.pop(stream_id, None)
                    if waiter is not None and not waiter.done():
                        waiter.set_result(self._request_events.pop(stream_id))

    async def request(
        self,
        method: str,
        path: str,
        authority: str,
        body: bytes = b"",
        headers: List[Tuple[bytes, bytes]] | None = None,
        timeout: float = 10.0,
    ) -> Tuple[int, List[Tuple[bytes, bytes]], bytes]:
        stream_id = self._quic.get_next_available_stream_id()
        req_headers: List[Tuple[bytes, bytes]] = [
            (b":method", method.encode("ascii")),
            (b":scheme", b"https"),
            (b":authority", authority.encode("ascii")),
            (b":path", path.encode("ascii")),
            (b"user-agent", b"aioquic-h3-interop/1.0"),
        ]
        if headers:
            req_headers.extend(headers)
        if body:
            req_headers.append((b"content-length", str(len(body)).encode("ascii")))

        loop = asyncio.get_running_loop()
        waiter: asyncio.Future[deque[H3Event]] = loop.create_future()
        self._request_events[stream_id] = deque()
        self._request_waiters[stream_id] = waiter

        self._http.send_headers(
            stream_id=stream_id,
            headers=req_headers,
            end_stream=(len(body) == 0),
        )
        if body:
            self._http.send_data(stream_id=stream_id, data=body, end_stream=True)
        self.transmit()

        events = await asyncio.wait_for(waiter, timeout=timeout)

        status = 0
        resp_headers: List[Tuple[bytes, bytes]] = []
        resp_body = bytearray()
        for event in events:
            if isinstance(event, HeadersReceived):
                for name, value in event.headers:
                    if name == b":status":
                        status = int(value.decode("ascii"))
                    else:
                        resp_headers.append((name, value))
            elif isinstance(event, DataReceived):
                resp_body.extend(event.data)

        return status, resp_headers, bytes(resp_body)


async def run_interop(host: str, port: int, server_name: str, timeout: float) -> None:
    configuration = QuicConfiguration(
        is_client=True,
        alpn_protocols=H3_ALPN,
        server_name=server_name,
    )
    configuration.verify_mode = ssl.CERT_NONE

    authority = f"{server_name}:{port}"

    async with connect(
        host,
        port,
        configuration=configuration,
        create_protocol=Http3ClientProtocol,
    ) as client:
        assert isinstance(client, Http3ClientProtocol)

        # 1. GET /
        status, _headers, body = await client.request(
            "GET", "/", authority=authority, timeout=timeout
        )
        body_text = body.decode("utf-8", errors="replace")
        if status != 200:
            raise AssertionError(f"GET / expected status 200, got {status}: {body_text!r}")
        if "HTTP/3 Test Server" not in body_text:
            raise AssertionError(
                f"GET / expected 'HTTP/3 Test Server' in body, got: {body_text!r}"
            )
        print(f"PASS: GET / -> {status} ({len(body)} bytes)")

        # 2. POST /echo
        payload = b"hello-from-aioquic-h3"
        status, _headers, body = await client.request(
            "POST",
            "/echo",
            authority=authority,
            body=payload,
            headers=[(b"content-type", b"text/plain")],
            timeout=timeout,
        )
        body_text = body.decode("utf-8", errors="replace")
        if status != 200:
            raise AssertionError(
                f"POST /echo expected status 200, got {status}: {body_text!r}"
            )
        for expected in ("Method: POST", "Path: /echo", payload.decode("ascii")):
            if expected not in body_text:
                raise AssertionError(
                    f"POST /echo expected {expected!r} in body, got: {body_text!r}"
                )
        print(f"PASS: POST /echo -> {status} ({len(body)} bytes)")


def main() -> int:
    parser = argparse.ArgumentParser(
        description="Run aioquic HTTP/3 interop checks against tools/h3spec_server.cr"
    )
    parser.add_argument("--host", default="127.0.0.1", help="Server host (default: 127.0.0.1)")
    parser.add_argument("--port", type=int, default=4433, help="Server UDP port (default: 4433)")
    parser.add_argument(
        "--server-name",
        default="localhost",
        help="TLS SNI / :authority host (default: localhost)",
    )
    parser.add_argument(
        "--timeout",
        type=float,
        default=10.0,
        help="Per-request timeout in seconds (default: 10.0)",
    )
    args = parser.parse_args()

    try:
        asyncio.run(run_interop(args.host, args.port, args.server_name, args.timeout))
    except Exception as exc:
        print(f"FAIL: aioquic HTTP/3 interop failed: {exc}", file=sys.stderr)
        return 1

    print("All aioquic HTTP/3 interop checks passed!")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
