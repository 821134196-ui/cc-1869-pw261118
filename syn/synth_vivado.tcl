# Vivado out-of-context synthesis for async_fifo (Windows or Linux).
# Run:  vivado -mode batch -source synth_vivado.tcl
# NOTE: not verified on this machine (Vivado not installed here).
# Any inferred latch is reported by Vivado as "WARNING: [Synth 8-327]";
# the check below fails the run explicitly if latch cells remain.

read_verilog [file join [file dirname [info script]] .. rtl async_fifo.v]

synth_design -top async_fifo -part xc7k325tffg900-2 -mode out_of_context

report_utilization      -file utilization.rpt
report_timing_summary   -file timing.rpt

set latch_cells [get_cells -hierarchical -filter {PRIMITIVE_TYPE =~ *LATCH*}]
if {[llength $latch_cells] > 0} {
    error "LATCHES INFERRED: $latch_cells"
}
puts "SYNTHESIS OK, NO LATCHES"
