#!/usr/bin/env python3
"""Export a converted PyTorch QAT checkpoint to FPGA deployment format v2."""

from __future__ import annotations

import argparse
from pathlib import Path

import numpy as np
import torch

from lenet import LeNet5QAT


QSHIFT = 24
LAYER_NAMES = ("conv1", "conv2", "conv3", "fc1", "fc2")


def load_quantized_model(checkpoint: Path) -> LeNet5QAT:
    """Rebuild the converted module structure and load its quantized state."""

    if not checkpoint.is_file():
        raise FileNotFoundError(f"QAT checkpoint not found: {checkpoint}")
    model = LeNet5QAT()
    model.eval()
    model.fuse_model()
    model.qconfig = torch.ao.quantization.get_default_qat_qconfig("x86")
    torch.ao.quantization.prepare_qat(model.train(), inplace=True)
    torch.ao.quantization.convert(model.eval(), inplace=True)
    state = torch.load(checkpoint, map_location="cpu", weights_only=False)
    model.load_state_dict(state)
    model.eval()
    return model


def _per_channel_weight(
    module: torch.nn.Module,
) -> tuple[np.ndarray, np.ndarray]:
    qweight = module.weight()
    weight = qweight.int_repr().cpu().numpy().astype(np.int8)
    if qweight.qscheme() in (
        torch.per_channel_affine,
        torch.per_channel_symmetric,
    ):
        scales = qweight.q_per_channel_scales().cpu().numpy().astype(np.float64)
        zero_points = (
            qweight.q_per_channel_zero_points().cpu().numpy().astype(np.int64)
        )
    else:
        scales = np.full(weight.shape[0], qweight.q_scale(), dtype=np.float64)
        zero_points = np.full(
            weight.shape[0],
            qweight.q_zero_point(),
            dtype=np.int64,
        )
    if np.any(zero_points != 0):
        raise ValueError("FPGA requires signed weight zero points to be zero")
    return weight, scales


def export_model(
    model: LeNet5QAT,
    destination: Path,
) -> dict[str, np.ndarray]:
    """Build the atomic NPZ archive consumed by tools/lenet_deploy.py."""

    input_scale = float(model.quant.scale.item())
    input_zero_point = int(model.quant.zero_point.item())
    normalized_u8 = np.linspace(-1.0, 1.0, 256, dtype=np.float32)
    quantized_input = torch.quantize_per_tensor(
        torch.from_numpy(normalized_u8),
        input_scale,
        input_zero_point,
        torch.quint8,
    )
    input_lut = (
        quantized_input.int_repr().cpu().numpy().astype(np.int16)
        - input_zero_point
    )

    payload: dict[str, np.ndarray] = {
        "format_version": np.asarray(2, dtype=np.int32),
        "qshift": np.asarray(QSHIFT, dtype=np.int32),
        "input_scale": np.asarray(input_scale, dtype=np.float64),
        "input_zero_point": np.asarray(input_zero_point, dtype=np.int32),
        "input_lut": input_lut,
    }

    previous_scale = input_scale
    for name in LAYER_NAMES:
        module = getattr(model, name)
        weight, weight_scales = _per_channel_weight(module)
        output_scale = float(module.scale)
        output_zero_point = int(module.zero_point)
        bias_float = module.bias().detach().cpu().numpy().astype(np.float64)

        bias_acc = np.rint(
            bias_float / (previous_scale * weight_scales)
        ).astype(np.int64)
        if np.any(bias_acc < -(1 << 31)) or np.any(bias_acc > (1 << 31) - 1):
            raise ValueError(f"{name} accumulator bias exceeds int32")

        multiplier = np.rint(
            previous_scale * weight_scales / output_scale * (1 << QSHIFT)
        ).astype(np.int64)
        if name != "fc2" and (
            np.any(multiplier < 1) or np.any(multiplier > 0xFFFF)
        ):
            raise ValueError(f"{name} Q24 multiplier exceeds uint16")

        payload[f"{name}_w"] = weight
        payload[f"{name}_bias_acc"] = bias_acc.astype(np.int32)
        payload[f"{name}_mult_q24"] = multiplier.astype(np.uint16)
        payload[f"{name}_weight_scale"] = weight_scales
        payload[f"{name}_input_scale"] = np.asarray(
            previous_scale,
            dtype=np.float64,
        )
        payload[f"{name}_output_scale"] = np.asarray(
            output_scale,
            dtype=np.float64,
        )
        payload[f"{name}_output_zero_point"] = np.asarray(
            output_zero_point,
            dtype=np.int32,
        )
        payload[f"{name}_activation_max"] = np.asarray(
            255 - output_zero_point,
            dtype=np.int32,
        )
        previous_scale = output_scale

    payload["score_scale"] = np.asarray(
        float(payload["fc2_input_scale"])
        * float(payload["fc2_weight_scale"][0]),
        dtype=np.float64,
    )
    destination.parent.mkdir(parents=True, exist_ok=True)
    np.savez(destination, **payload)
    return payload


def print_summary(
    payload: dict[str, np.ndarray],
    destination: Path,
) -> None:
    print(f"FPGA deployment archive: {destination.resolve()}")
    print(
        "input: scale={:.12g}, zero_point={}, centered=[{}, {}]".format(
            float(payload["input_scale"]),
            int(payload["input_zero_point"]),
            int(payload["input_lut"].min()),
            int(payload["input_lut"].max()),
        )
    )
    for name in LAYER_NAMES:
        print(
            f"{name}: bias=[{payload[f'{name}_bias_acc'].min()}, "
            f"{payload[f'{name}_bias_acc'].max()}], "
            f"mult_q24=[{payload[f'{name}_mult_q24'].min()}, "
            f"{payload[f'{name}_mult_q24'].max()}], "
            f"output_zp={int(payload[f'{name}_output_zero_point'])}"
        )
    print(f"score_scale={float(payload['score_scale']):.12g}")


def parse_args() -> argparse.Namespace:
    base = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description="Export a converted QAT LeNet checkpoint for the FPGA",
    )
    parser.add_argument(
        "--checkpoint",
        type=Path,
        default=base / "checkpoints" / "lenet5_qat.pth",
        help="converted PyTorch QAT state dict",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=base / "fpga_weights" / "fpga_deploy.npz",
        help="destination format-v2 deployment archive",
    )
    return parser.parse_args()


def main() -> None:
    args = parse_args()
    payload = export_model(load_quantized_model(args.checkpoint), args.output)
    print_summary(payload, args.output)


if __name__ == "__main__":
    main()
