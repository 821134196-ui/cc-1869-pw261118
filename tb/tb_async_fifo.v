//-----------------------------------------------------------------------------
// tb_async_fifo.v
//
// Self-checking testbench for async_fifo (no board, no external waveform).
//
//  - Independent, parameterizable read/write clocks (plusargs WCLK_PS,
//    RCLK_PS, WPHASE_PS, RPHASE_PS) so frequency ratio and phase skew are
//    swept from the run script.
//  - The writer emits consecutive sample numbers (0,1,2,...) across all
//    generations; the monitor rebuilds the expected read stream purely from
//    observed handshakes:
//      * every accepted write (winc && wrdy)  -> push expected queue
//      * every completed read (rinc && !rempty) -> pop and compare
//      * every DUT invalidation pulse (inv_valid) -> check the recorded
//        range against the queue, then drop the invalidated old generation
//    so old already-delivered items and the new generation's first item are
//    checked by construction, and any duplicated sample is caught.
//  - Scenario list:
//      P0  startup handoff, skewed reset release
//      P1  fill all 64 entries, full flag, overflow attempt, read 10
//      P2  write reset while read side is idle (reset before read ack),
//          write immediately after the new generation is allowed
//      P3  write reset landing on a read-ack cycle (continuous reading,
//          in-flight read at the flush edge), immediate rewrite
//      P4  read reset (symmetric handoff)
//      P5  reset with a full queue (64/64), then post-recovery throughput:
//          64 back-to-back writes and 64 back-to-back reads
//
// Run:  vvp simv.out +WCLK_PS=10000 +RCLK_PS=10000 [+DUMP=1]
//-----------------------------------------------------------------------------

`timescale 1ns/1ps

module tb_async_fifo;

    localparam DATA_W = 16;
    localparam ADDR_W = 6;
    localparam DEPTH  = 64;

    //--------------------------------------------------------------------------
    // configurable clocks
    //--------------------------------------------------------------------------
    integer wclk_ps, rclk_ps, wphase_ps, rphase_ps, dump_en;
    real    wclk_ns, rclk_ns, maxc_ns;

    reg wclk, rclk;
    initial begin
        wclk = 1'b0;
        rclk = 1'b0;
        if (!$value$plusargs("WCLK_PS=%d",   wclk_ps))   wclk_ps   = 10000;
        if (!$value$plusargs("RCLK_PS=%d",   rclk_ps))   rclk_ps   = 10000;
        if (!$value$plusargs("WPHASE_PS=%d", wphase_ps)) wphase_ps = 0;
        if (!$value$plusargs("RPHASE_PS=%d", rphase_ps)) rphase_ps = 0;
        if (!$value$plusargs("DUMP=%d",      dump_en))   dump_en   = 0;
        wclk_ns = wclk_ps / 1000.0;
        rclk_ns = rclk_ps / 1000.0;
        maxc_ns = (wclk_ns > rclk_ns) ? wclk_ns : rclk_ns;
        $display("TB config: wclk=%0d ps  rclk=%0d ps  wphase=%0d ps  rphase=%0d ps",
                 wclk_ps, rclk_ps, wphase_ps, rphase_ps);
        if (dump_en) begin
            $dumpfile("tb_async_fifo.vcd");
            $dumpvars(0, tb_async_fifo);
        end
        fork
            begin : gen_wclk
                #(wphase_ps / 1000.0);
                forever #(wclk_ns / 2.0) wclk = ~wclk;
            end
            begin : gen_rclk
                #(rphase_ps / 1000.0);
                forever #(rclk_ns / 2.0) rclk = ~rclk;
            end
        join
    end

    //--------------------------------------------------------------------------
    // DUT interface
    //--------------------------------------------------------------------------
    reg                  wrst_n, rrst_n;
    wire                 winc, wfull, wrdy;
    wire [DATA_W-1:0]    wdata;
    wire                 rinc, rempty, rflush;
    wire [DATA_W-1:0]    rdata;
    wire                 inv_valid;
    wire [ADDR_W:0]      inv_begin, inv_count;

    // self-driving write/read enables: the writer writes the very cycle wrdy
    // rises (immediate write after a new generation is allowed); the reader
    // reads every cycle data is available (one item per read clock).
    integer wr_go, rd_go;
    assign winc  = (wr_go != 0) & wrdy;
    assign rinc  = (rd_go != 0) & ~rempty;

    // consecutive sample numbers across all generations
    integer wr_sample;
    assign wdata = wr_sample[DATA_W-1:0];
    always @(posedge wclk)
        if (winc && wrdy)
            wr_sample <= wr_sample + 1;

    async_fifo #(.DATA_W(DATA_W), .ADDR_W(ADDR_W)) dut (
        .wclk      (wclk),
        .wrst_n    (wrst_n),
        .winc      (winc),
        .wdata     (wdata),
        .wfull     (wfull),
        .wrdy      (wrdy),
        .rclk      (rclk),
        .rrst_n    (rrst_n),
        .rinc      (rinc),
        .rdata     (rdata),
        .rempty    (rempty),
        .rflush    (rflush),
        .inv_valid (inv_valid),
        .inv_begin (inv_begin),
        .inv_count (inv_count)
    );

    //--------------------------------------------------------------------------
    // monitor: expected stream rebuilt from handshake records
    //--------------------------------------------------------------------------
    reg [DATA_W-1:0] exp_q [0:4095];
    integer exp_head, exp_tail, exp_count;
    integer wr_total, rd_total, rd_sf;   // rd_sf: reads since last flush
    integer wr_chk;
    integer errors, flush_cnt, inflight_cnt;
    integer wstreak, rstreak, max_wstreak, max_rstreak;
    reg     pop_d;

    // write-clock domain bookkeeping
    always @(posedge wclk) begin
        if (winc && wrdy) begin
            if (wdata !== wr_chk[DATA_W-1:0]) begin
                $display("[%0t] ERROR: write sample not consecutive: got %0d expected %0d",
                         $time, wdata, wr_chk);
                errors = errors + 1;
            end
            wr_chk   = wr_chk + 1;
            exp_q[exp_tail[11:0]] = wdata;
            exp_tail = exp_tail + 1;
            exp_count = exp_count + 1;
            wr_total = wr_total + 1;
            wstreak = wstreak + 1;
            if (wstreak > max_wstreak) max_wstreak = wstreak;
        end else begin
            wstreak = 0;
        end
        if (!wrst_n && wrdy) begin
            $display("[%0t] ERROR: wrdy high while wrst_n asserted", $time);
            errors = errors + 1;
        end
    end

    // read-clock domain bookkeeping
    always @(posedge rclk) begin
        pop_d <= (rinc && !rempty);
        if (rinc && !rempty) begin
            if (exp_count == 0) begin
                $display("[%0t] ERROR: read underflow, no expected data (rd_total=%0d)",
                         $time, rd_total);
                errors = errors + 1;
            end else begin
                if (rdata !== exp_q[exp_head[11:0]]) begin
                    $display("[%0t] ERROR: read data mismatch: got %0d expected %0d (rd_total=%0d)",
                             $time, rdata, exp_q[exp_head[11:0]], rd_total);
                    errors = errors + 1;
                end
                exp_head  = exp_head + 1;
                exp_count = exp_count - 1;
            end
            if (^rdata === 1'bx) begin
                $display("[%0t] ERROR: X on read data", $time);
                errors = errors + 1;
            end
            rd_total = rd_total + 1;
            rd_sf    = rd_sf + 1;
            rstreak  = rstreak + 1;
            if (rstreak > max_rstreak) max_rstreak = rstreak;
        end else begin
            rstreak = 0;
        end
        // invalidation record from the DUT: check range, drop old generation
        if (inv_valid) begin
            if (inv_begin !== rd_sf[ADDR_W:0]) begin
                $display("[%0t] ERROR: inv_begin=%0d, expected %0d (reads since flush)",
                         $time, inv_begin, rd_sf);
                errors = errors + 1;
            end
            if (inv_count !== exp_count[ADDR_W:0]) begin
                $display("[%0t] ERROR: inv_count=%0d, expected %0d (queued old-generation items)",
                         $time, inv_count, exp_count);
                errors = errors + 1;
            end
            if (pop_d) begin
                inflight_cnt = inflight_cnt + 1;
                $display("[%0t] note: in-flight read on flush-entry cycle counted as delivered",
                         $time);
            end
            $display("[%0t] flush #%0d: invalidated old-generation range [%0d, %0d), %0d entries",
                     $time, flush_cnt, inv_begin, inv_begin + inv_count, inv_count);
            exp_head = exp_tail;   // drop invalidated old-generation items
            exp_count = 0;
            rd_sf = 0;
            flush_cnt = flush_cnt + 1;
        end
    end

    //--------------------------------------------------------------------------
    // stimulus helpers
    //--------------------------------------------------------------------------
    task wait_handoff_done;          // wait for the reset handoff to complete
        begin
            wait (dut.w_busy === 1'b1);
            wait (dut.w_busy === 1'b0);
            @(negedge wclk);
            if (wrdy !== 1'b1) begin
                $display("[%0t] ERROR: wrdy not restored after handoff", $time);
                errors = errors + 1;
            end
        end
    endtask

    task wr_n;                       // write n consecutive samples
        input integer n;
        integer t0;
        begin
            t0 = wr_total;
            wr_go = 1;
            wait (wr_total - t0 >= n);
            wr_go = 0;
            @(negedge wclk);
        end
    endtask

    task rd_n;                       // read n samples
        input integer n;
        integer t0;
        begin
            t0 = rd_total;
            rd_go = 1;
            wait (rd_total - t0 >= n);
            rd_go = 0;
            @(negedge rclk);
        end
    endtask

    task check;                      // check condition, report once
        input cond;
        input [8*80-1:0] msg;
        begin
            if (!cond) begin
                $display("[%0t] ERROR: %0s", $time, msg);
                errors = errors + 1;
            end
        end
    endtask

    //--------------------------------------------------------------------------
    // stimulus
    //--------------------------------------------------------------------------
    integer base_w, base_r;

    initial begin
        // variable init
        wrst_n = 0; rrst_n = 0; wr_go = 0; rd_go = 0;
        wr_sample = 0;
        exp_head = 0; exp_tail = 0; exp_count = 0;
        wr_total = 0; rd_total = 0; rd_sf = 0; wr_chk = 0;
        errors = 0; flush_cnt = 0; inflight_cnt = 0;
        wstreak = 0; rstreak = 0; max_wstreak = 0; max_rstreak = 0;
        pop_d = 0;

        //---- P0: startup, skewed release of both resets ---------------------
        #(5 * maxc_ns);
        #(wclk_ns * 0.7);  wrst_n = 1'b1;
        #(rclk_ns * 1.3);  rrst_n = 1'b1;
        wait_handoff_done;
        wait (rflush === 1'b0);
        $display("[%0t] P0 ok: startup handoff complete", $time);

        //---- P1: fill all 64 entries, check full, overflow attempt ----------
        wr_n(DEPTH);
        check(wfull === 1'b1, "wfull not set after 64 writes");
        check(wr_total == DEPTH, "wr_total != 64 after fill");
        wr_go = 1;                                   // 65th write must be blocked
        repeat (3) @(negedge wclk);
        check(wr_total == DEPTH, "write accepted while full (overflow)");
        check(wrdy === 1'b0, "wrdy high while full");
        wr_go = 0;
        rd_n(10);
        check(rd_total == 10, "rd_total != 10");
        repeat (4) @(negedge wclk);
        check(wfull === 1'b0, "wfull still set after 10 reads");
        $display("[%0t] P1 ok: fill/full/overflow/read-10", $time);

        //---- P2: write reset while read side idle (reset before read ack) ---
        #(5 * maxc_ns);                              // quiesce: settle wq2_wptr
        #(wclk_ns * 0.31);
        wrst_n = 1'b0;
        repeat (2) @(negedge wclk);
        check(wrdy === 1'b0, "wrdy high during write reset");
        wr_go = 1;                                   // writes during reset must be rejected
        repeat (3) @(negedge wclk);
        check(wr_total == DEPTH, "write accepted during write reset");
        wr_go = 0;
        #(wclk_ns * 0.53);
        wrst_n = 1'b1;
        wait_handoff_done;
        wr_n(20);                                    // first new-generation batch, immediately
        rd_n(20);
        wait (exp_count == 0);
        $display("[%0t] P2 ok: write reset before read ack, 54 old items invalidated", $time);

        //---- P3: write reset landing on a read-ack cycle --------------------
        wr_n(30);
        #(5 * maxc_ns);                              // quiesce writes
        base_r = rd_total;
        rd_go = 1;                                   // continuous reading
        wait (rd_total >= base_r + 5);
        #(rclk_ns * 0.43);                           // skewed assertion
        wrst_n = 1'b0;
        repeat (4) @(negedge wclk);
        wrst_n = 1'b1;
        wait_handoff_done;
        wr_n(25);                                    // immediate new-generation writes
        wait (exp_count == 0);                       // reader still running, drains all
        #(5 * maxc_ns);
        rd_go = 0;
        check(inflight_cnt >= 1, "in-flight read on flush-entry cycle not exercised");
        $display("[%0t] P3 ok: write reset on read-ack cycle", $time);

        //---- P4: read reset (symmetric handoff) ------------------------------
        wr_n(20);
        #(5 * maxc_ns);                              // quiesce writes
        rd_n(5);
        #(rclk_ns * 0.57);
        rrst_n = 1'b0;
        repeat (4) @(negedge rclk);
        rrst_n = 1'b1;
        wait_handoff_done;
        wr_n(10);
        rd_go = 1;
        wait (exp_count == 0);
        #(5 * maxc_ns);
        rd_go = 0;
        $display("[%0t] P4 ok: read reset handoff", $time);

        //---- P5: reset with a full queue, then post-recovery throughput -----
        wr_n(DEPTH);                                 // fill 64 again
        check(wfull === 1'b1, "wfull not set before full-queue reset");
        #(5 * maxc_ns);
        #(wclk_ns * 0.83);
        wrst_n = 1'b0;                               // reset while full (64/64)
        repeat (4) @(negedge wclk);
        wrst_n = 1'b1;
        wait_handoff_done;
        max_wstreak = 0;
        max_rstreak = 0;
        wr_n(DEPTH);                                 // 64 back-to-back writes
        #(5 * maxc_ns);                              // let all 64 reach the read side
        rd_n(DEPTH);                                 // 64 back-to-back reads
        check(max_wstreak >= DEPTH, "write throughput after recovery < 1 item/wclk");
        check(max_rstreak >= DEPTH, "read throughput after recovery < 1 item/rclk");
        wait (exp_count == 0);
        $display("[%0t] P5 ok: full-queue reset, post-recovery throughput 1/cycle", $time);

        //---- final -----------------------------------------------------------
        #(5 * maxc_ns);
        check(flush_cnt == 4, "expected 4 invalidation records (P2,P3,P4,P5)");
        check(wr_chk == wr_total, "write checker counter mismatch");
        check(exp_count == 0, "expected queue not empty at end");
        check(exp_head == exp_tail, "queue pointers not aligned at end");
        $display("-------------------------------------------------------------");
        $display("writes=%0d reads=%0d flushes=%0d inflight_reads=%0d",
                 wr_total, rd_total, flush_cnt, inflight_cnt);
        if (errors == 0) $display("TEST PASSED");
        else             $display("TEST FAILED: %0d error(s)", errors);
        $display("-------------------------------------------------------------");
        $finish;
    end

    // global watchdog
    initial begin
        #2000000;
        $display("ERROR: global timeout");
        $display("TEST FAILED");
        $finish;
    end

endmodule
