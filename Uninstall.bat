@echo off
title PC Remote - Uninstall
powershell -NoProfile -ExecutionPolicy Bypass -File "%~dp0install-task.ps1" -Pause -Remove
