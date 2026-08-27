# RTL simulation

| File | Coverage |
|---|---|
| `image_gray_32x32_tb.v` | RGB565 assembly, sampling, and integer grayscale |
| `lenet_accel_tb.v` | W8A16 LeNet datapath and fixed test vectors |
| `lenet_udp_app_tb.v` | Weight upload, packetized frames, and results |
| `eth_speed_ctrl_tb.v` | Debounced 100/1000 Mbps selection |
| `rgmii_100m_tb.v` | 100 Mbps RGMII transport |
| `rgmii_1g_tb.v` | 1 Gbps RGMII transport |
| `generate_lenet_vectors.py` | Regenerates `lenet_gray.hex` and `lenet_weights.hex` |

ModelSim/Questa work libraries, transcripts, and waveform databases are local
build products and are ignored by Git.

Run the complete self-checking regression from the repository root:

```powershell
pwsh -File sim\run_modelsim.ps1
```

The suite regenerates vectors from the repository-local deployment archive,
runs the LeNet core both continuously and with FIFO starvation, and checks the
UDP application, grayscale path, speed selector, and both RGMII modes.
