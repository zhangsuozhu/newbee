// pP-real-draft-jsdom.js — 评审独立探针：用「真实表单草稿」而不是手工 textarea，
// 验证 load(true) 之后的 render() 是否真的绕过入口守卫、丢掉用户正在编辑的目标。
// 场景：模板页 → 点「🚀 用此模板开项目」展开真实表单 → 在「项目目标」里打字 → 失焦 →
//       点「⚡ 安装产研团队」（其 handler 尾部 `await load(true); render();`）。
// 用法：node pP-real-draft-jsdom.js <tree>
const fs = require("fs");
const path = require("path");
const { JSDOM } = require("/tmp/pmr3-js/node_modules/jsdom");

const tree = process.argv[2];
const src = fs.readFileSync(path.join(tree, "priv/web/team-panel.js"), "utf8");
const template = {
  id: "tpl-1",
  name: "产研团队",
  description: "内置模板",
  roles: [{ key: "pm", name: "产品经理", duty: "需求" }],
  stages: [{ name: "规划" }, { name: "实现" }],
  max_rounds: 3
};
const dom = new JSDOM("<!doctype html><html><body></body></html>", {
  runScripts: "outside-only", pretendToBeVisual: true, url: "https://localhost/"
});
const { window } = dom;
const calls = [];
const rpc = async (m) => {
  calls.push(m);
  if (m === "colony.team.runs") return { runs: [] };
  if (m === "colony.team.templates") return { templates: [template] };
  if (m === "colony.team.proposals") return { proposals: [] };
  if (m === "colony.team.sessions") return { groups: [] };
  if (m === "colony.team.template.seed") return { template };
  return {};
};
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const errors = [];
window.addEventListener("error", (e) => errors.push(String(e.message)));
window.eval(src);
const TP = window.NewbeeTeamPanel;
const txt = (t) => Array.from(window.document.querySelectorAll("button")).find((b) => (b.textContent || "").includes(t));

(async () => {
  const out = { probe: "jsdom-real-form", tree: tree };
  TP.init({ rpc, notify: () => {}, openSession: () => {} });
  TP.open("templates");
  await sleep(300);

  const startBtn = txt("用此模板开项目");
  out.start_btn_found = !!startBtn;
  if (startBtn) startBtn.click();
  await sleep(100);
  const goal = window.document.querySelector(".tp-inline-form .tp-textarea");
  out.form_opened = !!goal;
  if (!goal) { console.log("RESULT:" + JSON.stringify(out)); process.exit(0); }

  goal.value = "给团队写一个真实验收目标（未提交）";
  goal.focus();
  window.document.body.focus();
  goal.blur();
  out.draft_before = goal.value;

  // 站点：⚡ 安装产研团队（`await load(true); render();`）
  const seed = txt("安装产研团队");
  out.seed_found = !!seed;
  if (seed) seed.click();
  await sleep(700);

  const after = window.document.querySelector(".tp-inline-form .tp-textarea");
  out.form_after = !!after;
  out.draft_after = after ? after.value : null;
  out.draft_kept = !!after && after.value === out.draft_before;
  out.errors = errors;
  console.log("RESULT:" + JSON.stringify(out));
  process.exit(0);
})().catch((e) => { console.log("ERR:" + e.message); process.exit(1); });
