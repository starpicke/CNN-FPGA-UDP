# Quartus project

Open `eth_sdram_lcd.qpf` with Quartus Prime Standard 18.0. The associated QSF
targets `EP4CE10F17C8`, contains the board pin assignments, and references RTL
from `../rtl/`.

Tracked files in this directory are limited to:

- the QPF, QSF, and SDC project sources;
- the generated IP definitions required by the active design.

Quartus databases, incremental compilations, GUI state, and `output_files/` are
reproducible build products and are ignored by Git.

```powershell
quartus_sh --flow compile prj\eth_sdram_lcd
```
