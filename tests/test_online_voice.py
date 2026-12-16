"""The app's voice endpoint is distinct from its planner, including on failure."""
import asyncio
import base64
import json
import os
import unittest
from unittest.mock import patch

import httpx

from freefall.audio.stt import make_stt
from freefall.cli import serve_notes
from freefall.config import Config


class OnlineVoiceTest(unittest.TestCase):
    def setUp(self):
        env = patch.dict(os.environ, {
            "FREEFALL_VOICE_BASE_URL": "https://voice.invalid/v1",
            "FREEFALL_VOICE_API_KEY": "voice-only",
            "OPENAI_COMPATIBLE_API_KEY": "planner-only",
        })
        env.start()
        self.addCleanup(env.stop)

    def request(self, mode, respond):
        recognizer = make_stt("voice-api:" + mode, Config(stt_language="zh"))
        factory = httpx.AsyncClient

        def send(request):
            self.assertEqual(request.headers["Authorization"], "Bearer voice-only")
            self.assertEqual(request.url.host, "voice.invalid")
            return respond(request)

        def create(**kwargs):
            self.assertFalse(kwargs["follow_redirects"])
            return factory(transport=httpx.MockTransport(send), **kwargs)

        with patch("httpx.AsyncClient", create):
            return asyncio.run(recognizer.transcribe(b"\x00\x01" * 800, 24000))

    def test_multipart(self):
        def respond(request):
            self.assertIn(b"RIFF", request.content)
            if request.url.path == "/v1/tools/asr":
                self.assertNotIn(b'name="model"', request.content)
            else:
                self.assertEqual(request.url.path, "/v1/audio/transcriptions")
                self.assertIn(b"zh", request.content)
                self.assertIn(b"asr-mini", request.content)
            return httpx.Response(200, json={"text": "七八九"})

        for mode in ("transcriptions:asr-mini", "asr"):
            self.assertEqual(self.request(mode, respond), "七八九")

    def test_stream(self):
        def respond(request):
            body = json.loads(request.content)
            self.assertEqual(body["model"], "model:v2")
            text = '{"transcript":"向下滚动"}'
            if request.url.path == "/v1/responses":
                data = body["input"][0]["content"][1]["audio_url"].split(",")[1]
                event = {"type": "response.output_text.delta", "delta": text}
            else:
                self.assertEqual(request.url.path, "/v1/chat/completions")
                data = body["messages"][0]["content"][1]["input_audio"]["data"]
                event = {"choices": [{"delta": {"content": text}}]}
            self.assertTrue(base64.b64decode(data).startswith(b"RIFF"))
            return httpx.Response(200, text="data: " + json.dumps(event) + "\n\ndata: [DONE]\n")

        for mode in ("responses:model:v2", "chat:model:v2"):
            self.assertEqual(self.request(mode, respond), "向下滚动")

    def test_reject_unstructured_reply_and_redirect(self):
        with self.assertRaisesRegex(RuntimeError, "Invalid voice"):
            self.request("chat:model", lambda _: httpx.Response(200, json={"choices": [{"message": {"content": "ok"}}]}))
        with self.assertRaisesRegex(RuntimeError, "HTTP 307"):
            self.request("asr", lambda _: httpx.Response(307, headers={"Location": "https://wrong.invalid"}))

    def test_deepseek_planner_does_not_override_voice(self):
        cfg = Config(provider="deepseek:deepseek-chat", stt="voice-api:asr")
        with patch.dict(os.environ, {"DEEPSEEK_API_KEY": "planner-only"}):
            serve_notes(cfg)
        self.assertEqual(cfg.stt, "voice-api:asr")

    def test_no_unencrypted_remote(self):
        with patch.dict(os.environ, {"FREEFALL_VOICE_BASE_URL": "http://remote.invalid/v1"}):
            with self.assertRaises(ValueError):
                make_stt("voice-api:asr", Config())
