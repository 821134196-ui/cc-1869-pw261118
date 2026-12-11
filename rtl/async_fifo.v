//-----------------------------------------------------------------------------
// async_fifo.v
//
// 64-entry dual-clock (asynchronous) FIFO with cross-domain reset handoff
// ("generation restart" protocol).
//
// Either clock domain may be reset independently.  A reset on either side
// starts a four-phase handshake across the clock boundary that guarantees:
//
//   1. No new write is accepted before the restart is confirmed by the read
//      side (wrdy stays low for the whole handoff).
//   2. Data whose read handshake already completed is never delivered twice.
//   3. Old-generation data that was written but not yet delivered is
//      invalidated; the invalidated range is recorded in the read domain
//      (inv_valid / inv_begin / inv_count, one rclk pulse).
//   4. A read that is completing on the very cycle the flush takes effect
//      ("in-flight" read) still counts as delivered and is excluded from the
//      invalidated range.  The memory is never "cleared"; only the pointers
//      are re-based, so new-generation data may arrive immediately after the
//      handoff even while the read side is finishing the last confirmed read.
//
// Normal operation sustains one item per read clock (FWFT read port) and one
// item per write clock.  Depth is 2**ADDR_W = 64 entries.
//
// The design is fully synthesizable and contains no latches: all storage is
// edge-triggered; the only asynchronous-reset flops are the reset
// synchronizers and the two handshake request flops.
//-----------------------------------------------------------------------------

`timescale 1ns/1ps
`default_nettype none

module async_fifo #(
    parameter DATA_W = 16,
    parameter ADDR_W = 6               // depth = 2**ADDR_W = 64
) (
    // write clock domain
    input  wire              wclk,
    input  wire              wrst_n,   // async assert, sync release
    input  wire              winc,     // write request
    input  wire [DATA_W-1:0] wdata,
    output wire              wfull,    // FIFO full (64 entries)
    output wire              wrdy,     // 1 = a write is accepted this cycle
                                       //     (not full, reset handoff done)
    // read clock domain
    input  wire              rclk,
    input  wire              rrst_n,   // async assert, sync release
    input  wire              rinc,     // read request (FWFT: head is on rdata)
    output wire [DATA_W-1:0] rdata,
    output wire              rempty,
    output wire              rflush,   // 1 = read side inside reset handoff
    // invalidation record, read clock domain, one rclk pulse per restart
    output reg               inv_valid, // pulse: old-generation data dropped
    output reg  [ADDR_W:0]   inv_begin, // binary read ptr where invalid range
                                        // starts (in-flight read excluded)
    output reg  [ADDR_W:0]   inv_count  // number of invalidated entries
);

    localparam PTR_W = ADDR_W + 1;     // pointer width (extra wrap bit)

    //=========================================================================
    // Write clock domain
    //=========================================================================

    // internal write reset: asynchronous assert, synchronous release
    reg [1:0] wrst_sync;
    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n) wrst_sync <= 2'b11;
        else         wrst_sync <= {wrst_sync[0], 1'b0};
    wire wrst_i = wrst_sync[1];

    //---- handshake signals crossing the domains ----------------------------
    // w2r_req : write -> read : "generation restarted, re-base your read ptr"
    // r2w_ack : read  -> write: "read side re-based"  (= rflush level)
    // r2w_req : read  -> write: "read side was reset, restart the generation"
    wire r2w_req;
    wire r2w_ack;

    // read-side reset request, synchronized into the write domain
    reg [1:0] wq_rreq;
    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n) wq_rreq <= 2'b00;
        else         wq_rreq <= {wq_rreq[0], r2w_req};
    wire rreq_w = wq_rreq[1];

    // read-side acknowledge, synchronized into the write domain
    reg [1:0] wq_rack;
    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n) wq_rack <= 2'b00;
        else         wq_rack <= {wq_rack[0], r2w_ack};
    wire rack_w = wq_rack[1];

    // restart is requested locally (write reset) or remotely (read reset)
    wire w_restart = wrst_i | rreq_w;

    // restart request towards the read domain: raised by any reset, dropped
    // only after the read side has acknowledged and no restart is pending
    reg wreq;    // w2r_req
    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n)        wreq <= 1'b1;
        else if (w_restart) wreq <= 1'b1;
        else if (rack_w)    wreq <= 1'b0;

    // handoff in progress: no write is accepted until it fully completes
    wire w_busy = wreq | rack_w | w_restart;

    // handoff confirmed by the read side: re-base the write pointer.  The
    // pointer is NOT cleared at reset assertion: it must keep its final
    // old-generation value until the read side has captured it for the
    // invalidation record (the read side samples it via wq2_wptr before the
    // pointer synchronizers are re-based).
    wire w_rebase = rack_w & ~w_restart;

    assign wrdy  = ~wfull & ~w_busy;
    wire  wpush  = winc & wrdy;

    //---- write pointer (binary + gray) --------------------------------------
    reg  [PTR_W-1:0] wptr_bin  = {PTR_W{1'b0}};
    reg  [PTR_W-1:0] wptr_gray = {PTR_W{1'b0}};
    wire [PTR_W-1:0] wptr_bin_next  = wptr_bin + {{(PTR_W-1){1'b0}}, 1'b1};
    wire [PTR_W-1:0] wptr_gray_next = (wptr_bin_next >> 1) ^ wptr_bin_next;

    always @(posedge wclk)
        if (w_rebase) begin
            wptr_bin  <= {PTR_W{1'b0}};   // re-base to the new generation
            wptr_gray <= {PTR_W{1'b0}};
        end else if (wpush) begin
            wptr_bin  <= wptr_bin_next;
            wptr_gray <= wptr_gray_next;
        end

    // read pointer synchronized into the write domain; held at 0 while the
    // handoff runs (the read side is re-based to 0 during the handoff, so the
    // synchronizer converges to the true value before writes resume)
    reg [PTR_W-1:0] rq1_rptr, rq2_rptr;
    always @(posedge wclk or negedge wrst_n)
        if (!wrst_n) begin
            rq1_rptr <= {PTR_W{1'b0}};
            rq2_rptr <= {PTR_W{1'b0}};
        end else if (w_busy) begin
            rq1_rptr <= {PTR_W{1'b0}};
            rq2_rptr <= {PTR_W{1'b0}};
        end else begin
            rq1_rptr <= rptr_gray;
            rq2_rptr <= rq1_rptr;
        end

    // full: write pointer one full lap ahead of the synchronized read pointer
    assign wfull = (wptr_gray == {~rq2_rptr[PTR_W-1 -: 2],
                                   rq2_rptr[PTR_W-3:0]});

    //=========================================================================
    // Dual-port memory: synchronous write, asynchronous read (FWFT)
    //=========================================================================
    reg [DATA_W-1:0] mem [0:(1<<ADDR_W)-1];

    always @(posedge wclk)
        if (wpush)
            mem[wptr_bin[ADDR_W-1:0]] <= wdata;

    //=========================================================================
    // Read clock domain
    //=========================================================================

    // internal read reset: asynchronous assert, synchronous release
    reg [1:0] rrst_sync;
    always @(posedge rclk or negedge rrst_n)
        if (!rrst_n) rrst_sync <= 2'b11;
        else         rrst_sync <= {rrst_sync[0], 1'b0};
    wire rrst_i = rrst_sync[1];

    // restart request from the write domain, synchronized
    reg [1:0] rq_wreq;
    always @(posedge rclk or negedge rrst_n)
        if (!rrst_n) rq_wreq <= 2'b00;
        else         rq_wreq <= {rq_wreq[0], wreq};
    wire wreq_r = rq_wreq[1];

    // read-side reset request to the write domain: held until the write side
    // responds with wreq, so the request survives any clock ratio
    reg rreq_hold;
    always @(posedge rclk or negedge rrst_n)
        if (!rrst_n)     rreq_hold <= 1'b1;
        else if (wreq_r) rreq_hold <= 1'b0;
    assign r2w_req = rrst_i | rreq_hold;

    // read side is inside the reset handoff.  rreq_hold closes the gap
    // between the end of the local reset and the write side's response, so
    // the read pointers stay re-based for the whole handoff.
    assign rflush  = rrst_i | rreq_hold | wreq_r;
    assign r2w_ack = rflush;

    // write pointer synchronized into the read domain; held at 0 while the
    // handoff runs (the write pointer is re-based to 0 during the handoff).
    // Synchronously re-based only: the pre-flush value must survive into the
    // flush-entry cycle so the invalidation record can capture it.
    reg [PTR_W-1:0] wq1_wptr = {PTR_W{1'b0}};
    reg [PTR_W-1:0] wq2_wptr = {PTR_W{1'b0}};
    always @(posedge rclk)
        if (rflush) begin
            wq1_wptr <= {PTR_W{1'b0}};
            wq2_wptr <= {PTR_W{1'b0}};
        end else begin
            wq1_wptr <= wptr_gray;
            wq2_wptr <= wq1_wptr;
        end

    //---- read pointer (binary + gray) ---------------------------------------
    // Synchronously re-based: the pre-flush value must survive into the first
    // flush cycle so the invalidation record can capture it.
    reg  [PTR_W-1:0] rptr_bin  = {PTR_W{1'b0}};
    reg  [PTR_W-1:0] rptr_gray = {PTR_W{1'b0}};
    wire [PTR_W-1:0] rptr_bin_next  = rptr_bin + {{(PTR_W-1){1'b0}}, 1'b1};
    wire [PTR_W-1:0] rptr_gray_next = (rptr_bin_next >> 1) ^ rptr_bin_next;

    wire rempty_int = (rptr_gray == wq2_wptr);
    assign rempty   = rempty_int | rrst_i;

    // a read completes this cycle.  Not gated by wreq_r: a read that is
    // completing on the flush-entry cycle still counts as delivered.
    wire rpop = rinc & ~rempty_int & ~rrst_i;

    always @(posedge rclk)
        if (rrst_i) begin
            rptr_bin  <= {PTR_W{1'b0}};
            rptr_gray <= {PTR_W{1'b0}};
        end else if (wreq_r) begin
            rptr_bin  <= {PTR_W{1'b0}};   // re-base to the new generation
            rptr_gray <= {PTR_W{1'b0}};
        end else if (rpop) begin
            rptr_bin  <= rptr_bin_next;
            rptr_gray <= rptr_gray_next;
        end

    // first-word-fall-through read data
    assign rdata = mem[rptr_bin[ADDR_W-1:0]];

    //---- invalidation record -------------------------------------------------
    reg rflush_q = 1'b1;
    always @(posedge rclk)
        if (rrst_i) rflush_q <= 1'b1;
        else        rflush_q <= rflush;
    wire flush_entry = rflush & ~rflush_q;

    function [PTR_W-1:0] gray2bin;
        input [PTR_W-1:0] g;
        integer i;
        begin
            gray2bin[PTR_W-1] = g[PTR_W-1];
            for (i = PTR_W-2; i >= 0; i = i - 1)
                gray2bin[i] = gray2bin[i+1] ^ g[i];
        end
    endfunction

    // range of old-generation entries that will never be delivered:
    // [inv_begin, inv_begin + inv_count).  An in-flight read on the
    // flush-entry cycle is already delivered, hence excluded.
    wire [PTR_W-1:0] wq2_bin  = gray2bin(wq2_wptr);
    wire [PTR_W-1:0] inv_base = rptr_bin + {{(PTR_W-1){1'b0}}, rpop};

    // flush_entry pulses for exactly one rclk per restart, also on a
    // read-side reset (flush_entry is then coincident with rrst_i, so it must
    // not be masked by it).
    always @(posedge rclk) begin
        inv_valid <= flush_entry;
        if (flush_entry) begin
            inv_begin <= inv_base;
            inv_count <= wq2_bin - inv_base;
        end
    end

endmodule

`default_nettype wire
