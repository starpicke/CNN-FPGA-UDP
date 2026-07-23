#!/usr/bin/env python3
"""Upload quantized LeNet weights, send an image, and receive classification."""

from __future__ import annotations

import argparse
import math
import socket
import struct
import time
from pathlib import Path

from lenet_deploy import SDRAM_WORDS, build_weight_payload, get_score_scale

try:
    import numpy as np
except ImportError:
    np = None


WIDTH = 227
HEIGHT = 227
FRAME_BYTES = WIDTH * HEIGHT * 2
PACKET_HEADER_BYTES = 14
MAX_IMAGE_CHUNK = 1472 - PACKET_HEADER_BYTES
RESULT_BYTES = 21
TIMED_RESULT_BYTES = 25
PREVIOUS_RESULT_BYTES = 13
LEGACY_RESULT_BYTES = 9
ACCEL_CLOCK_HZ = 100_000_000
PROJECT_ROOT = Path(__file__).resolve().parents[1]
DEFAULT_WEIGHTS = PROJECT_ROOT / "model" / "fpga_weights" / "fpga_deploy.npz"
DEFAULT_SCALES = PROJECT_ROOT / "model" / "fpga_weights" / "scales.txt"


def image_to_rgb565(path: Path) -> bytes:
    if path.suffix.lower() == ".bin":
        data = path.read_bytes()
        if len(data) != FRAME_BYTES:
            raise ValueError(
                f"RGB565 .bin must be exactly {FRAME_BYTES} bytes, got {len(data)}"
            )
        return data

    try:
        from PIL import Image
    except ImportError as exc:
        raise RuntimeError("Reading JPG/PNG requires Pillow: pip install pillow") from exc

    with Image.open(path) as source:
        image = source.convert("RGB")
        if image.size != (WIDTH, HEIGHT):
            image = image.resize((WIDTH, HEIGHT), Image.Resampling.LANCZOS)

        if np is not None:
            # Vectorized host preprocessing removes the former Python loop
            # bottleneck while preserving the exact big-endian RGB565 stream.
            pixels = np.asarray(image, dtype=np.uint16)
            rgb565 = (
                ((pixels[:, :, 0] >> 3) << 11)
                | ((pixels[:, :, 1] >> 2) << 5)
                | (pixels[:, :, 2] >> 3)
            )
            return rgb565.astype(">u2", copy=False).tobytes()

        packed = bytearray(FRAME_BYTES)
        offset = 0
        for red, green, blue in image.getdata():
            rgb565 = ((red >> 3) << 11) | ((green >> 2) << 5) | (blue >> 3)
            packed[offset] = rgb565 >> 8
            packed[offset + 1] = rgb565 & 0xFF
            offset += 2
        return bytes(packed)


def send_chunks(
    sock: socket.socket,
    target: tuple[str, int],
    payload: bytes,
    chunk: int,
    delay: float,
) -> int:
    packet_count = 0
    for offset in range(0, len(payload), chunk):
        sock.sendto(payload[offset : offset + chunk], target)
        packet_count += 1
        if delay:
            time.sleep(delay)
    return packet_count


def weight_stream_checksum(payload: bytes) -> int:
    """Checksum used by QAT2 firmware to verify the exact SDRAM upload stream."""
    if len(payload) & 1:
        raise ValueError("weight payload must contain complete 16-bit words")
    return sum(struct.unpack(f">{len(payload) // 2}H", payload)) & 0xFFFFFFFF


def ordered_word_hash(payload: bytes, word_count: int) -> int:
    """Match the accelerator's rotate/XOR fingerprint of SDRAM words."""
    if len(payload) < word_count * 2:
        raise ValueError("weight payload is shorter than requested hash length")
    value = 0
    for (word,) in struct.iter_unpack(">H", payload[: word_count * 2]):
        value = ((value << 1) | (value >> 31)) & 0xFFFFFFFF
        value ^= word
    return value


def gray_frame_hash(frame: bytes) -> int:
    """Fingerprint the exact 32x32 RGB565-to-gray samples produced in RTL."""
    if len(frame) != FRAME_BYTES:
        raise ValueError(f"expected {FRAME_BYTES} image bytes, got {len(frame)}")
    value = 0
    for out_y in range(32):
        source_y = (out_y * HEIGHT) // 32
        for out_x in range(32):
            source_x = (out_x * WIDTH) // 32
            offset = (source_y * WIDTH + source_x) * 2
            pixel = (frame[offset] << 8) | frame[offset + 1]
            red5 = (pixel >> 11) & 0x1F
            green6 = (pixel >> 5) & 0x3F
            blue5 = pixel & 0x1F
            red8 = (red5 << 3) | (red5 >> 2)
            green8 = (green6 << 2) | (green6 >> 4)
            blue8 = (blue5 << 3) | (blue5 >> 2)
            gray = (77 * red8 + 150 * green8 + 29 * blue8 + 128) >> 8
            value = ((value << 1) | (value >> 31)) & 0xFFFFFFFF
            value ^= gray
    return value


def send_packetized_image(
    sock: socket.socket,
    target: tuple[str, int],
    frame: bytes,
    frame_id: int,
    chunk: int,
    delay: float,
) -> int:
    """Send independently addressed image chunks for loss detection/retry."""
    if len(frame) != FRAME_BYTES:
        raise ValueError(f"expected {FRAME_BYTES} image bytes, got {len(frame)}")
    data_chunk = min(chunk, MAX_IMAGE_CHUNK)
    # RGB565 pixels must never be split on an odd byte boundary.
    data_chunk &= ~1
    packet_count = 0
    for offset in range(0, len(frame), data_chunk):
        data = frame[offset : offset + data_chunk]
        header = b"IMGP" + struct.pack(">IIH", offset, frame_id & 0xFFFFFFFF, len(data))
        sock.sendto(header + data, target)
        packet_count += 1
        if delay:
            time.sleep(delay)
    return packet_count


def receive_matching(
    sock: socket.socket,
    board_ip: str,
    timeout: float,
    predicate,
    stage: str,
) -> bytes:
    deadline = time.monotonic() + timeout
    unexpected: list[str] = []
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            detail = ""
            if unexpected:
                detail = "; received unexpected datagrams: " + ", ".join(unexpected)
            raise TimeoutError(
                f"timed out waiting for FPGA during {stage}{detail}. "
                "The FPGA does not implement ICMP ping; check ARP for "
                "192.168.1.10 -> 00-11-22-33-44-55."
            )
        sock.settimeout(remaining)
        try:
            payload, sender = sock.recvfrom(2048)
        except socket.timeout:
            continue

        shown = f"{sender[0]}:{sender[1]} {payload!r}"
        if sender[0] != board_ip:
            unexpected.append(shown)
            print(f"ignored UDP from {shown}")
            continue
        if payload.startswith(b"ERR"):
            raise RuntimeError(
                f"FPGA rejected {stage}: {payload!r}. "
                "For weight upload this usually means SDRAM was not initialized, "
                "the write FIFO overflowed, or the received word count was wrong."
            )
        if predicate(payload):
            return payload
        unexpected.append(shown)
        print(f"unexpected FPGA UDP during {stage}: {payload!r}")


def decode_result(
    payload: bytes,
) -> tuple[int, int, int, bool, int | None, int | None, int | None]:
    """Return ID, label, score, legacy, hashes and accelerator cycles."""
    if len(payload) == TIMED_RESULT_BYTES and payload[:4] == b"LNET":
        frame_id, label, score, weight_hash, gray_hash, cycles = struct.unpack(
            ">IBiIII", payload[4:25]
        )
        return frame_id, label, score, False, weight_hash, gray_hash, cycles
    if len(payload) == RESULT_BYTES and payload[:4] == b"LNET":
        frame_id, label, score, weight_hash, gray_hash = struct.unpack(
            ">IBiII", payload[4:21]
        )
        return frame_id, label, score, False, weight_hash, gray_hash, None
    if len(payload) == PREVIOUS_RESULT_BYTES and payload[:4] == b"LNET":
        frame_id, label, score = struct.unpack(">IBi", payload[4:13])
        return frame_id, label, score, True, None, None, None
    if len(payload) != LEGACY_RESULT_BYTES:
        raise ValueError(
            f"expected {RESULT_BYTES} packetized result bytes, got {len(payload)}"
        )
    if payload[:4] == b"LNET":
        return 0, payload[4], struct.unpack(">i", payload[5:9])[0], True, None, None, None
    if payload[:3] == b"NET":
        # Compatibility with the immediately preceding SOF: the leading L was
        # dropped and the final score byte duplicated by a prefetch off-by-one.
        return 0, payload[3], struct.unpack(">i", payload[4:8])[0], True, None, None, None
    raise ValueError(f"invalid FPGA result payload: {payload!r}")


def main() -> None:
    parser = argparse.ArgumentParser(
        description="Deploy LeNet weights and classify a 227x227 RGB565 image on FPGA"
    )
    parser.add_argument("image", type=Path, help="input JPG/PNG or 103058-byte RGB565 .bin")
    parser.add_argument("--board-ip", default="192.168.1.10")
    parser.add_argument("--bind-ip", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=1234)
    parser.add_argument("--chunk", type=int, default=1400)
    parser.add_argument("--delay", type=float, default=0.0, help="delay between UDP packets")
    parser.add_argument("--timeout", type=float, default=10.0)
    parser.add_argument("--weights", type=Path, default=DEFAULT_WEIGHTS)
    parser.add_argument("--scales", type=Path, default=DEFAULT_SCALES)
    parser.add_argument(
        "--skip-weights",
        action="store_true",
        help="reuse weights already uploaded since the last FPGA reset",
    )
    args = parser.parse_args()

    if not 64 <= args.chunk <= 1472:
        parser.error("--chunk must be between 64 and 1472 bytes")

    frame = image_to_rgb565(args.image)
    score_scale = get_score_scale(args.weights)

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.bind((args.bind_ip, args.port))
        sock.settimeout(args.timeout)

        target = (args.board_ip, args.port)
        # Prime neighbor discovery before the command header.  The FPGA parser
        # intentionally ignores each four-byte PING token.  Without this, the
        # first WGHT datagram can be lost while Windows resolves ARP.
        sock.sendto(b"PING", target)
        time.sleep(0.25)
        sock.sendto(b"PING", target)
        time.sleep(0.05)

        weight_packets = 0
        if not args.skip_weights:
            weight_payload = build_weight_payload(args.weights, args.scales)
            if len(weight_payload) != SDRAM_WORDS * 2:
                raise AssertionError("unexpected padded weight payload size")
            expected_checksum = weight_stream_checksum(weight_payload)
            sock.sendto(b"WGHT" + struct.pack(">I", SDRAM_WORDS), target)
            # The header causes the FPGA to reset the asynchronous SDRAM FIFO.
            time.sleep(0.02)
            weight_packets = send_chunks(
                sock, target, weight_payload, args.chunk, args.delay
            )
            print(
                f"sent weights: {len(weight_payload)} bytes in {weight_packets} packets; "
                "waiting for QAT2!"
            )
            ready = receive_matching(
                sock,
                args.board_ip,
                args.timeout,
                lambda data: data in (b"RDY!", b"DY!!")
                or (len(data) == 8 and data[:4] == b"QAT2"),
                "weight upload",
            )
            if len(ready) != 8 or ready[:4] != b"QAT2":
                raise RuntimeError(
                    f"FPGA returned legacy firmware tag {ready!r}. Burn the QAT2 "
                    "eth_sdram_lcd.sof before running inference."
                )
            actual_checksum = struct.unpack(">I", ready[4:8])[0]
            if actual_checksum != expected_checksum:
                raise RuntimeError(
                    "FPGA weight checksum mismatch: "
                    f"sent 0x{expected_checksum:08X}, received "
                    f"0x{actual_checksum:08X}. Do not run inference."
                )
            print(
                f"FPGA QAT2 weights ready, checksum=0x{actual_checksum:08X}"
            )

        frame_id = 1
        image_packets = 0
        for attempt in range(1, 4):
            image_packets += send_packetized_image(
                sock, target, frame, frame_id, args.chunk, args.delay
            )
            try:
                control = receive_matching(
                    sock,
                    args.board_ip,
                    min(args.timeout, 0.25),
                    lambda data: len(data) == 8
                    and data[:4] in (b"ACK!", b"NAK!")
                    and struct.unpack(">I", data[4:8])[0] == frame_id,
                    f"image frame {frame_id} acknowledgement",
                )
            except TimeoutError:
                print(f"timed out waiting for frame {frame_id} ACK; retrying")
                continue
            if control[:4] == b"ACK!":
                break
            print(f"FPGA requested retry for frame {frame_id} (attempt {attempt})")
        else:
            raise RuntimeError(f"FPGA rejected frame {frame_id} three times")

        payload = receive_matching(
            sock,
            args.board_ip,
            args.timeout,
            lambda data: len(data) in (
                TIMED_RESULT_BYTES, RESULT_BYTES,
                PREVIOUS_RESULT_BYTES, LEGACY_RESULT_BYTES
            )
            and (data[:4] == b"LNET" or data[:3] == b"NET")
            and decode_result(data)[0] in (0, frame_id),
            "LeNet inference",
        )

    _, label, score, legacy_reply, weight_hash, gray_hash, cycles = decode_result(payload)
    if legacy_reply:
        print("warning: decoded shifted NET reply; burn the newly compiled SOF")
    logit = score * score_scale
    probability = 1.0 / (1.0 + math.exp(-max(-60.0, min(60.0, logit))))
    class_name = "Positive" if label else "Negative"
    print(
        f"weights: {weight_packets} packets; image: {image_packets} packets; "
        f"FPGA result={class_name} ({label}), probability={probability:.6f}, "
        f"raw_score={score}"
    )
    if weight_hash is not None and gray_hash is not None:
        print(
            f"FPGA diagnostics: weight_hash=0x{weight_hash:08X}, "
            f"gray_hash=0x{gray_hash:08X}, "
            f"expected_gray_hash=0x{gray_frame_hash(frame):08X}"
        )
    if cycles is not None:
        inference_ms = cycles * 1000.0 / ACCEL_CLOCK_HZ
        print(
            f"FPGA pure inference: {cycles} cycles, "
            f"{inference_ms:.6f} ms @ {ACCEL_CLOCK_HZ / 1e6:.0f} MHz"
        )


if __name__ == "__main__":
    main()
