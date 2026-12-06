#!/usr/bin/env python3
"""Minimal CDP probe used by tests/run-functional-tests.sh (CI only).

Opens a fresh page through a moli CDP endpoint, navigates it to --url and prints a JSON
object describing the outcome:

    {"navigate": <Page.navigate result or {"cdpError": ...}>, "text": "...", "html": "..."}

The probe never decides pass/fail itself; the shell script compares results between a
control moli (no --block-private-networks) and moli-public.
"""
import argparse
import json
import sys
import time
import urllib.request

import websocket  # websocket-client


class CDP:
    def __init__(self, ws):
        self.ws = ws
        self.next_id = 0

    def call(self, method, params=None, session_id=None, timeout=15):
        self.next_id += 1
        msg = {"id": self.next_id, "method": method, "params": params or {}}
        if session_id:
            msg["sessionId"] = session_id
        self.ws.send(json.dumps(msg))
        deadline = time.time() + timeout
        while time.time() < deadline:
            data = json.loads(self.ws.recv())
            if data.get("id") != self.next_id:
                continue  # skip events and unrelated responses
            if "error" in data:
                raise RuntimeError(f"{method}: {data['error']}")
            return data.get("result", {})
        raise TimeoutError(f"{method}: no response within {timeout}s")


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--http-base", required=True, help="e.g. http://127.0.0.1:18080")
    p.add_argument("--host-header", default=None)
    p.add_argument("--token", default=None)
    p.add_argument("--url", required=True)
    p.add_argument("--expect", default=None, help="stop polling early once this text appears")
    p.add_argument("--wait", type=float, default=8.0)
    a = p.parse_args()

    query = f"?token={a.token}" if a.token else ""
    req = urllib.request.Request(f"{a.http_base}/json/version{query}")
    if a.host_header:
        req.add_header("Host", a.host_header)
    with urllib.request.urlopen(req, timeout=10) as resp:
        version = json.load(resp)

    # Ignore the advertised host (0.0.0.0 / bind IP); reuse only the path
    ws_path = "/" + version["webSocketDebuggerUrl"].split("://", 1)[1].split("/", 1)[1]
    ws_url = a.http_base.replace("http://", "ws://", 1) + ws_path + query

    ws = websocket.create_connection(
        ws_url,
        timeout=20,
        host=a.host_header,
        suppress_origin=True,  # websocket-client sends Origin by default; Caddy would 403 it
    )
    cdp = CDP(ws)
    target_id = None
    out = {"navigate": None, "text": "", "html": ""}
    try:
        target_id = cdp.call("Target.createTarget", {"url": "about:blank"})["targetId"]
        session_id = cdp.call("Target.attachToTarget", {"targetId": target_id, "flatten": True})["sessionId"]
        try:
            out["navigate"] = cdp.call("Page.navigate", {"url": a.url}, session_id, timeout=20)
        except Exception as exc:  # navigation refused at protocol level
            out["navigate"] = {"cdpError": str(exc)}

        expr = (
            "JSON.stringify({text: document.body ? document.body.innerText : '',"
            " html: document.documentElement ? document.documentElement.outerHTML : ''})"
        )
        deadline = time.time() + a.wait
        while True:
            try:
                res = cdp.call("Runtime.evaluate", {"expression": expr, "returnByValue": True}, session_id)
                val = json.loads(res.get("result", {}).get("value") or "{}")
                out["text"] = val.get("text", "") or ""
                out["html"] = (val.get("html", "") or "")[:4000]
            except Exception as exc:
                out["evaluateError"] = str(exc)
            if a.expect and a.expect in (out["text"] + out["html"]):
                break
            if time.time() >= deadline:
                break
            time.sleep(1)
    finally:
        if target_id:
            try:
                cdp.call("Target.closeTarget", {"targetId": target_id})
            except Exception:
                pass
        ws.close()

    print(json.dumps(out))


if __name__ == "__main__":
    try:
        main()
    except Exception as exc:
        print(json.dumps({"probeError": f"{type(exc).__name__}: {exc}"}))
        sys.exit(2)
