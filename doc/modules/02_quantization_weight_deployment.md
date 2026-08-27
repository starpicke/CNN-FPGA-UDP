# 定点量化与 INT8 权重部署

本文解释训练导出的部署包如何变成 `rtl/lenet_accel.v` 消费的 SDRAM 字流，以及软件参考为何可以与 RTL 逐位一致。实现入口是 `tools/lenet_deploy.py`，归一化和打包结果由 `sim/generate_lenet_vectors.py` 生成仿真 hex。性能与准确性证据来自 ModelSim/软件离线对照；没有连接真实 FPGA，上传吞吐和实板分类时间仍需板级复测。

## 先建立直觉：为什么要量化

训练软件喜欢用浮点数，例如 `0.0375`、`-1.284`；小型 FPGA 更擅长处理有限位宽的整数。量化就是双方约定一把“隐形刻度尺”：硬件只保存整数，软件知道这个整数代表多大的真实值。

例如约定 1 个整数单位代表 `0.01`，那么真实值 `1.23` 可以保存为整数 `123`。参与计算时先做整数乘加，必要时再用另一个比例换到下一层的刻度。这个项目中的 `mult_q24` 就承担“换刻度”的工作。

本文最需要分清三类数：

| 数 | 硬件格式 | 白话含义 |
|---|---|---|
| activation | signed 16-bit | 输入图片或上一层产生的特征 |
| weight | signed INT8 | 模型学到的系数，模型上传后保持不变 |
| accumulator/bias | signed 32-bit | 很多次“激活×权重”相加的较大中间值 |

`W8A16` 就是 weight 用 8 位、activation 用 16 位。累加器用 32 位，是为了多项相加时不容易溢出。

### Q24 不表示“这个数有 24 位”

Q24 在本文中表示乘数隐含除以 `2^24`。当前 `m` 用 uint16 保存，例如 `m=32,768` 代表的实际倍率是 `32,768 / 16,777,216 = 1/512`。如果 `acc=51,200`，重缩放后就约为 `100`。因此：

```text
scaled = (acc × m + 2^23) >>> 24
```

可以读成：“先乘倍率的整数编码，加半个单位做四舍五入，再除以 `2^24`”。`>>>` 必须是保留符号的算术右移。

### 从一个灰度字节到网络输入的例子

以灰度 `128` 为例：

```text
numerator = 128 × 2257 - 285720 = 3,176
centered  = 3,176 >>> 12 = 0
```

所以中灰色附近会落在零点附近。以灰度 `0` 为例，右移结果小于 `-58`，最终被下限钳成 `-58`。这说明“灰度 0～255”进入网络后不再是无符号范围，而是以零点为中心的有符号整数。

### 从 NPZ 到 SDRAM 的整条链

```text
训练/导出得到 fpga_deploy.npz
        |
        | 每层取 weight、bias_acc、mult_q24
        v
lenet_deploy.py 按 layer/out_channel 排列 record
        |
        | 两个 INT8 打包成一个 16-bit word
        v
补零到 31,232 words -> 通过 WGHT/UDP 上传 -> SDRAM
        |
        v
lenet_accel 按完全相同的固定顺序逐通道读回
```

record 没有自带层号或通道号。它像一本没有页码的表格，读写双方只能靠“约定好的顺序”保持一致；中间少一个 word，后面所有通道都会整体错位。

### 端序的具体例子

假设两个 signed INT8 权重依次是 `-2` 和 `3`。它们的 8 位二补码分别是 `0xFE`、`0x03`，打包后的 16 位 word 是：

```text
word = {第二个权重, 第一个权重} = 16'h03FE
网络发送字节顺序                     03 FE   // 16 位 word 大端发送
RTL 解包                           FE -> -2，03 -> 3
```

看起来既有“大端”又有“低字节先放较小 weight index”，很容易混淆。记法是：协议发送一个 16 位 word 时高字节先走；但这个 word 内部的低 8 位代表较小的权重下标。

### 修改量化时不能只改一处

必须把训练导出、Python 定点参考、权重打包、RTL 算术和仿真期望看成一个整体。任何公式或位宽变化，都至少要重新生成 NPZ/hex，并比较 gray hash、weight hash、raw score 和 label。只看 label 可能掩盖数值已经轻微错误的问题。

## 1. 量化约定

部署包 `model/fpga_weights/fpga_deploy.npz` 是 format version 2，包含每层 INT8 权重、32 位累加域 bias、Q24 重缩放乘数和激活上限。核心约定是：

* 激活是以零点为中心的 signed 16-bit 值，语义上仍是 quint8 减去 zero point。
* 权重是 signed INT8，权重零点为 0。
* bias 已位于 `activation × weight` 的累加域，RTL 直接加到 32 位 accumulator。
* 每个输出通道单独保存 `mult_q24`，把累加域重新量化到下一层激活域。
* `QSHIFT=24`，乘法结果采用 round-to-nearest 的 `+2^23` 后右移 24。
* ReLU 之后再执行层专用饱和，避免中间 RAM 存储超出训练时的量化范围。

`load_quantized()` 会检查 `format_version==2`。若误用旧 archive，工具会明确报错，而不是静默产生与 RTL 不兼容的字流。

## 2. 输入灰度量化

### 2.1 RTL 精确公式

`rtl/lenet_accel.v` 的 `normalized_stage` 使用整数仿射式代替 256 项 LUT：

```text
numerator = gray_u8 * 2257 - 285720
centered  = arithmetic_shift_right(numerator, 12)
centered  = max(centered, -58)
```

其中 `gray_u8` 是 0～255 的无符号 8 位输入，乘积在 RTL 中扩展到有符号 22 位；`>>>` 是算术右移。下限 -58 对应 quint8 饱和后的零点中心值。硬件没有使用输入浮点 scale，而是使用该有理数近似，使所有 256 个灰度值与部署参考的整数表达式一致。

### 2.2 软件镜像

`tools/lenet_deploy.py::normalize_gray()` 明确执行同一公式：

```python
numerator = gray_u8.astype(np.int32) * 2257 - 285720
centered = np.maximum(numerator >> 12, -58).astype(np.int16)
```

`input_lut` 仍保存在 archive 中用于诊断和版本追踪，但当前 RTL/software bit-exact 路径不依赖它。修改输入量化时必须同步 `normalize_gray()`、RTL 的 `input_quant_numer`、向量生成器和期望 hash，不能只更新训练元数据。

## 3. 每层定点计算

设输入激活为 `a`，INT8 权重为 `w`，bias 为 `b`，输出通道乘数为 `m`。硬件累加语义为：

```text
acc = b + Σ (signed(a) × signed(w))
scaled = floor((acc × m + 2^23) / 2^24)
relu_sat = clamp(max(scaled, 0), 0, activation_limit)
```

代码中的 `_requant_relu()` 用 `int64` 参考执行相同表达式，之后转换到 `int16`。RTL 为了时序和 DSP 资源把 32×17 乘法拆为：

```text
high = signed(acc[31:16]) × signed({1'b0, m})
low  = unsigned(acc[15:0]) × unsigned(m)
product = (sign_extend(high) <<< 16) + zero_extend(low) + 2^23
scaled = product >>> 24
```

`m` 来自 16 位 `mult_mem_*`，通过 `{1'b0,rescale_mult}` 扩展为 17 位正数。高半部分必须符号扩展，低半部分必须无符号扩展；任何一处改成普通 unsigned 都会在负累加值附近产生误差。

当前部署包中的激活上限由 `*_activation_max` 导出并在 RTL 固化为：

| 层 | RTL 信号/常量 | 上限 |
|---|---|---:|
| C1 | `spatial_activation_limit` / `activation_limit` | 191 |
| C3 | `spatial_activation_limit` / `activation_limit` | 200 |
| C5 | `activation_limit` | 192 |
| FC1 | `activation_limit` | 180 |
| FC2 | 不执行 requant/ReLU | — |

C1/C3 的四路空间并行先对四个卷积位置分别完成 `acc`、requant、ReLU，再做 2×2 最大池化；这与软件 `_max_pool(_conv(...))` 的顺序一致。C5/FC 的四 lane 是 K 维并行，先把 lane 累加归约为单一 `acc`，再执行一次 requant。

## 4. NPZ 中的部署字段

每层 `conv1`、`conv2`、`conv3`、`fc1`、`fc2` 至少包含下列字段：

| 字段 | 形状/类型 | 作用 |
|---|---|---|
| `<layer>_w` | INT8，形状为 `[out, in, kh, kw]` 或 `[out, in]` | 对称 signed weight |
| `<layer>_bias_acc` | INT32，长度 `out` | 已在激活×权重累加域的 bias |
| `<layer>_mult_q24` | uint16，长度 `out` | Q24 重缩放乘数 |
| `<layer>_activation_max` | INT32 标量 | ReLU 后饱和上限 |
| `<layer>_weight_scale` | float 数组 | 训练/导出诊断信息，不直接进 RTL |
| `<layer>_input_scale`, `<layer>_output_scale` | float 标量 | 量化校准记录 |
| `<layer>_output_zero_point` | INT32 标量 | 训练导出元数据；硬件中间值已经中心化 |

额外字段 `format_version`、`qshift`、`input_scale`、`input_zero_point`、`input_lut` 和 `score_scale` 用于版本和软件参考。`score_scale` 只将最终 raw score 转成浮点 logit 供软件报告；RTL 的 `result_score` 仍是未经该浮点比例缩放的 32 位整数。

## 5. SDRAM record 格式

`build_weight_words()` 按 `LAYER_NAMES = (conv1, conv2, conv3, fc1, fc2)` 和输出通道顺序展开模型。每个输出通道是一条 record：

```text
word 0: bias_acc[31:16]
word 1: bias_acc[15:0]
word 2: mult_q24[15:0]
word 3+: packed INT8 weights
```

每个 16 位 word 装两个 signed INT8，低字节先放较小的 weight index：

```text
word = { weight[2*i+1][7:0], weight[2*i][7:0] }
```

RTL loader 在 `load_capture_count==0/1/2` 分别捕获 bias high、bias low、multiplier；后续奇数 half-word 先进入 `loader_pack_build[15:0]`，偶数 half-word 组成 `{rd_data, loader_pack_build[15:0]}` 写入 `weight_mem_*`。如果该 record 的 weight 数为奇数，最后一个低字节写入、high byte 补 0；补 0 不参与有效 MAC，因为 `kernel_size` 只发起有效项。

record 不包含 layer/channel header；解析顺序完全由当前 `layer`、`out_ch` 和 `next_kernel_size` 决定。因此改变 record 顺序、加入额外字段或改变 bias 端序都会使后续通道整体错位。

## 6. 有效长度、padding 和上传

当前有效 SDRAM 字数为：

```text
WEIGHT_WORDS = 31,041
SDRAM_WORDS  = 31,232    // 122 × 256-word burst
IMAGE_BYTES  = 62,464    // 31,232 × 2
```

`build_weight_words()` 先断言构建结果恰为 31,041，再以零填充到 31,232；`build_weight_payload()` 以大端 `>u2` 输出网络 payload，使每个 16 位 SDRAM word 的字节顺序与上传协议一致。padding 只是控制器 burst 对齐，不是额外权重 record。loader 由 `loader_weight_words = (loader_kernel_size+1)>>1` 计算当前 record 的有效 weight word 数，只对有效 record 设置 ready。

上传端和顶层 SDRAM 地址窗口必须同时使用 62,464 字节。若仍使用旧的 61,440 words/122,880 bytes 常量，会发生模型尾部截断或把下一个协议数据当作权重。部署包的两个常用指纹是：有效流的顺序 `debug_weight_hash = 0x21D11DCD`，上传 image 的 checksum 记录为 `0x374A278F`；hash 和 checksum 的算法/范围不同，不能互相替代。

## 7. 生成和验证流程

### 7.1 生成部署字流

从仓库根目录执行 Python 工具：

```powershell
python tools\lenet_deploy.py
```

在仿真回归中，`sim/generate_lenet_vectors.py` 从仓库内的 `model/fpga_weights/fpga_deploy.npz` 载入模型，生成 `sim/lenet_weights.hex` 和灰度向量。不要让脚本回退到仓库外的同名 `lenet` 目录，否则软件参考、RTL hex 和当前代码可能不是同一版本。

### 7.2 软件参考对照

`fixed_inference()` 依次执行：

```text
gray -> normalize_gray
     -> conv1 -> max_pool
     -> conv2 -> max_pool
     -> conv3 -> flatten
     -> fc1 -> ReLU/saturation
     -> fc2 -> score / score_scale
```

它返回 `(label, score, logit)`。其中 `score` 应与 RTL `result_score` 逐位相同；`logit` 是乘 `score_scale` 后的浮点展示值，不能拿来直接和 RTL 32 位端口比较。

### 7.3 RTL 回归

完整 ModelSim 入口：

```powershell
pwsh -File sim\run_modelsim.ps1
```

至少应覆盖：

* `sim/lenet_accel_tb.v`：输入量化、固定 score=22091、label、31,041 个消费字、weight/gray hash，以及 FIFO 空洞场景。
* `sim/lenet_accel_multivector_tb.v`：12 个向量、两个灰度 bank、无帧间复位，检查 score、label、hash 和字数在 bank 翻转后仍一致。
* `sim/lenet_udp_app_tb.v`：上传 record 对齐、帧/结果协议和推理期间冲突 `WGHT` 的丢弃行为。

当前 12-vector 回归及历史 4,000 条硬件 CSV 软件参考比对记录为：label/raw score/hash/word count 12/12 匹配，历史 label/raw score 4,000/4,000 匹配。这证明当前模型和 RTL 的 bit-exact 一致性，不等价于开发板实测精度。

## 8. 端序、符号和边界规则

### bias

上传顺序是 high 16 位再 low 16 位；RTL 以 `{loader_bias_hi, rd_data}` 恢复 signed 32 位。Python 在输出前先 `& 0xFFFFFFFF`，因此负 bias 的二补码不会被 Python 的无界整数符号干扰。

### weight

每两个权重为 low byte first；RTL 的 `packed_weight_0` 取 bits `[7:0]`，`packed_weight_1` 取 `[15:8]`，依此类推。每个 byte 先符号扩展到 16 位，再与 signed activation 相乘。将整个 16 位 word 交换字节会导致每两个 MAC 对调，通常表现为精度大面积下降而不是仿真 X。

### multiplier

`mult_q24` 作为正的 uint16/17 位参与乘法；不要对它做 signed 8/16 位符号解释。舍入常数 `2^23` 必须在乘积重组前加入，且必须使用算术右移 `>>>24`。

### odd kernel 和 burst padding

奇数 weight 数只补一个 high byte 0；record 结束的 padding word 全为 0。有效 MAC 发起计数来自 `kernel_size`，不是 RAM 的物理容量。任何以“读满 32 位 word RAM”代替“按 record 的 kernel_size 停止”的实现都会把补零或下一条 record 纳入累加。

## 9. 故障排查清单

| 现象 | 优先检查 |
|---|---|
| 所有 score 都偏离且 hash 正确 | `bias_acc` 域、Q24 `+2^23` 舍入、激活上限或输入量化公式 |
| hash 从第一字就错 | payload 大小端、bias high/low 顺序、`rd_data` 是否延迟一拍 |
| 前几层正确、后续层整体错位 | 某 record 的 kernel word 数、奇数尾字、`next_kernel_size` 或通道顺序 |
| 只有负值附近错误 | signed/unsigned 乘法、`>>>` 与 `>>`、高半乘法的 sign extension |
| 灰度 hash 错但权重 hash 正确 | `start_bank`/`gray_bank`、双时钟写入、`normalize_gray` 的 2257/285720/12 常数 |
| score 相同但浮点 logit 不同 | 检查 `score_scale` 的模型版本；RTL 只输出 raw score |
| 上传后推理中模型被破坏 | `rtl/lenet_udp_app.v` 应在 busy/queued 状态消耗并丢弃冲突 `WGHT` payload，而不是覆盖 SDRAM |

修改量化格式或 record 后，建议按“重新导出 NPZ → 重新生成 hex → Python fixed_inference → 单帧 RTL → 12 帧连续 RTL → UDP 回归”的顺序验证，并在提交前运行 `git diff --check`。任何新增性能数字都要同时标明是仿真/STA 预测还是实际开发板测量。
