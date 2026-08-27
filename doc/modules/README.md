# 核心模块设计文档

本目录按硬件数据流拆分项目 RTL，说明每个核心模块的职责、接口、关键状态机、定点格式、时钟域和验证方法。文档中的性能数字对应当前 RTL（而非早期实板版本）：正常 FIFO 为 `121,065 cycles`（100 MHz 下 `1.21065 ms`，`826.003 FPS`），注入断供为 `125,266 cycles`（`798.301 FPS`）。历史 4,000 帧实板 CSV 的标签和 raw score 仍为 `4,000/4,000` 一致，准确率为 `99.525%`；新版 RTL 尚未连接真实 FPGA 复测。

## 先用一句话理解这个工程

PC 把“模型权重”和“一张 RGB565 图片”通过网线发给 FPGA。FPGA 先把图片缩成 `32×32` 灰度图，再用 LeNet 做二分类，最后把标签、原始分数和校验信息通过 UDP 发回 PC。

如果把整个系统想成一家小工厂，各模块的分工就是：

| 工厂里的角色 | 工程中的模块 | 白话说明 |
|---|---|---|
| 收发室 | RGMII、ARP、UDP | 从网线上收字节，也把结果发回去 |
| 前台登记 | `lenet_udp_app` | 看命令是上传模型还是发送图片，并检查编号、长度和顺序 |
| 图片加工 | `image_gray_32x32` | 把彩色大图变成神经网络需要的 `32×32` 灰度图 |
| 仓库 | SDRAM 与异步 FIFO | 保存约 62 KB 的模型权重，协调不同速度的模块 |
| 计算车间 | `lenet_accel` | 逐层完成卷积、池化和全连接，得到最终分数 |
| 质检单 | hash、score、cycles | 帮助判断输入、权重和计算过程有没有错位 |

## 一张图片从 PC 到结果的完整过程

先不要钻进状态机，记住下面这条主线：

```text
第 1 次：上传模型
PC --WGHT--> UDP 应用 --16 位字--> 写 FIFO --> SDRAM
PC <--QAT2-- FPGA                         模型可用了

以后每张图：
PC --IMGP 分包--> UDP 应用 --> RGB565 转灰度 --> 灰度 bank
                                           |
                                           v
                                     LeNet 加速器
                                           |
                         SDRAM --> 读 FIFO --+--> label/score/hash/cycles
                                           |
PC <--LNET 结果包----------------------------+
```

模型通常只需在复位或切换网速后重新上传。图片则是一帧一帧发送。`IMGP` 把一张大图拆成多个 UDP 包，每个包都带 `frame_id` 和 `offset`，这样 FPGA 能发现丢包或乱序。

## 初学者先记住的 12 个词

| 术语 | 可以先这样理解 |
|---|---|
| RTL | 描述“每个时钟沿硬件做什么”的 Verilog 逻辑 |
| 时钟域 | 一组由同一个时钟驱动的寄存器；跨域不能直接随便连 |
| CDC | Clock Domain Crossing，跨时钟域传递数据或事件的方法 |
| FIFO | 先进先出队列，用来吸收两端速度差；像排队的传送带 |
| SDRAM | 容量较大的外部内存，本项目主要用它保存模型权重 |
| bank | 同类存储空间的独立副本；双 bank 可以做到“一边算、一边收下一帧” |
| burst | SDRAM 一次连续读写一批数据，减少每个字都重新寻址的开销 |
| valid/en | 当前数据是否有效、当前动作是否真的发生 |
| busy/done | 加速器正在工作、这一帧刚刚完成 |
| 定点量化 | 用整数和约定比例代替浮点数，节省 FPGA 资源 |
| raw score | 最后一层输出的有符号整数；大于等于 0 判为 1，否则判为 0 |
| hash | 数据流的顺序指纹；相同不代表数学结果一定对，不同则几乎可以确定数据错了 |

## 不同目的应该看哪些文档

- 只想先弄懂整个项目：先读本页，然后依次读“图像预处理 → UDP 应用 → LeNet 加速器”。
- 想改网络或权重：重点读“定点量化与权重部署”和“LeNet 加速器”。
- 想上板调网口：重点读“Ethernet/RGMII”“速率选择”“时钟、复位与 CDC”。
- 想查 SDRAM/FIFO 空读、错位：重点读“SDRAM 与双时钟 FIFO”和仿真文档。
- 想判断当前结果是否可信：看仿真文档的“验证了什么”和“还没有验证什么”。

阅读时可以把每篇前面的“先建立直觉”当教程，把后面的接口表、状态机和常量当手册。第一次不需要记住所有信号名。

## 阅读顺序

1. [系统顶层、时钟和复位 CDC](clock_reset_cdc.md)：先理解 `eth_sdram_lcd` 的时钟域、速率切换和复位释放。
2. [图像预处理](image_gray_32x32.md)：RGB565 字节如何变成 32×32 灰度 RAM。
3. [UDP 应用协议与 LeNet 应用层](03_udp_protocol_and_app.md)：帧分包、模型上传、FIFO 握手和结果包。
4. [Ethernet/RGMII](04_ethernet_rgmii.md)：PHY 双速率、ARP、UDP 收发和 RGMII DDR。
5. [LeNet 加速器](01_lenet_accelerator.md)：C1/C3 空间并行、C5/FC 数据流、状态机和性能。
6. [定点量化与权重部署](02_quantization_weight_deployment.md)：QAT v2、Q24 重缩放、INT8 打包和 hash。
7. [SDRAM 与双时钟 FIFO](05_sdram_fifo_and_top.md)：权重镜像存储、突发读写和顶层连接。
8. [ModelSim/STA 验证](06_simulation_verification.md)：回归用例、性能判据和时序边界。
9. [速率选择](eth_speed_ctrl.md)：KEY0 去抖和 100M/1G 链路复位。

## 模块映射

| 文档 | 主要 RTL 文件 | 作用 |
|---|---|---|
| `image_gray_32x32.md` | `rtl/image_gray_32x32.v` | RGB565→灰度、227→32 抽样 |
| `03_udp_protocol_and_app.md` | `rtl/lenet_udp_app.v` | IMGP/WGHT/LNET 协议和应用调度 |
| `04_ethernet_rgmii.md` | `rtl/eth_top/eth_top.v`、`arp/*`、`udp/*`、`gmii_to_rgmii/*` | RGMII、ARP、UDP |
| `01_lenet_accelerator.md` | `rtl/lenet_accel.v`、`model/*`、`tools/lenet_deploy.py` | W8A16 LeNet 推理 |
| `02_quantization_weight_deployment.md` | `model/fpga_weights/*`、`tools/lenet_deploy.py`、`sim/generate_lenet_vectors.py` | QAT v2 定点格式和权重打包 |
| `05_sdram_fifo_and_top.md` | `rtl/sdram/*`、`rtl/eth_sdram_lcd.v` | SDRAM 控制、双时钟 FIFO、顶层连接 |
| `06_simulation_verification.md` | `sim/*`、`prj/eth_sdram_lcd.sdc` | ModelSim 回归、资源和 STA |
| `eth_speed_ctrl.md` | `rtl/eth_speed_ctrl.v` | 按键速率选择和链路复位 |
| `clock_reset_cdc.md` | `rtl/eth_sdram_lcd.v` | PLL、复位、跨域策略 |

## 统一验证入口

- 图像预处理：`sim/image_gray_32x32_tb.v`，检查 1024 个灰度样本和抽样坐标。
- 速率控制：`sim/eth_speed_ctrl_tb.v`，检查去抖、翻转和复位窗口。
- 加速器：`sim/run_lenet_multivector_modelsim.ps1`，12 个连续向量、帧间不复位，并比较 label、raw score、gray hash、weight hash 和周期数。
- UDP 应用：`sim/lenet_udp_app_tb.v`，覆盖 IMGP/WGHT/LNET、NAK 和声明长度超出实际 datagram 的丢弃路径。
- RGMII：`sim/rgmii_100m_tb.v`、`sim/rgmii_1g_tb.v`。
- 完整 ModelSim 回归：`sim/run_modelsim.ps1`。

## 资源与时序边界

最新 Quartus 18.0 Fitter 使用约 `8,098/10,320` LE、`44/46` M9K、`16/46` 乘法器和 `2/2` PLL。核心 100 MHz/125 MHz setup slack 分别为 `+0.318 ns`/`+0.342 ns`，最差 hold `+0.099 ns`，TNS 为 0。但报告仍有 24 个未约束输入和 46 个未约束输出，RGMII/SDRAM 缺少完整外部 `set_input_delay`/`set_output_delay`；SDRAM 100 MHz 输出还存在 I/O 标准、电流和非专用 PLL 路由警告。因此这些结果是“内部寄存器路径已闭合 + 仿真/STA 预测”，不是板级 timing sign-off。
