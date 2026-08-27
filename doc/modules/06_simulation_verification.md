# 仿真平台、ModelSim 回归与验证判据

本文说明当前项目如何用 ModelSim/Questa 对图像预处理、LeNet RTL、UDP 应用、速度选择和 RGMII 传输做自检验证，以及如何解读仿真周期、Quartus post-fit 资源和 STA 结果。当前没有真实 FPGA 板，所有 FPS 都是 100 MHz 假设下的 RTL 仿真预测或历史数据，不能当作板级实测。

## 先建立直觉：仿真不是“看波形看着像对了”

好的 testbench 会给 RTL 输入、自己算出期望值，并在每个关键边界自动比较。全部条件满足才打印 `PASS`；只要有一个字节、一个地址或一个结果不一致，就打印 `FAIL` 并终止。这样重复修改 RTL 后，可以用同一套标准快速判断是否引入回归。

本工程的验证分成四层：

| 层次 | 回答的问题 | 不能回答的问题 |
|---|---|---|
| 单模块 RTL 仿真 | 灰度、按键、RGMII nibble 等局部逻辑是否正确 | 模块拼起来是否仍正确 |
| 应用/核心回归 | 协议、FIFO 握手、量化推理和多帧调度是否一致 | 真实 SDRAM/PHY 电气时序 |
| Quartus Fitter/STA | 资源够不够、已约束内部路径能否跑到目标频率 | 未约束 I/O 和实际 PCB 是否可靠 |
| 实板测试 | 真实 PHY、SDRAM、网络和端到端吞吐 | 需要板卡和测量环境，当前尚未完成 |

所以“ModelSim 全 PASS”和“STA slack 为正”都很重要，但两者相加仍不等于已完成实板验收。

### 第一次运行应该怎么做

在 PowerShell 中进入仓库根目录，再执行：

```powershell
Set-Location C:\Users\30328\Desktop\myprj\59_eth_sdram_lcd
pwsh -File sim\run_modelsim.ps1
```

先看脚本最后的测试汇总，不必一上来就打开所有波形。结果可分成三类：

1. `vlog` 失败：通常是 Verilog 语法、端口或编译文件列表问题，仿真还没真正开始。
2. `vsim` 启动后出现 `FAIL:`：RTL 已运行，但 testbench 的某项断言不满足；从第一条 FAIL 往前找原因。
3. 所有项目都有预期 `PASS:`：当前自动检查通过，再根据修改风险决定是否查看波形或跑 Quartus。

### hash、score、label 为什么要同时比较

它们像逐层缩小的诊断范围：

```text
gray hash 错   -> 图片、抽样、bank 或输入量化有问题
gray 对，weight hash 错 -> SDRAM/FIFO/record/端序有问题
两个 hash 都对，score 错 -> MAC、缩放、ReLU、池化或状态机有问题
score 对，label 错 -> 符号解释或结果打包有问题
```

只比较 label 太宽松。比如正确 score 是 `22091`，错误实现算成 `100`，两者仍然都是正数，label 都会是 1；score 比较才能发现数值错误。

### 为什么还要做 12 帧“不复位”测试

单帧测试每次都复位，很多残留状态问题会被清零掩盖。连续 12 帧交替使用 bank 0/1，专门检查上一帧的 FIFO 尾部、权重 bank、frame ID、busy/done 和计数器是否会污染下一帧。`core_stall` 再故意让读 FIFO 暂时为空，验证等待恢复后结果不变。

### 怎样正确理解周期和 FPS

`121,065 cycles` 是从加速器 busy 到 done 的核心周期数。100 MHz 每拍 10 ns，因此：

```text
延迟 = 121,065 × 10 ns = 1.21065 ms
理论容量 = 1 / 1.21065 ms ≈ 826 frame/s
```

这里没有加 PC 发图、UDP 分包、ARP、图像预处理和返回结果的时间，所以应称为“核心容量预测”，不能写成“整机实测 826 FPS”。

### 修改后至少跑哪一组

| 修改内容 | 最小建议验证 |
|---|---|
| 图像缩放/灰度 | grayscale，再跑 core 检查 gray hash |
| 量化、权重或 MAC | core、core_stall、core_multivector |
| UDP 协议/双 bank | udp_app、core_multivector |
| RGMII/速率/时钟 | speed、rgmii100、rgmii1g，并重新跑 STA |
| SDRAM/FIFO | core_stall；正式验收还需补 SDRAM 芯片模型 |

## 1. 回归入口和运行环境

从仓库根目录执行：

```powershell
pwsh -File sim\run_modelsim.ps1
```

脚本默认使用 `G:\modeltech64_2020.4\win64` 下的 `vlib.exe`、`vlog.exe`、`vsim.exe`。也可以传入其他 ModelSim 安装目录：

```powershell
pwsh -File sim\run_modelsim.ps1 -ModelSimBin D:\modeltech\win64
pwsh -File sim\run_modelsim.ps1 -Dataset D:\lenet\Dataset
```

脚本的隔离策略是：

1. 以脚本 PID 在系统临时目录建立 `lenet-modelsim-<PID>`；
2. 每个 test 建立独立子目录，调用 `vlib work` 创建本地库；
3. 通过 `vlog` 只编译该测试需要的 RTL 和 TB；
4. 使用 `vsim -c <top> -do "run -all; quit -f"` 无 GUI 运行；
5. 收集 transcript，若退出码非零、输出含 `FAIL`，或缺少指定 `PASS` 标记则立即失败；
6. 运行结束后工作库和波形等构建产物留在临时目录，不污染 Git 工作树。

正式回归会先执行 `generate_lenet_vectors.py` 和 `generate_lenet_multivector_vectors.py`，从仓库内的部署模型生成灰度、权重和期望结果文件。因此仿真输入不是任意旧的仓库外模型；权重打包、量化公式、hash 和 RTL loader 使用同一份部署档案。

## 2. 测试项目和覆盖范围

| 测试 | 顶层 | 主要检查 |
|---|---|---|
| grayscale | `image_gray_32x32_tb` | RGB565 高字节先行、227×227 采样、1024 个灰度地址和整数 luma |
| speed | `eth_speed_ctrl_tb` | KEY0 消抖、100/1000 Mbps 翻转、复位保持和释放 |
| rgmii100 | `rgmii_100m_tb` | 25 MHz RGMII 双 nibble 组字节、12.5 MHz byte clock、收发路径 |
| rgmii1g | `rgmii_1g_tb` | 1 Gbps 180° 移相采样、DDIO 高/低边沿合并和收发路径 |
| core | `lenet_accel_tb` | 单帧权重读取、W8A16 计算、label/score/hash/word count |
| core_stall | `lenet_accel_tb +STALL_FIFO` | 读 FIFO 人为断供时不越界、不空读且结果不变 |
| core_multivector | `lenet_accel_multivector_tb` | 12 帧连续运行、两 bank 交替、无 reset 帧间流水、结果和周期稳定 |
| udp_app | `lenet_udp_app_tb` | 权重上传、过长 payload drain、帧号/偏移、双帧排队、结果包和冲突上传拒绝 |

注意：当前 `run_modelsim.ps1` 的 core testbench 对 SDRAM 读侧使用行为模型 FIFO；`lenet_udp_app_tb` 同样是应用级协议模型。回归没有把真实 SDRAM 芯片 behavioral model 接到 `sdram_top` 的命令/双向数据线上。因此它验证的是应用与 FIFO 握手契约、控制器接口语义和加速器数据顺序，不是 SDRAM 芯片级电气时序 sign-off。

## 3. 各测试的判定方法

### 灰度与 RGMII

`image_gray_32x32_tb` 发送完整 227×227 RGB565 图像，按采样坐标重新计算预期灰度，要求每次 `gray_we` 的地址和数据都相等，最终必须看到 `1024 bytes verified`。RGMII TB 使用已知字节序列，检查 `gmii_rx_dv/gmii_rxd` 是否逐字节恢复，并验证发送端的 DDR nibble 顺序。

### 速度选择

`eth_speed_ctrl_tb` 把默认参数缩小到消抖 4 拍、复位 8 拍，以便快速覆盖。测试先确认上电默认为 100 Mbps，稳定按键后要求 `speed_1000=1` 且 `link_rst_n=0`，等待复位计数结束后再确认释放；第二次按键重复相反方向。它不模拟真实机械开关全部波形，但覆盖了两级同步、稳定计数、翻转和 link reset 的功能契约。

### 单帧 LeNet 和 FIFO 断供

`lenet_accel_tb` 的读 FIFO 是非 show-ahead 行为：只有在 `rd_en` 的上升沿才把下一 word 放到 `rd_data`。TB 同时检查：

- `rd_en` 不能在 `rd_empty=1` 时出现；
- 不能超过 `31,232` 个 padded SDRAM word；
- 有效 loader 消费量必须是 `31,041` words；
- `debug_weight_hash` 和 `debug_gray_hash` 必须匹配部署向量；
- label 和 raw score 必须匹配期望值；
- `result_cycles` 必须非零且不超过回归门槛。

带 `+STALL_FIFO` 时，TB 在 loader 运行中注入 `rd_empty` 窗口，模拟 SDRAM/FIFO 暂时供数不足。验证重点不是让加速器“假装没有等待”，而是确认它只在数据有效时 pop、保持计算上下文，并在断供恢复后得到相同分类结果。

## 4. 12 帧无复位回归

`lenet_accel_multivector_tb` 将 12 个由数据集生成的灰度向量加载到两个 frame bank，帧间不复位加速器，使用 bank 0/1 交替。每帧都比较：

- label 和 signed 32-bit score；
- 实际灰度 hash；
- 实际权重 hash `0x21D11DCD`；
- 接受的 word 数和 FIFO read pointer；
- 周期数在连续帧间保持一致；
- 控制边界 `rd_load/rd_valid/rd_en/rd_empty/busy/done` 不得出现 X。

回归数据中包含正确、误分类、接近零分数和大幅值分数样本，用于避免只验证“容易分类”的正例。当前记录显示 12/12 帧的 label、score、hash 和 word count 匹配；历史 4,000 条硬件 CSV 的 label 和 raw score 与当前软件参考也全部匹配（4,000/4,000）。这支持量化/打包的一致性，但不替代真实板上 UDP/SDRAM 测试。

若只需要运行这一组，可使用：

```powershell
pwsh -File sim\run_lenet_multivector_modelsim.ps1
```

该脚本单独生成多向量文件、建立临时 work 库，并要求最终输出 `PASS: all 12 multivectors`。

## 5. 当前周期与吞吐预测

当前参考记录文件为 `results/reference/current_rtl_simulation_summary.json`。以加速器 100 MHz（每周期 10 ns）换算：

| 场景 | 周期 | 纯核心延迟 | 100 MHz 容量 FPS |
|---|---:|---:|---:|
| FIFO 正常供数 | 121,065 | 1.21065 ms | 826.003 |
| 注入 FIFO 断供 | 125,266 | 1.25266 ms | 798.301 |

计算公式为 `latency_ms = cycles / 100,000`、`FPS = 100,000,000 / cycles`。这两个数字表示“计算核心在理想连续输入下的容量”，不包含 PC 到 FPGA 的 UDP 往返、PHY、ARP、模型上传、帧预处理和结果发送。历史旧版实板记录的 `377,666 cycles / 264.784 FPS` 以及旧 UDP 流水数字仅用于比较，不应与当前 31,041-word 双 INT8 权重布局混为同一版实现。

## 6. Quartus 资源与 STA 交叉检查

仿真只回答逻辑功能和周期计数，资源及时序要以 Quartus 编译为依据。当前 `prj/output_files/eth_sdram_lcd.fit.summary` 和 `eth_sdram_lcd.sta.summary` 的成果为：

| 项目 | 结果 |
|---|---:|
| 器件 | Cyclone IV E `EP4CE10F17C8` |
| Logic Elements | 8,098 / 10,320（78%） |
| M9K | 44 blocks（总 memory bits 235,008 / 423,936） |
| 9-bit embedded multipliers | 16 / 46 |
| PLL | 2 / 2 |
| 100 MHz accelerator setup slack | +0.318 ns |
| 125 MHz recovered-RGMII setup slack | +0.342 ns |
| 全设计最坏 hold slack | +0.099 ns |
| TNS | 0.000 ns |

STA 使用 `prj/eth_sdram_lcd.sdc`：`sys_clk` 20 ns、`eth_rxc` 8 ns，派生 PLL 时钟和不确定度，并声明系统/SDRAM PLL 域与 PHY 恢复域异步。报告中的 setup/hold 结果是 constrained internal paths；未对外部 SDRAM 芯片接口的输入/输出延迟建模。当前报告还列出 24 个 unconstrained input ports、46 个 unconstrained output ports，以及 999/98 条 unconstrained port paths。因此应把 `+0.318/+0.342 ns` 解释为内部 post-fit 余量，而不是“已经满足板级 SDRAM 时序”。

## 7. 失败排查和扩展仿真平台

看到 `FAIL` 时，按以下顺序定位：

1. 先看是哪一个 test 的 `vlog` 或 `vsim` 输出失败；
2. 若是 `rd_en && rd_empty`，检查 FIFO pop 门控与非 show-ahead 捕获延迟；
3. 若 word count/hash 错误，检查权重 hex 是否重新生成、记录边界和 `rd_load` 是否清掉旧突发尾巴；
4. 若 label/score 错误，先比较 gray hash，再比较 weight hash，最后检查量化参数；
5. 若 RGMII 只在 1G 或 100M 失败，检查选中的 raw/shifted 时钟与复位窗口；
6. 若 Quartus timing 失败，不要用额外 false path 掩盖真实路径；应先定位路径，再通过寄存、拆分组合逻辑或修正时钟/IO 约束解决。

为了补齐 SDRAM 芯片级验证，可以新增一个独立 `sdram_top_tb`：实例化实际 SDRAM behavioral model，驱动 `ref_clk/out_clk` 的相位关系，检查初始化 200 us、8 次 refresh、CAS=3、读写 burst stop、数据三态 turnaround 和地址回绕。该测试应与应用级回归分开，因为当前 ModelSim 套件没有对 SDRAM 外部引脚做电气 timing 检查。

最终验收还应在目标板上重新上传当前模型，采集真实 PHY/SDRAM 波形，测量端到端 UDP FPS，并将结果与上述 121,065/125,266 周期预测分别记录。没有板卡实测之前，文档中的性能、资源和时序结论都必须带有“仿真/Quartus 预测”限定。
