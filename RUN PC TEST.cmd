@echo off
rem One-click PC test. Asks for Administrator permission once (click Yes), then runs everything.
rem The report opens in the browser at the end and is saved in the "Results" folder next to this file.
cd /d "%~dp0"
powershell.exe -NoProfile -ExecutionPolicy Bypass -File "%~dp0pctest.ps1" %*
