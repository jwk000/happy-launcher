#!/usr/bin/env python3
"""Bounded in-memory byte relay. Payloads, tokens and rooms are never logged or written."""
import argparse
import asyncio
import hmac
import json
import os
import re
import resource
import ssl


class Relay:
    def __init__(self, token, wait_seconds=120, idle_seconds=120, session_seconds=1800):
        if len(token.encode()) < 32:
            raise ValueError('Relay token must be at least 32 bytes')
        self.token = token
        self.wait_seconds = wait_seconds
        self.idle_seconds = idle_seconds
        self.session_seconds = session_seconds
        self.rooms = {}
        self.connections = 0

    async def pipe(self, reader, writer):
        while True:
            data = await asyncio.wait_for(reader.read(65536), self.idle_seconds)
            if not data:
                return
            writer.write(data)
            await asyncio.wait_for(writer.drain(), self.idle_seconds)

    async def handle(self, reader, writer):
        room = role = None
        own = None
        disconnected = None
        self.connections += 1
        try:
            if self.connections > 128:
                writer.write(b'\x03'); await writer.drain()
                return
            line = await asyncio.wait_for(reader.readline(), 10)
            if len(line) > 1024 or not line.endswith(b'\n'):
                return
            header = json.loads(line)
            supplied = header.get('token', '')
            if not isinstance(supplied, str) or not hmac.compare_digest(supplied.encode(), self.token.encode()):
                writer.write(b'\x02'); await writer.drain()
                return
            room, role = header.get('room', ''), header.get('role', '')
            if header.get('version') != 1 or not isinstance(room, str) or not re.fullmatch('[0-9a-f]{64}', room) or role not in ('client', 'server'):
                return
            if room not in self.rooms and len(self.rooms) >= 64:
                return
            slots = self.rooms.setdefault(room, {})
            if role in slots:
                writer.write(b'\x03'); await writer.drain()
                return
            own = (reader, writer, asyncio.get_event_loop().create_future())
            slots[role] = own
            opposite = slots.get('server' if role == 'client' else 'client')
            if opposite:
                own[2].set_result(opposite)
                opposite[2].set_result(own)
            # A waiting client may disappear before its partner joins. Observe EOF now,
            # otherwise its occupied role prevents immediate reconnect until the TTL expires.
            disconnected = asyncio.ensure_future(reader.read(1))
            done, _ = await asyncio.wait([own[2], disconnected], timeout=self.wait_seconds,
                                         return_when=asyncio.FIRST_COMPLETED)
            if own[2] not in done or disconnected in done:
                return
            disconnected.cancel()
            await asyncio.gather(disconnected, return_exceptions=True)
            disconnected = None
            partner = own[2].result()
            writer.write(b'\x01')
            await writer.drain()
            await asyncio.wait_for(self.pipe(reader, partner[1]), self.session_seconds)
        except (Exception, asyncio.CancelledError):
            # Do not log exceptions: a JSON decoder error may contain client data.
            pass
        finally:
            if disconnected is not None:
                disconnected.cancel()
                await asyncio.gather(disconnected, return_exceptions=True)
            self.connections -= 1
            if own is not None:
                slots = self.rooms.get(room, {})
                if slots.get(role) is own:
                    slots.pop(role, None)
                if not slots:
                    self.rooms.pop(room, None)
                # Close both halves on disconnect; no offline queue survives a session.
                if own[2].done() and not own[2].cancelled():
                    try:
                        own[2].result()[1].close()
                    except Exception:
                        pass
            writer.close()


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('--host', default='0.0.0.0')
    parser.add_argument('--port', type=int, default=53320)
    parser.add_argument('--cert')
    parser.add_argument('--key')
    parser.add_argument('--local-test', action='store_true')
    parser.add_argument('--test-session-seconds', type=float, default=None)
    args = parser.parse_args()
    if args.test_session_seconds is not None and (not args.local_test or not 0 < args.test_session_seconds <= 1800):
        parser.error('A shorter session is supported only for local tests')
    resource.setrlimit(resource.RLIMIT_CORE, (0, 0))
    token = os.environ.get('HAPPY_RELAY_TOKEN', '')
    relay = Relay(token, session_seconds=args.test_session_seconds or 1800)
    context = None
    if args.local_test:
        if args.host != '127.0.0.1':
            parser.error('Plain outer transport is restricted to loopback')
    else:
        if not args.cert or not args.key:
            parser.error('TLS certificate and key are required')
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.options |= ssl.OP_NO_TLSv1 | ssl.OP_NO_TLSv1_1
        context.load_cert_chain(args.cert, args.key)
    loop = asyncio.new_event_loop()
    asyncio.set_event_loop(loop)
    server = loop.run_until_complete(asyncio.start_server(relay.handle, args.host, args.port, ssl=context, limit=65536))
    print('HappyLauncher relay ready on port %d; payload logging disabled' % server.sockets[0].getsockname()[1], flush=True)
    try:
        loop.run_forever()
    except KeyboardInterrupt:
        pass
    finally:
        server.close()
        loop.run_until_complete(server.wait_closed())
        loop.close()


if __name__ == '__main__':
    main()
