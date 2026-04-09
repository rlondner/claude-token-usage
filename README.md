<div align="center">
  <img src="logo.svg" alt="Claude Token Usage Analyzer Logo" width="200">
  <h1>Claude Token Usage Analyzer</h1>
  <p>Analyze Claude Code session logs for cost and performance optimization</p>
</div>

## Objectives

Analyze Claude Code session logs to give you a clear picture of how you are using the API:

- How long you wait between prompts and how that varies across sessions
- How effectively the prompt cache is working and how much money it is saving you
- Which models you are using and how many tokens each call and each session consumes
- What your actual API spend is versus what it would have been without caching

Three equivalent scripts are provided so you can run the one that fits your environment:

| Script | Platform |
|---|---|
| `analyze_claude_sessions.ps1` | Windows / PowerShell 5.1+ or 7+ |
| `analyze_claude_sessions.py` | Cross-platform / Python 3.10+ |
| `analyze_claude_sessions.sh` | macOS / Linux / Bash |

---

## Features

- **Prompt timing** — per-session gap statistics (avg, median, std dev, min, max) between your messages, plus an overall summary
- **Cache performance** — per-session cache hit rate, tokens written/read, and dollar savings vs. a no-cache baseline
- **Token consumption by model** — per-call and per-session distributions (avg, median, std dev, min, max) for input, output, total tokens, and cost per call
- **Cost summary** — model-aware breakdown of actual spend, no-cache equivalent, and savings percentage
- **Automatic cache TTL detection** — reads `~/.claude/settings.json` to determine whether your cache TTL is 5 min or 1 hour, and applies the correct write-price accordingly
- **Local timezone display** — all session start timestamps are shown in your local timezone
- **Project name extraction** — session parent folder is decoded into a readable project name
- **Newest-first ordering** — sessions sorted by start time, most recent at the top
- **Longest-match model pricing** — pricing table uses substring matching so future model variants are handled gracefully

---

## Requirements / Pre-requisites

### PowerShell (`analyze_claude_sessions.ps1`)

- Windows PowerShell 5.1 **or** PowerShell 7+
- No additional modules required

### Python (`analyze_claude_sessions.py`)

- Python 3.10 or later (uses `int | float` union type hints)
- Standard library only — no `pip install` needed

### Bash (`analyze_claude_sessions.sh`)

- Bash 4.0+ (uses associative arrays and `mapfile`)
- `jq` — JSON processor
- `bc` — arbitrary-precision calculator
- `gawk` (optional, preferred) or `awk`

On macOS:

```bash
brew install jq gawk
```

On Debian/Ubuntu:

```bash
sudo apt install jq bc gawk
```

### Claude Code session logs

Claude Code must have been run at least once so that session `.jsonl` files exist. The scripts look for them in:

- `%APPDATA%\Claude\projects\` (Windows)
- `~/.claude/projects/` (macOS / Linux)

---

## Installation Steps

1. Clone or download this repository:

   ```bash
   git clone https://github.com/your-username/claude-token-usage.git
   cd claude-token-usage
   ```

2. No installation is required. The scripts run directly.

3. *(Optional)* Make the shell script executable:

   ```bash
   chmod +x analyze_claude_sessions.sh
   ```

4. *(Optional)* Update the pricing table at the top of whichever script you use if Anthropic has changed rates since this file was last edited.

---

## Execution Procedure

### PowerShell

```powershell
.\analyze_claude_sessions.ps1
```

If you hit an execution policy error:

```powershell
powershell -ExecutionPolicy Bypass -File .\analyze_claude_sessions.ps1
```

### Python

```bash
python analyze_claude_sessions.py
# or
python3 analyze_claude_sessions.py
```

### Bash

```bash
./analyze_claude_sessions.sh
# or
bash analyze_claude_sessions.sh
```

---

## Sample Outputs

### Scanning notice

```
Scanning: C:\Users\alice\AppData\Roaming\Claude\projects
  Cache TTL: 5m  (pricing: CW5m)
```

---

### Section 1 — Prompt Timing

```
════════════════════════════════════════════════════════════════════════════════
  1 · PROMPT TIMING
════════════════════════════════════════════════════════════════════════════════
Session                             Start                  N  Duration      Avg      Med       SD     Min     Max  Project
──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
a1b2c3d4e5f6...jsonl                2026-04-09 14:22:10   18    47.3m    2.6m    1.8m    3.1m    12s    14.2m  my-api
9z8y7x6w5v4u...jsonl                2026-04-08 09:05:33    7    12.1m    2.0m    1.5m    1.4m    22s     5.1m  claude-token-usage
──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  OVERALL  Avg:2.4m  Med:1.7m  SD:2.9m  Min:12s  Max:14.2m
```

---

### Section 2 — Cache Performance

```
════════════════════════════════════════════════════════════════════════════════
  2 · CACHE PERFORMANCE
════════════════════════════════════════════════════════════════════════════════
Session                             Start                Turns  TotalIn  Written     Read  HitAvg%  HitMed%  HitSD%   Saved$  Project
──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
a1b2c3d4e5f6...jsonl                2026-04-09 14:22:10    17   1.8M    312.4K   1.4M    78.4%    82.1%    11.3%  $1.2847  my-api
9z8y7x6w5v4u...jsonl                2026-04-08 09:05:33     6  412.3K    98.1K  287.6K    69.8%    71.4%     8.2%  $0.1923  claude-token-usage
──────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────────
  OVERALL  Turns:23  HitAvg:75.8%  HitMed:79.2%  HitSD:13.1%  Saved:$1.4770
```

---

### Section 3 — Token Consumption by Model

```
════════════════════════════════════════════════════════════════════════════════
  3 · TOKEN CONSUMPTION BY MODEL
════════════════════════════════════════════════════════════════════════════════

  ┌─ Model: sonnet-4-6  (23 turns,  pricing key: claude-sonnet-4-6)
  │  Per-call stats
  │  Metric          Avg     Median     StdDev        Min        Max
  │  ───────────────────────────────────────────────────────────────
  │  Input         78.4K      61.2K      44.7K      8.3K     201.5K
  │  Output         2.1K       1.8K       1.2K      312      5.4K
  │  Total         80.5K      63.0K      45.1K      8.6K     206.9K
  │  Cost$       $0.00741   $0.00612   $0.00398  $0.00089  $0.01823
  │
  │  Per-session totals (for sessions using this model)
  │  Metric          Avg     Median     StdDev        Min        Max
  │  ───────────────────────────────────────────────────────────────
  │  Input          1.1M      1.1M      486.2K    412.3K       1.8M
  │  Output        29.4K     29.4K      17.1K     12.1K      46.7K
  │  Total          1.1M      1.1M      503.3K    424.4K       1.8M
  └─────────────────────────────────────────────────────────────────────────
```

---

### Section 4 — Cost Summary

```
════════════════════════════════════════════════════════════════════════════════
  4 · COST SUMMARY (model-aware)
════════════════════════════════════════════════════════════════════════════════
  Model                Turns  TotalIn   Output  ActualCost$  NoCacheCost$  Savings$  Saved%
  ─────────────────────────────────────────────────────────────────────────────────────────
  sonnet-4-6              23    2.2M    41.5K      $0.1704       $0.6474    $0.4770   73.7%
  ─────────────────────────────────────────────────────────────────────────────────────────
  TOTAL                   23             41.5K      $0.1704       $0.6474    $0.4770   73.7%

  Cache hit rate  Avg:75.8%  Median:79.2%  SD:13.1%

  ✓  Strong cache performance.

  Edit $PricingTable at top of script to update rates.
```
