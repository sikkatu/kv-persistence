# 更新日志

kv-persistence 的所有重要变更，最新的在前。此处仅保留最近 3 轮
（用户要求）——完整修复历史见 `main` 分支的 git 日志。

语言版本: [English](CHANGELOG.md) | [Русский](CHANGELOG.ru.md) | **中文**

## 未发布

运行时：固定 vLLM 镜像（`@sha256:167ccd86…`）+ **自定义 LMCache 构建**
（基线 `0.5.7.dev428` = `03ee5b82418b6bd44e424cdd46932d9346f43eb2`，
针对上游 PR #4136 与 #5972 的下游补丁，见 `docs/lmcache-build.zh.md`）；
原先固定的 **LMCache 0.5.6** 已被此自定义构建取代。
`requirements-lmcache.txt` 现在指向派生镜像。
### 第 34.2 轮（D/C 答案按 logprob 距离与实测噪声底比较；带 cache_salt 的冷对照；不重复的提示词）
**硬件运行 3（2026 年 12 月 6 日，kv ff1875f + 34.1 的临时绕过）：** C PASS
（120/120 次提前 abort，28 次磁盘读取，系列之后的答案与预热答案一致）。D 在
三个提示词上全部 FAIL——这是误判：T0（冷）与 T1（前缀缓存，无磁盘）彼此已在
第 7/23/10 个 token 分叉；提示词 3 上走磁盘的 T2 与 T1 的 64 个 token 完全
相同；所有答案都通顺。贪心答案是一串 argmax 选择；不同 prefill 路径（或专家
路由翻转）带来的 bf16 噪声会在第一个近似平局处改变选择，之后便再无一致。分叉
的位置说明不了什么——分叉的大小才有意义。旧窗口（「32 个 token 内第一个不同
token」）把引擎噪声判为损坏，却把保持相同 argmax 的损坏答案判为「相同」。
* **`scripts/kvp_judge.py`（新增）**：P(X,Y) = max(drift, flip)，单位为 nat。
  drift = 第一个分叉之前的每个位置上，两次运行 top-5 中共有 token 的 logprob
  的最大变化（两次运行都低于 -6 nat 的 token 被跳过：bf16 尾部噪声；只出现在
  一个列表中的 token 以另一次运行的第 5 个 logprob 为界，因此从尾部跳到头部的
  token 会被计入；同一列表中两个 token id 共用的文本不做匹配）；flip =
  分叉处两个被选 token 之间 logit 差距移动了多少（若某 token 不在对方 top-5
  中，该值为下界，打印为 `P>=`）。噪声底 N = 所有提示词的参考运行之间最大的
  P；Q = 被测答案与参考之间最小的 P。Q <= max(1.0, 2N) 为 PASS，Q >
  max(4.0, 4N) 为 FAIL，介于两者为 WARN（rc 0，供复查）；N > 4.0（引擎自身
  分歧过大）、缺少 logprobs 且答案不同、所有答案为空或缺少被测答案时为
  INCONCLUSIVE。仅在不同长度处「停止」的答案永远不是 PASS（WARN）。没有
  logprobs 时，同一提示词的所有答案用同一种单位比较（只有全部都有 token 时用
  token，否则用 reasoning + text 的词）。
* **参考**：D 将 T2（磁盘）与重启前的 T0（冷）、T1（前缀缓存）以及新增的
  **T3** 比较：T3 是重启后同一提示词、带本次运行唯一 `cache_salt` 的请求——
  vLLM 与 LMCache 都把它混入键中，因此 T3 是重启后引擎上必然的冷计算，是最
  干净的对照（T2 与 T3 只在前缀 KV 的来源上不同）。C 将系列之后的答案与预热
  答案以及一个加盐的冷对照比较。加盐对照若仍报告 `cached_tokens` > 0 则被排除
  （附说明）。T2 报告 `cached_tokens=0` 时 D 为 INCONCLUSIVE（引擎什么都没
  恢复）。
* **请求**：每个带 logprobs 的请求都要求 `top_logprobs=5`（原为 1）；答案文件
  保存被选 token 的 logprob、top-5 列表和 `finish_reason`；缺少 logprob 的
  响应按「无 logprobs」处理。
* **提示词**：正文不再是一句话重复数百次（chunk 完全相同时，从磁盘恢复的
  错位/过期/放错的 chunk 几乎不改变任何东西）。每行都不同，访问码位于第一个
  chunk，问题正是问它，因此答案依赖于恢复区域深处的 KV。生成器从不超过目标
  字符数（小于一个 chunk 的校准探针保持小于一个 chunk）。
* **预热门**：已存 chunk 的累计从校准探针之前开始，因此探针的 chunk 现在也
  计入期望最小值——以前它们会填充累计，使缺少同样数量 chunk 的预热仍然通过。
* **报告**：「comparison」一行解释 P/N/Q 与阈值；C 与 D 各有一张表（参考对 =
  噪声、被测答案对每个参考、Q、判定）以及 `JUDGE verdict=... noise=...
  pass_limit=... fail_limit=...` 一行；`k=N` 是第一个分叉，`no fork` 表示
  token 自始至终相同。`PR_CHECKS_JUDGE_PASS_ABS` / `PR_CHECKS_JUDGE_FAIL_ABS`
  覆盖 1.0 / 4.0 nat 阈值，并将运行标记为 TEST MODE。
* 测试：`tests/unit/test_r342_judge.py`（28 个测试）；桩参数 `tie_at`、
  `fork_phases`、`flatten_phase`、`soften_phase`、`lp_jitter`、
  `salt_hits_cache`、`t2_cached_zero`，以及 vLLM 格式的 top-5 logprobs。七个
  断言位置窗口的旧测试按新语义改写（位置 50 的近似平局分叉为 PASS，位置 50 的
  高置信替换为 FAIL，无 logprobs 且答案改变为 INCONCLUSIVE，绝不 PASS）。变异体
  J1-J11、S1-S11 全部 RED。
* **校准说明**：1.0 / 4.0 阈值与 -6 nat 截断是初始值。下一次硬件报告会打印 N
  和每一对的数值；若引擎自身噪声接近阈值，请据此调整。

### 第 34.1 轮（r34 首次硬件运行：set -u 下的重启、L2 失败证据、L1 分配失败的判定、KVP_* 别名冲突、本地化漂移）
**硬件运行（2026 年 12 月 6 日，kv ff1875f）：** r34 顺利通过预热（模型名来自
`/v1/models`，找到 `sliding_window 128`，每 token 2.29 个字符，存入 1512 个
chunk），随后暴露出五个缺陷——都不在 PR 中。
* **`set -u` 下的重启**：`restart-lib.sh` 使用
  `${KVP_LIVE_DIR:-${KVP_ROOT}/live}`，而 `KVP_ROOT` 在项目中从未定义——
  `test-pr-checks.sh` 在缓存重启之后、引擎启动之前以
  `KVP_ROOT: unbound variable` 退出（引擎停在关闭状态）。现在 live 目录为
  `${KVP_LIVE_DIR:-<scripts>/../live}`；`test-pr-checks.sh` 在重启前导出
  `KVP_LIVE_DIR`；跳过 IPC 的提示不再展开裸 `$KVP_SKIP_IPC_TEST`。测试框架总是
  设置 `KVP_LIVE_DIR`，因此没有任何测试走到这一行（自 r32 起潜伏）。
* **L2 失败证据**：预热门把扫描器输出丢进 `/dev/null`，不给出原因。现在块保存在
  `$OUTDIR/l2-failures-<mark>.txt`，另有摘要（`.summary.txt`：失败任务数、L1
  分配失败数、最先的原因行）并在消息中引用。原因在扫描器起始行的前一行记录，
  因此摘要单独检索它。
* **L1 分配失败属于基础设施**：硬件上的写入失败链为
  `Failed to batched allocate ... no enough memory` -> `Serde wrapper: temp
  alloc failed` -> `Store task N ... failed`（zstd serde 的临时缓冲区来自占用
  0.86、低于 0.9 淘汰水位、已碎片化的 L1）。此类失败使预热 INCONCLUSIVE 并给出
  修复提示，使 C/D 为 INCONCLUSIVE（既非 PASS 也非 FAIL），注明
  「not attributed to #4136/#5972」；其它写入失败仍为 FAIL。
* **KVP_* 别名冲突可见**：第 28 轮之前复制的 `cache.env.local` 仍带有
  `KVP_EVICT_TRIGGER_WATERMARK=0.9`，静默覆盖了 `lmcache-server.env.local` 中的
  `LMCACHE_EVICTION_TRIGGER_WATERMARK=0.75`。`_kvp_load_env` 现在打印
  `CONFIG WARNING: <KVP>=<v> OVERRIDES <LMCACHE>=<v> set in a .local file
  (effective: ...)`；覆盖随附默认值仍保持静默；优先级不变。
* **本地化漂移**：`configs/generic/cache.env.ru`/`.zh` 中有 7 个（zh：8 个）
  `KVP_*` 别名处于启用状态，而英文基准中它们被注释（淘汰、主机、端口、L1 大小、
  chunk 大小，zh 还有 `KVP_CACHE_BYPASS`）；把 `.ru` 复制为 `.local` 会静默覆盖
  `LMCACHE_*` 设置。已同步；新的对等测试同时比较启用/注释状态。
* 测试：`tests/unit/test_r341_regression.py`（12 个）；桩新增 `inject_log`
  （按阶段写入原样的 LMCache 日志行，含 `@post_restart`）。变异体 M1-M10 全部
  RED（M1 复现硬件上的 `KVP_ROOT: unbound variable`）。
* **运维提示**：检查 `configs/generic/cache.env.local` 中是否有启用的
  `KVP_EVICT_*`、`KVP_LMCACHE_*`、`KVP_L1_SIZE_GB`、`KVP_CHUNK_SIZE` 行——它们会
  覆盖对应的 `LMCACHE_*`。L1 分配失败本身此处未修复（临时措施：降低水位；
  淘汰后重试的 LMCache 补丁另起一轮）。

### 第 34 轮（请求错误可见、vLLM 请求契约、C 前后对等、按 T2 的磁盘证据、reasoning 比较、模型名、提示词尺寸、预热门、滑动窗口、未发送 abort、C 内部失败不中断、诚实报告）
**评审（2026 年 12 月 2 日，kv 24ff1de / recipes 273506d）：** 检查在第一个请求即失败：
`chat()` 总是发送 `top_logprobs:1`（即使与 `logprobs:false` 一起），固定版本 vLLM
（`nightly-8e2beaa3`）对该组合返回 HTTP 400。失败不可见（`2>/dev/null` 吞掉
traceback），提示语 "is the engine healthy?" 误导方向。在现实的桩程序上 R1–R12
全部在修复前复现。
* **R1（阻塞项 — 请求契约）**：`logprobs`/`top_logprobs` 只能成对出现，且仅在
  `lp=true` 时发送。模型名来自 `/v1/models`（R6）：给定的 `SERVED_MODEL_NAME`
  必须在 id 列表中，否则必须恰好一个 id — 不再硬编码 `mimo-pro` 默认值
  （改名部署的 404 不再被吞掉）。
* **R2（阻塞项 — 错误可见）**：`chat()` 错误既写入 `<out>.err`，也以
  `chat[<phase>]: HTTP <code> <reason>: <正文前 600 字符>` 打印到 stderr
  （绝不打印请求头 — 密钥在那里）。每个 `chat` 后的 `|| INCONC`/`|| PA`
  都附加 `$(chat_err ...)`。
* **R3（C 前后对等）**：后测请求与预热 "前" 使用相同的 `max_tokens 64` +
  `logprobs`，并用 D 的 token 窗口比较（`d_compare`，前 32 token 内分歧为
  FAIL）。旧的 64-vs-16 字符串比较必产生误报 FAIL；启用
  `--reasoning-parser mimo` 时两侧 `content` 都可能为空 — 必产生误报 PASS。
  保留 `the plain answer CHANGED` 短语以兼容旧测试。
* **R4（按 T2 的磁盘证据）**：`D_MARK` 在 D 循环前取得，每个 T2 前取 `_m`
  标记；每个 T2 必须显示自己的 `L2 prefetch load completed` 事件（轮询
  `PR_CHECKS_READ_WAIT` 秒）。提示词 i 零读取 -> D INCONCLUSIVE 并给出数字。
  旧的 `D_MARK=$M0` 把 C 的读取算成 D 的（误报 PASS）。
* **R5（reasoning 比较）**：比较文本 = `reasoning + content`（r34 引擎运行
  `--reasoning-parser mimo`；64 token 内 `content` 常为空）。两侧答案都为空
  -> `nothing to compare (empty answers, no logprobs) | INCONCLUSIVE`，绝不
  输出 "identical"。
* **R6（模型名）**：来自 `/v1/models`（见 R1）；名字错误时列出可用 id 并以
  码 1 退出。
* **R7（提示词尺寸）**：以字符为单位按浮点字符/token 速率定尺寸（`CPT_M`
  为千分之一单位，不做整数截断）；统一的 `size_prompt` 对 C 和 D 较验真实
  `usage.prompt_tokens`，不足时按实测速率仅重建一次。旧公式在 1024 目标下
  首次尝试只产出约 825 token。C 前缀 token 数（`C_PTS`）进入门限与报告。
* **R8（预热门 = 已存 chunk 数）**：门限汇总预热标记后 `L2 store completed`
  行的 `N succeeded` 计数，要求不低于最终 C/D 提示词的
  `sum floor((pt_i-1)/LMC_CHUNK)`（probe 与不足额尝试不计入 — 亚 chunk 的
  probe 根本不写入）。旧的按事件计数全靠 R7 多余的尝试才通过。
* **R9（D token 目标）**：`max(2 x sliding_window, 4 x chunk)`，模型
  `config.json` 经共享 `_kvp_resolve_model_dir` 解析（旧 `find live/ configs/`
  从不找到 HF 配置 — `sliding_window` 失效）。支持 `sliding_window_size`
  与 `text_config` 字段。
* **R10（未发送的 abort 不算 early）**：`sent=0` 直到整个请求进入 socket；
  `early=1` 仅当 `got<=0 且 sent`。新增 `PR_CHECKS_ABORT_MIN_MS`（默认 20），
  ABRT 行加入 `sent=`，报告加入 `aborts never sent`。
* **R11（场景内部失败不中断）**：`c-after` 失败 -> C FAIL 并附 `chat_err`
  原因；T2 失败 -> D FAIL + `continue`。旧代码两者都走 `PA`（码 1、无报告、
  无场景 D）。
* **R12（报告）**：新增 `served model:`、`calibration:`、`L2 chunks stored in
  the warm-up:`、`undersized rebuilds`、`aborts never sent`、`before/after
  (prefix 1)`；缺少 `d-1-t2.json` 时 `D_CACHED` 不再崩溃。
* 测试：T0 桩程序改为 vLLM 形态（严格 `top_logprobs` 契约、served-ids + 404、
  `honor_max_tokens`、按 chunk 的 store 键数、`reasoning`/空答案、
  `no_read_phases`、按阶段注入失败、请求日志 `requests.jsonl`）；新增
  `tests/unit/test_r34_regression.py`（16 个测试，含 T1 表中的复现负例）；
  按 T2 表更新四个旧测试且不削弱它们（store 计数 -> 请求日志、未发送
  connect 期望、预热行两种拼写）。变异体 M1–M11 + M3b/M5b 全部 RED
  （M3b 在纯 token 比较下存活 — 已通过 reasoning 词级 fallback 变体压死）。
* 尚未进行硬件运行 — 在运行之前刻意不写"已在硬件上验证"。
### 第 33 轮（D 提示词校准、「首字节」=正文首字节、预热门、chunk-size grep、空报告 trap、本地挂起连接）
**评审（2026 年 11 月 27 日，kv 4ef6a8d / recipes 273506d）：** r32 遗留
两个阻塞项（D 提示词不足额；early = 到响应头而非到正文首字节）加 R3–R6
事务性问题。仅改动 `test-pr-checks.sh` 与测试。
* **R1（阻塞项——D 提示词校准）：** D 提示词改用与 C 前缀相同的 `PER_TOK`
  校准；每次按真实 `usage.prompt_tokens` 验收，首次低于目标（≥1.1×）则
  重建一次，第二次仍未达标 → INCONCLUSIVE 并给出两个数字。干净克隆运行
  不再提前结束 D。更正 C 尺寸处过时的「2x」注释。
* **R2（阻塞项——到正文首字节为止）：** `early=1` 仅当关闭前正文零字节
  （Starlette 在首个 SSE 块前发送 `http.response.start`，单独的响应
  头对 retrieve 窗口毫无意义）。ABRT 行携带 `headers_seen=0|1`；C 报告
  分列两种比例；迟到的中止（r32.2）仍撤销早期标记。
* **R3（预热门）：** 期望 store 数 = `C_ROUNDS + 4`（探针 + C 前缀 +
  3 个 D T0）；T1 重发 T0 前缀，真实 LMCache 可能不产生新 store——T1
  不再计入。（展示 T1 是否产出新 `L2 store completed` 的真实日志片段
  留待硬件运行；若有，此门可安全放宽。）
* **R4（chunk-size grep）：** grep 替换内加 `|| true`，`-Eeuo pipefail`
  下无任何 `*.env` 的运行会落到常规 INCONCLUSIVE（退出 5），不再以
  退出 2 静默死掉。
* **R5（空报告 trap）：** `trap ... EXIT` 在提前退出时删除仍为空的
  `pr-checks-report-*.md`（r32.2 的原子预留在报告块之前创建了占位文件）。
* **R6（本地挂起连接）：** 网络依赖测试不再拨打 `10.255.255.1`（无路由
  主机上 ENETUNREACH 立即失败），改为饱和本地监听器的 accept 队列；
  若内核无法让本地 connect 挂起，测试 SKIP 并说明原因——有无默认路由
  表现一致。
* 琐碎：TEST MODE 横幅 `--` → `—`，`stop_rc` 声明为 `local`，零事件预热
  文案提及 `LMCACHE_LOG_LEVEL` DEBUG。
* 测试：新建 `tests/unit/test_r33_regression.py`（7 个测试）覆盖 R1–R5；
  r32.2 的 R3 测试容差收紧（300 ms 窗口上限 550 ms）。突变体 M1–M5
  （D 无 PER_TOK、early 按响应头、含 T1 计数、去掉 `|| true`、去掉
EXIT-trap）全部为红。
* 硬件运行尚未执行——「已在硬件验证」在运行落地之前有意不写入。
**最终追加评审（2026 年 11 月 27 日）：** r32.1 的修复被接受；这里关闭两个
窄问题，不改动 R1/R2/R6/R7。
* **R3（截止时间执行）：** `abort_stream` 现在使用 `time.monotonic()`（绝不
  用墙钟），连接建立、请求传输和响应读取共享同一个绝对截止时间——connect
  与 send 均为非阻塞（受 `select` 约束，不再有 `create_connection(timeout=30)`
  / `sendall()` 阻塞），因此卡住的连接或积压的 TCP 窗口再也不能超出中止
  窗口并伪装成早期中止。记录的 `ms` 是真实的关闭时间，每行携带 `late=1/0`：
  超过窗口 + 允差（`KVP_ABORT_TOL_MS`，默认 250 ms）的关闭即 `late=1`，
  且不计入早期中止。场景 C 分列 early/late/after-body，任何 `late` 中止
  使时间证明无效 → INCONCLUSIVE（绝不因迟到中止产生假 PASS）。
  允差收紧：截止精度测试只容许窗口 + 250 ms（300 ms 窗口 → 550 ms 上限），
  而非 1500 ms。
  新确定性测试（5 个）：延迟连接（不可路由黑洞地址）、发送背压（接受但从
  不读取的服务器）、遵守截止时间的正常运行（收紧上限后）、迟到中止标记
  `late=1` 且绝不算作早期（零允差使测试精确），外加 R8 并发测试。
* **R8（原子化报告名）：** 时间戳报告名用原子 `O_EXCL` 创建（`set -C; : >`
  ——内核级唯一）预留，替代「检查-再创建」循环，同一 UTC 秒内的两个并发
  运行永远无法写入同一文件。
* 测试：`tests/unit/test_r322_regression.py`（5 个测试）+ r32.1 套件的 R3
  允差收紧。突变体（4 个）：阻塞式 create_connection+sendall 客户端、墙钟
  截止时间、迟到中止算作早期、非原子文件名循环——在各自测试上全部为红。
* 未执行硬件测试（遵照评审：直到 R3 通过新的截止执行测试——在免硬件套件
  上已通过）。
**追加评审（2026 年 11 月 25 日）：** r32 的 R1–R10 框架被接受，但其测试还算不上
证明。本轮保留可用的实现，只修评审列出的问题。
* **R3（核心修复）：** `abort_stream` 现在使用裸 deadline 驱动客户端（不用
  `http.client`）：请求经普通套接字发送，客户端 select 直到中止截止时间并在
  该时刻关闭连接，即使服务器尚未发送任何响应头。第一个字节从完整接收缓冲
  检测（不绕过任何缓冲数据），`before_first_byte=1` 仅当响应从未开始。
  新测试证明关闭确实发生在截止时刻（截止前无头 300 ms、正文中间 400 ms、
  沉默服务器 250 ms）——旧版在 `getresponse()` 阻塞，会晚约 3 秒关闭。
* **R1：** 修正 `if ! cmd` 之后的 `rc=$?` 捕获（总是报 0）；成功的 `docker stop`
  现在通过检查 `exited`/`dead`/消失来验证（`stop` 返回 0 但容器仍在运行 →
  INCONCLUSIVE，而非放行）；跳过或缺失的 IPC 预检在第一行 TEST MODE 中指名
  （绕过 CUDA-IPC 边界不是硬件证明）。
* **R2：** 预热要求完整预期的 L2 store 事件数（`C_ROUNDS + 7`：探针 + 前缀 +
  D 提示词），而非 `> 0`；每个前缀只预热一次（旧的静默探针把前缀 1 预热了两次）。
* **R6：** 删除硬编码的 `D_CHUNK=384` 回退（无法获知 chunk 大小 → INCONCLUSIVE，
  绝不猜测目标）；仅当 T0/T1/T2 全部带 logprobs 才做 token 比较，否则三者均按词比较。
* **R7：** TEST MODE 实际上是报告的第一行（甚至在标题之前，在任何 key/docker
  检查之前计算）；实际启动的 abort 与计划分开计数。
* **R8：** GPU 名称行保留完整的多词名称（`2x NVIDIA RTX PRO 6000`，而非
  `2x NVIDIA RTX`）；报告文件名防碰撞（同一 UTC 秒的运行加后缀而非互相覆盖）。
* 测试：16 个新的确定性回归测试（`tests/unit/test_r321_regression.py`），
  旧套件重新验证为绿色。测试计数因机器而异（已验证的运行是 r32+r32.1
  合并 stub 套件 `37 passed`）。
* 突变体（r32.1）：getresponse 式阻塞客户端（R3）、`rc=$?`（R1）、无 exited
  检查（R1）、跳过 IPC（R1）、预热 `> 0`（R2）、重复 prefix-1（R2）、chunk
  回退（R6）、部分 logprobs 用 token（R6）、TEST MODE 在报告内（R7）、启动
  计数关闭（R7）、GPU 名称截断（R8）、报告名碰撞不安全（R8）——在各自
  测试上全部为红。
**评审（2026 年 11 月 24 日，kv 9717cd1）：** r31 的 PR 检查脚本被拒（缺陷
R1–R10）。本轮按全部意见重写该脚本。

* **R1**：单一共享重启（`scripts/restart-lib.sh`），复刻 46 轮顺序（先停引擎，
  `-t 120` 带重试；守护进程故障 → INCONCLUSIVE，exit 5）。`stop-cache.sh`/
  `start-cache.sh` 失败时打印其最后 20 行输出。
* **R2**：场景 C 真正从磁盘检索——预热：长且唯一的前缀 + D 提示词，一次完整
  重启，第 k 轮使用前缀 k。C 期间零 `L2 prefetch load completed` 事件 →
  INCONCLUSIVE，而非 PASS。
* **R3**：`abort_stream` 使用裸 `http.client`（无缓冲噪声），每个 abort 记录
  `before_first_byte=0|1 ms=<实际> body_bytes=<n>`。C 判定要求 ≥
  `PR_CHECKS_MIN_EARLY_ABORT_PCT`%（默认 50）早期 abort 且打印
  `rounds × 4` 行；否则 INCONCLUSIVE。丢失的 abort 计入总数。
  （测试经由 stub 的首字节延迟确定性执行。）
* **R4**：ERROR 允许列表改为定长字符串文件（`grep -Fv -f`），而非带星号的 BRE
  ——允许的行现在真正通过。
* **R5**：API 密钥只经由 `KVP_KEY` 环境变量传递（导出的子进程 python），绝不
  进入 argv（python3-shim 测试证明）。提示词经文件传递而非 argv（R6a：
  参数长度上限）。
* **R6**：D 提示词长度按 `usage.prompt_tokens` 校准（目标 ≥ `2 ×
  sliding_window`，无该字段则 `4 × lmc_chunk`）。逐 token 比较（`logprobs.content`，
  词级回退阈值 24）；长度不等时报告较短答案的长度（绝不 -1）。重启后零 L2
  读取 → INCONCLUSIVE。表格行单元格数一致。
* **R7**：任何测试旋钮先在 stdout 和报告首行打印
  `TEST MODE: <变量> set — 本运行并非硬件证明`；`PR_CHECKS_SKIP_RESTART`
  使 D 判定为 `SKIPPED`，绝不 PASS；报告写入实际数字。
* **R8**：wheel = 运行中容器内 `lmcache` 版本（`docker exec`）；硬件 =
  `nvidia-smi` GPU 名称；PR 头 SHA = `SOURCES.md` 的 `PR head` 行；报告按
  UTC 时间戳命名 + `pr-checks-report.md` 最新副本（旧报告保留）；控制节
  诚实地写明无对照运行。
* **R9**：`test-pr-checks.sh` 在三种语言的 CHANGELOG 中说明（见下）。
* **R10**：逐项 FAIL 检查点（引擎死亡、挂起请求、答案变化、L2 写入失败）
  带精确说明与 exit 1。

**测试：** 20 个无硬件测试（stub docker + stub API + python3 argv shim）
覆盖 R1–R10。PR 头 SHA 取自 `SOURCES.md` 的 `PR head` 行。完整套件计数因
机器而异；以评审运行为准。

### 第 31 轮（Q1–Q3 通过；Q4 的 test-pr-checks.sh 由 r32 重写）
**评审（2026 年 11 月 23 日，kv 0dd4522）：** Q1（晚期拒绝时标记不可移动性）、
Q2（测试不写共享 /tmp）、Q3（Round 30 的 CHANGELOG）通过。Q4——PR 检查脚本
（r31）——被拒（缺陷 R1–R10），由 r32 重写。
r31 Q4 脚本已包含用户可见的骨架（针对前缀的 C abort / D recovery 场景、
预热与探测之间的一次重启、每次运行的 markdown 报告），但首版有误：
早期 abort 指标统计的是“已读到响应字节的 abort”而非“在首字节前关闭的
abort”；ERROR 放行清单以 `*text*` BRE 形式喂给 grep，永远匹配不上；
存在未使用的密钥文件而密钥却通过 argv 传递；提示词长度按字符而非
token 计算；场景 C 实际并未证明磁盘检索（前缀在内存中是热的）。r32
全部修正——见上文“第 32 轮”。脚本证明了什么、没证明什么：它断言带补丁
时无失败；它没有对照分支（identity 门禁拒绝未打补丁的镜像），因此也
无法证明这两个 PR 修复了什么。测试计数因机器而异；以评审运行为准。

### 第 30 轮（P1–P5：r29 修复的诚实测试——全新克隆中的 `kvp status`、日志起点标记、无 SIGPIPE 的调用栈）
**评审（2026 年 11 月 23 日，kv 7f723e5 / recipes d943b4f）：** r29 代码整体
通过，但验收未达成：全新克隆中一个红测试、两处代码缺陷和测试漏洞。全部
在此修复，r29 代码除明确指出处外未改动。
* **P1**：无 `live/engine_container`（全新克隆）时 `kvp status` 静默退出
  （rc=1）：`head|tr` 替换在 `set -e` 下需要内部的 `|| true`（status 和 logs
  两行都已修复）。N2 测试现在运行在不含 live/ 的仓库临时副本上——真正与
  机器无关。
* **P2**：拒绝启动时日志起点标记会移动（对运行中的服务器再次执行
  `start-cache.sh` 会把标记推到日志末尾 → 虚假的 `L2 writes: OK`），且首次
  启动时 `wc -c < missing 2>/dev/null` 在 stderr 打印噪声。`start-cache.sh`
  现在每次启动只写一次标记，在所有拒绝检查（已在运行、编解码器、persist
  策略、适配器渲染、argv 构建）之后、启动服务器之前，两种模式都如此；大小
  通过 `[ -f ]` 获取。测试：拒绝不移动标记（逐字节），无日志时标记为 0，
  标记 = 日志大小。（r31 的 Q1 将其扩展到晚期拒绝。）
* **P3**（recipes，仅测试）：fail-fast 块现在在 launcher 真实的
  `set -Eeuo pipefail` 下、以 40 帧调用栈 + 5 MB DEBUG 噪声运行——杀死存活
  的 `exit`（rc 141，SIGPIPE）和标记数字突变体；`test_t6a` 再次断言
  `frame_39`。
* **P4**：`_kvp_bound_block` 在 line_NNN 输入上的精确算术（无 `strip()`，
  80/20 的 0/80/81/125 行、40/10 的 100 行）；扫描器在严格模式下挺过
  9.4 MB 日志（rc 1，不是 141）；测试中的选择器副本已删除——选择器从真实
  脚本截取。
* **P5**：selfcheck docstring 写出带签名的行；三个语言版本的 r29
  CHANGELOG 记录现在如实描述测试所检查的内容；collector 在
  `State.Running` 与网络检查之间死亡不得改变退出码（N7++）；垃圾标记偏移
  在真实严格头下正规化。

**所有突变体预先验证为红色：** 2 个标记不可移动性测试（Q1）；
13 个 r30 测试（P1–P5）；11 个 P1–P5 突变体 + 2 个 Q1 突变体。完整套件的
计数因机器而异（跳过数不同）；以评审运行为准。
### 第 29 轮（N1–N7：收尾 r28——真实的诊断数值、诚实的 `kvp status`、SIGPIPE 安全的调用栈、obs 启动回归）
**评审（2026 年 11 月 22 日，kv 9992bd6 / recipes 781a5b2 + 硬件运行）：**
硬件运行通过（L2 写入 366212 KiB，test-recovery VERDICT: PASS，D1 指标
298 行 lmcache），但在「让 L2 写入失败可见」这条路上发现两个恰好抵消该目标
的缺陷，外加测试漏洞和 r28 的回归。
* **N7**（优先）：`start-observability.sh` 在 `set -Eeuo pipefail` 下、缓存
  容器尚不存在时（start-all 的正常顺序：第 1/3 步在缓存之前）静默以 1 退出
  ——start-all 打印了虚假的「observability failed to start」。两个
  `docker inspect` 赋值都加 `|| true`；D1 块永不改变脚本退出码。
* **N1**：L6 诊断中的 `shapes`/`dtypes` 一直是 `?`——双重包装
  `_safe(_layout_field(...), "?")` 把值当函数调用。包装已去掉；值通过 str()
  打印，异常回退为 `?`。新测试断言确定性 1024/8192 对的精确值（数字独立
  计算）——同时杀死了存活的 M24/M25。
* **N2**：`kvp status` 按整个 append-only 日志判定，旧失败永远留下
  （健康服务器显示「L2 writes: FAILING」——硬件已确认）。`start-cache.sh`
  每次启动把 `wc -c` 记入 `lmcache-server.log.start`；`kvp status` 将其作为
  偏移量传入，判定注明时段：`FAILING (N failed since this server started)`。
* **N4**（两半）：（a）深栈上 `head -n 80` 恰好切掉最后一行异常——五处
  调用栈输出全部改用 `_kvp_bound_block`（保留前 20 行 + `lines skipped`
  标记 + 后 60 行）；（b）选择器 awk 的 `exit` 关闭管道，tail 在 pipefail 下
  死于 SIGPIPE（rc 141，脚本在 `docker stop` / `return 2` 之前静默死亡）
  ——改为 `done` 标志 + `next`，读完整个输入。T6 固件恢复为 40 帧。
* **N3**（r28 存活的五个突变体现在全部被杀死）：M18——真实运行
  `python3 -m kvpersist.launch server --l2-adapter ...` 配假 `lmcache` 包
  （三种情况：kvp-serde 安装 + patched=True / 无 serde 不安装 / 变异源码 →
  响亮 WARNING，patched=False，rc 0）；M19/M20——test-recovery.sh 的三行
  `kvp_scan_l2_failures` 调用先用正则从脚本文本中切出（每次调用一条
  正则），再针对总是失败的 stub 扫描器【执行】，验证场景标签
  （scenario pre / A / B）和 fail() 接线；M24/M25——诊断精确值（见 N1）。
* **N5**：recipes 定位器和 pinned 固件与机器无关——recipes 路径取自 `KVP_RECIPES_DIR`
  （否则相邻 ../recipes，否则 skip），pinned `_alloc_temp_buffers` 源码
  逐字存入 `tests/fixtures/lmcache_alloc_temp_buffers.py.txt`（归一化等同
  REFERENCE_SOURCE；装入临时 lmcache 模块并由真正的 install() 安装，不
  monkeypatch reference_matches；变异源码被拒绝）。但新的 N2 测试仍然读取工作
  树的 live/，在全新克隆中是红的（r30 P1）。
* **N6**：（a）`tr < "$_pidf"` 在 `2>/dev/null` 之前，在「服务器未启动」的
  正常状态下打印「No such file or directory」→ 用 `[ -f ]` 守卫；
  （b）install() 幂等（同一进程第二次调用返回 `patched`，不重复包装）；
  （c）selfcheck 行带签名：`serde_alloc_patch selfcheck: OK`。
* **测试**：16 个新增/更新的行为测试（test_r29_n3.py 9、
  test_r28_serde_alloc.py +4、test_r28_diagnostics.py +3）。16 个突变体
  验证被杀死（N1、N2、N4a–e、N6b、N6c、N7、M18、M19、M20、M-pre、M24、
  M25）。
### 第 28 轮（L1–L9 + D1：NVMe 写入曾静默失败——现在会响亮报错并给出诊断）
**硬件评审（2026 年 11 月 22 日）：** 每个 L2 写入批次都以「0 succeeded,
20 failed」告终（`kvp-serde: destination buffer too small`——LMCache 只按
objects[0] 分配缓冲区），服务却看似健康；ipc-test 在真正的 CUDA 拒绝时
怪罪 ECC；调用栈淹没在 DEBUG 噪声里；test-recovery 检查的是错误的 IPC
边界和 docker 客户端的 I/O 计数器；仪表盘显示「No data」（OTLP 端点不可达）。
工作顺序：L6 → L7 → L8 → L9 → D1 → L1–L5。
* **L6**（阻塞项）：`compress_serde.serialize` 在缓冲区过小时以
  `kvp-serde: destination buffer too small: dst_len=.. need=.. frame=..
  src_len=.. src_size=.. plaintext_by_layout=.. estimate_by_layout=..
  codec=.. shapes=.. dtypes=.. dst_size=.. dst_phy=.. object_group_id=..
  kv_rank=..` 拒绝（诊断信息安全采集，绝不覆盖原错误）；
  `kvpersist/serde_alloc_patch.py` 按批次中【最大】的对象分配所有临时缓冲区
  （防漂移保护：仅当 `_alloc_temp_buffers` 与基准源码一致才安装，否则大声
  警告、失败由 L7 捕获）；`--selfcheck` 已接入 verify-image-custom.sh。
  测试 test_r28_serde_alloc.py 在假 TensorMemoryObj 上【逐字】复现 LMCache
  分配器（7 个测试）。
* **L7**：`kvp_scan_l2_failures LOG [FROM_BYTE]`（env.sh）打印首个错误块
  （有界，≤ 40 行，无 DEBUG 噪声）+「L2 STORE FAILING：缓存服务器无法写入
  NVMe…」并返回 1——在 test-recovery.sh 中每次写入请求后、间接计数器之前
  调用；`kvp status` 打印一行 `L2 writes: OK|FAILING (n failed)`。
* **L8**：`kvp_ipc_consumer_mode`（env.sh）为 pre-flight 和 test-recovery.sh
  统一决定 host/host-root/CONTAINER——docker 模式下的边界是服务器容器 ↔
  引擎容器（旧测试检查的是错误的边界，真实边界坏了它也可能通过）。
* **L9**：`kvp_server_pid`（env.sh）解析真实服务器 PID（docker 模式取
  `State.Pid`，host 模式取 pid 文件）；`server_read_bytes` 和存活探测通过
  `KVP_PROC_ROOT` 跟随它——旧代码度量的是 docker 客户端。
* **D1**：服务器容器加入运行中的 `obs_otel_collector` 的监控网络，推送至
  `http://obs_otel_collector:4317`（改写为 host.docker.internal 从来行不通：
  收集器只在宿主机的 127.0.0.1:4320 发布 4317）。显式 KVP_OTLP_ENDPOINT
  原样使用（绝不改写）；无收集器——指标关闭并给出诚实的「not detected」
  行；start-observability.sh 提示服务器网络已过期；
  docs/security.md 记录了加入网络一事。
* **L1**：真正的 consumer.py 首先打印 `consumer: pid=`（在任何 import 之前），
  把 import/pickle/fn(*args) 包进 try/except →
  `consumer: OPEN FAILED <类型>: <文本>` + 调用栈 + exit 4；只有内存打开但
  求和不对时才 exit 1；脚本打印 `PIDs: producer=<n> consumer=<m>`，PID 相同
  给出 TEST INVALID BY CONSTRUCTION 判定（exit 3）；没有 sum= 行的 rc=1 得到
  UID 判定，绝不是 ECC。
* **L2**：四处 `sed … ,$p` 调用栈选取全部【有界】（从错误行到下一个带时间戳
  的行，≤ 80 行，mawk 兼容）——300 秒的「skipping eviction」不再埋掉异常。
* **L3/L5**：`Consumer error:` 从输出中提取真正的 OPEN FAILED / CUDA_ERROR
  行（不是判定尾部）；rc=3 是测试构造缺陷，绝不是边界失败；ipc-test 输出
  通过 `tee` 实时显示（rc 取自 PIPESTATUS[0]，临时文件删除）；
  横幅中多余的 `)` 已去除。
* **L4**（测试漏洞）：6 个此前存活的突变体现已被新测试杀死——KVP_SAME_UID
  默认值（未设置 → 操作员 UID）、SERVER_GID 取自 `id -g`、K3 检查中的 GID
  比较、`sudo chown -R <uid>:<gid>` 的精确命令文本、CONSUMER_USER 默认取
  PRODUCER_USER，以及 test-recovery.sh 的分支（有界选取）。
* **测试**：test_r28_serde_alloc.py（7）、test_r28_diagnostics.py（15）、
  test_r28_l1.py（3）、test_r28_l4.py（8）——全部行为式（stub docker/id、
  IPC_TEST_DIR/IPC_CONTAINER/KVP_SHM_DIR/KVP_PROC_ROOT 隔离、随机端口）。
  验证杀死了 19 个突变体（含 r27 存活的 6 个）。
### 第 25 轮（G1-G10：就绪竞态已修复，live/ 保护加固，recipes 已隔离）
**评审（2026 年 11 月 22 日，HEAD 931a9d0）：** r24 就绪门在第 0 秒拒绝（容器异步创建），
就绪时限超出配置秒数 3-4 倍，F2 测试桩占用固定端口（重复运行变红），单个违规
串扰到后续所有测试。
* **G1/G2**：就绪等待容器【创建】（KVP_CACHE_CREATE_TIMEOUT，默认 60 秒），区分
  「docker run 客户端已退出」/「容器已退出」/「尚未创建」；就绪时限为真实
  时间（date +%s），拒绝信息打印真实耗时。
* **G3/G4**：start-all.sh 导出解析后的 KVP_LAUNCH_MODE（解析器在子 shell 中运行
  —其 export 丢失）；每个测试桩使用空闲端口，finalizer 结束 fake server（50 次
  运行全绿）。
* **G5-G10**：live/ 保护恢复被标记的内容（一个测试红，下一个测试绿，live/image
  恢复原始字节），且对 lmcache-build/ 文件数每测试 O(1)；recipes 测试套件在
  kv-persistence 的每会话临时副本上运行（其 live/ 与 observability/extras 字节级
  不变）；Round 21 章节已恢复到本 CHANGELOG；wiki 记录就绪/停机计时器 +
  Troubleshooting 条目。

### 第 24 轮（硬件阻塞 F1-F3 + 测试漏洞 E1-E4）
**硬件日志（2026 年 11 月 22 日，HEAD f45f3e3）：** 缓存服务器从未启动
（`vllm: error: unrecognized arguments: -m kvpersist.launch ...`），就绪门
对已死容器打印 READY。
* **F1** (P0)：服务器 `docker run` 增加 `--entrypoint python3`（vllm ENTRYPOINT
  镜像拒绝该命令）；+ 静态审计：每个含非 vllm 命令的 docker run 必须有 --entrypoint。
* **F2** (P1)：docker 就绪 = 容器存活 + 容器内 RPC pong（`docker exec mp_ping`），
  KVP_CACHE_READY_TIMEOUT=180 — 旧门只检查 docker run 客户端 pid 和 Docker 代理端口。
* **F3** (P1)：统一启动模式解析器（默认 docker，无效值拒绝）用于 start-cache /
  start-all / pre_flights — 三个不同默认值导致裸 start-all 误报
  「LMCACHE VERSION MISMATCH」。
* **E1** (P2)：conftest 不再掩盖违规 — 仅恢复启动器记录 allowlist；任何其他
  live/ 或 observability/extras 写入使测试失败；廉价元数据快照；
  extras-up.sh 支持 KVP_OBS_DIR。
* **E2-E4**：docker 分支、smoke、argv 读取的「启动前拒绝」已证实（3 个存活变异体
  被杀）；build-image identity-dir 回归测试；KVP_SMOKE_TERM_TIMEOUT 校验。

### 第 23 轮（第 22 轮验收：flake、live/ 污染、socket 类型错误）
**评审（2026 年 11 月 23 日）：** r22 测试不稳定（12 次运行中 4 次红 -- 桩在 argv
写完和 SIGTERM trap 安装之前就应答 ready）；7 个测试文件写入仓库真实 `live/`
（测试通过只因先前测试污染了目录树）；fd-channel 探测使用 SOCK_STREAM，而 pin
的 lmcache 使用 SOCK_SEQPACKET（EPROTOTYPE 被误判为 stale -> smoke 越过活的服务
器继续）；无效 `LMCACHE_EVICTION_POLICY` 仍以空 argv 启动服务器（进程替换吞掉了
rc=1）；3 个存活变异体（B5-4/B5-5/B6-2）。
* **D1** (P1)：所有测试桩使用 `ready` 文件同步 -- `mp_ping` 桩等待启动桩写完 argv
  并安装 SIGTERM trap。50 次 flake 检查全绿。
* **D2** (P1)：`tests/conftest.py` -- 整个会话使用隔离的 `KVP_LIVE_DIR` + 会话
  守卫：运行前后对仓库真实 `live/` 做哈希，若发生变化则测试失败；各 helper
  （`_read_argv_via_stub` / `_run_smoke_with_server_stub` / `_start_cache_argv`）
  拥有自己的 tmp `live/`（image + image-identity.env 写在那里，绝不写仓库的）。
  干净克隆验收运行（无 `live/`）又暴露了两处被污染目录树中旧工件掩盖的洞：
  启动器的契约记录（engine_container、obs-relay/、.engine-env 等）在每个测试后
  恢复；以及 build-image.sh 中【真实的】构建阻塞（它在 mkdir -p 目录之前就写
  live/image-identity.env -- 干净克隆上的构建在 smoke 成功之后失败）。
* **D3** (P2)：fd-channel 探测改用 AF_UNIX SOCK_SEQPACKET（pin 的 lmcache 类型，
  fd_channel.py:14,53,92）并 fail-safe：仅在【确证】stale（FileNotFoundError /
  ConnectionRefusedError）时放行；EPROTOTYPE 及其他任何 OSError -> 拒绝。
  3 个新测试 + 2 个变异体。
* **D4** (P2)：`_kvp_server_argv_read` 自行构建 argv（临时文件 + rc 检查 -- 旧的
  进程替换吞掉 rc=1）并通过 bash nameref 校验 argv[0]=="server"；start-cache.sh
  两个分支和 smoke 在 `LMCACHE_EVICTION_POLICY` 无效时于任何启动【之前】拒绝。
* **D5** (P2)：closed/persist 标记分开测试（B5-4 被捕获）；`KVP_SMOKE_TERM_TIMEOUT`
  （B5-5 被捕获 -- 等待是硬编码的）；build-image.sh 向 smoke 传递
  `${KVP_SMOKE_PORT:-15555}`（B6-2 被捕获 -- 之前传的是生产端口 5555）。
* **D6** (P3)：eviction-policy 大小写不敏感归一化（`${_p,,}`），删除 r22 过时注释，
  提交 `tests/tools/gen_pin_spec.py`（pin fixture 可从 lmcache 源提交复现）。
### 第 22 轮（smoke 运行 pin 接受的命令；操作员 pin；IMAGE 路径）
**硬件日志（2026 年 11 月 21 日）：** `build-image.sh` 在服务器 smoke 上崩溃 ——
`--eviction-policy: invalid choice: 'lru'`（pin 解析器接受 LRU/ARC/IsolatedLRU/noop，大小写敏感）；绕过该问题后适配器的多行 JSON 被拆分为多个 argv 元素（"unrecognized arguments"）——这是 r20 K6.3 的回归，也破坏了生产 `start-cache.sh`；SIGTERM 后的正常关闭退出码 143 被 smoke 判定为异常。
* `139cb13` **B1-B6**（P0/P2）：smoke 运行的服务器命令 = pin 接受的命令。B1：`_kvp_normalize_eviction_policy` ——默认 LRU、规范化（`lru`→LRU、`isolatedlru`→IsolatedLRU）、未知值拒绝并列出变量名和四个合法值。B2：`mp_ping` 先导入 pin 路径（`lmcache.v1.client.transport.factory`），回退旧路径，两者皆无则 exit 3；smoke 在 exit 3 时**立即**停止等待。B3：smoke 加载随附配置（`configs/generic/*.env`，不含 `*.local`）——chunk-size 256、policy、watermark、ratio；`<chunk-gb>` 改名 `<chunk-size>`。B4：argv 以 NUL 分隔、适配器 JSON 压缩为单行、统一读取函数 `_kvp_server_argv_read`（三处副本已合并）。B5：干净退出 = 退出码 0 或 143（128+SIGTERM 对该服务器是**正常**的）+ 两个关闭标记。B6：smoke 使用独立端口（15555，`KVP_SMOKE_PORT`），fd-channel socket 被活服务器占用时拒绝。pin 源 07f1c6bb 提取的规格固件 `pin_server_spec.json`（101 个标志，AST 遍历，未手写）。
* `24d61f1` **M1-M4**（P2/P3）：M1——操作员 pin `KVP_LMCACHE_BUILD` 生效：解析器导出 `KVP_RUNNING_LMCACHE_BUILD`（独立名字），pin 在 `identity_from_env_files` 和门禁中保持优先（pin > KVP_RUNNING > read_lmcache_build，始终交叉校验，不匹配 → exit 4 并给出两个构建）；修复真实缺陷（无文件记录的 env pin 被静默丢弃）；golden namespace `kvp-ef44c5ce3016e00c3f450ccdaac0cf9c`（在 7a9e615 上计算）固定在测试中——该提交的缓存保持有效。M2——`IMAGE=sha256:<id>` 和 `IMAGE == live/image` 路径已测试（stock override 拒绝、显式 custom 胜出、损坏的 live/image 拒绝）+ 2 个变异检测器；修复真实顺序缺陷（`== live/image` 分支被 `sha256:*` 吞掉而不可达）。M3——删除死代码标志 `--print-wheel-version`，文档描述真实机制。M4——r21 的"变异"测试（真实代码任何状态下都绿）替换为真实代码检测器；namespace 测试在解析器之后的同一 shell 中计算。
* `d67eab7` **文档**：硬件诊断用的单独 smoke 命令 + "SIGTERM 后 143 是正常的"（`docs/lmcache-build` ×3）。
* 完整运行：报告中的最终计数（kv-persistence 和 recipes，顺序执行，0 failed）。



### 第 21 轮（namespace 绑定到运行镜像、诚实的 K6.4 测试、测试漏洞）
* `775cc64` **L1**（P1，K7 绑定到**运行**镜像）：`check_image_identity.py --print-wheel-version` 是死代码；`cli model-name` 从 `live/image-identity.env`（**最后**一次构建的记录，而非正在启动的镜像）取 `lmcache_build`；门禁仅在操作员设置 pin 时才交叉校验（默认为空）。现在 `verify_custom_image` 返回 `wheel_version`，CLI 打印 `KVP_WHEEL_VERSION=`，`_kvp_require_custom_image` 捕获它并在每条成功解析路径上导出 `KVP_LMCACHE_BUILD`（`KVP_SKIP_IMAGE_CHECK=1` 除外）。`read_lmcache_build` 优先级：env > baked identity JSON > live/ 记录。`verify-engine-identity.sh` **始终**交叉校验（pin 或有效值）与容器的 identity JSON；不匹配 → exit 4 并给出 `lmcache_build` 字段名。测试：场景 A≠B（live/ 记录 A，镜像携带 B）——namespace 跟随 B；无 pin 的门禁拒绝；3 个诚实变异为红。
* `626dcb1` **L2**（P1，K6.4 测试曾意外通过）：r20 桩对 `image inspect` 返回 `{}` —— start-cache.sh 更早在自定义镜像检查处拒绝，codec 探测**从未执行**。现在桩返回真实构建的 labels + identity（deep 检查通过），只有 codec 探测失败。断言：`lossless codec 'zstd' is not available`、`build-image.sh`、无 `MISMATCH`/`NOT the custom`、服务器**从未**启动。变异：中和 mutant start-cache.sh 中的 codec 探测使拒绝**消失**（红色检测器）。
* `cc675d8` **L3**（P2，两个幸存变异已关闭）：**K1d** —— `test_b2_same_digest_other_repo_tag_accepted`（同 base digest 换 repo:tag 接受；不同 digest 拒绝）+ 诚实变异（`check_image_identity.py` 副本恢复字符串比较 → 拒绝同 digest 情况）。**K6c** —— `test_smoke_runs_for_both_codecs_and_markers_gated` 现在是**行为**测试：桩仅为一个 codec 打印 smoke 标记 → 构建拒绝且 `live/image` **不**写入（zstd-only 与 none-only 两种情况）。
* `d98f59c` **L4**（P2，诚实的错误文本）：「LMCache build is unknown」消息给出**真实**动作——通过 `scripts/start-all.sh` 启动（它解析镜像并导出构建），或执行 `bash scripts/build-image.sh`。不再有镜像内 `/etc` 路径，此原因不再提示 `setup-identity.sh`（该提示仅保留给 identity.env pin 错误）。测试：完整 identity.env 无解析器恰好给出此文；门禁的 `lmcache_build` 提示块给出真实动作。
* `0f0248d` **L5**（P2，K7 测试卫生）：`test_gate_crosschecks_lmcache_build` 不再写 `identity.env.local` 到真实 `configs/`——它在 tmp 中的迷你仓库上运行（configs 已复制 + pin 已填充，真实仓库绝不触碰）。`test_mutation_dropping_lmcache_build_from_namespace_is_red` 现在是**诚实**变异：去掉 `lmcache_build` 的 identity 模块副本在哈希载荷中 → 构建 A 和 B 在变异体上塌缩为**同一** namespace。
* `189ce4e` **L6**（P3，IMAGE 中的裸标签）：`IMAGE=kvp-lmcache:latest` 得到清晰拒绝——「IMAGE 必须是 `repo:tag@sha256:<64hex>`（base pin）或 `sha256:<id>`（custom），裸标签**不**接受，请取 `$(cat live/image)`」——而非误导性的「base pin mismatch, rebuild」。正确固定的 stock 仍可解析（K1 路径完好）。测试：行为测试，在**真实** `_kvp_resolve_runtime_image` 上。
* 完整运行：kv-persistence **716 passed, 26 skipped**（全部 skip 为环境因素：promtool、nginx、zstd/lz4、lmcache CLI、live-LMCache、仅硬件）；recipes **448 passed, 5 skipped**（本轮代码未改动）。

### 第 16 轮（4136 测试夹具、junit 门禁、engine-pin 盲区、快速重跑）
* `c354ba9` **P0**（硬件日志 19.11 18:53：新基线上 C0-C10 通过，C11 = 150 passed / 5 failed）：5 个失败全在 `tests/v1/test_lmcache_mp_connector.py`（4136 补丁**新增**的文件）——上游测试针对 8 月的 PR head 编写，用 `__new__` 构造连接器时只设置了当前 `__init__` 的部分属性（`_delay_free_req_ids`、`_can_store`、`_pinned_boundary_state_blocks`、`_lazy_offload_manager`）；请求桩缺少 `num_computed_tokens`；一个测试仍断言已废弃的 `_pending_store` API（生产代码中已不存在）。**仅夹具**（生产未动，逐字节验证）：helper 设置四个属性，桩带 `num_computed_tokens=0` / `[0]` 并加强 `update_num_engine_computed_tokens(0, 32)` 断言，lazy-offload 测试按管理器 API 重写（`on_request_finished` → `sessions_to_end=[]`，`end_session` 不被调用）。补丁从真实补丁树重新导出（git diff，未手工编辑 hunk）；SOURCES.md 记录适配 + 新 SHA-256。硬件上预期 C11：155 passed，0 skipped。**新**静态测试（test_r16_patch4136_fixtures.py）：添加行中含全部夹具属性、无 `_pending_store`、SOURCES.md 携带当前补丁哈希。变异：恢复 `_pending_store` → 2 个测试红。
* `b589b98` **P1**（隐藏缺陷，预先检查）：LMCache 的 pytest.ini 含 `log_cli = true`，真实 pytest 用 `=` 装饰摘要行——旧的 `grep -E '^[0-9]+ (passed|...)'` 在**绿色**运行上匹配不到任何内容 → 健康套件上「pytest summary not found」（r11-r15 的桩打印未装饰的摘要，coder 测试从未看到）。C12/C13 现在通过共享模块从 `--junitxml` 报告计数（tests/failures/errors/skipped 按所有 `<testsuite>` 求和，passed = tests - failures - errors - skipped；rc==0 且 failures==0 且 errors==0 且 skipped==0 且 passed>0；缺失/空/损坏 XML → 明确的 `REGRESSION FAILURE: junit report missing/unparsable`）。文本 grep 已移除；摘要行由脚本自建（`CPU gate PASSED (155 passed, 0 failed, 0 errors, 0 skipped)`）。**新**测试（test_r16_c12_junit_gate.py）在**两种**配置下用真实 pytest（带 LMCache 风格的 log_cli pytest.ini 和不带）：绿色通过、skip 被拒并打印 SKIPPED 行、失败被拒、缺失 XML 被拒，外加静态「无文本 grep」门禁。变异：恢复文本 grep → 5 个测试红。
* `d43576e` **P2**（隐藏缺陷）：`engine_pins` 只匹配 `name==ver` 行——直接引用的 freeze 行（`vllm @ file:///...`）会静默清空两侧，「引擎未变」检查盲目通过。C14 现在解析**两种** freeze 格式（`name==ver` + `name @ url`，名字按 PEP 503 归一化，直接引用按 `ref:<url>` 固定），**要求** baseline freeze 中有 torch 和 vllm（否则 `BUILD REFUSED: engine pins not found in baseline freeze (format not recognised)` + baseline 前 20 行），并打印比较的 pins（`torch==... vllm==...`），而不只是一个数字。**新**测试（test_r16_c14_engine_pins.py，真实 C14 块）：两种格式、无法识别的 baseline 被拒、torch 版本变更被拒并带名字+版本、未变更通过并打印 pins、PEP 503 名字归一化。变异：移除存在性要求 → 红。夹具适配（r11 提取标记 + freeze 夹具中的 vllm 行；r12 pytest 桩写最小有效 junit 报告）。
* `6efc3cd` **P3**：`scripts/rerun-lmcache-gate.sh [WORK_DIR]`——不重建 wheel 的快速 CPU 门禁重跑（约 2 分钟迭代：测试来自源码树，而非 wheel）。重新对钉住基线的 fresh checkout 应用补丁，跑 r15 P1 导入门禁，取已构建的 wheel（参数或最新的带 wheels/*.whl 的 /tmp/kvp-lmc-build.*），在钉住镜像中跑 C8-C12。条件：补丁树的**生产**部分（除 tests/ 和 docs/ 外的一切）必须与构建 wheel 的树匹配（work_dir/rerun-prod-hash.txt 中的哈希 → 不匹配时「Need a full build」）；结尾横幅 `NOT production-acceptable: no provenance/identity written`（不写 live/lmcache-build）；与 _incontainer_build.sh **相同的**门禁逻辑，通过新共享模块 `kvpersist.gate_common`（junit-counts + check-imports），绝不复制。**新**测试（test_r16_rerun_gate.py）用真实 git-diff 补丁在**本地**迷你 git 仓库上端到端跑**真实**脚本（仅 stub docker）：哈希不匹配被拒、缺 wheel 被拒、横幅打印、live/ 无写入、共享模块处处使用。最终验收仍**仅**通过完整 build-lmcache.sh。
* `58fceaf` **P4**：SOURCES.md 修正（5972 还触及 worker_transfer.py / attn_window.py / 5 个文档文件；「20 files together」→ 22 已验证；过时的「rebased manually... docs-only changes were not carried over」措辞已删除——补丁就是精确的 PR-diff）。**新**测试（test_r16_shell_gates.py）从 build-lmcache.sh 提取**真实**的 #6608-祖先门禁和空 GATE_SCOPE 拒绝块，在真实 bash 下运行：非祖先的 PR6608 中止构建，空 scope 被 BUILD REFUSED 拒绝。变异 `if false;` / `true || {` → 红。
硬件验证状态（新措辞，文档 x3）：
「implemented, unit-tested; hardware validation: C0-C10 passed on the operator's host (new base 07f1c6bb6), C11 (4136 test fixtures) fixed in r16, C12-C16 pending」。
两个仓库的全套测试（第 16 轮最终）：
* kv-persistence：620 passed，26 skipped
* recipes：        443 passed，5 skipped
### 第 15 轮补充（P0′：迁移到重新变基的 PR #5972 基线）
* `18e8cde` **P0′**（取代上面第 15 轮的 P0——那个修复保留在 git 历史中作为已记录的**回滚方案**：旧 pin + 旧 5972 + 一行导入修复；历史不重写）。PR #5972 的开发者按我们的请求在 `dev` 上重建了 PR：导入现在是 `lmcache.v1.common.custom_types`，最后一个提交（"Unify retained-block validation across MP store paths"）是实质性新代码（17 个文件，+409/−117）。固定：基线 `07f1c6bb6`（比旧 pin 前进 28 个提交，`dev` #6659），PR head `bd79d4c6` 按精确 SHA（SOURCES.md 中的「head 会移动」规则）。补丁是**精确的** `git diff 07f1c6bb6..bd79d4c6a`（未手工编辑）。在真实克隆上验证：4136 + 5972 在新基线上干净应用（合计 20 个文件），r15 P1 导入门禁报告 0 个问题；新 diff **不能**应用到旧 pin。版本标签 `0.5.8rc1.post48+kvp.<fp12>`（= `git rev-list --count v0.5.8rc1..<pin>` = 48，PEP 440，不低于真实基线）。#6608（`bcafb0314`）获得与 #6551 相同的祖先门禁。**新**测试（test_lmcache_pin_consistency.py）：处处同一个 pin、40-hex、标签跟随 pin 基线、补丁顺序 4136-先于-5972、旧 pin/标签在历史 CHANGELOG 之外消失。变异：在一个文件中恢复旧 SHA → 2 个测试红，已验证。**仪表盘指标复检（按 ТЗ 的数字）：** Grafana 仪表盘的 PromQL 中出现 117 个 `lmcache_*` 指标名（审阅中的「108」无法用有记录的方法复现——精确计数方法从未在仓库中固定，两个数字都如实记录）。`lmcache/` 中的名称字面量：223（旧 pin）对 224（新基线）——删除 0，新增 1（新 NIXL 连接器的 `lmcache_nixl.` 前缀，本来就在 `lmcache/` 打包范围之外）。交叉核对：匹配 80 / 静态方法「缺失」37 ——两基线**完全相同**，**迁移丢失：0**；37 个静态缺失是名称重建方法的局限（组合名称/后缀），不是迁移回归——规范 OTel→Prometheus 映射（METRICS.md，90 个导出名称）在新基线上未变。仪表盘中的 `vllm:*` 系列来自 vLLM 本身，不受 LMCache pin 影响。
硬件验证状态（新措辞，文档 x3）：
「implemented, unit-tested; hardware validation: C0-C8 passed on the operator's host (old base); new base 07f1c6bb6 pending」。
两个仓库的全套测试（第 15 轮补充，最终）：
* kv-persistence：598 passed，26 skipped
* recipes：        443 passed，5 skipped
### 第 15 轮（C11 过时补丁导入 + 静态导入门禁 + r14 遗留项）
* `279f17e` **P0**（硬件日志 19.11 14:57）：C0-C8 通过，随后 C11（测试收集）以 rc=2 死亡——`ImportError: cannot import name 'IPCCacheServerKey' from 'lmcache.v1.multiprocess.custom_types'`。5972 补丁取自 PR head（10 月 27 日）；上游 c4fb19dd 在该 head **之后**把类移到了 `lmcache.v1.common.custom_types`——补丁能干净应用（fuzz）但**语义上已过时**（「能干净应用」≠「是最新的」）。修复：从真实补丁树**重新生成**补丁（应用到 pin、修正导入、用 git diff 重新导出——未手工编辑 hunk）；SOURCES.md 中 Patch SHA-256 已更新；我们自己 `tests/integration/lmc_protocol_client.py` 中同样的过时导入已修复（它在 try/except 下默默禁用了协议客户端）。**新**测试（test_r15_patch_porting.py）：无任何添加（`^+`）行携带过时路径，5972 携带修正后的路径，SOURCES.md 中每个 Patch SHA-256 与实际字节一致。4136 补丁以同样方式审计：下面的门禁对两个补丁报告 0 个问题。
* `5c54612` **P1**：补丁树静态导入门禁——`implementation/kvpersist/check_patched_imports.py`（审阅中的参考实现，纯 AST，无需 torch/vllm）接入 build-lmcache.sh，紧跟补丁/fingerprint 之后、docker 阶段**之前**。范围：补丁触及的文件 ∪ 五个 CPU 门禁测试 ∪ 其传递性 `tests/...` 导入；**空**范围即拒绝。拒绝消息为 `BUILD REFUSED (stale patch/test import): <file>:<line>: ...`。**新**测试（test_r15_patched_import_gate.py，离线、真实 Python、合成迷你树）：(a) 过时导入 → 拒绝 rc=1，(b) 修正导入 → rc=0，(c) try/except ImportError 中的 fallback 不标记，(d) PEP 420 命名空间包通过，(e) `_proto_gen` / `lmcache.lmcache_*` 豁免，(f) 空文件列表 → 拒绝，+ 接线检查（门禁在 docker 之前被**调用**——注释中的提及不算）。在真实 pin 克隆上验证：修正树 0 问题，旧 5972 恰好 1 个问题。夹具（test_docker_stdin_delivery / test_r9_gpu_step_honesty / test_r11_gates_real_programs）已适配门禁。变异：删除门禁调用 → 接线测试红。
* `ca1d449` **P2**（r14 审阅遗留）：C11/C13 向插件传递 `KVP_LMC_SRC="$LMC_SRC"`（source-tree 防护此前比 C8 弱），并补充缺失的防护测试：分发根目录位于 source_roots **内**（editable 类似场景）→ BUILD REFUSED，通过 assert_installed 和真实 pytest 中的插件（exit 4）验证。变异：禁用防护 → 两个测试都红。
诚实限制（按 ТЗ）：门禁捕获过时的导入**路径/名称**，不捕获行为漂移——失败的补丁测试意味着移植**补丁**，绝不取消选择/跳过/xfail。
硬件验证状态（新措辞，文档 x3）：
「implemented, unit-tested; hardware validation: C0-C8 passed on the operator's host; C9-C16 pending」。
两个仓库的全套测试（第 15 轮最终）：
* kv-persistence：593 passed，26 skipped
* recipes：        443 passed，5 skipped
### 第 14 轮（C8 误拒绝：dist-packages 布局 vs site-packages 子串）
* `d15c5fc` **P0**（硬件日志 19.11 12:52）：C0-C7 通过（r13 在硬件上确认），随后 C8 **错误地**拒绝了正确安装的 wheel——`BUILD REFUSED: lmcache imported from /usr/local/lib/python3.12/dist-packages/lmcache/__init__.py, not site-packages`。vLLM 镜像是 Debian/Ubuntu 布局，pip 安装到 dist-packages；配方启动脚本知道这一点，构建脚本不知道（r11 夹具用了 site-packages 路径，所以测试一直是绿的）。修复：判据按**实质**——scripts/kvp_assert_installed.py 中新的共享 `assert_installed(mods, source_roots)` 通过 importlib.metadata 定位已安装 lmcache 分发根目录，要求每个模块文件位于其**下**（任何布局：site-packages、dist-packages、…），且根目录不在源码树内（$KVP_LMC_SRC/cwd）；拒绝消息带两个路径（file、dist root）。C8 导入共享函数（PYTHONPATH=$KVP_SCRIPTS），pytest 插件使用同一个（惰性 `import pytest`，模块在安装测试依赖前也可用）。**新**测试（真实 python3 -P + 真实插件，带 dist-info/METADATA 的假已安装分发）：(a) site-packages 通过，(b) dist-packages 通过（修复前红：子串拒绝——精确复现硬件日志），(c) 源码树 → BUILD REFUSED，(d) 元数据/模块不匹配 → BUILD REFUSED；同样通过插件（exit 4）。r11 布局测试增加 dist-packages 变体。静态门禁：子串判据已清除（grep 干净），C8 使用共享函数。变异：恢复子串检查 → (b) x3 + lint 红，已验证。
硬件验证状态（按 ТЗ 保留）：
「implemented, unit-tested; hardware validation: C0-C7 passed on the operator's host; C8-C16 pending」。
两个仓库的全套测试（第 14 轮最终）：
* kv-persistence：581 passed，26 skipped
* recipes：        443 passed，5 skipped
### 第 13 轮（C7 的 SIGPIPE：`pip show | head -3` = 静默 rc=120）
* `7bda1bc` **P0**（首次硬件运行，19.11 11:42）：构建通过 C0-C7（wheel 已构建，cuda_ops 仅含 sm_120，四个原生扩展，`pip install` 成功），随后在 C8 之前**静默**死亡（`docker run rc=120`）。原因：`pip show lmcache | head -3`——`head` 关闭管道，`pip show` 写入已关闭的 stdout 并以 120 退出（SIGPIPE，`ERROR: Pipe to stdout was broken`），`pipefail` 下脚本无消息终止（该行**没有** `||`）。BEFORE 行还在已安装时错误地打印 `(not installed)`。与 r12 同类缺陷但在 `$(...)` 之外——r12 的审计和消息遍历器漏掉了普通管道。修复：两行都用 `sed -n '1,3p'`（读取全部输出），`(not installed)` 仅在 `pip show` 真正失败时打印。**新**测试（真实 bash、按标记提取的真实 C7 块、python pip 桩写 ≥200 KB 且在 stdout 关闭时退出 120）：块必须到达 C7 后的标记（修复前红：rc=120——精确复现硬件日志），无错误的 `(not installed)`，真正失败时打印它。验收 lint：_incontainer_build.sh 中无未保护的 `| head` 管道。变异：恢复 `| head -3` → 红，已验证。scripts/ + implementation/ 中所有 `| head` / `| grep -q` / `sed q` 管道已审计——每处均为 fail-soft（`|| true`）、受保护或有界的诊断输出。
硬件验证状态（新措辞，文档 x3）：
「implemented, unit-tested; hardware validation: C0-C7 passed on the operator's host; C8-C16 pending」。
两个仓库的全套测试（第 13 轮最终）：
* kv-persistence：570 passed，26 skipped
* recipes：        443 passed，5 skipped
### 第 12 轮（provenance JSON、C6c 静默失败、C14 顺序）
* `125b571` **P0**：brace 默认值字面量（`${VAR:-{}}` 形式）会给**非空** JSON 多写一个 `}`——bash 在第一个右花括号处就结束参数替换，第二个花括号成了字面量。垃圾数据经 identity.env 流入 provenance.json（`native_extensions` 变成非法 JSON），build-image.sh 在已经成功完成的漫长构建之后崩溃。修复：默认值单独一行赋值（`[ -n "$X" ] || X='{}'`）；此类字面量已全部清除（`grep -rn ':-{' scripts implementation` 为空）。**新**端到端测试（真实程序，无手动替换）：真实 `kvpersist.check_wheel_native` 对含 3 个原生 .so 的假 wheel → 按标记从 _incontainer_build.sh 提取的 C6b 块 → C15 块 → identity.env → 从 build-lmcache.sh 提取的 provenance 块 → `json.loads(provenance.json)`；`native_extensions` 必须是含 lmcache/cuda_ops、lmcache/lmcache_native、lmcache/lmcache_redis 的 JSON 对象。变异：恢复旧行 → 红（JSONDecodeError: Extra data）。
* `6bbc68e` **P1**：`set -Eeuo pipefail` 下 C6c 的静默失败。`.so` 查找用 `unzip`（镜像中**没有**——rc=127 静默退出），cuobjdump 管道在空输出时静默死亡。修复：`.so` 用 python3 zipfile 定位并解压（不依赖 unzip），每个替换管道要么 fail-soft（`|| true`），要么以**明确**的 `BUILD REFUSED` 拒绝（cuobjdump 空输出 → `BUILD REFUSED: cuobjdump produced no architectures` + 原始 `cuobjdump --list-elf` 输出）。**新**测试在真实 bash 下运行真实 C6c 块（按标记提取）：(a) 无 unzip 也能工作（原先 rc=127 静默），(b) cuobjdump 空输出 → 明确拒绝，(c) 仅 sm_89 → `does NOT contain sm_120`。验收遍历器：真实完整脚本的 7 个拒绝场景——每个非零退出必须带 `BUILD REFUSED` / `REGRESSION FAILURE` 消息（它还抓到了 `nvcc --version | tail -1` 的静默死亡，同样已修复）。变异：恢复 unzip 版 C6c → (a)-(c) 红。
* `d4cb10a` **P2**：engine freeze diff（C14）移到测试阶段（C9-C13）**之后**、C15 之前——pytest 安装现在被 diff 覆盖，且该门禁在 `KVP_BUILD_SKIP_TESTS=1` 时也执行。**新**测试用带状态的 pip shim 驱动真实完整脚本：pytest 安装时（测试开）或 wheel 安装时（测试关）变异 numpy 必须拒绝 `BUILD REFUSED: engine packages changed`；干净运行通过。变异：C14 移回 C9 之前 → 红。
* `19f1ded`：r8 真实运行夹具适配新 C6c（shim 中的 python3 zipfile 探测必须真正执行）——夹具适配流水线，门禁不变。
docs/lmcache-build.* 中步骤→测试表格已更新（x3）；措辞保持「implemented, unit-tested; hardware validation pending」。
两个仓库的全套测试（第 12 轮最终）：
* kv-persistence：566 passed，26 skipped
* recipes：        443 passed，5 skipped
### 第 11 轮（参考构建流水线 C0-C16）
* `f6c4312`：`_incontainer_build.sh` 按 C0-C16 顺序重建（baseline freeze → apt/git → 工具链门禁 → 带 constraints 的构建依赖 → 恰好一次 `pip wheel` → wheel 检查（文件 + **两个**原生扩展 + cuobjdump sm_120）→ 安装 → 从 site-packages import-check（`python3 -P`）→ engine freeze diff → 最小测试依赖 → staging 无 lmcache/ → 带新插件 `kvp_assert_installed` 的 staged pytest → 摘要门禁 → 可选 GPU 步骤 → 单引号 identity.env）。主机端：identity.env 严格 source，provenance 字段用独立默认行（旧的 ${VAR:-{}} 会多写一个 `}`），转发 KVP_TORCH_CUDA_ARCH_LIST。
* `c77dc6f`：测试夹具适配新阶段（python3 shim 先剥离 `-P`，C5 的 rm 后重建 wheel；工具链桩；staging 夹具；提取器接受 staged pytest 形式；接线测试要求**每个** pytest 调用都是 staged 形式）。
* docs/lmcache-build.* 中含步骤→测试表格；变异（重复 pip wheel / 旧 brace 默认 / 去掉 -P）全部被抓住。

两个仓库的全套测试（第 11 轮最终）：
* kv-persistence：557 passed，26 skipped
* recipes：        443 passed，5 skipped

### 第 10 轮审阅修复（P0 + P1，一项一提交；行为测试先行）
* **P0-1** `425adec`：容器内阶段现在**先构建 wheel**（构建依赖含 grpcio-tools==1.78.0 → `pip wheel` → wheel 检查 → `pip install --no-deps --force-reinstall` → 通过 `python3 -P` 从 site-packages 做 import-check，打印三条 `__file__` 证明 → pytest）。旧顺序在构建**之前**从 PYTHONPATH=$LMC_SRC 导入 lmcache——但原生模块和 gRPC 桩只在构建后存在，因此阶段总是死于 ModuleNotFoundError("lmcache.lmcache_native")。变异（构建前导入 / PYTHONPATH 指向源码树）为红。
* **P0-2** `c0efd97`：wheel 与镜像门禁要求**两个**原生扩展（cuda_ops*.so **和** lmcache_native*.so——缺后者 LMCache 退化为 CLI-only 模式）；可选的 redis/fs 记入 `native_extensions`；严格 gate 新增 KVP_NATIVE_IMPORT=OK 标记。变异（仅 cuda_ops）为红。
* **P1** `425adec`：TORCH_CUDA_ARCH_LIST 取自项目变量 KVP_TORCH_CUDA_ARCH_LIST（镜像值仅为回退，日志点名覆盖）；identity.env 记录 TORCH_CUDA_ARCH_LIST_USED + cuda_ops_archs（cuobjdump --list-elf 必须含 sm_120，否则 BUILD REFUSED）；provenance.json 从 identity.env 读取 torch_cuda_arch_list / cuda_ops_archs / native_extensions——现在反映真实构建内容。变异（旧的镜像回退）为红。
* **测试补充** `d52ba18`：r8/build-image/live-image 的固定装置适配新的阶段顺序。

两个仓库的全套测试（第 10 轮最终）：
* kv-persistence：549 passed，26 skipped
* recipes：        443 passed，5 skipped

### 第 9 轮审阅修复（P0 + P1，一项一提交；行为测试先行）
* **P0** `20fafcf`：vLLM 镜像没有 git——容器内阶段在第一行（`git config`）以 rc=127 崩溃。修复：在强制 `apt-get update` 后立即 `apt-get install git`（响亮拒绝，apt 尾部可见），`git config` safe.directory 行移到安装之后，`pip wheel` 后用 `git ls-files lmcache`（不含 .py 和 .so）核对 wheel 中 `lmcache/` 的内容——没有 git 时 setuptools_scm file-finder 会静默丢失包数据。外部程序审计表在提交信息中。变异（git config 在安装之上）为红。
* **P1-1** `0ad1f2d`：KVP_BUILD_GPU_TESTS=1 现在传递 `--gpus all`（数组参数）并在 docker run 之前预检 nvidia-runtime；GPU 步骤要求 torch.cuda.is_available() 并像 CPU 门禁一样解析 pytest 摘要——模块级 skip **不**等于通过（skipped != 0 或 passed == 0 → REGRESSION FAILURE 并列出 SKIPPED 行）。仅在真正通过后设置 GPU_REGRESSION_RUN=true。变异（移除 skip 检查 / 移除 --gpus）为红。
* **P1-2** `18e0f5d`：provenance.json 记录**布尔** `gpu_regression_run`（r8 提交承诺但未写入的字段）；identity.env 变量重命名为 GPU_REGRESSION_RUN（主机读取的名称）；三语文档澄清 tests_skipped = 通过 KVP_BUILD_SKIP_TESTS=1 整体跳过，而非 pytest 的 skip。变异（移除字段）为红。

### 第 8 轮审阅修复（P0 + P2，一项一提交；行为测试先行）
* **P0** `03029c2`：GPU 集成套件 `test_cache_server.py`（无 CUDA 时模块级 skip）不再阻塞无 GPU 构建。门禁 = 五个 CPU 文件（skipped==0）；GPU 套件仅在 `KVP_BUILD_GPU_TESTS=1`（--gpus all）时运行；`provenance.json` 记录 `gpu_regression_run`；门禁失败列出 `-rs` 的 SKIPPED 行。五个文件已核查：无 skipif/pytest.skip；仅 test_vllm_mp_adapter 有 `importorskip`（在 vLLM 镜像中可导入）。变异（套件回到门禁）为红。
* **P2-1** `f78b7d0`：root 拥有的构建产物——`trap EXIT` 将 /usr/src/lmcache /kvp-wheels /kvp-work 归还 KVP_HOST_UID:GID（失败时也执行）；build-lmcache.sh 传递 host uid/gid。变异（去掉 trap）为红。
* **P2-2** `29d51cd`：identity.env 中的 GPU_CC 对 shell 安全（`12.0`，而不是 bash 解析为数组的元组 `(12, 0)`）。变异（元组回来）为红。

### 第 6-7 轮审阅修复（P0 + P1，一项一提交；行为测试先行）
* **A-1/A-3/A-4** `68f68c9`：容器内构建阶段从 stdin heredoc 迁移到挂载的**文件**（`scripts/_incontainer_build.sh`）。在操作员机器上复现：`docker run` 没有 `-i` 时 `bash -s` 的 stdin 是**空的**，阶段悄悄消失，脚本在空输出中报「no wheel produced」。docker 桩现在与真正的 docker 行为一致（仅 `-i` 时附带 stdin；argv 中的挂载文件才是真正执行的脚本），失败时输出 docker rc + 工作目录 + pytest-report.txt 最后 20 行。其他 stdin-heredoc 位置已审计（build-image.sh 在 A-2 修复；探测用 -c）。
* **A-2** `9223306` + `6ebaa04`：build-image.sh 的 verify 阶段是挂载**文件**（`scripts/_verify_image.py`），并在记录任何内容**之前**严格校验标记：`KVP_CUDA_OPS_IMPORT=OK`、`KVP_PY_IMPORTS=OK`、`KVP_IDENTITY_FILE=OK`、`KVP_GPU_SMOKE_OK_COUNT == KVP_GPU_COUNT > 0`——旧 heredoc 产生空的 verify.txt 和**虚假成功**。
* **B-1** `8937148`：基础 vLLM 镜像只有一个 pin 文件 `vendor/pinned-base-image.env`。干净克隆**无需** `export IMAGE` 即可构建；`KVP_BASE_IMAGE` 覆盖；构建脚本中 `IMAGE`/`KVP_LMC_IMAGE` 被忽略（带警告）；浮动标签被拒绝，拒绝信息指明 pin 文件。
* **B-2** `049a90f`（kv）+ `71dc08c`（recipes）：custom 镜像 ID **仅**在 verify-gate 之后写入 `live/image`；`IMAGE` 为空时 `start-cache.sh`/`start-all.sh` 与 KV_PERSIST=1 的配方启动器自动取用；失败的 smoke 绝不创建或覆盖该记录。
* **B-3** `4db5b3f`：pin 一致性——digest **只**存在于 pin 文件（build-image.sh 头部硬编码已移除）；交叉检查 mimo-v2.6-pro-hotsplit 的 `tp4.env.example`（无 recipes 检出时明确 skip）。
* **B-4** `10df544`：build-lmcache.sh 预检，每条拒绝附一行「怎么办」（无 docker / 守护进程不可达 / 镜像 pull 体积 / 磁盘空间），README EN/RU/ZH 新增「三条命令从零到运行」并区分基础镜像与 custom 镜像。
* **测试补充** `3cac6c9`：静态 wiring 测试跟随 A-1 的文件迁移；快速开始措辞保持「监控先于缓存」的顺序。

两个仓库的全套测试（第 6-7 轮最终）：
* kv-persistence：533 passed，26 skipped
* recipes：        443 passed，5 skipped

### 第 5 轮审阅修复（P1，一项一提交；行为测试先行）
* **P1-1** `df8f096`：reset 拒绝真实的旧缓存目录（allowlist 不认识 LMCache 适配器真正写入的产物）。以 `fs_l2_adapter.py` / `key_codec.py` 为准：`encode_fs_filename` -> 每个 ObjectKey 一个 `<名称>.data`，临时文件回退为 `final.with_suffix('.tmp')` 或进入配置的 `relative_tmp_dir` 子目录。allowlist 新增 `*.data`、`*.tmp`（窄掩码，不用 `*`）以及从缓存自身 `l2-adapter.rendered.json` 读取的 `relative_tmp_dir` 顶层目录名（无键则不添加）。行为测试（test_reset_legacy_cache_allowlist.py）：无标记的旧缓存无需手动 touch 即可重置；出现一个外来文件即拒绝，未知列表恰为该外来文件；未配置的类 tmp 目录仍被视为外来。变异（移除 `*.data`）为红。
* **P1-2** `c5d75f0`：面向运维的缓存根标记文档 x3（EN/RU/ZH，docs/lmcache-build.* 的 reset 小节）：标记的用途与 start-cache.sh 在初始化时创建；旧缓存的精确流程 `ls -A <KVP_CACHE_ROOT>` + `touch <KVP_CACHE_ROOT>/.kvp-cache-root-marker`（与 reset 拒绝提示逐字一致，提示中亦加入 `ls -A`）；无条件拒绝（$HOME / /root / /home/<user>、检出目录的父目录、`.git` 深度 ≤ 2）。措辞保持「implemented, unit-tested; hardware validation pending」。按本轮规则不写静态词面测试。

两个仓库的全套测试（第 5 轮最终）：
* kv-persistence：515 passed，26 skipped
* recipes：        443 passed，5 skipped

### 第 4 轮审阅修复（P0/P1，一项一提交；行为测试先行）
* **P0-1** `0d20ce6`：CUDA dev 包后缀计算错误（`%.*` 对 torch CUDA `13.0` 输出 `13` → 不存在的 `cuda-cudart-dev-13`，构建总是「BUILD REFUSED」）；缺少 `apt-get update`（vLLM 镜像清空了 apt 列表）；apt 错误被 `>/dev/null 2>&1` 吞掉。修复：`scripts/_cuda_dev_suffix.sh`（唯一真值来源，`major-minor`：13.0→13-0 / 13.0.2→13-0 / 12.8→12-8），安装循环前执行 `apt-get update -y`，任何拒绝都打印 apt 输出的最后 20 行。另 P1：pytest 的空 summary 行现在会给出明确的「pytest summary not found」拒绝。行为测试（test_build_lmcache_cuda_dev.py）提取真实的 in-container apt 代码块并用 stubbed apt-get 运行；后缀通过辅助脚本直接调用验证；`%.*` 突变为红。
* **P0-2** `2493925`：reset 安全回归 — r3 P1-2 与 /mnt//home 封锁一起移除了防护，导致显式 `KVP_CACHE_ROOT=$HOME`（cache.env 中的错字）会清空主目录。修复：显式缓存根必须证明其身份 — `.kvp-cache-root-marker`（由 start-cache.sh 在缓存初始化时创建）或者顶层条目全部属于已知的 LMCache/kvpersist 集合（lmcache-server.log/.pid, l2-adapter.rendered.json, engine-identity.env, index.db, crash-*, objects/, kvp-*, *.bin, *.bin.tmp.<uuid>, .kvp-active-writes）。一律拒绝：$HOME（当前用户和任意 /home/<user> / /root）、checkout 的任意父目录、`.git` 深度不超过 2 的任意目录。拒绝会列出未知条目并提示人工检查后打标记。/mnt/<x>/<dir> 带标记或是已知集合仍然接受。行为测试（test_reset_explicit_root_policy.py 中 6 个用例）修复前为红；已知集合检查突变为红。
* **P0-3** `58a1866`：`--deep` 已存在于 check_image_identity.py，但 verify-image-custom.sh 和 `_kvp_require_custom_image` 调用模块时不带 `--deep`，因此实际启动始终只做 LABEL 检查。修复：两个入口默认执行 deep 路径；`KVP_VERIFY_SHALLOW=1` 是测试台唯一的显式退出开关（与 `KVP_SKIP_IMAGE_CHECK` 同类）。deep 现在还会交叉验证已安装的真实版本（`importlib.metadata.version('lmcache')` 对应 identity 的 wheel_version），对不含 `+kvp.` 后缀的 identity 和元数据不可读时均拒绝。行为测试（test_deep_default_wiring.py）用 docker stub 运行真实的 verify-image-custom.sh（labels 正确，`cat` identity 失败 → rc ≠ 0）；`--deep` 突变为红。
* **杂项** `7ae5464`：恢复 `scripts/_cuda_dev_suffix.sh` 的 exec 位（100755）。

### 第 3 轮审阅修复（P0/P1，一项一提交；行为测试先行）
* **P0-1** `5f45986`：build-image.sh **第一次运行**就失败——Dockerfile heredoc 在计算 `$PR4136_SHA`/`$PR5972_SHA`/`$WHEEL_SHA_ID` **之前**就引用了它们（`set -u` 下的 unbound variable）。已修复：三个 sha256 变量立即在 `cp $WHEEL` 之后计算，删除下方重复块。行为测试（tests/unit/test_build_image_runs.py）用 stub docker + tmp 固定装饰真实跑脚本（KVP_PATCH_DIR/KVP_BUILD_DIR/KVP_IDENTITY_OUT —— 不写入仓库的 live/）；变异检测器恢复有缺陷的顺序并断言确切崩溃。
* **P0-2** `b1afd2e`：git dubious-ownership + wheel 版本固定。容器以 root 运行挂载 host-uid 的 /usr/src/lmcache；git 拒绝读取仓库，且 setuptools_scm 未设 fallback_version → wheel 变成 0.0.0 / 0.1.dev。已修复：`pip wheel` 前 `git config --global --add safe.directory /usr/src/lmcache`；`SETUPTOOLS_SCM_PRETEND_VERSION_FOR_LMCACHE=0.5.7.dev428+kvp.<PATCHED_STATE 前 12 hex>`；`kvpersist/lmc_identity.py` 新增 `compare_wheel_version()`（单一事实来源：裸 upstream nightly 字符串即使精确匹配也被拒）。provenance + 烙入的 identity 文件记录 wheel_version。dubious-ownership 行为测试在该沙箱 SKIP（chown 在 tmpfs 上静默 no-op）；在操作员站将真实运行并证伪该 bug。
* **P0-3** `390b6a7`：构建容器安装 CUDA dev 头文件。vLLM 运行时镜像含有 nvcc + cuda-cudart，但**不含** cuda-cudart-dev / libcusparse-dev / libcusolver-dev / libcublas-dev（vLLM 自己的 Dockerfile 在其 LMCache 源码构建阶段安装后 purge）。按 `torch.version.cuda`（13.0 → 13-0）派生后缀的 `apt-get install -y --no-install-recommends` 四个包；缺失包 **指名** 后中止构建（无 `|| true` —— 这正是产出无 cuda_ops wheel 的根源）。`export CUDA_HOME=/usr/local/cuda`。派生镜像 Dockerfile 保持无 dev 包（测试断言无 apt-get/-dev 字符串）。
* **P1-1** `d7275a5`：捕获 pytest 退出码（不再 `|| true`），跳过数取自 pytest 摘要行（绝非比对 SKIPPED 明细行）。
* **P1-2** `12ccd8e`：重置路径策略 —— 显式 `KVP_CACHE_ROOT` 胜过 `/mnt`/`/home` 一刀切禁令（真实 NVMe 常挂载于 /mnt），前缀比较严格 `/` 边界（根 `…/l2` 不再吞掉同级 `…/l2-old`），`KVP_LIVE_DIR` 供测试暂存（绝不写入仓库 live/）。
* **P1-3** `a2deeaf`：LABEL 之外的深度镜像验证（LABEL 一行即可伪造）：通过 `docker run --entrypoint cat` 读取烙入的 `/etc/kvp-lmcache-identity.json` 并与 `vendor/patches/lmcache` 交叉验证补丁 sha，再经 `docker run --entrypoint python3` 探测 `find_spec('lmcache.cuda_ops')` —— 任何不符在启动前中止。CLI 标志 `--deep`，由 `verify-image-custom.sh` 串联。
* **P1-4** `docs`：诚实措辞「implemented, unit-tested; hardware validation pending」替代关于竞态修复/自定义构建/原生扩展的未验证「verified/works」陈述（EN + RU + ZH）；新增 5b 节「Implementation stages」记录 6 步硬件验证链 —— 仅在真正跑过后才改为「validated on hardware」。

### 第 2 轮审阅修复（P0/P1，一项一提交）
* **P1-1** `87b1083`：恢复 r1 重写时丢失的 `nixl==1.5.2`/`openai`/
  `zstandard`/`lz4` 固定（缺 nixl 时 L2 适配器拒启、缺 openai 时 CLI 挂掉）；
  pin 测试改到新契约。
* **P1-2** `95fa1a8`：构建身份烙入镜像（`/etc/kvp-lmcache-identity.json`，
  基线 + 补丁 SHA-256 + wheel SHA-256）并由门禁校验（MISMATCH → 退出 4）；
  `PATCHED_STATE` 哈希 diff 内容；`pytest -rs` 且 skip==失败；三语文档如实。
* **P0-2** `03fe204`：缺 `cuda_ops*.so` 的 wheel 被拒（无 nvcc 的静默
  fallback 正是 cudaMemcpy error 1 的根源）：nvcc 预检、
  `BUILD_WITH_CUDA=1 TORCH_CUDA_ARCH_LIST=12.0`、wheel 内 .so 检查、
  每卡真实 GPU 冒烟（`--gpus all`）、服务器日志 fallback 警告。
* **P0-3** `4fdff85`/`1678964`：reset-persistent-cache.sh 重写 —— 诊断
  log/pid/rendered-json/crash-* 保留（归档到 live/），符号链接缓存根真正
  清空（resolved-path 遍历 + 余留复查），专用缓存目录确认
  （resolved-path 比较，符号链接 KVP_CACHE_ROOT 可用），拒绝网络文件系统，
  侦测活的 host-MP（死 pid 忽略），完整 7.4 报告。9 测试。
* **P0-1** `a259929`：启动时的自定义镜像强制 —— 原生 vLLM 镜像被
  start-cache.sh（默认 `KVP_LAUNCH_MODE=docker`）和两个 recipe 启动器在
  KV_PERSIST=1 时拒绝（镜像标签 vs 补丁 SHA-256，模型加载前执行，
  `verify-image-custom.sh`）；接受本地构建镜像的裸 image-ID
  （`sha256:<64hex>`）细粒度 pin。13 测试。

### LMCache 集成：两个必需的上游修复 + 缓存重置
* 创建 `vendor/patches/lmcache/`：`4136-mp-retrieve-abort.patch`（retrieve/
  abort 竞态：显式 `LOADING` 生命周期、调度器确认的中止传播到 worker、
  无效 store 完成抑制、中止 ID 去重）、`5972-incomplete-kv-objects.patch`
  （窗口下采样后块可用性检查；含 `null_block_id` 的不完整对象在持久化前
  被拒绝，独立完整的组仍被存储），以及 `SOURCES.md`（固定基线提交 +
  各 PR 源码修订 + SHA-256 校验和）。已确认 #6551 已合并入基线
  （通过 `git merge-base --is-ancestor` 验证，无本地重复实现）。
* `scripts/build-lmcache.sh`（新增）：在固定 vLLM 镜像内可重现地构建自定义
  LMCache；验证基线修订与 #6551 祖先关系；确定性地应用两个补丁（无法应用
  或已被意外应用时响亮失败）；运行 #4136 与 #5972 的聚焦上游回归测试；用
  `--no-build-isolation` 针对固定 PyTorch 构建 wheel；将完整源码身份 +
  wheel SHA-256 记录到 `live/lmcache-build/provenance.json`。
* `scripts/build-image.sh`（新增）：从固定 vLLM digest 构建派生镜像，仅安装
  自定义 LMCache wheel；逐位保留 vLLM/PyTorch/CUDA/Python；将最终 digest
  与运行时身份写入 `live/image-identity.env`；此单一镜像同时服务共享 MP
  缓存服务器与所有模型 worker。
* `scripts/reset-persistent-cache.sh`（新增）：唯一的破坏性操作（一次性
  迁移）。要求 `KVP_RESET_CONFIRM=FULL-RESET`；拒绝不安全路径（`/`、
  home、模型、仓库、越界符号链接）；强制/验证先停止服务；写入
  `live/cache-reset-report-<UTC>.txt`。绝不被 start/stop/restart 调用。
* `docs/lmcache-build.{md,ru.md,zh.md}`（新增）：LMCache 构建身份、自定义
  镜像部署、L1/L2 + 缓存身份 + STORE/RETRIEVE 诊断（「STORE_END 不是持久
  写入的证据」）、安全缓存重置流程、缓存未命中诊断，以及在上游合并
  PR #4136/#5972 后移除两个下游补丁的明确未来迁移流程。

### 第 80 轮审阅修复（诚实指标、状态漂移、生命周期）
* `ask()` 指标由 `ttft_s` 更名为 `request_latency_s`（非流式探针测量的是完整
  请求延迟，而非首 token 时间——诚实命名）；
* `start-all.sh` 导出唯一规范 `LIVE_DIR=$ROOT/live`（recipe 的 `$PWD/live`
  默认值在其他目录启动时会漂移）；`live/image` 在 digest 校验之后写入；
* `stop-all.sh` 也停止 observability 栈；`stop-engine.sh` 先 graceful
  `docker stop --time 30` 再 `rm -f`；
* recipe 启动器在直接启动时也运行共享预检（KVP_PREFLIGHTS_DONE 防止重复）；
* 文档清理：所有对已删除 kv 启动器的引用已替换，容器名和硬件验收日期
  （2026-11-10）已更正；
* 被弱化的测试恢复为真实检查 + 回归测试（任意目录启动不漂移状态）。

## 第 80b 轮（legacy kv 启动器已删除；所有检查均已保留）
* **`run-vllm-with-persist.sh` 已删除**——`start-all.sh` 现在只有一条引擎
  路径（`KVP_ENGINE=recipe`）。`KVP_ENGINE=kv` 诚实地报错退出（没有任何
  东西丢失：共享检查都在 `env.sh` / `hotsplit_env.sh` 中）。
* **旧启动器拥有的每一项检查都经过审计并保留**——三项预检（TCP 可达、
  L2 编解码器匹配、lmcache 版本匹配）、引擎死亡时的缓存服务诊断、GPU
  预检 + 缓存服务 PID 检查、`engine-identity.env` 写入、以及 namespace
  覆盖 consent 门（第 72 轮）全部迁移到 recipe 启动器 / 共享的
  `_kvp_pre_flights`。它们曾经只存在于被删除的脚本中（第 76 轮的
  缺陷类别）。
* 22 个 kv + 5 个 recipes 测试文件已迁移：文本契约检查读取契约并集
  （`_targets.contract_text()` / `_contract.py`），行为测试驱动 recipe
  启动器。Parity 测试（两个启动器）变为引擎 docker 契约测试（一个）。
* kv 378+20，recipes 388+5——全部绿色。

## 第 80 轮（默认引擎 = recipe，硬件验证已通过）
* **硬件运行于 2026-11-10 完整通过**（`test-recovery.sh`
  `VERDICT: PASS`，exit 0）：recipe 路径上的 same-UID 引擎（1000:1000），
  场景 A（仅重启引擎）memory/L1 命中，`cached_tokens: 2560`，TTFT 2.44 秒
  对比冷启动 11.49 秒；场景 B（完全重启）磁盘恢复，带 L2 读取事件和
  缓存服务进程读取的 411 MB。
* **`KVP_ENGINE=recipe` 现在是默认值**（`start-all.sh`）。旧的 kv 启动器
  仅作为显式 legacy 路径 `KVP_ENGINE=kv` 保留到第 80 轮清理将其删除；
  所有共享检查都在 `env.sh` 中，两条路径都会运行。

## 第 79 轮（recipe 路径 same-UID 回归修复、recovery 测试 fail-fast + 诊断）
* **反复出现的 `register_kv_caches` 300 秒超时的根源已在硬件上确认**（审阅者 +
  驱动日志）：委派的 recipe 路径以 ROOT 运行引擎，而主机上的缓存服务以普通用户
  运行——正是这种 UID 错配导致 `CUDA_ERROR_MAP_FAILED`（"Failed to
  open/create interprocess memory file / remote IPC semaphore pool" = EACCES，
  /dev/shm 中 root 所有的 `cuda.shm.*`）。第 45h/48 轮的 same-UID 契约在委派时
  丢失——与第 76/77/78 轮同类缺陷。
* `run-tp4-hotsplit.sh` 现在**默认**以 `$(id -u):$(id -g)` 运行引擎
  （`KVP_SAME_UID=1`，退出用 `KVP_SAME_UID=0`），HOME / HF / XDG / TRITON
  缓存放在 `/tmp`——与 `run-vllm-with-persist.sh` 完全一致。
* recipe 路径的 API 等待现在按缓存服务日志中的新鲜 `Error handling operation`
  **fail-fast**（打印根因；标记在 `docker run` 之前采集，秒级故障也能捕获），
  而不是干等引擎的 300 秒超时。
* `test-recovery.sh`：`api_ready` 同样 fail-fast，并在容器死亡时打印
  `docker logs`（无需手动取证）；场景 B 在 `docker start` 之前运行 CUDA IPC
  预检（正是 B 倒下的那一步）；服务日志的所有读取都用 `grep -a`（NUL 字节会让
  普通 grep 静默跳过匹配）。
* `start-all.sh` 向共享预检传递 same-UID 标志（预检必须验证引擎实际使用的边界）。
* 回归测试：`tests/unit/test_round79_recovery_failfast.py`（kv，5 个测试）+
  `tests/test_round79_same_uid.py`（recipes，3 个测试）——在旧代码上为红色。
  parity allowlist 已更新：`--user` 和 `/tmp` 缓存挂载现在是共享 token（两条
  路径都 same-UID），不再是单侧差异。



