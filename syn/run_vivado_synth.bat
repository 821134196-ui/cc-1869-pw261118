@echo off
rem ---------------------------------------------------------------------
rem async_fifo synthesis - Xilinx Vivado (Windows), out-of-context
rem Requires: Vivado on PATH.  Fails if any latch is inferred.
rem NOTE: not verified on this machine (Vivado not installed here).
rem ---------------------------------------------------------------------
setlocal
cd /d %~dp0
vivado -mode batch -source synth_vivado.tcl
if errorlevel 1 (echo SYNTHESIS FAILED & exit /b 1)
echo SYNTHESIS OK
