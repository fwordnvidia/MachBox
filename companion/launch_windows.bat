@echo off
cd /d "%~dp0"
setlocal EnableDelayedExpansion
set "PYTHONUTF8=1"
set "PYTHONIOENCODING=utf-8"
set "PY_CMD="
where py >nul 2>nul
if %errorlevel%==0 (
    set "PY_CMD=py -3"
) else (
    set "PY_CMD=python"
)

set "EDGE_EXE="
for %%P in (
    "%ProgramFiles(x86)%\Microsoft\Edge\Application\msedge.exe"
    "%ProgramFiles%\Microsoft\Edge\Application\msedge.exe"
) do (
    if exist %%~P set "EDGE_EXE=%%~P"
)

if defined EDGE_EXE (
    %PY_CMD% -c "import urllib.request,sys; r=urllib.request.urlopen('http://127.0.0.1:18430/local/ping',timeout=1.2).read(); sys.exit(0 if b'maccontainer-companion' in r else 1)" >nul 2>nul
    if not !errorlevel!==0 (
        start "" /B %PY_CMD% maccontainer_companion.py web --port 18430
        timeout /t 2 /nobreak >nul
    )
    start "" "%EDGE_EXE%" --app=http://127.0.0.1:18430/desktop/index.html --window-size=1440,900
) else (
    %PY_CMD% maccontainer_companion.py web --open
    pause
)
