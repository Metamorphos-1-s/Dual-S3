# DUAL S³ 单阵列 SVT 离散时钟门控实测

比较同一 16×16 FP16-scale/CAcc24 单阵列的 1.0 V SVT 基线和离散门控映射。使用 TT、25 °C 库，综合周期 0.900 ns，PrimeTime 分析周期 1.000 ns，时钟不确定度 50 ps。功耗窗口为 481 ns，包含 K=256 和 K=96 两个任务，共 90,112 次逻辑 MAC。离散门控用锁存器和逻辑门实现，最小候选门控宽度为 8 位。

## 面积与能耗

| 范围 | 面积/PE 基线 | 面积/PE 门控 | 面积下降 | 基线 pJ/MAC | 门控 pJ/MAC | 已知能耗下降 |
|---|---:|---:|---:|---:|---:|---:|
| SA-only | 137.734 | 126.265 | 8.33% | 0.25390 | 0.15666 | 38.30% |
| Backend | 263.956 | 241.770 | 8.41% | 0.45602 | 0.22142 | 51.44% |
| Backend + front end | 383.814 | 355.123 | 7.48% | 0.57983 | 0.28108 | 51.52% |

面积单位为库面积单位除以 256 个物理 PE。三种统计范围均排除 SRAM 宏。SA-only 对应 `u_array`。Backend 增加反量化、跨组累加、输出和可识别的顶层接口逻辑。扩展后的 Backend 再加入 Encoder、输入暂存和回放控制。扩展范围门控前后各有 10 个前端单元缺少功耗数据，能耗汇总采用已报告的叶单元功耗。

Backend 的已知功耗从 85.432 mW 降到 41.482 mW，其中 Accumulator 贡献约 91.81% 的节省。加入前端后，扩展范围的已知功耗为 108.628 → 52.658 mW。前端单独为 23.196 → 11.176 mW。

- [原 SA-only 和 Backend breakdown](../figures/svt-clock-gating-breakdown.svg)
- [SA-only 与 Backend 加前端的 breakdown](../figures/svt-clock-gating-with-encoder-no-sram.svg)
- [实测分项 CSV](svt-clock-gating-breakdown.csv)

## 1 GHz 关键路径

| 映射 | 起点 → 终点 | 到达（ps） | 要求（ps） | Setup slack（ps） |
|---|---|---:|---:|---:|
| SVT 基线 | `u_dequant/base_index_reg_6_` → `u_dequant/product_q_reg_0__26_` | 838.302 | 938.305 | +100.003 |
| SVT 离散门控 | `u_frontend/stat_max_bits_reg_0__2_` → `u_frontend/clk_gate_stat_max_bits_reg_0_/latch` | 443.601 | 450.000 | +6.399 |

基线的关键路径从反量化索引出发，经过数据选择和尾数乘积计算，按上升沿到下一上升沿检查。门控后最差路径移到前端最大值统计。比较和更新条件驱动门控锁存器，PrimeTime 在这条路径上按 0 ps 上升沿到 500 ps 下降沿检查。减去 50 ps 不确定度后，要求到达时间为 450 ps，本路径的实际借时为 0 ps。门控版满足这次布线前 1 GHz setup 检查，距项目的 +100 ps 裕量目标还差 93.601 ps。

时序分析使用含 10 个 SRAM 宏的整顶层网表和理想时钟。此处记录各版的最差路径，门控版中原反量化路径的裕量未单独测列。实验未完成布局布线和物理签核。复现入口见[门控实验](../../experiments/svt-clock-gating/README.md)。
