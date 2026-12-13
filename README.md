# DUAL S³

DUAL S³ 是一套 16×16 移位加法脉动阵列 RTL。当前单阵列以 FP16 激活和 FP4 E2M1 权重为输入，沿 K 维每 32 项选择激活码本和 FP16 scale。每组反量化为有符号 16 位定点，再用 24 位 CAcc 跨组累加，最终输出 FP16。

| 内容 | 入口 |
|---|---|
| 当前单阵列 FP16-scale/CAcc24 | [RTL 顶层](rtl/sixway_dual3/dual_s3_fp16_scale_e2e_top.sv)、[文件清单](rtl.f) |
| 单阵列 narrow/CAcc28 对照 | [RTL 顶层](rtl/sixway_dual3/sixway_dual_s3_e2e_top.sv)、[同约束 A/B](docs/measurements/single-tile-ab.md) |
| 共享激活多阵列 | [2×](experiments/shared-act-2x/README.md)、[8×](experiments/shared-act-8x/README.md) |
| 其他独立实验 | [GAcc K32](experiments/gacc-k32/README.md)、[FHT 旋转](experiments/fht/README.md)、[FP16 SIMD](experiments/simd-fp16/README.md) |
| 1.0 V SVT 离散时钟门控 | [面积、功耗与关键路径](docs/measurements/svt-clock-gating.md)、[复现流程](experiments/svt-clock-gating/README.md) |
| 架构图 | [FP16 scale/CAcc24](docs/figures/fp16-scale-cacc24.svg)、[历史数据通路](docs/figures/DUAL_S3_Microarchitecture.svg) |

本仓库把当前单阵列与各历史实验的冻结 RTL 一起保存。2×/8× 使用各自版本的 scale 和后端。FHT 与 SIMD 作为独立实验提供，当前单阵列顶层的编译入口见 `rtl.f`。

## 数值规则

| 阶段 | 候选实现 |
|---|---|
| PTM | 每行累加 40 位无符号 Q24 幅值，用 15 位 FP16 幅值比较选出最大值。第 32 个有效输入拍纳入统计快照。按 `(M_fix << 5) > τ × S` 选择 E2M1，相等时选 E1M2。 |
| 激活 scale | E1M2 用 `M/(7/4)`，E2M1 用 `M/6`。采用 FP16 就近舍入、正中取偶。全零组用 1，非零 scale 下溢为零时钳到最小正 FP16 次正规数。 |
| Quant | 直接比较缩放后的码本中点，正中选偶数码。中点计算使用窄整数与移位加法。 |
| DeQuant | K32 原始部分和的最低位权重为 2⁻³。乘 FP16 激活 scale 并施加列权重量化的二次幂 scale。对齐到本次规约的小数点位置后丢弃低位。负数按算术右移向负无穷取整，溢出饱和到 int16。 |
| CAcc | 16 位组结果符号扩展到 24 位相加。最大 K=4608，共 144 组。最后一组完成后转换成 FP16，仍用就近舍入、正中取偶。 |

## 顶层接口和时序

- `mode_threshold_i[2:0]` 是无符号阈值 0～7，每个 K32 组的首个有效输入拍采样。0 会使所有非零组选择 E2M1。
- `cacc_lsb_exp_i[7:0]` 是有符号指数。一次完整规约的 CAcc 最低位权重为 2 的该指数次幂，例如输入 `-8` 表示 2⁻⁸。首个 K32 组的配置对整次规约生效。真实层的指数需要用模型数据标定。
- `weight_scale_exp_i` 按列提供有符号二次幂指数，`final_kgroup_i` 标记规约的最终 K32 组。这两项在组的首个有效输入拍采样。
- DeQuant 的尾数乘法、对齐及截断、CAcc 加法分别有寄存级。每拍处理 8 个组结果，最后一批可与下一组接收重叠。最终组输出 32 批，每批 8 个 FP16 结果。
- 组结果由 PE 保持到下一组写入。后端读取前 31 批，只缓存最后 8 路，以便下一组更新时仍能处理旧组尾批。独立使用后端模块时，默认启用整包缓冲以支持单拍有效的输入。
- 144 组时若缺少最终组标志，后端置 `dequant_overflow_o` 并结束这次规约。诊断还覆盖早到的组包、截断损失和 int16 饱和。激活输入中的 NaN/Inf 沿用基线的最大有限幅值策略并置诊断位。

## 复现仿真

需要 Python 3.8+，以及 Verilator 5.x 或 Cadence irun；使用 Verilator 时还需要 C++20 工具链。两个命令任选其一。

```bash
bash run_sim.sh verilator
bash run_sim.sh irun
```

`model/generate_vectors.py` 生成对拍向量。三个测试分别覆盖数值运算、144 组累加最坏范围，以及整条数据通路。E2E 测试的第一块含 4,608 拍连续输入，第二块含 96 个带空拍的输入。测试比较激活模式、scale、量化码、PE 部分和、16 位组结果和最终 FP16。

## 同约束综合与时序

从仓库根目录运行。环境变量分别指向用户可访问的目标标准单元库和 64×64 SRAM 库。综合时钟为 0.9 ns，PrimeTime 分析时钟为 1.0 ns。

```bash
TARGET_LIB=/path/to/standard-cells.db \
SRAM_DB64=/path/to/sram-64x64.db \
bash run_dc_ab.sh
```

两版的面积、层级面积和 setup 报告写入 `reports/dual_s3_fp16_scale_ab_*`。已完成 Verilator、Cadence irun 和服务器上的 Design Compiler / PrimeTime A/B。测试与综合数据见[单阵列实测对比](docs/measurements/single-tile-ab.md)。

工艺库、学校环境配置和生成的映射网表由本地运行环境提供。仓库保留源码、复现脚本、输入向量和摘要。
