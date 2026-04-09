# Analyze Claude Code session logs — timing, cache, per-model token stats
# Works on Windows PowerShell 5.1+ and PowerShell 7+
# Run: .\analyze_claude_sessions.ps1

# ── Pricing table (USD per million tokens) ────────────────────────────────────
# Each entry: [BaseInput, CacheWrite5m, CacheWrite1h, CacheRead, Output]
# Key must be a substring of the model string (longest match wins).
$PricingTable = [ordered]@{
    "claude-opus-4-6"   = @(5.00,  6.25,  10.00, 0.50, 25.00)
    "claude-sonnet-4-6" = @(3.00,  3.75,  6.00,  0.30, 15.00)
    "claude-haiku-4-5"  = @(1.00,  1.25,  2.00,  0.10,  5.00)
    "claude-opus-4-5"   = @(5.00,  6.25,  10.00, 0.50, 25.00)
    "claude-sonnet-4-5" = @(3.00,  3.75,  6.00,  0.30, 15.00)
    "claude-opus-4-1"   = @(15.00, 18.75, 30.00, 1.50, 75.00)
    "claude-opus-4"     = @(15.00, 18.75, 30.00, 1.50, 75.00)
    "claude-sonnet-4"   = @(3.00,  3.75,  6.00,  0.30, 15.00)
    "claude-sonnet-3-7" = @(3.00,  3.75,  6.00,  0.30, 15.00)
    "claude-haiku-3-5"  = @(0.80,  1.00,  1.60,  0.08,  4.00)
    "claude-haiku-3"    = @(0.25,  0.30,  0.50,  0.03,  1.25)
    "claude-opus-3"     = @(15.00, 18.75, 30.00, 1.50, 75.00)
    "default"           = @(3.00,  3.75,  6.00,  0.30, 15.00)
}

function Get-Pricing([string]$model) {
    $m = $model.ToLower().Replace("_","-")
    $bestKey = "default"; $bestLen = 0
    foreach ($key in $PricingTable.Keys) {
        if ($key -eq "default") { continue }
        if ($m.Contains($key) -and $key.Length -gt $bestLen) {
            $bestKey = $key; $bestLen = $key.Length
        }
    }
    $p = $PricingTable[$bestKey]
    return @{
        Key    = $bestKey
        Input  = $p[0] / 1e6
        CW5m     = $p[1] / 1e6
        CW1h     = $p[2] / 1e6
        CR     = $p[3] / 1e6
        Output = $p[4] / 1e6
    }
}

function Get-Stats([double[]]$values) {
    if (-not $values -or $values.Count -eq 0) { return $null }
    $n      = $values.Count
    $avg    = ($values | Measure-Object -Average).Average
    $min    = ($values | Measure-Object -Minimum).Minimum
    $max    = ($values | Measure-Object -Maximum).Maximum
    $sorted = $values | Sort-Object
    $mid    = [math]::Floor($n / 2)
    $median = if ($n % 2 -eq 1) { $sorted[$mid] }
              else { ($sorted[$mid-1] + $sorted[$mid]) / 2.0 }
    $stdev  = if ($n -gt 1) {
                  $sumSq = ($values | ForEach-Object { ($_ - $avg)*($_ - $avg) } |
                            Measure-Object -Sum).Sum
                  [math]::Sqrt($sumSq / ($n - 1))
              } else { 0.0 }
    return [PSCustomObject]@{ N=$n; Avg=$avg; Median=$median; StdDev=$stdev; Min=$min; Max=$max }
}

function Format-Secs([double]$s) {
    if ($s -lt 60)   { return "$([math]::Round($s,1))s" }
    if ($s -lt 3600) { return "$([math]::Round($s/60,1))m" }
    return "$([math]::Round($s/3600,2))h"
}

function Format-Tok([double]$n) {
    if ($n -ge 1e6) { return "$([math]::Round($n/1e6,2))M" }
    if ($n -ge 1e3) { return "$([math]::Round($n/1e3,1))K" }
    return "$([math]::Round($n,0))"
}

function Short-Model([string]$model) {
    $m = $model.ToLower()
    foreach ($p in @("claude-","claude_")) { if ($m.StartsWith($p)) { $m = $m.Substring($p.Length) } }
    $parts = $m -split "-"
    $cleaned = $parts | Where-Object { -not ($_.Length -eq 8 -and $_ -match '^\d+$') }
    return $cleaned -join "-"
}

# ── Locate sessions directory ─────────────────────────────────────────────────
$SessionsDir = Join-Path $env:APPDATA "Claude\projects"
if (-not (Test-Path $SessionsDir)) { $SessionsDir = Join-Path $env:USERPROFILE ".claude\projects" }
if (-not (Test-Path $SessionsDir)) { Write-Error "Sessions directory not found."; exit 1 }

Write-Host "`nScanning: $SessionsDir"

# ── Detect cache TTL from settings.json ───────────────────────────────────────
$SettingsPath = Join-Path $env:USERPROFILE ".claude\settings.json"
$CacheTTL = "5m"
if (Test-Path $SettingsPath) {
    try {
        $s = Get-Content $SettingsPath -Raw | ConvertFrom-Json
        if ($s.PSObject.Properties["cache_control"] -and $s.cache_control.PSObject.Properties["ttl"]) {
            $CacheTTL = $s.cache_control.ttl
        }
    } catch {}
}
$CwKey = if ($CacheTTL -eq "1h") { "CW1h" } else { "CW5m" }

$Files = Get-ChildItem -Path $SessionsDir -Recurse -Filter "*.jsonl" | Sort-Object Name
if ($Files.Count -eq 0) { Write-Host "No session files found."; exit 0 }

# ── Parse all files ───────────────────────────────────────────────────────────
$AllGaps     = [System.Collections.Generic.List[double]]::new()
$AllTurns    = [System.Collections.Generic.List[hashtable]]::new()
$TimingRows  = [System.Collections.Generic.List[PSCustomObject]]::new()
$CacheRows   = [System.Collections.Generic.List[PSCustomObject]]::new()

# Per-model accumulators
$ModelTurns     = @{}    # key -> List[hashtable]
$ModelSessInput = @{}    # key -> List[double]  (per-session total input)
$ModelSessOut   = @{}    # key -> List[double]  (per-session total output)

foreach ($file in $Files) {
    $timestamps     = [System.Collections.Generic.List[datetime]]::new()
    $turns          = [System.Collections.Generic.List[hashtable]]::new()
    $firstTimestamp = $null

    $projectName = Split-Path (Split-Path $file.FullName -Parent) -Leaf
    if ($projectName -match 'GitHub-(.+)') { $projectName = $Matches[1] }

    foreach ($line in Get-Content $file.FullName -Encoding UTF8) {
        $line = $line.Trim()
        if (-not $line) { continue }
        try { $e = $line | ConvertFrom-Json -ErrorAction Stop } catch { continue }

        if ($e.type -eq "user" -and $e.timestamp) {
            try {
                $ts = [datetime]::Parse($e.timestamp,
                    [System.Globalization.CultureInfo]::InvariantCulture,
                    [System.Globalization.DateTimeStyles]::RoundtripKind)
                $timestamps.Add($ts)
                if ($null -eq $firstTimestamp) { $firstTimestamp = $ts }
            } catch {}
        }

        if ($e.type -eq "assistant") {
            $msg   = if ($e.PSObject.Properties["message"]) { $e.message } else { $null }
            $usage = if ($msg -and $msg.PSObject.Properties["usage"]) { $msg.usage }
                     elseif ($e.PSObject.Properties["usage"]) { $e.usage }
                     else { $null }
            $model = if ($msg -and $msg.PSObject.Properties["model"]) { $msg.model }
                     elseif ($e.PSObject.Properties["model"]) { $e.model }
                     else { "unknown" }
            if ($usage) {
                $t = @{
                    Model  = $model
                    Input  = [long]($usage.PSObject.Properties["input_tokens"]?.Value ?? 0)
                    Output = [long]($usage.PSObject.Properties["output_tokens"]?.Value ?? 0)
                    CC     = [long]($usage.PSObject.Properties["cache_creation_input_tokens"]?.Value ?? 0)
                    CR     = [long]($usage.PSObject.Properties["cache_read_input_tokens"]?.Value ?? 0)
                }
                $turns.Add($t)
                $AllTurns.Add($t)

                $pk = (Get-Pricing $model).Key
                if (-not $ModelTurns.ContainsKey($pk)) {
                    $ModelTurns[$pk] = [System.Collections.Generic.List[hashtable]]::new()
                }
                $ModelTurns[$pk].Add($t)
            }
        }
    }

    $timestamps = $timestamps | Sort-Object

    # Timing row
    if ($timestamps.Count -ge 2) {
        $gaps = @(for ($i=1; $i -lt $timestamps.Count; $i++) {
            $g = ($timestamps[$i]-$timestamps[$i-1]).TotalSeconds
            if ($g -gt 0) { $g }
        })
        if ($gaps.Count -gt 0) {
            $AllGaps.AddRange([double[]]$gaps)
            $g = Get-Stats ([double[]]$gaps)
            $dur = ($timestamps[-1]-$timestamps[0]).TotalSeconds
            $TimingRows.Add([PSCustomObject]@{
                Session     = $file.Name.Substring(0,[math]::Min(35,$file.Name.Length))
                Start       = if ($firstTimestamp) { $firstTimestamp.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") } else { "" }

                N           = $timestamps.Count
                Duration    = Format-Secs $dur
                Avg         = Format-Secs $g.Avg
                Median      = Format-Secs $g.Median
                StdDev      = Format-Secs $g.StdDev
                Min         = Format-Secs $g.Min
                Max         = Format-Secs $g.Max
                ProjectName = $projectName
            })
        }
    }

    # Cache row
    if ($turns.Count -gt 0) {
        $totIn  = ($turns | ForEach-Object { $_.Input }  | Measure-Object -Sum).Sum
        $totCC  = ($turns | ForEach-Object { $_.CC }     | Measure-Object -Sum).Sum
        $totCR  = ($turns | ForEach-Object { $_.CR }     | Measure-Object -Sum).Sum
        $totOut = ($turns | ForEach-Object { $_.Output } | Measure-Object -Sum).Sum
        $totAll = $totIn + $totCC + $totCR

        $hitRates = @($turns | ForEach-Object {
            $d = $_.Input + $_.CC + $_.CR
            if ($d -gt 0) { $_.CR / $d * 100 }
        })
        $hr = Get-Stats $hitRates

        $actual = ($turns | ForEach-Object {
            $p = Get-Pricing $_.Model
            $_.Input*$p.Input + $_.CC*$p[$CwKey] + $_.CR*$p.CR + $_.Output*$p.Output
        } | Measure-Object -Sum).Sum

        $nc = ($turns | ForEach-Object {
            $p = Get-Pricing $_.Model
            ($_.Input+$_.CC+$_.CR)*$p.Input + $_.Output*$p.Output
        } | Measure-Object -Sum).Sum

        $CacheRows.Add([PSCustomObject]@{
            Session     = $file.Name.Substring(0,[math]::Min(35,$file.Name.Length))
            Start       = if ($firstTimestamp) { $firstTimestamp.ToLocalTime().ToString("yyyy-MM-dd HH:mm:ss") } else { "" }
            Turns       = $turns.Count
            TotalIn     = Format-Tok $totAll
            Written     = Format-Tok $totCC
            Read        = Format-Tok $totCR
            "HitAvg%"   = "$([math]::Round($hr.Avg,1))%"
            "HitMed%"   = "$([math]::Round($hr.Median,1))%"
            "HitSD%"    = "$([math]::Round($hr.StdDev,1))%"
            "Saved`$"   = "`$$([math]::Round($nc-$actual,4))"
            ProjectName = $projectName
        })

        # Accumulate per-model session totals
        $sessModelGroups = $turns | Group-Object { (Get-Pricing $_.Model).Key }
        foreach ($grp in $sessModelGroups) {
            $pk = $grp.Name
            $sIn  = ($grp.Group | ForEach-Object { $_.Input+$_.CC+$_.CR } | Measure-Object -Sum).Sum
            $sOut = ($grp.Group | ForEach-Object { $_.Output }             | Measure-Object -Sum).Sum
            if (-not $ModelSessInput.ContainsKey($pk)) {
                $ModelSessInput[$pk] = [System.Collections.Generic.List[double]]::new()
                $ModelSessOut[$pk]   = [System.Collections.Generic.List[double]]::new()
            }
            $ModelSessInput[$pk].Add($sIn)
            $ModelSessOut[$pk].Add($sOut)
        }
    }
}

# ── Cache TTL notice ─────────────────────────────────────────────────────────
Write-Host ("  Cache TTL: {0}  (pricing: {1})" -f $CacheTTL, $CwKey)

# ── Section 1: Timing ─────────────────────────────────────────────────────────
Write-Host "`n$('═'*80)`n  1 · PROMPT TIMING`n$('═'*80)"
if ($TimingRows.Count -gt 0) {
    $TimingRows | Sort-Object Start -Descending | Format-Table -AutoSize
    $g = Get-Stats ([double[]]$AllGaps)
    Write-Host ("  OVERALL  Avg:{0}  Med:{1}  SD:{2}  Min:{3}  Max:{4}" -f `
        (Format-Secs $g.Avg),(Format-Secs $g.Median),(Format-Secs $g.StdDev),
        (Format-Secs $g.Min),(Format-Secs $g.Max))
}

# ── Section 2: Cache ──────────────────────────────────────────────────────────
Write-Host "`n$('═'*80)`n  2 · CACHE PERFORMANCE`n$('═'*80)"
if ($CacheRows.Count -gt 0) {
    $CacheRows | Sort-Object Start -Descending | Format-Table *

    $allHR = @($AllTurns | ForEach-Object {
        $d = $_.Input+$_.CC+$_.CR; if ($d -gt 0) { $_.CR/$d*100 }
    })
    $hr    = Get-Stats $allHR
    $act   = ($AllTurns | ForEach-Object {
        $p = Get-Pricing $_.Model
        $_.Input*$p.Input + $_.CC*$p[$CwKey] + $_.CR*$p.CR + $_.Output*$p.Output
    } | Measure-Object -Sum).Sum
    $nc    = ($AllTurns | ForEach-Object {
        $p = Get-Pricing $_.Model
        ($_.Input+$_.CC+$_.CR)*$p.Input + $_.Output*$p.Output
    } | Measure-Object -Sum).Sum
    Write-Host ("  OVERALL  Turns:{0}  HitAvg:{1:F1}%  HitMed:{2:F1}%  HitSD:{3:F1}%  Saved:`${4:F4}" -f `
        $AllTurns.Count,$hr.Avg,$hr.Median,$hr.StdDev,($nc-$act))
}

# ── Section 3: Token stats by model ──────────────────────────────────────────
Write-Host "`n$('═'*80)`n  3 · TOKEN CONSUMPTION BY MODEL`n$('═'*80)"

foreach ($pk in ($ModelTurns.Keys | Sort-Object)) {
    $turns = $ModelTurns[$pk]
    $disp  = Short-Model $turns[0].Model

    Write-Host "`n  ┌─ Model: $disp  ($($turns.Count) turns,  pricing key: $pk)"

    # Per-call distributions
    $callInp  = [double[]]($turns | ForEach-Object { $_.Input+$_.CC+$_.CR })
    $callOut  = [double[]]($turns | ForEach-Object { $_.Output })
    $callTot  = [double[]]@(for ($i=0;$i -lt $turns.Count;$i++){$callInp[$i]+$callOut[$i]})
    $callCost = [double[]]($turns | ForEach-Object {
        $p = Get-Pricing $_.Model
        $_.Input*$p.Input + $_.CC*$p[$CwKey] + $_.CR*$p.CR + $_.Output*$p.Output
    })

    $di = Get-Stats $callInp; $do = Get-Stats $callOut
    $dt = Get-Stats $callTot; $dc = Get-Stats $callCost

    Write-Host "  │  Per-call stats"
    Write-Host ("  │  {0,-10} {1,10} {2,10} {3,10} {4,10} {5,10}" -f `
        "Metric","Avg","Median","StdDev","Min","Max")
    Write-Host "  │  $('─'*55)"
    foreach ($row in @(
        @("Input",  $di, $false),
        @("Output", $do, $false),
        @("Total",  $dt, $false),
        @("Cost`$", $dc, $true)
    )) {
        $lbl=$row[0]; $d=$row[1]; $isCost=$row[2]
        if ($isCost) {
            Write-Host ("  │  {0,-10} {1,10} {2,10} {3,10} {4,10} {5,10}" -f `
                $lbl,
                ("`${0:F5}" -f $d.Avg),("`${0:F5}" -f $d.Median),
                ("`${0:F5}" -f $d.StdDev),("`${0:F5}" -f $d.Min),("`${0:F5}" -f $d.Max))
        } else {
            Write-Host ("  │  {0,-10} {1,10} {2,10} {3,10} {4,10} {5,10}" -f `
                $lbl,
                (Format-Tok $d.Avg),(Format-Tok $d.Median),
                (Format-Tok $d.StdDev),(Format-Tok $d.Min),(Format-Tok $d.Max))
        }
    }

    # Per-session distributions
    if ($ModelSessInput.ContainsKey($pk)) {
        $sInp = [double[]]$ModelSessInput[$pk]
        $sOut = [double[]]$ModelSessOut[$pk]
        $sTot = [double[]]@(for ($i=0;$i -lt $sInp.Count;$i++){$sInp[$i]+$sOut[$i]})
        $sCost= [double[]]($ModelSessInput[$pk] | ForEach-Object { $i=$_
            $o=$ModelSessOut[$pk][[array]::IndexOf([double[]]$ModelSessInput[$pk],$i)]
            $p=Get-Pricing $turns[0].Model
            $i*$p.Input + $o*$p.Output
        })
        $dsi=Get-Stats $sInp; $dso=Get-Stats $sOut
        $dst=Get-Stats $sTot; $dsc=Get-Stats $sCost

        Write-Host "  │"
        Write-Host "  │  Per-session totals (for sessions using this model)"
        Write-Host ("  │  {0,-10} {1,10} {2,10} {3,10} {4,10} {5,10}" -f `
            "Metric","Avg","Median","StdDev","Min","Max")
        Write-Host "  │  $('─'*55)"
        foreach ($row in @(
            @("Input",  $dsi, $false),
            @("Output", $dso, $false),
            @("Total",  $dst, $false)
        )) {
            $lbl=$row[0]; $d=$row[1]
            Write-Host ("  │  {0,-10} {1,10} {2,10} {3,10} {4,10} {5,10}" -f `
                $lbl,
                (Format-Tok $d.Avg),(Format-Tok $d.Median),
                (Format-Tok $d.StdDev),(Format-Tok $d.Min),(Format-Tok $d.Max))
        }
    }
    Write-Host "  └$('─'*65)"
}

# ── Section 4: Cost summary ───────────────────────────────────────────────────
Write-Host "`n$('═'*80)`n  4 · COST SUMMARY (model-aware)`n$('═'*80)"

$CostRows = foreach ($pk in ($ModelTurns.Keys | Sort-Object)) {
    $turns = $ModelTurns[$pk]
    $p     = Get-Pricing $turns[0].Model
    $inp   = ($turns | ForEach-Object { $_.Input }  | Measure-Object -Sum).Sum
    $cc    = ($turns | ForEach-Object { $_.CC }     | Measure-Object -Sum).Sum
    $cr    = ($turns | ForEach-Object { $_.CR }     | Measure-Object -Sum).Sum
    $outp  = ($turns | ForEach-Object { $_.Output } | Measure-Object -Sum).Sum
    $totIn = $inp+$cc+$cr
    $act   = $inp*$p.Input + $cc*$p[$CwKey] + $cr*$p.CR + $outp*$p.Output
    $nc2   = $totIn*$p.Input + $outp*$p.Output
    $sav   = $nc2 - $act
    $pct   = if ($nc2 -gt 0) { $sav/$nc2*100 } else { 0 }
    [PSCustomObject]@{
        Model       = Short-Model $turns[0].Model
        Turns       = $turns.Count
        TotalIn     = Format-Tok $totIn
        Output      = Format-Tok $outp
        "ActualCost`$" = "`$$([math]::Round($act,4))"
        "NoCost`$"     = "`$$([math]::Round($nc2,4))"
        "Savings`$"    = "`$$([math]::Round($sav,4))"
        "Saved%"       = "$([math]::Round($pct,1))%"
    }
}
$CostRows | Format-Table -AutoSize

$grandAct = ($AllTurns | ForEach-Object {
    $p=Get-Pricing $_.Model
    $_.Input*$p.Input+$_.CC*$p[$CwKey]+$_.CR*$p.CR+$_.Output*$p.Output
} | Measure-Object -Sum).Sum

$grandNC = ($AllTurns | ForEach-Object {
    $p=Get-Pricing $_.Model
    ($_.Input+$_.CC+$_.CR)*$p.Input+$_.Output*$p.Output
} | Measure-Object -Sum).Sum

$grandSav = $grandNC - $grandAct
$grandPct = if ($grandNC -gt 0) { $grandSav/$grandNC*100 } else { 0 }

Write-Host ("  TOTAL  Turns:{0}  Actual:`${1:F4}  NoCache:`${2:F4}  Saved:`${3:F4} ({4:F1}%)" -f `
    $AllTurns.Count, $grandAct, $grandNC, $grandSav, $grandPct)

$overallHR = @($AllTurns | ForEach-Object {
    $d=$_.Input+$_.CC+$_.CR; if ($d -gt 0){$_.CR/$d*100}
})
$hr = Get-Stats $overallHR
Write-Host "`n  Cache hit rate  Avg:$([math]::Round($hr.Avg,1))%  Median:$([math]::Round($hr.Median,1))%  SD:$([math]::Round($hr.StdDev,1))%`n"

if     ($hr.Avg -ge 80) { Write-Host "  ✓  Strong cache performance." }
elseif ($hr.Avg -ge 50) { Write-Host "  ~  Moderate. Keep CLAUDE.md stable; avoid mid-session tool changes." }
else                     { Write-Host "  ⚠  Low hit rate. Check prompt gaps >5 min or cache invalidation." }

Write-Host "`n  Edit `$PricingTable at top of script to update rates.`n"
