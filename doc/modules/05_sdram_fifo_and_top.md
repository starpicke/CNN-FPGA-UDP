# SDRAM、异步 FIFO 与顶层时钟连接

本文说明当前版本中 `sdram_top` 及其子模块的工作原理、读写握手、地址/突发组织方式，以及 `eth_sdram_lcd` 顶层的时钟、复位和 100/1000 Mbps 选择。文中的数值来自当前工程的 RTL、仿真回归和 Quartus 18.0 成果；当前没有连接真实 FPGA 板，因此吞吐量和时序结论仍属于仿真/STA 预测。

## 先建立直觉：为什么 SDRAM 前后都要 FIFO

UDP 接收、SDRAM 控制器和 LeNet 加速器并不都用同一个时钟，也不会永远以同样速度工作。直接把它们硬连起来，就像让三条速度不同的传送带首尾相接，快的一端很容易把慢的一端淹没，慢的一端也可能拿不到数据。

FIFO 是中间的缓冲区：

```text
上传方向：UDP 接收域 -> 写 FIFO -> SDRAM 控制域 -> SDRAM
推理方向：SDRAM -> SDRAM 控制域 -> 读 FIFO -> 加速器域
```

写 FIFO 满时，UDP 应用不能继续假装写入；读 FIFO 空时，加速器不能继续假装读到权重。这两个条件是数据不丢、不重复的底线。

### SDRAM 像仓库，burst 像整箱搬运

SDRAM 不是给一个地址就能立即拿到一个 word。它需要激活行、等待、读写、预充电，还要定期刷新。如果每次只搬一个 16-bit word，准备动作占比太高，所以控制器按固定长度 burst 连续搬一批 word。

当前模型镜像补齐为 31,232 个 16-bit word，正好是 122 个 `256-word` burst：

```text
31,232 = 122 × 256
```

其中只有前 31,041 个 word 是加速器真正消费的 record，其余 191 个是 burst 对齐 padding。SDRAM 负责原样存取，不知道哪个是 bias、multiplier 或 weight；这些语义由加速器 loader 解释。

### 非 show-ahead FIFO 到底是什么意思

“非 show-ahead”表示队首数据不会在没有读请求时提前摆到输出口。一个最简时序是：

```text
周期 N 边沿前：rd_empty=0，使用者拉高 rd_en
周期 N 边沿：  FIFO 接受 pop，开始把该 word 更新到 rd_data
周期 N+1：     使用者根据延迟后的 valid 捕获 rd_data
```

所以 `rd_en` 的含义是“现在申请弹出一个字”，不是“当前 `rd_data` 已经可用”。`lenet_accel` 用 `load_capture_valid <= rd_en` 延迟一拍，正是为了匹配这个语义。若在 `rd_en` 同一拍直接消费旧 `rd_data`，最常见的结果就是第一字重复、后续全部错一位。

### 一次权重读取的白话流程

1. 一帧开始前，加速器脉冲 `rd_load`，把 SDRAM 读地址和读 FIFO 清回起点。
2. 等待跨时钟域的清空动作传播完成，再拉高 `rd_valid` 表示允许预取。
3. SDRAM 侧发现读 FIFO 空间足够，于是发起一个 burst。
4. 每个 `sdram_rd_ack` 对应一个返回 word，并把它写入读 FIFO。
5. 加速器看到 `rd_empty=0` 才发 `rd_en`，下一拍捕获 word。
6. loader 只消费 31,041 个有效 word；突发尾部 padding 留在 FIFO，下一帧再由 `rd_load` 丢弃。

这里“清回起点”很重要，因为网络每帧推理都要从模型的第一个 record 开始读取，不是接着上一帧的尾部继续。

### 写优先于读的取舍

仲裁器在写 FIFO 积累够一个 burst 时优先写 SDRAM，否则才补充读 FIFO。这样可降低 UDP 上传期间写 FIFO 溢出的风险。代价是上传模型时不适合同时做推理，因此应用层会阻止冲突的 `WGHT`；正常流程是先完整上传模型，再开始逐帧推理。

### 三组握手不要混在一起

| 信号组 | 所在边界 | 正确理解 |
|---|---|---|
| `wr_en/full` | UDP → 写 FIFO | `en && !full` 才真的接受一个上传 word |
| `*_req/*_ack` | FIFO 控制 → SDRAM 控制器 | req 请求一整个事务，ack 标记其中的数据周期 |
| `rd_en/empty` | 读 FIFO → 加速器 | `en && !empty` 才 pop，数据下一拍捕获 |

调试错位时，应先确认每一层的“接受事件”到底是哪一个时钟沿，再数 word；不能只看 data 总线似乎出现了某个值。

### 哪些结论仿真还不能给出

当前核心回归使用行为 FIFO 代替真实 SDRAM 芯片。它能证明 word 顺序和握手逻辑，却不能证明板上 SDRAM 的初始化、刷新、CAS 延迟、双向数据线换向和 PCB 时序全部正确。正式上板还需要芯片 behavioral model、完整 I/O delay 约束和实测波形。

## 1. 系统位置与数据流

SDRAM 的主要用途是保存通过 UDP 上传的 LeNet 权重。上传端是 `gmii_rx_clk` 域，推理端是 100 MHz `clk_100m` 域；SDRAM 控制器本身也运行在 100 MHz `ref_clk` 域。顶层的关系可以概括为：

```mermaid
flowchart LR
    U[UDP 接收\n gmii_rx_clk] --> A[lenet_udp_app\n解析/上传握手]
    A --> WF[wrfifo\n16-bit × 1024\n异步 FIFO]
    WF --> FC[sdram_fifo_ctrl\n地址/请求仲裁]
    FC --> SC[sdram_controller\n初始化/刷新/工作 FSM]
    SC --> PHY[SDRAM 芯片\n命令、地址、16-bit 数据]
    PHY --> SC
    SC --> RF[rdfifo\n16-bit × 1024\n异步 FIFO]
    RF --> L[lenet_accel\nclk_100m 读权重]
    L -->|rd_en / rd_load / rd_valid| FC
```

模块职责如下。

| 模块 | 作用 | 关键时钟/接口 |
|---|---|---|
| `rtl/sdram/sdram_top.v` | 连接 FIFO 控制和 SDRAM 控制器，并把 `out_clk` 输出到芯片 | `ref_clk`、`out_clk`、写/读用户时钟 |
| `sdram_fifo_ctrl.v` | 产生突发读写请求、维护线性地址、把 FIFO 水位转换为请求 | `clk_ref` |
| `wrfifo.v` | 上传数据从 UDP 时钟域跨到 SDRAM 参考时钟域 | `wrclk=gmii_rx_clk`、`rdclk=clk_100m` |
| `rdfifo.v` | SDRAM 读回数据从参考时钟域跨到推理时钟域 | `wrclk=clk_100m`、`rdclk=clk_100m` |
| `sdram_controller.v` | 把用户请求拆成 SDRAM 命令、延迟和数据周期 | `clk=ref_clk` |
| `sdram_ctrl.v` | 上电初始化、自动刷新和工作状态机 | 100 MHz |
| `sdram_cmd.v` | 根据状态输出 `CS/RAS/CAS/WE/BA/A` | 100 MHz |
| `sdram_data.v` | 控制双向 `sdram_data` 三态、写数据寄存和读数据采样 | 100 MHz |

## 2. 顶层端口和当前存储布局

`rtl/eth_sdram_lcd.v` 中的实例化参数是：

```verilog
.wr_min_addr(24'd0),     .wr_max_addr(24'd31232), .wr_len(10'd256),
.rd_min_addr(24'd0),     .rd_max_addr(24'd31232), .rd_len(10'd256)
```

这里的地址计数单位是 16-bit SDRAM word，虽然部分原始注释仍写成“字节”。因此：

- 当前镜像范围为 31,232 words，即 62,464 bytes；
- 有效部署记录为 31,041 words；
- 尾部补齐到 31,232 words，以便完整覆盖 256-word 突发边界；
- 一次控制器突发是 256 words（512 bytes），地址在每个突发完成后增加 `wr_length` 或 `rd_length`；
- `sdram_pingpang_en` 当前顶层固定为 `1'b0`，所以写地址和读地址到达最大范围后回到各自的最小地址，而不是切换 bank 做乒乓缓冲。

权重记录的具体打包顺序由部署工具和 `lenet_accel` loader 约定：记录先给 bias 高/低 16-bit，再给 Q24 乘数，随后按两个 INT8 权重合并成 16-bit word。SDRAM 子系统只保证这些 word 按序存取，不解释记录内容；解释和校验由加速器完成。

## 3. 双时钟 FIFO 的实现

`wrfifo` 和 `rdfifo` 都是 Quartus/Altera `dcfifo`，宽度 16、深度 1024、使用 EAB/M9K，`lpm_showahead="OFF"`。因此 FIFO 是“非 show-ahead”语义：在读请求被接受的时钟沿，数据才更新到 `q`，下一个时序阶段才能安全捕获该数据。

### 写通道

1. `lenet_udp_app` 在 `gmii_rx_clk` 域产生 `sdram_wr_en` 和 `sdram_wr_data`。
2. `sdram_fifo_ctrl` 把它们接到 `wrfifo.wrclk/wrreq/data`。
3. SDRAM 参考时钟域看到 `wrf_use`；当 `wrf_use >= wr_length` 且初始化已完成时，产生 `sdram_wr_req`。
4. 控制器在写突发期间产生 `sdram_wr_ack`。每一个有效 ack 对应一个待写 word，作为 `wrfifo.rdreq`，数据出现在 `sdram_din`。
5. 一个突发结束后，`sdram_fifo_ctrl` 检测 ack 的下降沿，递增写地址；到达 `wr_max_addr-wr_length` 后回到 `wr_min_addr`。

`wr_full` 直接反馈给 UDP 应用，用来阻止上传端继续向满 FIFO 写入；`wr_idle` 表示初始化完成、写 FIFO 为空且没有进行中的写请求/响应，可作为一次上传事务完成的参考。

### 读通道

1. `sdram_fifo_ctrl` 在 `sdram_read_valid` 同步到参考域后，若 `rdf_use < rd_length`，产生 `sdram_rd_req`。
2. 控制器在每个读突发的数据周期产生 `sdram_rd_ack`；该信号作为 `rdfifo.wrreq`，把 `sdram_dout` 写入读 FIFO。
3. `rdfifo` 的用户侧由 `clk_read` 读出，`rd_empty` 反馈给加速器。
4. `lenet_accel` 只在 `loader_active && !rd_empty` 且尚未达到本记录请求数时产生 `rd_en`。由于是非 show-ahead FIFO，RTL 用 `load_capture_valid <= rd_en` 延迟一个时钟捕获 `rd_data`，同时允许每拍发出一个新请求。
5. 一帧 1024 个像素复制结束后，`lenet_accel` 先脉冲 `rd_load` 清空读 FIFO，再等待跨域复位传播，之后开启权重预取。这样可以丢弃上一轮突发尾部的填充数据，避免下一帧权重记录错位。

`rd_en` 由当前 `!rd_empty` 组合门控，避免在最后一个 word 消耗后又留下一个已经注册的无效 pop。仿真 testbench 对 `rd_en && rd_empty` 直接报错；正常和人为断供场景均应满足该不变量。

## 4. 请求仲裁、地址和握手时序

`sdram_fifo_ctrl` 的请求优先级是写高于读：

```text
初始化未完成                  -> 不发请求
wrf_use >= wr_length           -> sdram_wr_req=1，sdram_rd_req=0
否则 rdf_use < rd_length
  且同步后的 sdram_read_valid -> sdram_rd_req=1
否则                          -> 两者为 0
```

写优先级用于避免上传 FIFO 长时间积压导致模型丢失。控制器只接受 `sdram_init_done` 之后的请求。`sdram_wr_req`/`sdram_rd_req` 是保持型请求，状态机从 `W_IDLE` 进入 `W_ACTIVE` 后执行一次完整突发；`sdram_wr_ack`/`sdram_rd_ack` 是按数据周期给出的响应脉冲/窗口，不是跨事务的 ready 电平。

`sdram_fifo_ctrl` 在 `clk_ref` 中使用两级寄存器：

- `wr_ack_r1/r2`、`rd_ack_r1/r2` 检测响应下降沿，作为地址递增的“突发完成”事件；
- `wr_load_r1/r2`、`rd_load_r1/r2` 检测 `wr_load/rd_load` 上升沿，分别复位起始地址；
- `read_valid_r1/r2` 将读许可同步到参考域；
- `wr_load_flag`/`rd_load_flag` 同时作为两个 FIFO 的异步清零条件之一。

这种接口的使用要点是：请求端必须保持请求直到控制器开始处理，不能把 ack 当作一个与用户时钟同步的 ready；地址和 burst 长度必须在请求期间保持稳定；`wr_load`/`rd_load` 应为足够宽的脉冲，并在复位后等待两级同步和 FIFO 清空完成。

## 5. SDRAM 初始化、刷新和命令

`sdram_ctrl` 上电后在 100 MHz 参考时钟计数 20,000 拍（约 200 us），依次执行：

1. `I_PRE`：全 bank 预充电；
2. `I_AR`/`I_TRF`：自动刷新并等待，初始化阶段共 8 次；
3. `I_MRS`/`I_TRSC`：装载模式寄存器；当前 CAS latency 为 3，顺序突发，突发长度设为 page burst；
4. `I_DONE`：置位 `sdram_init_done`，允许读写。

正常工作时 `cnt_refresh` 每 781 个 100 MHz 周期提出刷新请求，工作状态机在空闲时转入 `W_AR/W_TRFC`。工作事务的状态序列为：

```text
W_IDLE -> W_ACTIVE -> W_TRCD ->
  读: W_READ -> W_CL -> W_RD -> W_PRE -> W_TRP -> W_IDLE
  写: W_WRITE -> W_WD -> W_TWR -> W_PRE -> W_TRP -> W_IDLE
刷新: W_AR -> W_TRFC -> W_IDLE
```

`sdram_cmd` 将状态映射为标准 SDRAM 命令。地址映射为 `BA=sys_addr[23:22]`、行地址 `sys_addr[21:9]`、列地址 `sys_addr[8:0]`。读命令进入 `W_READ`，经过 CAS latency 后在 `W_RD` 采样；写命令在 `W_WRITE/W_WD` 期间驱动数据。`sdram_data` 只有写状态才打开三态输出，读状态保持高阻并在 `W_RD` 采样外部总线。

## 6. 顶层时钟和复位

`eth_sdram_lcd` 的时钟关系如下：

| 时钟 | 来源 | 用途 |
|---|---|---|
| `sys_clk` | 板级输入，SDC 约束 20 ns | PLL、KEY0 消抖和速度状态 |
| `clk_100m` | `pll_clk.c0` | LeNet、SDRAM `ref_clk`、读 FIFO 用户侧 |
| `clk_100m_shift` | `pll_clk.c1` | 直接驱动 SDRAM `sdram_clk`，用于相位裕量 |
| `clk_50m` | `pll_clk.c2` | 当前顶层保留的 PLL 输出 |
| `eth_rxc` | PHY RGMII 输入 | 100M 原始接收或 1G PLL 输入 |
| `eth_rxc_1g_shift` | `rgmii_rx_pll` | 1G 180° 移相采样时钟 |
| `gmii_rx_clk` | `gmii_to_rgmii` 选择 | UDP parser、上传 FIFO 写侧 |

复位按以下顺序释放：

```text
sys_rst_n & pll_locked -> rst_n
rst_n & eth_link_rst_n -> link_domains_async_n
link_domains_async_n  -> gmii_rx_clk 域两级 udp_reset_pipe
link_domains_async_n  -> clk_100m 域两级 accel_reset_pipe
```

PLL 未锁定时系统保持复位。速度切换时，`eth_speed_ctrl` 让 `eth_link_rst_n` 保持低电平约 100 ms；两个业务域使用各自时钟完成异步断言、同步释放，清除 UDP、加速器、FIFO 和 SDRAM 控制状态。切换速度会丢弃当前未完成的模型/帧事务，主机必须重新上传权重。

## 7. KEY0 速度选择

`eth_speed_ctrl` 在 `sys_clk` 域使用两级同步器 `key_meta/key_sync`，只有 KEY0 保持稳定达到 `DEBOUNCE_CYCLES` 才认定为一次按键。默认 `speed_1000=0`（100 Mbps）；有效按下后翻转到 1 Gbps 或 100 Mbps，并把 `reset_count` 装载为 `RESET_CYCLES`。默认板级参数是 1,000,000 拍消抖和 5,000,000 拍复位；若 `sys_clk=50 MHz`，后者约为 100 ms。

100 Mbps 使用原始 PHY 25 MHz 时钟在下降沿分频得到 12.5 MHz byte clock；1 Gbps 使用 PHY 输入的 180° 移相 PLL 时钟。`gmii_to_rgmii` 选择同一模式下的接收、发送时钟和数据通道，LED0/LED1 显示当前模式（代码中的 LED 为低有效板级信号）。

## 8. 资源、时序和硬件风险

当前 Quartus 18.0 / Cyclone IV E `EP4CE10F17C8` 成果摘要如下：

| 指标 | 当前结果 |
|---|---:|
| Logic Elements | 8,098 / 10,320（78%） |
| Combinational functions | 6,594 |
| Dedicated registers | 4,770 |
| M9K / memory bits | 44 blocks / 235,008 bits（55%） |
| 9-bit embedded multipliers | 16 / 46 |
| PLL | 2 / 2 |
| 引脚 | 59 / 180 |

慢速 1200 mV、85°C 模型的 post-fit STA 为：100 MHz 加速器域 setup slack `+0.318 ns`，125 MHz RGMII PLL 域 setup slack `+0.342 ns`，全设计最坏 hold slack `+0.099 ns`，TNS `0.000 ns`。这是“有约束的内部时序路径”结论，不等于外部 SDRAM 已完成板级时序 sign-off。

当前 `eth_sdram_lcd.sdc` 约束了 `sys_clk` 20 ns、`eth_rxc` 8 ns，使用 `derive_pll_clocks/derive_clock_uncertainty`，并将系统 PLL 域和 PHY 恢复域声明为异步；同时屏蔽了原始/移相时钟之间不可能同时活跃的 mux crossing。这些约束解释了内部 STA 的有效性，但仍存在以下硬件风险：

- SDRAM `sdram_clk` 是 `clk_100m_shift` 的顶层输出，工程没有针对 SDRAM 芯片输入的 `set_output_delay`、数据/地址线的板级走线延迟、SDRAM tSU/tH 和时钟偏斜约束；
- `sdram_data[15:0]` 是未建模的外部双向总线，当前报告没有 SDRAM 芯片模型参与 setup/hold sign-off；
- STA 报告仍列出 24 个 unconstrained input ports、46 个 unconstrained output ports，以及 999/98 条 unconstrained input/output port paths；这些通常是未指定外部 I/O delay 的结果，不能用内部 slack 代替；
- 两个 PLL 已全部使用（2/2），更改时钟方案需要重新评估资源和相位关系；
- `dcfifo` 使用 Cyclone II 时代的 Altera megafunction 包装，迁移器件或工具版本时应重新生成并验证 FIFO 的同步器、清零和 RAM 推断。

正式上板前，应按实际 SDRAM 型号补充时钟/输出/输入延迟约束，使用 SDRAM behavioral model 检查初始化、刷新、读写 turnaround 和 burst stop，并用示波器/逻辑分析仪测量 `sdram_clk` 与数据总线相位。当前文档和报告不能宣称已经过真实 FPGA 板验证。
