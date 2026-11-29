# DUAL-S³ FP16 SIMD

首版 SIMD 接收 16×16 阵列经过 CAcc 转换后的 FP16 结果。默认 8 lane，每拍处理一组 128 位数据，每个 lane 独立计算，同一拍的 8 个 lane 共用操作码。

| `op_i` | 操作 | 应用 |
|---|---|---|
| `00` | 直通 (Y=A) | 直接写回阵列结果 |
| `01` | 加法 (Y=A+B) | 残差相加 |
| `10` | 减法 (Y=A-B) | 逐元素差值 |
| `11` | 乘法 (Y=A\times B) | 逐元素乘法 |

算术采用 binary16，舍入方式为最近值、相等时取偶数。算术 NaN 输出统一为 `0x7e00`。直通保留输入原始 16 位。流水级依次为解包与对齐、加减或 11×11 尾数乘法、前导位检测、舍入与打包。每级随 valid 更新，连续输入时每拍接受一组。输出数据和元数据在 valid 有效时使用。

## 接入现有 CAcc

- `dual_s3_fp16_simd` 用于 A、B 已经对齐的流。若在上升沿 (n) 接收输入，结果在 (n+3) 上升沿后有效。
- `dual_s3_simd_epilogue` 对接现有 CAcc 无反压输出，同时发出 `rhs_read_o` 和 `rhs_base_index_o`。RHS Buffer 在该上升沿采地址，下一个上升沿前给出对应的 128 位 FP16 数据。适配器增加一级对齐寄存，若在上升沿 (n) 接收 CAcc 数据，结果在 (n+4) 上升沿后有效。
- 默认 `rhs_base_index_o` 是 8 位元素索引，32 拍依次为 0、8、…、248。对一块 32×128 位的本地 RHS Buffer，字地址可取 `rhs_base_index_o[7:3]`。在阵列结果抵达前把本 tile 的 B 写入缓冲。直通期间关闭 RHS 读使能。
- 结果的 `base_index`、`last` 和 `final_kgroup` 与数据一起延迟。第 (i) 路位于 `[16*i +: 16]`。接收侧按每拍 128 位提供写入带宽，输出写回可由系统控制选择 Output Buffer 或后续 Activation Buffer。
- 若两个阵列都保持现有的每拍 8 路结果峰值，两套 8-lane SIMD 可各自接收一套 CAcc，或者系统提供等效 16-lane 吞吐。每套 8-lane 实例的接口独立。

RTL 包含算术核心和 RHS 读口适配器。RHS 存储宏、写回目的地选择和跨 tile 调度由系统顶层提供。

## 运行验证

解压后运行以下命令。脚本会使用可用的 Icarus Verilog、Verilator 或 irun。

```bash
cd experiments/simd-fp16
bash run_sim.sh
```

传入包含原工程 `pow2_cacc_dequant_stream.sv` 的目录，可同时运行 CAcc 联调。

```bash
bash run_sim.sh ../../rtl/postprocess
```

本次 Verilator 验证中，独立算术核心和同步 RHS 适配器各通过 25,580 个输入拍，共核对每条路径的 204,640 个 lane 结果。测试覆盖舍入、特殊值、连续 valid、气泡、clear 和元数据。使用现有 CAcc RTL 的 ADD 联调通过两个连续 16×16 输出块，共 64 拍、512 个 FP16 结果。

以上为 RTL 仿真结果。1 GHz 时序、面积和功耗待用项目工艺库综合与 STA 验证。
