"""Regenerate the RTL weight vector from the current QAT deployment archive."""

from pathlib import Path
import sys

import numpy as np


SIM_DIR = Path(__file__).resolve().parent
ROOT = SIM_DIR.parents[1]
sys.path.insert(0, str(ROOT / "59_eth_sdram_lcd" / "tools"))

from lenet_deploy import build_weight_words, fixed_inference


weights_path = ROOT / "lenet" / "fpga_weights" / "fpga_deploy.npz"
words, _ = build_weight_words(weights_path)
(SIM_DIR / "lenet_weights.hex").write_text(
    "".join(f"{int(word):04x}\n" for word in words), encoding="ascii"
)

gray = np.asarray(
    [int(line, 16) for line in (SIM_DIR / "lenet_gray.hex").read_text().splitlines()],
    dtype=np.uint8,
).reshape(32, 32)
label, score, logit = fixed_inference(gray, weights_path)
print(f"label={label} score={score} logit={logit:.12g} words={len(words)}")
