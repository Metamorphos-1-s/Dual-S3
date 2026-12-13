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

## 前端时序与 PPA 候选

本分支从已实测的 FP16-scale/CAcc24 版本出发。8×8 和 16×16 的前端接口、K32 规则以及流水线级数保持一致。

| 改动 | 实现与预期作用 |
|---|---|
| 选择性门控 | `--exclude-max-stat-gating` 只将 `u_frontend/stat_max_bits_reg*` 排除出自动门控。原最差路径来自该组数据比较到门控锁存器，其余寄存器仍由原离散门控策略处理。 |
| PTM 幅值累加与阈值 | 40 位幅值的 K32 无符号和使用 45 位，每行运行值与组末快照合计减少两位。三个阈值项先做 carry-save 压缩，再经一个进位传播加法器，保留严格大于判断和相等时的模式。 |
| 输入暂存 | 两槽以读指针确定队首。槽满时并行弹出、写入仅写一个槽。清零时重置队首与占用状态，16×16 配置下每槽的 449 位载荷由占用状态屏蔽。 |

先在候选分支运行逐拍 A/B，覆盖 8×8 和 16×16、所有阈值、极值和 FP16 特殊值、下游停顿、满缓冲同时入队出队，以及满缓冲时的清零和复位。

```bash
bash experiments/svt-clock-gating/check_frontend.sh
bash run_sim.sh verilator
```

已通过 Verilator 的 8×8 和 16×16 逐拍对拍，以及 K=4608/K=96 端到端测试。K=256/K=96 的两版功耗工作负载都保持 481 ns 窗口，SRAM 半周期采样序列逐字节相同。对同一窗口内两槽载荷寄存器的 RTL 波形逐位计数，翻转次数从 33,076 降至 16,672（−49.59%）。该值仅覆盖两槽载荷的 Q 端翻转，门级功耗由 PrimeTime 复跑测定。

### 同库和同约束复跑

以下命令从候选仓库根目录运行。用已有的 VT 报告目录和 1.0 V 无门控功耗结果设置 `run` 与 `base`。原始 RTL 使用该报告所属工作目录。两次复跑分别量化门控范围调整和前端重构的增量。

```bash
script=experiments/svt-clock-gating/run_svt.py
run=/path/to/dual_s3_fp16_scale_vt_REPORTS
base=/path/to/nominal/svt_result.json
original_rtl="${run%/reports/*}"

python3 "$script" --run-dir "$run" --baseline "$base" \
  --gate-clock --exclude-max-stat-gating --rtl-root "$original_rtl" \
  --case-label "1.0 V + selective CG"

python3 "$script" --run-dir "$run" --baseline "$base" \
  --gate-clock --exclude-max-stat-gating --rtl-root "$PWD" \
  --case-label "1.0 V + selective CG + frontend opt"
```

用 `mapping/dc_clock_ungated.rpt` 核对被排除的寄存器，用 `mapping/pt_setup.rpt` 和 `pt_hold_pre_cts.rpt` 判断瓶颈是否转移。面积及已报告功耗对照 `frontend_non_sram.csv` 和 `summary.md`，同时记录全顶层与不含 SRAM 的前端口径。当前参考值为全局门控版 setup **+6.399 ps**，目标裕量 **+100 ps**。候选的布线前 STA、面积和功耗由复跑确定。
