"""Summarize LinkDeck timings locally. Adjacent RPCs are not a session trace."""
import argparse
import json
import math
from collections import Counter, defaultdict
from datetime import datetime
from pathlib import Path
from statistics import median


def timestamp(value):
    date = datetime.fromisoformat(value.replace("Z", "+00:00"))
    if date.tzinfo is None:
        raise ValueError("Include a UTC offset or Z")
    return round(date.timestamp() * 1000)


def group(event):
    method = event.get("method")
    tool = event.get("tool", "")
    if method == "tools/call" and tool.startswith("linkdeck_app_") and "__" in tool:
        return "app"
    return method


def report(label, values):
    times = sorted(values)
    if times:
        print(f"{label:35} {len(times):5} {median(times):9.1f} "
              f"{times[math.ceil(len(times) * .95) - 1]:7} {times[-1]:7}")


def main():
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--directory", type=Path, default=Path.home() / "Library/Logs/LinkDeck")
    cli.add_argument("--since", type=timestamp, default=-math.inf)
    cli.add_argument("--until", type=timestamp, default=math.inf)
    args = cli.parse_args()
    events = []
    skipped = 0
    for path in args.directory.glob("events*.jsonl"):
        with path.open(encoding="utf-8") as lines:
            for line in lines:
                try:
                    event = json.loads(line)
                    event["ms"] = timestamp(event["time"])
                except (ValueError, KeyError, TypeError):
                    skipped += 1
                    continue
                if args.since <= event["ms"] <= args.until:
                    events.append(event)
    if not events:
        cli.error("No events in the requested interval")
    events.sort(key=lambda e: e["ms"])
    print(events[0]["time"], "to", events[-1]["time"], "skipped lines:", skipped)
    starts = [e for e in events if e["event"] == "request.started"]
    done = [e for e in events if e["event"] == "request.completed" and "elapsed_ms" in e]
    launches = defaultdict(int)
    for e in events:
        if e["event"] == "app.request.completed" and e.get("method") == "spawn" and e.get("outcome") == "success":
            launches[e.get("request_id")] += 1
    print("Discover outcomes", dict(Counter(e.get("outcome") for e in done if group(e) == "server/discover")))
    print(f"{'milliseconds':35} {'n':>5} {'median':>9} {'p95':>7} {'max':>7}")
    for method in ("server/discover", "initialize", "tools/list", "tools/call", "app"):
        label = "other tools/call" if method == "tools/call" else method
        report(label, (e["elapsed_ms"] for e in done if group(e) == method))
    for method in ("app", "tools/list"):
        for launched in (True, False):
            label = method + (" with spawn" if launched else " without spawn")
            report(label, (e["elapsed_ms"] for e in done if group(e) == method
                           and e.get("outcome") == "success" and bool(launches[e["request_id"]]) == launched))
    # Only uninterrupted sequences, capped to avoid grouping distant requests.
    for chain in (["server/discover", "initialize", "notifications/initialized", "app"],
                  ["server/discover", "app"]):
        spans = []
        initialization = []
        for index in range(len(starts) - len(chain) + 1):
            window = starts[index:index + len(chain)]
            if list(map(group, window)) == chain:
                span = window[-1]["ms"] - window[0]["ms"]
                if span <= 5000:
                    spans.append(span)
                    if len(chain) == 4:
                        initialization.append(window[2]["ms"] - window[0]["ms"])
        report("discover to initialized (pre-app)", initialization)
        report(f"discover to app ({len(chain)} adjacent RPCs)", spans)


if __name__ == "__main__":
    main()
