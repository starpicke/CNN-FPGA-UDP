#!/usr/bin/env python3
"""Continuously classify a Negative/Positive dataset on the FPGA."""

from __future__ import annotations

import argparse
from concurrent.futures import ThreadPoolExecutor
import csv
import math
import random
import socket
import struct
import time
from pathlib import Path

from lenet_deploy import WEIGHT_WORDS, SDRAM_WORDS, build_weight_payload, get_score_scale
from send_image import (
    ACCEL_CLOCK_HZ,
    DEFAULT_SCALES,
    DEFAULT_WEIGHTS,
    LEGACY_RESULT_BYTES,
    PREVIOUS_RESULT_BYTES,
    RESULT_BYTES,
    TIMED_RESULT_BYTES,
    decode_result,
    image_to_rgb565,
    gray_frame_hash,
    ordered_word_hash,
    receive_matching,
    send_chunks,
    send_packetized_image,
    weight_stream_checksum,
)


IMAGE_SUFFIXES = {".jpg", ".jpeg", ".png", ".bmp", ".bin"}
CLASS_NAMES = {0: "Negative", 1: "Positive"}


def discover_dataset(root: Path, limit_per_class: int) -> list[tuple[Path, int]]:
    by_class: dict[int, list[Path]] = {}
    for label, name in CLASS_NAMES.items():
        directory = root / name
        if not directory.is_dir():
            raise FileNotFoundError(f"missing class directory: {directory}")
        files = sorted(
            path
            for path in directory.rglob("*")
            if path.is_file() and path.suffix.lower() in IMAGE_SUFFIXES
        )
        if limit_per_class:
            files = files[:limit_per_class]
        if not files:
            raise ValueError(f"no supported images found in {directory}")
        by_class[label] = files

    # Interleave classes so partial runs stay balanced and drift is visible.
    samples: list[tuple[Path, int]] = []
    for index in range(max(len(by_class[0]), len(by_class[1]))):
        for label in (0, 1):
            if index < len(by_class[label]):
                samples.append((by_class[label][index], label))
    return samples


def percentile(values: list[float], percent: float) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    index = max(0, math.ceil(percent * len(ordered)) - 1)
    return ordered[index]


def safe_ratio(numerator: int, denominator: int) -> float:
    return numerator / denominator if denominator else 0.0


def prepare_frame(path: Path) -> tuple[bytes, float, int]:
    start = time.perf_counter()
    frame = image_to_rgb565(path)
    return frame, time.perf_counter() - start, gray_frame_hash(frame)


def upload_weights(
    sock: socket.socket,
    target: tuple[str, int],
    board_ip: str,
    weights: Path,
    scales: Path,
    chunk: int,
    delay: float,
    timeout: float,
) -> int:
    payload = build_weight_payload(weights, scales)
    if len(payload) != SDRAM_WORDS * 2:
        raise AssertionError("unexpected padded weight payload size")

    expected_checksum = weight_stream_checksum(payload)
    expected_hash = ordered_word_hash(payload, WEIGHT_WORDS)
    print(f"weight archive: {weights.resolve()}")
    sock.sendto(b"WGHT" + struct.pack(">I", SDRAM_WORDS), target)
    time.sleep(0.02)
    packets = send_chunks(sock, target, payload, chunk, delay)
    print(f"weights: {len(payload)} bytes, {packets} UDP packets; waiting for QAT2!")
    ready = receive_matching(
        sock,
        board_ip,
        timeout,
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
            f"sent 0x{expected_checksum:08X}, received 0x{actual_checksum:08X}. "
            "Do not run inference."
        )
    print(f"FPGA QAT2 weights ready, checksum=0x{actual_checksum:08X}")
    print(f"expected SDRAM read hash=0x{expected_hash:08X}")
    return expected_hash


def receive_fpga_event(
    sock: socket.socket, board_ip: str, timeout: float
) -> tuple[
    str,
    int,
    tuple[int, int, bool, int | None, int | None, int | None] | None,
    float,
]:
    """Receive one ACK/NAK/result without discarding another event type."""
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("timed out waiting for packetized FPGA response")
        sock.settimeout(remaining)
        try:
            payload, sender = sock.recvfrom(2048)
        except socket.timeout:
            continue
        if sender[0] != board_ip:
            continue
        if payload.startswith(b"ERR"):
            raise RuntimeError(f"FPGA rejected packetized transfer: {payload!r}")
        received = time.perf_counter()
        if len(payload) == 8 and payload[:4] in (b"ACK!", b"NAK!"):
            frame_id = struct.unpack(">I", payload[4:8])[0]
            return payload[:3].decode("ascii"), frame_id, None, received
        if len(payload) in (
            TIMED_RESULT_BYTES, RESULT_BYTES,
            PREVIOUS_RESULT_BYTES, LEGACY_RESULT_BYTES
        ) and (
            payload[:4] == b"LNET" or payload[:3] == b"NET"
        ):
            frame_id, label, score, legacy, weight_hash, gray_hash, cycles = decode_result(payload)
            return (
                "RESULT",
                frame_id,
                (label, score, legacy, weight_hash, gray_hash, cycles),
                received,
            )


def send_frame(
    sock: socket.socket,
    target: tuple[str, int],
    board_ip: str,
    frame: bytes,
    frame_id: int,
    chunk: int,
    delay: float,
    timeout: float,
    result_buffer: dict[
        int, tuple[int, int, float, bool, int | None, int | None, int | None]
    ],
) -> tuple[float, float]:
    """Send an addressed frame and retry until FPGA acknowledges it."""
    start = time.perf_counter()
    for attempt in range(1, 4):
        send_packetized_image(sock, target, frame, frame_id, chunk, delay)
        while True:
            try:
                event, event_id, result, received = receive_fpga_event(
                    sock, board_ip, min(timeout, 0.25)
                )
            except TimeoutError:
                break
            if event == "RESULT" and result is not None:
                label, score, legacy, weight_hash, gray_hash, cycles = result
                result_buffer[event_id] = (
                    label, score, received, legacy, weight_hash, gray_hash, cycles
                )
                continue
            if event_id != frame_id:
                continue
            if event == "ACK":
                return start, received
            break
        print(f"retrying dropped frame {frame_id}, attempt {attempt + 1}/3")
    raise RuntimeError(f"FPGA rejected frame {frame_id} three times")


def receive_result(
    sock: socket.socket,
    board_ip: str,
    timeout: float,
    expected_frame_id: int,
    result_buffer: dict[
        int, tuple[int, int, float, bool, int | None, int | None, int | None]
    ],
) -> tuple[int, int, int, float, bool, int | None, int | None, int | None]:
    if expected_frame_id in result_buffer:
        label, score, received, legacy, weight_hash, gray_hash, cycles = result_buffer.pop(
            expected_frame_id
        )
        return (
            expected_frame_id, label, score, received, legacy,
            weight_hash, gray_hash, cycles
        )
    while True:
        try:
            event, frame_id, result, received = receive_fpga_event(
                sock, board_ip, timeout
            )
        except TimeoutError as exc:
            if result_buffer:
                buffered = ", ".join(str(value) for value in sorted(result_buffer))
                raise TimeoutError(
                    f"timed out waiting for frame {expected_frame_id}; FPGA "
                    f"returned unexpected frame ID(s): {buffered}. Burn the "
                    "latest SOF with the busy/done CDC fix."
                ) from exc
            raise
        if event != "RESULT" or result is None:
            continue
        label, score, legacy, weight_hash, gray_hash, cycles = result
        if frame_id == expected_frame_id:
            return (
                frame_id, label, score, received, legacy,
                weight_hash, gray_hash, cycles
            )
        result_buffer[frame_id] = (
            label, score, received, legacy, weight_hash, gray_hash, cycles
        )


def main() -> None:
    script_dir = Path(__file__).resolve().parent
    parser = argparse.ArgumentParser(
        description=(
            "Continuously send a Negative/Positive dataset to FPGA and report "
            "FPS, accuracy, precision, recall, F1 and confusion matrix"
        )
    )
    parser.add_argument(
        "dataset",
        nargs="?",
        type=Path,
        default=script_dir,
        help="root containing Negative and Positive directories (default: tools)",
    )
    parser.add_argument("--board-ip", default="192.168.1.10")
    parser.add_argument("--bind-ip", default="0.0.0.0")
    parser.add_argument("--port", type=int, default=1234)
    parser.add_argument("--chunk", type=int, default=1400)
    parser.add_argument("--delay", type=float, default=0.0)
    parser.add_argument("--timeout", type=float, default=20.0)
    parser.add_argument(
        "--pipeline-depth",
        type=int,
        choices=(1, 2),
        default=2,
        help="frames in flight; the accelerated SOF supports two (default: 2)",
    )
    parser.add_argument(
        "--workers",
        type=int,
        default=4,
        help="parallel JPEG preprocessing workers (default: 4)",
    )
    parser.add_argument("--weights", type=Path, default=DEFAULT_WEIGHTS)
    parser.add_argument("--scales", type=Path, default=DEFAULT_SCALES)
    parser.add_argument(
        "--skip-weights",
        action="store_true",
        help="reuse weights already uploaded since the last FPGA reset",
    )
    parser.add_argument(
        "--limit-per-class",
        type=int,
        default=0,
        help="test only the first N images of each class; 0 means all",
    )
    parser.add_argument("--shuffle", action="store_true")
    parser.add_argument("--seed", type=int, default=1234)
    parser.add_argument(
        "--progress", type=int, default=25, help="print progress every N images"
    )
    parser.add_argument(
        "--csv",
        type=Path,
        default=script_dir.parent / "results" / "latest" / "fpga_dataset_results.csv",
        help="per-image result CSV path",
    )
    args = parser.parse_args()

    if not 64 <= args.chunk <= 1472:
        parser.error("--chunk must be between 64 and 1472 bytes")
    if args.delay < 0 or args.timeout <= 0:
        parser.error("--delay must be >= 0 and --timeout must be > 0")
    if args.limit_per_class < 0 or args.progress < 0 or args.workers < 1:
        parser.error("--limit-per-class and --progress must be >= 0")

    samples = discover_dataset(args.dataset.resolve(), args.limit_per_class)
    if args.shuffle:
        random.Random(args.seed).shuffle(samples)
    score_scale = get_score_scale(args.weights)
    expected_weight_hash = ordered_word_hash(
        build_weight_payload(args.weights, args.scales), WEIGHT_WORDS
    )
    print(
        f"dataset: {args.dataset.resolve()} | total={len(samples)} | "
        f"Negative={sum(label == 0 for _, label in samples)}, "
        f"Positive={sum(label == 1 for _, label in samples)}"
    )

    rows: list[dict[str, object]] = []
    latencies: list[float] = []
    preprocess_times: list[float] = []
    inference_cycles: list[int] = []
    tn = fp = fn = tp = 0
    legacy_seen = False
    pipeline_elapsed = 0.0

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4 * 1024 * 1024)
        sock.bind((args.bind_ip, args.port))
        target = (args.board_ip, args.port)

        # Prime Windows neighbor discovery before the non-repeatable WGHT header.
        sock.sendto(b"PING", target)
        time.sleep(0.25)
        sock.sendto(b"PING", target)
        time.sleep(0.05)
        if not args.skip_weights:
            uploaded_hash = upload_weights(
                sock,
                target,
                args.board_ip,
                args.weights,
                args.scales,
                args.chunk,
                args.delay,
                args.timeout,
            )
            if uploaded_hash != expected_weight_hash:
                raise AssertionError("internal expected weight hash mismatch")

        benchmark_start = time.perf_counter()
        with ThreadPoolExecutor(max_workers=args.workers) as executor:
            # Keep preprocessing comfortably ahead of the 100-Mbps wire.
            prefetch = max(8, args.pipeline_depth * 2)
            prepared = {}
            next_submit = 0
            while next_submit < min(len(samples), prefetch):
                prepared[next_submit] = executor.submit(
                    prepare_frame, samples[next_submit][0]
                )
                next_submit += 1

            send_starts = [0.0] * len(samples)
            prep_by_index = [0.0] * len(samples)
            gray_hash_by_index = [0] * len(samples)
            next_send = 0
            result_buffer: dict[
                int, tuple[int, int, float, bool, int | None, int | None, int | None]
            ] = {}

            # Fill both FPGA gray-frame banks before waiting for result 0.
            while next_send < min(len(samples), args.pipeline_depth):
                (
                    frame,
                    prep_by_index[next_send],
                    gray_hash_by_index[next_send],
                ) = prepared.pop(next_send).result()
                send_starts[next_send], _ = send_frame(
                    sock,
                    target,
                    args.board_ip,
                    frame,
                    next_send + 1,
                    args.chunk,
                    args.delay,
                    args.timeout,
                    result_buffer,
                )
                if next_submit < len(samples):
                    prepared[next_submit] = executor.submit(
                        prepare_frame, samples[next_submit][0]
                    )
                    next_submit += 1
                next_send += 1

            pipeline_start = send_starts[0]
            last_receive = pipeline_start
            for result_index, (path, truth) in enumerate(samples):
                (
                    frame_id,
                    prediction,
                    score,
                    receive_time,
                    legacy,
                    hardware_weight_hash,
                    hardware_gray_hash,
                    hardware_cycles,
                ) = receive_result(
                    sock,
                    args.board_ip,
                    args.timeout,
                    result_index + 1,
                    result_buffer,
                )
                expected_frame_id = result_index + 1
                if frame_id not in (0, expected_frame_id):
                    raise RuntimeError(
                        f"out-of-order FPGA result: expected frame "
                        f"{expected_frame_id}, got {frame_id}"
                    )
                last_receive = receive_time
                latency = receive_time - send_starts[result_index]
                preprocess_elapsed = prep_by_index[result_index]
                expected_gray_hash = gray_hash_by_index[result_index]

                if result_index == 0 and hardware_weight_hash is not None:
                    print(
                        "FPGA diagnostics: "
                        f"weight_hash=0x{hardware_weight_hash:08X} "
                        f"(expected 0x{expected_weight_hash:08X}), "
                        f"gray_hash=0x{hardware_gray_hash:08X} "
                        f"(expected 0x{expected_gray_hash:08X})"
                    )
                if (
                    hardware_weight_hash is not None
                    and hardware_weight_hash != expected_weight_hash
                ):
                    raise RuntimeError(
                        "FPGA SDRAM read hash mismatch: weights were uploaded "
                        "but are reordered, shifted, or corrupted when read back"
                    )
                if (
                    hardware_gray_hash is not None
                    and hardware_gray_hash != expected_gray_hash
                ):
                    raise RuntimeError(
                        f"FPGA gray-frame hash mismatch on frame {frame_id}: "
                        "the Ethernet grayscale/frame RAM path is corrupt"
                    )

                # Refill the just-freed FPGA bank immediately.  Metric and CSV
                # bookkeeping below then runs while the NIC transmits it.
                if next_send < len(samples):
                    (
                        frame,
                        prep_by_index[next_send],
                        gray_hash_by_index[next_send],
                    ) = prepared.pop(next_send).result()
                    send_starts[next_send], _ = send_frame(
                        sock,
                        target,
                        args.board_ip,
                        frame,
                        next_send + 1,
                        args.chunk,
                        args.delay,
                        args.timeout,
                        result_buffer,
                    )
                    if next_submit < len(samples):
                        prepared[next_submit] = executor.submit(
                            prepare_frame, samples[next_submit][0]
                        )
                        next_submit += 1
                    next_send += 1

                legacy_seen |= legacy
                probability = 1.0 / (
                    1.0 + math.exp(-max(-60.0, min(60.0, score * score_scale)))
                )
                if truth == 0 and prediction == 0:
                    tn += 1
                elif truth == 0 and prediction == 1:
                    fp += 1
                elif truth == 1 and prediction == 0:
                    fn += 1
                else:
                    tp += 1

                latencies.append(latency)
                preprocess_times.append(preprocess_elapsed)
                if hardware_cycles is not None:
                    inference_cycles.append(hardware_cycles)
                rows.append(
                    {
                        "index": result_index + 1,
                        "path": str(path),
                        "true_label": truth,
                        "pred_label": prediction,
                        "correct": int(truth == prediction),
                        "raw_score": score,
                        "weight_hash": (
                            f"0x{hardware_weight_hash:08X}"
                            if hardware_weight_hash is not None else ""
                        ),
                        "gray_hash": (
                            f"0x{hardware_gray_hash:08X}"
                            if hardware_gray_hash is not None else ""
                        ),
                        "expected_gray_hash": f"0x{expected_gray_hash:08X}",
                        "positive_probability": f"{probability:.9f}",
                        "preprocess_ms": f"{preprocess_elapsed * 1000:.3f}",
                        "udp_fpga_roundtrip_ms": f"{latency * 1000:.3f}",
                        "fpga_inference_cycles": (
                            hardware_cycles if hardware_cycles is not None else ""
                        ),
                        "fpga_inference_ms": (
                            f"{hardware_cycles * 1000.0 / ACCEL_CLOCK_HZ:.6f}"
                            if hardware_cycles is not None else ""
                        ),
                    }
                )
                if args.progress and (
                    (result_index + 1) % args.progress == 0
                    or result_index + 1 == len(samples)
                ):
                    correct = tn + tp
                    completed = result_index + 1
                    print(
                        f"[{completed:4d}/{len(samples)}] "
                        f"accuracy={correct/completed:.4%}, "
                        f"pipeline FPS={completed/(receive_time-pipeline_start):.3f}, "
                        f"last={path.parent.name}/{path.name} "
                        f"true={truth} pred={prediction}"
                    )
            pipeline_elapsed = last_receive - pipeline_start
        benchmark_elapsed = time.perf_counter() - benchmark_start

    args.csv.parent.mkdir(parents=True, exist_ok=True)
    with args.csv.open("w", newline="", encoding="utf-8-sig") as stream:
        writer = csv.DictWriter(stream, fieldnames=list(rows[0]))
        writer.writeheader()
        writer.writerows(rows)

    count = len(rows)
    accuracy = safe_ratio(tp + tn, count)
    precision = safe_ratio(tp, tp + fp)
    recall = safe_ratio(tp, tp + fn)
    specificity = safe_ratio(tn, tn + fp)
    f1 = safe_ratio(2 * precision * recall, precision + recall)
    balanced_accuracy = (recall + specificity) / 2
    latency_sum = sum(latencies)

    print("\n========== FPGA DATASET RESULTS ==========")
    print(f"Samples              : {count}")
    print(f"Confusion matrix     : TN={tn}, FP={fp}, FN={fn}, TP={tp}")
    print(f"Accuracy             : {accuracy:.6%}")
    print(f"Precision (Positive) : {precision:.6%}")
    print(f"Recall (Positive)    : {recall:.6%}")
    print(f"Specificity          : {specificity:.6%}")
    print(f"F1-score             : {f1:.6%}")
    print(f"Balanced accuracy    : {balanced_accuracy:.6%}")
    print(f"UDP+FPGA FPS         : {count/pipeline_elapsed:.6f}")
    print(f"End-to-end FPS       : {count/benchmark_elapsed:.6f}")
    print(f"Mean round-trip      : {latency_sum/count*1000:.3f} ms")
    print(f"P50 / P95 round-trip: {percentile(latencies, 0.50)*1000:.3f} / "
          f"{percentile(latencies, 0.95)*1000:.3f} ms")
    print(f"Mean preprocessing   : {sum(preprocess_times)/count*1000:.3f} ms")
    if inference_cycles:
        cycle_values = [float(value) for value in inference_cycles]
        mean_cycles = sum(cycle_values) / len(cycle_values)
        print(f"Pure FPGA inference  : {mean_cycles:.3f} cycles mean")
        print(
            f"Pure inference time  : {mean_cycles * 1000.0 / ACCEL_CLOCK_HZ:.6f} ms "
            f"@ {ACCEL_CLOCK_HZ / 1e6:.0f} MHz"
        )
        print(
            f"Pure inference P50/P95: "
            f"{percentile(cycle_values, 0.50) * 1000.0 / ACCEL_CLOCK_HZ:.6f} / "
            f"{percentile(cycle_values, 0.95) * 1000.0 / ACCEL_CLOCK_HZ:.6f} ms"
        )
        print(f"Pure core FPS        : {ACCEL_CLOCK_HZ / mean_cycles:.6f}")
    print(f"Per-image CSV        : {args.csv.resolve()}")
    if legacy_seen:
        print("warning: legacy shifted NET replies detected; burn the latest SOF")


if __name__ == "__main__":
    main()
