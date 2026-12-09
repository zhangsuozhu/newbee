# r5-evidence · 第 5 轮收口轮证据

基线 `a72b0f3`（origin/main #241）上的 R4 补丁 + R5 修复。工作树 `.worktrees/main-r5-closeout`（分支 `r5-closeout`）。

## 日志

- `01-b1-after.log` B1 探针：deps 只读放行/写拒绝/逃逸拒绝
- `02-real-form-draft-r5.log` 真实表单草稿（seed 后保留）
- `03-js-with-b2b3.log`/`06`/`07`/`08` JS 迭代过程（08 为最终 87/87）
- `04`/`05` 早期变异（被新用例取代），`09`/`10` 最终变异 A/F，`18`/`20` B1 变异
- `11-targeted-r5.log` 定向 14 passed；`23-targeted-final.log` 28 passed
- `12-tmpdir-after-fix.log` B4 修复后 exit=0
- `13-testfast-preflight.log` 预检自动建 TMPDIR（中途被终止，仅作过程证据）
- `14-testfast-full.log` **最终门禁 9/9 exit=0**
- `15-acceptance.log` 14 passed；`16-format`/`17-js-nojsdom`/`21`/`22`/`24` 最终检查
- `19-b1-strengthened.log` 强化后的 B1 用例通过

探针：`probes/p-r5-b1.exs`、`probes/p-r5-real-draft.js`（jsdom，依赖 /tmp/pmr3-js/node_modules/jsdom 仅作探针，不进产品测试）。
提交状态：PR 分支 `r5-closeout`，推送到 `origin`（zhangsuozhu/newbee）开单个 PR 到 `main`。
