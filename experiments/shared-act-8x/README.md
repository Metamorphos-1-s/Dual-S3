# 8× shared activation

Frozen 8-tile experiment, each tile using a 16×16 PE array. The original
source and vector bytes are verified at staging against `source_manifest.json`.
The checked-in launcher loads the tree and `vectors.zip` directly.

```bash
python3 run_ppa.py --prepare-only
python3 run_ppa.py --sim-only
# With the matching user-provided TARGET_LIB and SRAM_DB64:
python3 run_ppa.py
```

See [the original experiment notes](README_zh.md) for the shared front end and
measurement scope. This experiment uses its frozen scale/CAcc implementation.
See the [single-tile A/B results](../../docs/measurements/single-tile-ab.md)
for the later FP16-scale/CAcc24 design.
