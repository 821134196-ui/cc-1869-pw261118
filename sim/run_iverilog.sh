#!/bin/sh
# Reference simulation script used on the development machine (Icarus Verilog).
# The Windows equivalent is run_iverilog.bat.
set -e
cd "$(dirname "$0")"
mkdir -p work
iverilog -g2005 -Wall -o work/simv.out ../rtl/async_fifo.v ../tb/tb_async_fifo.v
for cfg in \
  "+WCLK_PS=10000 +RCLK_PS=10000 +WPHASE_PS=0    +RPHASE_PS=2500 +DUMP=0" \
  "+WCLK_PS=10000 +RCLK_PS=14000 +WPHASE_PS=0    +RPHASE_PS=3700 +DUMP=0" \
  "+WCLK_PS=14000 +RCLK_PS=10000 +WPHASE_PS=1300 +RPHASE_PS=0    +DUMP=0" \
  "+WCLK_PS=10000 +RCLK_PS=7000  +WPHASE_PS=0    +RPHASE_PS=900  +DUMP=1" \
  "+WCLK_PS=7000  +RCLK_PS=11000 +WPHASE_PS=2100 +RPHASE_PS=400  +DUMP=0"
do
  echo "=== $cfg ==="
  vvp work/simv.out $cfg | tee work/last_run.log
  grep -q "TEST PASSED" work/last_run.log
done
# waveform-level protocol check on the VCD from the +DUMP=1 run
if command -v python3 >/dev/null 2>&1; then
  python3 check_wave.py tb_async_fifo.vcd
fi
echo "ALL SIMULATIONS PASSED"
