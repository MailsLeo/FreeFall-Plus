"""Per-run bridge from the streaming planner to an acknowledging client."""

import asyncio
import base64
import re
import uuid
from dataclasses import dataclass
from io import BytesIO
from urllib.parse import unquote

import httpx
from PIL import Image
from .. import draw
from ..act.quartz import DryRunBackend
from ..act.executor import Executor, ExecResult
from ..brain.loop import Brain
from ..clock import ActionTiming
from ..commands import COORD_VERBS, ELEMENT_REF_VERBS, GUIDE_VERBS, MUTATING, Command, describe_command, parse_line, quote
from ..decide.local import risky
from ..elements import _clean_text
from ..safety.gate import MODIFIER_KEYS, SafetyGate, Verdict, plain_line


def target(cmd, frame):
    if cmd.verb in ELEMENT_REF_VERBS:
        el = cmd.args["element"]
        return dict(x=el["x"] + el["w"] // 2, y=el["y"] + el["h"] // 2, display=frame.meta.get("display", 0))
    if cmd.verb not in COORD_VERBS:
        return None
    a = cmd.args
    return dict(
        x=a.get("x", a.get("x1")),
        y=a.get("y", a.get("y1")),
        display=frame.meta.get("display", 0),
    )


CLIPBOARD_NOTICE = "I copied a picture to your clipboard. It replaced what you had copied before."


def crop_png(frame, a):
    """`copy X Y W H`: that region of `frame` as a base64 PNG with its size,
    clipped to the frame, or None when nothing of it is inside."""
    try:
        img = Image.open(BytesIO(frame.jpeg))
        box = (max(0, a["x"]), max(0, a["y"]), min(img.width, a["x"] + a["w"]), min(img.height, a["y"] + a["h"]))
        if box[2] - box[0] < 2 or box[3] - box[1] < 2:
            return None
        crop = img.crop(box).convert("RGB")
        buf = BytesIO()
        crop.save(buf, "PNG")
    except Exception:
        return None
    return dict(png=base64.b64encode(buf.getvalue()).decode("ascii"), width=crop.width, height=crop.height)


def stale(cmd, frame, latest, now):
    if cmd.verb in ELEMENT_REF_VERBS:
        return False  # the client re-reads the element itself before acting
    point = target(cmd, frame)
    if not point or latest is frame or now - frame.t <= 1.5:
        return False
    if (frame.width, frame.height, frame.meta.get("display")) != (
        latest.width,
        latest.height,
        latest.meta.get("display"),
    ):
        return True
    if frame.jpeg == latest.jpeg:
        return False
    x, y = point["x"], point["y"]
    u, v = cmd.args.get("x2", x), cmd.args.get("y2", y)
    box = (min(x, u) - 8, min(y, v) - 8, max(x, u) + 9, max(y, v) + 9)

    def pixels(f):
        with Image.open(BytesIO(f.jpeg)) as im:
            return im.crop(box).tobytes()

    return pixels(frame) != pixels(latest)


def search_navigation(text: str, task: str) -> bool:
    """Only the requested search term or a known search destination. Never arbitrary URLs."""
    if not isinstance(text, str) or not isinstance(task, str) or not 1 <= len(text) <= 1024:
        return False
    if not re.search(r"搜索|搜尋|搜一下|搜一搜|查找|查询|百度|地图|地圖|谷歌|\b(?:search|google|baidu|maps)\b", task, re.I):
        return False
    if text.removesuffix("/") in ("https://map.baidu.com", "https://www.baidu.com", "map.baidu.com", "www.baidu.com") and "百度" in task:
        return True
    query = text
    if text.startswith("https://"):
        m = re.fullmatch(
            r"https://(?:(?:www\.)?baidu\.com/s\?wd=|map\.baidu\.com/search/|"
            r"(?:www\.)?google\.com/search\?q=|(?:www\.)?bing\.com/search\?q=)([^/?#&]+)", text
        )
        if not m:
            return False
        query = unquote(m[1].replace("+", " "))
    # No schemes, paths, fragments, hidden controls, extra parameters or
    # encoded redirects. Preserve the user's words, not text from a page.
    return (bool(re.fullmatch(r"[\w -]{1,160}", query)) and any(ch.isalpha() for ch in query)
            and query.casefold() in task.casefold())


@dataclass
class QueryReceipt:
    serial: int
    token: str
    kind: str
    text: str
    names: str

    def legacy_matches(self, task: str) -> bool:
        """Only for old clients with no per-action destination checks."""
        if self.kind == "chrome":
            return search_navigation(self.text, task)
        if not plain_line(self.text) or len(self.text) > 256 or any(risky(t) for t in (task, self.text, self.names)):
            return False
        # Only text supplied by the user. The planner can't append another
        # instruction, take content from the page or submit an existing draft.
        query = self.text.strip().rstrip("。.!！?？").strip().casefold()
        if not query or query not in task.casefold() or not any(c.isalnum() for c in query):
            return False
        if self.kind == "search":
            return bool(re.search(r"搜|查找|查询|查詢|查一下|查查|检索|寻找|\b(search|find|look up)\b", task, re.I))
        if self.kind == "assistant":
            return (bool(re.search(r"codex|chat\s*gpt", task, re.I))
                    and bool(re.search(r"问|問|请教|咨询|詢問|\bask\b", task, re.I))
                    and not re.search(r"执行|运行|改写|更改|修改|安装|授权|发给|转发|清空|覆盖|\b(run|execute|install|edit)\b",
                                      task, re.I))
        return False


class WireGate(SafetyGate):
    def __init__(self, session, decider):
        self.s = session
        self.search_focus = None
        self.user_goal = None
        self.last_input = ""
        cfg = session.cfg
        live = session.mode != "dry-run"
        super().__init__(
            decider,
            live=live,
            confirm=self.ask,
            threshold=cfg.risk_threshold,
            timeout_s=cfg.risk_timeout_s,
            # risk_check = "off" only applies to dry runs. In background and
            # drive mode, sends, deletes, purchases, payments and credentials
            # are always risk-checked, whatever the config file says; they ask
            # first unless the user turned confirmations off in the app.
            mode=cfg.risk_check if not live else "mutating",
            confirmations=getattr(session, "confirmations", True),
            platform=getattr(session, "platform", None),
            fast_path=cfg.risk_fast_path,
        )

        self.held = session.held

    def reported_held(self) -> set[str]:
        """Keys the client says are down (client.state `held`), named as the
        gate names them (mouse_left is the mouse). A report the gate cannot
        read counts as every modifier held."""
        names = self.s.state.get("held") or []
        if not isinstance(names, list) or not all(isinstance(k, str) for k in names):
            return set(MODIFIER_KEYS)
        return {"mouse" if k.startswith("mouse") else k for k in names}

    # The gate's own held set holds only keys it approved; the client
    # reports what is really down. After a desync (a reconnect with cmd
    # still down, the set cleared on Paused or Listening) either can miss a
    # key, so a key either one holds counts: `press delete` under a reported
    # cmd asks like `press cmd+delete`.
    def held_keys(self, held=()):
        return super().held_keys(set(held) | self.reported_held())

    def mouse_held(self, held=()):
        return super().mouse_held(set(held) | self.reported_held())

    async def ask(self, cmd, verdict):
        s = self.s
        key = uuid.uuid4().hex
        await s.label("Waiting for you")
        # A floor on the target names what the line lands on: `press space
        # (button "Delete selected")`, `press #2 (button "OK" in dialog ...)`.
        target = (
            verdict.reason.removeprefix("target is ")
            if verdict.reason.startswith("target is ")
            else (verdict.reason if verdict.reason.startswith("the focused element") else "")
        )
        what = f"{cmd.raw} ({target})" if target else describe_command(cmd)
        approved = await s.request(
            key,
            "confirm.request",
            60,
            confirm_id=key,
            cmd_id=s.cmd_id,
            summary=what + (" (held: " + ", ".join(sorted(self.held)) + ")" if self.held else ""),
            countdown_s=60,
        )
        await s.label("Working")
        return approved is True

    async def risk(self, cmd, frame, context, under="", targets=()):
        if self.user_goal:
            # An overlay caption or spoken narration is not an action target.
            # Check the request, actual input, proposed command and real controls.
            context = "" if cmd.verb == "open" else f"Task: {self.user_goal}\nLast input: {self.last_input}"
        return await super().risk(cmd, frame, context, under, targets)

    async def check_destination(self, cmd, v, receipt):
        """Read the destination *after* preceding commands ran. A streamed
        assessment can be several focus changes behind the actual keyboard."""
        plain_key = cmd.verb == "press" and cmd.args["keys"] in (["return"], ["space"])
        typing = cmd.verb == "type" and plain_line(cmd.args["text"])
        click = cmd.verb in ("click", "double")
        if not (plain_key or typing or click) or self.held_keys() or self.mouse_held():
            return v
        unknown = v.action == "confirm" and v.reason == "the focused element is unknown"
        if v.action != "allow" and not unknown:
            return v
        if receipt:
            # The client rechecks the identity, name, text and process on use.
            targets = [{"role": "AXTextField", "title": receipt.names}]
        else:
            key = "ax_" + uuid.uuid4().hex
            point = [cmd.args["x"], cmd.args["y"]] if click else []
            reply = await self.s.request(key, "ax.query", 1.5, query_id=key, action_target=point)
            if not reply or not isinstance(reply.get("elements"), list):
                cmd.args["target_unavailable"] = True
                return Verdict("deny", "target check unavailable")
            targets = [el for el in reply["elements"] if isinstance(el, dict)]
        why = self.floor(cmd, targets=targets)
        if any(el.get("role") == "AXSecureTextField" for el in targets):
            why = "target is a secure field"
        if any(risky(t) for t in (self.user_goal, self.last_input, cmd.raw)):
            why = why or "high-risk request or input"
        if why:
            return Verdict("confirm", why, v.risk, v.decision_ms, v.backend)
        # Some custom controls expose no accessibility node. Only a missing
        # name may be resolved this way, never a risky score or a rule.
        if unknown and v.risk is not None and v.risk < self.threshold:
            return Verdict("allow", "low-risk user action", v.risk, v.decision_ms, v.backend)
        return v

    async def finalize(self, cmd, v):
        focus, self.search_focus = self.search_focus, None
        receipt = focus[1] if focus and focus[0] is cmd and not self.held_keys() and not self.mouse_held() else None
        if self.user_goal:
            v = await self.check_destination(cmd, v, receipt)
        elif receipt and v.action == "confirm" and v.reason == "the focused element is unknown":
            # Old clients provide only the earlier query-specific proof.
            _, _, frame, context = focus
            target = {"role": "AXTextField", "label": receipt.names}
            v = await self.assess(cmd, frame, context, targets=[target])
        if receipt and v.action != "deny":
            cmd.args["chrome_search" if receipt.kind == "chrome" else "query_return"] = receipt.token
        v = self.ordered_verdict(cmd, v)
        s = self.s
        await s.emit(
            "computer.safety.finished",
            cmd_id=s.cmd_id,
            outcome="block" if v.action == "deny" else v.action,
            risk=v.risk,
            reason=v.reason,
        )
        return await super().finalize(cmd, v)


class DryRunOnly(ValueError):
    """A scripted (fake:) planner asked to act outside dry-run."""

    MESSAGE = (
        "The Demo model is scripted and runs in dry-run only. "
        "Switch to Dry-run, or pick a real model for Background or Drive."
    )

    def __init__(self, message: str = MESSAGE):
        super().__init__(message)


SCRIPTED_VENDORS = {"fake"}


def scripted(spec: str | None) -> bool:
    """True for providers that replay a fixed script instead of looking at the screen."""
    return (spec or "").partition(":")[0].strip().lower() in SCRIPTED_VENDORS


class WireSink(Executor):
    def __init__(self, session, scripted=False):
        super().__init__(DryRunBackend(), session.clock)
        self.s = session
        # Set when a scripted planner drives this sink: its lines never leave dry-run.
        self.scripted = scripted
        self.clipboard_said = False
        self.search_receipt = None
        self.calculator_digit = None
        self.pixel_click = False
        self.input_unchanged = False
        self.view_after = None
        self.bound_app = None

    async def execute(self, cmd, frame):
        s = self.s
        if self.scripted and not s.scripted_ok(s.mode):
            return ExecResult(cmd, error="dry_run_only")
        if s.mode == "guide" and cmd.verb not in GUIDE_VERBS:
            # The brain refuses these first; this holds even if a caller skips it.
            return ExecResult(cmd, error="guide_mode: Guide never acts")
        if cmd.verb == "say":
            await s.emit("say", text=cmd.args["text"])
        if cmd.verb == "task":
            await s.publish_tasks()
        if s.local:
            res = await super().execute(cmd, frame)
            if cmd.verb == "scroll" and res.error is None:
                s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
            return res
        s.validate_mode(s.mode)
        if stale(cmd, frame, s.ring.newest(), s.clock.now()):
            return ExecResult(cmd, error="stale_target")
        if cmd.verb == "inspect":
            await s.emit("ink.draw", shape="rect", params=cmd.args, color="#4285ff", ttl_ms=1200)
        item = dict(
            cmd_id=s.cmd_id,
            line=cmd.raw,
            seq=frame.seq,
            frame_seq=frame.seq,
            mode=s.mode,
        )
        if cmd.verb == "press" and cmd.args.get("chrome_search"):
            item["chrome_search"] = cmd.args["chrome_search"]
        if cmd.verb == "press" and cmd.args.get("query_return"):
            item["query_return"] = cmd.args["query_return"]
        if cmd.verb == "press" and cmd.args.get("calculator_equals"):
            item["calculator_equals"] = cmd.args["calculator_equals"]
        if point := target(cmd, frame):
            item["target"] = point
        if cmd.verb == "copy":
            # The picture is cut from the frame the model looked at, so it is
            # exactly what it asked for and nothing the client did not send.
            image = crop_png(frame, cmd.args)
            if image is None:
                return ExecResult(cmd, error="bad_command: nothing to copy in that region")
            item["image"] = image
        if cmd.verb in ELEMENT_REF_VERBS:
            if cmd.args.get("table") is None:
                return ExecResult(cmd, error="no element table")
            # The client resolves #N in this table and re-reads the element.
            item["element"] = dict(table=cmd.args["table"], n=cmd.args["el"])
            if cmd.args.get("ax_only"):
                # The line took the gate's fast path: no click or keys at the
                # element's centre if AX focus fails (ax_focus_failed).
                item["ax_only"] = True
        decided = s.clock.now()
        await s.label("Working")
        reply = await s.request(s.cmd_id, "computer.commands", 30, cmds=[item])
        if not reply or reply.get("ok") is not True:
            return ExecResult(cmd, error=(reply or {}).get("error") or "no acknowledgement")
        observed = reply.get("observed")
        if cmd.verb == "open" and s.planning and s.scoped_capture and isinstance(observed, dict):
            if observed.get("view_unavailable") == "true":
                return ExecResult(cmd, error="view_unavailable")
            after = observed.get("view_after")
            if isinstance(after, str) and re.fullmatch(r"[0-9]{1,10}", after):
                self.view_after = int(after)
                self.bound_app = cmd.args["text"] if observed.get("open") == "app" else None
                s.ring.discard_through(self.view_after)
        self.input_unchanged = isinstance(observed, dict) and observed.get("input_unchanged") == "true"
        if (cmd.verb == "press" and len(cmd.args["keys"]) == 1
                and re.fullmatch("[0-9]", cmd.args["keys"][0]) and isinstance(observed, dict)):
            token = observed.get("calculator_digit")
            if isinstance(token, str) and re.fullmatch(r"[a-fA-F0-9-]{36}", token):
                self.calculator_digit = (s.serial, token)
        if cmd.verb == "click" and s.mode == "background" and isinstance(observed, dict):
            self.pixel_click = observed.get("via") == "pid-events"
        if cmd.verb in ("type", "el_type") and s.mode == "background" and isinstance(observed, dict):
            token, kind, names = observed.get("chrome_search"), "chrome", ""
            if not token:
                token = observed.get("query_return")
                kind, names = observed.get("query_kind"), observed.get("query_names")
            if (isinstance(token, str) and re.fullmatch(r"[a-fA-F0-9-]{36}", token)
                    and kind in ("chrome", "assistant", "search", "field") and isinstance(names, str) and len(names) <= 520):
                self.search_receipt = QueryReceipt(s.serial, token, kind, cmd.args["text"], names)
        if cmd.verb in MUTATING:
            acked = s.clock.now()
            s.acted.append((acked, cmd.verb, cmd.raw))
            s.action_times.append(
                dict(
                    line=cmd.raw,
                    frame_t=frame.t,
                    decided_t=decided,
                    posted_t=client_to_session(reply.get("at"), s.ring.newest()),
                    acked_t=acked,
                )
            )
        if cmd.verb == "copy" and s.mode != "dry-run" and not self.clipboard_said:
            # The picture replaced whatever the user had copied: say so, once per task.
            self.clipboard_said = True
            await s.emit("say", text=CLIPBOARD_NOTICE)
        if cmd.verb == "scroll":  # "again" / "a little more" repeat it (instant.py)
            s.last_scroll = (s.clock.now(), cmd.args["dx"], cmd.args["dy"])
        return ExecResult(cmd, posted_t=s.clock.now())


# The planner may inspect and recover from known background failures. An
# ambiguous edit needs a fresh observation and must never be replayed blindly.
# Safety denials, unknown errors and Drive refusals still stop the task.
RECOVERY_HINTS = {
    "selection_unverified": "Select all was unavailable. Inspect the input. If empty, type directly. If it already "
    "contains the intended text, proceed without retyping. Preserve unrelated drafts. Do not repeat select all.",
    "search_focus_changed": "The query field or its text changed. No Return was sent. Check the current app and field before trying again.",
    "no_target_app": 'no app is receiving input yet. Write open "App name" for the app you need, or click '
    "inside one of its windows first; system-wide shortcuts such as Spotlight do not work here.",
    "open_not_found": "No matching app or folder was found. Check the exact name of the same app. "
    "Do not substitute Terminal, a website or another app. If unsure, ask for the correct name.",
    "off_target_app": "this session is limited to one app, so another app or a folder cannot be opened. Do the "
    "task inside the shared app, or tell the user with say what you need them to share.",
    "element_disabled": "that element is disabled right now. Look at the screenshot for what must happen first.",
    "off_target_element": "that element is not in the app you are working in. Use the elements listed this turn.",
}
MAX_RECOVERIES = 2  # refusals in a row before the task stops
FOCUS_REPORT_LAG_S = 1.2  # a client.state this long after a focus move reflects it


def _cmd_serial(cmd_id) -> int:
    """c_000000000012 -> 12; 0 for anything else (no command run yet)."""
    if isinstance(cmd_id, str) and cmd_id.startswith("c_") and cmd_id[2:].isdigit() and len(cmd_id) <= 24:
        return int(cmd_id[2:])
    return 0


def recoverable(error, mode):
    """The planner hint for a client refusal it may recover from, else None."""
    if not isinstance(error, str) or mode not in ("background", "dry-run"):
        return None
    return RECOVERY_HINTS.get(error.split(":")[0].strip())


def client_to_session(at, frame):
    """A client-clock time on the session clock, offset by the newest frame
    (its client timestamp vs when it reached the brain; on loopback the
    upload time, a few ms, is the error). None without both."""
    client_ts = frame.meta.get("client_ts") if frame is not None else None
    if not isinstance(at, (int, float)) or not isinstance(client_ts, (int, float)):
        return None
    return at + (frame.t - client_ts)


PLANNER_DISCONNECT = (httpx.NetworkError, httpx.TimeoutException, httpx.RemoteProtocolError)


class SessionBrain(Brain):
    _recoveries = 0
    _pending_input = False
    _unchanged_return = False
    _reminded = False
    _needs_frame = False
    _attempted_action = False
    _checkpoint = None
    _resuming = False
    _resumes = 0
    stops_on_refused_line = False  # _dispatch below stops or recovers on each line

    def frontmost_app(self):
        """The client's last report (client.state); None in Private mode when
        another app is in front, or before the first report."""
        name = self.executor.s.state.get("frontmost_app")
        return name if isinstance(name, str) else None

    def notes_app(self):
        """The target app when the session has one (input goes only there),
        else the app the client reports in front."""
        return self.executor.s.target_app or self.frontmost_app()

    def _note_focus_moved(self):
        # Kept on the session, not this brain: each task (and each Insert)
        # gets a new brain, and the client's report may predate any of them.
        super()._note_focus_moved()
        s = self.executor.s
        s.focus_moved_t = self._focus_moved_t
        s.focus_moved_serial = s.serial

    def client_focus(self):
        """The focused element of the target app (the frontmost app without
        one) from the client's last client.state `ax_focus`: {role, title,
        context?}, where context is the title and text of the dialog around
        it. Untrusted app text, read only by the safety gate.

        None when the report may predate the last line that moved focus.
        `after_cmd` names the last command the client had run when it started
        reading focus; a focus-moving line with a later id makes the report
        stale however recently it arrived (a slow read reports old focus).
        A report without `after_cmd` counts only before any line moved focus.
        Also, a report counts only once it arrived FOCUS_REPORT_LAG_S after
        that line ran."""
        s = self.executor.s
        if getattr(s, "state_t", 0.0) < getattr(s, "focus_moved_t", 0.0) + FOCUS_REPORT_LAG_S:
            return None
        f = s.state.get("ax_focus")
        if not isinstance(f, dict):
            return None
        after = _cmd_serial(f.get("after_cmd"))
        if after < getattr(s, "focus_moved_serial", 0) or after > s.serial:
            # Older than the last focus move, or naming a command this
            # session never sent (c_999999999999): not a report to trust.
            return None
        role, title, context = (_clean_text(f.get(k)) for k in ("role", "title", "context"))
        if not role:
            return None
        el = {"role": role[:64]}
        if title:
            el["title"] = title
        if context:
            el["dialog"] = context
        return el

    async def _dispatch(self, cmd, timing, frame, assessment=None):
        if not self._releasing and self.executor.view_after is not None and frame.seq <= self.executor.view_after:
            # The rest of this streamed plan saw another window, including
            # any queued click, keystroke or done. Replan from the new view.
            self._not_run(cmd)
            if assessment is not None:
                assessment.cancel()
            return
        if cmd.verb == "point" or self.refuses(cmd):
            # Not sent to the client: the pointer lane returns lines, and each
            # one comes back through this method (cmd id, gate, client ack).
            # Guide mode refuses acting lines before they get a command id.
            return await Brain._dispatch(self, cmd, timing, frame, assessment)
        s = self.executor.s
        if (self.interrupted.is_set() or self.killswitch.stopped) and not self._releasing:
            self._not_run(cmd)
            if assessment:
                assessment.cancel()
            return
        if self.refuses_draw(cmd, timing, assessment):
            return  # over a limit or not drawable on this client: no command id, the run goes on
        if self._resuming and not self._releasing and cmd.verb in MUTATING:
            # A new plan may start by repeating the lost turn. Keep the
            # one-use field proof intact. Never repeat an acknowledged submit.
            submit = cmd.verb == "press" and cmd.args["keys"] == ["return"]
            if self._checkpoint == "typed" and submit:
                receipt = self.executor.search_receipt
                if not receipt or receipt.serial != s.serial or self.gate.held_keys() or self.gate.mouse_held():
                    self._not_run(cmd)
                    if assessment is not None:
                        assessment.cancel()
                    self.killswitch.trigger("重连后无法核实原输入框，未按回车")
                    return
            elif self._checkpoint == "submitted" or cmd.verb in ("type", "el_type", "open"):
                self._not_run(cmd)
                if assessment is not None:
                    assessment.cancel()
                self.feedback.append("Skipped replay after disconnection. Check the current result. Do not start over.")
                return
        if (self.gate.user_goal and cmd.verb == "task" and cmd.args.get("op") == "done"
                and cmd.args.get("id") == s.current):
            # The task board must not bypass verification of the running goal.
            if assessment is not None:
                assessment.cancel()
            self.feedback.append("Finish the active request using done with visible evidence, not task done.")
            return
        if self.gate.user_goal and cmd.verb == "done":
            # The planner cannot see the effects of its own streamed actions.
            # Only accept completion on a later observation, including after
            # nested pointer actions, and never post a premature done to the UI.
            summary = cmd.args["text"].strip()
            text_only = summary.startswith("TEXT_ONLY ") and summary[10:].strip()
            if self._needs_frame or not summary or ((self._pending_input or self._unchanged_return) and not text_only):
                if assessment is not None:
                    assessment.cancel()
                self.feedback.append("Completion deferred. Verify the requested outcome on the latest screen. "
                                     "If input is still pending, finish the operation. If text should stay in the "
                                     'field and the requested result is visible, use done "TEXT_ONLY <visible evidence>".')
                return
            if text_only:
                cmd = Command("done", {"text": text_only}, "done " + quote(text_only), cmd.index)
        if not s.local:
            self.executor.held.keys = list(s.state.get("held", []))
        receipt, self.executor.search_receipt = self.executor.search_receipt, None
        digit, self.executor.calculator_digit = self.executor.calculator_digit, None
        # Only the immediately preceding digit in system Calculator can bind
        # this key. Assess the actual equals key and never send a generic Return.
        if (digit and digit[0] == s.serial and s.mode == "background" and not s.local
                and cmd.verb == "press" and cmd.args.get("keys") in (["return"], ["="])
                and not self.gate.held_keys() and not self.gate.mouse_held()):
            if cmd.args["keys"] == ["return"]:
                previous = await assessment if assessment is not None else None
                if previous is None or previous.action == "allow" or (
                    previous.action == "confirm" and previous.reason == "the focused element is unknown"
                ):
                    cmd = Command("press", {"keys": ["="]}, "press =", cmd.index)
                    timing.command = cmd.raw
                    if assessment is not None:
                        context = f"Task: {self.task}\nRecent: {'; '.join(self.confirmed[-4:])}"
                        assessment = asyncio.create_task(self.gate.assess(cmd, frame, context))
            if cmd.args["keys"] == ["="]:
                cmd.args["calculator_equals"] = digit[1]
        self.gate.search_focus = None
        if receipt and receipt.serial == s.serial and s.mode == "background" and not s.local:
            if cmd.verb in ("wait", "say", "note", "inspect", "point_at", "el_point") or cmd.verb in draw.ALL_DRAW_VERBS:
                # Narrating, inspecting, drawing and waiting do not change keyboard focus.
                # The client still verifies the field at the instant of Return.
                receipt.serial += 1
                self.executor.search_receipt = receipt
            elif (cmd.verb == "press" and cmd.args.get("keys") == ["return"]
                  and (self.gate.user_goal or (
                      (receipt.kind == "chrome" or s.current in s.user_tasks) and receipt.legacy_matches(self.task)
                  ))):
                context = f"Task: {self.task}\nRecent: {'; '.join(self.confirmed[-4:])}"
                self.gate.search_focus = (cmd, receipt, frame, context)
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        await s.emit("computer.safety.started", cmd_id=s.cmd_id)
        await super()._dispatch(cmd, timing, frame, assessment)
        timing.extra["cmd_id"] = s.cmd_id
        await self.report(timing)
        if self.executor.pixel_click:
            self.executor.pixel_click = False
            self.feedback.append("A coordinate click was posted, but no accessible control confirmed it. "
                                 "Check the new screen before claiming success. If unchanged, use a different route.")
        if timing.extra.get("repeat_skipped"):
            return  # The repeat guard skips this line. A different action may follow.
        error = timing.extra.get("error")
        if error and cmd.verb in draw.ALL_DRAW_VERBS:
            # A drawing the client could not show (over a password field, too
            # many on screen, drawing paused): the model gets the feedback
            # line, nothing was acted on, the run goes on.
            return
        if error or timing.extra.get("verdict") == "deny":
            self._done_summary = None
            # A previous click may have succeeded. Its screen cannot verify the refused step.
            self._refused_turn = True
            self.interrupt("command rejected")
            if error == "view_unavailable":
                self.killswitch.trigger("target window unavailable or excluded from sharing")
            elif error == "window_not_visible":
                self.killswitch.trigger("目标窗口未能显示在前台，已停止后续操作")
            elif error == "search_focus_changed" and self._resuming:
                self.killswitch.trigger("重连后无法核实原输入框或内容，未按回车")
            elif (error == "open_not_found" and cmd.verb == "open" and self.gate.user_goal
                    and cmd.args["text"].casefold() in self.gate.user_goal.casefold()):
                # A named destination is part of the request. Continuing in
                # another app can send the next keystroke to the wrong place.
                self.killswitch.trigger("no matching app or folder")
            elif cmd.args.get("target_unavailable") and self._recoveries < MAX_RECOVERIES:
                self._recoveries += 1
                self.feedback.append("The app did not respond to the target check. Nothing was posted. Recheck the screen.")
            elif (error == "replacement_unverified" and self.gate.user_goal and s.mode == "background"
                  and self._recoveries < MAX_RECOVERIES):
                self._recoveries += 1
                self._pending_input = True
                self.gate.last_input = cmd.args.get("text", "")
                self.feedback.append("The edit may have landed. Check the new field. If correct, continue to the "
                                     "final action without typing again. Never append another copy.")
                if not await s.ring.wait_for(lambda f: f.t > timing.dispatched_t, 3):
                    self.killswitch.trigger("no fresh frame after action")
            elif error == "stale_target":
                self.feedback.append("Target changed before the action. Nothing was posted. Recheck the newest frame. "
                                     "Use the visible control in the current window.")
                if not await s.ring.wait_for(lambda f: f.seq > frame.seq, 5):
                    self.killswitch.trigger("no fresh frame")
            elif (hint := recoverable(error, s.mode)) and self._recoveries < MAX_RECOVERIES:
                # The client refused the line and posted nothing: tell the
                # planner why and let it try another way on the next turn.
                self._recoveries += 1
                self.feedback.append(f"{cmd.raw} did not run ({error.split(':')[0]}): {hint}")
            else:
                self.killswitch.trigger("command failed or denied")
        elif cmd.verb == "note":
            await s.publish_tasks()
        elif cmd.verb in MUTATING:
            self._attempted_action = True
            self._recoveries = 0
            if self.gate.user_goal:
                self._checkpoint = None
                self._reminded = False
                self._needs_frame = True
                if cmd.verb in ("type", "el_type"):
                    self._checkpoint = "typed"
                    self._pending_input = True
                    self._unchanged_return = False
                    self.gate.last_input = cmd.args["text"]
                elif cmd.verb in ("click", "double", "el_press") or (
                    cmd.verb == "press" and set(cmd.args["keys"]) & {"return", "space", "="}
                ):
                    if cmd.verb == "press" and (cmd.args["keys"] == ["="] or
                                               (self._pending_input and cmd.args["keys"] == ["return"])):
                        self._checkpoint = "submitted"
                    self._pending_input = False
                    self._unchanged_return = self.executor.input_unchanged
                # Keep the replay guard through verification of a resumed Return.
                self._resuming = self._resuming and self._checkpoint == "submitted"

    async def report(self, timing):
        c = timing.clocks()
        await self.executor.s.emit(
            "clock.report",
            cmd_id=timing.extra["cmd_id"],
            obs=c["observation"],
            net=c["transport"],
            inf=c["inference"],
            line=c["line"],
            disp=c["dispatch"],
            app=c["app_response"],
            fb=c["feedback"],
        )

    async def report_updates(self):
        """Re-send clocks that gained app response or feedback since."""
        for t in self.timings:
            if t.app_response_t is not None and t.extra.get("reported") != (
                t.app_response_t,
                t.feedback_t,
            ):
                await self.report(t)
                t.extra["reported"] = (t.app_response_t, t.feedback_t)

    def _asked(self):
        if not super()._asked():
            return False
        if self.gate.user_goal and (self._pending_input or self._unchanged_return) and not self._reminded:
            self._reminded = True
            self.feedback.append("Check whether the task is complete. Continue ordinary actions yourself. "
                                 "Ask only if genuinely missing information.")
            return False
        return True

    def _await_inflight_on_stream_error(self, exc):
        s = self.executor.s
        return (isinstance(exc, PLANNER_DISCONNECT) and self.gate.user_goal and s.scoped_capture
                and s.mode == "background" and bool(self.executor.bound_app))

    def _can_resume(self, exc):
        return (self._await_inflight_on_stream_error(exc) and self._checkpoint and not self._refused_turn
                and not self.gate.held_keys() and not self.gate.mouse_held()
                and not self.killswitch.stopped and not self.interrupted.is_set())

    async def _turn(self, turn):
        after_view = self.executor.view_after
        if after_view is not None:
            if not await self.ring.wait_for(lambda f: f.seq > after_view, 12):
                self.killswitch.trigger("target window unavailable or excluded from sharing")
                return 0, True
            self.executor.view_after = None
            self.extra_images = []  # discard inspect crops of the previous desktop
            self._needs_frame = False
            if self.executor.bound_app:
                self.feedback.append(
                    f'The new screenshot is isolated to the app opened as {quote(self.executor.bound_app)}. '
                    'Its display name can differ. Previous queued commands after open did not run. '
                    'Continue the remaining steps here. Never search the Dock, hide, minimize or toggle '
                    'other windows to locate this app. Do not type its app name as the requested content.'
                )
        if self._needs_frame:
            # A post-action frame can arrive while the acknowledgement is
            # still being processed. Compare capture vs posting on client time.
            action = self.executor.s.action_times[-1]
            after = max(action["decided_t"], action["posted_t"] or action["acked_t"])
            if not await self.ring.wait_for(lambda f: f.t > after, 3):
                self.killswitch.trigger("no fresh frame after action")
                return 0, True
            self._needs_frame = False
            self.feedback.append("Check the new screen against every part of the request. An acknowledged action "
                                 "only means the input was delivered. If waiting for results, wait and inspect. "
                                 "Do not repeat an action that might already have taken effect.")
            if self._unchanged_return:
                self.feedback.append("The field still held the same text just after Return. Inspect the result. "
                                     "Do not repeat Return. If clearly unsent, use the visible final control once. "
                                     'If the result is visible, use done "TEXT_ONLY <visible evidence>".')
            elif self._pending_input:
                self.feedback.append("Text entered. If the request requires an operation, perform its final action "
                                     "now using the correct key or visible control. Never type the text again.")
        # Retry a lost planning connection only before any line in this
        # turn has reached dispatch. Rebuild context with the newest frame,
        # keeping action receipts and the feedback consumed by Brain._turn.
        s = self.executor.s
        before = s.serial
        feedback = list(self.feedback)
        for delay in (0.75, 1.5, 3.0, 5.0, 8.0, None):
            try:
                result = await super()._turn(turn)
                break
            except PLANNER_DISCONNECT as exc:
                if self._can_resume(exc):
                    self._resuming = True
                    detail = "已输入，正在重连核对输入框" if self._checkpoint == "typed" else "已按提交键，正在重连核对结果"
                    await s.label("Working", detail=detail)
                    status = ("Text already entered. Verify it and perform only the remaining action. "
                              "Do not type again or reopen the app." if self._checkpoint == "typed" else
                              "The submit key was already posted. Only wait, inspect and report the actual result. "
                              "Do not repeat the key, type, click or submit again.")
                    if s.serial != before and self._resumes < 3:
                        # Start a NEW observation turn with the acknowledged
                        # state, never replay the failed stream or its suffix.
                        self._resumes += 1
                        self.feedback.append(status)
                        self._log("planner_resume", turn=turn, phase=self._checkpoint, reason=type(exc).__name__)
                        await self.report_updates()
                        return s.serial - before, False
                    if status not in feedback:
                        feedback.append(status)
                if (delay is None or not s.scoped_capture or s.serial != before or self._turn_verbs
                        or self.killswitch.stopped or self.interrupted.is_set()):
                    if self._opened or self._attempted_action:
                        reason = "连接中断，操作结果未核实，请检查目标应用，避免重复操作"
                        if self._resuming and self._checkpoint == "typed":
                            reason = "连接中断，已输入文字，尚未执行提交操作"
                        elif self._resuming and self._checkpoint == "submitted":
                            reason = "连接中断，已按下提交键，结果尚未核实，请勿重复提交"
                        self.killswitch.trigger(reason)
                        return 0, True
                    raise
                self._log("planner_reconnect", turn=turn, delay=delay, reason=type(exc).__name__)
                await asyncio.sleep(delay)
                if self.killswitch.stopped or self.interrupted.is_set():
                    return 0, True
                self.feedback = feedback + [
                    "Connection restored. Prior acknowledged actions are still in effect. "
                    "Inspect the current result. Never repeat a submission to recover a connection."
                ]
        await self.report_updates()
        return result

    def bind_user_goal(self, task):
        s = self.executor.s
        if (not s.local and s.mode in ("background", "drive") and s.current in s.user_tasks
                and {"task.verify", "ax.query"} <= s.capabilities):
            self.gate.user_goal = task

    async def run(self, task):
        self.bind_user_goal(task)
        if self.gate.user_goal:
            self.cfg.early_done_threshold = None
            self.hints.append(
                'If asked to open an app, begin with open "Name" alone, even if it appears visible. '
                'Check the resulting app view before using shortcuts or coordinates. '
                'When creating something new, use one native New action, then verify the new view. '
                'For an ordinary question or search in an editor where Return submits, focus that editor, '
                'check the content, then put type and press return on consecutive lines in the SAME response. '
                'End that turn after Return. Do not click a separate button as well. '
                'Preserve unrelated drafts. Do not send to another person or publish without clear instructions. '
                'If a confirmation or safety refusal occurs, do not try another path around it. '
                'Use done with visible evidence for completed work. If blocked, explain with say only.'
            )
            self.hints.append("Complete the user's whole goal. Typing, highlighting and clicking alone do not prove "
                              "success. Stay in the requested desktop app. Do not switch to a website or change modes "
                              "just because its branding differs. Use the appropriate final action, then end that turn. "
                              "While a response is generating, wait 5000-10000 ms and check again without resubmitting. "
                              "On a NEW screenshot, "
                              "verify the actual result and name visible evidence in done. Never ask the user to "
                              "press an ordinary button or key. The safety gate handles risky actions. If the user "
                              "only wants text entered or a draft, leave it unsent. If no final action is needed "
                              'after typing, use done "TEXT_ONLY <visible evidence>" on the next turn.')
        result = await super().run(task)
        if result.status == "asked" and (self.gate.user_goal or self.executor.bound_app):
            pending = self._pending_input or self._unchanged_return
            if pending or self._attempted_action:
                # A spoken limitation or request for help after open is not
                # evidence of completion. Only a verified done can close it.
                result.status = "unverified"
                result.error = "input still pending" if pending else "no verified result after an action"
        await self.report_updates()
        return result

    async def raw(self, lines):
        frame = self.ring.newest()
        if not frame or not lines:
            raise ValueError("need a frame and at least one command")
        table = self.elements.for_frame(frame.width, frame.height) if self.elements else None
        commands = [parse_line(line, width=frame.width, height=frame.height, elements=table) for line in lines]
        if any(not isinstance(c, Command) or "\n" in line or "\r" in line for c, line in zip(commands, lines)):
            raise ValueError("invalid command batch")
        self.task = "Direct commands"
        try:
            for i, cmd in enumerate(commands, 1):
                t = self.clock.now()
                await self._dispatch(cmd, ActionTiming(1, i, cmd.raw, frame.t, t, t, t, t), frame)
                last = self.timings[-1].extra
                if self.interrupted.is_set() or last["verdict"] == "deny" and not last.get("soft"):
                    break
        finally:
            # MCP act, Live act and Insert end here, and the caller then goes
            # back to Listening: never leave the mouse button down.
            await self._let_go_bounded("direct commands ended")
        return self.confirmed

    async def _release_after_stalled_move(self):
        """The move back stalled: send `release mouse` without waiting for
        its acknowledgement. The client runs lines in order, so the button
        goes up after the move, where it went down."""
        s = self.executor.s
        frame = self.ring.newest()
        if s.local or frame is None:
            return
        s.serial += 1
        s.cmd_id = f"c_{s.serial:012d}"
        item = dict(cmd_id=s.cmd_id, line="release mouse", seq=frame.seq, frame_seq=frame.seq, mode=s.mode)
        await s.emit("computer.commands", cmds=[item])
