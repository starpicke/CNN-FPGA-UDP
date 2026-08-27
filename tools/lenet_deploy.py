"""Build the QAT SDRAM image and provide a bit-accurate LeNet reference."""

from __future__ import annotations

from pathlib import Path

import numpy as np


WEIGHT_WORDS = 31_041
# The controller writes fixed 256-word bursts, so the uploaded image must end
# on a burst boundary.  31,041 effective words require 122 bursts.
SDRAM_WORDS = 31_232
QSHIFT = 24
LAYER_NAMES = ("conv1", "conv2", "conv3", "fc1", "fc2")


def load_scales(path: Path) -> dict[str, float | np.ndarray | bool]:
    """Read the human-readable training scale file, including arrays."""
    scales: dict[str, float | np.ndarray | bool] = {}
    for line in path.read_text(encoding="utf-8").splitlines():
        if not line.strip():
            continue
        name, value = line.split("=", 1)
        value = value.strip()
        if value in ("True", "False"):
            parsed: float | np.ndarray | bool = value == "True"
        elif "," in value:
            parsed = np.fromstring(value, sep=",", dtype=np.float64)
        else:
            parsed = float(value)
        scales[name.strip()] = parsed
    return scales


def load_quantized(weights_path: Path) -> dict[str, np.ndarray]:
    with np.load(weights_path) as archive:
        params = {name: archive[name].copy() for name in archive.files}
    if int(params.get("format_version", np.asarray(0))) != 2:
        raise ValueError(
            f"{weights_path} is an old FPGA weight archive. Run "
            "lenet/export_fpga_qat.py to create fpga_deploy.npz."
        )
    return params


def get_score_scale(weights_path: Path) -> float:
    params = load_quantized(weights_path)
    return float(params["score_scale"])


def build_weight_words(
    weights_path: Path, scales_path: Path | None = None
) -> tuple[np.ndarray, dict[str, np.ndarray]]:
    """Return the 16-bit SDRAM stream consumed by ``lenet_accel.v``.

    Each output-channel record is ``bias_hi, bias_lo, mult_q24, weights...``.
    Two signed INT8 weights occupy each 16-bit SDRAM word, low byte first.  An
    odd final weight is paired with a zero high byte, and the complete image is
    padded to a 256-word SDRAM burst boundary.
    """
    del scales_path  # Metadata is embedded atomically in fpga_deploy.npz.
    params = load_quantized(weights_path)
    words: list[int] = []

    for layer_name in LAYER_NAMES:
        weight = params[f"{layer_name}_w"]
        bias = params[f"{layer_name}_bias_acc"]
        multiplier = params[f"{layer_name}_mult_q24"]
        flat_weight = weight.reshape(weight.shape[0], -1)
        if len(bias) != flat_weight.shape[0] or len(multiplier) != flat_weight.shape[0]:
            raise ValueError(f"{layer_name} channel metadata shape mismatch")

        for channel in range(flat_weight.shape[0]):
            raw_bias = int(bias[channel]) & 0xFFFFFFFF
            words.append((raw_bias >> 16) & 0xFFFF)
            words.append(raw_bias & 0xFFFF)
            words.append(int(multiplier[channel]) & 0xFFFF)
            channel_weights = flat_weight[channel]
            for index in range(0, len(channel_weights), 2):
                low = int(channel_weights[index]) & 0xFF
                high = (
                    int(channel_weights[index + 1]) & 0xFF
                    if index + 1 < len(channel_weights)
                    else 0
                )
                words.append(low | (high << 8))

    if len(words) != WEIGHT_WORDS:
        raise AssertionError(f"expected {WEIGHT_WORDS} words, built {len(words)}")
    words.extend([0] * (SDRAM_WORDS - len(words)))
    return np.asarray(words, dtype=">u2"), params


def build_weight_payload(weights_path: Path, scales_path: Path | None = None) -> bytes:
    words, _ = build_weight_words(weights_path, scales_path)
    return words.tobytes()


def normalize_gray(gray: np.ndarray, input_lut: np.ndarray) -> np.ndarray:
    """Apply the exact affine input quantizer implemented by the RTL.

    ``input_lut`` remains part of the deployment archive for diagnostics, but
    the hardware uses this multiplier/shift form.  Keeping the software
    reference on the same expression makes raw-score comparisons bit exact.
    """
    del input_lut
    gray_u8 = np.asarray(gray, dtype=np.uint8)
    if gray_u8.shape != (32, 32):
        raise ValueError(f"gray input must be 32x32, got {gray_u8.shape}")
    numerator = gray_u8.astype(np.int32) * 2257 - 285720
    centered = np.maximum(numerator >> 12, -58).astype(np.int16)
    return centered[None, :, :]


def _requant_relu(acc: np.ndarray, multiplier: np.ndarray, maximum: int) -> np.ndarray:
    value = (
        acc.astype(np.int64) * multiplier.astype(np.int64) + (1 << (QSHIFT - 1))
    ) >> QSHIFT
    return np.clip(value, 0, maximum).astype(np.int16)


def _conv(
    x: np.ndarray,
    weight: np.ndarray,
    bias: np.ndarray,
    multiplier: np.ndarray,
    maximum: int,
) -> np.ndarray:
    cout, _cin, kh, kw = weight.shape
    windows = np.lib.stride_tricks.sliding_window_view(x, (kh, kw), axis=(1, 2))
    height, width = windows.shape[1:3]
    out = np.empty((cout, height, width), dtype=np.int16)
    windows64 = windows.astype(np.int64, copy=False)
    weights64 = weight.astype(np.int64, copy=False)
    for channel in range(cout):
        acc = np.einsum(
            "cyxkl,ckl->yx", windows64, weights64[channel], dtype=np.int64
        )
        acc += int(bias[channel])
        out[channel] = _requant_relu(
            acc, np.asarray(multiplier[channel]), maximum
        )
    return out


def _max_pool(x: np.ndarray) -> np.ndarray:
    channels, height, width = x.shape
    return x.reshape(channels, height // 2, 2, width // 2, 2).max(axis=(2, 4))


def fixed_inference(
    gray: np.ndarray, weights_path: Path, scales_path: Path | None = None
) -> tuple[int, int, float]:
    """Run the same centered-U8/W8 arithmetic as RTL."""
    del scales_path
    p = load_quantized(weights_path)

    def conv(name: str, value: np.ndarray) -> np.ndarray:
        return _conv(
            value,
            p[f"{name}_w"],
            p[f"{name}_bias_acc"],
            p[f"{name}_mult_q24"],
            int(p[f"{name}_activation_max"]),
        )

    x = normalize_gray(gray, p["input_lut"])
    x = _max_pool(conv("conv1", x))
    x = _max_pool(conv("conv2", x))
    x = conv("conv3", x).reshape(-1).astype(np.int64)

    fc1_acc = p["fc1_w"].astype(np.int64) @ x
    fc1_acc += p["fc1_bias_acc"].astype(np.int64)
    x = _requant_relu(
        fc1_acc,
        p["fc1_mult_q24"],
        int(p["fc1_activation_max"]),
    ).astype(np.int64)

    score = int(p["fc2_w"].astype(np.int64).reshape(-1) @ x)
    score += int(p["fc2_bias_acc"][0])
    logit = score * float(p["score_scale"])
    return (1 if score >= 0 else 0), score, logit
