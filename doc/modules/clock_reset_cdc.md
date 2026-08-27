# 时钟、复位与跨时钟域策略

本篇解决三个容易混在一起的问题：系统里有哪些时钟，复位怎样安全释放，以及数据怎样从一个时钟域进入另一个时钟域。可以先把时钟域想成几个节拍不同的房间；一个房间里“刚刚发生”的电平变化，不能保证正好落在另一个房间的采样边沿上。

## 先看整体关系

```text
50 MHz sys_clk
  |
  +-> 系统 PLL -> 100 MHz 加速器/SDRAM 控制
  |            -> 相移 100 MHz SDRAM 输出时钟
  |
  +-> KEY0 去抖与速率选择

PHY eth_rxc
  |
  +-> 100M 接收路径 或 1G 移相接收路径
       -> gmii_rx_clk -> RGMII/ARP/UDP/应用接收
```

`gmii_rx_clk` 可能在 100M/1G 切换时改变频率甚至短暂停止，所以切速不能只改一个 mux 选择位；必须先复位使用旧时钟和旧字节边界的逻辑，再在新时钟稳定后释放。

## 为什么复位要“异步拉低、同步放开”

- 异步拉低：不等时钟边沿，故障或切速一发生就能立即把状态机清掉。
- 同步放开：在各自时钟域连续经过两级寄存器后再开始工作，避免不同寄存器在临界边沿以不同步调离开复位。

白话时序如下：

```text
KEY0 切速
 -> eth_link_rst_n 立即拉低
 -> UDP、加速器、FIFO 的旧状态被清除
 -> 等待固定复位窗口
 -> 每个业务域用自己的时钟经过两拍
 -> udp_app_rst_n / accel_app_rst_n 分别释放
 -> 主机重新上传模型
```

## CDC 不能一律用“两级同步器”

| 跨域内容 | 合适方法 | 原因 |
|---|---|---|
| 长时间稳定的单 bit 模式 | 两级同步器 | 只需降低亚稳态传播概率 |
| 一次性事件脉冲 | toggle/握手 | 窄脉冲可能落在采样间隙而丢失 |
| 连续多 bit 数据流 | 异步 FIFO | 数据和读写指针要保持顺序一致 |
| 多 bit 配置总线 | 握手后保持稳定 | 不能把每一 bit 各自同步后直接拼起来 |

本项目的 UDP 字流和 SDRAM 权重使用异步 FIFO；推理的 start/done 使用 toggle 同步；复位释放则在每个目的域各自同步。看到一个跨域信号时，先判断它属于上表哪一类，再判断实现是否合适。

## 初学者调试顺序

1. 先确认 `pll_locked`，否则后面逻辑本来就应该保持复位。
2. 看 `eth_link_rst_n` 是否在切速后保持足够长的低电平。
3. 分别在 `gmii_rx_clk` 和 `clk_100m` 域看两级 reset pipe，而不是只看顶层 `rst_n`。
4. 有脉冲丢失时查 toggle 是否真的翻转、目的域是否检测到异或变化。
5. 有数据错位时查 FIFO 的 full/empty 和实际接受读写的边沿，不要先怀疑神经网络公式。

## 时钟树

顶层 [`rtl/eth_sdram_lcd.v`](../../rtl/eth_sdram_lcd.v) 由 `pll_clk` 从 `sys_clk` 产生 `clk_100m`、相移的 `clk_100m_shift` 和 `clk_50m`；`eth_top` 根据 PHY 速率输出恢复时钟 `gmii_rx_clk`。主要域如下：

| 时钟域 | 主要逻辑 |
|---|---|
| `sys_clk` | `eth_speed_ctrl` 按键去抖和速率选择 |
| `gmii_rx_clk` | RGMII 接收、ARP/UDP、`lenet_udp_app` 接收解析 |
| `clk_100m` | LeNet MAC、推理控制、SDRAM 读 FIFO |
| `clk_100m_shift` | SDRAM 输出时钟相位 |
| `clk_50m` | SDRAM 参考/控制辅助时钟 |

## 复位策略

`rst_n=sys_rst_n & pll_locked`，PLL 未锁定时所有逻辑保持复位。速率切换将 `eth_link_rst_n` 拉低；其与 `rst_n` 相与后同时异步断言 UDP 和加速器复位。复位释放不直接跨域，而是在 `gmii_rx_clk` 和 `clk_100m` 中各经过两级寄存器（`udp_reset_pipe`、`accel_reset_pipe`），满足“异步断言、同步释放”。

该策略解决了切换 100M/1G 时接收时钟可能暂停或频率改变的问题：旧 parser/FIFO/累加器状态先被清除，待新时钟稳定两个周期后才运行。

## CDC 数据通路

- UDP 接收在 `gmii_rx_clk` 域产生 `sdram_wr_*` 和加速器输入；写 FIFO 使用双时钟 FIFO 将数据安全送入 SDRAM 控制器。
- 推理读取在 `clk_100m` 域发起，SDRAM 返回数据由 `rdfifo` 的读域接口提供；`sdram_rd_valid` 只在数据已同步到读域时有效。
- 速率选择本身只跨越 `sys_clk`→各协议模块的静态模式信号，实际状态清除由复位窗口完成，不把异步计数器直接用于 MAC 时序。

## 约束与审计

当前 STA 已闭合核心寄存器路径（100 MHz setup +0.318 ns、125 MHz setup +0.342 ns、最差 hold +0.099 ns、TNS=0），但仍有 24 个未约束输入和 46 个未约束输出；RGMII/SDRAM 尚未加入完整 `set_input_delay`/`set_output_delay`。因此结果是内部路径和仿真预测，不能替代含 PHY、PCB skew、SDRAM 料号参数的板级 timing sign-off。
