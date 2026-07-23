# LeNet Training and FPGA Export

This directory makes the model pipeline self-contained. Training, QAT export,
CPU integer verification, and the deployment archive used by the UDP tools all
live in this repository.

## Contents

| Path | Purpose |
|---|---|
| `preprocess.py` | Pure NumPy/Pillow FPGA-exact image preprocessing |
| `lenet.py` | LeNet definitions and training dataset loader |
| `train_and_export.py` | FP32 training, QAT fine-tuning, conversion, and export |
| `export_fpga_qat.py` | Export an existing converted QAT checkpoint |
| `validate_fpga.py` | Bit-accurate CPU verification of the FPGA arithmetic |
| `fpga_weights/fpga_deploy.npz` | Versioned QAT v2 archive uploaded over UDP |
| `fpga_weights/scales.txt` | Legacy human-readable scale metadata |

The versioned deployment archive has SHA-256:

```text
A569231DB28DF7039A87CD4187F2F98337D43870B7ACC3BA7DF94450A9A60F2F
```

## Environment

Install the model dependencies in a PyTorch environment:

```powershell
python -m pip install -r model\requirements.txt
```

CUDA is used for FP32 training when available. PyTorch QAT fine-tuning and
quantized conversion run on CPU.

## Dataset

Keep the dataset outside Git or place it in the ignored `model/Dataset`
directory:

```text
Dataset/
├── Negative/
│   ├── 00001.jpg
│   └── ...
└── Positive/
    ├── 00001.jpg
    └── ...
```

Every image follows the exact hardware preprocessing path:

```text
RGB LANCZOS resize to 227x227
→ RGB565 quantization and channel expansion
→ floor(k × 227 / 32) coordinate sampling
→ integer BT.601 grayscale
→ normalized 1×32×32 LeNet input
```

Changing this order changes the classifier input and can reduce FPGA accuracy.

## Train, Quantize, and Export

Run the complete pipeline from the repository root:

```powershell
python model\train_and_export.py C:\path\to\Dataset
```

Useful development options:

```powershell
# Small end-to-end smoke run
python model\train_and_export.py C:\path\to\Dataset `
  --epochs 1 --qat-epochs 1 --limit-per-class 100 --workers 0

# Train only the FP32 model
python model\train_and_export.py C:\path\to\Dataset --stage fp32

# QAT from model/checkpoints/lenet5_fp32.pth, then export
python model\train_and_export.py C:\path\to\Dataset --stage qat

# Re-export an existing converted QAT checkpoint
python model\train_and_export.py --stage export
```

Generated checkpoints are written below `model/checkpoints/` and are ignored
by Git. The final atomic deployment archive is
`model/fpga_weights/fpga_deploy.npz`.

To invoke only the exporter:

```powershell
python model\export_fpga_qat.py `
  --checkpoint model\checkpoints\lenet5_qat.pth `
  --output model\fpga_weights\fpga_deploy.npz
```

The v2 archive contains signed INT8 weights, INT32 accumulator biases,
per-output-channel Q24 requantization multipliers, activation limits, the
input quantization lookup table, and the final score scale. Keeping these
values in one NPZ prevents weights and scale metadata from being mixed across
training runs.

## Verify Before Programming

Run the FPGA-exact integer reference on a dataset:

```powershell
python model\validate_fpga.py C:\path\to\Dataset `
  --limit-per-class 1000
```

If `model/checkpoints/lenet5_qat.pth` exists, the validator also compares every
integer label with the converted PyTorch QAT label. Use `--no-qat` to validate
only the deployment archive.

For a quick two-image check:

```powershell
python model\validate_fpga.py C:\path\to\Dataset `
  --limit-per-class 1 --no-qat
```

After validation, the existing tools automatically use the repository-local
archive:

```powershell
python tools\send_dataset.py C:\path\to\Dataset `
  --bind-ip 192.168.1.102 --pipeline-depth 2
```

## What Is Not Versioned

The training dataset, PyTorch checkpoints, split caches, and generated
COE/MIF files are intentionally ignored. They are reproducible or too large
for normal Git history. The compact final deployment NPZ remains versioned so
the checked-in RTL and host tools can be used immediately.
