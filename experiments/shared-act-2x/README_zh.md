# DUAL-S³ 双阵列共享激活前端

顶层 `dual_s3_shared_act_2x_top` 使用两个 16×16、K32、GAcc 15 位 tile。
一份 FP16 激活进入双码本 Encoder，量化后的激活 code、mode、scale 和组边界在
已有 FP16/阵列流水边界寄存后同时送往两个阵列。
每个阵列使用自己的 16 列 FP4 权重、权重 scale、Decoder、Dequant、32 位 CAcc。
复用上一轮 `narrow` 的 PE 小组累加 datapath，给 Dequant 的接口是 16 位。

每次输入 handshake 同时提交 A、W0、W1，共用 K32 组边界及 final_kgroup。
一个 384 位 replay bank 包含 4 个 64-bit 激活 SRAM 字和每个 tile 各 1 个权重字。
两个 bank 分别 fill / replay，共 8 个 A 宏 + 2 个 W0 宏 + 2 个 W1 宏。
两个 W 流读写地址及使能与对应 A bank 同步；端口不支持 tile 独立停顿。
输出每个 tile 每有效拍 8 个 FP16 结果，base 是该 tile 本地行优先索引。
高切片对应 tile 1。该顶层的 PPA 边界是 FP16 replay 输入至 FP16 输出。

## 测试

tile 0 使用已冻结单阵列向量。tile 1 的权重和权重 scale 来自同一列置换
`src_col=(5*dst_col+3)%16`。组结果和输出 golden 按同样方式逐行置换；
测试单独检查两路输出，包含 replay 对齐、清除中止、输入间隙和持续输入。
本地行为 SRAM 仿真通过两轮，各 72 个 K32 组，每轮两路共 11,776 个 FP16 值，
周期 2,415 及 3,069。首轮 1,179,648 个逻辑 MAC 用于服务器功耗窗口。

## 运行

`--prepare-only` 解包 RTL、向量和 Tcl。 `--sim-only` 只跑 Cadence RTL。
默认跑 DC 综合（0.9 ns）、PrimeTime 时序与活动功耗（1.0 ns）。
设置 `--cores 4` 控制 DC 并行核数。目标标准单元和 SRAM DB 与单阵列
`narrow` 相同。用 `--resume <REPORTS路径>` 复用通过校验的 DC、STA 或功耗阶段。
结果 JSON 在日志 `DUAL_S3_SHARED_2X_BEGIN` 和 `DUAL_S3_SHARED_2X_END` 之间。
