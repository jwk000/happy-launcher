"""Loopback-only Swift integration fixture. Add jitter and one lost response to the real relay."""
import asyncio
import os
import sys
from server import Relay


class SlowRelay(Relay):
    stalled = False

    async def pipe(self, reader, writer):
        count = 0
        while data := await reader.read(8192):
            count += len(data)
            # Drop the link silently past the client's 30 second request deadline.
            if count > 140000 and not self.stalled:
                self.stalled = True
                await asyncio.sleep(34)
                return
            await asyncio.sleep((0.01, 0.025, 0.04)[count % 3])
            writer.write(data)
            await writer.drain()


async def main():
    relay = SlowRelay(os.environ["HAPPY_RELAY_TOKEN"])
    server = await asyncio.start_server(relay.handle, "127.0.0.1", int(sys.argv[1]))
    print(server.sockets[0].getsockname()[1], flush=True)
    async with server:
        await server.serve_forever()


if __name__ == "__main__":
    asyncio.run(main())
