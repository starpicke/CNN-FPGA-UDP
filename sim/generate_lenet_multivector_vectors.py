"""Generate the self-contained 12-frame RTL regression vectors.

The images pass through the same RGB -> RGB565 -> 32x32 integer grayscale
path used by the FPGA deployment tools.  Each expected record is 129 bits:

    {label[0], raw_score[31:0], gray_hash[31:0],
     weight_hash[31:0], consumed_weight_words[31:0]}

Both output files are directly consumable with Verilog ``$readmemh``.
"""

from __future__ import annotations

import argparse
from pathlib import Path
import sys

import numpy as np


SIM_DIR = Path(__file__).resolve().parent
PROJECT_ROOT = SIM_DIR.parent
sys.path.insert(0, str(PROJECT_ROOT / "model"))
sys.path.insert(0, str(PROJECT_ROOT / "tools"))

from lenet_deploy import WEIGHT_WORDS, build_weight_words, fixed_inference
from preprocess import fpga_preprocess_image


# These include confident, boundary, and intentionally misclassified samples.
# The score values were frozen only after comparison with the current packed
# QAT deployment archive.
VECTORS = (
    ("Negative", "01341", -305),
    ("Negative", "00318", -558),
    ("Negative", "02289", -16377),
    ("Negative", "04080", 417),
    ("Negative", "02658", 449),
    ("Negative", "07924", 5428),
    ("Positive", "05323", 273),
    ("Positive", "05491", 608),
    ("Positive", "08570", 52981),
    ("Positive", "05273", -1052),
    ("Positive", "09388", -1322),
    ("Positive", "03230", -5347),
)


def rotate_xor_hash(values: np.ndarray) -> int:
    """Match the order-sensitive rotate/XOR hashes in ``lenet_accel``."""

    result = 0
    for item in values.reshape(-1):
        result = ((result << 1) | (result >> 31)) & 0xFFFFFFFF
        result ^= int(item)
    return result


def load_sim_weight_words(path: Path) -> np.ndarray:
    values = [
        int(line.split("//", 1)[0].strip(), 16)
        for line in path.read_text(encoding="ascii").splitlines()
        if line.split("//", 1)[0].strip()
    ]
    return np.asarray(values, dtype=np.uint16)


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Generate the 12-image LeNet multivector RTL regression"
    )
    parser.add_argument(
        "dataset",
        type=Path,
        help="dataset root containing Negative/ and Positive/ directories",
    )
    parser.add_argument(
        "--weights",
        type=Path,
        default=PROJECT_ROOT / "model" / "fpga_weights" / "fpga_deploy.npz",
        help="packed QAT deployment archive",
    )
    parser.add_argument(
        "--sim-weights",
        type=Path,
        default=SIM_DIR / "lenet_weights.hex",
        help="packed 16-bit weight hex consumed by the RTL testbench",
    )
    parser.add_argument(
        "--output-dir",
        type=Path,
        default=SIM_DIR,
        help="directory for lenet_multivector_*.hex",
    )
    args = parser.parse_args()

    dataset = args.dataset.resolve()
    if not dataset.is_dir():
        parser.error(f"dataset directory does not exist: {dataset}")

    built_words, _ = build_weight_words(args.weights.resolve())
    sim_words = load_sim_weight_words(args.sim_weights.resolve())
    if sim_words.size != built_words.size or not np.array_equal(
        sim_words, built_words.astype(np.uint16)
    ):
        raise AssertionError(
            f"{args.sim_weights} is stale: it does not match {args.weights}"
        )

    active_words = sim_words[:WEIGHT_WORDS]
    weight_hash = rotate_xor_hash(active_words)
    gray_lines: list[str] = []
    expected_lines: list[str] = []

    for vector_index, (class_name, image_id, frozen_score) in enumerate(VECTORS):
        image_path = dataset / class_name / f"{image_id}.jpg"
        if not image_path.is_file():
            raise FileNotFoundError(image_path)

        gray = fpga_preprocess_image(image_path)
        label, score, _logit = fixed_inference(gray, args.weights.resolve())
        if score != frozen_score:
            raise AssertionError(
                f"{class_name}/{image_id}: score drifted from "
                f"{frozen_score} to {score}"
            )
        if label != int(score >= 0):
            raise AssertionError(f"{class_name}/{image_id}: inconsistent label")

        gray_hash = rotate_xor_hash(gray)
        gray_lines.append(
            f"// vector {vector_index}: {class_name}/{image_id}.jpg\n"
            + "".join(f"{int(pixel):02x}\n" for pixel in gray.reshape(-1))
        )

        record = (
            (label << 128)
            | ((score & 0xFFFFFFFF) << 96)
            | (gray_hash << 64)
            | (weight_hash << 32)
            | WEIGHT_WORDS
        )
        expected_lines.append(
            f"{record:033x} // {class_name}/{image_id} score={score}\n"
        )
        print(
            f"[{vector_index:02d}] {class_name}/{image_id}: "
            f"label={label} score={score} gray_hash=0x{gray_hash:08x}"
        )

    args.output_dir.mkdir(parents=True, exist_ok=True)
    gray_path = args.output_dir / "lenet_multivector_gray.hex"
    expected_path = args.output_dir / "lenet_multivector_expected.hex"
    gray_path.write_text("".join(gray_lines), encoding="ascii")
    expected_path.write_text("".join(expected_lines), encoding="ascii")
    print(
        f"wrote {len(VECTORS)} frames to {gray_path}; "
        f"weight_hash=0x{weight_hash:08x}, words={WEIGHT_WORDS}"
    )
    print(f"wrote packed expectations to {expected_path}")


if __name__ == "__main__":
    main()
