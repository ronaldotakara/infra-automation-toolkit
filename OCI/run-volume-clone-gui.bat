@echo off
rem OCI Volume Clone - local front-end launcher (Windows 11)
cd /d "%~dp0"
py -3 oci-volume-clone-gui.py
if errorlevel 1 (
    echo.
    echo Failed to start. Check that Python 3.10+ is installed: py --version
    pause
)
