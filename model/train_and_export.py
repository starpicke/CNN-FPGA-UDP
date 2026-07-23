#!/usr/bin/env python3
"""Train LeNet-5, run QAT, and export the FPGA deployment archive."""

from __future__ import annotations

import argparse
import copy
import random
import time
from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
import torch.optim as optim
from torch.utils.data import DataLoader, random_split

from export_fpga_qat import export_model, load_quantized_model, print_summary
from lenet import (
    BinaryImageDataset,
    LeNet5,
    LeNet5QAT,
    copy_float_weights_to_qat,
)


def seed_everything(seed: int) -> None:
    random.seed(seed)
    np.random.seed(seed)
    torch.manual_seed(seed)
    if torch.cuda.is_available():
        torch.cuda.manual_seed_all(seed)


def make_loaders(
    dataset_root: Path,
    limit_per_class: int | None,
    test_fraction: float,
    batch_size: int,
    workers: int,
    seed: int,
    pin_memory: bool,
) -> tuple[DataLoader, DataLoader]:
    dataset = BinaryImageDataset(dataset_root, limit_per_class)
    negative, positive = dataset.class_counts
    if len(dataset) < 2:
        raise ValueError("at least two images are required for a train/test split")
    test_size = max(1, round(len(dataset) * test_fraction))
    train_size = len(dataset) - test_size
    if train_size < 1:
        raise ValueError("test split leaves no training images")
    train_data, test_data = random_split(
        dataset,
        [train_size, test_size],
        generator=torch.Generator().manual_seed(seed),
    )
    common = {
        "batch_size": batch_size,
        "num_workers": workers,
        "pin_memory": pin_memory,
        "persistent_workers": workers > 0,
    }
    train_loader = DataLoader(train_data, shuffle=True, **common)
    test_loader = DataLoader(test_data, shuffle=False, **common)
    print(
        f"dataset={dataset_root.resolve()} total={len(dataset)} "
        f"Negative={negative} Positive={positive} "
        f"train={train_size} test={test_size}"
    )
    return train_loader, test_loader


def run_epoch(
    model: nn.Module,
    loader: DataLoader,
    criterion: nn.Module,
    device: torch.device,
    optimizer: optim.Optimizer | None = None,
) -> tuple[float, float]:
    training = optimizer is not None
    model.train(training)
    total_loss = 0.0
    correct = 0
    total = 0
    context = torch.enable_grad() if training else torch.no_grad()
    with context:
        for images, labels in loader:
            images = images.to(device, non_blocking=True)
            labels = labels.to(device, non_blocking=True).unsqueeze(1)
            outputs = model(images)
            loss = criterion(outputs, labels)
            if optimizer is not None:
                optimizer.zero_grad(set_to_none=True)
                loss.backward()
                torch.nn.utils.clip_grad_norm_(model.parameters(), max_norm=1.0)
                optimizer.step()
            batch = labels.size(0)
            total_loss += float(loss.item()) * batch
            correct += int(((outputs >= 0.5) == (labels >= 0.5)).sum().item())
            total += batch
    return total_loss / total, correct / total


def train_fp32(
    train_loader: DataLoader,
    test_loader: DataLoader,
    checkpoint: Path,
    epochs: int,
    learning_rate: float,
    device: torch.device,
) -> float:
    print(f"\nFP32 training on {device}")
    model = LeNet5().to(device)
    criterion = nn.BCELoss()
    optimizer = optim.Adam(model.parameters(), lr=learning_rate)
    best_accuracy = -1.0
    checkpoint.parent.mkdir(parents=True, exist_ok=True)
    for epoch in range(1, epochs + 1):
        started = time.perf_counter()
        train_loss, train_accuracy = run_epoch(
            model,
            train_loader,
            criterion,
            device,
            optimizer,
        )
        test_loss, test_accuracy = run_epoch(
            model,
            test_loader,
            criterion,
            device,
        )
        if test_accuracy > best_accuracy:
            best_accuracy = test_accuracy
            torch.save(model.state_dict(), checkpoint)
            marker = " saved"
        else:
            marker = ""
        print(
            f"FP32 {epoch:02d}/{epochs}: "
            f"train_loss={train_loss:.5f} train_acc={train_accuracy:.4%} "
            f"test_loss={test_loss:.5f} test_acc={test_accuracy:.4%} "
            f"time={time.perf_counter() - started:.1f}s{marker}"
        )
    print(
        f"best FP32 accuracy={best_accuracy:.4%}; "
        f"checkpoint={checkpoint.resolve()}"
    )
    return best_accuracy


def train_qat(
    train_loader: DataLoader,
    test_loader: DataLoader,
    float_checkpoint: Path,
    qat_checkpoint: Path,
    epochs: int,
    learning_rate: float,
) -> float:
    if not float_checkpoint.is_file():
        raise FileNotFoundError(
            f"FP32 checkpoint not found: {float_checkpoint}. "
            "Run --stage fp32 or --stage all first."
        )
    print("\nQAT fine-tuning on CPU")
    float_model = LeNet5()
    float_model.load_state_dict(
        torch.load(float_checkpoint, map_location="cpu", weights_only=False)
    )
    qat_model = LeNet5QAT()
    copy_float_weights_to_qat(float_model, qat_model)
    qat_model.fuse_model()
    qat_model.qconfig = torch.ao.quantization.get_default_qat_qconfig("x86")
    torch.ao.quantization.prepare_qat(qat_model, inplace=True)

    device = torch.device("cpu")
    criterion = nn.BCELoss()
    optimizer = optim.Adam(qat_model.parameters(), lr=learning_rate)
    scheduler = optim.lr_scheduler.CosineAnnealingLR(
        optimizer,
        T_max=max(epochs, 1),
        eta_min=learning_rate * 0.1,
    )
    best_accuracy = -1.0
    best_state: dict[str, torch.Tensor] | None = None
    for epoch in range(1, epochs + 1):
        started = time.perf_counter()
        train_loss, train_accuracy = run_epoch(
            qat_model,
            train_loader,
            criterion,
            device,
            optimizer,
        )
        test_loss, test_accuracy = run_epoch(
            qat_model,
            test_loader,
            criterion,
            device,
        )
        scheduler.step()
        if test_accuracy > best_accuracy:
            best_accuracy = test_accuracy
            best_state = copy.deepcopy(qat_model.state_dict())
            marker = " best"
        else:
            marker = ""
        print(
            f"QAT  {epoch:02d}/{epochs}: "
            f"train_loss={train_loss:.5f} train_acc={train_accuracy:.4%} "
            f"test_loss={test_loss:.5f} test_acc={test_accuracy:.4%} "
            f"lr={scheduler.get_last_lr()[0]:.2e} "
            f"time={time.perf_counter() - started:.1f}s{marker}"
        )

    if best_state is None:
        raise RuntimeError("QAT did not produce a checkpoint")
    qat_model.load_state_dict(best_state)
    torch.ao.quantization.convert(qat_model.eval(), inplace=True)
    converted_accuracy = run_epoch(
        qat_model,
        test_loader,
        criterion,
        device,
    )[1]
    qat_checkpoint.parent.mkdir(parents=True, exist_ok=True)
    torch.save(qat_model.state_dict(), qat_checkpoint)
    print(
        f"converted QAT accuracy={converted_accuracy:.4%}; "
        f"checkpoint={qat_checkpoint.resolve()}"
    )
    return converted_accuracy


def export_checkpoint(checkpoint: Path, output: Path) -> None:
    payload = export_model(load_quantized_model(checkpoint), output)
    print_summary(payload, output)


def parse_args() -> argparse.Namespace:
    base = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description=(
            "Train FP32 LeNet, perform QAT, and export FPGA format-v2 weights"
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
        "--stage",
        choices=("all", "fp32", "qat", "export"),
        default="all",
        help="pipeline stage to run (default: all)",
    )
    parser.add_argument("--epochs", type=int, default=30)
    parser.add_argument("--qat-epochs", type=int, default=15)
    parser.add_argument("--batch-size", type=int, default=512)
    parser.add_argument("--workers", type=int, default=4)
    parser.add_argument("--limit-per-class", type=int, default=10_000)
    parser.add_argument("--test-fraction", type=float, default=0.2)
    parser.add_argument("--learning-rate", type=float, default=1e-3)
    parser.add_argument("--qat-learning-rate", type=float, default=1e-5)
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument(
        "--device",
        choices=("auto", "cpu", "cuda"),
        default="auto",
        help="FP32 training device; QAT conversion runs on CPU",
    )
    parser.add_argument(
        "--checkpoint-dir",
        type=Path,
        default=base / "checkpoints",
    )
    parser.add_argument(
        "--output",
        type=Path,
        default=base / "fpga_weights" / "fpga_deploy.npz",
    )
    args = parser.parse_args()
    if args.epochs < 1 or args.qat_epochs < 1:
        parser.error("epoch counts must be positive")
    if args.batch_size < 1 or args.workers < 0:
        parser.error("batch size must be positive and workers cannot be negative")
    if args.limit_per_class is not None and args.limit_per_class < 1:
        parser.error("--limit-per-class must be positive")
    if not 0.0 < args.test_fraction < 1.0:
        parser.error("--test-fraction must be between 0 and 1")
    return args


def select_device(name: str) -> torch.device:
    if name == "cuda" and not torch.cuda.is_available():
        raise RuntimeError("--device cuda requested but CUDA is unavailable")
    if name == "auto":
        name = "cuda" if torch.cuda.is_available() else "cpu"
    return torch.device(name)


def main() -> None:
    args = parse_args()
    seed_everything(args.seed)
    float_checkpoint = args.checkpoint_dir / "lenet5_fp32.pth"
    qat_checkpoint = args.checkpoint_dir / "lenet5_qat.pth"
    print(
        "preprocessing=RGB LANCZOS 227x227 -> RGB565 -> "
        "floor-sampled 32x32 -> integer BT.601 grayscale"
    )

    loaders: tuple[DataLoader, DataLoader] | None = None
    if args.stage in ("all", "fp32", "qat"):
        device = select_device(args.device)
        loaders = make_loaders(
            args.dataset,
            args.limit_per_class,
            args.test_fraction,
            args.batch_size,
            args.workers,
            args.seed,
            pin_memory=device.type == "cuda",
        )
    if args.stage in ("all", "fp32"):
        assert loaders is not None
        train_fp32(
            *loaders,
            float_checkpoint,
            args.epochs,
            args.learning_rate,
            select_device(args.device),
        )
    if args.stage in ("all", "qat"):
        assert loaders is not None
        train_qat(
            *loaders,
            float_checkpoint,
            qat_checkpoint,
            args.qat_epochs,
            args.qat_learning_rate,
        )
    if args.stage in ("all", "qat", "export"):
        export_checkpoint(qat_checkpoint, args.output)


if __name__ == "__main__":
    main()
