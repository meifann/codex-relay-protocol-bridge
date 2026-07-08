@echo off
chcp 65001 >nul
title Codex Proxy Launcher

REM Thin launcher: runs codex-proxy.ps1 (must be in the same folder).
REM All interaction (menu, validation, config, probing, proxy start)
REM lives in the PowerShell script.

set "PS_MAIN=%~dp0codex-proxy.ps1"

if not exist "%PS_MAIN%" (
    echo [ERROR] codex-proxy.ps1 not found next to this script.
    echo         Keep both files in the same folder.
    pause
    exit /b 1
)

powershell -NoProfile -ExecutionPolicy Bypass -File "%PS_MAIN%"
