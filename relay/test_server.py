import asyncio
import json
import unittest
from server import Relay


class RelayTests(unittest.IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.token = 'local-test-token-' * 3
        self.relay = Relay(self.token, wait_seconds=0.2, idle_seconds=1)
        self.server = await asyncio.start_server(self.relay.handle, '127.0.0.1', 0)
        self.port = self.server.sockets[0].getsockname()[1]
        self.writers = []

    async def asyncTearDown(self):
        for writer in self.writers:
            writer.close()
        self.server.close()
        await self.server.wait_closed()
        await asyncio.sleep(0.03)

    async def join(self, role, token=None, room='a' * 64):
        reader, writer = await asyncio.open_connection('127.0.0.1', self.port)
        self.writers.append(writer)
        writer.write(json.dumps(dict(version=1, room=room, role=role, token=token or self.token)).encode() + b'\n')
        await writer.drain()
        return reader, writer

    async def test_bidirectional_bytes_and_disconnect_cleanup(self):
        ar, aw = await self.join('client')
        br, bw = await self.join('server')
        self.assertEqual(await ar.readexactly(1), b'\x01')
        self.assertEqual(await br.readexactly(1), b'\x01')
        aw.write(b'ciphertext-a'); await aw.drain()
        self.assertEqual(await br.readexactly(12), b'ciphertext-a')
        bw.write(b'ciphertext-b'); await bw.drain()
        self.assertEqual(await ar.readexactly(12), b'ciphertext-b')
        aw.close()
        self.assertEqual(await asyncio.wait_for(br.read(), 1), b'')
        await asyncio.sleep(0.03)
        self.assertEqual(self.relay.rooms, {})

    async def test_session_expiry_releases_both_roles(self):
        self.relay.session_seconds = 0.12
        for _ in range(2):
            ar, aw = await self.join('client')
            br, _ = await self.join('server')
            self.assertEqual(await ar.readexactly(1), b'\x01')
            self.assertEqual(await br.readexactly(1), b'\x01')
            aw.write(b'data')
            await aw.drain()
            self.assertEqual(await br.readexactly(4), b'data')
            self.assertEqual(await asyncio.wait_for(ar.read(), 1), b'')
            self.assertEqual(await asyncio.wait_for(br.read(), 1), b'')
            self.assertEqual(self.relay.rooms, {})

    async def test_no_offline_queue_expiry(self):
        reader, _ = await self.join('client')
        self.assertEqual(await asyncio.wait_for(reader.read(), 1), b'')
        self.assertEqual(self.relay.rooms, {})

    async def test_wrong_token_and_duplicate_role(self):
        reader, _ = await self.join('client', token='wrong')
        self.assertEqual(await reader.read(), b'\x02')
        self.assertEqual(self.relay.rooms, {})
        ar, _ = await self.join('client')
        br, _ = await self.join('client')
        self.assertEqual(await br.read(), b'\x03')
        self.assertEqual(await ar.read(), b'')
        self.assertEqual(self.relay.rooms, {})

    async def test_disconnect_while_waiting_releases_room_for_reconnect(self):
        self.relay.wait_seconds = 30
        _, first = await self.join('client')
        for _ in range(100):
            if self.relay.rooms:
                break
            await asyncio.sleep(0.001)
        self.assertTrue(self.relay.rooms)
        first.close()
        await first.wait_closed()
        for _ in range(100):
            if not self.relay.rooms:
                break
            await asyncio.sleep(0.001)
        self.assertEqual(self.relay.rooms, {}, 'Disconnect must free the waiting slot without waiting 120 seconds')
        ar, _ = await self.join('client')
        br, _ = await self.join('server')
        self.assertEqual(await asyncio.wait_for(ar.readexactly(1), 1), b'\x01')
        self.assertEqual(await asyncio.wait_for(br.readexactly(1), 1), b'\x01')

    async def test_malformed_header_rejected(self):
        reader, writer = await asyncio.open_connection('127.0.0.1', self.port)
        self.writers.append(writer)
        writer.write(b'{not-json}\n'); await writer.drain()
        self.assertEqual(await reader.read(), b'')
        self.assertEqual(self.relay.rooms, {})


if __name__ == '__main__':
    unittest.main()
