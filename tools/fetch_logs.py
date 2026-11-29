#!/usr/bin/env python3
"""
Beyond Sight — Local Wi-Fi Telemetry Fetcher & RF Diagnostic Analyzer

Usage:
  python tools/fetch_logs.py http://192.168.1.42:8787
  python tools/fetch_logs.py 192.168.1.42 --clear
  python tools/fetch_logs.py --analyze logs/capture_20261129_150000

Fetches `/status`, `/snapshot`, and `/logs` from the Beyond Sight iOS app over
local Wi-Fi, saves them into `logs/capture_<timestamp>/` (gitignored), and prints
an actionable RF diagnostics summary for tuning localization, baselines, and RTI.
"""

import argparse
import datetime
import http.client
import json
import math
import sys
import urllib.error
import urllib.request
from collections import defaultdict
from pathlib import Path


def normalize_url(target: str) -> str:
    t = target.strip().rstrip("/")
    if not t.startswith("http://") and not t.startswith("https://"):
        if ":" not in t:
            t = f"http://{t}:8787"
        else:
            t = f"http://{t}"
    return t


def fetch_bytes(url: str, method: str = "GET", timeout: float = 8.0) -> bytes:
    req = urllib.request.Request(url, method=method)
    with urllib.request.urlopen(req, timeout=timeout) as resp:
        return resp.read()


def analyze_capture_dir(capture_dir: Path) -> None:
    snap_path = capture_dir / "snapshot.json"
    logs_path = capture_dir / "session_log.jsonl"

    print("\n================ BEYOND SIGHT DIAGNOSTIC REPORT ================")
    print(f"Capture Folder : {capture_dir}")

    if snap_path.exists():
        snap = json.loads(snap_path.read_text(encoding="utf-8"))
        fp = snap.get("floorPlan", {})
        walls = fp.get("walls", [])
        doors = fp.get("doors", [])
        objects = fp.get("objects", [])
        emitters = snap.get("emitters", [])
        baselines = snap.get("baselines", [])
        locked = sum(1 for b in baselines if b.get("isLocked"))

        print(f"RoomPlan Map   : {fp.get('name', 'Unnamed')} ({len(walls)} walls, {len(doors)} doors, {len(objects)} objects)")
        print(f"Emitters Seen  : {len(emitters)} total | Baselines saved: {len(baselines)} ({locked} locked)")
        if snap.get("pathLossFit"):
            fit = snap["pathLossFit"]
            print(
                f"Path-Loss Fit  : P0={fit['p0At1m']:.1f} dBm, n={fit['pathLossExponent']:.2f}, "
                f"wallLoss={fit['wallAttenuationDB']:.1f} dB, RMSE={fit['rmseDB']:.2f} dB"
            )

        moved = [e for e in emitters if e.get("mobility", "Stationary") != "Stationary"]
        if moved:
            print(f"Moved/Mobile   : {len(moved)} device(s) -> " + ", ".join(f"{e['name']} ({e['mobility']})" for e in moved[:6]))

    if logs_path.exists():
        ble_by_id = defaultdict(list)
        ble_meta = {}
        arr_events = []
        rti_events = []

        for raw in logs_path.read_text(encoding="utf-8").splitlines():
            raw = raw.strip()
            if not raw:
                continue
            try:
                evt = json.loads(raw)
            except json.JSONDecodeError:
                continue
            etype = evt.get("type")
            if etype == "ble":
                eid = evt.get("id")
                ts = evt.get("ts")
                rssi = evt.get("rssi")
                if eid is None or ts is None or rssi is None:
                    continue
                ble_by_id[eid].append((float(ts), float(rssi), evt.get("still", True)))
                ble_meta[eid] = (evt.get("name", "?"), evt.get("vendor", "?"), evt.get("kind", "?"))
            elif etype == "arrangement":
                arr_events.append(evt)
            elif etype == "rti":
                rti_events.append(evt)

        total_ble = sum(len(v) for v in ble_by_id.values())
        print(f"Logged Events  : {total_ble} BLE packets | {len(rti_events)} RTI ticks | {len(arr_events)} arrangement updates")

        if ble_by_id:
            print("\nTop Active 2.4 GHz BLE Emitters:")
            print(f"  {'Name':<24} {'Vendor':<14} {'Pkts':>5} {'Hz':>5} {'Mean':>6} {'Std':>5}")
            print("  " + "-" * 64)
            ranked = sorted(ble_by_id.items(), key=lambda kv: len(kv[1]), reverse=True)[:15]
            for eid, pts in ranked:
                name, vendor, _ = ble_meta[eid]
                rssis = [p[1] for p in pts]
                mean = sum(rssis) / len(rssis)
                var = sum((r - mean) ** 2 for r in rssis) / max(1, len(rssis) - 1)
                std = math.sqrt(var)
                ts_vals = [p[0] for p in pts]
                span = max(0.5, max(ts_vals) - min(ts_vals)) if len(pts) >= 2 else 1.0
                hz = len(pts) / span
                print(f"  {name[:24]:<24} {vendor[:14]:<14} {len(pts):>5} {hz:>5.1f} {mean:>6.1f} {std:>5.2f}")

        if arr_events:
            print("\nArrangement / Mobility Updates:")
            for ev in arr_events[-10:]:
                print(f"  - {ev.get('name')} -> {ev.get('mobility')}: {ev.get('reason')}")

        if rti_events:
            max_peak = max(e.get("maxIntensity", 0.0) for e in rti_events)
            tw_hits = sum(1 for e in rti_events if e.get("throughWall"))
            print(f"\nRTI Summary    : maxIntensity={max_peak:.2f} | throughWall ticks={tw_hits}/{len(rti_events)}")

    print("================================================================\n")


def main() -> int:
    parser = argparse.ArgumentParser(description="Fetch and analyze Beyond Sight telemetry logs from iPhone over Wi-Fi.")
    parser.add_argument("url", nargs="?", help="iPhone server URL shown in Lab & Sync tab (e.g. http://192.168.1.42:8787)")
    parser.add_argument("--clear", action="store_true", help="Clear the iPhone flight-recorder buffer after downloading")
    parser.add_argument("--analyze", metavar="DIR", help="Re-analyze an existing local capture directory")
    args = parser.parse_args()

    if args.analyze:
        analyze_capture_dir(Path(args.analyze))
        return 0

    if not args.url:
        parser.print_help()
        return 1

    base = normalize_url(args.url)
    stamp = datetime.datetime.now().strftime("%Y%m%d_%H%M%S")
    repo_root = Path(__file__).resolve().parent.parent
    out_dir = repo_root / "logs" / f"capture_{stamp}"
    try:
        print(f"Connecting to Beyond Sight on {base} ...")
        status_bytes = fetch_bytes(f"{base}/status")
        snapshot_bytes = fetch_bytes(f"{base}/snapshot")
        logs_bytes = fetch_bytes(f"{base}/logs")

        out_dir.mkdir(parents=True, exist_ok=True)
        (out_dir / "status.json").write_bytes(status_bytes)
        (out_dir / "snapshot.json").write_bytes(snapshot_bytes)
        (out_dir / "session_log.jsonl").write_bytes(logs_bytes)

        if args.clear:
            fetch_bytes(f"{base}/clear", method="POST")
            print("Cleared flight-recorder buffer on iPhone.")
    except (urllib.error.URLError, TimeoutError, OSError, http.client.HTTPException) as exc:
        print(f"ERROR: Could not reach {base}: {exc}", file=sys.stderr)
        print("Make sure Beyond Sight is open in the foreground on your iPhone and both devices are on the same Wi-Fi.", file=sys.stderr)
        return 2

    analyze_capture_dir(out_dir)
    return 0


if __name__ == "__main__":
    sys.exit(main())
