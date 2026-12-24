@echo off
title PC Remote - Install
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-task.ps1" -Pause
