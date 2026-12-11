@echo off
rem ---------------------------------------------------------------------
rem async_fifo self-checking simulation - Mentor/Siemens Questa (Windows)
rem Requires: Questa/ModelSim on PATH (vlib, vlog, vsim)
rem NOTE: not verified on this machine (Questa not installed here).
rem ---------------------------------------------------------------------
setlocal
cd /d %~dp0
if not exist work mkdir work
cd work

vlib work
vlog ..\..\rtl\async_fifo.v ..\..\tb\tb_async_fifo.v
if errorlevel 1 (echo COMPILE FAILED & exit /b 1)

set PASS_ALL=1
call :run 10000 10000 0 2500
call :run 10000 14000 0 3700
call :run 14000 10000 1300 0
call :run 10000 7000 0 900
call :run 7000 11000 2100 400

if "%PASS_ALL%"=="1" (echo ALL SIMULATIONS PASSED) else (echo SIMULATION FAILURES & exit /b 1)
goto :eof

:run
set LOG=run_%1_%2.log
echo === WCLK=%1ps RCLK=%2ps WPHASE=%3ps RPHASE=%4ps ===
vsim -c tb_async_fifo +WCLK_PS=%1 +RCLK_PS=%2 +WPHASE_PS=%3 +RPHASE_PS=%4 -do "run -all; quit" > %LOG% 2>&1
type %LOG%
findstr /C:"TEST PASSED" %LOG% >nul || set PASS_ALL=0
goto :eof
