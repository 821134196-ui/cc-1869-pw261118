# async_fifo — 双时钟 FIFO 与两端复位交接

可综合的异步 FIFO（64 项），读写时钟相互独立，任一端可独立复位。复位通过跨时钟域
"换代（generation restart）"四相握手完成交接，保证：

1. **确认前不接纳新写**：从复位断言到读端确认完成（`wrdy=0` 贯穿整个交接），
   写端不接纳任何新写。
2. **已完成握手的数据不得重发**：读指针只向前；换代只重定基指针，从不清空存储，
   已交付的样本恢复后不会交付第二遍。
3. **未完成的旧代数据记录失效范围**：已写未交付的旧代数据被作废，读端输出
   `inv_valid/inv_begin/inv_count` 记录失效范围（一个 rclk 脉冲）。
4. **交接当拍的在读数据算已交付**：flush 生效当拍正在完成的读（in-flight read）
   正常交付、不计入失效范围；新代首批数据交接完成后可立即到达，不要求读侧空闲。

正常工作时读、写均为每拍一项（FWFT 读口）。综合全部为边沿触发逻辑，**无锁存器**
（yosys `select -assert-count 0 t:$dlatch` 断言通过）。

## 目录

```
rtl/async_fifo.v        可综合 RTL（Verilog-2001）
tb/tb_async_fifo.v      自检 testbench（无需板卡/外部波形）
sim/run_iverilog.bat    Windows 仿真（Icarus Verilog，5 组时钟配置 + 波形核对）
sim/check_wave.py      VCD 波形协议检查器（纯 Python 标准库）
sim/run_xsim.bat        Windows 仿真（Vivado xsim）        —— 本机未验证
sim/run_questa.bat      Windows 仿真（Questa/ModelSim）    —— 本机未验证
sim/run_iverilog.sh     本机参考仿真脚本（Linux）
syn/synth_yosys.ys      yosys 综合 + 无锁存器断言
syn/run_yosys_synth.bat Windows 综合（yosys）
syn/synth_vivado.tcl    Vivado 综合（out-of-context）      —— 本机未验证
syn/run_vivado_synth.bat
```

## 接口

| 信号 | 域 | 方向 | 说明 |
|---|---|---|---|
| `wclk/wrst_n` | 写 | in | 写时钟 / 写复位（异步断言、同步释放，低有效） |
| `winc/wdata` | 写 | in | 写请求 / 写数据 |
| `wfull` | 写 | out | 满（64 项） |
| `wrdy` | 写 | out | 本拍可写（非满且复位交接已完成）；写入生效 = `winc && wrdy` |
| `rclk/rrst_n` | 读 | in | 读时钟 / 读复位（异步断言、同步释放，低有效） |
| `rinc` | 读 | in | 读请求（FWFT：队头数据已在 `rdata` 上） |
| `rdata/rempty` | 读 | out | 读数据 / 空 |
| `rflush` | 读 | out | 读侧处于复位交接中（读被阻塞） |
| `inv_valid` | 读 | out | 失效记录脉冲（每次换代一个 rclk） |
| `inv_begin` | 读 | out | 失效范围起点（二进制读指针值，不含交接当拍已交付项） |
| `inv_count` | 读 | out | 失效项数，范围即 `[inv_begin, inv_begin+inv_count)` |

参数：`DATA_W`（默认 16）、`ADDR_W`（默认 6，即 64 项）。

## 复位交接协议

三条跨域信号（均经两级触发器同步）：

- `wreq`（写→读）：请求换代。任一复位断言即置位；读端确认且无未决复位时撤下。
- `r2w_ack`（读→写）：= `rflush`，读侧已重定基。
- `r2w_req`（读→写）：读复位请求（`rrst_i | rreq_hold`），保持到写端响应为止，
  因此任意时钟比下请求都不会丢失。

时序（写复位为例）：

```
wrst_n 断言 → wreq=1(异步) → wrdy=0，写指针保持旧值
  →(2 rclk)→ 读端 wreq_r=1：flush_entry 当拍允许最后一笔在读完成，
             记录 inv_begin=rptr(+in-flight)、inv_count=wq2_wptr−inv_begin，
             rptr←0，指针同步器钳 0，r2w_ack=1
  →(2 wclk)→ 写端 rack_w=1：wptr←0（重定基），wreq←0
  →(2 rclk)→ 读端撤 ack；→(2 wclk)→ w_busy=0，wrdy=1，立即接纳新写
```

读复位对称：读端先本地重定基并记录失效范围，再经 `r2w_req` 让写端走同一套
换代流程。关键设计点：**写指针不在复位断言时清零**，而是保持到读端确认
（`w_rebase = rack_w & ~w_restart`），否则读端来不及采样旧写指针，失效范围
就记不准；**存储阵列从不清空**，只动指针，所以新代数据到达时读侧即使在交付
最后一个已确认结果也无需"清队列腾位置"。

已知边界：读复位时，复位断言后、写端收到请求前（≤2 个 wclk）被接纳的写会随
换代作废，读端失效记录不含这部分（跨域固有延迟）；testbench 在复位前静默写
若干拍，故检查为精确相等。

## 自检 testbench

- 时钟：`+WCLK_PS/+RCLK_PS/+WPHASE_PS/+RPHASE_PS` plusargs 独立设置周期与相位；
  `+DUMP=1` 输出 VCD。
- 写端发连续样本号（跨代连续），写使能 = `wr_go && wrdy`（`wrdy` 一恢复当拍即写）；
  读使能 = `rd_go && ~rempty`（非空即读，每拍一项）。
- 监视器完全由握手记录重建期望流：接纳的写入队、完成的读出队比对、
  `inv_valid` 时校验 `inv_begin==换代以来已读数`、`inv_count==队列中旧代项数`
  后清空旧代。任何重发/丢失/错序都会变成数据失配或下溢。
- 场景：P0 启动错相释放；P1 填满 64、满标志、溢出尝试、读 10；P2 写复位撞在
  读确认之前（读空闲）；P3 写复位撞在读确认当拍（连续读，flush 当拍有在途读），
  新代允许后立即写；P4 读复位对称交接；P5 满队列（64/64）触发复位，恢复后
  64 拍连写 + 64 拍连读测吞吐。

## Windows 下的仿真与综合

```bat
rem 仿真（三选一）
sim\run_iverilog.bat
sim\run_xsim.bat
sim\run_questa.bat

rem 综合（无锁存器检查）
syn\run_yosys_synth.bat
syn\run_vivado_synth.bat
```

波形核对：第 4 组配置（wclk 10 ns / rclk 7 ns 错相）生成 `tb_async_fifo.vcd`，
`sim/check_wave.py`（纯 Python 标准库）在波形上独立验证协议性质，不依赖
Verilog 监视器：

- 错相复位：3 次写复位 + 1 次读复位断言点均不在时钟沿上（打印实际相位）；
- 复位/交接期间 `wrdy==0`，无任何写被接纳；
- 写指针在复位断言时保持旧值、交接完成前归 0（延迟重定基）；
- 4 次 `inv_valid` 各恰为 1 个 rclk 宽，失效范围 `[begin, begin+count)` 有界；
- 至少一次 flush 当拍伴有在途读（读出恰好握手）；
- 全部 142 次读的样本号两两不同（任何重发都会暴露）；
- 恢复后写、读各 64 拍连续握手（每拍一项）。

人工看波形时建议观察：`dut.wreq`、`dut.rflush`、`dut.wptr_gray/wq2_wptr`、
`dut.rptr_gray/rq2_rptr`、`inv_valid/inv_begin/inv_count`、`winc/wrdy`、
`rinc/rempty/rdata`。

## 本机验证状态

| 项目 | 工具 | 状态 |
|---|---|---|
| 仿真 5 组配置（同频错相、读慢、写慢、读快、7:11） | Icarus Verilog 11.0 | ✅ 全部 TEST PASSED |
| 波形协议核对（错相复位/交接时序/在途读/不重发/吞吐） | check_wave.py + Python 3 | ✅ WAVE CHECK PASSED |
| 综合无锁存器（`select -assert-count 0 t:$dlatch`） | Yosys 0.23 | ✅ 通过，`check` 0 problems |
| xsim / Questa 仿真脚本 | — | ⚠️ 本机无此工具，未验证 |
| Vivado 综合脚本 | — | ⚠️ 本机无此工具，未验证 |

使用约束：上电时 `wrst_n`、`rrst_n` 均须断言若干拍（启动即走一遍换代握手）；
复位期间两端时钟需保持运行。
