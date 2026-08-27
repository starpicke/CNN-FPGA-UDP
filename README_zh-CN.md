<h1 align="center">FPGA UDP LeNet 加速器</h1>

<h3 align="center">基于 Intel Cyclone IV FPGA 的实时 W8A16 图像分类系统</h3>

<p align="center">
  <a href="README.md">English</a> |
  <a href="README_zh-CN.md">简体中文</a>
</p>

<p align="center">
  <img alt="FPGA" src="https://img.shields.io/badge/FPGA-EP4CE10F17C8-0071C5?style=flat-square"/>
  <img alt="RTL" src="https://img.shields.io/badge/RTL-Verilog-5C2D91?style=flat-square"/>
  <img alt="Model" src="https://img.shields.io/badge/Model-LeNet--5%20W8A16-2E8B57?style=flat-square"/>
  <img alt="Ethernet" src="https://img.shields.io/badge/Ethernet-100%20%2F%201000%20Mbps-E1812C?style=flat-square"/>
  <img alt="Accuracy" src="https://img.shields.io/badge/FPGA%20Accuracy-99.525%25-3A923A?style=flat-square"/>
  <img alt="Core throughput" src="https://img.shields.io/badge/Core%20Throughput-826.00%20FPS-C03D3E?style=flat-square"/>
</p>

---

本项目将经过量化感知训练的 LeNet-5 二分类模型部署到 Intel/Altera
Cyclone IV `EP4CE10F17C8N`。电脑通过 UDP 发送一张 `227 × 227` RGB
图像；FPGA 完成 RGB565 灰度化、`32 × 32` 采样和 W8A16 LeNet 推理，
随后返回帧号、分类结果、原始得分、诊断哈希和硬件周期数。当前训练任务
用于区分无裂纹（`Negative`）和有裂纹（`Positive`）图像。

本设计由原始的 **以太网 → SDRAM → LCD** 示例演化而来。LCD 数据通路
已经移除，但 SDRAM 仍是系统的有效组成部分，用于存储部署后的神经网络
权重。

开发板使用的是正点原子开拓者v2，项目程序改自eth_sdram_lcd例程，详细请参考[http://47.111.11.73/docs/boards/fpga/index.html](http://47.111.11.73/docs/boards/fpga/index.html)。

<p align="center">
  <img alt="CPU、GPU与FPGA性能对比" src="doc/performance_charts/zh_CN/01_cpu_gpu_fpga_comparison.png"/>
</p>

## 目录

- [项目特点](#项目特点)
- [系统架构](#系统架构)
- [模型与数据通路](#模型与数据通路)
- [实测结果](#实测结果)
- [FPGA资源占用](#fpga资源占用)
- [环境要求](#环境要求)
- [训练与权重导出](#训练与权重导出)
- [快速开始](#快速开始)
- [以太网速率选择](#以太网速率选择)
- [数据集测试](#数据集测试)
- [编译与烧录](#编译与烧录)
- [UDP协议](#udp协议)
- [项目结构](#项目结构)
- [验证与诊断](#验证与诊断)
- [项目文档](#项目文档)
- [已知限制](#已知限制)

## 项目特点

- **完整 FPGA 图像通路：** `227 × 227 RGB565 → 32 × 32 灰度图 → LeNet → UDP结果`。
- **基于 SDRAM 的模型部署：** 使用固定填充的 `31,232 × 16位` 镜像存储全部量化权重和元数据，每个 SDRAM 字打包两个 INT8 权重。
- **QAT v2 部署格式：** 有符号 INT8 权重、INT16 激活、Q24 重量化乘数和整数 bias。
- **分层四路 MAC 引擎：** C1/C3 并行计算一个 `2 × 2` pooling window 的四个空间位置，C5/FC 使用四路 K 维并行。
- **卷积连续发射：** C1/C3 使用双 accumulator context 和独立后处理流水，重叠 MAC 排空、重量化、ReLU、pooling 与写回。
- **权重与图像双缓冲：** SDRAM 预取与当前通道计算重叠，以太网接收与推理过程重叠。
- **图像分包协议：** 每个图像包都携带帧号、字节偏移和负载长度。
- **完整性检查：** 返回权重哈希和灰度哈希，可检测 SDRAM 重排和预处理不一致。
- **硬件周期计时：** 结果包直接携带加速器周期数，不受 UDP 传输耗时影响。
- **双以太网模式：** 使用 `KEY0` 在 100 Mbps 和 1 Gbps 数据通路之间切换。

## 系统架构

```mermaid
flowchart LR
    A["JPG / PNG"] --> B["电脑：缩放到 227 × 227"]
    B --> C["电脑：RGB565 + UDP分包"]
    C --> D["FPGA：帧号与偏移检查"]
    D --> E["RGB565 → 整数灰度"]
    E --> F["双 32 × 32 图像Bank"]
    G["QAT v2部署文件"] --> H["UDP权重上传"]
    H --> I["SDRAM：31,232 × 16位字"]
    I --> J["双权重Bank预取"]
    F --> K["100 MHz四路LeNet核心"]
    J --> K
    K --> L["帧号 + 标签 + 得分 + 哈希 + 周期"]
    L --> M["电脑端指标与CSV报告"]
```

电脑和 FPGA 构成双帧流水线。FPGA 对第 *N* 帧进行分类时，电脑可以同时
解码下一张图、生成 RGB565、进行 UDP 传输并将其写入另一个灰度图 Bank。

## 模型与数据通路

### 网络结构

```text
1 × 32 × 32
→ Conv(1, 6, 5 × 5) → ReLU → MaxPool
→ Conv(6, 16, 5 × 5) → ReLU → MaxPool
→ Conv(16, 120, 5 × 5) → ReLU
→ FC(120, 84) → ReLU
→ FC(84, 1)
```

| 属性 | 数值 |
|---|---:|
| 任务 | 图像二分类 |
| 标签 | `0 = Negative（无裂纹）`，`1 = Positive（有裂纹）` |
| 参数量 | 60,941 |
| 权重精度 | 有符号 INT8 |
| 激活精度 | 有符号 INT16 |
| 加速器时钟 | 100 MHz |
| 并行 MAC 路数 | 4 |
| 有效部署数据流 | 31,041个16位字 |
| 填充后 SDRAM 部署镜像 | 31,232字 / 62,464字节 |

FPGA 使用 `raw_score >= 0` 作为正类判定条件。由于
`sigmoid(logit) >= 0.5` 等价于 `logit >= 0`，因此硬件中不需要实现
Sigmoid。电脑端仅在显示结果时把原始得分换算成概率。

### 图像预处理

发送端使用 LANCZOS 将输入图片缩放为 `227 × 227`，然后编码为大端序
RGB565。FPGA 只保留 LeNet 所需的采样点：

```text
source_coordinate(k) = floor(k × 227 / 32),  k = 0 ... 31
```

RGB565 各通道通过位复制扩展为 8 位，然后使用 BT.601 整数近似公式：

```text
Y = (77 × R8 + 150 × G8 + 29 × B8 + 128) >> 8
```

训练、CPU 整数验证、UDP 发送和 RTL 推理均采用同一套预处理流程。

## 实测结果

### 分类效果

部署后的 FPGA 使用固定的 4,000 张测试集进行了评估：

| 指标 | 结果 |
|---|---:|
| 样本数 | 4,000 |
| TN / FP / FN / TP | 1,985 / 10 / 9 / 1,996 |
| 准确率 | **99.525%** |
| 精确率 | 99.501% |
| 召回率 | 99.551% |
| 特异度 | 99.499% |
| F1 分数 | 99.526% |
| 平衡准确率 | 99.525% |
| UDP + FPGA 平均往返时间 | 7.655 ms |
| 往返时间 P50 / P95 | 7.536 / 9.225 ms |

4,000 个结果均具有正确的 SDRAM 权重哈希，并且每一帧的 FPGA 灰度哈希
都与电脑端参考值一致。

### 当前 RTL 推理预测

加速器纯推理时间由 RTL 从接受 `start` 开始计数，到产生 `done` 停止。
该时间包含 `32 × 32` 输入复制、SDRAM 权重读取以及全部 LeNet 层，但
**不包含** UDP 图像接收、图像传输和 UDP 结果回传。

| 指标 | 结果 |
|---|---:|
| 验证方式 | 12个连续 RTL 向量，帧间不复位 |
| FIFO 正常供数 | **121,065 cycles / 1.21065 ms / 826.003 FPS** |
| 注入 FIFO 断供 | 125,266 cycles / 1.25266 ms / 798.301 FPS |
| 消耗的有效权重字 | 31,041 |
| 有序权重哈希 | `0x21D11DCD` |
| Quartus 目标时钟 | 100 MHz，时序已闭合 |

以上是当前 RTL 的 ModelSim 与布局布线后 STA 预测，不是新版实板测量。
12 个向量的标签、raw score、灰度哈希、权重哈希和字数均与冻结整数参考
逐项一致。当前 RTL 精确软件参考还对历史 4,000 帧硬件 CSV 做了回放，
`4,000 / 4,000` 的标签和 raw score 完全相同，因此数据流优化没有改变文档
中的 `99.525%` 判定准确率。

旧版实板记录为 `377,666` 周期（`264.784 FPS`），双帧 UDP 流水为
`260.558 FPS`。这些数字仍作为历史板级基线保留，但对应旧权重格式和旧
数据通路。当前核心周期数下降 **67.94%**、预测容量提升 **3.12倍**，达到
四 MAC 算术下限的 85.9%；实际板级吞吐仍需重新连接 FPGA 后复测。

### CPU、GPU、QAT与PTQ对比

下表中的 CPU/GPU 数值只测量预处理张量已经位于目标设备时的 FP32 模型
内核，不是端到端网络测试，不能直接与 FPGA UDP 往返时间比较。

| 平台 / 模型 | Batch | 延迟 | 吞吐率 | 准确率 |
|---|---:|---:|---:|---:|
| Intel Core i9-13900HX，FP32 | 1 | 0.352 ms | 2,839.6 FPS | 99.525% |
| RTX 4060 Laptop GPU，FP32 | 1 | 0.366 ms | 2,733.9 FPS | 99.525% |
| RTX 4060 Laptop GPU，FP32 | 64 | 0.390 ms/batch | 163,901.5 images/s | 99.525% |
| FPGA QAT，当前RTL预测 | 1 | 1.211 ms | 826.0 FPS | 99.525% |

| 量化方法 | 准确率 | 说明 |
|---|---:|---|
| QAT前FP32模型 | 99.525% | 固定4,000张测试集 |
| 转换后的QAT模型 | 99.550% | 微调5轮 |
| 静态PTQ模型 | 99.550% | 使用512张图片校准 |
| 部署后的FPGA QAT | 99.525% | 整数RTL结果 |

完整图表和基准数据位于
[`doc/performance_charts/zh_CN`](doc/performance_charts/zh_CN/) 和
[`benchmark_data.json`](doc/performance_charts/benchmark_data.json)。

## FPGA资源占用

Quartus Prime 18.0 已针对 `EP4CE10F17C8` 成功编译带硬件计时的设计：

| 资源 | 已使用 | 总量 | 占用率 |
|---|---:|---:|---:|
| 逻辑单元 | 8,098 | 10,320 | **78.5%** |
| 组合函数 | 6,594 | 10,320 | 63.9% |
| 专用逻辑寄存器 | 4,770 | 10,320 | 46.2% |
| 片上存储位 | 235,008 | 423,936 | 55.4% |
| M9K块 | 44 | 46 | **95.7%** |
| 9位嵌入式乘法器 | 16 | 46 | 34.8% |
| PLL | 2 | 2 | **100.0%** |
| I/O引脚 | 59 | 180 | 32.8% |

所有已分析时钟域的寄存器路径均通过时序检查，TNS 为零。在 1.2 V、85 ℃
慢速角下，100 MHz 加速器域最紧 setup slack 为 `+0.318 ns`，125 MHz
UDP/RGMII 接收域为 `+0.342 ns`；所有工艺角中的最差 hold slack 为
`+0.099 ns`。两个 PLL 均已占用。外部 SDRAM/RGMII 引脚延迟依赖板卡和
外设数据手册，在没有实板参数时不宣称已经完成板级验证。

<p align="center">
  <img alt="FPGA资源占用" src="doc/performance_charts/zh_CN/08_fpga_resource_utilization.png"/>
</p>

## 环境要求

### 硬件

- 搭载 `EP4CE10F17C8N` 的 Cyclone IV 开发板
- 板载 SDRAM 和 RGMII 以太网 PHY
- USB-Blaster 兼容 JTAG 下载器
- 带有 100 Mbps 或 1 Gbps 以太网接口的电脑

### 软件

- Quartus Prime Standard 18.0
- Python 3
- Python 依赖：

```powershell
python -m pip install pillow numpy matplotlib
```

UDP 脚本默认使用仓库内已经纳入版本管理的 QAT 部署权重：

```text
model/fpga_weights/fpga_deploy.npz
```

训练和 QAT 导出还需要 PyTorch：

```powershell
python -m pip install -r model\requirements.txt
```

## 训练与权重导出

项目的 [`model/`](model/README.md) 目录包含完整的 LeNet 核心流程，并且
训练预处理与 RTL 的 RGB565、227 到 32 采样和整数灰度化严格一致。

```powershell
# FP32训练、QAT微调、量化转换与FPGA权重导出
python model\train_and_export.py C:\path\to\Dataset

# 对导出的FPGA权重执行位精确CPU验证
python model\validate_fpga.py C:\path\to\Dataset --limit-per-class 1000
```

数据集和 PyTorch 检查点不纳入 Git，开发板直接使用的紧凑
`fpga_deploy.npz` 会保留在仓库中。分阶段命令和部署格式说明见
[模型流水线文档](model/README.md)。

## 快速开始

### 1. 配置电脑网卡

使用静态 IPv4 配置：

```text
电脑地址   : 192.168.1.102
子网掩码   : 255.255.255.0
FPGA地址   : 192.168.1.10
UDP端口    : 1234
```

建议将电脑和开发板直接连接。使用 `KEY0` 选择与实际链路一致的 FPGA
以太网模式，然后等待 PHY 链路灯稳定。

### 2. 编译并烧录FPGA

按照[编译与烧录](#编译与烧录)中的说明编译 Quartus 工程并烧录生成的
SOF。

### 3. 发送单张图片

在项目根目录运行：

```powershell
python tools\send_image.py examples\images\00001.jpg `
  --bind-ip 192.168.1.102 `
  --timeout 20
```

每次重新烧录、复位或断电后的第一次运行会先把权重上传到 SDRAM。上传
成功后，脚本会打印 QAT2 checksum、帧诊断信息、预测标签、得分和纯推理
周期数。

未复位 FPGA 时，后续图片可以跳过权重上传：

```powershell
python tools\send_image.py path\to\next_image.jpg `
  --bind-ip 192.168.1.102 `
  --skip-weights `
  --timeout 20
```

如果 100 Mbps 模式下权重上传不稳定，可增加 `--delay 0.001`。

## 以太网速率选择

`KEY0` 低有效，经过按键去抖后切换一次 FPGA 以太网数据通路。上电默认
为 100 Mbps。

| 指示 | 含义 |
|---|---|
| `LED0`亮 | FPGA数据通路选择为100 Mbps |
| `LED1`亮 | FPGA数据通路选择为1 Gbps |
| 按下`KEY0` | 切换模式，并同时复位PHY、UDP应用层、加速器和SDRAM控制器约100 ms |

切速会主动丢弃未完成的图像/权重包并清除“模型已加载”标志。等待链路和
SDRAM 重新初始化后，应重新运行发送端，让其先上传模型再发送图像。

开发板没有通过 MDIO/MDC 控制 PHY 速率，因此 FPGA 选择的模式必须与
PHY 和电脑网卡协商出的实际速率一致。即使 FPGA 数据通路模式错误，链路
灯仍可能闪烁。

## 数据集测试

数据集根目录必须包含 `Negative` 和 `Positive` 两个子目录：

```text
Dataset/
├── Negative/
│   ├── 00001.jpg
│   └── ...
└── Positive/
    ├── 00001.jpg
    └── ...
```

先进行小规模、非流水验证：

```powershell
python tools\send_dataset.py path\to\Dataset `
  --bind-ip 192.168.1.102 `
  --pipeline-depth 1 `
  --limit-per-class 10 `
  --timeout 20
```

确认正确后运行双帧流水：

```powershell
python tools\send_dataset.py path\to\Dataset `
  --bind-ip 192.168.1.102 `
  --pipeline-depth 2 `
  --workers 4 `
  --timeout 20
```

脚本会输出混淆矩阵、准确率、精确率、召回率、特异度、F1 分数、平衡
准确率、往返延迟分位数、预处理时间、FPGA 纯推理周期、流水 FPS、端到端
FPS，并保存每张图片对应的 CSV 记录。

## 编译与烧录

在可以直接调用 Quartus 可执行程序的终端中运行：

```powershell
quartus_sh --flow compile prj\eth_sdram_lcd
quartus_pgm -m JTAG -o "p;prj\output_files\eth_sdram_lcd.sof"
```

使用本项目已验证的 Quartus 安装位置：

```powershell
& "G:\intelFPGA\18.0\quartus\bin64\quartus_sh.exe" `
  --flow compile prj\eth_sdram_lcd
```

目标器件为 `EP4CE10F17C8`。烧录前应检查 Fitter 和 Timing Analyzer
报告，尤其是在修改 125 MHz RGMII 接收时钟域或加速器流水线之后。

## UDP协议

所有多字节字段均使用网络字节序，即大端序。

| 方向 | 消息 | 负载 |
|---|---|---|
| 电脑 → FPGA | `WGHT + word_count:u32` | 后续发送31,232个大端序16位字 |
| FPGA → 电脑 | `QAT2 + checksum:u32` | 确认实际收到的权重数据流 |
| 电脑 → FPGA | `IMGP + offset:u32 + frame_id:u32 + length:u16` | 后续为一段RGB565图像数据 |
| FPGA → 电脑 | `ACK! + frame_id:u32` | 完整帧已接收 |
| FPGA → 电脑 | `NAK! + frame_id:u32` | 帧被拒绝，发送端进行重试 |
| FPGA → 电脑 | `LNET + frame_id:u32 + label:u8 + score:i32 + weight_hash:u32 + gray_hash:u32 + cycles:u32` | 25字节带计时推理结果 |

一帧完整输入图像包含：

```text
227 × 227 × 2 = 103,058字节
```

当前发送端使用带独立地址的分包，使丢包或乱序包不会悄悄地导致整帧后续
数据发生偏移。

## 项目结构

```text
59_eth_sdram_lcd/
├── rtl/
│   ├── eth_sdram_lcd.v          # 顶层集成
│   ├── eth_speed_ctrl.v         # KEY0百兆/千兆选择
│   ├── image_gray_32x32.v       # RGB565采样与灰度化
│   ├── lenet_accel.v            # 四路W8A16 LeNet核心
│   ├── lenet_udp_app.v          # UDP命令、SDRAM与帧调度
│   ├── eth_top/                 # ARP、UDP和RGMII传输
│   └── sdram/                   # SDRAM控制器和FIFO
├── prj/                         # Quartus工程、约束和IP
├── sim/                         # ModelSim测试平台与向量
├── model/
│   ├── preprocess.py            # FPGA精确图像预处理
│   ├── lenet.py                 # 模型定义与训练数据加载
│   ├── train_and_export.py      # FP32训练和QAT流水线
│   ├── export_fpga_qat.py       # QAT v2 FPGA权重导出
│   ├── validate_fpga.py         # 位精确CPU模型验证
│   └── fpga_weights/            # 纳入版本管理的部署权重
├── examples/
│   └── images/                  # 用于快速硬件检查的小型输入
├── results/
│   ├── reference/               # 纳入版本管理的最终基准证据
│   └── latest/                  # 本地测试输出，已被Git忽略
├── tools/
│   ├── lenet_deploy.py          # 部署打包与整数参考
│   ├── send_image.py            # 单图部署与推理
│   ├── send_dataset.py          # 数据集测试与指标
│   └── plot_performance_*.py    # 中英文性能图
└── doc/                         # 引脚表、报告、排错记录和图表
```

## 验证与诊断

项目在多个层次验证完整数据通路：

1. **权重 checksum** 检查 UDP 上传数据流。
2. **有序权重哈希** 检查从 SDRAM 读出的字顺序。
3. **灰度哈希** 检查 RTL 实际使用的 `32 × 32` 像素。
4. **帧号** 将流水线中的每个结果与输入图片对应。
5. **周期计数** 在不包含 UDP 耗时的情况下测量加速器延迟。
6. **ModelSim 测试平台** 覆盖灰度化、LeNet 核心、UDP 应用层和两种
   RGMII 模式。

常用检查命令：

```powershell
python -m compileall -q model tools
python model\validate_fpga.py path\to\Dataset `
  --limit-per-class 1 --no-qat
python tools\send_dataset.py path\to\Dataset `
  --bind-ip 192.168.1.102 `
  --pipeline-depth 1 `
  --limit-per-class 1 `
  --timeout 20
```

如果 `weight_hash` 或 `gray_hash` 与期望值不一致，应停止测试并先修复
数据通路问题，不能继续解释准确率结果。

## 项目文档

- [文档索引](doc/README.md)
- [核心 RTL 模块设计文档](doc/modules/README.md)
- [性能图与测试口径](doc/性能对比图.md)
- [FPGA图像预处理](doc/图像预处理.md)
- [优化方案与最终效果](doc/项目优化方案与最终效果.md)
- [问题排查与解决记录](doc/项目问题排查与解决记录.md)
- [英文性能图](doc/performance_charts/en_US/)
- [中文性能图](doc/performance_charts/zh_CN/)
- [开发板I/O引脚分配表](doc/开拓者FPGA开发板IO引脚分配表.xlsx)

## 已知限制

- FPGA 应用层没有实现 ICMP Echo，`ping 192.168.1.10` 超时不能证明 UDP
  数据通路不可用。
- 权重上传还没有实现逐包完整重传，100 Mbps 模式下可能仍需要较小的
  分包延迟。
- FPGA 的两个 PLL 已全部占用。
- 125 MHz RGMII 接收时钟域的时序余量较小。
- 训练数据集和 PyTorch 检查点不纳入版本管理；可直接使用的 FPGA 部署
  权重位于 `model/fpga_weights/`。
- RTL 和引脚约束面向当前 Cyclone IV 开发板，迁移到其他板卡时需要适配。
