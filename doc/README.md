# Documentation index

| Document | Purpose |
|---|---|
| [`图像预处理.md`](图像预处理.md) | RGB565 assembly, integer grayscale conversion, and 227×227 to 32×32 sampling |
| [`项目优化方案与最终效果.md`](项目优化方案与最终效果.md) | Accelerator architecture, optimization history, and final measurements |
| [`项目问题排查与解决记录.md`](项目问题排查与解决记录.md) | Ethernet, SDRAM, frame-alignment, and quantization troubleshooting |
| [`modules/README.md`](modules/README.md) | Core RTL module design notes: LeNet, UDP/RGMII, SDRAM/FIFO, preprocessing, CDC, and verification |
| [`性能对比图.md`](性能对比图.md) | Benchmark methodology and chart descriptions |
| [`performance_charts/`](performance_charts/) | English/Chinese PNG figures and shared benchmark data |
| [`开拓者FPGA开发板IO引脚分配表.xlsx`](开拓者FPGA开发板IO引脚分配表.xlsx) | Original board I/O reference |
| [`assets/`](assets/) | Images embedded by the documentation |

The current pin assignments used for compilation are in
`../prj/eth_sdram_lcd.qsf`. The spreadsheet is retained as the board reference;
obsolete LCD-specific assignment scripts and diagrams are intentionally not
kept.
