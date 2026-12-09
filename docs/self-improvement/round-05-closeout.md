# 第 5 轮 · 收口轮（main）

- 基线：`a72b0f3`（`origin/main`，#241）；在 R4 补丁基础上叠加 R5 五项收口修复后开单个 PR。
- 工作树：`.worktrees/main-r5-closeout`（分支 `r5-closeout`），会话独占；证据 `r5-evidence/`。

## 做了什么（对应 R4 复盘 §九）

| 项 | 内容 | 关键文件 |
|---|---|---|
| P0-2 / B1 | 新增 `Fs.guard_read_path/1`：写入仍走 `guard_path/1`，只读入口（`Edit.show`）放行「树内 `deps`/`_build` 符号链接」且要求解析后落点在链接目标内；`deps/../x` 仍拒绝 | `lib/newbee/tools/fs.ex`, `lib/newbee/tools/edit.ex` |
| P0-3 / B2 | `render(force)` 入口守卫：普通 `render()` 不得销毁未提交草稿；导航/已消费草稿的站点显式 `render(true)`；seed 两站点保持普通 `render()`（被入口守卫保护） | `priv/web/team-panel.js` |
| P0-3 / B3 | 新增两条 JS 用例：seed 尾随 render 不清草稿；真实「追加轮次」预填字段被盖 `data-initial` 且不算草稿 | `test/web/team-panel.test.js` |
| P1-1 / B4 | `test_helper.exs` 加载时钉住展开后的 tmp 父目录，after_suite 只与它比较 | `test/test_helper.exs` |
| P1-2 | `test_fast` 开头：TMPDIR 不存在则创建，并打印 loadavg 头 | `lib/mix/tasks/newbee/test_fast.ex` |
| P0-1 / B6 | R4 五项（R4P-01/02/04/05/08）+ 上述修复合成单个 PR 落地主干 | 本 PR |

未改语义：写路径（`write/write!/append!/rm/rm_rf`、`Edit.patch` 预检）仍用 `guard_path/1`；`deps` 链接保持只读。

## 验证（全部有日志，见 `r5-evidence/logs/`）

- `mix newbee.test_fast`：9/9 分区 exit=0（agent-dee 116 / environment 149 / llm 189 / tools-tui 257 / web 375 / collaboration 163 / colony 204 / plugins-learning 80 / root 372）。日志头含自动创建的 TMPDIR 与 loadavg（另有一次预检日志证明自动建目录）。
- `mix test.acceptance`：14 passed。
- 定向：`fs_guard_path_scope + workspace_ancestor_repo + fstest + error_contracts` 28 passed；JS 87/87（含新增 B2/B3 两条）。
- 变异：关掉 render 守卫 → B2 用例红；关掉 `captureInitialValues` → B3 用例红；把 `Edit.patch` 预检改走只读守卫 → B1 用例红（证明写拒绝有测试保护）。复原后全绿。
- B4 复现探针（运行中创建 TMPDIR）：修复后 exit=0、无 refusing。
- `mix format --check-formatted` exit=0；`mix compile --warnings-as-errors` exit=0。

## 未覆盖

真 Chrome 复核（沿用 jsdom + 变异自证）、Windows/macOS、读侧无边界（R4P-07）、cwd 漂移（B5）、UI 指标，均不在本 PR 范围。
