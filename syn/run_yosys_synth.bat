@echo off
rem ---------------------------------------------------------------------
rem async_fifo synthesis + no-latch check - Yosys (Windows)
rem Requires: yosys on PATH (https://github.com/YosysHQ/yosys/releases)
rem Fails (errorlevel 1) if any latch is inferred.
rem ---------------------------------------------------------------------
setlocal
cd /d %~dp0
yosys -s synth_yosys.ys
if errorlevel 1 (echo SYNTHESIS/LATCH-CHECK FAILED & exit /b 1)
echo SYNTHESIS OK, NO LATCHES
