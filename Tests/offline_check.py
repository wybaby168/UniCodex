"""Drive the actual Codex app-server against a local Responses stream."""

from contextlib import contextmanager, nullcontext
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Lock, Thread
from urllib.parse import parse_qs, urlsplit
import getpass
import json
import os
import shlex
import sys
import subprocess
import time

from vision_fixture import handle_vision_request

HELD_TURNS = (
    "A", "B", "ROOT", "MCP_STOP", "PLAN", "GOAL_HOLD", "GOAL_STEP_FRESH",
    "QUEUE_HOLD", "QUEUE_FIRST", "QUEUE_STOP", "QUEUE_MISSING_HOLD",
)


class Fixture(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def log_message(self, *_args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if handle_vision_request(self, body):
            return
        if self.path == "/anthropic/messages":
            self.anthropic_messages(body)
            return
        if self.path in ("/openrouter/chat/completions", "/groq/chat/completions"):
            self.chat_completions(body)
            return
        if self.path.startswith("/google/models/"):
            self.gemini(body)
            return
        tools = [
            *body.get("tools", []),
            *(tool for item in body.get("input", []) if item.get("type") == "additional_tools"
              for tool in item.get("tools", [])),
        ]
        tool_names = {
            entry.get("name")
            for tool in tools
            for entry in [tool, *tool.get("tools", [])]
        }
        route_keys = {
            "/v1/responses": "sk-offline-synthetic-fixture",
            "/deepseek/responses": "sk-offline-deepseek-only",
            "/kimi/coding/v1/responses": "sk-offline-kimi-only",
        }
        expected_key = route_keys.get(self.path)
        if not expected_key or self.headers.get("Authorization") != f"Bearer {expected_key}":
            self.send_error(401)
            return

        with self.server.lock:
            self.server.requests.append((self.path, body.get("model"), (body.get("reasoning") or {}).get("effort")))
            self.server.tools.append(tool_names)
            request_number = len(self.server.requests)
        user_messages = [item for item in body.get("input", []) if item.get("role") == "user"]
        latest = json.dumps(user_messages[-1], ensure_ascii=False) if user_messages else ""
        if "OFFLINE_LONG_TIMELINE" in latest:
            self.long_timeline(body, request_number)
            return
        for mode in ("RULE", "FULL", "RETURN", "SWITCH"):
            if f"OFFLINE_APPROVAL_{mode}" in latest:
                self.approval_turn(body, mode, request_number)
                return
        prompt = json.dumps(body.get("input", []), ensure_ascii=False)
        marker = "A" if "OFFLINE_PARALLEL_A" in prompt else "B"
        queue_marker = next((name for name in (
            "HOLD", "FIRST", "FILE", "REMOVED", "STOP", "MANUAL", "AFTER_STOP", "MISSING_HOLD", "AFTER_GOAL", "UI_SECOND",
        ) if "OFFLINE_QUEUE_" + name in latest), None)
        if queue_marker:
            if (
                "UNSENT_QUEUE_DRAFT" in prompt
                or queue_marker == "FIRST" and "OFFLINE_QUEUE_HOLD" not in prompt
                or queue_marker == "FILE" and (
                    "OFFLINE_QUEUE_FIRST" not in prompt or "QUEUED_FILE_CONTENT" not in latest
                )
                or queue_marker == "AFTER_GOAL" and "stream GOAL_DONE complete" not in prompt
            ):
                self.send_error(400, "Queued turn arrived without its expected context")
                return
            marker = "QUEUE_" + queue_marker
            with self.server.lock:
                self.server.queue_steps.append(queue_marker)
        if marker == "A" and "OFFLINE_PARALLEL_A" not in latest:
            history = json.dumps(user_messages[:-1], ensure_ascii=False)
            if (history.count("OFFLINE_PARALLEL_A") != 1 or "UNSENT_DRAFT_PROOF" in prompt
                    or "UNSENT_ATTACHMENT_PROOF" in prompt):
                self.send_error(400, "Continuation must use the original Plan context and leave the draft unsent")
                return
            if self.native_tool_namespace(body, request_number, tools, "request_user_input", "find_resume_question") is None:
                return
            marker = "RESUME_A"
        if "UNICODEX_CONTEXT_" in prompt:
            if "selected-text-proof-9183" not in prompt or "visible-child.md" not in prompt or "unrequested-descendant-secret" in prompt:
                self.send_error(400, "Incorrect file or directory context")
                return
            if "UNICODEX_CONTEXT_GOAL" in prompt:
                if "call_goal_with_context" not in prompt:
                    self.complete_goal(body, request_number, tools, "call_goal_with_context")
                    return
                marker = "CONTEXT_GOAL"
            elif "UNICODEX_CONTEXT_HANDOFF" in prompt:
                if self.path != "/kimi/coding/v1/responses":
                    self.send_error(400, "Wrong continuation route")
                    return
                marker = "CONTEXT_HANDOFF"
            else:
                marker = "CONTEXT_FILES"
        if "OFFLINE_GOAL_FIXTURE" in prompt and not queue_marker:
            resumed = (self.server.directory / "release-GOAL_HOLD").exists() and "OFFLINE_GOAL_FIXTURE_SWITCH" in prompt
            expected_model = "gpt-6.1-sol" if resumed else "gpt-6.2-sol"
            if body["model"] != expected_model or body.get("reasoning", {}).get("effort") != "low":
                self.send_error(400, "Goal failed to honor its selected model or effort")
                return
            if not (self.server.directory / "release-GOAL_HOLD").exists():
                marker = "GOAL_HOLD"
            elif "stream GOAL_STEP" not in prompt:
                marker = "GOAL_STEP_FRESH" if "OFFLINE_GOAL_FIXTURE_FRESH" in prompt else "GOAL_STEP"
            elif "call_offline_goal_done" not in prompt:
                self.complete_goal(body, request_number, tools, "call_offline_goal_done")
                return
            else:
                marker = "GOAL_DONE"
        if "OFFLINE_PLAN_FIXTURE" in latest:
            if body["model"] != "gpt-6.2-sol" or body.get("reasoning", {}).get("effort") != "high":
                self.send_error(400, "Plan mode overrode the selected model or reasoning effort")
                return
            namespace = self.native_tool_namespace(body, request_number, tools, "request_user_input", "find_plan_question")
            if namespace is None:
                return
            call_id = "call_offline_plan_question"
            result = next((item for item in body.get("input", [])
                           if item.get("type") == "function_call_output" and item.get("call_id") == call_id), None)
            if result is None:
                questions = [{
                    "id": "detail", "header": "Detail", "question": "How detailed should the rollout plan be?",
                    "isOther": False, "isSecret": False,
                    "options": [
                        {"label": "Short", "description": "A brief checklist."},
                        {"label": "Detailed", "description": "Include validation steps."},
                    ],
                }]
                self.direct_tool_call(body, request_number, "request_user_input",
                                      {"questions": questions}, call_id, namespace=namespace)
                return
            if "Detailed" not in json.dumps(result.get("output"), ensure_ascii=False):
                self.send_error(400, "Plan clarification did not reach the engine")
                return
            marker = "PLAN"
        elif "mode.implement_prompt" in latest:
            if "OFFLINE_PLAN_FIXTURE" not in prompt or "Offline rollout plan" not in prompt:
                self.send_error(400, "Plan implementation lost its conversation context")
                return
            mode_messages = [part["text"] for item in body.get("input", []) if item.get("role") == "developer"
                             for part in item.get("content", [])
                             if "<collaboration_mode>" in part.get("text", "")]
            if not mode_messages or "# Collaboration Mode: Default" not in mode_messages[-1]:
                self.send_error(400, "The implementation did not select native Default mode")
                return
            marker = "IMPLEMENT"
        if "OFFLINE_MCP_STOP" in latest:
            marker = "MCP_STOP"
        expected_history = {
            "ROOT": ("/v1/responses", ["OFFLINE_SWITCH_ROOT"]),
            "DEEPSEEK": ("/deepseek/responses", ["OFFLINE_SWITCH_ROOT", "switch ROOT complete", "OFFLINE_SWITCH_DEEPSEEK"]),
            "KIMI": ("/kimi/coding/v1/responses", ["OFFLINE_SWITCH_ROOT", "switch ROOT complete",
                      "OFFLINE_SWITCH_DEEPSEEK", "switch DEEPSEEK complete", "OFFLINE_SWITCH_KIMI"]),
            "BACK": ("/v1/responses", ["switch ROOT complete", "switch DEEPSEEK complete", "switch KIMI complete", "switch GEMINI_REUSE complete",
                      "OFFLINE_SWITCH_BACK"]),
            "SAME": ("/v1/responses", ["switch ROOT complete", "switch DEEPSEEK complete",
                     "switch KIMI complete", "switch BACK complete", "OFFLINE_SWITCH_SAME"]),
            "STANDALONE": ("/kimi/coding/v1/responses", ["OFFLINE_SWITCH_STANDALONE"]),
        }
        stage = next((key for key in expected_history if "OFFLINE_SWITCH_" + key in latest), None)
        if stage:
            endpoint, expected = expected_history[stage]
            present = [value for value in expected if value in prompt]
            if stage == "DEEPSEEK":
                result = next((item for item in body.get("input", [])
                               if item.get("type") == "function_call_output" and
                                  item.get("call_id") == "call_offline_provider_environment"), None)
                if result is None:
                    command = ("if /usr/bin/printenv WORKBENCH_PROVIDER_TOKEN >/dev/null; "
                               "then /usr/bin/printf CHECK_EXPOSED; else /usr/bin/printf CHECK_ISOLATED; fi")
                    if "shell_command" in tool_names:
                        name, args = "shell_command", {"command": command}
                    elif "exec_command" in tool_names:
                        name, args = "exec_command", {"cmd": command}
                    else:
                        self.send_error(400, "No native command tool was available")
                        return
                    self.direct_tool_call(body, request_number, name, args)
                    return
                self.server.tool_environment_isolated = "CHECK_ISOLATED" in json.dumps(result.get("output"))
                if not self.server.tool_environment_isolated:
                    self.send_error(400, "The native command did not report credential isolation")
                    return
            with self.server.lock:
                self.server.switches.append((stage, self.path == endpoint, len(present), len(expected)))
            if self.path != endpoint or len(present) != len(expected):
                self.send_error(400, "Wrong provider or missing portable conversation context")
                return
            marker = stage
        response_id = f"resp_offline_{request_number}"
        message_id = f"msg_offline_{request_number}"
        if marker == "PLAN":
            prefix = "<proposed_plan>\n# Offline rollout plan\n\n"
            tail = "- Verify the selected workspace.\n</proposed_plan>"
        else:
            prefix = f"switch {stage}" if stage else f"stream {marker}"
            tail = " complete"
        text = prefix + tail
        item = {"id": message_id, "type": "message", "role": "assistant", "content": [], "status": "in_progress"}
        part = {"type": "output_text", "text": text, "annotations": []}
        completed = {**item, "content": [part], "status": "completed"}
        initial = {
            "id": response_id, "object": "response", "output": [],
            "status": "in_progress", "created_at": 0, "model": body["model"],
        }
        final = {
            **initial, "status": "completed", "output": [completed],
            "usage": {
                "input_tokens": 17, "output_tokens": 6, "total_tokens": 23,
                "input_tokens_details": {"cached_tokens": 0},
                "output_tokens_details": {"reasoning_tokens": 0},
            },
        }
        events = [
            ("response.created", {"response": initial}),
            ("response.output_item.added", {"output_index": 0, "item": item}),
            ("response.content_part.added", {"item_id": message_id, "output_index": 0, "content_index": 0, "part": {**part, "text": ""}}),
            ("response.output_text.delta", {"item_id": message_id, "output_index": 0, "content_index": 0, "delta": prefix}),
            ("response.output_text.delta", {"item_id": message_id, "output_index": 0, "content_index": 0, "delta": tail}),
            ("response.output_text.done", {"item_id": message_id, "output_index": 0, "content_index": 0, "text": text}),
            ("response.content_part.done", {"item_id": message_id, "output_index": 0, "content_index": 0, "part": part}),
            ("response.output_item.done", {"output_index": 0, "item": completed}),
            ("response.completed", {"response": final}),
        ]
        data = [
            f"event: {kind}\ndata: {json.dumps({'type': kind, 'sequence_number': index, **event})}\n\n".encode()
            for index, (kind, event) in enumerate(events)
        ]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(sum(map(len, data))))
        self.end_headers()
        try:
            self.wfile.write(b"".join(data[:4]))
            self.wfile.flush()
            gate = self.server.directory / f"release-{marker}"
            deadline = time.monotonic() + 20
            while marker in HELD_TURNS and not gate.exists() and time.monotonic() < deadline:
                time.sleep(0.035)
            self.wfile.write(b"".join(data[4:]))
        except (BrokenPipeError, ConnectionResetError):
            pass

    def gemini(self, body):
        good = (
            self.path == "/google/models/gemini-4-hydrogen:streamGenerateContent?alt=sse"
            and self.headers.get("x-goog-api-key") == "offline-synthetic-google"
            and self.headers.get("Authorization") is None
            and body.get("generationConfig", {}).get("thinkingConfig") == {"thinkingLevel": "xhigh", "includeThoughts": True}
        )
        parts = [part for message in body["contents"] for part in message["parts"]]
        prompt = json.dumps(parts)
        tools = {tool["name"] for bundle in body.get("tools", []) for tool in bundle["functionDeclarations"]}
        required = ("switch ROOT complete", "switch DEEPSEEK complete", "switch KIMI complete", "OFFLINE_SWITCH_GEMINI")
        if not good or any(text not in prompt for text in required):
            self.server.gemini_steps.append("invalid")
            self.send_error(400, "Gemini path, authentication, effort, or carried history did not match")
            return
        reuse = "OFFLINE_SWITCH_GEMINI_REUSE" in prompt
        tool_outputs = [part["functionResponse"] for part in parts if "functionResponse" in part]
        if not tool_outputs:
            tool = "shell_command" if "shell_command" in tools else "exec_command"
            if tool not in tools or reuse:
                self.send_error(400, "Native shell tool unavailable")
                return
            script = ("/usr/bin/printenv WORKBENCH_PROVIDER_TOKEN >/dev/null || "
                      "/usr/bin/printf GEMINI_TOOL_ISOLATED")
            args = {"command" if tool == "shell_command" else "cmd": script}
            self.server.gemini_steps.append("tool")
            self.gemini_events(
                ([{"text": "Gemini fixture thought", "thought": True}], None),
                ([{"functionCall": {"id": "g_fixture", "name": tool, "args": args},
                   "thoughtSignature": "fixture-call-signature"}], "STOP"),
            )
            return
        tool_call = any(part.get("functionCall", {}).get("id") == "g_fixture"
                        and part.get("thoughtSignature") == "fixture-call-signature" for part in parts)
        result = next((part for part in tool_outputs if part.get("id") == "g_fixture"), None)
        if not tool_call or result is None or "GEMINI_TOOL_ISOLATED" not in json.dumps(result):
            self.send_error(400, "Gemini tool call signature, ID, or result was lost")
            return
        if reuse:
            if not any(part.get("text") == "switch GEMINI complete"
                       and part.get("thoughtSignature") == "fixture-text-signature" for part in parts):
                self.send_error(400, "Gemini text signature was lost on the next turn")
                return
            self.server.gemini_steps.append("reuse")
            self.gemini_events(([{"text": "switch GEMINI_REUSE complete"}], "STOP"))
            return
        self.server.gemini_steps.append("tool-return")
        self.gemini_events(
            ([{"text": "switch GEMINI"}], None),
            ([{"text": " complete", "thoughtSignature": "fixture-text-signature"}], "STOP"),
        )

    def gemini_events(self, *events):
        data = []
        for parts, finish in events:
            candidate = {"content": {"role": "model", "parts": parts}}
            chunk = {"candidates": [candidate]}
            if finish:
                candidate["finishReason"] = finish
                chunk["usageMetadata"] = {"promptTokenCount": 18, "candidatesTokenCount": 4,
                                          "thoughtsTokenCount": 3, "totalTokenCount": 25}
            data.append(f"data: {json.dumps(chunk)}\r\n\r\n".encode())
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(sum(map(len, data))))
        self.end_headers()
        for event in data:
            self.wfile.write(event)
            self.wfile.flush()

    def native_tool_namespace(self, body, number, tools, name, search_id, query=None):
        # Codex can defer native function schemas until the model discovers them.
        result = next((item for item in body.get("input", [])
                       if item.get("type") == "tool_search_output" and item.get("call_id") == search_id), None)
        for tool in tools + (result.get("tools", []) if result else []):
            if tool.get("name") == name:
                return ""
            if tool.get("type") == "namespace" and any(
                entry.get("name") == name for entry in tool.get("tools", [])
            ):
                return tool["name"]
        if result is None and any(tool.get("type") == "tool_search" for tool in tools):
            self.stream_tool_item(body, number, {
                "type": "tool_search_call", "call_id": search_id, "execution": "client",
                "arguments": {"query": query or name},
            })
        else:
            self.send_error(400, f"Native tool unavailable: {name}")
        return None

    def complete_goal(self, body, number, tools, call_id):
        entries = [entry for tool in tools for entry in [tool, *tool.get("tools", [])]]
        if not any(entry.get("name") == "update_goal" for entry in entries) and any(
            entry.get("name") == "exec" and "update_goal" in entry.get("description", "") for entry in entries
        ):
            self.direct_tool_call(body, number, "exec", 'text(await tools.update_goal({status:"complete"}))',
                                  call_id, namespace="functions", custom=True)
            return
        search_id = call_id.replace("call_", "find_", 1)
        namespace = self.native_tool_namespace(body, number, tools, "update_goal", search_id, query="goal")
        if namespace is not None:
            self.direct_tool_call(body, number, "update_goal", {"status": "complete"}, call_id, namespace=namespace)

    def direct_tool_call(self, body, number, name, args, call_id="call_offline_provider_environment",
                         namespace=None, custom=False):
        payload_key = "input" if custom else "arguments"
        tool = {"id": f"fc_direct_{number}", "type": "custom_tool_call" if custom else "function_call",
                "name": name, "call_id": call_id, payload_key: args if custom else json.dumps(args), "status": "completed"}
        if namespace:
            tool["namespace"] = namespace
        self.stream_tool_item(body, number, tool, {**tool, payload_key: "", "status": "in_progress"})

    def stream_tool_item(self, body, number, tool, initial=None):
        response = {"id": f"resp_direct_tool_{number}", "object": "response", "output": [],
                    "status": "in_progress", "created_at": 0, "model": body["model"]}
        events = [("response.created", {"response": response})]
        if initial is not None:
            events.append(("response.output_item.added", {"item": initial, "output_index": 0}))
        events.extend([
            ("response.output_item.done", {"item": tool, "output_index": 0}),
            ("response.completed", {"response": {**response, "status": "completed", "output": [tool]}}),
        ])
        data = b"".join(f"event: {kind}\ndata: {json.dumps({'type': kind, **event})}\n\n".encode() for kind, event in events)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def long_timeline(self, body, request_number):
        response = {"id": f"resp_timeline_{request_number}", "object": "response", "status": "in_progress",
                    "output": [], "created_at": 0, "model": body["model"]}
        events = [("response.created", {"response": response})]
        outputs = []
        for index in range(672):
            item = {"id": f"msg_timeline_{request_number}_{index}", "type": "message", "role": "assistant",
                    "status": "completed", "content": [{"type": "output_text",
                        "text": f"Long timeline item {index:04d}\n\n" + "A paragraph in the long conversation. " * 8,
                        "annotations": []}]}
            events.extend([
                ("response.output_item.added", {"output_index": index,
                                                "item": {**item, "status": "in_progress", "content": []}}),
                ("response.output_item.done", {"output_index": index, "item": item}),
            ])
            outputs.append(item)
        events.append(("response.completed", {"response": {**response, "status": "completed", "output": outputs}}))
        data = b"".join(f"event: {kind}\ndata: {json.dumps({'type': kind, **event})}\n\n".encode() for kind, event in events)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def approval_turn(self, body, mode, request_number):
        with self.server.lock:
            attempt = self.server.approval_steps.get(mode, 0)
            self.server.approval_steps[mode] = attempt + 1
        response = {"id": f"resp_permissions_{request_number}", "object": "response", "status": "in_progress",
                    "output": [], "created_at": 0, "model": body["model"]}
        events = [("response.created", {"response": response})]
        items = []
        if attempt == 0 and mode == "RULE":
            summary = "先核对当前任务的目录，再执行一项本地检查。"
            reasoning_id = f"rs_permissions_{request_number}"
            part = {"type": "summary_text", "text": summary}
            reason = {"type": "reasoning", "id": reasoning_id, "summary": [part], "status": "completed"}
            events += [
                ("response.output_item.added", {"output_index": 0, "item": {**reason, "summary": []}}),
                ("response.reasoning_summary_part.added", {"item_id": reasoning_id, "output_index": 0,
                                                            "summary_index": 0, "part": {**part, "text": ""}}),
                ("response.reasoning_summary_text.delta", {"item_id": reasoning_id, "output_index": 0,
                                                          "summary_index": 0, "delta": summary}),
                ("response.output_item.done", {"output_index": 0, "item": reason})
            ]
            items.append(reason)

        if mode == "SWITCH" and attempt == 2:
            gate = self.server.directory / "release-SWITCH"
            deadline = time.monotonic() + 20
            while not gate.exists() and time.monotonic() < deadline:
                time.sleep(0.025)
        if attempt < {"RULE": 2, "SWITCH": 3}.get(mode, 1):
            suffix = f"-{attempt}" if mode == "SWITCH" else ""
            target = self.server.directory / f"permission-{mode.lower()}{suffix}.txt"
            args = {"cmd": shlex.join(["/usr/bin/touch", str(target)]),
                    "sandbox_permissions": "use_default" if mode == "FULL" else "require_escalated",
                    "justification": "Run this local test action in the temporary fixture."}
            if mode != "FULL":
                args["prefix_rule"] = ["/usr/bin/touch", str(target)]
            output = {"id": f"fc_permissions_{request_number}", "type": "function_call", "status": "completed",
                      "call_id": f"call_permissions_{request_number}", "name": "exec_command",
                      "arguments": json.dumps(args)}
        else:
            output = {"id": f"msg_permissions_{request_number}", "type": "message", "role": "assistant",
                      "status": "completed",
                      "content": [{"type": "output_text", "text": f"{mode} verified", "annotations": []}]}
        events += [
            ("response.output_item.added", {"output_index": len(items), "item": {
                **output, "status": "in_progress", **({"arguments": ""} if "arguments" in output else {"content": []})
            }}),
            ("response.output_item.done", {"output_index": len(items), "item": output})
        ]
        items.append(output)
        events.append(("response.completed", {"response": {**response, "status": "completed", "output": items}}))
        data = b"".join(f"event: {kind}\ndata: {json.dumps({'type': kind, **event})}\n\n".encode() for kind, event in events)
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def anthropic_messages(self, body):
        messages = body.get("messages", [])
        if (not body.get("stream") or not body.get("max_tokens") or not body.get("system")
                or self.headers.get("x-api-key") != "fixture-anthropic"
                or self.headers.get("anthropic-version") != "2023-06-01"
                or "verified groq" not in json.dumps(messages)):
            self.send_error(400, "Anthropic authentication, instructions, or provider handoff missing")
            return
        tools = {t.get("name"): t for t in body.get("tools", [])}
        name = next((name for name in ("shell_command", "exec_command") if tools.get(name, {}).get("input_schema")), None)
        if not name:
            self.send_error(400, "Missing native Anthropic tool schema")
            return
        blocks = [b for msg in messages if isinstance(msg.get("content"), list) for b in msg["content"]]
        results = [b for b in blocks if b.get("type") == "tool_result"]
        if not results:
            start = {"type": "tool_use", "id": "toolu_fixture", "name": name, "input": {}}
            argument = json.dumps({"cmd" if name == "exec_command" else "command": "/usr/bin/printf ANTHROPIC_OK"})
            deltas = [{"type": "input_json_delta", "partial_json": part} for part in (argument[:9], argument[9:])]
            finish = "tool_use"
        else:
            if not (any(b.get("tool_use_id") == "toolu_fixture" and "ANTHROPIC_OK" in str(b.get("content"))
                        for b in results) and any(b.get("id") == "toolu_fixture" for b in blocks)):
                self.send_error(400, "Mismatched Anthropic tool return")
                return
            start = {"type": "text", "text": ""}
            deltas = [{"type": "text_delta", "text": text} for text in ("verified ", "anthropic")]
            finish = "end_turn"

        events = [
            {"type": "message_start", "message": {"id": "msg_fixture", "type": "message", "role": "assistant",
             "content": [], "model": body["model"], "usage": {"input_tokens": 100, "output_tokens": 0}}},
            {"type": "content_block_start", "index": 0, "content_block": start},
            *({"type": "content_block_delta", "index": 0, "delta": d} for d in deltas),
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": finish}, "usage": {"output_tokens": 12}},
            {"type": "message_stop"},
        ]
        self.server.chat_steps.append(("anthropic", finish))
        data = "".join("event: " + event["type"] + "\ndata: " + json.dumps(event) + "\n\n" for event in events).encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def chat_completions(self, body):
        free = self.path.startswith("/openrouter/")
        kind = "openRouter" if free else "groq"
        key = "fixture-" + kind
        model = "openrouter/free" if free else "openai/gpt-oss-120b"
        messages = body.get("messages", [])
        if (body.get("model") != model or self.headers.get("Authorization") != f"Bearer {key}"
                or not body.get("stream") or not messages):
            self.send_error(400, "Wrong model, credential, or streaming settings")
            return
        if free and body.get("provider", {}).get("max_price") != {"prompt": 0, "completion": 0, "request": 0}:
            self.send_error(400, "Free price ceiling missing")
            return
        if not free and "verified openRouter" not in json.dumps(messages):
            self.send_error(400, "Previous provider answer missing")
            return

        def chunk(delta, finish=None):
            return {"id": "chatcmpl-fixture", "object": "chat.completion.chunk", "model": model,
                    "choices": [{"index": 0, "delta": delta, "finish_reason": finish}]}

        tool_results = [msg for msg in messages if msg.get("role") == "tool"]
        calls = [call for msg in messages for call in msg.get("tool_calls", [])]
        if free and not tool_results:
            functions = [t.get("function", {}).get("name") for t in body.get("tools", [])]
            name = next((name for name in ("shell_command", "exec_command") if name in functions), None)
            if name is None:
                self.send_error(400, "Shell tool schema missing")
                return
            command = ("if /usr/bin/printenv WORKBENCH_PROVIDER_TOKEN >/dev/null || "
                       "/usr/bin/printenv OPENROUTER_API_KEY >/dev/null; then /usr/bin/printf LEAKED; "
                       "else /usr/bin/printf KEY_ISOLATED; fi")
            args = json.dumps({"cmd" if name == "exec_command" else "command": command})
            stream = [
                chunk({"role": "assistant", "tool_calls": [{"index": 0, "id": "call_chat_fixture", "type": "function",
                        "function": {"name": name, "arguments": ""}}]}),
                chunk({"tool_calls": [{"index": 0, "function": {"arguments": args[:14]}}]}),
                chunk({"tool_calls": [{"index": 0, "function": {"arguments": args[14:]}}]}),
                chunk({}, "tool_calls"),
            ]
            self.server.chat_steps.append((kind, "tool"))
        else:
            if free and not (any(call.get("id") == "call_chat_fixture" for call in calls)
                    and any(msg.get("tool_call_id") == "call_chat_fixture" and
                            "KEY_ISOLATED" in str(msg.get("content")) for msg in tool_results)):
                self.send_error(400, "Missing shell result, mismatched call id, or exposed provider key")
                return
            self.server.chat_steps.append((kind, "answer"))
            stream = [chunk({"role": "assistant", "content": "verified "}), chunk({"content": kind}), chunk({}, "stop")]
        data = ("".join("data: " + json.dumps(item) + "\n\n" for item in stream) + "data: [DONE]\n\n").encode()
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_GET(self):
        request = urlsplit(self.path)
        query = parse_qs(request.query)
        if request.path == "/catalog/deepseek/models" and self.headers.get("Authorization") == "Bearer fixture-catalog-deepseek":
            with self.server.lock:
                self.server.model_catalog_requests.append("deepseek")
                version = self.server.model_catalog_requests.count("deepseek")
            if version > 2:
                self.send_error(503)
                return
            time.sleep(0.12)
            model = {
                "id": f"deepseek-catalog-{version}",
                "name": f"DeepSeek catalog {version}",
                "context_window": 131072,
                "input_modalities": ["text", "image"],
                "output_modalities": ["text"],
                "effort": {"supported_levels": ["low", "max"], "default_level": "max"},
            }
            self.send_json({"data": [model, {"id": "deepseek-embedding"}]})
        elif request.path == "/catalog/google/models" and self.headers.get("x-goog-api-key") == "fixture-catalog-gemini":
            page = query.get("pageToken", ["1"])[0]
            with self.server.lock:
                self.server.model_catalog_requests.append("gemini:" + page)
            if page == "1":
                self.send_json({
                    "models": [{"name": "models/gemini-3.8-flash", "supportedGenerationMethods": ["generateContent"]}],
                    "nextPageToken": "2",
                })
            else:
                self.send_json({"models": [
                    {"name": "models/gemini-next-catalog-preview", "supportedGenerationMethods": ["generateContent"],
                     "displayName": "Live Gemini", "inputTokenLimit": 131072},
                    {"name": "models/gemini-fixture-tts", "supportedGenerationMethods": ["generateContent"]},
                    {"name": "models/gemini-embedding", "supportedGenerationMethods": ["embedContent"]},
                ]})
        elif request.path == "/v1/models" and self.headers.get("Authorization") == "Bearer sk-offline-synthetic-fixture":
            ids = ["gpt-6.1-sol", "gpt-6-luna", "gpt-6.2-sol", "gpt-6.2-astra", "gpt-realtime", "gpt-6.9-fixture"]
            self.send_json({"object": "list", "data": [{"id": model} for model in ids]})
        else:
            self.send_error(404)

    def send_json(self, payload):
        data = json.dumps(payload).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


class FixtureServer(ThreadingHTTPServer):
    def handle_error(self, request, client_address):
        if not isinstance(sys.exception(), (BrokenPipeError, ConnectionResetError)):
            super().handle_error(request, client_address)


@contextmanager
def local_fixture(directory):
    with FixtureServer(("127.0.0.1", 0), Fixture) as server:
        server.directory = Path(directory)
        server.requests = []
        server.model_catalog_requests = []
        server.tools = []
        server.approval_steps = {}
        server.switches = []
        server.gemini_steps = []
        server.chat_steps = []
        server.queue_steps = []
        server.tool_environment_isolated = False
        server.lock = Lock()
        thread = Thread(target=server.serve_forever, daemon=True)
        thread.start()
        try:
            yield server
        finally:
            for marker in (*HELD_TURNS, "SWITCH"):
                (server.directory / f"release-{marker}").touch()
            server.shutdown()
            thread.join()


def main():
    project = Path(__file__).resolve().parents[1]
    app_sources = sorted((project / "Sources/UniCodex").glob("*.swift"))
    live = sys.argv[1:] == ["--live-openrouter"]
    if sys.argv[1:] and not live:
        raise SystemExit("Usage: offline_check.py [--live-openrouter]")
    with (TemporaryDirectory(prefix="unicodex-provider-check-") as directory,
          (nullcontext() if live else local_fixture(directory)) as fixture):
        program = Path(directory) / "offline-check"
        subprocess.run(
            [
                "/usr/bin/xcrun", "swiftc", "-swift-version", "5", "-DWORKBENCH_UI_FIXTURE",
                *(str(path) for path in app_sources),
                *(str(path) for path in sorted((project / "Tests").glob("*.swift"))),
                "-o", str(program),
            ],
            check=True,
        )
        env = dict(os.environ)
        if live:
            key = env.pop("OPENROUTER_API_KEY", None)
            if not key:
                key = getpass.getpass("OpenRouter API key: ") if sys.stdin.isatty() else sys.stdin.readline().strip()
            if not key:
                raise SystemExit("OpenRouter API key required on stdin or as OPENROUTER_API_KEY")
            result = subprocess.run(
                [str(program), "--live-openrouter", directory, str(project / "Resources/CodexModels.json")],
                input=key, env=env, text=True, capture_output=True, timeout=150,
            )
            if result.returncode:
                error = result.stderr.split("Backtrace")[0].replace(key, "[redacted]")
                raise SystemExit(error[:1800] or "Free inference failed")
            print(result.stdout, end="")
            return
        env["OPENROUTER_API_KEY"] = "fixture-ambient-token"
        for name in ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy"):
            env[name] = "http://127.0.0.1:1"
        env["NO_PROXY"] = env["no_proxy"] = "127.0.0.1,localhost"
        endpoint = f"http://127.0.0.1:{fixture.server_port}/v1"
        catalog = project / "Resources/CodexModels.json"
        # The combined transcript, attachment, and provider suites each start isolated app-servers.
        env["NSUnbufferedIO"] = "YES"
        try:
            result = subprocess.run(
                [str(program), directory, endpoint, str(catalog)],
                env=env, timeout=180, capture_output=True, text=True,
            )
        except subprocess.TimeoutExpired as error:
            print((error.stdout or b"").decode(errors="replace"), flush=True)
            print(f"Last local requests: {fixture.requests[-4:]}", flush=True)
            raise
        if result.returncode:
            print(f"Local responses received: {fixture.requests}", flush=True)
            print(f"Context and route checks: {fixture.switches}", flush=True)
            print(f"Gemini steps: {fixture.gemini_steps}", flush=True)
            print(f"Chat and Anthropic steps: {fixture.chat_steps}", flush=True)
            print(f"Queue steps: {fixture.queue_steps}", flush=True)
            print(result.stderr.split("Backtrace")[0][:2200], flush=True)
            raise SystemExit(result.returncode)
        assert fixture.model_catalog_requests.count("deepseek") == 3, fixture.model_catalog_requests
        assert fixture.model_catalog_requests.count("gemini:1") == 1, fixture.model_catalog_requests
        assert fixture.model_catalog_requests.count("gemini:2") == 1, fixture.model_catalog_requests
        assert fixture.requests[:2] == [
            ("/v1/responses", "gpt-6.1-sol", "high"),
            ("/v1/responses", "gpt-6.2-sol", "xhigh"),
        ], fixture.requests
        assert "spawn_agent" in fixture.tools[1], fixture.tools
        assert fixture.approval_steps == {"RULE": 3, "FULL": 2, "RETURN": 1, "SWITCH": 3}, fixture.approval_steps
        assert fixture.switches == [("ROOT", True, 1, 1), ("DEEPSEEK", True, 3, 3),
                                    ("KIMI", True, 5, 5), ("BACK", True, 5, 5),
                                    ("SAME", True, 5, 5), ("STANDALONE", True, 1, 1)], fixture.switches
        assert fixture.chat_steps == [("openRouter", "tool"), ("openRouter", "answer"), ("groq", "answer"),
                                      ("anthropic", "tool_use"), ("anthropic", "end_turn")], fixture.chat_steps
        assert fixture.gemini_steps == ["tool", "tool-return", "reuse"], fixture.gemini_steps
        assert fixture.queue_steps == [
            "HOLD", "FIRST", "FILE", "STOP", "MANUAL", "AFTER_STOP", "MISSING_HOLD", "AFTER_GOAL",
        ], fixture.queue_steps
        assert ("/v1/responses", "gpt-6.2-astra", "xhigh") in fixture.requests or any(
            request[:2] == ("/v1/responses", "gpt-6.2-astra") for request in fixture.requests
        )
        assert fixture.tool_environment_isolated
        print(result.stdout, end="")
        print(f"Requests received by localhost: {fixture.requests}")


if __name__ == "__main__":
    main()
