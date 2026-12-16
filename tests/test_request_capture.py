"""Screen lifetime across app requests, including delayed and cancelled frames."""
import asyncio
import json
from io import BytesIO
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock

from PIL import Image

from freefall.config import Config
from freefall.live.agent import LiveAgent
from freefall.live.base import LiveEvent
from freefall.server.session import HEADER, Session


class CaptureTests(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.session = s = Session(Config(decider="local"), ws=AsyncMock())
        s.capabilities.add("capture.on_request")
        s.emit = AsyncMock()
        self.addAsyncCleanup(s.close)
        image = BytesIO()
        Image.new("RGB", (80, 80)).save(image, "JPEG")
        self.jpeg = image.getvalue()

    async def send(self, event, **payload):
        await self.session.receive(json.dumps(dict(type=event, data=payload)))

    def frame(self, n):
        self.session.media(HEADER.pack(1, float(n), n) + self.jpeg)

    async def test_discard_delayed_frames_and_state_even_when_next_request_is_starting(self):
        s = self.session
        self.frame(1)
        with self.assertRaisesRegex(ValueError, "off between requests"):
            await s.call("observe")
        self.assertIsNone(s.ring.newest())
        old = "obsolete"
        for seq in (2, 4):
            await s.begin_capture("test")
            self.assertNotEqual(s.capture_id, old)
            await self.send("capture.ready", capture_id=old)
            self.frame(seq - 1)
            self.assertIsNone(s.ring.newest())
            old = s.capture_id
            await self.send("capture.ready", capture_id=old)
            self.frame(seq)
            self.assertEqual(s.ring.newest().seq, seq)
            await self.send("client.state", ax_focus=dict(title="example"))
            await s.end_capture("test")
            await self.send("client.state", ax_focus=dict(title="late"))
            self.assertNotIn("ax_focus", s.state)
            self.assertIsNone(s.ring.newest())
            s.emit.assert_any_await("capture.request", capture_id=old, active=False)

    async def test_timeout_and_cancel_during_start_stop_capture(self):
        s = self.session
        for timeout in (0.05, 30):
            s.cfg.max_seconds = timeout
            await s.start("open Safari")
            for _ in range(100):
                if s.capture_id:
                    break
                await asyncio.sleep(0.005)
            key = s.capture_id
            self.assertTrue(key)
            self.assertEqual(s.status, "Thinking")
            self.assertTrue(any(c.args == ("task.updated",) and c.kwargs["state"] == "active"
                                for c in s.emit.await_args_list))
            if timeout == 30:
                await s.stop()
            else:
                await s.job
            self.assertFalse(s.capture_owners)
            self.assertIsNone(s.capture_id)
            s.emit.assert_any_await("capture.request", capture_id=key, active=False)

    async def test_live_mic_and_partial_speech_do_not_enable_capture(self):
        s = self.session
        s.live = agent = LiveAgent(s, AsyncMock(), None, None)
        await agent._on_event(LiveEvent("activity", active=True))
        await agent._on_event(LiveEvent("transcript_in", text="请"))
        self.assertFalse(s.capture_owners)
        await agent._on_event(LiveEvent("transcript_in", text="请打开应用", final=True))
        self.assertEqual(s.capture_owners, {"live"})
        key = s.capture_id
        await s.begin_capture("delegated")
        await agent._on_event(LiveEvent("turn_complete"))
        self.assertIsNone(agent.capture_timeout)
        self.assertEqual(s.capture_owners, {"delegated"})
        await s.end_capture("delegated")
        s.emit.assert_any_await("capture.request", capture_id=key, active=False)
        self.assertFalse(s.capture_owners)
        await agent._on_event(LiveEvent("transcript_in", text="请打开应用", final=True))
        await agent._on_event(LiveEvent("interrupted"))
        self.assertFalse(s.capture_owners)
