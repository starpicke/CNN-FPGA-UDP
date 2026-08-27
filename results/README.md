# Benchmark results

This directory separates reproducible reference measurements from local runs:

- `reference/fpga_dataset_results_4000.csv`: historical 4,000-image board
  classification record used as the accuracy baseline. It predates the current
  packed-weight/spatial-parallel RTL.
- `reference/fpga_pure_inference_results_200.csv`: historical 200-image board
  cycle record for the previous `377,666-cycle / 3.776660-ms` core.
- `reference/current_rtl_simulation_summary.json`: current ModelSim and
  post-fit STA evidence. These values are predictions until the new SOF is
  measured on an FPGA board.
- `latest/`: default output directory for new `send_dataset.py` runs; ignored by
  Git so local tests do not modify reference evidence.

To write a named result elsewhere, pass `--csv <path>` to
`tools/send_dataset.py`.
