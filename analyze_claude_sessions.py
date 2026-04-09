#!/usr/bin/env python3
"""
Analyze Claude Code session logs.

Sections:
  1. Prompt timing  (gaps between your messages, with stdev)
  2. Cache performance per session (hit rate, savings, stdev)
  3. Token consumption per model — per-call and per-session stats
  4. Cost summary (model-aware pricing)

Model detection: reads message.model from each assistant entry.
Pricing table: edit MODEL_PRICING below to add / update models.
"""

import json
import os
import re
import sys
from collections import defaultdict
from datetime import datetime, timezone
from pathlib import Path
from statistics import mean, median, stdev

# ── Pricing table (USD per million tokens) ───────────────────────────────────
# Keys are substrings matched against the model string (longest match wins).
# Format: (base_input, cache_write_5m, cache_write_1h, cache_read, output)
MODEL_PRICING = {
    "claude-opus-4-6":   (5.00,  6.25, 10.00, 0.50, 25.00),
    "claude-sonnet-4-6": (3.00,  3.75,  6.00, 0.30, 15.00),
    "claude-haiku-4-5":  (1.00,  1.25,  2.00, 0.10,  5.00),
    "claude-opus-4-5":   (5.00,  6.25, 10.00, 0.50, 25.00),
    "claude-sonnet-4-5": (3.00,  3.75,  6.00, 0.30, 15.00),
    "claude-opus-4-1":  (15.00, 18.75, 30.00, 1.50, 75.00),
    "claude-opus-4":    (15.00, 18.75, 30.00, 1.50, 75.00),
    "claude-sonnet-4":   (3.00,  3.75,  6.00, 0.30, 15.00),
    "claude-sonnet-3-7": (3.00,  3.75,  6.00, 0.30, 15.00),
    "claude-haiku-3-5":  (0.80,  1.00,  1.60, 0.08,  4.00),
    "claude-haiku-3":    (0.25,  0.30,  0.50, 0.03,  1.25),
    "claude-opus-3":    (15.00, 18.75, 30.00, 1.50, 75.00),
    # Fallback (unknown model → Sonnet 4.6 rates)
    "default":           (3.00,  3.75,  6.00, 0.30, 15.00),
}
# Scale from per-million to per-token
MODEL_PRICING = {k: tuple(v / 1_000_000 for v in vs)
                 for k, vs in MODEL_PRICING.items()}


def get_pricing(model: str):
    """Return (base_input, cw_5m, cw_1h, cache_read, output) per token and key."""
    model = (model or "").lower().replace("_", "-")
    best_key, best_len = "default", 0
    for key in MODEL_PRICING:
        if key != "default" and key in model and len(key) > best_len:
            best_key, best_len = key, len(key)
    return MODEL_PRICING[best_key], best_key


def cw_price(pricing: tuple, cw_key: str) -> float:
    """Return cache-write price for the active TTL (index 1=5m, 2=1h)."""
    return pricing[2] if cw_key == "cw1h" else pricing[1]


# ── Parsing ───────────────────────────────────────────────────────────────────

def parse_session(filepath: Path) -> dict:
    timestamps = []
    turns = []
    first_timestamp = None

    with open(filepath, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            try:
                entry = json.loads(line)
            except json.JSONDecodeError:
                continue

            etype  = entry.get("type")
            ts_raw = entry.get("timestamp")

            if etype == "user" and ts_raw:
                try:
                    ts = datetime.fromisoformat(ts_raw.replace("Z", "+00:00"))
                    timestamps.append(ts)
                    if first_timestamp is None:
                        first_timestamp = ts
                except ValueError:
                    pass

            if etype == "assistant":
                msg   = entry.get("message", {})
                usage = msg.get("usage") or entry.get("usage") or {}
                model = (msg.get("model") or entry.get("model") or "unknown")
                turns.append({
                    "model":  model,
                    "input":  usage.get("input_tokens", 0) or 0,
                    "output": usage.get("output_tokens", 0) or 0,
                    "cc":     usage.get("cache_creation_input_tokens", 0) or 0,
                    "cr":     usage.get("cache_read_input_tokens", 0) or 0,
                })

    # Extract project name from parent folder (e.g. GitHub-myrepo → myrepo)
    parent = filepath.parent.name
    m = re.search(r'GitHub-(.+)', parent)
    project_name = m.group(1) if m else parent

    return {
        "file":            filepath.name,
        "project_name":    project_name,
        "timestamps":      sorted(timestamps),
        "first_timestamp": first_timestamp,
        "turns":           turns,
    }


# ── Statistics ────────────────────────────────────────────────────────────────

def dist(values: list[float]) -> dict:
    if not values:
        return {}
    n = len(values)
    return {
        "n":      n,
        "avg":    mean(values),
        "median": median(values),
        "stdev":  stdev(values) if n > 1 else 0.0,
        "min":    min(values),
        "max":    max(values),
    }


def turn_cost(t: dict, cw_key: str) -> float:
    pricing, _ = get_pricing(t["model"])
    return (t["input"] * pricing[0] + t["cc"] * cw_price(pricing, cw_key) +
            t["cr"] * pricing[3] + t["output"] * pricing[4])


def turn_no_cache_cost(t: dict) -> float:
    pricing, _ = get_pricing(t["model"])
    return (t["input"] + t["cc"] + t["cr"]) * pricing[0] + t["output"] * pricing[4]


# ── Formatting ────────────────────────────────────────────────────────────────

def fs(seconds: float) -> str:
    if seconds < 60:   return f"{seconds:.1f}s"
    if seconds < 3600: return f"{seconds/60:.1f}m"
    return f"{seconds/3600:.2f}h"


def ft(n: int | float) -> str:
    n = float(n)
    if n >= 1_000_000: return f"{n/1_000_000:.2f}M"
    if n >= 1_000:     return f"{n/1_000:.1f}K"
    return str(int(n))


def section(title: str):
    print(f"\n{'═'*80}\n  {title}\n{'═'*80}")


def short_model(model: str) -> str:
    """Strip prefix and date suffix: claude-sonnet-4-6-20260201 → sonnet-4-6"""
    m = model.lower()
    for prefix in ("claude-", "claude_"):
        if m.startswith(prefix):
            m = m[len(prefix):]
    parts = m.split("-")
    cleaned = [p for p in parts if not (len(p) == 8 and p.isdigit())]
    return "-".join(cleaned)


# ── Main ──────────────────────────────────────────────────────────────────────

def main():
    candidates = [
        Path(os.environ.get("APPDATA", "")) / "Claude" / "projects",
        Path.home() / ".claude" / "projects",
    ]
    sessions_dir = next((p for p in candidates if p.exists()), None)
    if not sessions_dir:
        print("Sessions directory not found. Tried:", candidates); sys.exit(1)

    print(f"\nScanning: {sessions_dir}")

    # ── Detect cache TTL from settings.json ──────────────────────────────────
    cache_ttl = "5m"
    settings_path = Path.home() / ".claude" / "settings.json"
    if settings_path.exists():
        try:
            s = json.loads(settings_path.read_text(encoding="utf-8"))
            cache_ttl = s.get("cache_control", {}).get("ttl", "5m")
        except Exception:
            pass
    cw_key = "cw1h" if cache_ttl == "1h" else "cw5m"
    print(f"  Cache TTL: {cache_ttl}  (pricing: {'CW1h' if cw_key == 'cw1h' else 'CW5m'})")

    files = sorted(sessions_dir.rglob("*.jsonl"))
    if not files:
        print("No session files found."); sys.exit(0)

    sessions = [parse_session(f) for f in files]
    sessions = [s for s in sessions if s["timestamps"] or s["turns"]]
    if not sessions:
        print("No usable data."); sys.exit(0)

    # Sort newest first
    _epoch0 = datetime(1970, 1, 1, tzinfo=timezone.utc)
    sessions.sort(key=lambda s: s["first_timestamp"] or _epoch0, reverse=True)

    all_turns = [t for s in sessions for t in s["turns"]]

    # ── 1. Prompt Timing ─────────────────────────────────────────────────────
    section("1 · PROMPT TIMING")
    H = (f"{'Session':<35} {'Start':<20} {'N':>4} {'Duration':>9} "
         f"{'Avg':>8} {'Med':>8} {'SD':>8} {'Min':>7} {'Max':>7}  {'Project'}")
    print(H); print("─"*len(H))

    all_gaps: list[float] = []
    for s in sessions:
        ts = s["timestamps"]
        if len(ts) < 2: continue
        gaps = [(ts[i+1]-ts[i]).total_seconds() for i in range(len(ts)-1)]
        gaps = [g for g in gaps if g > 0]
        if not gaps: continue
        all_gaps.extend(gaps)
        d = dist(gaps)
        dur = (ts[-1]-ts[0]).total_seconds()
        start_str = s["first_timestamp"].astimezone().strftime("%Y-%m-%d %H:%M:%S") if s["first_timestamp"] else ""
        print(f"{s['file'][:34]:<35} {start_str:<20} {len(ts):>4} {fs(dur):>9} "
              f"{fs(d['avg']):>8} {fs(d['median']):>8} {fs(d['stdev']):>8} "
              f"{fs(d['min']):>7} {fs(d['max']):>7}  {s['project_name']}")

    if all_gaps:
        d = dist(all_gaps)
        print("─"*len(H))
        print(f"  OVERALL  Avg:{fs(d['avg'])}  Med:{fs(d['median'])}  "
              f"SD:{fs(d['stdev'])}  Min:{fs(d['min'])}  Max:{fs(d['max'])}")

    # ── 2. Cache Performance ─────────────────────────────────────────────────
    section("2 · CACHE PERFORMANCE")
    H2 = (f"{'Session':<35} {'Start':<20} {'Turns':>5} {'TotalIn':>8} {'Written':>8} "
          f"{'Read':>8} {'HitAvg%':>8} {'HitMed%':>8} {'HitSD%':>7} {'Saved$':>9}  {'Project'}")
    print(H2); print("─"*len(H2))

    hrs_all: list[float] = []
    act_all = nc_all = 0.0

    for s in sessions:
        turns = s["turns"]
        if not turns: continue
        tot_cc = sum(t["cc"] for t in turns)
        tot_cr = sum(t["cr"] for t in turns)
        tot_all = sum(t["input"]+t["cc"]+t["cr"] for t in turns)
        hrs = [t["cr"]/(t["input"]+t["cc"]+t["cr"])*100
               for t in turns if (t["input"]+t["cc"]+t["cr"]) > 0]
        d   = dist(hrs)
        act = sum(turn_cost(t, cw_key) for t in turns)
        nc  = sum(turn_no_cache_cost(t) for t in turns)
        hrs_all.extend(hrs)
        act_all += act
        nc_all  += nc
        start_str = s["first_timestamp"].astimezone().strftime("%Y-%m-%d %H:%M:%S") if s["first_timestamp"] else ""
        print(f"{s['file'][:34]:<35} {start_str:<20} {len(turns):>5} "
              f"{ft(tot_all):>8} {ft(tot_cc):>8} {ft(tot_cr):>8} "
              f"{d.get('avg',0):>7.1f}% {d.get('median',0):>7.1f}% "
              f"{d.get('stdev',0):>6.1f}% ${nc-act:>8.4f}  {s['project_name']}")

    if all_turns:
        d_all = dist(hrs_all)
        print("─"*len(H2))
        print(f"  OVERALL  Turns:{len(all_turns)}  HitAvg:{d_all.get('avg',0):.1f}%  "
              f"HitMed:{d_all.get('median',0):.1f}%  HitSD:{d_all.get('stdev',0):.1f}%  "
              f"Saved:${nc_all-act_all:.4f}")

    # ── 3. Token Stats by Model ───────────────────────────────────────────────
    section("3 · TOKEN CONSUMPTION BY MODEL")

    by_model: dict[str, list[dict]] = defaultdict(list)
    for t in all_turns:
        _, key = get_pricing(t["model"])
        by_model[key].append(t)

    for model_key in sorted(by_model):
        turns = by_model[model_key]
        display = short_model(turns[0]["model"]) if turns else model_key

        # Per-session aggregates for this model
        sess_models: dict[str, list[dict]] = defaultdict(list)
        for s in sessions:
            for t in s["turns"]:
                _, k = get_pricing(t["model"])
                if k == model_key:
                    sess_models[s["file"]].append(t)

        print(f"\n  ┌─ Model: {display}  ({len(turns)} turns,  pricing key: {model_key})")

        # Per-call distributions
        inp_vals  = [t["input"]+t["cc"]+t["cr"] for t in turns]
        out_vals  = [t["output"]                 for t in turns]
        tot_vals  = [i+o for i,o in zip(inp_vals, out_vals)]
        cost_vals = [turn_cost(t, cw_key)        for t in turns]

        di = dist(inp_vals);  do = dist(out_vals)
        dt = dist(tot_vals);  dc = dist(cost_vals)

        print("  │  Per-call stats")
        hdr = f"  │  {'Metric':<10} {'Avg':>10} {'Median':>10} {'StdDev':>10} {'Min':>10} {'Max':>10}"
        print(hdr); print(f"  │  {'─'*55}")
        for label, d, is_cost in [("Input", di, False), ("Output", do, False),
                                   ("Total", dt, False), ("Cost$",  dc, True)]:
            if is_cost:
                fmt = lambda v: f"${v:.5f}"
            else:
                fmt = ft
            print(f"  │  {label:<10} {fmt(d['avg']):>10} {fmt(d['median']):>10} "
                  f"{fmt(d['stdev']):>10} {fmt(d['min']):>10} {fmt(d['max']):>10}")

        # Per-session distributions (Input / Output / Total only — no Cost)
        sess_inp = [sum(t["input"]+t["cc"]+t["cr"] for t in ts) for ts in sess_models.values()]
        sess_out = [sum(t["output"] for t in ts)                  for ts in sess_models.values()]
        sess_tot = [i+o for i,o in zip(sess_inp, sess_out)]

        print("  │")
        print("  │  Per-session totals (for sessions using this model)")
        hdr2 = f"  │  {'Metric':<10} {'Avg':>10} {'Median':>10} {'StdDev':>10} {'Min':>10} {'Max':>10}"
        print(hdr2); print(f"  │  {'─'*55}")
        for label, vals in [("Input", sess_inp), ("Output", sess_out), ("Total", sess_tot)]:
            d = dist(vals)
            print(f"  │  {label:<10} {ft(d['avg']):>10} {ft(d['median']):>10} "
                  f"{ft(d['stdev']):>10} {ft(d['min']):>10} {ft(d['max']):>10}")

        print(f"  └{'─'*65}")

    # ── 4. Cost Summary ───────────────────────────────────────────────────────
    section("4 · COST SUMMARY (model-aware)")

    model_totals: dict[str, dict] = {}
    for model_key, turns in by_model.items():
        display = short_model(turns[0]["model"]) if turns else model_key
        pricing, _ = get_pricing(turns[0]["model"])
        base  = pricing[0]
        cw    = cw_price(pricing, cw_key)
        cr_p  = pricing[3]
        out_p = pricing[4]
        inp  = sum(t["input"] for t in turns)
        cc   = sum(t["cc"]    for t in turns)
        cr   = sum(t["cr"]    for t in turns)
        outp = sum(t["output"] for t in turns)
        total_in = inp + cc + cr
        actual   = inp*base + cc*cw + cr*cr_p + outp*out_p
        no_cache = total_in*base + outp*out_p
        model_totals[model_key] = {
            "display":  display,
            "turns":    len(turns),
            "total_in": total_in,
            "output":   outp,
            "actual":   actual,
            "no_cache": no_cache,
            "savings":  no_cache - actual,
        }

    H3 = (f"  {'Model':<20} {'Turns':>5} {'TotalIn':>8} {'Output':>8} "
          f"{'ActualCost$':>12} {'NoCacheCost$':>13} {'Savings$':>9} {'Saved%':>7}")
    print(H3); print("  " + "─"*(len(H3)-2))
    grand_actual = grand_nc = 0.0
    for mk, r in sorted(model_totals.items()):
        pct = r["savings"]/r["no_cache"]*100 if r["no_cache"] else 0
        print(f"  {r['display']:<20} {r['turns']:>5} "
              f"{ft(r['total_in']):>8} {ft(r['output']):>8} "
              f"${r['actual']:>11.4f} ${r['no_cache']:>12.4f} "
              f"${r['savings']:>8.4f} {pct:>6.1f}%")
        grand_actual += r["actual"]
        grand_nc     += r["no_cache"]

    grand_save = grand_nc - grand_actual
    grand_pct  = grand_save/grand_nc*100 if grand_nc else 0
    print("  " + "─"*(len(H3)-2))
    print(f"  {'TOTAL':<20} {len(all_turns):>5} {'':>8} {'':>8} "
          f"${grand_actual:>11.4f} ${grand_nc:>12.4f} "
          f"${grand_save:>8.4f} {grand_pct:>6.1f}%")

    # Cache diagnosis
    d_all = dist(hrs_all)
    overall_hr = d_all.get("avg", 0) if hrs_all else 0
    print(f"\n  Cache hit rate  Avg:{overall_hr:.1f}%  "
          f"Median:{d_all.get('median',0):.1f}%  SD:{d_all.get('stdev',0):.1f}%\n")
    if   overall_hr >= 80: print("  ✓  Strong cache performance.")
    elif overall_hr >= 50: print("  ~  Moderate. Keep CLAUDE.md stable; avoid mid-session tool changes.")
    else:                  print("  ⚠  Low hit rate. Check prompt gaps >5 min or cache invalidation.")
    print(f"\n  Edit MODEL_PRICING at top of file to update rates.\n")


if __name__ == "__main__":
    main()
