# Host tools

| Script | Purpose |
|---|---|
| `send_image.py` | Upload weights, send one image, and decode the FPGA result |
| `send_dataset.py` | Run a labeled dataset and calculate accuracy, latency, FPS, and hardware cycles |
| `lenet_deploy.py` | Pack the QAT v2 deployment image and provide bit-exact reference helpers |
| `plot_performance_comparison.py` | Generate Simplified Chinese figures in `doc/performance_charts/zh_CN/` |
| `plot_performance_comparison_english.py` | Generate English figures in `doc/performance_charts/en_US/` |

New dataset runs write to `results/latest/fpga_dataset_results.csv` by default.
That directory is ignored by Git. Final reference measurements live in
`results/reference/`.
