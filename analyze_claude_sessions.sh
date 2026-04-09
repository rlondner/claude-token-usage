#!/usr/bin/env bash
# Analyze Claude Code session logs — timing, cache, per-model token stats
# Requires: jq, bc, gawk (brew install jq gawk on macOS)

set -euo pipefail

SESSIONS_DIR="${HOME}/.claude/projects"
[[ -d "$SESSIONS_DIR" ]] || { echo "Sessions dir not found: $SESSIONS_DIR"; exit 1; }
command -v jq   &>/dev/null || { echo "Install jq:   brew install jq"; exit 1; }
command -v bc   &>/dev/null || { echo "Install bc:   brew install bc"; exit 1; }
AWK=awk; command -v gawk &>/dev/null && AWK=gawk

echo ""
echo "Scanning: $SESSIONS_DIR"

# ── Detect cache TTL from ~/.claude/settings.json ─────────────────────────────
CACHE_TTL="5m"
SETTINGS_FILE="${HOME}/.claude/settings.json"
if [[ -f "$SETTINGS_FILE" ]]; then
    ttl_val=$(jq -r '.cache_control.ttl // empty' "$SETTINGS_FILE" 2>/dev/null || true)
    [[ -n "$ttl_val" ]] && CACHE_TTL="$ttl_val"
fi
CW_KEY="cw5m"; [[ "$CACHE_TTL" == "1h" ]] && CW_KEY="cw1h"
echo "  Cache TTL: ${CACHE_TTL}  (pricing: ${CW_KEY/cw/CW})"

# ── Model pricing table (per million tokens) ───────────────────────────────────
# Keys must match a substring of the model string (longest match wins).
declare -A PRICING_INPUT PRICING_CW5M PRICING_CW1H PRICING_CR PRICING_OUT
PRICING_INPUT=(
    [claude-opus-4-6]=5.00   [claude-sonnet-4-6]=3.00  [claude-haiku-4-5]=1.00
    [claude-opus-4-5]=5.00   [claude-sonnet-4-5]=3.00
    [claude-opus-4-1]=15.00  [claude-opus-4]=15.00
    [claude-sonnet-4]=3.00   [claude-sonnet-3-7]=3.00
    [claude-haiku-3-5]=0.80  [claude-haiku-3]=0.25
    [claude-opus-3]=15.00    [default]=3.00
)
PRICING_CW5M=(
    [claude-opus-4-6]=6.25   [claude-sonnet-4-6]=3.75  [claude-haiku-4-5]=1.25
    [claude-opus-4-5]=6.25   [claude-sonnet-4-5]=3.75
    [claude-opus-4-1]=18.75  [claude-opus-4]=18.75
    [claude-sonnet-4]=3.75   [claude-sonnet-3-7]=3.75
    [claude-haiku-3-5]=1.00  [claude-haiku-3]=0.30
    [claude-opus-3]=18.75    [default]=3.75
)
PRICING_CW1H=(
    [claude-opus-4-6]=10.00  [claude-sonnet-4-6]=6.00  [claude-haiku-4-5]=2.00
    [claude-opus-4-5]=10.00  [claude-sonnet-4-5]=6.00
    [claude-opus-4-1]=30.00  [claude-opus-4]=30.00
    [claude-sonnet-4]=6.00   [claude-sonnet-3-7]=6.00
    [claude-haiku-3-5]=1.60  [claude-haiku-3]=0.50
    [claude-opus-3]=30.00    [default]=6.00
)
PRICING_CR=(
    [claude-opus-4-6]=0.50   [claude-sonnet-4-6]=0.30  [claude-haiku-4-5]=0.10
    [claude-opus-4-5]=0.50   [claude-sonnet-4-5]=0.30
    [claude-opus-4-1]=1.50   [claude-opus-4]=1.50
    [claude-sonnet-4]=0.30   [claude-sonnet-3-7]=0.30
    [claude-haiku-3-5]=0.08  [claude-haiku-3]=0.03
    [claude-opus-3]=1.50     [default]=0.30
)
PRICING_OUT=(
    [claude-opus-4-6]=25.00  [claude-sonnet-4-6]=15.00 [claude-haiku-4-5]=5.00
    [claude-opus-4-5]=25.00  [claude-sonnet-4-5]=15.00
    [claude-opus-4-1]=75.00  [claude-opus-4]=75.00
    [claude-sonnet-4]=15.00  [claude-sonnet-3-7]=15.00
    [claude-haiku-3-5]=4.00  [claude-haiku-3]=1.25
    [claude-opus-3]=75.00    [default]=15.00
)

get_pricing_key() {
    local model="${1,,}"
    model="${model//_/-}"
    local best_key="default" best_len=0
    for key in "${!PRICING_INPUT[@]}"; do
        [[ "$key" == "default" ]] && continue
        if [[ "$model" == *"$key"* ]] && (( ${#key} > best_len )); then
            best_key="$key"; best_len=${#key}
        fi
    done
    echo "$best_key"
}

get_cw_price() {
    local pkey="$1"
    if [[ "$CW_KEY" == "cw1h" ]]; then
        echo "${PRICING_CW1H[$pkey]:-6.00}"
    else
        echo "${PRICING_CW5M[$pkey]:-3.75}"
    fi
}

fmt_sec() {
    local s="${1%.*}"; s="${s:-0}"
    (( s < 60   )) && { echo "${s}s"; return; }
    (( s < 3600 )) && { printf "%dm%ds" $((s/60)) $((s%60)); return; }
    printf "%dh%dm" $((s/3600)) $(((s%3600)/60))
}

fmt_tok() {
    local n="${1%.*}"; n="${n:-0}"
    (( n >= 1000000 )) && { printf "%.2fM" "$(echo "scale=2;$n/1000000"|bc)"; return; }
    (( n >= 1000    )) && { printf "%.1fK" "$(echo "scale=1;$n/1000"|bc)"; return; }
    echo "$n"
}

to_epoch() {
    local ts="${1//Z/+00:00}"
    if command -v gdate &>/dev/null; then gdate -d "$ts" +%s 2>/dev/null
    elif date -d "$ts" +%s 2>/dev/null; then :
    else date -jf "%Y-%m-%dT%H:%M:%S%z" "$ts" +%s 2>/dev/null
    fi
}

# dist: reads space-separated numbers, prints avg median stdev min max (space-sep)
dist() {
    echo "$1" | tr ' ' '\n' | grep -v '^$' | sort -n | $AWK '
    {a[NR]=$1; s+=$1; s2+=$1*$1; n++}
    END {
        if (n==0){print "0 0 0 0 0"; exit}
        avg=s/n
        mid=int((n+1)/2)
        med=(n%2==1) ? a[mid] : (a[n/2]+a[n/2+1])/2
        sd=(n>1) ? sqrt((s2-n*avg*avg)/(n-1)) : 0
        printf "%.2f %.2f %.2f %.2f %.2f\n", avg, med, sd, a[1], a[n]
    }'
}

proj_name() {
    local dir
    dir=$(basename "$(dirname "$1")")
    if [[ "$dir" =~ GitHub-(.+) ]]; then echo "${BASH_REMATCH[1]}"; else echo "$dir"; fi
}

mapfile -t ALL_FILES < <(find "$SESSIONS_DIR" -name "*.jsonl" | sort)
[[ ${#ALL_FILES[@]} -eq 0 ]] && { echo "No session files found."; exit 0; }

# ── Pre-scan: collect first user timestamp per file, then sort newest-first ───
declare -A FILE_FIRST_TS FILE_FIRST_EPOCH
for filepath in "${ALL_FILES[@]}"; do
    first_ts=$(jq -r 'select(.type=="user") | .timestamp // empty' "$filepath" 2>/dev/null \
               | sort | head -1)
    FILE_FIRST_TS["$filepath"]="${first_ts:-}"
    if [[ -n "$first_ts" ]]; then
        ep=$(to_epoch "$first_ts" 2>/dev/null || echo 0)
        FILE_FIRST_EPOCH["$filepath"]="${ep:-0}"
    else
        FILE_FIRST_EPOCH["$filepath"]=0
    fi
done

mapfile -t FILES < <(
    for f in "${ALL_FILES[@]}"; do
        printf '%s %s\n' "${FILE_FIRST_EPOCH[$f]:-0}" "$f"
    done | sort -rn | awk '{print $2}'
)

# ── Accumulation arrays ───────────────────────────────────────────────────────
ALL_GAPS_STR=""
declare -A MODEL_INP MODEL_CC MODEL_CR MODEL_OUT MODEL_TURNS
declare -A MODEL_INP_VALS MODEL_OUT_VALS MODEL_SESS_INP MODEL_SESS_OUT
ALL_HR_STR=""

# Storage for rendered rows (printed after collection)
TIMING_ROWS=()   # each element: one formatted line
CACHE_ROWS=()

# ── Single pass: collect timing + cache + model data ─────────────────────────
for filepath in "${FILES[@]}"; do
    fname=$(basename "$filepath")
    pname=$(proj_name "$filepath")

    # First timestamp → display string in local time
    first_ts="${FILE_FIRST_TS[$filepath]:-}"
    if [[ -n "$first_ts" ]]; then
        if command -v gdate &>/dev/null; then
            start_display=$(gdate -d "$first_ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
        else
            start_display=$(date -d "$first_ts" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || \
                            date -jf "%Y-%m-%dT%H:%M:%S%z" "${first_ts//Z/+0000}" '+%Y-%m-%d %H:%M:%S' 2>/dev/null || echo "")
        fi
    else
        start_display=""
    fi

    # ── Timing data ──────────────────────────────────────────────────────────
    mapfile -t TS_RAW < <(
        jq -r 'select(.type=="user") | .timestamp // empty' "$filepath" 2>/dev/null | sort
    )
    cnt=${#TS_RAW[@]}
    if (( cnt >= 2 )); then
        EPOCHS=()
        for t in "${TS_RAW[@]}"; do
            e=$(to_epoch "$t" 2>/dev/null) && EPOCHS+=("$e")
        done
        if (( ${#EPOCHS[@]} >= 2 )); then
            GAPS_STR=""
            prev=${EPOCHS[0]}
            for (( i=1; i<${#EPOCHS[@]}; i++ )); do
                gap=$(( EPOCHS[i]-prev ))
                (( gap>0 )) && GAPS_STR+=" $gap"
                prev=${EPOCHS[i]}
            done
            if [[ -n "$GAPS_STR" ]]; then
                ALL_GAPS_STR+="$GAPS_STR"
                duration=$(( EPOCHS[-1]-EPOCHS[0] ))
                read -r avg med sd mn mx <<< "$(dist "$GAPS_STR")"
                TIMING_ROWS+=("$(printf "%-35s %-20s %4d %9s %8s %8s %8s %7s %7s  %s" \
                    "${fname:0:34}" "$start_display" "$cnt" "$(fmt_sec $duration)" \
                    "$(fmt_sec ${avg%.*})" "$(fmt_sec ${med%.*})" \
                    "$(fmt_sec ${sd%.*})"  "$(fmt_sec ${mn%.*})" "$(fmt_sec ${mx%.*})" \
                    "$pname")")
            fi
        fi
    fi

    # ── Usage / cache data ───────────────────────────────────────────────────
    mapfile -t USAGE < <(
        jq -r 'select(.type=="assistant") |
            { m: (.message.model // .model // "unknown"),
              u: (.message.usage // .usage // {}) } |
            [ .m,
              (.u.input_tokens // 0),
              (.u.output_tokens // 0),
              (.u.cache_creation_input_tokens // 0),
              (.u.cache_read_input_tokens // 0) ] | @tsv' \
        "$filepath" 2>/dev/null
    )
    [[ ${#USAGE[@]} -eq 0 ]] && continue

    # Snapshot model totals before processing this file (for per-session delta)
    declare -A _SNAP_INP _SNAP_CC _SNAP_CR _SNAP_OUT
    for pkey in "${!MODEL_TURNS[@]}"; do
        _SNAP_INP[$pkey]=${MODEL_INP[$pkey]:-0}
        _SNAP_CC[$pkey]=${MODEL_CC[$pkey]:-0}
        _SNAP_CR[$pkey]=${MODEL_CR[$pkey]:-0}
        _SNAP_OUT[$pkey]=${MODEL_OUT[$pkey]:-0}
    done

    sess_in=0; sess_cc=0; sess_cr=0; sess_out=0
    sess_actual=0; sess_nc=0; sess_hr_str=""
    turns=0
    declare -A FILE_MODEL_KEYS  # track which model keys appeared in this file

    for row in "${USAGE[@]}"; do
        IFS=$'\t' read -r model inp out cc cr <<< "$row"
        inp=${inp:-0}; out=${out:-0}; cc=${cc:-0}; cr=${cr:-0}
        pkey=$(get_pricing_key "$model")
        p_in=${PRICING_INPUT[$pkey]:-3.00}
        p_cw=$(get_cw_price "$pkey")
        p_cr=${PRICING_CR[$pkey]:-0.30}
        p_out=${PRICING_OUT[$pkey]:-15.00}

        total_in=$(( inp+cc+cr ))
        sess_in=$(( sess_in+inp )); sess_cc=$(( sess_cc+cc ))
        sess_cr=$(( sess_cr+cr )); sess_out=$(( sess_out+out ))

        actual=$(echo "scale=8; ($inp*$p_in + $cc*$p_cw + $cr*$p_cr + $out*$p_out)/1000000" | bc)
        nc=$(echo     "scale=8; ($total_in*$p_in + $out*$p_out)/1000000" | bc)
        sess_actual=$(echo "scale=8; $sess_actual+$actual" | bc)
        sess_nc=$(echo     "scale=8; $sess_nc+$nc"         | bc)

        (( total_in>0 )) && sess_hr_str+=" $(echo "scale=2; $cr*100/$total_in" | bc)"
        ALL_HR_STR+=" $(echo "scale=2; $cr*100/$(( total_in>0?total_in:1 ))" | bc)"

        MODEL_TURNS[$pkey]=$(( ${MODEL_TURNS[$pkey]:-0}+1 ))
        MODEL_INP[$pkey]=$(( ${MODEL_INP[$pkey]:-0}+inp ))
        MODEL_CC[$pkey]=$(( ${MODEL_CC[$pkey]:-0}+cc ))
        MODEL_CR[$pkey]=$(( ${MODEL_CR[$pkey]:-0}+cr ))
        MODEL_OUT[$pkey]=$(( ${MODEL_OUT[$pkey]:-0}+out ))
        MODEL_INP_VALS[$pkey]+=" $total_in"
        MODEL_OUT_VALS[$pkey]+=" $out"
        FILE_MODEL_KEYS[$pkey]=1

        (( turns++ ))
    done

    (( turns==0 )) && { unset FILE_MODEL_KEYS; continue; }

    # Per-session delta per model (for section 3 per-session stats)
    for pkey in "${!FILE_MODEL_KEYS[@]}"; do
        snap_in=${_SNAP_INP[$pkey]:-0}
        snap_cc=${_SNAP_CC[$pkey]:-0}
        snap_cr=${_SNAP_CR[$pkey]:-0}
        snap_out=${_SNAP_OUT[$pkey]:-0}
        delta_inp=$(( ${MODEL_INP[$pkey]:-0}-snap_in + ${MODEL_CC[$pkey]:-0}-snap_cc + ${MODEL_CR[$pkey]:-0}-snap_cr ))
        delta_out=$(( ${MODEL_OUT[$pkey]:-0}-snap_out ))
        MODEL_SESS_INP[$pkey]+=" $delta_inp"
        MODEL_SESS_OUT[$pkey]+=" $delta_out"
    done
    unset FILE_MODEL_KEYS _SNAP_INP _SNAP_CC _SNAP_CR _SNAP_OUT

    total_all=$(( sess_in+sess_cc+sess_cr ))
    saved=$(echo "scale=6; $sess_nc-$sess_actual" | bc)
    if [[ -n "$sess_hr_str" ]]; then
        read -r hr_avg hr_med hr_sd _ _ <<< "$(dist "$sess_hr_str")"
    else
        hr_avg=0; hr_med=0; hr_sd=0
    fi

    CACHE_ROWS+=("$(printf "%-35s %-20s %5d %8s %8s %8s %6.1f%% %6.1f%% %5.1f%% %9.4f  %s" \
        "${fname:0:34}" "$start_display" "$turns" \
        "$(fmt_tok $total_all)" "$(fmt_tok $sess_cc)" "$(fmt_tok $sess_cr)" \
        "$hr_avg" "$hr_med" "$hr_sd" "$saved" "$pname")")

    TOTAL_TURNS_ALL=$(( ${TOTAL_TURNS_ALL:-0}+turns ))
    GRAND_ACTUAL=$(echo "scale=8; ${GRAND_ACTUAL:-0}+$sess_actual" | bc)
    GRAND_NC=$(echo     "scale=8; ${GRAND_NC:-0}+$sess_nc"         | bc)
done

# ════════════════════════════════════════════════════════════════════════════════
echo ""
echo "════════════════════════════════════════════════════════════════════════════════"
echo "  1 · PROMPT TIMING"
echo "════════════════════════════════════════════════════════════════════════════════"
printf "%-35s %-20s %4s %9s %8s %8s %8s %7s %7s  %s\n" \
    "Session" "Start" "N" "Duration" "Avg" "Med" "SD" "Min" "Max" "Project"
printf '─%.0s' {1..110}; echo ""

for row in "${TIMING_ROWS[@]}"; do echo "$row"; done

if [[ -n "$ALL_GAPS_STR" ]]; then
    read -r avg med sd mn mx <<< "$(dist "$ALL_GAPS_STR")"
    printf '─%.0s' {1..110}; echo ""
    printf "  OVERALL  Avg:%s  Med:%s  SD:%s  Min:%s  Max:%s\n" \
        "$(fmt_sec ${avg%.*})" "$(fmt_sec ${med%.*})" \
        "$(fmt_sec ${sd%.*})"  "$(fmt_sec ${mn%.*})" "$(fmt_sec ${mx%.*})"
fi

# ════════════════════════════════════════════════════════════════════════════════
echo ""
echo "════════════════════════════════════════════════════════════════════════════════"
echo "  2 · CACHE PERFORMANCE"
echo "════════════════════════════════════════════════════════════════════════════════"
printf "%-35s %-20s %5s %8s %8s %8s %7s %7s %6s %9s  %s\n" \
    "Session" "Start" "Turns" "TotalIn" "Written" "Read" "HitAvg%" "HitMed%" "HitSD%" "Saved\$" "Project"
printf '─%.0s' {1..120}; echo ""

for row in "${CACHE_ROWS[@]}"; do echo "$row"; done

TOTAL_TURNS_ALL=${TOTAL_TURNS_ALL:-0}
if (( TOTAL_TURNS_ALL > 0 )); then
    grand_saved=$(echo "scale=6; ${GRAND_NC:-0}-${GRAND_ACTUAL:-0}" | bc)
    if [[ -n "$ALL_HR_STR" ]]; then
        read -r hr_avg hr_med hr_sd _ _ <<< "$(dist "$ALL_HR_STR")"
    else
        hr_avg=0; hr_med=0; hr_sd=0
    fi
    printf '─%.0s' {1..120}; echo ""
    printf "  OVERALL  Turns:%d  HitAvg:%.1f%%  HitMed:%.1f%%  HitSD:%.1f%%  Saved:\$%.4f\n" \
        "$TOTAL_TURNS_ALL" "$hr_avg" "$hr_med" "$hr_sd" "$grand_saved"
fi

# ════════════════════════════════════════════════════════════════════════════════
echo ""
echo "════════════════════════════════════════════════════════════════════════════════"
echo "  3 · TOKEN CONSUMPTION BY MODEL"
echo "════════════════════════════════════════════════════════════════════════════════"

for pkey in $(echo "${!MODEL_TURNS[@]}" | tr ' ' '\n' | sort); do
    turns=${MODEL_TURNS[$pkey]}
    echo ""
    echo "  ┌─ Model: $pkey  ($turns turns,  pricing key: $pkey)"

    # Per-call stats
    read -r i_avg i_med i_sd i_mn i_mx <<< "$(dist "${MODEL_INP_VALS[$pkey]}")"
    read -r o_avg o_med o_sd o_mn o_mx <<< "$(dist "${MODEL_OUT_VALS[$pkey]}")"

    tot_str=""
    inp_arr=(${MODEL_INP_VALS[$pkey]}); out_arr=(${MODEL_OUT_VALS[$pkey]})
    for (( i=0;i<${#inp_arr[@]};i++ )); do
        tot_str+=" $(( inp_arr[i]+out_arr[i] ))"
    done
    read -r t_avg t_med t_sd t_mn t_mx <<< "$(dist "$tot_str")"

    p_in=${PRICING_INPUT[$pkey]:-3.00}
    p_cw=$(get_cw_price "$pkey")
    p_cr=${PRICING_CR[$pkey]:-0.30}
    p_out=${PRICING_OUT[$pkey]:-15.00}

    # Per-call cost
    cost_str=""
    for (( i=0;i<${#inp_arr[@]};i++ )); do
        # inp_arr[i] = total_in (inp+cc+cr combined), so approximate cost as input*rate
        # actual per-call cost needs separate inp/cc/cr — use total_in * avg blend
        # For simplicity use total_in * p_in + out * p_out (no-cache approximation shown)
        c=$(echo "scale=8; ${inp_arr[i]}*$p_in/1000000 + ${out_arr[i]}*$p_out/1000000" | bc)
        cost_str+=" $c"
    done
    read -r c_avg c_med c_sd c_mn c_mx <<< "$(dist "$cost_str")"

    echo "  │  Per-call stats"
    printf "  │  %-10s %10s %10s %10s %10s %10s\n" "Metric" "Avg" "Median" "StdDev" "Min" "Max"
    printf "  │  %-10s\n" "$(printf '─%.0s' {1..55})"
    printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
        "Input"  "$(fmt_tok ${i_avg%.*})" "$(fmt_tok ${i_med%.*})" "$(fmt_tok ${i_sd%.*})" "$(fmt_tok ${i_mn%.*})" "$(fmt_tok ${i_mx%.*})"
    printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
        "Output" "$(fmt_tok ${o_avg%.*})" "$(fmt_tok ${o_med%.*})" "$(fmt_tok ${o_sd%.*})" "$(fmt_tok ${o_mn%.*})" "$(fmt_tok ${o_mx%.*})"
    printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
        "Total"  "$(fmt_tok ${t_avg%.*})" "$(fmt_tok ${t_med%.*})" "$(fmt_tok ${t_sd%.*})" "$(fmt_tok ${t_mn%.*})" "$(fmt_tok ${t_mx%.*})"
    printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
        "Cost\$"  "\$${c_avg}" "\$${c_med}" "\$${c_sd}" "\$${c_mn}" "\$${c_mx}"

    # Per-session stats
    if [[ -n "${MODEL_SESS_INP[$pkey]:-}" ]]; then
        read -r si_avg si_med si_sd si_mn si_mx <<< "$(dist "${MODEL_SESS_INP[$pkey]}")"
        read -r so_avg so_med so_sd so_mn so_mx <<< "$(dist "${MODEL_SESS_OUT[$pkey]}")"

        st_str=""
        si_arr=(${MODEL_SESS_INP[$pkey]}); so_arr=(${MODEL_SESS_OUT[$pkey]})
        for (( i=0;i<${#si_arr[@]};i++ )); do
            st_str+=" $(( si_arr[i]+so_arr[i] ))"
        done
        read -r st_avg st_med st_sd st_mn st_mx <<< "$(dist "$st_str")"

        echo "  │"
        echo "  │  Per-session totals (for sessions using this model)"
        printf "  │  %-10s %10s %10s %10s %10s %10s\n" "Metric" "Avg" "Median" "StdDev" "Min" "Max"
        printf "  │  %-10s\n" "$(printf '─%.0s' {1..55})"
        printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
            "Input"  "$(fmt_tok ${si_avg%.*})" "$(fmt_tok ${si_med%.*})" "$(fmt_tok ${si_sd%.*})" "$(fmt_tok ${si_mn%.*})" "$(fmt_tok ${si_mx%.*})"
        printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
            "Output" "$(fmt_tok ${so_avg%.*})" "$(fmt_tok ${so_med%.*})" "$(fmt_tok ${so_sd%.*})" "$(fmt_tok ${so_mn%.*})" "$(fmt_tok ${so_mx%.*})"
        printf "  │  %-10s %10s %10s %10s %10s %10s\n" \
            "Total"  "$(fmt_tok ${st_avg%.*})" "$(fmt_tok ${st_med%.*})" "$(fmt_tok ${st_sd%.*})" "$(fmt_tok ${st_mn%.*})" "$(fmt_tok ${st_mx%.*})"
    fi

    echo "  └$(printf '─%.0s' {1..65})"
done

# ════════════════════════════════════════════════════════════════════════════════
echo ""
echo "════════════════════════════════════════════════════════════════════════════════"
echo "  4 · COST SUMMARY (model-aware)"
echo "════════════════════════════════════════════════════════════════════════════════"
printf "  %-20s %5s %8s %8s %12s %13s %9s %7s\n" \
    "Model" "Turns" "TotalIn" "Output" "ActualCost\$" "NoCacheCost\$" "Savings\$" "Saved%"
printf '  %.0s─' {1..95}; echo ""

grand_actual=0; grand_nc=0
for pkey in $(echo "${!MODEL_TURNS[@]}" | tr ' ' '\n' | sort); do
    turns=${MODEL_TURNS[$pkey]}
    total_in=$(( ${MODEL_INP[$pkey]:-0}+${MODEL_CC[$pkey]:-0}+${MODEL_CR[$pkey]:-0} ))
    outp=${MODEL_OUT[$pkey]:-0}
    p_in=${PRICING_INPUT[$pkey]:-3.00}
    p_cw=$(get_cw_price "$pkey")
    p_cr_val=${PRICING_CR[$pkey]:-0.30}
    p_out=${PRICING_OUT[$pkey]:-15.00}

    actual=$(echo  "scale=6; (${MODEL_INP[$pkey]:-0}*$p_in + ${MODEL_CC[$pkey]:-0}*$p_cw + ${MODEL_CR[$pkey]:-0}*$p_cr_val + $outp*$p_out)/1000000" | bc)
    nc=$(echo      "scale=6; ($total_in*$p_in + $outp*$p_out)/1000000" | bc)
    saved=$(echo   "scale=6; $nc-$actual" | bc)
    pct=$(echo     "scale=1; if($nc>0) $saved*100/$nc else 0" | bc)

    grand_actual=$(echo "scale=6; $grand_actual+$actual" | bc)
    grand_nc=$(echo     "scale=6; $grand_nc+$nc"         | bc)

    printf "  %-20s %5d %8s %8s %12.4f %13.4f %9.4f %6.1f%%\n" \
        "$pkey" "$turns" "$(fmt_tok $total_in)" "$(fmt_tok $outp)" \
        "$actual" "$nc" "$saved" "$pct"
done

grand_saved=$(echo "scale=6; $grand_nc-$grand_actual" | bc)
grand_pct=$(echo   "scale=1; if($grand_nc>0) $grand_saved*100/$grand_nc else 0" | bc)
printf '  %.0s─' {1..95}; echo ""
printf "  %-20s %5d %8s %8s %12.4f %13.4f %9.4f %6.1f%%\n" \
    "TOTAL" "${TOTAL_TURNS_ALL:-0}" "" "" "$grand_actual" "$grand_nc" "$grand_saved" "$grand_pct"

echo ""
if [[ -n "$ALL_HR_STR" ]]; then
    read -r hr_avg hr_med hr_sd _ _ <<< "$(dist "$ALL_HR_STR")"
    printf "  Cache hit rate  Avg:%.1f%%  Median:%.1f%%  SD:%.1f%%\n\n" "$hr_avg" "$hr_med" "$hr_sd"
    hr_int=${hr_avg%.*}
    if   (( hr_int >= 80 )); then echo "  ✓  Strong cache performance."
    elif (( hr_int >= 50 )); then echo "  ~  Moderate. Keep CLAUDE.md stable; avoid mid-session tool changes."
    else                          echo "  ⚠  Low hit rate. Check prompt gaps >5 min or cache invalidation."
    fi
fi
echo ""
echo "  Pricing tables at top of script — edit to update model rates."
echo ""
