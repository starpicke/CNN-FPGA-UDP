# LeNet 五层定点推理加速器

本文说明 `rtl/lenet_accel.v` 的 RTL 结构、时序和实现边界。该模块是面向 Cyclone IV 的四通道固定点 LeNet-5 推理引擎，不执行训练，也不生成浮点结果。文中性能数字来自 ModelSim 仿真和 Quartus 静态时序分析（STA）预测；当前没有接入真实 FPGA 开发板，不能视为实板测量值。

## 先建立直觉：它到底在做什么

这个模块的输入可以看成两样东西：一张已经准备好的 `32×32` 灰度图，以及训练完成后固定不变的一整套权重。它的输出也只有两样关键东西：一个有正负号的 `score`，以及由 score 符号直接得到的二分类 `label`。

它不“学习”，只“做题”。训练在 PC 上完成，FPGA 做的工作类似把同一套乘加公式高速重复很多次：

```text
取输入值 a 和权重 w -> 相乘 -> 累加到 acc
                       -> 缩放成下一层能保存的整数
                       -> ReLU/池化
                       -> 送入下一层
```

所谓“五层”就是让数据依次经过 C1、C3、C5、FC1、FC2。前两层从图像中寻找局部特征，中间层把这些特征组合起来，最后两层给出分类分数。

### 一帧推理可以分成 6 步

1. 上层把 1024 个灰度值写进灰度 bank 0 或 bank 1。
2. `start` 到来后，加速器锁住本帧 bank，并把 1024 个字节复制、归一化到内部四份 RAM。
3. 加速器通过 `rd_load/rd_valid/rd_en` 要求 SDRAM 读 FIFO 从模型开头供数。
4. 对每个输出通道先读 bias、缩放乘数和权重，再完成这一通道的全部乘加。
5. 当前通道计算时，另一组权重 bank 预取下一个通道，所以“计算”和“取下一份材料”可以重叠。
6. FC2 完成后发布 `result_score` 和 `result_label`，`done` 拉高一个周期。

### 为什么同一份激活 RAM 要复制四份

这里的“四路”不是四个互不相关的神经网络，而是四个并行计算 lane。普通片上 RAM 的独立读口有限，如果四个 lane 同一拍要读四个地址，只放一份 RAM 很难同时满足。工程因此保存四份内容完全相同的激活，让每个 lane 独占一个读口。它用更多 RAM 换来了更简单、更快的并行读取。

四个 lane 在不同层还有两种不同分工：

| 所在层 | 四个 lane 同时做什么 | 最后怎样合并 |
|---|---|---|
| C1、C3 | 同一个输出通道的四个相邻空间位置 | 取四者最大值，顺便完成 `2×2` 最大池化 |
| C5、FC1、FC2 | 同一个输出节点的四个不同输入项 | 把四路部分和相加 |

这正是后文“空间并行”和“K 维并行”的含义。第一次阅读时只要先抓住：前两层是“同时算四个位置”，后三层是“同时算四项乘法”。

### 用一个极小例子理解乘加、缩放和 ReLU

假设某个输出只需要 3 项，输入是 `[10, -2, 5]`，权重是 `[3, 4, -1]`，bias 是 `7`，那么累加器得到：

```text
acc = 7 + 10×3 + (-2)×4 + 5×(-1) = 24
```

真实网络每个输出要累加 25、84、120、150 或 400 项。累加结束后不能直接把 32 位 `acc` 塞进下一层 RAM，所以再乘 `mult_q24`、右移 24 位，把数值范围缩回约 0～200。负数经过 ReLU 变成 0，过大的正数被截到该层上限。

### 第一次看波形只盯这些信号

| 想知道什么 | 先看信号 |
|---|---|
| 有没有真正启动 | `start`、`weights_loaded`、`busy` |
| 灰度帧是否选对 | `start_bank`、`active_bank`、`debug_gray_hash` |
| 权重是否持续供给 | `rd_valid`、`rd_en`、`rd_empty`、`debug_weight_hash` |
| 当前算到哪一层 | `state`、`layer`、`out_ch` |
| 一帧是否完成 | `done`、`result_score`、`result_label`、`result_cycles` |

其余 pipeline valid、context 和地址信号，只有在上述总线表现异常时再继续展开。

## 1. 网络和数据流

硬件实现的网络尺寸如下。`layer` 在 RTL 中使用 0～4 编码。

| `layer` | 网络层 | 输入 | 计算 | 输出存储 | 后处理 |
|---:|---|---|---|---|---|
| 0 | C1/conv1 | 1×32×32 | 6 个 5×5 卷积，6×28×28 | `pool1_mem_*`：6×14×14 | ReLU、2×2 最大池化 |
| 1 | C3/conv2 | 6×14×14 | 16 个 5×5 卷积，16×10×10 | `pool2_mem_*`：16×5×5 | ReLU、2×2 最大池化 |
| 2 | C5/conv3 | 16×5×5 | 120 个 5×5 卷积，120×1×1 | `conv3_mem_*`：120 | ReLU、饱和 |
| 3 | FC1/fc1 | 120 | 84 个 120 输入的全连接节点 | `fc1_mem_*`：84 | ReLU、饱和 |
| 4 | FC2/fc2 | 84 | 1 个 84 输入的全连接节点 | `result_score` | 不再缩放/ReLU |

输入像素先转换为以零点为中心的有符号 16 位值，权重是零点为零的有符号 INT8。中间激活保存在有符号 16 位 M9K 阵列中，乘积和累加为 32 位有符号算术。最后一层的 `post_acc` 是分类 logit 的定点整数形式：`result_label <= ~post_acc[31]`，即非负为 1、负数为 0；不需要计算 sigmoid，因为 sigmoid(logit)≥0.5 与 logit≥0 等价。

## 2. 顶层接口

| 信号 | 方向/宽度 | 作用和约束 |
|---|---|---|
| `clk` | 输入 | 推理、权重读取和状态机时钟；当前按 100 MHz 进行性能预测 |
| `gray_clk` | 输入 | 接收灰度帧 RAM 的写时钟；可与 `clk` 相同或来自以太网接收域 |
| `rst_n` | 输入 | 异步低有效复位 |
| `gray_we`, `gray_addr[9:0]`, `gray_data[7:0]`, `gray_bank` | 输入 | 在 `gray_clk` 域写入两组 1024 字节帧缓存 |
| `start`, `start_bank` | 输入 | 在空闲时启动一帧，并指定要复制的灰度 bank |
| `weights_loaded` | 输入 | 上层确认模型已上传；为 0 时 `start` 被忽略 |
| `rd_load` | 输出 | 请求外部 SDRAM 读 FIFO 清空/复位；复制完 1024 像素后发出 |
| `rd_valid` | 输出 | 允许权重预取，跨到 SDRAM 读取域的使能 |
| `rd_en` | 输出 | FIFO pop；只在 `loader_active`、未达到本记录请求上限且 `!rd_empty` 时为 1 |
| `rd_data[15:0]` | 输入 | 非 show-ahead FIFO 的读出数据；接受 `rd_en` 后下一拍有效 |
| `rd_empty` | 输入 | FIFO 空指示；不得在该信号为 1 时弹出数据 |
| `busy`, `done` | 输出 | 一帧计算期间 `busy=1`；完成时 `done` 脉冲一个 `clk` 周期 |
| `result_label` | 输出 | 最终二分类标签 |
| `result_score[31:0]` | 输出 | 有符号 32 位 raw score/logit |
| `result_cycles[31:0]` | 输出 | `busy` 期间逐周期递增的推理周期数 |
| `debug_weight_hash`, `debug_gray_hash` | 输出 | 对实际消费的权重 FIFO 字和复制后的灰度值做顺序指纹 |

启动协议是：上层先完整写入指定灰度 bank，确认 `weights_loaded`，再给 `start` 一个时钟周期。启动后直到 `done` 不应改写当前 `start_bank`；下一帧可以在另一个 bank 写入。权重 loader 通过 `rd_load` 建立每帧读指针，再用 ping-pong weight bank 预取后续记录。

## 3. 存储器组织和 bank

### 3.1 灰度帧和四路激活

`gray_stage_mem_0/1[0:1023]` 是 `gray_clk` 域的两个 8 位帧缓存。`active_bank` 在 `S_IDLE` 锁存 `start_bank`。`S_COPY` 每周期读一个字节到 `gray_stage_q`，下一阶段把同一个归一化结果广播到四份输入 RAM：

```text
gray_stage_mem[active_bank] -> gray_stage_q -> normalized_stage
                         -> input_mem_0/1/2/3[copy_write_addr]
```

四份副本是有意的：每个 lane 需要一个同步 RAM 读端口，避免综合器把多个独立地址合并成无法满足时序的多端口结构。阵列大小分别是：`input_mem_*[0:1023]`、`pool1_mem_*[0:1175]`、`pool2_mem_*[0:399]`、`conv3_mem_*[0:119]` 和 `fc1_mem_*[0:83]`。四份 memory 内容相同，但地址在 C1/C3 的 2×2 tile 中不同。

### 3.2 权重 ping-pong bank

`weight_mem_0/1[0:99]` 是 32 位打包权重 RAM，`bias_mem_0/1` 是 32 位 bias，`mult_mem_0/1` 是每输出通道的 Q24 重缩放乘数。`active_weight_bank` 指示当前计算通道使用哪一组；计算当前通道时，`loader_bank = ~active_weight_bank`，从 FIFO 预取下一输出通道。`S_NEXT_CH` 翻转 `active_weight_bank`，因此连续通道之间通常不需重新上传整条模型。

非 show-ahead FIFO 的关键时序是：

1. `rd_en` 在当前 `!rd_empty` 下组合产生。
2. FIFO 在该边沿接受 pop 并更新 `rd_data`。
3. `load_capture_valid <= rd_en`，下一边沿用旧的 `rd_data` 捕获。
4. `load_capture_count` 先处理 2 个 bias half-word、1 个 multiplier，再处理 weight half-word。

`load_issue_count` 限制请求数量，避免最后一个记录正在返回时把下一个记录的字误读进来。每个记录结束后设置相应的 `weight_ready_*`。`debug_weight_hash` 只对实际 capture 的字计算，可发现 FIFO 复位、端序或 burst 尾部错误。

## 4. 状态机和一帧时序

`state` 是 5 位状态寄存器，主要状态如下。

| 状态 | 行为 |
|---|---|
| `S_IDLE` | 等待 `start && weights_loaded`，清零周期计数和调试 hash，锁存 `start_bank` |
| `S_COPY_INIT` / `S_COPY` | 逐字节复制 1024 像素并做输入量化；完成后发 `rd_load` |
| `S_RD_RESET` | 等待 32 个 `clk` 周期，让 `rd_load` 跨时钟域并清空异步读 FIFO |
| `S_WAIT_WEIGHT` | 等当前 `active_weight_bank` 的 bias/multiplier/weights ready |
| `S_MAC_INIT` | bias 装入 accumulator，清空 valid/tag 管线，设置卷积坐标和 kernel 计数 |
| `S_MAC` | 发出坐标、读 M9K、乘法和累加；C1/C3 还向独立 spatial post pipeline 投递 tile |
| `S_SP_WAIT` | 仅在 C1/C3 的最后 tile，等待 `spatial_post_valid[6]` 完成最后一次 RAM 写 |
| `S_MAC_REDUCE` / `S_REDUCE_FINAL` | C5/FC 对四路 accumulator 做两级归约；C1/C3 的等价归约在独立 pipeline 中完成 |
| `S_SCALE` / `S_SCALE_MUL` / `S_SCALE_SUM` | 把 32 位累加值乘每通道 Q24 multiplier，并按 Q24 右移 |
| `S_ACTIVATE` / `S_POOL_COMPARE` / `S_STORE` | ReLU+饱和，必要时最大池化，然后写 `conv3_mem_*` 或 `fc1_mem_*` |
| `S_NEXT_CH` | 清空间坐标、翻转权重 bank、选择下一层/通道，并返回 `S_WAIT_WEIGHT` |
| `S_FINAL` | 把 `post_acc` 发布到 `result_score`/`result_label`，撤销 `busy` 并拉高 `done` |

一帧计算顺序不会因权重预取而改变：只有满足对应 bank 的 ready 条件才进入 `S_MAC_INIT`。`result_cycles` 在 `busy` 为 1 的每个 `clk` 上加一。

## 5. C1/C3 的 2×2 空间并行

### 5.1 四 lane 的含义

`spatial_mode = (layer == 0) || (layer == 1)`。这两层不是让四个 lane 处理四个连续输入通道，而是让它们同时处理同一输出通道的一个 2×2 卷积窗口：

```text
lane 0: (2*x,   2*y)
lane 1: (2*x+1, 2*y)
lane 2: (2*x,   2*y+1)
lane 3: (2*x+1, 2*y+1)
```

每 lane 复用相同的 `spatial_weight`，但读自己的输入地址。C1 每个输出通道的 MAC 数为 `kernel_size=25`，C3 为 `kernel_size=150`（6 输入通道×25）。四个 accumulator 都从同一个 channel bias 开始，分别累加四个卷积点；最后以有符号 max tree 取四者最大值，这正是 2×2 max-pool。

### 5.2 context 双缓冲和独立后处理

发起下一个 tile 时，`spatial_mac_context` 翻转：

* context 0 使用 `accumulator_0..3` 和坐标 `spatial_context_x_0/y_0`。
* context 1 使用 `spatial_accumulator_b_0..3` 和坐标 `spatial_context_x_1/y_1`。

`product_context` 沿 valid pipeline 传递，决定最后一个乘积写回哪一组 accumulator。这样 MAC issue 可以继续处理下一 tile，同时前一个 tile 进入由 `spatial_post_valid[6:0]` 标记的后处理。`product_last` 在每个 tile 的最后一个乘积上打标；RTL 用 `spatial_final_acc_* = context_acc + product_pipe_*` 显式包含最后一次加法，避免非阻塞赋值造成少加一项。

独立 spatial 后处理的七个阶段是：

| valid 标签 | 操作 |
|---:|---|
| `spatial_sum_valid`/`[0]` | 锁存四个 final sum，做 `(0,1)`、`(2,3)` 两个有符号 max |
| `[1]` | 两个 pair max 再做最终 max，保存 `spatial_post_acc`，并锁存乘数 |
| `[2]` | 对累加值做高 16 位有符号乘法和低 16 位无符号乘法 |
| `[3]` | 重组 Q24 乘积并加入 `2^23`，形成待 `>>>24` 的值 |
| `[4]` | `>>>24` 后执行 ReLU 和上限饱和（C1=191，C3=200） |
| `[5]` | 与 `spatial_pool_max` 比较，得到 pooled value |
| `[6]` | 把 pooled value 写入 `pool1_mem_*` 或 `pool2_mem_*` |

在最后空间位置，`S_MAC` 进入 `S_SP_WAIT`，直到 `[6]` 完成写入；这保证最后 tile 不会在写 RAM 前切换 channel。C1 的空间坐标范围是 0～13，C3 是 0～4，越界不会被发起。

## 6. C5/FC 的四路 K 维并行

当 `spatial_mode=0` 时，四个 lane 承担同一输出节点的四个连续输入项。`mac_ci_step1..4`、`mac_kx_step1..4` 和 `mac_ky_step1..4` 计算 issue 位置；四路 valid 在 kernel 尾部自动变为 0，因而 120、84 等不能被 4 整除的情况不会读到无效项。C5 使用 400 个乘加（16×5×5），FC1 使用 120 个，FC2 使用 84 个。

每次同步 RAM 读会经过下列寄存流水：

```text
issue_* / coord_valid
  -> partial_valid：行/通道 base 计算
  -> addr_valid：列加法完成
  -> ram_addr_valid：M9K 地址寄存
  -> mac_valid：M9K 数据返回
  -> operand_valid：激活和权重进入 DSP 输入寄存器
  -> product_valid：DSP 乘积寄存
  -> accumulator_*：32 位累加
```

`weight_byte_sel_*` 从 `issue_index[1:0]` 选择 32 位打包字中的一个 8 位权重；C5/FC 使用 `packed_weight_0..3`，C1/C3 则四路都使用同一 `spatial_weight`。这组寄存器将 BRAM 读、层选择 mux、DSP 和 32 位加法拆开，是当前时序收敛的关键。

C5/FC 的归约在 `S_MAC_REDUCE` 和 `S_REDUCE_FINAL` 完成：先计算 `(acc0+acc1)`、`(acc2+acc3)`，下一状态再相加。C1/C3 在相同状态名下不再做加法，而是使用 max；空间模式已经在 post pipeline 中完成最终值。

## 7. 地址和后处理细节

地址生成分为“行/通道 base”和“列 addition”两级，以缩短 C3 `pool1` 的时序路径。关键公式包括：

```text
input  = (issue_conv_y + issue_ky) * 32 + issue_conv_x + issue_kx
pool1  = issue_ci * 196
       + (issue_conv_y + issue_ky) * 14 + issue_conv_x + issue_kx
pool2  = issue_ci * 25 + issue_ky * 5 + issue_kx
linear = issue_index[6:0]
weight = issue_index[8:2]
byte   = issue_index[1:0]
```

空间模式给 lane 2/3 的行地址增加一行、给 lane 1/3 的列地址增加一列。`conv_x`/`conv_y` 在普通模式下由 `spatial_x/y` 和 `pool_sel` 生成；空间模式直接以 2×2 tile 左上角为基准。

通道输出的 Q24 重缩放采用 49 位中间乘积。RTL 将 32×17 乘法拆成高 16 位有符号乘法和低 16 位无符号乘法，再重组并加 `2^23`：

```text
product = (signed(acc[31:16]) * mult << 16)
        + (unsigned(acc[15:0]) * mult)
        + 2^23
scaled  = product >>> 24
```

随后按各层 `activation_limit` 饱和：C1=191、C3=200、C5=192、FC1=180；小于等于零为 0。C1/C3 使用 `spatial_activation_limit`，并在 max-pool 后写 RAM。`pool_max`/`spatial_pool_max` 从 0 初始化，保证 ReLU 后的池化值非负。

## 8. 性能和验证证据

当前参考结果（`results/reference/current_rtl_simulation_summary.json`）为：

| 场景 | 周期 | 100 MHz 等效延迟 | 100 MHz 等效吞吐 |
|---|---:|---:|---:|
| 正常 FIFO | 121,065 | 1.21065 ms | 826.00 frame/s |
| 注入 FIFO 断供/空洞 | 125,266 | 1.25266 ms | 798.30 frame/s |

这些是 RTL 仿真计数换算的预测，不是开发板测量。12 个连续向量、无帧间复位的回归中，label、raw score、灰度 hash、权重 hash 和消费字数均匹配；历史 4,000 条硬件 CSV 的 label/raw score 参考比对也为 4,000/4,000。标准入口是：

```powershell
pwsh -File sim\run_modelsim.ps1
```

Quartus 当前拟合/STA 参考记录是 EP4CE10F17C8，约 8,098 LE、235,008 memory bits、44 个 M9K；100 MHz accelerator setup slack +0.318 ns，125 MHz UDP setup slack +0.342 ns，最坏 hold slack +0.099 ns。I/O 外部延时未在该记录中 sign-off 约束，仍需真实板级时钟、SDRAM 和 RGMII 验证。

## 9. 常见故障定位

### score 正确但 label 错

先把 `result_score` 按有符号数查看。label 是 `~result_score[31]`，不是 sigmoid 浮点值；检查发送端是否把 32 位 score 当无符号数或反了字节序。

### 权重 hash 或消费字数错误

检查 `rd_load` 是否在整帧复制结束后才清 FIFO、`rd_en` 是否被 `rd_empty` 门控，以及非 show-ahead FIFO 是否将 `rd_data` 延迟一拍。还要核对上传端使用 31,232 字（含 padding），而不是把 padding 当有效 record。

### C1/C3 结果出现局部错误

重点观测 `spatial_mac_context`、`product_context`、`product_last` 和 `spatial_post_valid[6]`。最后一个乘积必须进入 `spatial_final_acc_*`；最后 tile 必须等待 `S_SP_WAIT` 的写回完成后才能进入 `S_NEXT_CH`。

### 误读下一层或上一层数据

确认 `active_weight_bank` 与 `weight_ready_0/1` 一致，确认 `S_MAC_INIT` 已经装载当前 channel 的 bias/multiplier。权重 record 的 2 个 bias 字、1 个 multiplier 字以及 low-byte-first 的 INT8 对必须保持不变。

### 仿真通过但时序失败

不要用放宽 SDC 掩盖问题。先保留 `issue_*`、地址两级寄存、BRAM 输出和 DSP 输入/输出寄存器；检查是否把 `coord_valid`、`partial_valid` 或 `ram_addr_valid` 管线合并。C1/C3 的 spatial 后处理也需要保留独立 valid/tag 管线，避免把 max、乘法和 RAM 写重新串成一个长路径。
