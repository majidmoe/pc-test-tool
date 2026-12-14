# PC Test Tool

One click, one report: a health check for a **used Windows PC before you buy it**.

It stress-tests the CPU and graphics card, checks graphics memory for errors, reads drive health and Windows crash history, looks for overclocks and swapped parts, and writes a plain-language HTML report: red / amber / green, with the measured value, the expected value and what it means for every row.

It also tells you when **the test itself can't be trusted** (on battery, power-saving mode, monitor plugged into the motherboard, background apps, GPU not fully loaded), so a bad setup isn't blamed on the PC.

## What it checks

| Area | How |
|---|---|
| CPU score and cooling | Cinebench R23 run, then a 10-minute loop; temperature, power, time at the thermal limit, score drop as it heats up |
| Graphics card | FurMark 2 alongside the CPU load: temperature, hot spot and gap, memory junction, power, throttle reasons (thermal / power brake), PCIe link, 16-pin connector voltage, artifact scanner |
| Graphics memory (VRAM) | memtest_vulkan on the hot card |
| Drives | CrystalDiskInfo: health %, power-on hours, data written, media errors, reallocated/pending sectors |
| Stability history | 60 days of WHEA hardware errors, blue screens, sudden power loss, driver resets, GPU hangs; WHEA counter during the test |
| Overclock / tampering | GPU power limit vs default, clocks above stock, CPU boost/PBO, RAM profile, tuning apps running, SMT off |
| Advertised hardware | VRAM amount, card maker read from the card's PCI ID, board, drive models, RAM sticks |
| You | Three yes/no questions at the end (visual glitches, noise/smell, freezes) |

Sensors are read live from HWiNFO's shared memory and `nvidia-smi` every 1-2 seconds; a temperature chart of the whole run is included.

## Use it

1. On your own PC, run setup once (downloads the test programs into `tools\`; every download is hash-checked):
   ```
   powershell -ExecutionPolicy Bypass -File setup.ps1
   ```
2. Copy the whole folder to a USB stick (about 1 GB).
3. On the PC you are checking: close everything, plug the monitor into the graphics card, double-click **`RUN PC TEST.cmd`**, click **Yes** on the Administrator prompt.
4. Choose **1** (Full, about 25 min) or **2** (Quick, about 7 min). Don't touch the PC while it runs.
5. The report opens in the browser and is saved with all raw logs in `Results\<date>_<PC name>\`.

## Expected numbers

`profiles.json` holds expected ranges per CPU + GPU pair, plus what the listing claims (board, card maker, drive models). A PC with no matching profile still gets every error and limit check, just without score ranges. Put your own profiles in `profiles.local.json` (gitignored); it takes priority.

## Requirements

Windows 10/11, Windows PowerShell 5.1, an NVIDIA graphics card for the full GPU checks (others get the error checks only), `winget` for setup.

## Third-party programs

Not included in this repo. `setup.ps1` downloads them from their official sources; each keeps its own licence:

- [HWiNFO](https://www.hwinfo.com/) (REALiX, freeware)
- [CrystalDiskInfo](https://crystalmark.info/) (hiyohiyo, MIT)
- [Cinebench R23](https://www.maxon.net/cinebench) (Maxon, freeware)
- [FurMark 2](https://www.geeks3d.com/furmark/) (Geeks3D, freeware)
- [memtest_vulkan](https://github.com/GpuZelenograd/memtest_vulkan) (GpuZelenograd, zlib)

## Licence

MIT for the code in this repo (see `LICENSE`). Stress tests push hardware to its limits; use at your own risk and with the owner's permission.
