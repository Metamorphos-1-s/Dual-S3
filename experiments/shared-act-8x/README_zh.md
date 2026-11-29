# DUAL-S³ 8× 共享激活前端

八个 16×16 K32 tile，每个 tile 使用 15 位组内 GAcc 和原有 Dequant/CAcc。
共享 FP16 激活编码器输出经过中心寄存器，分到两套各覆盖四个 tile 的广播寄存器。
广播寄存器同步捕获 valid、组边界、两种 scale 和各 tile 对应的权重。
每个输入握手携带同一份激活和八路权重，按同一节拍运行。
激活 replay SRAM 共 8 个 64×64 宏，权重 replay 每 tile 2 个宏。
共 24 个宏，由两组 ping-pong bank 调度，权重和激活同地址访问。
每个 tile 产生 8 路 FP16 输出和独立的 valid、base、last 及诊断标志。
顶层按 tile 编号从低位到高位拼接各路，有效拍合计 64 个 FP16 结果。

## 仿真和功耗窗口

2,304 个有效输入拍，72 个 K32 组，23 批最终输出。第一轮用连续输入，
第二轮插入输入间隙。检查每个 tile 的权重、scale、组和及最终输出，
覆盖清除部分 SRAM bank 和未完成跨组累加。tile 0 采用原权重；其他 tile
的目标列 c 来自原始列 (5*c+3*tile) mod 16。黄金组和及输出按相同列置换。
每轮 47,104 个 FP16 对照，两轮 94,208 个。增加的广播级使两轮周期数从
2,415 / 3,069 变为 2,416 / 3,070。第一轮 4,718,592 逻辑 MAC 用于功耗归一化。

## 使用

`--prepare-only` 解包 RTL、测试向量与流程。 `--sim-only` 使用 irun 做 RTL 仿真。
默认跑匹配 28HPC+ 库的 DC（0.9 ns）、PT STA 和活动功耗（1.0 ns）。
用 `--cores` 设置 DC 核数，`--wall-seconds` 设置单阶段上限，
`--resume <REPORTS路径>` 复用成功的阶段。
最终 JSON 在 `DUAL_S3_SHARED_8X_BEGIN` 与 `DUAL_S3_SHARED_8X_END` 之间，
包含与 2× 共享版的完整顶层对比及 3.17 TOPS/W 功耗预算。
