# FPGA LeNet 图像二分类

本工程已从“UDP 接收 → SDRAM → LCD 显示”改为：

`UDP 接收 RGB565 → FPGA 灰度化 → 227×227 降采样到 32×32 → LeNet 推理 → UDP 回传分类`

LCD 顶层接口和显示逻辑已移除。SDRAM 控制器、PLL、引脚、初始化和刷新全部保留并投入使用：量化后的 LeNet 权重通过 UDP 上传并存储在 SDRAM 中。

## 以太网速率

当前版本可通过 `KEY0` 在 `100 Mbps` 和 `1 Gbps` RGMII间切换。上电默认为100 Mbps；每次稳定按下KEY0切换一次，FPGA会自动拉低PHY复位约100 ms并清空ARP/UDP状态。KEY0对应 `PIN_E16`，低有效。

FPGA没有连接PHY的MDIO/MDC，因此按键选择必须与PHY自动协商出的实际链路一致：只支持百兆的网线/对端请选择100 Mbps；完整千兆网线并且对端协商为1.0 Gbps时请选择1 Gbps。切换后等待网口重新亮灯再运行发送脚本。

电脑网卡 IPv4 请设为 `192.168.1.102/24`。直连测试命令：

```powershell
python tools\send_image.py 00001.jpg --bind-ip 192.168.1.102 --delay 0.001 --timeout 20
```

## 模型

- 来源：`C:\Users\30328\Desktop\myprj\lenet\lenet5_pytorch.pth`
- 任务：二分类，`0 = Negative`，`1 = Positive`
- 网络：`Conv6 → Pool → Conv16 → Pool → Conv120 → FC84 → FC1`
- 输入：FPGA 生成的 `1×32×32` 灰度图
- 定点格式：8 位有符号权重、16 位有符号激活（W8A16）
- 权重数量：60,941；SDRAM 上传镜像：61,440 个16位字
- 分类规则：最终 logit 大于等于 0 为 Positive；概率由电脑根据 FPGA 原始得分换算，仅用于显示

## UDP 数据格式

- FPGA 地址：`192.168.1.10`
- 电脑地址：建议沿用原工程的 `192.168.1.102`
- UDP 端口：收发均为 `1234`
- 输入：一帧固定为 `227 × 227 × 2 = 103058` 字节
- 像素格式：RGB565，大端序，即每像素先发 `[15:8]`，再发 `[7:0]`
- UDP 分包：可任意分包，但所有负载拼接后必须正好组成完整帧；建议每包 1400 字节
- 权重命令：`WGHT + uint32_be(61440)`，随后发送 122,880 字节权重镜像
- 权重确认：FPGA 返回 ASCII `RDY!`
- 图像命令：ASCII `IMAG`，随后发送 103,058 字节 RGB565
- 推理结果：9字节，`LNET + label(1字节) + raw_score(int32_be)`

空间压缩采用流式最近邻抽样。两个方向的采样坐标均为
`floor(index × 227 / 32)`，坐标从 0 到 219 均匀分布。灰度公式为：

`Y = (77 × R8 + 150 × G8 + 29 × B8 + 128) >> 8`

FPGA 推理完成前不会接受下一帧。UDP 不保证可靠传输；若权重或图像丢包，命令将无法正确完成，建议电脑和开发板直连并保留分包延迟。

## 电脑端示例

安装依赖：

```powershell
pip install pillow numpy
```

上电后第一次运行会先上传权重，再发送图像并打印 FPGA 分类：

```powershell
python tools\send_image.py tools\00001.jpg --bind-ip 192.168.1.102 --delay 0.001 --timeout 20
```

同一次烧录后权重会保留在 SDRAM 中，后续图片可以跳过权重上传：

```powershell
python tools\send_image.py tools\00002.jpg --bind-ip 192.168.1.102 --skip-weights --timeout 20
```

FPGA 重新烧录、复位或断电后，第一次运行不要使用 `--skip-weights`。

## 主要文件

- `rtl/image_gray_32x32.v`：RGB565 字节拼接、灰度化和 32×32 降采样
- `rtl/lenet_accel.v`：100 MHz四路MAC、连续SDRAM读取、32位权重打包、双权重缓存预取和深流水W8A16 LeNet引擎
- `rtl/lenet_udp_app.v`：权重上传、图像命令、SDRAM和结果回传协议
- `rtl/eth_sdram_lcd.v`：新顶层，保留 Ethernet 与 SDRAM，移除 LCD
- `rtl/eth_top/eth_top.v`：UDP 接收与应用层回传接口
- `rtl/eth_top/gmii_to_rgmii/`：可切换100 Mbps/1 Gbps的RGMII SDR/DDR适配器
- `rtl/eth_top/udp/udp_tx.v`：IP 校验和多拍计算
- `tools/lenet_deploy.py`：实际量化权重打包和位精确定点参考
- `tools/send_image.py`：权重部署、图片发送和分类结果显示工具
