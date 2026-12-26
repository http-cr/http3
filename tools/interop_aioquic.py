"""The aioquic half of the interoperability test; see tools/support/service.cr.

    interop_aioquic.py server HOST PORT CERTIFICATE KEY
    interop_aioquic.py client HOST PORT CA_CERTIFICATE

The client fails with an exception at the first check that fails.
"""

import argparse
import asyncio
import hashlib

from aioquic.asyncio import QuicConnectionProtocol, serve
from aioquic.asyncio.client import connect
from aioquic.h3.connection import H3_ALPN, H3Connection
from aioquic.h3.events import DataReceived, DatagramReceived, HeadersReceived
from aioquic.quic import events
from aioquic.quic.configuration import QuicConfiguration

BLOCK = bytes(((i * 31) ^ (i >> 8)) & 0xFF for i in range(65_521))


def content(size: int) -> bytes:
    return (BLOCK * (size // len(BLOCK) + 1))[:size]


def digest(data: bytes) -> bytes:
    return f"{len(data)} {hashlib.sha256(data).hexdigest()}".encode()


class ServerProtocol(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self._http = H3Connection(self._quic, enable_webtransport=True)
        self._requests: dict[int, dict[bytes, bytes]] = {}
        self._headers: dict[int, list[tuple[bytes, bytes]]] = {}
        self._bodies: dict[int, bytearray] = {}

    def quic_event_received(self, event) -> None:
        if isinstance(event, events.HandshakeCompleted):
            print(f"CONNECTED {event.alpn_protocol}", flush=True)
        for http_event in self._http.handle_event(event):
            if isinstance(http_event, HeadersReceived):
                self._begin(http_event.stream_id, http_event.headers)
            elif isinstance(http_event, DataReceived):
                self._data(http_event.stream_id, http_event.data)
            elif isinstance(http_event, DatagramReceived):
                self._http.send_datagram(http_event.stream_id, http_event.data)
                continue
            if http_event.stream_ended:
                self._end(http_event.stream_id)

    def _begin(self, stream_id: int, headers) -> None:
        self._headers[stream_id] = headers
        self._requests[stream_id] = dict(headers)
        self._bodies[stream_id] = bytearray()
        if self._requests[stream_id].get(b":protocol") == b"echo":
            self._http.send_headers(stream_id, [(b":status", b"200")])

    def _data(self, stream_id: int, data: bytes) -> None:
        if self._requests[stream_id].get(b":protocol") == b"echo":
            self._http.send_data(stream_id, data, False)
        else:
            self._bodies[stream_id] += data

    def _end(self, stream_id: int) -> None:
        request = self._requests.pop(stream_id)
        body = bytes(self._bodies.pop(stream_id))
        headers = [
            (name, value)
            for name, value in self._headers.pop(stream_id)
            if name.startswith(b"x-")
        ]
        if b":protocol" in request:
            self._http.send_data(stream_id, b"", True)
            return
        path = request[b":path"].decode()
        status = b"200"
        if path.startswith("/bytes/"):
            body = content(int(path.removeprefix("/bytes/")))
        elif path == "/digest":
            body = digest(body)
        elif path == "/headers":
            body = b"x"
        elif path != "/echo":
            status, body = b"404", b""
        headers += [
            (b":status", status),
            (b"content-length", str(len(body)).encode()),
        ]
        headers.sort(key=lambda header: not header[0].startswith(b":"))
        self._http.send_headers(stream_id, headers)
        if request[b":method"] == b"HEAD":
            body = b""
        self._http.send_data(stream_id, body, True)


async def run_server(args: argparse.Namespace) -> None:
    configuration = QuicConfiguration(
        is_client=False, alpn_protocols=H3_ALPN, max_datagram_frame_size=65535
    )
    configuration.load_cert_chain(args.certificate, args.key)
    tickets = {}
    await serve(
        args.host,
        args.port,
        configuration=configuration,
        create_protocol=ServerProtocol,
        session_ticket_fetcher=lambda label: tickets.pop(label, None),
        session_ticket_handler=lambda ticket: tickets.update({ticket.ticket: ticket}),
    )
    print("READY", flush=True)
    await asyncio.Event().wait()


class Response:
    def __init__(self) -> None:
        self.headers: list[dict[bytes, bytes]] = []
        self.body = bytearray()
        self.ended = False
        self.reset = None


class ClientProtocol(QuicConnectionProtocol):
    def __init__(self, *args, **kwargs) -> None:
        super().__init__(*args, **kwargs)
        self.http = H3Connection(self._quic, enable_webtransport=True)
        self.responses: dict[int, Response] = {}
        self.datagrams: list[bytes] = []
        self._changed = asyncio.Event()

    def quic_event_received(self, event) -> None:
        if isinstance(event, events.StreamReset):
            self.responses[event.stream_id].reset = event.error_code
        if isinstance(event, events.ConnectionTerminated):
            for response in self.responses.values():
                response.reset = response.reset or event.error_code
        for http_event in self.http.handle_event(event):
            if isinstance(http_event, DatagramReceived):
                self.datagrams.append(http_event.data)
                continue
            response = self.responses[http_event.stream_id]
            if isinstance(http_event, HeadersReceived):
                response.headers.append(dict(http_event.headers))
            elif isinstance(http_event, DataReceived):
                response.body += http_event.data
            response.ended = response.ended or http_event.stream_ended
        self._changed.set()

    async def wait_for(self, condition) -> None:
        async with asyncio.timeout(60):
            while not condition():
                self._changed.clear()
                await self._changed.wait()

    def send(self, method, path, headers=(), body=None, trailers=None, end=True) -> int:
        stream_id = self._quic.get_next_available_stream_id()
        self.responses[stream_id] = Response()
        pseudo = [
            (b":method", method),
            (b":scheme", b"https"),
            (b":authority", b"localhost"),
            (b":path", path.encode()),
        ]
        bodiless = body is None and trailers is None and end
        self.http.send_headers(stream_id, pseudo + list(headers), bodiless)
        if body is not None:
            self.http.send_data(stream_id, body, trailers is None)
        if trailers is not None:
            self.http.send_headers(stream_id, trailers, True)
        self.transmit()
        return stream_id

    async def request(self, *args, **kwargs) -> Response:
        response = self.responses[self.send(*args, **kwargs)]
        await self.wait_for(lambda: response.ended or response.reset is not None)
        assert response.reset is None, f"reset with {response.reset}"
        return response


def check(what: str, passed: bool) -> None:
    assert passed, what
    print(f"ok: {what}", flush=True)


async def request_headers(client: ClientProtocol, index: int) -> bool:
    headers = [
        (b"x-constant", b"constant" * 10),
        (b"x-changing", str(index).encode()),
        (b"x-sometimes", str(index % 7).encode() * 30),
    ]
    response = await client.request(b"GET", "/headers", headers)
    return all(response.headers[0].get(name) == value for name, value in headers)


async def run_client(args: argparse.Namespace) -> None:
    configuration = QuicConfiguration(
        is_client=True,
        alpn_protocols=H3_ALPN,
        max_datagram_frame_size=65535,
        server_name="localhost",
    )
    configuration.load_verify_locations(args.ca_certificate)
    tickets = []
    async with connect(
        args.host,
        args.port,
        configuration=configuration,
        create_protocol=ClientProtocol,
        session_ticket_handler=tickets.append,
    ) as client:
        response = await client.request(b"GET", "/bytes/5")
        check("GET", response.headers[0][b":status"] == b"200" and len(response.body) == 5)
        response = await client.request(b"GET", "/missing")
        check("404", response.headers[0][b":status"] == b"404")
        # Any other content-length makes aioquic close the connection, because it does
        # not know that the response to HEAD has no content.
        response = await client.request(b"HEAD", "/echo")
        check("HEAD", response.headers[0][b"content-length"] == b"0" and not response.body)
        response = await client.request(b"POST", "/echo", body=b"hello")
        check("POST", response.body == b"hello")
        size = 10_000_000
        response = await client.request(b"GET", f"/bytes/{size}")
        check(f"download of {size} bytes", response.body == content(size))
        response = await client.request(b"POST", "/digest", body=content(size))
        check(f"upload of {size} bytes", response.body == digest(content(size)))
        response = await client.request(
            b"POST", "/headers", body=b"x", trailers=[(b"x-trailer", b"1")]
        )
        check("trailers", response.headers[1] == {b"x-trailer": b"1"})
        results = [await request_headers(client, index) for index in range(300)]
        check("300 requests with changing and repeated headers", all(results))
        results = await asyncio.gather(*(request_headers(client, i) for i in range(100)))
        check("100 requests at a time", all(results))

        connect_headers = [(b":protocol", b"echo")]
        stream_id = client.send(b"CONNECT", "/", connect_headers, end=False)
        tunnel = client.responses[stream_id]
        await client.wait_for(lambda: tunnel.headers)
        check("extended CONNECT", tunnel.headers[0][b":status"] == b"200")
        client.http.send_data(stream_id, b"hello", False)
        for _ in range(10):
            client.http.send_datagram(stream_id, b"datagram")
        client.transmit()
        await client.wait_for(lambda: tunnel.body == b"hello")
        check("data of a tunnel", True)
        await client.wait_for(lambda: b"datagram" in client.datagrams)
        check("datagrams", True)
        client.http.send_data(stream_id, b"", True)
        client.transmit()
        await client.wait_for(lambda: tunnel.ended)
        check("end of the tunnel", tunnel.reset is None)

    # Connects again, with requests in the first packets.
    configuration.session_ticket = tickets[-1]
    async with connect(
        args.host,
        args.port,
        configuration=configuration,
        create_protocol=ClientProtocol,
        wait_connected=False,
    ) as client:
        early, late = await asyncio.gather(
            request_headers(client, 1), client.request(b"POST", "/echo", body=b"hello")
        )
        check("early data", early and client._quic.tls.early_data_accepted)
        check("other requests in early data", late.body == b"hello")
    print("PASSED", flush=True)


def main() -> None:
    parser = argparse.ArgumentParser()
    modes = parser.add_subparsers(required=True)
    server = modes.add_parser("server")
    client = modes.add_parser("client")
    for mode, run, names in (
        (server, run_server, ("certificate", "key")),
        (client, run_client, ("ca_certificate",)),
    ):
        mode.set_defaults(run=run)
        mode.add_argument("host")
        mode.add_argument("port", type=int)
        for name in names:
            mode.add_argument(name)
    args = parser.parse_args()
    asyncio.run(args.run(args))


if __name__ == "__main__":
    main()
