# `eth_speed_ctrl`：Ethernet 速率选择与链路复位

这个模块做的事可以浓缩为一句话：确认 KEY0 真的被按下后，翻转一次网速选择，并让整个链路安静复位一段时间。

## 一次按键经历什么

```text
机械 KEY0 出现抖动
 -> key_meta/key_sync 把异步按键带入 sys_clk 域
 -> 连续 DEBOUNCE_CYCLES 拍都保持按下
 -> 认定为一次有效按下
 -> speed_1000 翻转
 -> link_rst_n 拉低 RESET_CYCLES 拍
 -> 计数归零后链路重新释放
```

机械按键按下的一瞬间可能在 0 和 1 之间跳动多次。“两级同步”解决的是亚稳态传播，“连续计数”解决的是机械抖动，两者作用不同，不能互相替代。

## 用实际时间理解参数

顶层给该模块的是板级 `sys_clk=50 MHz`，每拍 20 ns。因此默认参数对应：

```text
DEBOUNCE_CYCLES = 1,000,000 -> 约 20 ms
RESET_CYCLES    = 5,000,000 -> 约 100 ms
```

testbench 把它们缩成 4 拍和 8 拍，只为缩短仿真，不代表板上也应该使用这么短的时间。

## 为什么只在“按下”时翻转

去抖状态既会确认按下，也会确认释放。如果按下和释放都翻转一次，用户完整按一次按键后网速会切过去又切回来。代码只在新的稳定值为低电平，也就是 active-low KEY0 确认按下时翻转；释放只更新稳定状态，为下一次按下做准备。

## 上板观察不到网络时先查什么

1. 上电后 `speed_1000` 应为 0，即默认 100M。
2. 持续按住 KEY0 超过约 20 ms 后，速度只翻转一次。
3. 翻转后 `link_rst_n` 应保持低约 100 ms，再恢复高。
4. 复位释放后需要重新上传模型；旧的 `weights_loaded` 已被清除。
5. 本模块只选择模式，不负责 PHY 自动协商；PHY strap、对端网卡和时钟仍要匹配。

## 目的

[`rtl/eth_speed_ctrl.v`](../../rtl/eth_speed_ctrl.v) 负责把板上 active-low `KEY0` 转换为稳定的 100 Mbps/1 Gbps 选择，并在速率改变后给 PHY、RGMII、UDP parser、加速器和 SDRAM FIFO 留出统一的链路复位窗口。上电默认 100 Mbps (`speed_1000=0`)。

## 按键同步与去抖

`key_meta`、`key_sync` 是两级同步器，把异步按键带入 `clk` 域；`key_stable` 保存最近一次确认值。只有当 `key_sync` 连续保持与旧值不同达到 `DEBOUNCE_CYCLES` 个时钟，才认定按键有效。有效按下（`key_sync=0`）时翻转 `speed_1000`，释放按键不会再次触发。

参数按系统时钟周期计数：默认 `DEBOUNCE_CYCLES=1_000_000`。当前顶层使用 50 MHz `sys_clk`，对应约 20 ms，适合机械按键；仿真可缩小为 4 等便于快速覆盖。若将来把该模块接到 100 MHz，才会对应约 10 ms。

## 链路复位窗口

`reset_count` 在复位或确认按下时装载 `RESET_CYCLES`，随后每拍递减；`link_rst_n = rst_n && (reset_count==0)`。因此速率翻转后输出保持低电平约 100 ms（默认 5,000,000 个 50 MHz 周期），保证 PHY 模式切换和接收时钟停止期间不会运行旧状态机。

顶层 [`rtl/eth_sdram_lcd.v`](../../rtl/eth_sdram_lcd.v) 将 `rst_n & link_rst_n` 作为各域异步断言条件，再分别在 `gmii_rx_clk` 和 `clk_100m` 域用两级寄存器同步释放 `udp_app_rst_n`、`accel_app_rst_n`。切速后必须重新上传模型，因为 UDP app、权重状态和推理上下文都会被清除。

## 接口

| 信号 | 说明 |
|---|---|
| `clk`, `rst_n` | 系统时钟、异步低有效复位 |
| `key_n` | active-low KEY0 |
| `speed_1000` | 0=100M，1=1G，供 `eth_top`/LED 使用 |
| `link_rst_n` | 链路复位释放指示 |

## 验证

[`sim/eth_speed_ctrl_tb.v`](../../sim/eth_speed_ctrl_tb.v) 使用 `DEBOUNCE_CYCLES=4`、`RESET_CYCLES=8`，检查上电默认值、一次按下切换到 1G、复位窗口结束，再次按下切回 100M。通过消息为 `PASS: debounced KEY0 speed toggle and PHY reset verified`。

## 注意事项

按键同步器只能处理亚稳态，不能代替 PHY 的真实 link negotiation；板级设计仍需确认 PHY strap、RGMII 时钟相位和复位时序。`reset_count` 位宽按当前参数固定为 23 位，若把复位周期提高到 `2^23` 以上应同时扩展寄存器。
