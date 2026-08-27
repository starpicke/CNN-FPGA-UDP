<h1 align="center">FPGA UDP LeNet Accelerator</h1>

<h3 align="center">Real-time W8A16 image classification on an Intel Cyclone IV FPGA</h3>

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

This project deploys a quantization-aware-trained LeNet-5 binary classifier on an
Intel/Altera Cyclone IV `EP4CE10F17C8N`. A PC sends a `227 × 227` RGB image over
UDP; the FPGA converts RGB565 to grayscale, samples it to `32 × 32`, runs W8A16
LeNet inference, and returns the frame ID, prediction, raw score, diagnostic
hashes, and hardware cycle count. The current trained task distinguishes
non-crack (`Negative`) from crack (`Positive`) images.

The design evolved from the original **Ethernet → SDRAM → LCD** example. The LCD
path has been removed, while SDRAM remains an active part of the system and
stores the deployed neural-network weights.

The development board used is the Zhengdian Atom Pioneer V2. The project program is modified from the eth_sdram_lcd example. For details, please refer to: http://47.111.11.73/docs/boards/fpga/index.html

<p align="center">
  <img alt="CPU, GPU, and FPGA performance comparison" src="doc/performance_charts/en_US/01_cpu_gpu_fpga_comparison.png"/>
</p>

## Table of Contents

- [Highlights](#highlights)
- [System Architecture](#system-architecture)
- [Model and Datapath](#model-and-datapath)
- [Measured Results](#measured-results)
- [FPGA Resource Utilization](#fpga-resource-utilization)
- [Requirements](#requirements)
- [Training and Weight Export](#training-and-weight-export)
- [Quick Start](#quick-start)
- [Ethernet Speed Selection](#ethernet-speed-selection)
- [Dataset Benchmark](#dataset-benchmark)
- [Build and Program](#build-and-program)
- [UDP Protocol](#udp-protocol)
- [Repository Layout](#repository-layout)
- [Verification and Diagnostics](#verification-and-diagnostics)
- [Documentation](#documentation)
- [Known Constraints](#known-constraints)

## Highlights

- **End-to-end FPGA image path:** `227 × 227 RGB565 → 32 × 32 grayscale → LeNet → UDP result`.
- **SDRAM-backed deployment:** a padded `31,232 × 16-bit` image stores all quantized weights and metadata; two INT8 weights share each SDRAM word.
- **QAT deployment format v2:** signed INT8 weights, INT16 activations, Q24 requantization multipliers, and integer biases.
- **Layer-aware four-lane MAC engine:** C1/C3 compute all four positions of one `2 × 2` pooling window in parallel; C5/FC use four-way K-dimension parallelism.
- **Continuous convolution issue:** dual C1/C3 accumulator contexts and an independent post pipeline overlap MAC drain, requantization, ReLU, pooling, and writeback.
- **Double-buffered weights and images:** SDRAM prefetch overlaps the current channel, while Ethernet reception overlaps inference.
- **Packetized frames:** every image packet carries a frame ID, byte offset, and payload length.
- **Integrity checks:** returned weight and grayscale hashes detect SDRAM reordering and preprocessing mismatches.
- **Hardware timing:** the result packet contains the accelerator cycle count, independent of UDP transfer time.
- **Dual Ethernet modes:** `KEY0` switches the FPGA datapath between 100 Mbps and 1 Gbps.

## System Architecture

```mermaid
flowchart LR
    A["JPG / PNG"] --> B["PC: resize to 227 × 227"]
    B --> C["PC: RGB565 + packetized UDP"]
    C --> D["FPGA: frame ID and offset checks"]
    D --> E["RGB565 → integer grayscale"]
    E --> F["32 × 32 dual image banks"]
    G["QAT v2 deployment archive"] --> H["UDP weight upload"]
    H --> I["SDRAM: 31,232 × 16-bit words"]
    I --> J["Dual weight-bank prefetch"]
    F --> K["100 MHz four-lane LeNet core"]
    J --> K
    K --> L["Frame ID + label + score + hashes + cycles"]
    L --> M["PC metrics and CSV report"]
```

The PC and FPGA run as a two-frame pipeline. While frame *N* is being classified,
the next image can be decoded, converted to RGB565, transmitted, and written into
the other grayscale bank.

## Model and Datapath

### Network

```text
1 × 32 × 32
→ Conv(1, 6, 5 × 5) → ReLU → MaxPool
→ Conv(6, 16, 5 × 5) → ReLU → MaxPool
→ Conv(16, 120, 5 × 5) → ReLU
→ FC(120, 84) → ReLU
→ FC(84, 1)
```

| Property | Value |
|---|---:|
| Task | Binary image classification |
| Labels | `0 = Negative (non-crack)`, `1 = Positive (crack)` |
| Parameters | 60,941 |
| Weight precision | Signed INT8 |
| Activation precision | Signed INT16 |
| Accelerator clock | 100 MHz |
| Parallel MAC lanes | 4 |
| Valid deployment stream | 31,041 16-bit words |
| Padded SDRAM deployment image | 31,232 words / 62,464 bytes |

The FPGA uses `raw_score >= 0` as the positive-class decision. Sigmoid is not
required in hardware because `sigmoid(logit) >= 0.5` is equivalent to
`logit >= 0`. The PC converts the raw score to a probability only for display.

### Image preprocessing

The sender resizes input images to `227 × 227` with LANCZOS and encodes them as
big-endian RGB565. The FPGA keeps only the samples required by LeNet:

```text
source_coordinate(k) = floor(k × 227 / 32),  k = 0 ... 31
```

RGB565 channels are bit-replicated to eight bits before applying the integer
BT.601 approximation:

```text
Y = (77 × R8 + 150 × G8 + 29 × B8 + 128) >> 8
```

The same pipeline is used during training, CPU integer verification, UDP
transmission, and RTL inference.

## Measured Results

### Classification quality

The deployed FPGA was evaluated on a fixed 4,000-image test split:

| Metric | Result |
|---|---:|
| Samples | 4,000 |
| TN / FP / FN / TP | 1,985 / 10 / 9 / 1,996 |
| Accuracy | **99.525%** |
| Precision | 99.501% |
| Recall | 99.551% |
| Specificity | 99.499% |
| F1 score | 99.526% |
| Balanced accuracy | 99.525% |
| Mean UDP + FPGA round trip | 7.655 ms |
| P50 / P95 round trip | 7.536 / 9.225 ms |

All 4,000 responses had the expected SDRAM weight hash, and the FPGA grayscale
hash matched the PC reference for every frame.

### Current RTL inference prediction

Accelerator-only latency is counted in RTL from accepted `start` to `done`. It
includes the `32 × 32` input copy, SDRAM weight reads, and all LeNet layers. It
does **not** include UDP reception, image-transfer time, or UDP result
transmission.

| Metric | Result |
|---|---:|
| Verification | 12 consecutive RTL vectors, no reset between frames |
| Normal FIFO | **121,065 cycles / 1.21065 ms / 826.003 FPS** |
| Injected FIFO stalls | 125,266 cycles / 1.25266 ms / 798.301 FPS |
| Valid weight words consumed | 31,041 |
| Ordered weight hash | `0x21D11DCD` |
| Quartus target clock | 100 MHz, timing closed |

These are ModelSim and post-fit STA predictions for the current RTL, not a new
board measurement. All 12 vectors matched the frozen integer reference exactly
for label, raw score, grayscale hash, weight hash, and word count. In addition,
the current software/RTL-exact reference reproduces the stored 4,000-frame
hardware CSV labels and raw scores in all `4,000 / 4,000` cases, so the dataflow
optimization does not change the documented `99.525%` decision accuracy.

The previous hardware build measured `377,666` cycles (`264.784 FPS`) and a
two-frame UDP pipeline of `260.558 FPS`. Those values remain useful as the
historical board baseline, but they describe the old weight format and datapath.
The current core reduces cycle count by **67.94%** and raises predicted core
capacity by **3.12×**. It reaches 85.9% of the four-MAC arithmetic lower bound;
board-level throughput still requires a fresh FPGA run.

### CPU, GPU, QAT, and PTQ context

CPU/GPU values below measure only the FP32 model kernel with preprocessed tensors
already resident on the target device. They are not end-to-end network
measurements and should not be compared directly with FPGA UDP round-trip time.

| Platform / model | Batch | Latency | Throughput | Accuracy |
|---|---:|---:|---:|---:|
| Intel Core i9-13900HX, FP32 | 1 | 0.352 ms | 2,839.6 FPS | 99.525% |
| RTX 4060 Laptop GPU, FP32 | 1 | 0.366 ms | 2,733.9 FPS | 99.525% |
| RTX 4060 Laptop GPU, FP32 | 64 | 0.390 ms/batch | 163,901.5 images/s | 99.525% |
| FPGA QAT, current RTL prediction | 1 | 1.211 ms | 826.0 FPS | 99.525% |

| Quantization method | Accuracy | Notes |
|---|---:|---|
| FP32 before QAT | 99.525% | Fixed 4,000-image split |
| Converted QAT model | 99.550% | Five fine-tuning epochs |
| Static PTQ model | 99.550% | 512 calibration images |
| Deployed FPGA QAT | 99.525% | Integer RTL result |

Full plots and benchmark metadata are available in
[`doc/performance_charts/en_US`](doc/performance_charts/en_US/) and
[`benchmark_data.json`](doc/performance_charts/benchmark_data.json).

## FPGA Resource Utilization

Quartus Prime 18.0 successfully compiled the timed design for
`EP4CE10F17C8`:

| Resource | Used | Available | Utilization |
|---|---:|---:|---:|
| Logic elements | 8,098 | 10,320 | **78.5%** |
| Combinational functions | 6,594 | 10,320 | 63.9% |
| Dedicated logic registers | 4,770 | 10,320 | 46.2% |
| On-chip memory bits | 235,008 | 423,936 | 55.4% |
| M9K blocks | 44 | 46 | **95.7%** |
| 9-bit embedded multipliers | 16 | 46 | 34.8% |
| PLLs | 2 | 2 | **100.0%** |
| I/O pins | 59 | 180 | 32.8% |

All registered paths in the analyzed clock domains pass with zero TNS. At the
slow 1.2 V, 85 °C corner, the tightest setup slack is `+0.318 ns` in the
100 MHz accelerator domain and the 125 MHz UDP/RGMII receive domain has
`+0.342 ns`; the worst hold slack across all corners is `+0.099 ns`. Both PLLs
are occupied. External SDRAM/RGMII pin delays are board-dependent and are not
claimed as verified without the board and peripheral timing specifications.

<p align="center">
  <img alt="FPGA resource utilization" src="doc/performance_charts/en_US/08_fpga_resource_utilization.png"/>
</p>

## Requirements

### Hardware

- Cyclone IV development board with `EP4CE10F17C8N`
- Board SDRAM and RGMII Ethernet PHY
- USB-Blaster-compatible JTAG programmer
- PC with a 100 Mbps or 1 Gbps Ethernet adapter

### Software

- Quartus Prime Standard 18.0
- Python 3
- Python packages:

```powershell
python -m pip install pillow numpy matplotlib
```

The UDP scripts use the versioned repository-local QAT deployment archive by
default:

```text
model/fpga_weights/fpga_deploy.npz
```

Training and QAT export additionally require PyTorch:

```powershell
python -m pip install -r model\requirements.txt
```

## Training and Weight Export

The core LeNet pipeline is included in [`model/`](model/README.md). It uses the
same RGB565, 227-to-32 sampling, and integer grayscale path as the RTL.

```powershell
# FP32 training, QAT fine-tuning, conversion, and FPGA export
python model\train_and_export.py C:\path\to\Dataset

# Bit-accurate CPU verification of the exported FPGA archive
python model\validate_fpga.py C:\path\to\Dataset --limit-per-class 1000
```

The dataset and PyTorch checkpoints are intentionally ignored by Git. The
compact `fpga_deploy.npz` used by the board remains versioned. See the
[model pipeline guide](model/README.md) for stage-specific commands and the
deployment format.

## Quick Start

### 1. Configure the PC network adapter

Use a static IPv4 configuration:

```text
PC address   : 192.168.1.102
Subnet mask  : 255.255.255.0
FPGA address : 192.168.1.10
UDP port     : 1234
```

Connect the PC directly to the board when possible. Select the matching FPGA
Ethernet mode with `KEY0`, then wait for the PHY link LEDs to stabilize.

### 2. Build and program the FPGA

Compile the Quartus project and program the generated SOF as described in
[Build and Program](#build-and-program).

### 3. Send one image

Run from the repository root:

```powershell
python tools\send_image.py examples\images\00001.jpg `
  --bind-ip 192.168.1.102 `
  --timeout 20
```

The first command after programming, reset, or power loss uploads the weights to
SDRAM. A successful upload prints the QAT2 checksum, followed by the frame
diagnostics, predicted label, score, and pure inference cycles.

For subsequent images without resetting the FPGA:

```powershell
python tools\send_image.py path\to\next_image.jpg `
  --bind-ip 192.168.1.102 `
  --skip-weights `
  --timeout 20
```

In 100 Mbps mode, add `--delay 0.001` if weight upload is unreliable.

## Ethernet Speed Selection

`KEY0` is active low and toggles the FPGA Ethernet datapath after debouncing.
The power-up default is 100 Mbps.

| Indicator | Meaning |
|---|---|
| `LED0` on | FPGA datapath selected for 100 Mbps |
| `LED1` on | FPGA datapath selected for 1 Gbps |
| Press `KEY0` | Toggle mode and reset the PHY, UDP app, accelerator, and SDRAM controller for approximately 100 ms |

Changing speed deliberately discards any partial frame or upload and clears the
model-loaded flag. Wait for the link and SDRAM initialization to recover, then
run the sender again so it uploads the model before sending images.

The board does not control PHY speed through MDIO/MDC. Therefore, the selected
FPGA mode must match the speed negotiated by the PHY and PC adapter. A link LED
can blink even when the FPGA datapath is using the wrong mode.

## Dataset Benchmark

The dataset root must contain `Negative` and `Positive` directories:

```text
Dataset/
├── Negative/
│   ├── 00001.jpg
│   └── ...
└── Positive/
    ├── 00001.jpg
    └── ...
```

Start with a small, non-pipelined validation:

```powershell
python tools\send_dataset.py path\to\Dataset `
  --bind-ip 192.168.1.102 `
  --pipeline-depth 1 `
  --limit-per-class 10 `
  --timeout 20
```

Then run the two-frame pipeline:

```powershell
python tools\send_dataset.py path\to\Dataset `
  --bind-ip 192.168.1.102 `
  --pipeline-depth 2 `
  --workers 4 `
  --timeout 20
```

The script reports the confusion matrix, accuracy, precision, recall,
specificity, F1 score, balanced accuracy, round-trip percentiles, preprocessing
time, pure FPGA cycles, pipeline FPS, end-to-end FPS, and a per-image CSV.

## Build and Program

From a shell where the Quartus executables are available:

```powershell
quartus_sh --flow compile prj\eth_sdram_lcd
quartus_pgm -m JTAG -o "p;prj\output_files\eth_sdram_lcd.sof"
```

Example using the tested local Quartus installation:

```powershell
& "G:\intelFPGA\18.0\quartus\bin64\quartus_sh.exe" `
  --flow compile prj\eth_sdram_lcd
```

The target device is `EP4CE10F17C8`. Review the Fitter and Timing Analyzer
summaries before programming, especially after changing the 125 MHz RGMII
receive domain or accelerator pipelines.

## UDP Protocol

All multibyte fields use network byte order (big-endian).

| Direction | Message | Payload |
|---|---|---|
| PC → FPGA | `WGHT + word_count:u32` | Followed by 31,232 big-endian 16-bit words |
| FPGA → PC | `QAT2 + checksum:u32` | Confirms the exact received weight stream |
| PC → FPGA | `IMGP + offset:u32 + frame_id:u32 + length:u16` | Followed by one RGB565 chunk |
| FPGA → PC | `ACK! + frame_id:u32` | Complete frame accepted |
| FPGA → PC | `NAK! + frame_id:u32` | Frame rejected; sender retries |
| FPGA → PC | `LNET + frame_id:u32 + label:u8 + score:i32 + weight_hash:u32 + gray_hash:u32 + cycles:u32` | 25-byte timed inference result |

One complete input frame contains:

```text
227 × 227 × 2 = 103,058 bytes
```

The current sender uses independently addressed chunks so a lost or reordered
packet cannot silently shift the remainder of a frame.

## Repository Layout

```text
59_eth_sdram_lcd/
├── rtl/
│   ├── eth_sdram_lcd.v          # Top-level integration
│   ├── eth_speed_ctrl.v         # KEY0 100/1000 Mbps selector
│   ├── image_gray_32x32.v       # RGB565 sampling and grayscale
│   ├── lenet_accel.v            # Four-lane W8A16 LeNet core
│   ├── lenet_udp_app.v          # UDP commands, SDRAM, frame scheduler
│   ├── eth_top/                 # ARP, UDP, and RGMII transport
│   └── sdram/                   # SDRAM controller and FIFOs
├── prj/                         # Quartus project, constraints, and IP
├── sim/                         # ModelSim testbenches and vectors
├── model/
│   ├── preprocess.py            # FPGA-exact image preprocessing
│   ├── lenet.py                 # Model definitions and dataset loader
│   ├── train_and_export.py      # FP32 training and QAT pipeline
│   ├── export_fpga_qat.py       # QAT-v2 FPGA weight exporter
│   ├── validate_fpga.py         # Bit-accurate CPU model verification
│   └── fpga_weights/            # Versioned deployment archive
├── examples/
│   └── images/                  # Small inputs for a quick hardware check
├── results/
│   ├── reference/               # Versioned final benchmark evidence
│   └── latest/                  # Ignored output from local benchmark runs
├── tools/
│   ├── lenet_deploy.py          # Deployment packing and integer reference
│   ├── send_image.py            # Single-image deployment and inference
│   ├── send_dataset.py          # Dataset benchmark and metrics
│   └── plot_performance_*.py    # Chinese and English benchmark plots
└── doc/                         # Pin map, reports, troubleshooting, charts
```

## Verification and Diagnostics

The project verifies the data path at several levels:

1. **Weight checksum** checks the UDP upload stream.
2. **Ordered weight hash** checks the word order read back from SDRAM.
3. **Grayscale hash** checks the exact `32 × 32` pixels used by RTL.
4. **Frame ID** associates every pipelined response with its source image.
5. **Cycle count** measures accelerator latency without UDP timing.
6. **ModelSim testbenches** cover the grayscale path, LeNet core, UDP
   application, and both RGMII modes.

Common checks:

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

If `weight_hash` or `gray_hash` differs from the expected value, stop the
benchmark and fix the data-path mismatch before interpreting accuracy.

## Documentation

- [Documentation index](doc/README.md)
- [Core RTL module design documents](doc/modules/README.md)
- [Performance charts and methodology](doc/性能对比图.md)
- [FPGA image preprocessing](doc/图像预处理.md)
- [Optimization plan and final results](doc/项目优化方案与最终效果.md)
- [Troubleshooting history and solutions](doc/项目问题排查与解决记录.md)
- [English performance figures](doc/performance_charts/en_US/)
- [Chinese performance figures](doc/performance_charts/zh_CN/)
- [Board I/O pin assignment](doc/开拓者FPGA开发板IO引脚分配表.xlsx)

## Known Constraints

- The FPGA application does not implement ICMP echo; `ping 192.168.1.10` timing
  out does not prove the UDP path is down.
- UDP weight upload is not fully retransmitted packet by packet. A small delay
  may still be required in 100 Mbps mode.
- Both FPGA PLLs are occupied.
- Timing margin in the 125 MHz RGMII receive domain is tight.
- Training datasets and PyTorch checkpoints are not versioned; the ready-to-use
  FPGA deployment archive is included under `model/fpga_weights/`.
- The RTL and pin constraints target the specified Cyclone IV development
  board and are not portable without adaptation.
