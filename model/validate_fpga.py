#!/usr/bin/env python3
"""Validate FPGA weights with bit-accurate CPU integer inference."""

from __future__ import annotations

import argparse
from contextlib import nullcontext
import sys
import time
from pathlib import Path

import numpy as np

PROJECT_ROOT = Path(__file__).resolve().parents[1]
TOOLS_DIR = PROJECT_ROOT / "tools"
if str(TOOLS_DIR) not in sys.path:
    sys.path.insert(0, str(TOOLS_DIR))

from lenet_deploy import (  # noqa: E402
    SDRAM_WORDS,
    build_weight_words,
    fixed_inference,
)

from preprocess import (  # noqa: E402
    IMAGE_SUFFIXES,
    fpga_preprocess_image,
)


def discover_dataset(
    root: Path,
    limit_per_class: int | None,
) -> list[tuple[Path, int]]:
    samples: list[tuple[Path, int]] = []
    for class_name, label in (("Negative", 0), ("Positive", 1)):
        class_dir = root / class_name
        if not class_dir.is_dir():
            raise FileNotFoundError(f"dataset directory is missing: {class_dir}")
        paths = sorted(
            path
            for path in class_dir.iterdir()
            if path.is_file() and path.suffix.lower() in IMAGE_SUFFIXES
        )
        if limit_per_class is not None:
            paths = paths[:limit_per_class]
        samples.extend((path, label) for path in paths)
    if not samples:
        raise ValueError(f"no supported images found below {root}")
    return samples


def metrics(labels: list[int], predictions: list[int]) -> dict[str, float | int]:
    tn = sum(y == 0 and p == 0 for y, p in zip(labels, predictions))
    fp = sum(y == 0 and p == 1 for y, p in zip(labels, predictions))
    fn = sum(y == 1 and p == 0 for y, p in zip(labels, predictions))
    tp = sum(y == 1 and p == 1 for y, p in zip(labels, predictions))
    count = len(labels)
    return {
        "tn": tn,
        "fp": fp,
        "fn": fn,
        "tp": tp,
        "accuracy": (tn + tp) / count if count else 0.0,
        "precision": tp / (tp + fp) if tp + fp else 0.0,
        "recall": tp / (tp + fn) if tp + fn else 0.0,
        "specificity": tn / (tn + fp) if tn + fp else 0.0,
    }


def print_metrics(title: str, result: dict[str, float | int]) -> None:
    print(f"\n{title}")
    print(
        f"confusion: TN={result['tn']} FP={result['fp']} "
        f"FN={result['fn']} TP={result['tp']}"
    )
    print(f"accuracy   : {float(result['accuracy']):.6%}")
    print(f"precision  : {float(result['precision']):.6%}")
    print(f"recall     : {float(result['recall']):.6%}")
    print(f"specificity: {float(result['specificity']):.6%}")


def parse_args() -> argparse.Namespace:
    base = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description=(
            "Run FPGA-exact preprocessing and integer LeNet inference on a dataset"
        ),
    )
    parser.add_argument(
        "dataset",
        nargs="?",
        type=Path,
        default=base / "Dataset",
        help="dataset root containing Negative/ and Positive/",
    )
    parser.add_argument(
        "--weights",
        type=Path,
        default=base / "fpga_weights" / "fpga_deploy.npz",
    )
    parser.add_argument(
        "--qat-checkpoint",
        type=Path,
        default=base / "checkpoints" / "lenet5_qat.pth",
        help="optional converted QAT checkpoint for label agreement checking",
    )
    parser.add_argument(
        "--no-qat",
        action="store_true",
        help="skip comparison with the converted PyTorch QAT checkpoint",
    )
    parser.add_argument("--limit-per-class", type=int)
    parser.add_argument(
        "--show-errors",
        type=int,
        default=10,
        help="maximum integer-model mistakes to print",
    )
    args = parser.parse_args()
    if args.limit_per_class is not None and args.limit_per_class < 1:
        parser.error("--limit-per-class must be positive")
    if args.show_errors < 0:
        parser.error("--show-errors cannot be negative")
    return args


def main() -> None:
    args = parse_args()
    samples = discover_dataset(args.dataset, args.limit_per_class)
    labels = [label for _, label in samples]
    negative = labels.count(0)
    print(
        f"dataset={args.dataset.resolve()} total={len(samples)} "
        f"Negative={negative} Positive={len(samples) - negative}"
    )

    words, parameters = build_weight_words(args.weights)
    if len(words) != SDRAM_WORDS:
        raise AssertionError(
            f"deployment stream contains {len(words)} words, expected {SDRAM_WORDS}"
        )
    print(
        f"weights={args.weights.resolve()} format={int(parameters['format_version'])} "
        f"SDRAM_words={len(words)} bytes={words.nbytes}"
    )

    qat_model = None
    torch_module = None
    tensor_converter = None
    if not args.no_qat:
        if args.qat_checkpoint.is_file():
            import torch

            from export_fpga_qat import load_quantized_model
            from lenet import gray_to_model_tensor

            torch_module = torch
            tensor_converter = gray_to_model_tensor
            qat_model = load_quantized_model(args.qat_checkpoint)
            print(f"QAT checkpoint={args.qat_checkpoint.resolve()}")
        else:
            print(
                "QAT comparison skipped because checkpoint is absent: "
                f"{args.qat_checkpoint.resolve()}"
            )

    integer_predictions: list[int] = []
    qat_predictions: list[int] = []
    mismatches: list[tuple[Path, int, int, int, float]] = []
    disagreements: list[tuple[Path, int, int]] = []
    started = time.perf_counter()
    inference_context = (
        torch_module.no_grad() if torch_module is not None else nullcontext()
    )
    with inference_context:
        for index, (path, label) in enumerate(samples, start=1):
            gray = fpga_preprocess_image(path)
            prediction, score, logit = fixed_inference(gray, args.weights)
            integer_predictions.append(prediction)
            if prediction != label and len(mismatches) < args.show_errors:
                mismatches.append((path, label, prediction, score, logit))

            if qat_model is not None:
                assert tensor_converter is not None
                output = float(
                    qat_model(tensor_converter(gray).unsqueeze(0)).item()
                )
                qat_prediction = int(output >= 0.5)
                qat_predictions.append(qat_prediction)
                if qat_prediction != prediction and len(disagreements) < 10:
                    disagreements.append((path, prediction, qat_prediction))

            if index % 500 == 0 or index == len(samples):
                elapsed = time.perf_counter() - started
                running = sum(
                    expected == actual
                    for expected, actual in zip(labels, integer_predictions)
                ) / index
                print(
                    f"[{index:5d}/{len(samples)}] "
                    f"integer_acc={running:.4%} CPU_reference={index/elapsed:.2f} FPS"
                )

    print_metrics("FPGA integer reference", metrics(labels, integer_predictions))
    if mismatches:
        print(f"\nFirst {len(mismatches)} integer-model mistakes:")
        for path, label, prediction, score, logit in mismatches:
            print(
                f"  {path.relative_to(args.dataset)} true={label} pred={prediction} "
                f"score={score} logit={logit:.6f}"
            )

    if qat_model is not None:
        print_metrics("Converted PyTorch QAT", metrics(labels, qat_predictions))
        agreement = sum(
            integer == qat
            for integer, qat in zip(integer_predictions, qat_predictions)
        ) / len(samples)
        print(f"\ninteger/QAT label agreement: {agreement:.6%}")
        for path, integer, qat in disagreements:
            print(
                f"  disagreement {path.relative_to(args.dataset)}: "
                f"integer={integer} QAT={qat}"
            )
        if disagreements:
            raise RuntimeError(
                "integer reference and converted QAT labels disagree; "
                "inspect quantization/export arithmetic"
            )


if __name__ == "__main__":
    main()
