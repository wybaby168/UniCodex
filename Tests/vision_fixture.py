"""Read the pixels sent to each real Codex client transport using a loopback upstream."""
import base64
import json
from pathlib import Path
import struct
import subprocess
import tempfile


def handle_vision_request(handler, body):
    if "UNICODEX_VISION_FIXTURE" not in json.dumps(body):
        return False
    try:
        if handler.path.startswith("/google/models/"):
            messages = body["contents"]
            parts = [part for message in messages if message["role"] == "user" for part in message["parts"]]
            media, encoded = [(p["inlineData"]["mimeType"], p["inlineData"]["data"]) for p in parts if "inlineData" in p][0]
            protocol = "gemini"
        elif handler.path == "/anthropic/messages":
            parts = [p for m in body["messages"] if m["role"] == "user" and isinstance(m["content"], list) for p in m["content"]]
            image = next(p["source"] for p in parts if p["type"] == "image")
            assert image["type"] == "base64"
            media, encoded = image["media_type"], image["data"]
            protocol = "anthropic"
        elif handler.path.endswith("/chat/completions"):
            parts = [p for m in body["messages"] if m["role"] == "user" and isinstance(m["content"], list) for p in m["content"]]
            url = next(p["image_url"]["url"] for p in parts if p["type"] == "image_url")
            media, encoded = split_data_url(url)
            protocol = "chat"
        elif handler.path.endswith("/responses"):
            parts = [p for m in body["input"] if m.get("role") == "user" for p in m["content"]]
            url = next(p["image_url"] for p in parts if p["type"] == "input_image")
            media, encoded = split_data_url(url)
            protocol = "responses"
        else:
            raise ValueError("Unexpected route")
        assert media.startswith("image/")
        check_pixels(base64.b64decode(encoded, validate=True))
    except (ValueError, IndexError, KeyError, StopIteration, AssertionError, subprocess.CalledProcessError) as error:
        handler.send_error(400, "Vision fixture did not receive the expected pixels: " + type(error).__name__)
        return True

    answer = "image verified"
    if protocol == "gemini":
        handler.gemini_events(([{"text": answer}], "STOP"))
        return True
    if protocol == "anthropic":
        events = [
            {"type": "message_start", "message": {"id": "msg_vision", "type": "message", "role": "assistant",
             "content": [], "model": body["model"], "usage": {"input_tokens": 10, "output_tokens": 0}}},
            {"type": "content_block_start", "index": 0, "content_block": {"type": "text", "text": ""}},
            {"type": "content_block_delta", "index": 0, "delta": {"type": "text_delta", "text": answer}},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": "end_turn"}, "usage": {"output_tokens": 2}},
            {"type": "message_stop"},
        ]
    elif protocol == "chat":
        events = [{"id": "chatcmpl_vision", "model": body["model"], "choices": [
            {"index": 0, "delta": {"role": "assistant", "content": answer}, "finish_reason": "stop"}
        ]}]
    else:
        response = {"id": "resp_vision", "object": "response", "created_at": 0, "model": body["model"], "output": []}
        item = {"id": "msg_vision", "type": "message", "role": "assistant", "status": "completed",
                "content": [{"type": "output_text", "text": answer, "annotations": []}]}
        usage = {"input_tokens": 10, "output_tokens": 2, "total_tokens": 12,
                 "input_tokens_details": {"cached_tokens": 0}, "output_tokens_details": {"reasoning_tokens": 0}}
        events = [
            {"type": "response.created", "response": {**response, "status": "in_progress"}},
            {"type": "response.output_item.added", "output_index": 0, "item": {**item, "status": "in_progress", "content": []}},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {**response, "status": "completed", "output": [item], "usage": usage}},
        ]
    payload = "".join("data: " + json.dumps(event) + "\n\n" for event in events).encode()
    handler.send_response(200)
    handler.send_header("Content-Type", "text/event-stream")
    handler.send_header("Content-Length", str(len(payload)))
    handler.end_headers()
    handler.wfile.write(payload)
    return True


def split_data_url(url):
    media, data = url.split(";base64,", 1)
    assert media.startswith("data:")
    return media[5:], data


def check_pixels(data):
    # Codex can re-encode a local image. Check decoded pixels instead of requiring identical container bytes.
    with tempfile.TemporaryDirectory(prefix="unicodex-vision-pixels-") as location:
        source = Path(location) / "encoded-image"
        bmp = Path(location) / "pixels.bmp"
        source.write_bytes(data)
        subprocess.run(["/usr/bin/sips", "-s", "format", "bmp", str(source), "--out", str(bmp)],
                       capture_output=True, check=True)
        bitmap = bmp.read_bytes()
    assert bitmap.startswith(b"BM")
    width, height = struct.unpack_from("<ii", bitmap, 18)
    assert (width, abs(height)) == (11, 9)
    offset = struct.unpack_from("<I", bitmap, 10)[0]
    blue, green, red = bitmap[offset:offset+3]
    assert all(abs(a - b) <= 4 for a, b in zip((red, green, blue), (52, 110, 188)))
