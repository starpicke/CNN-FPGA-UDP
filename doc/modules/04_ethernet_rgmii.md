# 以太网、ARP、UDP 与 100M/1G RGMII 数据通路

本文说明当前工程从 PHY RGMII 引脚到 UDP 应用接口的实现。对应代码包括 [`rtl/eth_top/eth_top.v`](../../rtl/eth_top/eth_top.v)、[`rtl/eth_top/eth_ctrl.v`](../../rtl/eth_top/eth_ctrl.v)、[`rtl/eth_top/gmii_to_rgmii/gmii_to_rgmii.v`](../../rtl/eth_top/gmii_to_rgmii/gmii_to_rgmii.v)、`rgmii_rx.v`、`rgmii_rx_1g.v`、`rgmii_tx.v`，以及 `eth_top/arp` 和 `eth_top/udp` 子目录。验证入口为 [`sim/rgmii_100m_tb.v`](../../sim/rgmii_100m_tb.v) 与 [`sim/rgmii_1g_tb.v`](../../sim/rgmii_1g_tb.v)。

## 先建立直觉：这些协议是一层层“拆信封”

PC 发来的图片数据不会直接出现在 LeNet 模块门口。线路上的每一包数据外面套着多层头部，接收端要从外到内逐层检查和剥离：

```text
RGMII 电气接口
  -> Ethernet 帧：看目的 MAC、帧类型、CRC
  -> IPv4 包：看目的 IP、协议号、长度
  -> UDP 报文：看端口、payload 长度
  -> 应用 payload：WGHT / IMGP / ...
```

可以把 MAC 当作“同一局域网内的设备地址”，IP 当作“网络地址”，UDP 端口当作“设备里的具体窗口”。只有这些条件匹配，本项目的应用状态机才会看到 payload 字节。

### RGMII 和 GMII 的区别

工程内部的 UDP/ARP 模块更喜欢 GMII：每个有效时钟处理完整 8-bit 字节。开发板 PHY 引脚使用 RGMII：只有 4 条数据线，但在时钟上升沿和下降沿各传 4 bit。接收转换模块要把两个 nibble 重新拼成一个字节，发送转换模块做相反工作。

假设要传字节 `8'hAB`：

```text
GMII 内部：一个周期看到 AB
RGMII 引脚：一个边沿传低 nibble B，另一个边沿传高 nibble A
```

具体哪个边沿对应哪一半由实现和 DDIO 连接规定，不能凭感觉交换；`rgmii_100m_tb` 和 `rgmii_1g_tb` 就在检查这个顺序。

### 100M 和 1G 为什么不只是“把时钟变快”

| 模式 | PHY RGMII 时钟 | 每个时钟两边沿得到 | 内部 byte clock |
|---|---:|---:|---:|
| 100 Mbps | 25 MHz | 一个 4-bit nibble 被重复/分阶段传递 | 约 12.5 MHz |
| 1 Gbps | 125 MHz | 两个不同 nibble，正好组成 1 byte | 125 MHz |

因此两种速率在接收拼接、时钟选择和采样相位上走不同路径。切换时若让旧状态机继续运行，很可能把半个字节或旧包尾部当成新数据，所以工程会主动复位链路相关模块。

### ARP 在这里做什么

以太网真正发送帧需要目标 MAC，但主机通常只知道 FPGA 的 IP。ARP 就是局域网里的“问路”：谁拥有这个 IP，请告诉我你的 MAC。工程既能响应发给板卡 IP 的 ARP 请求，也能从收到的合法包中学习对端 MAC，供后续 UDP 回复使用。

ARP 成功不代表 UDP 应用一定正确；它只说明二层寻址打通。调试时可按层定位：

1. PHY 是否有接收时钟和数据；
2. RGMII 能否还原正确 GMII 字节；
3. ARP 请求是否收到、回复是否发出；
4. IPv4/UDP 长度和校验是否通过；
5. `udp_rec_en/data/pkt_done` 是否形成连续 payload；
6. 最后才看 `lenet_udp_app` 的 magic 和状态。

### 发送方向是谁决定先发什么

ARP 回复和 UDP 结果可能同时想占用同一条 GMII/RGMII 发送通路，`eth_ctrl` 相当于单车道入口的交通灯。它选择一个发送者，让其把整帧发完，再交给下一个；不能在一帧中间切换，否则会拼出一个无效以太网帧。

### 本篇最重要的边界

ModelSim 能验证 nibble/byte 顺序和协议状态机；Quartus 能检查已经约束的 FPGA 内部路径。它们都不能自动证明 PHY 与 FPGA 引脚之间的 PCB 偏斜、输入输出延迟一定满足要求。看到内部 STA 正 slack，只能说“已约束的内部路径通过”，不能直接等同于“网口实板必然稳定”。

## 1. 分层结构

```text
eth_rxc/rx_ctl/rxd[3:0]
              |
              v
   gmii_to_rgmii (DDR捕获、100M组字节、1G选择PLL相移)
              |
       GMII RX byte stream (gmii_rx_clk)
          |                 |
          v                 v
       arp_rx             udp_rx
          |                 |
       arp_tx             udp_tx
          +--------> eth_ctrl <--------+
                       |
                GMII TX byte stream
                       |
              gmii_to_rgmii (DDR发送)
                       |
                 RGMII PHY pins
```

`eth_top` 保留 ARP 用于学习 PC 的 MAC，并把 UDP/ARP 的 GMII 发送数据通过 `eth_ctrl` 选择到同一组 RGMII TX 引脚。ICMP 接口在当前图像处理工程中全部 tie-off，应用层只使用 UDP。

默认网络参数（可在顶层参数覆盖）：

| 项目 | 当前值 |
| --- | --- |
| 板端 MAC | `00:11:22:33:44:55` |
| 板端 IP | `192.168.1.10` |
| 默认 PC MAC | `DES_MAC`，顶层为 `e0:73:e7:f2:d1:f5` |
| 默认 PC IP | `192.168.1.102` |
| UDP 源/目的端口 | 1234 / 1234 |
| EtherType | IPv4 `0x0800` |
| IP protocol | UDP `17` |

ARP 学到 `src_mac/src_ip` 后，`eth_top` 优先使用学习值；未学习到时回退到 `DES_MAC/DES_IP`，这样重新配置 FPGA 后即使 Windows 仍缓存旧 ARP，也能继续发回默认 PC。

## 2. RGMII 与 GMII 的时序关系

RGMII 使用 4-bit 数据和 DDR 控制，在一个时钟的上升沿、下降沿各传半个字节。GMII 侧以 8-bit byte stream 处理，因此 RX 必须将两个 nibble 拼成一个 byte，TX 必须把一个 byte 拆成两个 nibble。当前工程同时支持两种速率：

| 模式 | PHY `eth_rxc` | RGMII 数据 | GMII byte clock | 关键实现 |
| --- | ---: | --- | ---: | --- |
| 100 Mbps | 25 MHz | MII nibble 在两次边沿重复 | 12.5 MHz（由下降沿分频） | `rgmii_rx` 在两个上升沿采低/高 nibble；TX 在每个 nibble 周期重复数据 |
| 1 Gbps | 125 MHz | 上升沿低 nibble、下降沿高 nibble | 125 MHz | `rgmii_rx_1g` 使用 ALTDDIO 输入；RXC 经过 180° PLL 相移后采样 |

注意：这里的 GMII 是协议解析侧的内部字节接口，不是说 100 Mbps PHY 真正以 GMII 速率传输。100M 下原始 RGMII 时钟仍为 25 MHz，数据每个边沿重复一个 MII nibble，外部适配器再产生 12.5 MHz byte clock。

### 2.1 100 Mbps 接收

`rgmii_rx.v` 在 `posedge rgmii_rxc`：

1. `nibble_phase=0` 时保存 `rgmii_rxd` 为 `low_nibble`；
2. 下一个有效上升沿将新 nibble 与保存值拼为 `{high, low}`，产生 `gmii_rxd` 和 `gmii_rx_dv`；
3. `rgmii_rx_ctl` 拉低后先保持 `gmii_rx_dv` 一个保护周期（`end_hold`），确保最后组装出的 byte 能被 12.5 MHz 协议时钟观察到。

`gmii_to_rgmii.v` 的 `byte_clk_100m` 在 `negedge rgmii_rxc` 翻转，因此输出周期为 80 ns、频率 12.5 MHz。数据先在 `negedge gmii_rx_clk` 进入 `rx_dv_half/rxd_half`，再在 `posedge gmii_rx_clk` 进入 `gmii_rx_dv/gmii_rxd`。这两级 retiming 的目的，是把 DDR/MII 捕获和 ARP/UDP 协议解析隔开，避免半周期 hold 压力。

### 2.2 1 Gbps 接收

`eth_top.v` 实例化 `rgmii_rx_pll`，将 125 MHz `eth_rxc` 产生一个相移时钟 `eth_rxc_1g_shift`。当前板级设计按已验证的约 180°（约 4 ns）相移采样：

```verilog
assign core_rst_n = sys_rst_n & link_rst_n &
                    (!speed_1000 | eth_rxc_1g_locked);
assign gmii_rx_clk = speed_1000 ? eth_rxc_1g_shift : byte_clk_100m;
```

PLL 未锁定时 `core_rst_n` 保持低，避免协议状态机在无效 RX 时钟上运行。`rgmii_rx_1g.v` 用厂商 `ddi_x4` 捕获数据的高/低 DDR 半字节，用 `ddi_x1` 捕获 `rx_ctl` 两个边沿；`gmii_rx_dv = rx_ctl_ddr[1] & rx_ctl_ddr[0]`，只有控制线两边都有效才向 GMII 报告完整 byte。

## 3. TX：GMII byte 到 RGMII DDR

`rgmii_tx.v` 使用 `ddo_x4` 和 `ddo_x1` 输出：

- 1G：上升沿输出 `gmii_txd[3:0]`，下降沿输出 `gmii_txd[7:4]`；
- 100M：每个 RGMII 时钟周期只表示一个 MII nibble，低/高 nibble 由 `nibble_phase` 和 `byte_latch` 形成，并在 DDR 两边重复；
- `rgmii_tx_ctl` 的高、低边均由 `gmii_tx_en` 驱动；
- `rgmii_txc` 由 `ddo_x1` 输出高/低交替时钟（100M 传入原始 25 MHz，1G 传入相移后的 125 MHz）。

100M TX 的关键点是 `gmii_tx_en` 低时清除 `nibble_phase`，避免一个发送帧的半字节状态污染下一帧；1G TX 则直接将 GMII byte 拆到两条 DDR 边沿。

## 4. Ethernet/ARP/UDP 解析

### 4.1 `udp_rx`

`udp_rx.v` 是一个逐字节 FSM：

```text
st_idle -> st_preamble -> st_eth_head -> st_ip_head
        -> st_udp_head -> st_rx_data -> st_rx_end -> st_idle
```

它检查：

1. 7 个 `0x55` 前导字节和 `0xD5` SFD；
2. 目的 MAC 是板端 MAC 或广播 `ff:ff:ff:ff:ff:ff`；
3. EtherType 是 `0x0800` IPv4；
4. IPv4 protocol 是 UDP `17`；
5. 目的 IP 是 `192.168.1.10`。

IP 首部长度来自 IHL（按 32-bit word 转成 byte 数），UDP 长度字段减去 8 得到 `data_byte_num`。进入 `st_rx_data` 后每个 GMII byte 拉高 `rec_en`，最后一个数据 byte 同时拉高 `rec_pkt_done` 并输出 `rec_byte_num=data_byte_num`。无效 Ethernet/IP/UDP 包被丢到 `st_rx_end`，直到 `gmii_rx_dv` 低才重新等待前导码。

当前 `udp_rx` 不检查 IPv4 header checksum、UDP checksum、源端口或 IP 分片；工程应用依靠固定网段/端口和上层 magic 进行筛选。需要部署到不可信网络时，应在此层补充 checksum、端口和长度上限验证。

### 4.2 `udp_tx`

`udp_tx.v` 的发送 FSM 为：

```text
st_idle -> st_check_sum -> st_preamble -> st_eth_head
        -> st_ip_head -> st_tx_data -> st_crc -> st_idle
```

启动时锁存 `tx_byte_num`，构造 IPv4/UDP 头：IP 总长度为 payload+28，UDP 长度为 payload+8，源/目的端口均为 1234，UDP checksum 为 0。IP checksum 由 `st_check_sum` 分 13 个周期累加十个 16-bit 首部 word，避免一次性组合加法成为 125 MHz 关键路径。

TX payload 由 `tx_req` 驱动。进入 `st_ip_head` 的最后一个 word 时提前请求第一个数据；发送阶段每个请求推进应用的 `tx_index`。Ethernet 最短 payload 规则要求 IP+UDP 之后至少有 18 字节数据；当应用 payload 小于 18 字节时，`udp_tx` 追加重复的最后数据字节作为 padding。当前应用的 `ACK/NAK/QAT2/LNET` 均不小于或接近该限制，实际以 `real_tx_data_num` 计算。

发送顺序为前导码/SFD、14 字节 Ethernet header、20 字节 IPv4 header、8 字节 UDP header、有效 payload、必要 padding、4 字节 FCS。`crc32_d8` 在 Ethernet header 起开始累积，`st_crc` 输出反射/按线序排列的四个 CRC 字节，并通过 `tx_done`/`crc_clr` 结束本帧。

## 5. ARP 学习与 TX 仲裁

### 5.1 ARP

`arp_rx` 使用独立 FSM 检查 Ethernet 前导码、目的 MAC、EtherType `0x0806`，再解析 ARP：硬件类型 Ethernet、协议类型 IPv4、操作码 1（request）或 2（reply）、目标 IP 必须为板端 IP。通过后输出 `arp_rx_done`、`arp_rx_type`，并寄存发送方 `src_mac/src_ip`。

`arp_tx` 发送 ARP request/reply。`eth_ctrl` 将 ARP 请求事件转为 reply（`arp_tx_type=1`）；应答目标优先使用刚刚学习到的 `src_mac/src_ip`。ARP 与 UDP 共用 GMII TX，但两者不允许同时发送。

### 5.2 `eth_ctrl`

`eth_ctrl.v` 的 `protocol_sw` 选择 GMII 输出：`00=ARP`、`01=UDP`、`10=ICMP`。当前 `eth_top` 将 ICMP 的 start/done/data 全部 tie-off。应用拉高 `udp_tx_start_en` 时，控制器选择 UDP；UDP 完成后清除 `udp_tx_busy`。ARP 请求只有在 UDP/ICMP 不 busy 时才抢占为 ARP 应答。

TX 数据请求被延迟一拍：`udp_tx_req_d0` 选择 `udp_tx_data_to_mac`，这与 `udp_tx` 在头部阶段提前一个周期预取第一个 payload byte 相配。RX 侧 `eth_ctrl` 只把 UDP/ICMP 接收字节转发给公共用户口；当前顶层应用直接连接 UDP 专用 `udp_rec_*`，所以公共 `rec_en/rec_data` 不参与 LeNet 数据路径。

## 6. 复位、速率切换与时钟域

顶层 [`rtl/eth_sdram_lcd.v`](../../rtl/eth_sdram_lcd.v) 的复位链如下：

```text
sys_rst_n & pll_locked -> rst_n
rst_n & eth_link_rst_n -> link_domains_async_n
       |                         |
       +-> UDP reset pipe        +-> accelerator/SDRAM reset pipe
             udp_app_rst_n             accel_app_rst_n
```

`eth_speed_ctrl` 由 `sys_clk` 对 KEY0 做同步和消抖。上电默认 `speed_1000=0`（100 Mbps）；稳定按下 KEY0 后翻转速率，并装载 `RESET_CYCLES=5,000,000`。工程 SDC 将 `sys_clk` 约束为 20 ns（50 MHz），所以当前实现的链路复位窗口约为 100 ms；注释中的“约 100 ms”与此相符。

`eth_link_rst_n` 在窗口内为 0，`eth_top` 的 `eth_rst_n` 也直接跟随它；UDP parser、ARP/UDP TX/RX、应用 `lenet_udp_app`、100 MHz accelerator 和 SDRAM FIFO 都在各自时钟域的 reset pipe 释放后才运行。**切换 100M/1000M 会清空应用状态和 SDRAM 接口状态，切换后必须等待 PHY/PLL/网络重新稳定，并重新上传 LeNet 权重。** 不能使用切速前的 `weights_loaded` 假设继续发图像。

1000M 模式还要求 `eth_rxc_1g_locked=1` 才解除 `core_rst_n`；100M 模式忽略 1G PLL lock，直接使用 25 MHz 原始时钟和 12.5 MHz byte clock。`clk_100m` 是加速器和 SDRAM 的参考/读时钟，`gmii_rx_clk` 是 UDP 应用接收时钟，二者通过 `lenet_udp_app` 的 toggle CDC 与异步 SDRAM FIFO 连接。

## 7. 约束、时序与板级边界

`prj/eth_sdram_lcd.sdc` 对 `sys_clk`、`eth_rxc`、PLL 输出和 100M byte clock 提供时钟约束，并对不相关的时钟组做 false path/异步分组处理。应用/协议路径的内部 STA 可以检查寄存器到寄存器的 setup/hold，但 RGMII 的 PHY-to-pin、板级走线、PHY 内部 skew 和 IO delay 不能由 RTL 仿真证明。

因此必须区分两类结论：

- **内部实现证据**：Quartus STA、ModelSim 的 byte/nibble 时序、协议 FSM、CRC/长度和 CDC 仿真；
- **板级 IO 证据**：真实 PHY 100M/1G 协商、RGMII 采样窗口、MAC/ARP cache、实际 UDP 丢包和网线误码。

当前 `rgmii_100m_tb` 和 `rgmii_1g_tb` 提供行为级 DDIO 模型，验证 byte/nibble 顺序、RX valid、TX 控制重复和时钟转发；它们不是 IO sign-off，也没有模拟真实 PHY 的电压、抖动、走线延迟和温度角。

## 8. 仿真操作与排查顺序

统一运行：

```powershell
pwsh -File sim\run_modelsim.ps1
```

专项检查关注：

1. 100M TB：输入 `A5 5A 00 FF` 必须按完整 byte 恢复；TX 的 `A1 B2 C3` 必须按 `1,A,2,B,3,C` nibble 发送，且每个 nibble 在 RGMII 上升/下降沿重复；
2. 1G TB：RX 通过反相 `rxc_1g` 模拟相移时钟，检查 `12 A5 F0`；TX 检查低 nibble 在上升沿、高 nibble 在下降沿；
3. 应用 TB：确认 UDP payload 在 `gmii_rx_clk` 上逐字节稳定，再检查 `QAT2`、`ACK!/NAK!` 和 `LNET`；
4. 真实板调试：先看 LED0/LED1（当前设计为低有效指示，LED0 亮代表 100M，LED1 亮代表 1G），再抓 `eth_rxc`、`eth_rx_ctl`、GMII `gmii_rx_dv/rxd`，最后检查 UDP magic。

若 1G 下无任何 UDP 字节，优先检查 PLL lock、相移时钟和 `core_rst_n`；若 100M 下 RX 少最后一个字节，检查 `rgmii_rx` 的 `end_hold` 与 byte clock 相位；若 TX 首字节错位，检查 `udp_tx_req`/`udp_tx_req_d0` 的一拍预取关系。协议仿真通过不能替代真实开发板复测，尤其不能把内部 STA 结果表述为 RGMII 外部 IO 已签核。
