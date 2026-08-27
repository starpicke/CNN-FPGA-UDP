# UDP 应用协议与 LeNet 应用层

本文说明当前工程中从 UDP 用户接口到 LeNet 加速器之间的应用层协议。对应实现主要是 [`rtl/lenet_udp_app.v`](../../rtl/lenet_udp_app.v)，网络入口来自 [`rtl/eth_top/udp/udp_rx.v`](../../rtl/eth_top/udp/udp_rx.v) 和 [`rtl/eth_top/udp/udp_tx.v`](../../rtl/eth_top/udp/udp_tx.v)，主机端参考实现是 [`tools/send_image.py`](../../tools/send_image.py) 与 [`tools/send_dataset.py`](../../tools/send_dataset.py)。本文描述的是当前源码（包括 packetized image、双帧缓冲和 CDC 修正版），不要与早期 `RDY!`、旧的 `NET` 结果格式混用。

## 先建立直觉：UDP 应用层像“带编号的快递单”

网口底层只负责把一串字节送到 `lenet_udp_app`。应用层必须自己回答几个问题：这串字节是什么命令？属于哪张图？从图片的哪个位置开始？有多少字节？全部收齐后该启动哪一个灰度 bank？

工程用前四个 ASCII 字符作为命令类型：

| magic | 谁发给谁 | 用途 |
|---|---|---|
| `WGHT` | PC → FPGA | 上传整套模型权重 |
| `IMGP` | PC → FPGA | 上传一张图的一个分包，推荐格式 |
| `IMAG` | PC → FPGA | 旧版连续图片流，不能可靠重传 |
| `QAT2` | FPGA → PC | 权重上传成功及 checksum |
| `ACK!` | FPGA → PC | 一张 packetized 图片已经完整接收 |
| `NAK!` | FPGA → PC | 图片包不符合当前期望，请主机重发 |
| `LNET` | FPGA → PC | 推理结果和调试信息 |
| `ERR!` | FPGA → PC | 权重上传失败 |

### 正常使用的完整会话

```text
PC                                      FPGA
 |---- WGHT + 31,232 个 16-bit word ---->|
 |<----------- QAT2 + checksum -----------|  权重可用了
 |
 |---- IMGP(frame=7, offset=0, ...) ----->|
 |---- IMGP(frame=7, offset=1400, ...) -->|
 |                 ...                    |
 |---- IMGP(frame=7, 最后一个分包) ------>|
 |<------------- ACK! + frame=7 ----------|  图片已收全
 |                                         |  加速器开始计算
 |<------------- LNET + frame=7 -----------|  返回分类结果
```

`ACK!` 和 `LNET` 不是一回事。ACK 只表示图像字节完整到达并已形成 `32×32` 灰度帧；LNET 才表示神经网络已经计算完成。

### 为什么要 offset 和 frame_id

UDP 可能丢包、重复或乱序。假设主机发送一张图时，每包 1400 字节：第一包 offset 是 0，第二包必须是 1400，第三包必须是 2800。FPGA 保存“下一包应该从哪里开始”。如果它期待 2800，却收到 4200，就知道中间缺了一包并返回 `NAK!`。

`frame_id` 用于避免把两张不同图片的分包拼在一起。offset 回到 0 表示开始一张新图；后续分包不仅 offset 要连续，frame_id 也必须和正在接收的帧一致。

### 一次只看懂三个长度

| 长度 | 当前值/上限 | 指的是什么 |
|---|---:|---|
| 模型上传长度 | 31,232 words = 62,464 bytes | 补齐后的完整 SDRAM 权重镜像 |
| 原图长度 | 227×227×2 = 103,058 bytes | 一张 RGB565 图片 |
| 单个 IMGP 数据块 | 不超过 1,458 bytes，且必须为偶数 | 一个 UDP 包中真正的 RGB565 数据 |

IMGP 报文总长度还要再加 14 字节应用头。长度保持偶数，是为了不把一个 16 位 RGB565 像素拆成两半。

### 双灰度 bank 的意义

bank 0 和 bank 1 像两个托盘。加速器从一个托盘读取已经收完的帧时，UDP 侧可以把下一帧写到另一个托盘。这里并不表示能无限排队：应用层只有一个 `frame_queued` 槽位；正在推理一帧时，最多再准备一帧完整图。继续塞更多完整帧会被拒绝或丢弃，主机必须等待响应并按协议重试。

### 出错时为什么仍要把包“读完”

当状态机发现错误，通常进入 `RX_DROP` 或 `RX_PDROP`，继续消费当前 datagram 剩余字节。原因很实际：如果立刻回到找 magic 的状态，错误 payload 内碰巧出现的 `WGHT`/`IMGP` 四字节就可能被误当成新命令。先排空当前包，下一包才能重新从清晰边界开始。

### 第一次调试先判断是哪一段错

1. 没有 `QAT2`：先查权重长度、SDRAM 初始化、写 FIFO 是否满。
2. 一直 `NAK!`：查 frame_id、offset、payload_length 和实际 datagram 长度。
3. 有 `ACK!` 没有 `LNET`：查 `frame_queued/start_inflight/busy/done` 的跨域握手。
4. 有 `LNET` 但 score 错：先比较 gray hash 与 weight hash，再进入加速器内部。
5. FPGA 有响应但 PC 对不上帧：查所有多字节字段是否按 big-endian 解包。

## 1. 设计边界与数据流

`udp_rx` 已经剥离了以太网、IPv4 和 UDP 头，只向应用层给出一个连续的 UDP payload 字节流：

```text
RGMII -> GMII -> udp_rx -> udp_rec_en/udp_rec_data
                                |
                                v
                         lenet_udp_app (clk)
                           |       |
                SDRAM 写 FIFO   32x32 灰度帧 RAM
                           |       |
                           +-> lenet_accel (accel_clk)
                                      |
                            LNET/ACK/NAK/QAT2
                                      |
                         udp_tx -> GMII/RGMII -> PC
```

接收接口的关键时序约定如下：

| 信号 | 含义 |
| --- | --- |
| `udp_rec_en` | 当前 `clk` 周期的 `udp_rec_data` 有效；应用状态机按每个有效周期消费一个字节 |
| `udp_rec_data[7:0]` | UDP payload 字节，协议中的多字节整数均按网络序（big-endian）发送 |
| `udp_rec_pkt_done` | 当前 UDP payload 的最后一个字节所在周期同时有效 |
| `udp_rec_byte_num` | 当前 UDP payload 的总字节数（不是以太网帧长度），在 `udp_rec_pkt_done` 时有效 |
| `udp_tx_start_en` | 向 `udp_tx` 请求发出一个应用响应；应保持为单周期启动脉冲 |
| `udp_tx_req` | `udp_tx` 提前一个时钟请求下一个应用字节；`udp_tx_data` 必须在随后消费周期稳定 |
| `udp_tx_done` | 一个响应的 GMII/UDP 发送完成 |

`udp_rx` 的 `rec_byte_num` 是 UDP 数据长度，即 UDP 长度字段减 8；因此 packetized 图像中，应用看到的总长度是 `14 + payload_length`（4 字节 magic、4 字节 offset、4 字节 frame ID、2 字节长度和图像数据）。

## 2. 协议帧格式

### 2.1 公共约定

所有 magic 都是 ASCII 四字节，按接收顺序排列。例如 `WGHT` 在线路上是 `57 47 48 54`。`uint16`、`uint32` 和有符号 `int32` 均为高字节先发送；Verilog 中使用移位寄存器拼接，Python 中使用 `struct.pack(">...")` / `struct.unpack(">...")`。

应用层不使用 UDP checksum（`udp_tx` 将 checksum 字段置 0），可靠性由 packetized 图像的 ACK/NAK 和权重上传后的校验响应承担。UDP 本身仍然是不保证到达和顺序的报文协议。

### 2.2 `WGHT`：权重上传

主机发送：

```text
offset  size  field
0       4     ASCII "WGHT"
4       4     word_count, uint32_be
8       2*N   N 个 16-bit 权重字，按 big-endian 字节流
```

当前固定 `WEIGHT_WORDS = 31232`，所以实际模型镜像为 31,232 words / 62,464 bytes。`send_image.py` 和 `send_dataset.py` 通过 `build_weight_payload()` 生成补齐后的镜像，并发送 `WGHT + struct.pack(">I", SDRAM_WORDS)`；当前 `SDRAM_WORDS` 也是 31,232。上传字节可以跨任意 UDP datagram，应用层按字节配对：第一字节保存到 `weight_hi`，第二字节与它组成一个 `sdram_wr_data`。

接收状态机：

```text
RX_MAGIC -> RX_WHDR -> RX_WEIGHT -> RX_FLUSH -> RX_MAGIC
```

实现要点：

1. `RX_WHDR` 收满四字节后记录 `expected_words`，并校验它必须等于固定常量。终端计数使用固定的 `WEIGHT_WORDS-1`，避免把上传长度加法放进 125 MHz 接收路径。
2. magic 到齐时，如果 SDRAM 尚未初始化、加速器 busy、已有完整帧排队或正在启动推理，则置 `upload_blocked/upload_error`，但仍进入 `RX_WEIGHT` 把整个 payload 消耗掉。这样冲突上传不会把后续 magic 当作新命令，也不会清除已验证模型。
3. 允许写入时，只有 `!sdram_wr_full` 才拉高 `sdram_wr_en`；FIFO 满会置 `upload_error`，防止静默丢字。
4. 最后一个 word 后进入 `RX_FLUSH`，等待异步写 FIFO `sdram_wr_idle` 且计时器达到 2048 个 `clk` 周期。无错误时置 `weights_loaded`，并产生 8 字节 `QAT2` 响应；有错误时产生 `ERR!`。

`QAT2` 响应格式为：

```text
"QAT2" + checksum_be32
```

checksum 是应用在接收的 16-bit big-endian words 上累加得到的 32-bit 和。它只能证明 UDP 到写 FIFO 的输入流没有被应用层改写；`LNET` 中另外返回的 `weight_hash` 才用于检查 SDRAM 有序读回是否发生移位或重排。

### 2.3 `IMAG`：旧版连续图像命令

兼容入口是：

```text
"IMAG" + 103058 bytes RGB565
```

`IMAGE_BYTES = 227 * 227 * 2 = 103058`。收到 magic 后，只有 `weights_loaded && !frame_queued` 才会接受；否则进入 `RX_DROP`，仍消费固定数量的字节后才重新寻找下一个 magic。接受时 `gray_frame_reset` 清空当前 32x32 转换器，随后 raw RGB565 字节连续送入 `image_gray_32x32`。该旧格式没有 frame ID、offset 和 ACK，因而无法定位丢失的 UDP datagram；新主机工具默认使用 `IMGP`，推荐不要用 `IMAG` 做生产传输。

### 2.4 `IMGP`：可重传的 packetized 图像

每个 UDP payload 都是自描述报文：

```text
offset  size  field
0       4     ASCII "IMGP"
4       4     offset_be32，图像内字节偏移
8       4     frame_id_be32，帧标识
12      2     payload_length_be16，后续 RGB565 字节数
14      L     RGB565 数据
```

`send_packetized_image()` 使用 `MAX_IMAGE_CHUNK = 1472 - 14 = 1458` 的上限，并将长度向下取偶数，确保 RGB565 像素不会被拆成奇数边界。`chunk=1400` 时，最后一包长度可以是 858；总图像长度仍是 103058 字节。

报头接收状态机为：

```text
RX_MAGIC -> RX_PHDR -> RX_PDATA 或 RX_PDROP -> RX_MAGIC
```

`RX_PHDR` 的检查规则：

- `offset[31:17] == 0`、`offset[0] == 0` 且 `offset <= IMAGE_BYTES`；
- `length != 0`、`length <= 1458` 且 `length[0] == 0`；
- `offset + length <= IMAGE_BYTES`，其中 `packet_is_last` 用 `length == IMAGE_BYTES-offset` 标记；
- offset 为 0 表示新帧，要求模型已经加载且没有另一个完整帧排队；它会选择下一帧 bank、复位灰度转换器，并把 header 中的 frame ID 记录为 `current_frame_id`；
- offset 非 0 表示续包，要求 `packet_frame_active`、frame ID 等于当前帧、offset 等于 `expected_image_offset`；
- 每个被接受的 chunk 必须在真实 UDP 报文的最后一个字节结束：`udp_rec_pkt_done` 必须和 `udp_rec_byte_num == packet_length + 14` 同时成立。

报头末尾的宽位 offset/length 校验在当前实现中已拆分为若干寄存步骤（offset 合法性、frame ID、bank 选择、长度判断），以缩短 125 MHz 接收时钟路径。`packet_accept` 只在报头完整且合法后置 1，`image_rx_en` 也因此不会把 header 字节写进灰度转换器。

### 2.5 超长、短包和错误包

协议使用“声明长度 + 真实 datagram 结束”的双重保护：

- **超长包**：如果声明的 `length` 已经耗尽但 `udp_rec_pkt_done` 尚未到达，状态转为 `RX_PDROP`，丢弃余下字节直到真实 `pkt_done`。不能在声明长度处直接回到 `RX_MAGIC`，否则超长尾部中的 `WGHT`/`IMGP` 会被误当命令。
- **短包/截断**：`pkt_done` 到来而 `packet_bytes_remaining != 1`，或 `udp_rec_byte_num` 与 `packet_length + 14` 不符，当前帧立即失效并生成一次 NAK 请求。
- **非法长度/奇数长度/越界**：报头检查失败后进入 `RX_PDROP`；只在尚未报告过错误时发送一次 `NAK!`，避免一个损坏帧产生大量重复应答。
- **报头提前结束**：在 `RX_PHDR` 收完 10 字节前收到 `pkt_done`，同样丢弃本报并生成 NAK。
- **错误后的重新同步**：丢弃状态只在真实 `udp_rec_pkt_done` 后回到 `RX_MAGIC`，并清零 magic 计数器。

这些规则由 [`sim/lenet_udp_app_tb.v`](../../sim/lenet_udp_app_tb.v) 覆盖：测试包含超长报文尾部伪造 `WGH`、丢失中间 chunk、重传、双帧、推理期间上传模型，以及响应长度/字段检查。

### 2.6 响应格式

应用响应仲裁顺序是 `NAK`、`ACK`、推理结果、模型 ready、错误。每个响应只能在 `tx_active` 为 0 时启动；待处理事件用 pending 位保存，避免 TX 忙时丢事件。

| 响应 | 长度 | 字节布局 |
| --- | ---: | --- |
| `QAT2` | 8 | `"QAT2" + checksum_be32` |
| `ACK!` | 8 | `"ACK!" + frame_id_be32` |
| `NAK!` | 8 | `"NAK!" + frame_id_be32` |
| `LNET` | 25 | `"LNET" + frame_id_be32 + label_u8 + score_i32_be + weight_hash_be32 + gray_hash_be32 + cycles_be32` |
| `ERR!` | 4 | `"ERR!"` |

`label` 是 0/1，`score` 是带符号的原始定点分数；PC 端再乘 `get_score_scale()` 对应的缩放因子计算概率。`cycles` 是加速器纯推理周期，不包含 UDP 传输、图像接收和排队等待。工具仍兼容旧版 9/13/21 字节 `LNET` 以及历史 `NET` 偏移回复，但当前 RTL 发送的是上述 25 字节格式。

`udp_tx` 的 `tx_req` 比真正消费第一个 payload 字节提前一拍。应用在开始响应时将 `tx_index` 设为 `6'h3f`，第一次预取把它加到 0，避免首字节被跳过；这也是修复旧版 `DY!!`/`NET` 偏移问题的关键。

## 3. 双帧流水与跨时钟域

### 3.1 两个灰度帧 bank

图像接收在 `clk=gmii_rx_clk`，LeNet 核在 `accel_clk=100 MHz`。`lenet_accel` 内部有两个 32x32 灰度 frame bank：接收端写 `active_rx_bank`，完成一帧后将 `{bank, frame_id}` 放入一个深度为 1 的 completed-frame 队列，随后翻转 `next_rx_bank`。推理可以读取另一 bank，因而主机可在计算帧 N 时发送帧 N+1。

应用层只允许一个已完成帧排队（`frame_queued`），加上一个当前推理（`inference_inflight`）；新帧不能无限堆积。收到完整帧时立即发送 `ACK!`，ACK 只表示该帧的所有图像字节已合法接收，不表示推理已经完成。若缺包，主机收到 `NAK!` 后从 offset 0 重传整帧；`send_dataset.py` 可保持两个 frame in flight，并按 frame ID 缓存乱序到达的 `LNET` 结果。

### 3.2 start/done toggle CDC

不能把一拍 `start` 直接跨到 `accel_clk`，也不能在 start 脉冲旁边直接采样 bank 位。当前实现为每个 bank 各有一个 `start_toggle[1:0]`：

1. `clk` 域在队列可运行时翻转对应 bank 的 toggle，并锁存 `inflight_frame_id`。
2. `accel_clk` 域用两级 `start_sync_0/start_sync_1` 同步 toggle，检测与 `start_seen` 的差异后生成一拍 `accel_start`，同时从变化的 bit 推导 `accel_start_bank`。
3. 加速器 `done` 翻转 `done_toggle`；返回 `clk` 域用两级 `done_sync_0/done_sync_1` 检测事件，再读取已经稳定的结果寄存器（label、score、hash、cycles）。
4. `busy` 也通过两级同步器传回接收域，但调度器不能仅因同步后的 busy 下降就复用 frame ID；必须等待 done toggle，避免 busy 和 done 独立同步产生的先后错配。

`weights_loaded` 同样通过两级同步器送到 accelerator 域。多比特结果在 done toggle 前已由 accelerator 稳定保持，toggle 作为事件同步而不是把多比特总线逐位同步。

## 4. 应用状态机与实现信号

| 状态 | 功能 | 退出条件 |
| --- | --- | --- |
| `RX_MAGIC` | 滑动接收四字节命令 magic | 匹配 `WGHT`、`IMAG` 或 `IMGP` |
| `RX_WHDR` | 接收权重 word_count | 收满 4 字节进入 `RX_WEIGHT` |
| `RX_WEIGHT` | 配对 16-bit 权重、写 SDRAM FIFO 或安全丢弃 | 固定 31,232 words 后进入 `RX_FLUSH` |
| `RX_FLUSH` | 等待 FIFO 排空并提交模型 | `flush_timer>=2048 && idle_sync_1` |
| `RX_IMAGE` | 兼容旧连续 RGB565 流 | 收满 103058 字节 |
| `RX_DROP` | 丢弃被拒绝的旧格式图像 | 收满固定长度 |
| `RX_PHDR` | 接收/校验 IMGP 14 字节 header | 合法进入 `RX_PDATA`，否则 `RX_PDROP` |
| `RX_PDATA` | 将当前 chunk 送入灰度转换器 | 声明长度与真实 pkt_done 一致则回 magic |
| `RX_PDROP` | 丢弃当前 UDP datagram 余下字节 | 真实 `udp_rec_pkt_done` |

主要寄存器的职责：

- `received_words`、`weight_byte_phase`：权重 word 对齐和固定终端计数；
- `upload_error`、`upload_blocked`：错误累积和推理期间安全拒收；
- `packet_offset_shift`、`packet_frame_shift`、`packet_length_shift`：逐字节收集 header；
- `packet_offset_valid`、`packet_start_allowed`、`packet_continue_allowed`：将宽校验结果寄存化；
- `packet_frame_active`、`expected_image_offset`、`packet_is_last`：维护当前帧的顺序和收尾；
- `ack_pending`、`nack_pending`、`result_pending`、`ready_pending`、`error_pending`：TX 忙时的事件排队；
- `result_*_latch`：在 done CDC 事件后锁存结果，供 25 字节发送多周期读取。

## 5. 主机端使用与重传流程

单图脚本的推荐流程是：

1. 绑定本机 UDP 端口 1234，向板端发送两个 `PING`，给 Windows ARP 解析留时间。`PING` 不属于应用命令，会自然被 `RX_MAGIC` 忽略。
2. 首次启动（未使用 `--skip-weights`）发送 `WGHT` 和完整模型，等待 `QAT2`，并比较主机 checksum。
3. 用 `send_packetized_image()` 将 RGB565 图像分成不超过 1458 字节的偶数 chunk；每包带 offset、frame ID、length。
4. 等待相同 frame ID 的 `ACK!`。收到 `NAK!` 或超时最多重传三次；当前主机实现按 offset 0 重传整帧，硬件会从新帧开始恢复。
5. 等待对应 `LNET`，检查 frame ID、weight hash 和 gray hash，再使用 label/score。

速率切换是一次硬件链路重置，不是热切换：`eth_speed_ctrl` 改变 `speed_1000` 后拉低 `link_rst_n`，顶层同时复位 UDP 应用、100 MHz 加速器、SDRAM FIFO 和网络协议状态。当前模型驻留在外部 SDRAM，复位后不能假定仍有效；**切换 100M/1000M 后必须等待链路恢复，并重新上传权重**，再发送图像。上电默认 100 Mbps。

## 6. 仿真与故障定位

运行全套 ModelSim 回归：

```powershell
pwsh -File sim\run_modelsim.ps1
```

UDP 应用专项 TB 可单独检查：权重 31,232 words、`QAT2` checksum、超长 datagram drain、丢包 NAK、重传 ACK、连续两帧的 bank/CDC 配对、推理期间 `WGHT` 拒绝和两个 25 字节 `LNET`。若出现问题，优先按以下顺序定位：

1. `udp_rec_byte_num` 是否包含 14 字节 IMGP header；
2. header 的 offset/frame ID/length 是否按 big-endian 拼接；
3. `udp_rec_pkt_done` 是否与 declared length 同周期；
4. `packet_accept`、`expected_image_offset`、`packet_frame_active` 是否在缺包后清零；
5. `start_toggle` 与 `done_toggle` 是否各通过两级同步，结果是否在 done 前已锁存；
6. `udp_tx_req` 的预取相位是否仍从 `tx_index=-1`（6'h3f）开始。

应用 TB 通过并不等同于板级网络签核：它验证的是字节协议、状态机和 CDC 行为模型；真实 PHY 的丢包、ARP cache、RGMII IO 延迟仍需在开发板和实际网线下复测。
