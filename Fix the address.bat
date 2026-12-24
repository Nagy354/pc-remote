@echo off
:: For when the phone can't reach the PC because Windows refuses its own address
title PC Remote - Fix the address
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0fix-address.ps1" -Pause
