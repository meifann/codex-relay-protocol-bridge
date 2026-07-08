#requires -version 5
# ===================================================================
#  Codex <-> relay proxy launcher (interactive, tool-aware, parallel)
#  - First run asks for relay base URL, saved to a local config file.
#  - API key is read from env var RELAY_API_KEY (never written to disk);
#    if missing you can enter it (hidden input) for the session.
#  - Main menu lets you change relay / key / params before launching.
#  - Tests all models concurrently, each probe sends a tool definition
#    to detect tool-incompatible backends Codex cannot use.
# ===================================================================

$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8
$ErrorActionPreference = 'Stop'

$ConfPath = Join-Path $env:USERPROFILE '.codex-proxy.conf'

# ---------- config file (key=value, non-secret only) ----------
function Load-Conf {
    $c = @{ BASE_URL=''; PORT='8787'; ROUNDS='3'; TIMEOUT='20'; CONCURRENCY='6' }
    if (Test-Path $ConfPath) {
        foreach ($line in Get-Content $ConfPath) {
            if ($line -match '^\s*([^=#]+?)\s*=\s*(.*)$') { $c[$matches[1].Trim()] = $matches[2].Trim() }
        }
    }
    return $c
}
function Save-Conf($c) {
    $lines = foreach ($k in 'BASE_URL','PORT','ROUNDS','TIMEOUT','CONCURRENCY') { "$k=$($c[$k])" }
    [IO.File]::WriteAllText($ConfPath, ($lines -join "`r`n") + "`r`n", (New-Object Text.UTF8Encoding($false)))
}

# ---------- input helpers with validation ----------
function Normalize-BaseUrl($u) {
    if (-not $u) { return $null }
    $u = $u.Trim().TrimEnd('/')
    if ($u -notmatch '^https?://') { return $null }
    if ($u -notmatch '/v\d+$') { $u = $u + '/v1' }   # auto-append /v1 if missing
    return $u
}
function Read-BaseUrl {
    while ($true) {
        $raw = Read-Host 'Relay base URL (e.g. https://api.example.com/v1)'
        $u = Normalize-BaseUrl $raw
        if ($u) { Write-Host ("  -> using: $u") -ForegroundColor DarkGray; return $u }
        Write-Host '  Invalid URL. Must start with http(s)://' -ForegroundColor Red
    }
}
function Read-SecretKey {
    $sec = Read-Host 'API key (input hidden)' -AsSecureString
    $bstr = [Runtime.InteropServices.Marshal]::SecureStringToBSTR($sec)
    try { return [Runtime.InteropServices.Marshal]::PtrToStringBSTR($bstr) }
    finally { [Runtime.InteropServices.Marshal]::ZeroFreeBSTR($bstr) }
}
function Read-IntSetting($prompt, $current) {
    $v = Read-Host ("$prompt [$current]")
    if ([string]::IsNullOrWhiteSpace($v)) { return $current }
    $n = 0
    if ([int]::TryParse($v, [ref]$n) -and $n -gt 0) { return "$n" }
    Write-Host '  Invalid number, keeping current.' -ForegroundColor Red
    return $current
}

# ---------- connectivity precheck (validates url + key together) ----------
function Test-Relay($base, $key) {
    try {
        $h = @{ Authorization = 'Bearer ' + $key }
        $r = Invoke-RestMethod -Uri ($base + '/models') -Headers $h -TimeoutSec 20
        $ids = @($r.data | Where-Object { $_.supported_endpoint_types -contains 'openai' -and $_.id -notmatch 'Embedding' } | Select-Object -ExpandProperty id)
        if ($ids.Count -eq 0) { return @{ ok=$false; msg='connected but no usable models'; models=@() } }
        return @{ ok=$true; msg=("OK, {0} usable models" -f $ids.Count); models=$ids }
    } catch {
        $exMsg = $_.Exception.Message
        $code = 0
        try { $code = [int]$_.Exception.Response.StatusCode } catch {}
        $hint = switch ($code) {
            401 { 'key invalid/expired' }
            404 { 'wrong URL path (check host and /v1)' }
            403 { 'forbidden (key/quota)' }
            0   { "cannot reach host ($exMsg)" }
            default { "HTTP $code ($exMsg)" }
        }
        return @{ ok=$false; msg=$hint; models=@() }
    }
}

# ---------- parallel probe (tool-aware) ----------
function Invoke-Probe($base, $key, $rounds, $ptimeout, $throttle) {
    $probe = {
        param($id, $base, $key, $rounds, $ptimeout, $idx)
        $h = @{ Authorization = 'Bearer ' + $key }

        # A single plain OpenAI function tool. Kept deliberately minimal:
        # richer payloads (strict=true / additionalProperties / tool_choice
        # =required) made this relay 500 on every model, so we avoid them.
        # This still detects backends that reject tools outright.
        $tool = @(@{ type='function'; function=@{ name='ping_probe'; description='probe'; parameters=@{ type='object'; properties=@{ ok=@{ type='string' } }; required=@('ok') } } })

        $ok=0; $conn=0; $toolbad=0; $busy=0; $lat=@(); $err=''

        for ($rr=1; $rr -le $rounds; $rr++) {
            $body = @{ model=$id; messages=@(@{ role='user'; content=('ping ' + $rr) }); max_tokens=1; temperature=0; tools=$tool } | ConvertTo-Json -Depth 8 -Compress
            $sw = [Diagnostics.Stopwatch]::StartNew()
            try {
                $resp = Invoke-RestMethod -Uri ($base + '/chat/completions') -Method Post -Headers $h -ContentType 'application/json; charset=utf-8' -Body ([Text.Encoding]::UTF8.GetBytes($body)) -TimeoutSec $ptimeout
                $sw.Stop()
                if ($resp.choices -and $resp.choices.Count -gt 0) { $ok++; $lat += [int]$sw.ElapsedMilliseconds } else { $conn++; if (-not $err) { $err='empty response' } }
            } catch {
                $sw.Stop()
                $msg = $_.Exception.Message; $detail=''
                $code = 0
                try { $code = [int]$_.Exception.Response.StatusCode } catch {}
                try { $rs=$_.Exception.Response.GetResponseStream(); $sr=New-Object IO.StreamReader($rs); $detail=$sr.ReadToEnd(); $sr.Close() } catch {}
                $combined = $msg + ' ' + $detail
                $isToolErr = ($combined -match 'Unknown name .?custom' -or $combined -match 'Cannot find field' -or $combined -match 'tool' -or $combined -match 'function')
                if ($code -eq 429) { $busy++; if (-not $err) { $err='rate limited (429)' } }
                elseif ($code -eq 400 -or $isToolErr) { $toolbad++; if (-not $err) { $err='tool/request rejected (' + $code + ')' } }
                else { $conn++; if (-not $err) { $err=("$code " + $msg).Trim() } }
            }
        }
        $avg = if ($lat.Count -gt 0) { [int](($lat | Measure-Object -Average).Average) } else { 0 }
        # all good -> OK; tool rejection -> NoTool (Codex would fail);
        # rate-limited only -> Busy; some ok -> PART; else -> FAIL.
        if ($ok -eq $rounds) { $status='OK' }
        elseif ($toolbad -gt 0 -and $ok -eq 0) { $status='NoTool' }
        elseif ($ok -gt 0) { $status='PART' }
        elseif ($busy -gt 0 -and $conn -eq 0) { $status='Busy' }
        else { $status='FAIL' }
        [pscustomobject]@{ Index=$idx; Id=$id; Status=$status; Ok=$ok; Total=$rounds; AvgMs=$avg; Err=$err }
    }

    Write-Host ''
    Write-Host 'Fetching available models...' -ForegroundColor Cyan
    $r = Invoke-RestMethod -Uri ($base + '/models') -Headers @{ Authorization = 'Bearer ' + $key } -TimeoutSec 30
    $m = @($r.data | Where-Object { $_.supported_endpoint_types -contains 'openai' -and $_.id -notmatch 'Embedding' } | Select-Object -ExpandProperty id)
    if ($m.Count -eq 0) { throw 'no usable models' }

    Write-Host ('Testing {0} models concurrently (max {1} at a time, {2} rounds each)...' -f $m.Count, $throttle, $rounds) -ForegroundColor Cyan
    $jobs = @()
    for ($i=0; $i -lt $m.Count; $i++) {
        while (@(Get-Job -State Running).Count -ge $throttle) { Start-Sleep -Milliseconds 150 }
        $jobs += Start-Job -ScriptBlock $probe -ArgumentList $m[$i], $base, $key, $rounds, $ptimeout, ($i+1)
    }
    Wait-Job -Job $jobs | Out-Null
    $results = $jobs | ForEach-Object { Receive-Job $_ } | Sort-Object Index
    $jobs | Remove-Job -Force

    Write-Host ''
    foreach ($x in $results) {
        $st = $x.Status
        $color = switch ($st) { 'OK' {'Green'} 'NoTool' {'Magenta'} 'Busy' {'DarkYellow'} 'PART' {'Yellow'} default {'Red'} }
        $line = '{0,3}. [{1,-6}] {2}/{3} avg {4,5}ms  {5}' -f $x.Index, $st, $x.Ok, $x.Total, $x.AvgMs, $x.Id
        if ($st -ne 'OK' -and $x.Err) { $line = $line + '  (' + $x.Err + ')' }
        Write-Host $line -ForegroundColor $color
    }
    Write-Host ''
    Write-Host '  Legend: OK = Codex-ready | NoTool = rejects tools (Codex fails) | Busy = rate-limited | PART = flaky | FAIL = unreachable' -ForegroundColor DarkGray
    Write-Host ''

    $defOk  = ($results | Where-Object { $_.Status -eq 'OK' } | Sort-Object AvgMs | Select-Object -First 1)
    $defIdx = if ($defOk) { $defOk.Index } else { 1 }
    if ($defOk) { Write-Host ('Recommended (fastest tool-compatible): ' + $defOk.Id) -ForegroundColor Green }
    else { Write-Host 'No tool-compatible model found; Codex may not work with any of these.' -ForegroundColor Red }

    while ($true) {
        $sel = Read-Host ('Enter model number (1-' + $m.Count + '), Enter for ' + $defIdx + ', or B to go back')
        if ($sel -match '^[bB]$') { return $null }
        if ([string]::IsNullOrWhiteSpace($sel)) { $sel = "$defIdx" }
        $n = 0
        if ([int]::TryParse($sel, [ref]$n) -and $n -ge 1 -and $n -le $m.Count) { return $m[$n-1] }
        Write-Host '  Invalid number, try again.' -ForegroundColor Red
    }
}

# =================== main ===================
$conf = Load-Conf

# first-run: need a base url
if (-not $conf.BASE_URL) {
    Write-Host ''
    Write-Host 'First-time setup.' -ForegroundColor Cyan
    $conf.BASE_URL = Read-BaseUrl
    Save-Conf $conf
    Write-Host ("Saved config to $ConfPath") -ForegroundColor DarkGray
}

# API key from env, else prompt (hidden) for this session
$key = $env:RELAY_API_KEY
if (-not $key) {
    Write-Host ''
    Write-Host 'Env var RELAY_API_KEY not set. Enter it for THIS session.' -ForegroundColor Yellow
    Write-Host 'To persist it, run once:  setx RELAY_API_KEY your_key_here  (then reopen terminal)' -ForegroundColor DarkGray
    $key = Read-SecretKey
    if (-not $key) { Write-Host '[ERROR] API key cannot be empty.' -ForegroundColor Red; exit 1 }
}

# ---------- main menu loop ----------
while ($true) {
    Write-Host ''
    Write-Host '==================== Codex Proxy ====================' -ForegroundColor Cyan
    Write-Host ("  Relay : {0}" -f $conf.BASE_URL)
    Write-Host ("  Key   : {0}" -f $(if ($key) { '(set)' } else { '(none)' }))
    Write-Host ("  Params: port={0} rounds={1} timeout={2}s concurrency={3}" -f $conf.PORT, $conf.ROUNDS, $conf.TIMEOUT, $conf.CONCURRENCY)
    Write-Host '-----------------------------------------------------'
    Write-Host '  [Enter] Test models and start proxy'
    Write-Host '  [1] Change relay URL'
    Write-Host '  [2] Change API key (this session)'
    Write-Host '  [3] Change params (port/rounds/timeout/concurrency)'
    Write-Host '  [4] Verify connectivity now'
    Write-Host '  [Q] Quit'
    Write-Host '====================================================='
    $choice = Read-Host 'Choice'

    switch -Regex ($choice) {
        '^$'    {
            $pre = Test-Relay $conf.BASE_URL $key
            if (-not $pre.ok) {
                Write-Host ("  [precheck failed] " + $pre.msg) -ForegroundColor Red
                Write-Host '  Fix relay URL (1) or key (2) and try again.' -ForegroundColor Yellow
                break
            }
            try {
                $model = Invoke-Probe $conf.BASE_URL $key ([int]$conf.ROUNDS) ([int]$conf.TIMEOUT) ([int]$conf.CONCURRENCY)
            } catch {
                Write-Host ('[ERROR] ' + $_.Exception.Message) -ForegroundColor Red
                break
            }
            if (-not $model) { break }   # user chose to go back
            Write-Host ''
            Write-Host ("Selected model: $model") -ForegroundColor Yellow
            Write-Host ("Starting proxy at http://127.0.0.1:{0}" -f $conf.PORT) -ForegroundColor Green
            Write-Host '(Close this window to stop the proxy; run Codex in another terminal)'
            Write-Host ''
            & npx '@codeproxy/cli' --base-url $conf.BASE_URL --model $model --apikey $key --port $conf.PORT
            Write-Host ''
            Write-Host 'Proxy exited.'
            Read-Host 'Press Enter to close'
            return
        }
        '^1$'   { $conf.BASE_URL = Read-BaseUrl; Save-Conf $conf }
        '^2$'   { $k = Read-SecretKey; if ($k) { $key = $k; Write-Host '  Key updated for this session.' -ForegroundColor DarkGray } }
        '^3$'   {
            $conf.PORT        = Read-IntSetting 'Proxy port'        $conf.PORT
            $conf.ROUNDS      = Read-IntSetting 'Probe rounds'      $conf.ROUNDS
            $conf.TIMEOUT     = Read-IntSetting 'Probe timeout (s)' $conf.TIMEOUT
            $conf.CONCURRENCY = Read-IntSetting 'Max concurrency'   $conf.CONCURRENCY
            Save-Conf $conf
        }
        '^4$'   {
            Write-Host '  Checking...' -ForegroundColor DarkGray
            $pre = Test-Relay $conf.BASE_URL $key
            if ($pre.ok) { Write-Host ('  ' + $pre.msg) -ForegroundColor Green }
            else { Write-Host ('  [failed] ' + $pre.msg) -ForegroundColor Red }
        }
        '^[qQ]$' { return }
        default { Write-Host '  Unknown choice.' -ForegroundColor Red }
    }
}
