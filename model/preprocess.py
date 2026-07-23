"""Pure NumPy/Pillow implementation of the FPGA image preprocessing path."""

from __future__ import annotations

from pathlib import Path

import numpy as np
from PIL import Image


FPGA_SOURCE_SIZE = 227
FPGA_INPUT_SIZE = 32
FPGA_SAMPLE_COORDS = (
    np.arange(FPGA_INPUT_SIZE, dtype=np.int32) * FPGA_SOURCE_SIZE
) // FPGA_INPUT_SIZE
IMAGE_SUFFIXES = (".jpg", ".jpeg", ".png", ".bmp")
PIL_LANCZOS = getattr(Image, "Resampling", Image).LANCZOS


def fpga_preprocess_image(path: str | Path) -> np.ndarray:
    """Return the exact 32x32 uint8 grayscale image produced by the RTL."""

    with Image.open(path) as source:
        image = source.convert("RGB")
        if image.size != (FPGA_SOURCE_SIZE, FPGA_SOURCE_SIZE):
            image = image.resize(
                (FPGA_SOURCE_SIZE, FPGA_SOURCE_SIZE),
                PIL_LANCZOS,
            )
        rgb = np.asarray(image, dtype=np.uint16)

    red5 = rgb[..., 0] >> 3
    green6 = rgb[..., 1] >> 2
    blue5 = rgb[..., 2] >> 3
    red8 = (red5 << 3) | (red5 >> 2)
    green8 = (green6 << 2) | (green6 >> 4)
    blue8 = (blue5 << 3) | (blue5 >> 2)

    coords = FPGA_SAMPLE_COORDS
    red8 = red8[np.ix_(coords, coords)]
    green8 = green8[np.ix_(coords, coords)]
    blue8 = blue8[np.ix_(coords, coords)]
    gray = (77 * red8 + 150 * green8 + 29 * blue8 + 128) >> 8
    return gray.astype(np.uint8)
