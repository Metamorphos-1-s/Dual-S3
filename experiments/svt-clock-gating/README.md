# 1.0 V SVT 离散时钟门控

本实验使用当前仓库的 FP16-scale/CAcc24 单阵列。测量口径、结果和门控前后的关键路径见[实测报告](../../docs/measurements/svt-clock-gating.md)。

## 复现实验

从仓库根目录运行。需要 Python 3.8+、Design Compiler、PrimeTime 和 Cadence irun。现有实测使用 Synopsys Q-2019.12-SP4。标准单元库和 64×64 SRAM 库由运行环境提供。

1. 用同一 SRAM 库准备 1.0 V、TT、25 °C 的 ULVT/SVT 网表。记录命令输出的 `REPORTS` 目录。

   ```bash
   experiment=experiments/svt-clock-gating
   python3 "$experiment/run_vt_compare.py" \
     --ulvt-db /path/to/ulvt.db \
     --svt-db /path/to/tcbn28hpcplusbwp7t30p140tt1v25c.db \
     --sram-db /path/to/sram-64x64.db
   ```

2. 在 1.0 V SVT 基线上跑功耗分析。记录输出的 `SVT_REPORTS` 目录。

   ```bash
   run=/path/to/REPORTS
   python3 "$experiment/run_svt.py" --run-dir "$run"
   ```

3. 用同一套库和 481 ns 活动窗口比较离散门控。门控最小候选宽度为 8 位，综合后会检查生成的门控实例和寄存器数量。

   ```bash
   base=/path/to/baseline/SVT_REPORTS/svt_result.json
   python3 "$experiment/run_svt.py" --run-dir "$run" --gate-clock --baseline "$base"
   ```

结果目录包含 `summary.md`、`svt_result.json`、`breakdown.csv`、`frontend_non_sram.csv` 和逐叶单元的 `leaf_ownership.tsv`。前端 CSV 统计 `u_frontend` 内的 Encoder 与缓冲和回放逻辑。两个原始 breakdown 口径继续使用 SA-only 和 Backend。门控版的 `mapping/pt_setup.rpt` 包含正裕量路径，并展开起点和终点的时钟边沿。

`--dc-shell`、`--pt-shell` 和 `--irun` 可指定工具路径。如果已有完整的 1.0 V 基线功耗报告，可以用 `--resume-power-dir` 离线汇总。它从先前的 `irun.log`、`pt_power.log`、`pt_power.rpt`、`leaf_power.tsv` 和 `sram_activity.tsv` 读取结果。对 0.9 V 或 0.8 V 的实验，需提供同电压的标准单元和 SRAM 库，并可用 `--search-root` 扩展搜索路径。

本次门控记录采用门级网表的布线前估算。正式采用前需要独立完成等价性、DFT 和实现后的时序检查。
