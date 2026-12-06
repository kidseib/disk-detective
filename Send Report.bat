@echo off
setlocal
cd /d "%~dp0"
echo.
echo This reads your whole C: drive, so on a full drive it can take a couple of minutes.
echo Leave this window open until it says it is finished.
echo.
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0CleanMyPC.ps1" -Diag
echo.
if exist "%~dp0CleanMyPC-report.txt" (
    echo The report was saved as CleanMyPC-report.txt next to this file.
    start "" notepad "%~dp0CleanMyPC-report.txt"
) else (
    echo The file could not be saved; copy the text above instead.
)
echo.
echo Copy the text above (or the txt file) and paste it back in the chat.
pause
