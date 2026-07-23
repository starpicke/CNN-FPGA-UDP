# LeNet-5 在Altera FPGA上实现

使用Altera FPGA实现LeNet-5神经网络，用于轨道裂纹识别二分类识别。

## 图像预处理

![alt text](image.png)

### 接受数据并转换为RGB565

UDP字节流 (RGB565大端) → image\_gray\_32x32.v,将RGB565格式的图像转换为32x32的灰度图像。32x32的灰度图像作为输入到LeNet-5神经网络中。
首先将UDP传输过来的字节流进行重新组装成RGB565格式的图像，因为该格式有16bit，因此要等接收到两个byte之后再进行组装。具体方法是：

```verilog
pixel_hi = rx_data (高字节)     ← 先收
rx_data (低字节)                 ← 后收
byte_phase 在 0/1 之间翻转，每两个字节组合一个像素：
red5   = pixel_hi[7:3]          (5-bit R)
green6 = {pixel_hi[2:0], rx_data[7:5]}  (6-bit G)
blue5  = rx_data[4:0]           (5-bit B)
```

### 灰度化

1. 填补
   首先将RGB565填充成RGB888
   ```verilog
   red8   = {red5,   red5[4:2]}      // 5→8 bit，高位补低位的前 3 bit
   green8 = {green6, green6[5:4]}     // 6→8 bit
   blue8  = {blue5,  blue5[4:2]}      // 5→8 bit4
   ```
   这一操作的目的是充分利用RGB888的8bit深度，将图像的灰度值转换为8bit，以提高图像的识别精度。之所以不补0，就是因为补0无法填满整个数据。
2. 灰度化
   采用BT.601 整数近似计算每个像素点亮度，将RGB888转换为灰度值，BT.601标准的整数近似公式如下：
   ```verilog
   gray = 0.299 * red8 + 0.587 * green8 + 0.114 * blue8
   ```
   但是FPGA无法进行浮点数字运算，所以我们近似使用下面的公式
   ```verilog
   Y = (77·R8 + 150·G8 + 29·B8 + 128) >> 8
   ```
   这一处理过程采用两级流水线，第一拍计算77·R8，150·G8，29·B8，第二拍加上128并右移8位，得到灰度值。

### 最近邻降采样

将 227×227 的灰度图降采样到 32×32，作为 LeNet 的输入。采用**最近邻插值**，采样坐标公式为：

```
target_k = floor(k × 227 / 32),  k = 0, 1, ..., 31
```

坐标范围落在 0 \~ 219 之间。

FPGA 中不使用除法器或浮点，而是利用 **227 = 7×32 + 3** 进行递推：

```
每处理一个源像素：
  若 x_error ≥ 29:  sample_x_target += 8,  x_error -= 29
  否则:              sample_x_target += 7,  x_error += 3
```

Y 方向逻辑相同，仅在每个行末触发。

```verilog
if (x_error >= 6'd29) begin
    sample_x_target <= sample_x_target + 8'd8;
    x_error         <= x_error - 6'd29;
end
else begin
    sample_x_target <= sample_x_target + 8'd7;
    x_error         <= x_error + 6'd3;
end
```

未被选中的像素**不触发灰度化乘法**，即降采样在灰度化之前，减少无效计算。最终输出地址按 `{out_y, out_x}` 拼接，线性映射到 32×32=1024 深度。
