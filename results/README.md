# Benchmark results

This directory separates reproducible reference measurements from local runs:

- `reference/fpga_dataset_results_4000.csv`: final 4,000-image FPGA
  classification record used by the documentation.
- `reference/fpga_pure_inference_results_200.csv`: 200-image hardware cycle
  measurement used to calculate the 3.776660 ms pure inference time.
- `latest/`: default output directory for new `send_dataset.py` runs; ignored by
  Git so local tests do not modify reference evidence.

To write a named result elsewhere, pass `--csv <path>` to
`tools/send_dataset.py`.
