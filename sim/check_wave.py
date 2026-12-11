#!/usr/bin/env python3
# Waveform-level protocol check for the async_fifo testbench VCD.
#
# Independent of the Verilog monitor: parses tb_async_fifo.vcd and verifies
# the reset-handoff protocol directly on the waveforms:
#   1. skewed-phase resets     - reset assertions land off the clock edges
#   2. no writes during handoff- wrdy==0 whenever wrst_n asserted or w_busy
#   3. delayed write-ptr rebase- wptr keeps its final value at reset assertion,
#                                is 0 by the time the handoff completes
#   4. invalidation record     - exactly 4 inv_valid pulses, each 1 rclk wide,
#                                range within [0,128), count within [0,64]
#   5. read exactly on handshake- at least one flush with an in-flight read
#                                on the inv_valid cycle
#   6. no sample delivered twice- all read data values unique (samples are
#                                globally unique consecutive numbers)
#   7. throughput              - 64 consecutive write clocks and 64 consecutive
#                                read clocks with a handshake every cycle
#
# Usage: python3 check_wave.py [tb_async_fifo.vcd]
# Exit 0 and "WAVE CHECK PASSED" on success, 1 otherwise.

import sys
import bisect

WCLK_PS = 10000   # must match the +DUMP=1 run configuration
RCLK_PS = 7000


def parse_vcd(path):
    """Return dict: full signal name -> (times[], values[]). Values int or None(x/z)."""
    sigs = {}
    id2name = {}
    scope = []
    cur_t = 0
    with open(path, "r") as f:
        for line in f:
            line = line.strip()
            if not line:
                continue
            if line.startswith("$scope"):
                scope.append(line.split()[2])
            elif line.startswith("$upscope"):
                scope.pop()
            elif line.startswith("$var"):
                tok = line.split()
                # $var <type> <size> <id> <name> [bitselect] $end
                # one id may be aliased by several $var names (iverilog
                # merges identical nets) -> keep a list of names per id
                sid, name = tok[3], tok[4]
                full = ".".join(scope + [name])
                id2name.setdefault(sid, []).append(full)
                sigs.setdefault(full, ([], []))
            elif line.startswith("#"):
                cur_t = int(line[1:])
            elif line[0] in "01xXzZ":
                val = None if line[0] in "xXzZ" else int(line[0])
                for full in id2name.get(line[1:], ()):
                    t, v = sigs[full]
                    t.append(cur_t)
                    v.append(val)
            elif line[0] in "bB":
                bits, sid = line[1:].split()
                val = None if any(c in "xXzZ" for c in bits) else int(bits, 2)
                for full in id2name.get(sid, ()):
                    t, v = sigs[full]
                    t.append(cur_t)
                    v.append(val)
    return sigs


class Sig:
    def __init__(self, times, vals):
        self.t = times
        self.v = vals

    def at(self, time):
        i = bisect.bisect_right(self.t, time) - 1
        return self.v[i] if i >= 0 else None

    def edges(self, rise=True):
        out = []
        for i in range(1, len(self.t)):
            a, b = self.v[i - 1], self.v[i]
            if a is None or b is None:
                continue
            if rise and a == 0 and b == 1:
                out.append(self.t[i])
            if not rise and a == 1 and b == 0:
                out.append(self.t[i])
        return out


def main():
    path = sys.argv[1] if len(sys.argv) > 1 else "tb_async_fifo.vcd"
    sigs = parse_vcd(path)

    def get(name):
        for cand in ("tb_async_fifo." + name, "tb_async_fifo.dut." + name):
            if cand in sigs:
                return Sig(*sigs[cand])
        raise KeyError("signal not found: " + name)

    wclk, rclk = get("wclk"), get("rclk")
    wrst_n, rrst_n = get("wrst_n"), get("rrst_n")
    winc, wrdy = get("winc"), get("wrdy")
    rinc, rempty, rdata = get("rinc"), get("rempty"), get("rdata")
    inv_valid, inv_begin, inv_count = get("inv_valid"), get("inv_begin"), get("inv_count")
    w_busy, wptr_bin = get("w_busy"), get("wptr_bin")

    wpos = wclk.edges(True)   # wclk rising edges
    rpos = rclk.edges(True)   # rclk rising edges
    errors = []

    def check(cond, msg):
        print(("  ok   " if cond else "  FAIL ") + msg)
        if not cond:
            errors.append(msg)

    # ---- 1. skewed-phase resets -------------------------------------------
    wfalls = wrst_n.edges(False)
    rfalls = rrst_n.edges(False)
    wphases = sorted({t % WCLK_PS for t in wfalls})
    rphases = sorted({t % RCLK_PS for t in rfalls})
    print("reset assertions: wrst_n x%d phases(ps)=%s  rrst_n x%d phases(ps)=%s"
          % (len(wfalls), wphases, len(rfalls), rphases))
    check(len(wfalls) == 3 and len(rfalls) == 1,
          "3 write resets + 1 read reset after startup")
    check(any(p != 0 for p in wphases) and any(p != 0 for p in rphases),
          "reset assertions are phase-skewed (off the clock edges)")

    # ---- 2. no write accepted during reset / handoff -----------------------
    bad = [t for t in wpos
           if (wrst_n.at(t - 1) == 0 and wrdy.at(t - 1) != 0)
           or (w_busy.at(t - 1) == 1 and winc.at(t - 1) == 1 and wrdy.at(t - 1) == 1)]
    check(not bad, "wrdy==0 and no write accepted while wrst_n asserted / handoff busy")

    # ---- 3. delayed write-pointer rebase -----------------------------------
    ok3 = True
    for tf in wfalls:
        w_before = wptr_bin.at(tf - 1)
        first_pos = next(t for t in wpos if t > tf)
        if wptr_bin.at(first_pos - 1) != w_before:
            ok3 = False
        t_done = next(t for t in wpos if t > tf and w_busy.at(t - 1) == 0)
        if wptr_bin.at(t_done - 1) != 0:
            ok3 = False
    check(ok3, "wptr holds final old-generation value at reset, rebased to 0 by handoff end")

    # ---- 4. invalidation record pulses -------------------------------------
    iv_rise = inv_valid.edges(True)
    iv_fall = inv_valid.edges(False)
    print("inv_valid pulses at:", iv_rise)
    ok4 = len(iv_rise) == 4 and len(iv_fall) == 4
    for tr, tf_ in zip(iv_rise, iv_fall):
        b, c = inv_begin.at(tr), inv_count.at(tr)
        print("  flush @%d: begin=%d count=%d width=%d ps" % (tr, b, c, tf_ - tr))
        ok4 &= (tf_ - tr == RCLK_PS) and (b + c <= 128) and (0 < c <= 64)
    check(ok4, "4 invalidation records, 1 rclk wide, ranges within bounds")

    # ---- 5. read exactly on the handshake cycle -----------------------------
    inflight = [t for t in iv_rise if rinc.at(t - 1) == 1 and rempty.at(t - 1) == 0]
    check(len(inflight) >= 1,
          "in-flight read on the flush-entry cycle exercised (%d of 4 flushes)" % len(inflight))

    # ---- 6. no sample delivered twice ---------------------------------------
    reads = [rdata.at(t - 1) for t in rpos
             if rinc.at(t - 1) == 1 and rempty.at(t - 1) == 0]
    check(None not in reads, "no X on any delivered read data")
    check(len(reads) == len(set(reads)),
          "no sample delivered twice (%d reads, all unique)" % len(reads))

    # ---- 7. throughput: 1 item per clock, 64 deep ---------------------------
    def streak(pos, cond):
        best = cur = 0
        for t in pos:
            if cond(t - 1):
                cur += 1
                best = max(best, cur)
            else:
                cur = 0
        return best

    wstreak = streak(wpos, lambda t: winc.at(t) == 1 and wrdy.at(t) == 1)
    rstreak = streak(rpos, lambda t: rinc.at(t) == 1 and rempty.at(t) == 0)
    print("longest streaks: writes %d wclk, reads %d rclk" % (wstreak, rstreak))
    check(wstreak >= 64, "post-recovery write throughput: 64 accepts in 64 wclk")
    check(rstreak >= 64, "post-recovery read throughput: 64 reads in 64 rclk")

    print("-" * 60)
    if errors:
        print("WAVE CHECK FAILED: %d error(s)" % len(errors))
        return 1
    print("WAVE CHECK PASSED")
    return 0


if __name__ == "__main__":
    sys.exit(main())
