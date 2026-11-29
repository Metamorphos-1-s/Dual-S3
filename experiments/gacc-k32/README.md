# DUAL S³ K32 GAcc A/B 实验

在冻结的 DUAL S³ 16×16 FP16 路径上分别启用分段累加和 15 位本地累加器。默认两个开关均关闭。上游原始代码来自六架构预检包 v3，解包数据 SHA-256 为 `6fd5dc65300de8dac34390379dcf18c238f39b7ffac9f8c27b32d8df6f335c13`。

| 版本 | S3_GACC_SPLIT | S3_GACC_NARROW |
|---|---:|---:|
| orig | 0 | 0 |
| split | 1 | 0 |
| narrow | 0 | 1 |
| both | 1 | 1 |

分段版让低 9 位执行加减，高位依据进位或借位更新。窄位版仅在 RowTriple、K32 和 16 位外部接口同时满足时允许开启。最大单项内部幅值为 288，32 项同号的绝对值上限为 9,216。15 位本地部分和和组结果在 PE 输出前符号扩展到原 16 位。组结束控制、CAcc 和 FP16 路径沿用原 RTL。

## 结果

16×16 实际阵列 RTL，ABC `cmos` 通用门集合。逻辑层数统计输入或寄存器输出到寄存器输入或模块输出的最长组合路径。组合门不含寄存器和模块层级元数据。

| 版本 | 组合门数 | 寄存器位数 | 最长逻辑层数 |
|---|---:|---:|---:|
| 冻结原版 | 46,989 | 8,198 | 29 |
| orig（补丁开关均关闭） | 47,027 | 8,198 | 29 |
| split | 42,371 | 8,198 | 32 |
| narrow | 44,744 | 7,686 | 28 |
| both | 42,839 | 7,686 | 30 |

冻结原版和补丁默认版相差 38 个通用组合门，寄存器位数和层数相同。单 PE 和全阵列的原语明细见 `evidence/synth_summary.json`。这些结果用于筛选候选。目标库面积、时序裕量和功耗仍待 DC/PrimeTime 同条件测量。

- 四个版本分别通过两轮 FP16 E2E 仿真。每轮各 72 个 K32 数据包、23 个输出 tile、5,888 个 FP16 对照值，周期分别为 2,415 和 3,069。
- 四个版本一起通过 K32 边界测试，共 10 个完成组、10,240 个组结果。覆盖 +9,216、−9,216、空拍、混合码型、末拍 clear 和组中 reset。
- 分段更新在 15 和 16 位上各通过实际累加 RTL 的时序归纳等价检查。K32 前缀幅值范围及符号扩展单独通过 SAT 检查。
- FP16 E2E 使用行为 SRAM 模型。

## 复现

快照包含可编译 RTL、测试代码和冻结输入向量。需要 Python 3.10+、Verilator 5.x 和 C++20 编译器、带 ABC 的 Yosys。本次使用 Verilator 5.38 与 YoWASP Yosys 0.70。

```bash
python3 -u run_checks.py --verilator verilator --yosys yosys
python3 -u run_synth.py --yosys yosys --jobs 3
```

可加 `--check formal` 或 `--check sim`。用本次所用的 PyPI Verilator 5.38 构建时可加 `--pip-verilator-workaround`。如有与原始 SHA 一致的独立源目录，综合时加 `--baseline-root /path/to/frozen-source` 以复现冻结原版统计。

在工程里验证补丁时，先用独立工作副本。在匹配源码根目录执行以下检查后应用。

```bash
sha256sum -c /path/to/original_files.sha256
git apply --check /path/to/gacc_k32_ab.patch
git apply /path/to/gacc_k32_ab.patch
```

补丁覆盖五个 RTL 文件。开关可以在 `sixway_dual_s3_e2e_top` 或 `mixshift_array16x16_flat_c16_row_triple_top` 的实例上选择。补丁与 `rtl_snapshot` 提供两种使用方式，快照中的 RTL 已应用补丁。
