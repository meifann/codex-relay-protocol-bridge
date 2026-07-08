@echo off
setlocal enabledelayedexpansion
chcp 65001 >nul
title Codex Proxy Launcher

REM ===================================================================
REM  Codex <-> relay proxy launcher
REM  PowerShell handles fetch + menu + selection (avoids CMD encoding
REM  issues with Chinese model names). It writes the chosen model id
REM  to a temp file, which this script reads to start the proxy.
REM  API key is read from env var RELAY_API_KEY (not stored here).
REM ===================================================================

set "BASE_URL=https://YOUR_RELAY_HOST/v1"
set "PROXY_PORT=8787"

if "%RELAY_API_KEY%"=="" (
    echo.
    echo [ERROR] Env var RELAY_API_KEY not found.
    echo         Set it first: setx RELAY_API_KEY your_key_here
    echo         Then reopen the terminal.
    echo.
    pause
    exit /b 1
)

set "SEL_TMP=%TEMP%\codex_selected_%RANDOM%.txt"

powershell -NoProfile -ExecutionPolicy Bypass -Command "$OutputEncoding=[Console]::OutputEncoding=[Text.Encoding]::UTF8; $ErrorActionPreference='Stop'; try { $h=@{ Authorization = 'Bearer ' + $env:RELAY_API_KEY }; Write-Host ''; Write-Host 'Fetching available models from relay...' -ForegroundColor Cyan; $r=Invoke-RestMethod -Uri '%BASE_URL%/models' -Headers $h -TimeoutSec 30; $m=@($r.data | Where-Object { $_.supported_endpoint_types -contains 'openai' -and $_.id -notmatch 'Embedding' } | Select-Object -ExpandProperty id); if ($m.Count -eq 0) { throw 'no models' }; Write-Host ''; Write-Host '==================== AVAILABLE MODELS ====================' -ForegroundColor Green; for ($i=0; $i -lt $m.Count; $i++) { '{0,3}. {1}' -f ($i+1), $m[$i] | Write-Host }; Write-Host '=========================================================' -ForegroundColor Green; Write-Host ''; $sel=Read-Host ('Enter model number (1-' + $m.Count + '), Enter for 1'); if ([string]::IsNullOrWhiteSpace($sel)) { $sel='1' }; $n=0; if (-not [int]::TryParse($sel,[ref]$n) -or $n -lt 1 -or $n -gt $m.Count) { throw ('Invalid selection: ' + $sel) }; $chosen=$m[$n-1]; Write-Host ''; Write-Host ('Selected model: ' + $chosen) -ForegroundColor Yellow; [IO.File]::WriteAllText('%SEL_TMP%', $chosen, (New-Object Text.UTF8Encoding($false))); } catch { Write-Host ('[ERROR] ' + $_.Exception.Message) -ForegroundColor Red; exit 1 }"

if errorlevel 1 (
    echo.
    echo [ERROR] Model selection failed. Check network or API key.
    if exist "%SEL_TMP%" del "%SEL_TMP%"
    pause
    exit /b 1
)

if not exist "%SEL_TMP%" (
    echo [ERROR] No model selected.
    pause
    exit /b 1
)

REM ---- Read chosen model id (UTF-8) via PowerShell into a variable ----
for /f "usebackq delims=" %%M in (`powershell -NoProfile -Command "[IO.File]::ReadAllText('%SEL_TMP%',[Text.Encoding]::UTF8).Trim()"`) do set "SELECTED=%%M"
del "%SEL_TMP%"

if "%SELECTED%"=="" (
    echo [ERROR] Empty model id.
    pause
    exit /b 1
)

echo.
echo Starting proxy at http://127.0.0.1:%PROXY_PORT%  model=%SELECTED%
echo (Close this window to stop the proxy; run Codex in another terminal)
echo.

npx @codeproxy/cli --base-url "%BASE_URL%" --model "%SELECTED%" --apikey "%RELAY_API_KEY%" --port %PROXY_PORT%

echo.
echo Proxy exited.
pause
endlocal
