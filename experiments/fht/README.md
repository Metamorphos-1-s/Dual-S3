# FHT rotation prototype

This frozen FHT experiment contains the standalone rotation engine, FP16
interface, and reference PE integration. See the [original notes](README_zh.md)
for addressing and numeric details.

```bash
python3 run_checks.py
```

The historical local results are in `verification/local_20261103/`.
The main single-tile FP16-scale/CAcc24 top is a separate design.
