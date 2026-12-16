"""Offline query tests. All input is received by a local fake client."""

import asyncio
import json
from io import BytesIO
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch
from urllib.parse import quote
from uuid import uuid4

import pytest
from PIL import Image

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server import Hub
from freefall.server.dispatch import search_navigation
from freefall.server.session import HEADER
from ws_test_server import socket_dir, ws_connection


@pytest.fixture(autouse=True)
def mac_input(monkeypatch):
    as_brain_host(monkeypatch, "macos")


class ChromeSearchTests(IsolatedAsyncioTestCase):
    def test_destination_must_match_the_request(self):
        task = "在百度地图里面搜索中心公园。"
        name = "中心公园"
        for value in (name, "https://map.baidu.com/", "https://map.baidu.com/search/" + name,
                      "https://www.baidu.com/s?wd=" + quote(name)):
            self.assertTrue(search_navigation(value, task), value)
        for value in ("https://map.baidu.com.invalid/", "https://map.baidu.com@example.org/",
                      "https://map.baidu.com/search/其他", "https://www.baidu.com/s?wd=中心公园&extra=1",
                      "https://map.baidu.com/search/%2E%2E", "javascript:example()", "file:///etc/",
                      "中心\n公园", "中心公园\u200b", "https://map.baidu.com/search/中心%2F公园"):
            self.assertFalse(search_navigation(value, task), value)
        self.assertFalse(search_navigation(name, "发消息给中心公园"))

    async def replay(self, verified, *, extra="", query="中心公园", kind="chrome", names="",
                     task="在百度地图里面搜索中心公园。"):
        prefix = 'open "Google Chrome"\npress cmd+l\ntype "https://map.baidu.com/search/' if kind == "chrome" else 'type "'
        script = prefix + query + '"\n' + extra + 'press return\ndone "ok"\n'
        provider = FakeProvider(script=[script])
        hub = Hub(Config(provider="openai-compatible:mock", decider="local", stt="fake:search"))
        token = str(uuid4())
        with socket_dir() as tmp, patch("freefall.server.session.get_provider", return_value=provider):
            async with ws_connection(hub.websocket, tmp + "/ws") as ws:
                async def send(kind, **data):
                    await ws.send(json.dumps(dict(type=kind, data=data)))

                await send("session.create", mode="background", modes=["background", "dry-run"],
                           platform="macos", confirmations=True, capabilities=["draw"])
                buf = BytesIO()
                Image.new("RGB", (128, 96), "white").save(buf, "JPEG")
                await ws.send(HEADER.pack(1, 0.5, 17) + buf.getvalue())
                await send("media.frame.meta", seq=17, display=1)
                await send("input.text.append", text=task)
                returns, prompts = [], []
                async with asyncio.timeout(10):
                    while True:
                        event = json.loads(await ws.recv())
                        evt, data = event["type"], event["data"]
                        if evt == "computer.commands":
                            for cmd in data["cmds"]:
                                obs = {}
                                if verified and cmd["line"].startswith("type "):
                                    obs = {"chrome_search": token, "via": "ax-insert"}
                                    if kind != "chrome":
                                        obs = dict(query_return=token, query_names=names, query_kind=kind, via="ax-value")
                                if cmd["line"] == "press return":
                                    returns.append(cmd.get("chrome_search" if kind == "chrome" else "query_return") == token)
                                await send("computer.command.results", results=[
                                    dict(cmd_id=cmd["cmd_id"], at=1, ok=True, observed=obs)])
                        elif evt == "confirm.request":
                            prompts.append(data["summary"])
                            await send("confirm.reply", confirm_id=data["confirm_id"], approved=False)
                        elif evt == "task.updated" and data["state"] in ("done", "failed", "stopped"):
                            return returns, prompts

    async def test_one_bound_return(self):
        self.assertEqual(await self.replay(True), ([True], []))
        self.assertEqual(await self.replay(True, kind="search", extra="wait 200\n"), ([True], []))

    async def test_question_survives_overlay_and_wait_but_not_moved_focus(self):
        options = dict(kind="assistant", task="打开Codex，新启动一个会话，问一下今天示例市的天气怎么样。",
                       query="今天示例市的天气怎么样？")
        self.assertEqual(await self.replay(True, **options, extra="box 10 10 50 20\nwait 300\n"), ([True], []))
        for changes in [dict(extra="press tab\n"), dict(names="确认支付"), dict(query="其他内容"),
                        dict(kind="message"), dict(task="问一下今天示例市的天气怎么样")]:
            returns, prompts = await self.replay(True, **(options | changes))
            self.assertFalse(returns)
            self.assertTrue(prompts)

    async def test_high_risk_still_asks(self):
        for text in ("支付订单", "删掉文件", "转账给他", "发送邮件", "输入密码"):
            returns, prompts = await self.replay(True, kind="assistant", task="请问Codex如何" + text, query=text)
            self.assertFalse(returns)
            self.assertTrue(prompts)

    async def test_unverified_or_interrupted_still_asks(self):
        for verified, options in [(False, {}), (True, {"extra": "press tab\n"}), (True, {"query": "其他"})]:
            returns, prompts = await self.replay(verified, **options)
            self.assertFalse(returns)
            self.assertTrue(any("press return" in p for p in prompts))
