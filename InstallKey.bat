@echo off
REM This script must be run with administrative privileges.

echo ### Step 1: Uninstalling the current product key...
cscript //B "%windir%\system32\slmgr.vbs" /upk

echo.
echo ### Step 2: Installing the new product key...
cscript //B "%windir%\system32\slmgr.vbs" /ipk KVNFG-KGMB2-67K6Q-7P3CT-RRG44

echo.
echo ### Step 3: Attempting to activate Windows...
cscript //B "%windir%\system32\slmgr.vbs" /ato

echo.
echo ### Process complete.
pause