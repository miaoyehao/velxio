#!/usr/bin/env python3
"""Run one compile through /compile/start and print the progress trajectory."""
import json, sys, time, urllib.request

base, fqbn, code, out = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]
body = json.dumps({"code": code, "board_fqbn": fqbn}).encode()
req = urllib.request.Request(base + "/api/compile/start", data=body,
                             headers={"Content-Type": "application/json"})
job = json.load(urllib.request.urlopen(req, timeout=30))["job_id"]
t0 = time.time()
last = None
status = {}
while True:
    status = json.load(urllib.request.urlopen(base + f"/api/compile/status/{job}", timeout=30))
    p = status.get("progress")
    cur = (status.get("stage"), None if p is None else round(p * 100))
    if cur != last:
        print(f"  [{time.time()-t0:7.1f}s] stage={cur[0]} progress={cur[1]}%", flush=True)
        last = cur
    if status.get("state") in ("done", "error"):
        break
    time.sleep(1.0)
print(f"  finished in {time.time()-t0:.1f}s state={status.get('state')}")
res = status.get("result") or {}
print("  success:", res.get("success"), "error:", (str(res.get("error"))[:200] if res.get("error") else None),
      "bin:", len(res.get("binary_content") or ""), "hex:", len(res.get("hex_content") or ""))
json.dump(status, open(out, "w"))
