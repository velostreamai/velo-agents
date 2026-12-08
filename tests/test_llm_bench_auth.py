#!/usr/bin/env python3
"""velo-llm-bench must send a bearer key, or it gets 401 from a keyed llama-server (phone access sets LLAMA_API_KEY).

A stub server records the Authorization header of the request `one()` makes. The runner's placeholder `lm-studio` is the default;
LM_STUDIO_API_KEY overrides it.

Run:  .agents/tests/run.sh   (or: python3 .agents/tests/test_llm_bench_auth.py)
"""
from __future__ import annotations

import http.server
import importlib.machinery
import importlib.util
import io
import json
import os
import pathlib
import contextlib
import threading
import types

BENCH = pathlib.Path(__file__).resolve().parent.parent / "bin" / "velo-llm-bench"
failures: list[str] = []


def check(label: str, got, want) -> None:
    if got == want:
        print(f"  PASS  {label}")
    else:
        print(f"  FAIL  {label}: got {got!r}, want {want!r}")
        failures.append(label)


seen: list[str | None] = []


class Handler(http.server.BaseHTTPRequestHandler):
    def do_POST(self):  # noqa: N802
        seen.append(self.headers.get("Authorization"))
        self.rfile.read(int(self.headers.get("Content-Length", 0)))
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        chunk = {"choices": [{"delta": {"content": "hi"}}], "usage": {"prompt_tokens": 3, "completion_tokens": 1}}
        self.wfile.write(f"data: {json.dumps(chunk)}\n\ndata: [DONE]\n\n".encode())

    def log_message(self, *a):  # keep the test output clean
        pass


server = http.server.HTTPServer(("127.0.0.1", 0), Handler)
threading.Thread(target=server.serve_forever, daemon=True).start()

loader = importlib.machinery.SourceFileLoader("velo_llm_bench", str(BENCH))
spec = importlib.util.spec_from_loader("velo_llm_bench", loader)
bench = importlib.util.module_from_spec(spec)
loader.exec_module(bench)

args = types.SimpleNamespace(model="m", seed=0, extra="{}", label="t",
                             base_url=f"http://127.0.0.1:{server.server_port}/v1")


def call() -> None:
    with contextlib.redirect_stdout(io.StringIO()):
        bench.one(args, {}, "prompt", "short")


os.environ.pop("LM_STUDIO_API_KEY", None)
call()
check("default: the runner's placeholder key is sent", seen[-1], "Bearer lm-studio")
os.environ["LM_STUDIO_API_KEY"] = "other-key"
call()
check("LM_STUDIO_API_KEY overrides it", seen[-1], "Bearer other-key")
server.shutdown()

print()
if failures:
    print(f"FAILED: {len(failures)} check(s): {', '.join(failures)}")
    raise SystemExit(1)
print("all bench auth checks passed")
