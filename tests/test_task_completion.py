"""Real session and safety gate with an offline planner and a recording desktop."""
import asyncio
import json
from io import BytesIO
from unittest import IsolatedAsyncioTestCase
from unittest.mock import patch
from uuid import uuid4

import httpx
import pytest
from PIL import Image

from brain_host import as_brain_host
from freefall.config import Config
from freefall.providers.fake import FakeProvider
from freefall.server import Hub
from freefall.server.session import HEADER
from ws_test_server import socket_dir, ws_connection


@pytest.fixture(autouse=True)
def mac_input(monkeypatch):
    as_brain_host(monkeypatch, "macos")


class DroppedStream(FakeProvider):
    """Break a planner stream after the client receives the selected line."""
    def __init__(self, script, line):
        super().__init__(script=script)
        self.line = line
        self.received = asyncio.Event()
        self.lost = False

    async def stream(self, *args, **kwargs):
        async for chunk in super().stream(*args, **kwargs):
            yield chunk
        if not self.lost and self.line in self.scripts[len(self.calls) - 1]:
            await self.received.wait()
            self.lost = True
            yield 'press ret'  # incomplete suffix must not run
            raise httpx.RemoteProtocolError("connection reset")


class TaskCompletionTests(IsolatedAsyncioTestCase):
    async def replay(self, task, scripts, *, target=None, refusal=None, bind=True, frames=True, retained=False):
        provider = scripts if isinstance(scripts, FakeProvider) else FakeProvider(script=scripts)
        config = Config(provider="openai-compatible:mock", decider="local", stt="fake:test",
                        app_response_timeout_s=0.05, max_turns=6)
        hub = Hub(config)
        token = str(uuid4())
        seq = 0
        self.commands, self.prompts, self.calls = [], [], provider.calls
        self.details = []
        with socket_dir() as tmp, patch("freefall.server.session.get_provider", return_value=provider):
            async with ws_connection(hub.websocket, tmp + "/ws") as ws:
                async def send(kind, **data):
                    await ws.send(json.dumps(dict(type=kind, data=data)))

                async def frame():
                    nonlocal seq
                    seq += 1
                    buf = BytesIO()
                    Image.new("RGB", (128, 96), (seq * 15 % 256, 0, 0)).save(buf, "JPEG")
                    await ws.send(HEADER.pack(1, float(seq), seq) + buf.getvalue())
                    await send("media.frame.meta", seq=seq, display=1)

                await send("session.create", mode="background", modes=["background", "dry-run"],
                           platform="macos", confirmations=True, capabilities=["draw", "ax.query", "task.verify", "capture.on_request"])
                scope = None
                await send("input.text.append", text=task)
                async with asyncio.timeout(10):
                    while True:
                        event = json.loads(await ws.recv())
                        evt, data = event["type"], event["data"]
                        if evt == "capture.request":
                            if data["active"]:
                                self.assertIsNone(scope)
                                scope = data["capture_id"]
                                await send("capture.ready", capture_id=scope)
                                await frame()
                            else:
                                self.assertEqual(scope, data["capture_id"])
                                scope = None
                        elif evt == "computer.label.updated" and data.get("detail"):
                            self.details.append(data["detail"])
                        elif evt == "ax.query":
                            await send("ax.result", query_id=data["query_id"], elements=[target] if target else [])
                        elif evt == "computer.commands":
                            for cmd in data["cmds"]:
                                line = cmd["line"]
                                self.commands.append(line)
                                if isinstance(provider, DroppedStream) and line == provider.line:
                                    provider.received.set()
                                    await asyncio.sleep(0.05)  # ack arrives AFTER the stream is lost
                                obs = {}
                                if line.startswith("open "):
                                    obs = dict(open="app", view_after=str(seq))
                                if bind and line.startswith("type "):
                                    obs = dict(query_return=token, query_names="内容", query_kind="field")
                                if line == "press return" and bind:
                                    self.assertEqual(cmd.get("query_return"), token)
                                    if retained:
                                        obs["input_unchanged"] = "true"
                                failure = refusal if line == "press cmd+a" or line.startswith("open ") else None
                                if refusal == "search_focus_changed":
                                    failure = refusal if line == "press return" else None
                                await send("computer.command.results", results=[
                                    dict(cmd_id=cmd["cmd_id"], at=seq, ok=not failure, error=failure, observed=obs)])
                                if frames:
                                    await frame()
                        elif evt == "confirm.request":
                            self.prompts.append(data["summary"])
                            await send("confirm.reply", confirm_id=data["confirm_id"], approved=False)
                        elif evt == "task.updated" and data["state"] in ("done", "failed", "stopped"):
                            self.assertIsNone(scope)
                            self.notes = data["notes"]
                            return data["state"]

    async def test_switch_to_bound_window_discards_old_commands_and_verifies_reply(self):
        state = await self.replay("打开 ExampleApp，新建会话查询天气", [
            'open "ExampleApp"\nclick 80 20\ntype "ExampleApp"\npress return\n',
            'press cmd+n\n',
            'type "示例市天气如何？"\npress return\n',
            'wait 5000\n',
            'done "天气答复已显示"\n',
        ])
        self.assertEqual(state, "done")
        self.assertFalse(self.prompts)
        self.assertEqual(self.commands, ['open "ExampleApp"', 'press cmd+n', 'type "示例市天气如何？"',
                                         'press return', 'wait 5000', 'done "天气答复已显示"'])
        self.assertEqual(self.calls[1]["images"], 1)

    async def test_explaining_failure_after_open_does_not_mark_done(self):
        state = await self.replay("打开 ExampleApp，查询天气", [
            'open "ExampleApp"\n', 'say "未能确认新会话或查看天气预报"\n',
        ])
        self.assertEqual(state, "stopped")

    async def test_missing_requested_app_does_not_redirect_the_task(self):
        state = await self.replay("打开 ExampleApp，新建会话", [
            'open "ExampleApp"\npress cmd+n\n',
            'open "Terminal"\n',
        ], refusal="open_not_found")
        self.assertEqual(state, "stopped")
        self.assertEqual(self.commands, ['open "ExampleApp"'])

    async def test_recover_and_finish_in_an_arbitrary_app(self):
        state = await self.replay("请在新会话查询一下今天示例市的天气如何", [
            'press cmd+a\ntype "错误的旧计划"\n',
            'type "今天示例市的天气怎么样？"\ndone "已输入"\n',
            'done "已完成"\n',
            'box 10 10 50 20 "发送"\nwait 100\npress return\ndone "已提交"\n',
            'done "已出现天气答复"\n',
        ], refusal="selection_unverified")
        self.assertEqual(state, "done")
        self.assertFalse(self.prompts)
        self.assertEqual(self.commands, ["press cmd+a", 'type "今天示例市的天气怎么样？"',
                          'box 10 10 50 20 "发送"', "wait 100", "press return", 'done "已出现天气答复"'])

    async def test_unlabelled_custom_control_and_plain_keys(self):
        for command in ("press return", "press space", "press =", "click 10 20"):
            state = await self.replay("完成本地预览", [command + '\ndone "ok"\n', 'done "预览已显示"\n'], bind=False)
            self.assertEqual(state, "done")
            self.assertEqual(self.commands, [command, 'done "预览已显示"'])
            self.assertFalse(self.prompts)

    async def test_draft_and_auto_update_need_no_extra_key(self):
        state = await self.replay("只填写名称，留在输入框", [
            'type "new project"\ndone "ok"\n', 'done "TEXT_ONLY 输入框显示 new project"\n',
        ])
        self.assertEqual(state, "done")
        self.assertFalse(self.prompts)
        self.assertEqual(len(self.commands), 2)
        self.assertTrue(self.commands[-1].startswith("done "))

    async def test_real_controls_and_dangerous_intent_still_ask(self):
        for task, cmd, target in [
            ("继续", "press return", dict(role="AXButton", title="确认", dialog="确定要删除记录吗？")),
            ("继续", "click 20 30", dict(role="AXButton", title="确认支付")),
            ("继续", "press space", dict(role="AXButton", title="Send email")),
            ("填写", 'type "abc"', dict(role="AXSecureTextField")),
            ("给他转账", "press return", None),
            ("继续", "press cmd+delete", None),
        ]:
            self.assertEqual(await self.replay(task, [cmd + '\ndone "ok"\n'], target=target, bind=False), "stopped")
            self.assertTrue(self.prompts)
            self.assertFalse(self.commands)

    async def test_retained_input_requires_inspection_and_an_alternate_action(self):
        state = await self.replay("生成本地预览", [
            'type "2026"\npress return\n',
            'done "ok"\n',
            'click 40 50\n',
            'done "预览窗口已显示"\n',
        ], retained=True)
        self.assertEqual(state, "done")
        self.assertFalse(self.prompts)
        self.assertEqual(self.commands, ['type "2026"', "press return", "click 40 50", 'done "预览窗口已显示"'])

    async def test_say_and_board_updates_cannot_close_pending_input(self):
        state = await self.replay("生成图表", [
            'type "2026"\ntask done 1\n',
            'say "请自己按回车"\n',
            'press return\n',
            'done "图表已显示"\n',
        ])
        self.assertEqual(state, "done")
        self.assertFalse(self.prompts)
        self.assertNotIn("task done 1", self.commands)
        self.assertEqual(self.commands[-2:], ["press return", 'done "图表已显示"'])

    async def test_direct_user_key_uses_the_same_gate(self):
        state = await self.replay("press return", ['done "ok"\n'], bind=False)
        self.assertEqual(state, "done")
        self.assertEqual(self.commands, ["press return"])
        self.assertFalse(self.prompts)
        state = await self.replay("press return", ['done "ok"\n'], bind=False,
                                  target=dict(role="AXButton", title="确认订单"))
        self.assertEqual(state, "stopped")
        self.assertTrue(self.prompts)
        self.assertFalse(self.commands)

    async def test_connection_lost_while_checking_result_never_resubmits(self):
        class Flaky(FakeProvider):
            lost = False

            async def stream(self, *args, **kwargs):
                if len(self.calls) == 2 and not self.lost:
                    self.lost = True
                    raise httpx.ConnectError("offline")
                async for part in super().stream(*args, **kwargs):
                    yield part

        provider = Flaky(script=['type "明日气温"\npress return\n', 'wait 100\n', 'done "答复已显示"\n'])
        state = await self.replay("查询一下明日气温", provider)
        self.assertEqual(state, "done")
        self.assertTrue(provider.lost)
        self.assertFalse(self.prompts)
        self.assertEqual(self.commands, ['type "明日气温"', 'press return', 'wait 100', 'done "答复已显示"'])

    async def test_disconnect_during_typing_uses_new_frame_and_the_original_receipt(self):
        line = 'type "请查询今天示例市天气并给出穿衣建议。"'
        provider = DroppedStream(['open "Example"\n', line + '\n', line + '\npress return\npress return\n',
                                  'wait 5000\n', 'done "天气答复和穿衣建议已显示"\n'], line)
        state = await self.replay("打开 Example，新建会话，查询示例市天气和穿衣建议", provider)
        self.assertTrue(provider.lost)
        self.assertEqual(state, "done")
        self.assertFalse(self.prompts)
        self.assertEqual(self.commands, ['open "Example"', line, 'press return', 'wait 5000',
                                         'done "天气答复和穿衣建议已显示"'])
        self.assertEqual(self.details, ["已输入，正在重连核对输入框"])
        self.assertIn("Text already entered", self.calls[2]["messages"][-1].content)

    async def test_disconnect_during_return_never_repeats_submission(self):
        provider = DroppedStream(['open "Example"\n', 'type "海拔"\npress return\n',
                                  'press return\nclick 20 20\nwait 5000\n', 'done "海拔结果已显示"\n'], 'press return')
        state = await self.replay("打开 Example 查询海拔", provider)
        self.assertTrue(provider.lost)
        self.assertEqual(state, "done")
        self.assertEqual(self.details, ["已按提交键，正在重连核对结果"])
        self.assertEqual(self.commands, ['open "Example"', 'type "海拔"', 'press return', 'wait 5000',
                                         'done "海拔结果已显示"'])
        self.assertFalse(self.prompts)

    async def test_disconnect_cannot_submit_a_changed_field(self):
        provider = DroppedStream(['open "Example"\n', 'type "海拔"\n', 'press return\n',
                                  'press return\n'], 'type "海拔"')
        state = await self.replay("打开 Example 查询海拔", provider, refusal="search_focus_changed")
        self.assertEqual(state, "stopped")
        self.assertIn("未按回车", self.notes[-1])
        self.assertEqual(self.commands.count("press return"), 1)

    async def test_disconnect_without_editor_proof_never_sends_a_blind_return(self):
        provider = DroppedStream(['open "Example"\n', 'type "海拔"\n', 'press return\n'], 'type "海拔"')
        state = await self.replay("打开 Example 查询海拔", provider, bind=False)
        self.assertEqual(state, "stopped")
        self.assertIn("未按回车", self.notes[-1])
        self.assertNotIn("press return", self.commands)

    async def test_disconnect_after_typing_a_draft_does_not_invent_a_return(self):
        provider = DroppedStream(['open "Example"\n', 'type "海拔"\n', 'done "TEXT_ONLY 输入框显示海拔"\n'],
                                 'type "海拔"')
        state = await self.replay("打开 Example 只填写海拔", provider)
        self.assertEqual(state, "done")
        self.assertNotIn("press return", self.commands)

    async def test_window_must_be_visible_before_typing(self):
        state = await self.replay("打开 Example 做计算", ['open "Example"\npress 1\n'],
                                  refusal="window_not_visible")
        self.assertEqual(state, "stopped")
        self.assertIn("前台", self.notes[-1])
        self.assertEqual(self.commands, ['open "Example"'])

    async def test_no_replay_of_partially_dispatched_stream(self):
        class Partial(FakeProvider):
            attempts = 0

            async def stream(self, *args, **kwargs):
                self.attempts += 1
                yield 'type "预览"\n'
                await asyncio.sleep(0.2)
                raise httpx.ReadError("stream interrupted")

        provider = Partial()
        state = await self.replay("填写预览", provider)
        self.assertEqual(state, "stopped")
        self.assertEqual(provider.attempts, 1)
        self.assertEqual(self.commands, ['type "预览"'])

    async def test_no_post_action_frame_cannot_complete(self):
        state = await self.replay("调整预览", ['click 20 20\ndone "ok"\n'], frames=False)
        self.assertEqual(state, "stopped")
        self.assertEqual(self.commands, ["click 20 20"])
