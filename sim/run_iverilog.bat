@echo off
rem ---------------------------------------------------------------------
rem async_fifo self-checking simulation - Icarus Verilog (Windows)
rem Requires: iverilog + vvp on PATH (e.g. http://bleyer.org/icarus/)
rem Runs 5 clock-ratio / phase-skew configurations; the 4th also dumps
rem tb_async_fifo.vcd for waveform inspection (GTKWave etc.).
rem ---------------------------------------------------------------------
setlocal
cd /d %~dp0
if not exist work mkdir work

iverilog -g2005 -Wall -o work\simv.out ..\rtl\async_fifo.v ..\tb\tb_async_fifo.v
if errorlevel 1 (echo COMPILE FAILED & exit /b 1)

set PASS_ALL=1
rem        WCLK   RCLK  WPHASE RPHASE DUMP
call :run 10000 10000      0   2500    0
call :run 10000 14000      0   3700    0
call :run 14000 10000   1300      0    0
call :run 10000  7000      0    900    1
call :run  7000 11000   2100    400    0

if "%PASS_ALL%"=="1" (echo ALL SIMULATIONS PASSED) else (echo SIMULATION FAILURES & exit /b 1)

rem waveform-level protocol check on the VCD from the +DUMP=1 run (needs python)
set PY=
for %%P in (python py python3) do (
  if not defined PY (where %%P >nul 2>&1 && set PY=%%P)
)
if defined PY (
  %PY% check_wave.py tb_async_fifo.vcd || (echo WAVE CHECK FAILED & exit /b 1)
) else (
  echo NOTE: python not found, waveform check skipped
)
goto :eof

:run
set LOG=work\run_%1_%2.log
echo === WCLK=%1ps RCLK=%2ps WPHASE=%3ps RPHASE=%4ps ===
vvp work\simv.out +WCLK_PS=%1 +RCLK_PS=%2 +WPHASE_PS=%3 +RPHASE_PS=%4 +DUMP=%5 > %LOG% 2>&1
type %LOG%
findstr /C:"TEST PASSED" %LOG% >nul || set PASS_ALL=0
goto :eof
