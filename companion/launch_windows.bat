@echo off
cd /d "%~dp0"
where py >nul 2>nul
if %errorlevel%==0 (
    py -3 maccontainer_companion.py web --open
) else (
    python maccontainer_companion.py web --open
)
pause
