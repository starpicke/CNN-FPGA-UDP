"""Shared LeNet model and FPGA-exact image preprocessing."""

from __future__ import annotations

from pathlib import Path

import numpy as np
import torch
import torch.nn as nn
from torch.utils.data import Dataset

from preprocess import (
    FPGA_INPUT_SIZE,
    IMAGE_SUFFIXES,
    fpga_preprocess_image,
)


def gray_to_model_tensor(gray: np.ndarray) -> torch.Tensor:
    """Convert an FPGA grayscale frame to the normalized PyTorch input."""

    if gray.shape != (FPGA_INPUT_SIZE, FPGA_INPUT_SIZE):
        raise ValueError(f"expected a 32x32 frame, got {gray.shape}")
    array = gray.astype(np.float32) / 255.0
    array = (array - 0.5) / 0.5
    return torch.from_numpy(array).unsqueeze(0)


class BinaryImageDataset(Dataset):
    """Negative/Positive directory dataset using FPGA-exact preprocessing."""

    def __init__(
        self,
        root: str | Path,
        limit_per_class: int | None = None,
    ) -> None:
        self.root = Path(root)
        self.samples: list[tuple[Path, int]] = []
        for class_name, label in (("Negative", 0), ("Positive", 1)):
            class_dir = self.root / class_name
            if not class_dir.is_dir():
                raise FileNotFoundError(
                    f"dataset directory is missing: {class_dir}"
                )
            paths = sorted(
                path
                for path in class_dir.iterdir()
                if path.is_file() and path.suffix.lower() in IMAGE_SUFFIXES
            )
            if limit_per_class is not None:
                paths = paths[:limit_per_class]
            self.samples.extend((path, label) for path in paths)
        if not self.samples:
            raise ValueError(f"no supported images found below {self.root}")

    def __len__(self) -> int:
        return len(self.samples)

    def __getitem__(self, index: int) -> tuple[torch.Tensor, torch.Tensor]:
        path, label = self.samples[index]
        tensor = gray_to_model_tensor(fpga_preprocess_image(path))
        return tensor, torch.tensor(label, dtype=torch.float32)

    @property
    def class_counts(self) -> tuple[int, int]:
        negative = sum(label == 0 for _, label in self.samples)
        return negative, len(self.samples) - negative


class LeNet5(nn.Module):
    """Floating-point binary LeNet-5 used as the QAT starting point."""

    def __init__(self) -> None:
        super().__init__()
        self.features = nn.Sequential(
            nn.Conv2d(1, 6, kernel_size=5),
            nn.ReLU(),
            nn.MaxPool2d(kernel_size=2, stride=2),
            nn.Conv2d(6, 16, kernel_size=5),
            nn.ReLU(),
            nn.MaxPool2d(kernel_size=2, stride=2),
            nn.Conv2d(16, 120, kernel_size=5),
            nn.ReLU(),
        )
        self.classifier = nn.Sequential(
            nn.Linear(120, 84),
            nn.ReLU(),
            nn.Linear(84, 1),
            nn.Sigmoid(),
        )

    def forward(self, value: torch.Tensor) -> torch.Tensor:
        value = self.features(value)
        value = value.reshape(value.size(0), -1)
        return self.classifier(value)


class LeNet5QAT(nn.Module):
    """Quantization-aware LeNet structure converted by PyTorch."""

    def __init__(self) -> None:
        super().__init__()
        self.quant = torch.ao.quantization.QuantStub()
        self.dequant = torch.ao.quantization.DeQuantStub()

        self.conv1 = nn.Conv2d(1, 6, kernel_size=5)
        self.relu1 = nn.ReLU()
        self.pool1 = nn.MaxPool2d(kernel_size=2, stride=2)
        self.conv2 = nn.Conv2d(6, 16, kernel_size=5)
        self.relu2 = nn.ReLU()
        self.pool2 = nn.MaxPool2d(kernel_size=2, stride=2)
        self.conv3 = nn.Conv2d(16, 120, kernel_size=5)
        self.relu3 = nn.ReLU()
        self.fc1 = nn.Linear(120, 84)
        self.relu4 = nn.ReLU()
        self.fc2 = nn.Linear(84, 1)
        self.sigmoid = nn.Sigmoid()

    def forward(self, value: torch.Tensor) -> torch.Tensor:
        value = self.quant(value)
        value = self.pool1(self.relu1(self.conv1(value)))
        value = self.pool2(self.relu2(self.conv2(value)))
        value = self.relu3(self.conv3(value))
        value = value.reshape(value.size(0), -1)
        value = self.relu4(self.fc1(value))
        value = self.sigmoid(self.fc2(value))
        return self.dequant(value)

    def fuse_model(self) -> None:
        torch.ao.quantization.fuse_modules(
            self,
            [
                ["conv1", "relu1"],
                ["conv2", "relu2"],
                ["conv3", "relu3"],
                ["fc1", "relu4"],
            ],
            inplace=True,
        )


def copy_float_weights_to_qat(
    float_model: LeNet5,
    qat_model: LeNet5QAT,
) -> None:
    """Copy corresponding FP32 parameters into the unfused QAT model."""

    source = float_model.state_dict()
    destination = qat_model.state_dict()
    mapping = {
        "conv1.weight": "features.0.weight",
        "conv1.bias": "features.0.bias",
        "conv2.weight": "features.3.weight",
        "conv2.bias": "features.3.bias",
        "conv3.weight": "features.6.weight",
        "conv3.bias": "features.6.bias",
        "fc1.weight": "classifier.0.weight",
        "fc1.bias": "classifier.0.bias",
        "fc2.weight": "classifier.2.weight",
        "fc2.bias": "classifier.2.bias",
    }
    for target_name, source_name in mapping.items():
        destination[target_name] = source[source_name]
    qat_model.load_state_dict(destination)
