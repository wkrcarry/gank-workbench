"""Local-only protocol fixture for the guest smoke test. It never contacts Anthropic."""
import json
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path


class Fixture(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if "/count_tokens" in self.path:
            return self.json_reply({"input_tokens": 32})
        if "/v1/messages" not in self.path:
            return self.send_error(404)
        messages = body.get("messages", [])
        nonce = Path("nonce.txt").read_text().strip()
        result_seen = any(
            isinstance(item, dict) and item.get("type") == "tool_result" and nonce in json.dumps(item)
            for message in messages if isinstance(message.get("content"), list)
            for item in message["content"]
        )
        if result_seen:
            Path("tool-confirmed").write_text(nonce)
            block = {"type": "text", "text": "File verified"}
            reason = "end_turn"
        else:
            block = {"type": "tool_use", "id": "toolu_vmread", "name": "Read",
                     "input": {"file_path": str(Path("nonce.txt").resolve())}}
            reason = "tool_use"
        usage = {"input_tokens": 32, "output_tokens": 8}
        base = {"id": "msg_workbench", "type": "message", "role": "assistant",
                "model": body.get("model", "claude-sonnet-4-6"), "usage": usage}
        if not body.get("stream"):
            return self.json_reply(dict(base, content=[block], stop_reason=reason, stop_sequence=None))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()

        def event(name, **params):
            value = json.dumps(dict(type=name, **params), separators=(",", ":"))
            self.wfile.write(f"event: {name}\ndata: {value}\n\n".encode())

        event("message_start", message=dict(base, content=[], stop_reason=None, stop_sequence=None))
        if block["type"] == "text":
            event("content_block_start", index=0, content_block={"type": "text", "text": ""})
            event("content_block_delta", index=0, delta={"type": "text_delta", "text": block["text"]})
        else:
            event("content_block_start", index=0, content_block=dict(block, input={}))
            event("content_block_delta", index=0,
                  delta={"type": "input_json_delta", "partial_json": json.dumps(block["input"])})
        event("content_block_stop", index=0)
        event("message_delta", delta={"stop_reason": reason, "stop_sequence": None}, usage={"output_tokens": 8})
        event("message_stop")

    def json_reply(self, body):
        data = json.dumps(body).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)


if __name__ == "__main__":
    HTTPServer(("127.0.0.1", 18083), Fixture).serve_forever()
