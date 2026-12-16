"""Continuous speech is transcription-only until the app accepts a command."""

import base64
import json
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest import IsolatedAsyncioTestCase
from unittest.mock import AsyncMock, patch
from uuid import uuid4

from freefall.config import Config, load_config
from freefall.providers.fake import FakeProvider
from freefall.server.session import Session
from freefall.types import Frame


class Messages:
    def __init__(self):
        self.events = []

    async def send(self, msg):
        self.events.append(json.loads(msg))


class ContinuousSpeechTests(IsolatedAsyncioTestCase):
    async def asyncSetUp(self):
        self.ws = Messages()
        self.session = Session(Config(stt="whisper:turbo", provider="fake:demo", decider="local"), self.ws)

    async def asyncTearDown(self):
        await self.session.close()

    async def test_only_bound_calculator_return_becomes_equals(self):
        for verified, extra in [(True, ""), (False, ""), (True, "wait 100\n")]:
            token = str(uuid4())
            commands, prompts = [], []

            async def respond(key, kind, timeout, **data):
                if kind == "confirm.request":
                    prompts.append(data["summary"])
                    return False
                cmd = data["cmds"][0]
                commands.append(cmd)
                observed = {"calculator_digit": token} if verified and cmd["line"] == "press 5" else {}
                return dict(ok=True, at=1, observed=observed)

            s = Session(Config(provider="openai-compatible:mock", decider="local"), Messages())
            s.mode = "background"
            s.modes.add("background")
            s.ring.push(Frame(b"jpeg", 640, 480, s.clock.now()))
            planner = FakeProvider(script='press 5\n' + extra + 'press return\ndone "ok"\n')
            try:
                with patch("freefall.server.session.get_provider", return_value=planner), patch.object(
                    s, "request", side_effect=respond
                ):
                    await s.start("计算器求值", user=True)
                    await s.job
                self.assertNotIn("press return", [c["line"] for c in commands])
                if verified and not extra:
                    self.assertEqual(prompts, [])
                    self.assertEqual([c.get("calculator_equals") for c in commands if c["line"] == "press ="], [token])
                else:
                    self.assertEqual(len(prompts), 1)
                    self.assertFalse(any(c["line"] == "press =" for c in commands))
            finally:
                await s.close()

    async def test_desktop_planner_can_finish_after_120_seconds_and_16_turns(self):
        with TemporaryDirectory() as tmp, patch.dict("os.environ", {}, clear=True):
            path = Path(tmp) / "config.toml"
            path.write_text("", encoding="utf-8")
            self.assertEqual(load_config(path).max_turns, 6)
            with patch.dict("os.environ", {"FREEFALL_EXIT_WITH_APP": "1"}):
                cfg = load_config(path, {"provider": "fake:scripted", "decider": "local"})
                path.write_text("max_turns = 4\nmax_seconds = 40", encoding="utf-8")
                custom = load_config(path)
                self.assertEqual((custom.max_turns, custom.max_seconds), (4, 40))
        self.assertEqual((cfg.max_turns, cfg.max_seconds), (32, 300))
        self.session.cfg = cfg
        self.session.ring.push(Frame(b"jpeg", 640, 480, self.session.clock.now()))
        provider = FakeProvider(script=["wait 8000\n"] * 18 + ['done "finished"\n'])

        async def respond(key, kind, timeout, **data):
            if data["cmds"][0]["line"].startswith("wait "):
                self.session.clock.t0_mono -= 8
                self.session.ring.push(Frame(b"jpeg", 640, 480, self.session.clock.now()))
            return {"ok": True, "at": self.session.clock.now()}

        with patch("freefall.server.session.get_provider", return_value=provider), patch.object(
            self.session, "request", side_effect=respond
        ):
            await self.session.start("完成全部步骤", user=True)
            await self.session.job
        self.assertGreater(self.session.clock.now(), 120)
        self.assertEqual(len(provider.calls), 19)
        self.assertEqual(self.session.describe(self.session.tasks.get(1))["state"], "done")

    async def clip(self, pcm=b"\x7f\x1f" * 24000, token="phrase"):
        data = {"token": token, "pcm": base64.b64encode(pcm).decode()}
        await self.session.receive(json.dumps({"type": "input.local.transcribe", "data": data}))
        if self.session.local_transcription:
            await self.session.local_transcription
        self.assertIsNone(self.session.job)
        event = self.ws.events[-1]
        self.assertEqual(event["type"], "local.transcript")
        self.assertEqual(event["data"]["token"], token)
        return event["data"]

    async def test_never_uses_online_or_fallback(self):
        with patch("freefall.server.session.make_stt") as cloud, patch(
            "freefall.server.session.LocalTranscription.transcribe"
        ) as local:
            for spec in ("voice-api:custom", "openai:whisper-1", "whisper-local"):
                self.session.cfg.stt = spec
                self.assertEqual((await self.clip())["status"], "unavailable")
            local.assert_not_called()
            self.session.cfg.stt = "whisper:turbo"
            local.side_effect = RuntimeError("model unavailable")
            self.assertEqual((await self.clip())["status"], "failed")
            cloud.assert_not_called()

    async def test_does_not_invoke_planner(self):
        with patch("freefall.server.session.LocalTranscription.transcribe") as local:
            self.assertEqual((await self.clip(bytes(48000)))["text"], "")
            local.assert_not_called()
            local.return_value = "小助手，打开计算器"
            self.assertEqual((await self.clip())["text"], local.return_value)
            self.session.acting = True
            local.return_value = "全部停止"
            self.assertEqual((await self.clip())["status"], "busy")
            self.assertEqual(len(self.ws.events), 3)

    async def test_bad_clips_rejected(self):
        for pcm in (b"", b"x", bytes(1_200_002)):
            with self.assertRaises(ValueError):
                await self.clip(pcm)
        with self.assertRaises(ValueError):
            await self.clip(token="")
        self.assertIsNone(self.session.local_transcription)

    async def test_timing_and_interruption_do_not_disable_next_phrase(self):
        async def finish_turn(*args):
            self.session.acting = False
            return "小助手，打开计算器"

        async def interrupt(*args):
            await self.session.stop()
            return "小助手，打开设置"

        with patch("freefall.server.session.LocalTranscription.transcribe") as local:
            self.session.acting = True
            local.side_effect = finish_turn
            self.assertEqual((await self.clip(token="first"))["status"], "ok")
            local.side_effect = interrupt
            self.assertEqual((await self.clip(token="interrupted"))["status"], "busy")
            local.side_effect = finish_turn
            self.assertEqual((await self.clip(token="next"))["status"], "ok")

    async def online(self, pcm=b"\x7f\x1f" * 24000, **changes):
        data = dict(token="clip", pcm=base64.b64encode(pcm).decode(),
                    base="https://voice.invalid", spec="responses:test")
        data.update(changes)
        with patch.dict("os.environ", {"FREEFALL_VOICE_BASE_URL": "https://voice.invalid"}):
            await self.session.receive(json.dumps({"type": "input.online.transcribe", "data": data}))

    async def test_online_is_pinned_to_current_service(self):
        with patch("freefall.server.session.make_stt") as factory:
            await self.online()
            self.session.cfg.stt = "voice-api:responses:test"
            await self.online(base="https://other.invalid")
            await self.online(spec="responses:other")
            self.assertEqual([x["data"]["status"] for x in self.ws.events], ["unavailable"] * 3)
            await self.online(bytes(48000))
            await self.session.online_transcription
            self.assertEqual(self.ws.events[-1]["data"]["text"], "")
            factory.assert_not_called()
            factory.return_value.transcribe = AsyncMock(return_value="小助手，打开计算器")
            await self.online()
            await self.session.online_transcription
            self.assertIsNone(self.session.job)
            self.assertEqual(self.ws.events[-1]["type"], "online.transcript")
            self.assertEqual(self.ws.events[-1]["data"], {
                "token": "clip", "status": "ok", "text": "小助手，打开计算器"})

    async def test_online_cancel_and_failure(self):
        self.session.cfg.stt = "voice-api:responses:test"
        with patch("freefall.server.session.make_stt") as factory:
            await self.online()
            await self.session.receive(json.dumps({"type": "input.online.cancel", "data": {"token": "clip"}}))
            self.assertTrue(self.session.online_transcription.cancelled())
            self.assertEqual(self.ws.events, [])
            for error, code in [("Voice HTTP 401", "auth"), ("sensitive details", "failed")]:
                factory.return_value.transcribe = AsyncMock(side_effect=RuntimeError(error))
                await self.online()
                await self.session.online_transcription
                self.assertEqual(self.ws.events[-1]["data"]["status"], code)
                self.assertNotIn(error, str(self.ws.events))
