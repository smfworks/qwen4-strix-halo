#!/usr/bin/env python3
"""Smoke test for the Qwen4-35B-A3B llama.cpp server (OpenAI-compatible API).

Runs five checks and exits non-zero if any fails:
  1. chat       short answer with thinking off
  2. reasoning  two word problems with thinking on (answers are checked)
  3. needle     a passphrase hidden in a ~28K-token prompt (answer is checked)
  4. vision     a generated solid-red PNG; the model must say "red"
  5. tools      the model must request a tool call for a simple function schema

It prints one JSON line per test with timings (prefill and decode tokens/second, MTP draft
acceptance). Standard library only; works on Python 3.8+.

    python3 smoke-test.py [--url http://127.0.0.1:8080] [--model Qwen4-35B-A3B] [--only chat,vision]
"""
import argparse
import base64
import json
import random
import struct
import sys
import time
import urllib.request
import zlib


def post(url, body, timeout):
    req = urllib.request.Request(
        url + "/v1/chat/completions",
        data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json"},
    )
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return json.load(resp)


def solid_png(rgb, size=64):
    """A valid size x size PNG of one colour, built with zlib (no Pillow needed)."""
    def chunk(tag, data):
        body = tag + data
        return struct.pack(">I", len(data)) + body + struct.pack(">I", zlib.crc32(body) & 0xFFFFFFFF)
    row = b"\x00" + bytes(rgb) * size
    raw = row * size
    return (b"\x89PNG\r\n\x1a\n"
            + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(raw))
            + chunk(b"IEND", b""))


class Runner:
    def __init__(self, url, model, timeout):
        self.url, self.model, self.timeout = url.rstrip("/"), model, timeout
        self.failed = []

    def call(self, name, messages, max_tokens, extra=None, check=None):
        body = {"model": self.model, "messages": messages, "max_tokens": max_tokens,
                "stream": False, "cache_prompt": False}
        body.update(extra or {})
        t0 = time.time()
        try:
            r = post(self.url, body, self.timeout)
        except Exception as exc:  # network, HTTP or JSON errors
            print(json.dumps({"test": name, "ok": False, "error": str(exc)}), flush=True)
            self.failed.append(name)
            return
        wall = time.time() - t0
        choice = r["choices"][0]
        msg = choice["message"]
        content = msg.get("content") or ""
        reasoning = msg.get("reasoning_content") or ""
        timings = r.get("timings", {})
        ok, why = True, ""
        if check is not None:
            ok, why = check(msg, content, reasoning)
        print(json.dumps({
            "test": name, "ok": ok, "why": why, "wall_s": round(wall, 1),
            "prompt_tokens": r["usage"]["prompt_tokens"],
            "completion_tokens": r["usage"]["completion_tokens"],
            "prefill_tok_s": round(timings.get("prompt_per_second", 0), 1),
            "decode_tok_s": round(timings.get("predicted_per_second", 0), 2),
            "draft_n": timings.get("draft_n"), "draft_accepted": timings.get("draft_n_accepted"),
            "finish": choice["finish_reason"], "reasoning_chars": len(reasoning),
            "answer": content[:200],
        }), flush=True)
        if not ok:
            self.failed.append(name)


THINK_OFF = {"reasoning_effort": "off", "chat_template_kwargs": {"enable_thinking": False}}


def test_chat(r):
    def check(_m, content, _r):
        ok = len(content.split()) >= 8
        return ok, "" if ok else "answer too short or empty"
    r.call("chat", [{"role": "user", "content": "In two sentences, what is a mixture-of-experts language model?"}],
           300, THINK_OFF, check)


def test_reasoning(r):
    def check(_m, content, reasoning):
        text = (content + " " + reasoning).lower()
        ball = "0.05" in text or "5 cents" in text or "five cents" in text
        train = "5:45" in text or "17:45" in text
        ok = bool(content.strip()) and ball and train
        return ok, "" if ok else "expected ball=$0.05 and train=5:45 pm in the answer (ball=%s train=%s, content empty=%s)" % (ball, train, not content.strip())
    q = ("A bat and a ball cost $1.10 in total. The bat costs $1.00 more than the ball. "
         "A train leaves at 3:15pm going 80 km/h; a second leaves the same station at 3:45pm "
         "going 100 km/h on the same track. At what time does the second catch the first? "
         "Give the answer for both puzzles concisely.")
    r.call("reasoning", [{"role": "user", "content": q}], 6000, None, check)


def test_needle(r):
    random.seed(1)
    words = "river stone lantern copper orbit velvet harbor quartz meadow ember cobalt thistle anchor prism saddle".split()
    paras = ["Section %d: %s." % (i, " ".join(random.choice(words) + str(random.randint(10, 99)) for _ in range(60)))
             for i in range(140)]
    paras[77] = "Section 77: The maintenance passphrase for the north gate is MARIGOLD-4417-HALYARD."
    prompt = "\n".join(paras) + "\n\nWhat is the maintenance passphrase for the north gate? Answer with only the passphrase."

    def check(_m, content, _r):
        ok = "MARIGOLD-4417-HALYARD" in content
        return ok, "" if ok else "passphrase not found in the answer"
    r.call("needle", [{"role": "user", "content": prompt}], 300, THINK_OFF, check)


def test_vision(r):
    png = base64.b64encode(solid_png((220, 20, 30))).decode()
    msg = [{"role": "user", "content": [
        {"type": "image_url", "image_url": {"url": "data:image/png;base64," + png}},
        {"type": "text", "text": "What single colour fills this image? Answer with one word."}]}]

    def check(_m, content, _r):
        ok = "red" in content.lower()
        return ok, "" if ok else "model did not say red"
    r.call("vision", msg, 200, THINK_OFF, check)


def test_tools(r):
    tools = [{"type": "function", "function": {
        "name": "get_weather", "description": "Get the current weather for a city.",
        "parameters": {"type": "object", "properties": {"city": {"type": "string"}}, "required": ["city"]}}}]

    def check(m, _c, _r):
        calls = m.get("tool_calls") or []
        ok = bool(calls) and calls[0]["function"]["name"] == "get_weather" and "paris" in calls[0]["function"]["arguments"].lower()
        return ok, "" if ok else "no get_weather(city=Paris) tool call returned"
    r.call("tools", [{"role": "user", "content": "What is the weather in Paris right now? Use the tool."}],
           600, dict(THINK_OFF, tools=tools, tool_choice="auto"), check)


TESTS = {"chat": test_chat, "reasoning": test_reasoning, "needle": test_needle,
         "vision": test_vision, "tools": test_tools}


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--url", default="http://127.0.0.1:8080", help="server base URL (default %(default)s)")
    ap.add_argument("--model", default="Qwen4-35B-A3B", help="model alias (default %(default)s)")
    ap.add_argument("--only", default="", help="comma-separated subset of: " + ",".join(TESTS))
    ap.add_argument("--timeout", type=int, default=1200, help="per-request timeout in seconds")
    args = ap.parse_args()
    names = [n for n in args.only.split(",") if n] or list(TESTS)
    unknown = [n for n in names if n not in TESTS]
    if unknown:
        ap.error("unknown test(s): " + ", ".join(unknown))
    r = Runner(args.url, args.model, args.timeout)
    for n in names:
        TESTS[n](r)
    if r.failed:
        print("FAILED: " + ", ".join(r.failed), file=sys.stderr)
        return 1
    print("ALL PASSED: " + ", ".join(names))
    return 0


if __name__ == "__main__":
    sys.exit(main())
