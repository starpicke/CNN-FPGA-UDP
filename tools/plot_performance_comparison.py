#!/usr/bin/env python3
"""Generate the project's performance comparison figures with Matplotlib."""

from __future__ import annotations

import argparse
import json
from pathlib import Path

import matplotlib.pyplot as plt
import numpy as np
from matplotlib.ticker import FuncFormatter


COLORS = {
    "blue": "#3274A1",
    "orange": "#E1812C",
    "green": "#3A923A",
    "red": "#C03D3E",
    "purple": "#7A68A6",
    "gray": "#7F7F7F",
    "light": "#E8EEF4",
}


def configure_style() -> None:
    plt.rcParams.update(
        {
            "font.sans-serif": [
                "Microsoft YaHei",
                "SimHei",
                "Noto Sans CJK SC",
                "DejaVu Sans",
            ],
            "axes.unicode_minus": False,
            "figure.facecolor": "white",
            "axes.facecolor": "#FAFBFC",
            "axes.edgecolor": "#B8C2CC",
            "axes.titleweight": "bold",
            "axes.titlesize": 14,
            "axes.labelsize": 11,
            "xtick.labelsize": 10,
            "ytick.labelsize": 10,
            "legend.frameon": False,
            "grid.color": "#D9E0E7",
            "grid.alpha": 0.7,
            "savefig.facecolor": "white",
            "savefig.bbox": "tight",
        }
    )


def annotate_bars(ax, bars, fmt="{:.2f}", offset=3, fontsize=9) -> None:
    for bar in bars:
        value = bar.get_height()
        ax.annotate(
            fmt.format(value),
            (bar.get_x() + bar.get_width() / 2, value),
            xytext=(0, offset),
            textcoords="offset points",
            ha="center",
            va="bottom",
            fontsize=fontsize,
            fontweight="bold",
        )


def save(fig, output: Path, name: str) -> None:
    path = output / name
    fig.savefig(path, dpi=220)
    plt.close(fig)
    print(path)


def plot_platforms(data: dict, output: Path) -> None:
    platforms = data["platforms"]
    names = [item["name"] for item in platforms]
    colors = [COLORS["blue"], COLORS["green"], COLORS["orange"]]
    latency = [item["latency_ms"] for item in platforms]
    throughput = [item["throughput_fps"] for item in platforms]
    accuracy = [item["accuracy_percent"] for item in platforms]

    fig, axes = plt.subplots(1, 3, figsize=(15.8, 5.2), constrained_layout=True)
    fig.suptitle("CPU、GPU 与 FPGA 推理性能对比", fontsize=17, fontweight="bold")

    bars = axes[0].bar(names, latency, color=colors, width=0.66)
    axes[0].set_title("单帧延迟（越低越好）")
    axes[0].set_ylabel("延迟 / ms")
    axes[0].grid(axis="y")
    annotate_bars(axes[0], bars, "{:.3f}")

    bars = axes[1].bar(names, throughput, color=colors, width=0.66)
    axes[1].set_title("单帧核心处理能力（越高越好）")
    axes[1].set_ylabel("images/s")
    axes[1].set_yscale("log")
    axes[1].grid(axis="y", which="both")
    annotate_bars(axes[1], bars, "{:.1f}")

    bars = axes[2].bar(names, accuracy, color=colors, width=0.66)
    axes[2].set_title("固定测试集准确率")
    axes[2].set_ylabel("Accuracy / %")
    axes[2].set_ylim(99.40, 99.62)
    axes[2].grid(axis="y")
    annotate_bars(axes[2], bars, "{:.3f}")

    for ax in axes:
        ax.tick_params(axis="x", rotation=12)
    fig.text(
        0.5,
        -0.02,
        "口径说明：CPU/GPU为预处理张量驻留设备后的FP32模型内核；"
        "FPGA为当前RTL纯核心ModelSim+STA预测（尚无新版实板复测）。",
        ha="center",
        fontsize=9,
        color="#4F5B66",
    )
    save(fig, output, "01_cpu_gpu_fpga_comparison.png")


def plot_batch_scaling(data: dict, output: Path) -> None:
    scaling = data["batch_scaling"]
    devices = ["CPU", "GPU"]
    b1 = [scaling[d]["batch_1_fps"] for d in devices]
    b64 = [scaling[d]["batch_64_fps"] for d in devices]
    x = np.arange(len(devices))
    width = 0.34

    fig, ax = plt.subplots(figsize=(9.2, 5.6), constrained_layout=True)
    bars1 = ax.bar(x - width / 2, b1, width, label="batch=1", color=COLORS["blue"])
    bars2 = ax.bar(x + width / 2, b64, width, label="batch=64", color=COLORS["purple"])
    ax.set_title("CPU/GPU 批处理吞吐扩展")
    ax.set_ylabel("模型内核吞吐 / images/s（对数坐标）")
    ax.set_xticks(x, devices)
    ax.set_yscale("log")
    ax.grid(axis="y", which="both")
    ax.legend(loc="upper left")
    annotate_bars(ax, bars1, "{:.0f}")
    annotate_bars(ax, bars2, "{:.0f}")
    fig.text(
        0.5,
        -0.01,
        "LeNet规模很小：batch=1时GPU启动开销抵消并行优势；\n"
        "batch=64后GPU吞吐约为CPU的3.72倍。",
        ha="center",
        fontsize=9,
        color="#4F5B66",
    )
    save(fig, output, "02_cpu_gpu_batch_scaling.png")


def plot_qat_before_after(data: dict, output: Path) -> None:
    before = data["models"]["FP32_before_QAT"]
    after = data["models"]["QAT_after"]
    names = ["QAT前 FP32", "QAT后 INT8"]
    accuracy = [before["accuracy_percent"], after["accuracy_percent"]]
    sizes = [before["checkpoint_bytes"] / 1024, after["checkpoint_bytes"] / 1024]
    colors = [COLORS["blue"], COLORS["green"]]

    fig, axes = plt.subplots(1, 2, figsize=(11.6, 5.2), constrained_layout=True)
    fig.suptitle("QAT 前后模型对比", fontsize=17, fontweight="bold")
    bars = axes[0].bar(names, accuracy, color=colors, width=0.58)
    axes[0].set_ylabel("Accuracy / %")
    axes[0].set_ylim(99.45, 99.60)
    axes[0].set_title("固定4000张测试集准确率")
    axes[0].grid(axis="y")
    annotate_bars(axes[0], bars, "{:.3f}")

    bars = axes[1].bar(names, sizes, color=colors, width=0.58)
    axes[1].set_ylabel("Checkpoint size / KiB")
    axes[1].set_title("实际模型文件大小")
    axes[1].grid(axis="y")
    annotate_bars(axes[1], bars, "{:.1f}")
    reduction = (1 - sizes[1] / sizes[0]) * 100
    axes[1].text(
        0.5,
        0.88,
        f"文件缩小 {reduction:.1f}%",
        transform=axes[1].transAxes,
        ha="center",
        fontsize=12,
        fontweight="bold",
        color=COLORS["green"],
    )
    fig.text(
        0.5,
        -0.01,
        "QAT后准确率未下降；checkpoint格式不同，因此文件大小用于工程产物比较，不等同于纯参数理论大小。",
        ha="center",
        fontsize=9,
        color="#4F5B66",
    )
    save(fig, output, "03_before_after_qat.png")


def plot_qat_ptq(data: dict, output: Path) -> None:
    models = data["models"]
    metrics = [
        ("accuracy_percent", "Accuracy"),
        ("precision_percent", "Precision"),
        ("recall_percent", "Recall"),
        ("specificity_percent", "Specificity"),
        ("f1_percent", "F1"),
        ("balanced_accuracy_percent", "Balanced Acc"),
    ]
    labels = [label for _, label in metrics]
    qat = [models["QAT_after"][key] for key, _ in metrics]
    ptq = [models["PTQ"][key] for key, _ in metrics]
    x = np.arange(len(metrics))
    width = 0.36

    fig, ax = plt.subplots(figsize=(12.5, 5.8), constrained_layout=True)
    bars1 = ax.bar(x - width / 2, qat, width, label="QAT（15轮微调）", color=COLORS["green"])
    bars2 = ax.bar(x + width / 2, ptq, width, label="PTQ（512张校准）", color=COLORS["orange"], hatch="//")
    ax.set_title("QAT 与 PTQ 分类指标对比")
    ax.set_ylabel("指标 / %")
    ax.set_ylim(99.42, 99.64)
    ax.set_xticks(x, labels, rotation=10)
    ax.grid(axis="y")
    ax.legend(ncol=2, loc="upper center")
    annotate_bars(ax, bars1, "{:.3f}", fontsize=8)
    annotate_bars(ax, bars2, "{:.3f}", fontsize=8)
    fig.text(
        0.5,
        -0.01,
        "本测试集上两者指标相同；工程最终采用QAT，原因是其量化参数已在训练中适配，且QAT v2导出已完成FPGA位精确验证。",
        ha="center",
        fontsize=9,
        color="#4F5B66",
    )
    save(fig, output, "04_qat_vs_ptq.png")


def plot_fpga_metrics(data: dict, output: Path) -> None:
    final = data["fpga_final"]
    metrics = ["Accuracy", "Precision", "Recall", "Specificity", "F1", "Balanced Acc"]
    values = [
        final["accuracy_percent"],
        final["precision_percent"],
        final["recall_percent"],
        final["specificity_percent"],
        final["f1_percent"],
        final["balanced_accuracy_percent"],
    ]
    matrix = np.array([[final["tn"], final["fp"]], [final["fn"], final["tp"]]])

    fig, axes = plt.subplots(1, 2, figsize=(13.5, 5.5), constrained_layout=True)
    fig.suptitle("FPGA 最终分类效果（4000张）", fontsize=17, fontweight="bold")
    bars = axes[0].bar(metrics, values, color=[COLORS["green"], COLORS["blue"], COLORS["purple"], COLORS["orange"], COLORS["red"], COLORS["gray"]])
    axes[0].set_ylabel("指标 / %")
    axes[0].set_ylim(99.42, 99.60)
    axes[0].set_title("主要分类指标")
    axes[0].tick_params(axis="x", rotation=18)
    axes[0].grid(axis="y")
    annotate_bars(axes[0], bars, "{:.3f}", fontsize=8)

    image = axes[1].imshow(matrix, cmap="Blues", vmin=0, vmax=matrix.max())
    axes[1].set_title("Confusion Matrix")
    axes[1].set_xticks([0, 1], ["Pred Negative", "Pred Positive"])
    axes[1].set_yticks([0, 1], ["True Negative", "True Positive"])
    for (row, col), value in np.ndenumerate(matrix):
        axes[1].text(
            col,
            row,
            f"{value}",
            ha="center",
            va="center",
            fontsize=16,
            fontweight="bold",
            color="white" if value > matrix.max() * 0.55 else "#1C2833",
        )
    fig.colorbar(image, ax=axes[1], shrink=0.82, label="样本数")
    save(fig, output, "05_fpga_classification_metrics.png")


def plot_history(data: dict, output: Path) -> None:
    history = data["optimization_history"]
    stages = [item["stage"] for item in history]
    x = np.arange(len(stages))
    accuracy = [item["accuracy_percent"] for item in history]
    udp_fps = [item["udp_fpga_fps"] for item in history]
    e2e_fps = [item["end_to_end_fps"] for item in history]

    fig, ax1 = plt.subplots(figsize=(12.5, 6.2), constrained_layout=True)
    ax2 = ax1.twinx()
    bars = ax1.bar(x, accuracy, width=0.55, color=COLORS["blue"], alpha=0.80, label="Accuracy")
    line1 = ax2.plot(x, udp_fps, "o-", color=COLORS["orange"], linewidth=2.4, markersize=7, label="UDP+FPGA FPS")
    line2 = ax2.plot(x, e2e_fps, "s--", color=COLORS["green"], linewidth=2.1, markersize=6, label="End-to-end FPS")
    bars[-1].set_hatch("//")
    ax1.set_title("项目优化迭代：准确率与吞吐率")
    ax1.set_ylabel("Accuracy / %", color=COLORS["blue"])
    ax2.set_ylabel("Throughput / images/s")
    ax1.set_ylim(55, 103)
    ax2.set_ylim(0, 380)
    ax1.set_xticks(x, stages, rotation=12)
    ax1.grid(axis="y")
    annotate_bars(ax1, bars, "{:.2f}", fontsize=9)
    for index, value in enumerate(udp_fps):
        suffix = "*" if history[index]["estimated"] else ""
        ax2.annotate(f"{value:.1f}{suffix}", (x[index], value), xytext=(0, 8), textcoords="offset points", ha="center", fontsize=8, color=COLORS["orange"])
    handles = [bars] + line1 + line2
    labels = ["Accuracy", "UDP+FPGA FPS", "End-to-end FPS"]
    ax1.legend(handles, labels, loc="upper left", ncol=3)
    fig.text(
        0.5,
        -0.02,
        "* 本图仅保留旧版实板优化历史；不把当前826.0 FPS纯核心仿真预测冒充UDP实测。\n"
        "千兆早期虽快但准确率失真，不能作为有效最终方案。",
        ha="center",
        fontsize=9,
        color="#4F5B66",
    )
    save(fig, output, "06_optimization_history.png")


def plot_latency(data: dict, output: Path) -> None:
    final = data["fpga_final"]
    labels = ["PC预处理均值", "UDP+FPGA P50", "UDP+FPGA均值", "UDP+FPGA P95", "串行总延迟估算"]
    values = [
        final["mean_preprocess_ms"],
        final["p50_roundtrip_ms"],
        final["mean_roundtrip_ms"],
        final["p95_roundtrip_ms"],
        final["mean_preprocess_ms"] + final["mean_roundtrip_ms"],
    ]
    colors = [COLORS["purple"], COLORS["blue"], COLORS["blue"], COLORS["blue"], COLORS["gray"]]

    fig, ax = plt.subplots(figsize=(11.5, 5.7), constrained_layout=True)
    bars = ax.bar(labels, values, color=colors, width=0.62)
    bars[-1].set_hatch("//")
    ax.set_title("最终系统延迟指标")
    ax.set_ylabel("时间 / ms")
    ax.tick_params(axis="x", rotation=12)
    ax.grid(axis="y")
    annotate_bars(ax, bars, "{:.3f}")
    ax.text(
        0.99,
        0.95,
        "斜线柱为均值相加的串行估算；\n双帧流水会重叠预处理、传输和推理，不能用该值反推流水FPS。",
        transform=ax.transAxes,
        ha="right",
        va="top",
        fontsize=9,
        bbox={"boxstyle": "round,pad=0.4", "facecolor": "white", "alpha": 0.9},
    )
    save(fig, output, "07_system_latency_metrics.png")


def plot_resources(data: dict, output: Path) -> None:
    resources = data["fpga_resources"]
    items = resources["items"]
    names = [item["name_zh"] for item in items]
    percentages = [item["used"] * 100.0 / item["total"] for item in items]
    colors = [
        COLORS["red"] if value >= 90 else COLORS["orange"] if value >= 65 else COLORS["green"]
        for value in percentages
    ]

    fig, ax = plt.subplots(figsize=(11.5, 6.2), constrained_layout=True)
    y = np.arange(len(items))
    bars = ax.barh(y, percentages, color=colors, height=0.62)
    ax.set_title(f"FPGA 资源占用（{resources['device']}）")
    ax.set_xlabel("占用率 / %")
    ax.set_yticks(y, names)
    ax.set_xlim(0, 112)
    ax.invert_yaxis()
    ax.grid(axis="x")
    for bar, item, percentage in zip(bars, items, percentages):
        ax.text(
            min(percentage + 1.2, 103),
            bar.get_y() + bar.get_height() / 2,
            f"{percentage:.1f}%  ({item['used']:,}/{item['total']:,})",
            va="center",
            fontsize=9,
            fontweight="bold",
        )
    ax.text(
        0.99,
        0.02,
        f"来源：Quartus Fitter 成功编译报告，{resources['compile_date']}\n"
        "PLL 已全部使用；M9K占用96%，逻辑单元占用78%。",
        transform=ax.transAxes,
        ha="right",
        va="bottom",
        fontsize=9,
        color="#4F5B66",
    )
    save(fig, output, "08_fpga_resource_utilization.png")


def main() -> None:
    base = Path(__file__).resolve().parents[1]
    chart_root = base / "doc" / "performance_charts"
    default_output = chart_root / "zh_CN"
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--data", type=Path, default=chart_root / "benchmark_data.json")
    parser.add_argument("--output", type=Path, default=default_output)
    args = parser.parse_args()

    args.output.mkdir(parents=True, exist_ok=True)
    data = json.loads(args.data.read_text(encoding="utf-8"))
    configure_style()
    plot_platforms(data, args.output)
    plot_batch_scaling(data, args.output)
    plot_qat_before_after(data, args.output)
    plot_qat_ptq(data, args.output)
    plot_fpga_metrics(data, args.output)
    plot_history(data, args.output)
    plot_latency(data, args.output)
    plot_resources(data, args.output)


if __name__ == "__main__":
    main()
