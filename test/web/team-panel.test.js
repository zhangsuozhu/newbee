// 定向测试：priv/web/team-panel.js 的两条回归（R2P-04 / R2P-05）。
// 运行：node --test test/web/team-panel.test.js
//
// 不用浏览器也不引入新依赖：这里给一份极简 DOM 替身 + 可控定时器，
// 把 team-panel.js 放进 vm 沙箱里跑。两条用例都做了反向验证
// （去掉守卫/去掉 try → 用例必须红），见 arch-evidence/README。

const test = require("node:test");
const assert = require("node:assert/strict");
const fs = require("node:fs");
const path = require("node:path");
const vm = require("node:vm");

const ROOT = path.resolve(__dirname, "..", "..");
const SOURCE = fs.readFileSync(path.join(ROOT, "priv/web/team-panel.js"), "utf8");

// NodeList 替身：与浏览器一致 —— 有 forEach / length / item / 索引，**没有** some/map。
// 这条约束是 R4 dev 自审加的：arch 版在 `document.querySelectorAll(...).some(...)` 上
// 靠替身返回真数组才通过，在真浏览器里抛 TypeError（团队面板整块失效）。
function nodeList(items) {
  const list = { length: items.length, item: (i) => items[i] ?? null };
  items.forEach((it, i) => { list[i] = it; });
  list.forEach = (fn) => items.forEach(fn);
  list[Symbol.iterator] = () => items[Symbol.iterator]();
  return list;
}

class El {
  constructor(tag) {
    this.tagName = String(tag).toUpperCase();
    this.className = "";
    this.children = [];
    this.parentNode = null;
    this.style = {};
    this.attributes = new Map();
    this.listeners = new Map();
    this._text = "";
    this.value = "";
    this.disabled = false;
    this.id = "";
    this.ownerDocument = null;
    this.classList = {
      add: (...ns) => { ns.forEach((n) => { if (!this._classes().includes(n)) this.className = (this.className + " " + n).trim(); }); },
      remove: (...ns) => { this.className = this._classes().filter((c) => !ns.includes(c)).join(" "); },
      contains: (n) => this._classes().includes(n),
      toggle: (n, on) => { if (on === undefined) on = !this._classes().includes(n); if (on) this.classList.add(n); else this.classList.remove(n); }
    };
  }
  // dataset 与浏览器同构：**只读 getter**（严格模式下 `el.dataset = {}` 抛 TypeError），
  // 成员写入映射到 data-* 属性。
  get dataset() {
    const el = this;
    return new Proxy({}, {
      get(_t, key) {
        if (typeof key !== "string") return undefined;
        const attr = "data-" + key.replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
        return el.attributes.has(attr) ? el.attributes.get(attr) : undefined;
      },
      set(_t, key, v) {
        const attr = "data-" + String(key).replace(/[A-Z]/g, (m) => "-" + m.toLowerCase());
        el.attributes.set(attr, String(v));
        return true;
      },
      has(_t, key) { return typeof key === "string" && el.attributes.has("data-" + key); }
    });
  }
  _classes() { return this.className.split(/\s+/).filter(Boolean); }
  get textContent() { return this.children.length ? this.children.map((c) => c.textContent).join("") : this._text; }
  set textContent(v) { this.children = []; this._text = String(v == null ? "" : v); }
  get innerHTML() { return this._html || ""; }
  set innerHTML(v) {
    // 记录"整体替换"次数：R2P-04 的缺陷就是无条件 body.innerHTML = ""
    this.innerHTMLWrites = (this.innerHTMLWrites || 0) + 1;
    this._html = v;
    if (v === "") { this.children.forEach((c) => (c.parentNode = null)); this.children = []; }
  }
  append(...nodes) { nodes.forEach((n) => this.appendChild(n)); }
  appendChild(n) {
    if (!n) return n;
    if (n.parentNode) n.parentNode.removeChild(n);
    n.parentNode = this;
    if (!n.ownerDocument) n.ownerDocument = this.ownerDocument;
    this.children.push(n);
    return n;
  }
  removeChild(n) { const i = this.children.indexOf(n); if (i >= 0) this.children.splice(i, 1); n.parentNode = null; return n; }
  remove() { if (this.parentNode) this.parentNode.removeChild(this); }
  contains(n) {
    if (n === this) return true;
    return this.children.some((c) => c.contains && c.contains(n));
  }
  setAttribute(k, v) { this.attributes.set(k, String(v)); }
  getAttribute(k) { return this.attributes.has(k) ? this.attributes.get(k) : null; }
  hasAttribute(k) { return this.attributes.has(k); }
  addEventListener(t, f) { this.listeners.set(t, f); }
  focus() { if (this.ownerDocument) this.ownerDocument.activeElement = this; }
  querySelector() { return null; }
  querySelectorAll(sel) {
    // 与浏览器同义的最小实现：支持逗号分隔的 class / 标签名（守卫要看 input/textarea/select）
    const parts = String(sel).split(",").map((s) => s.trim()).filter(Boolean);
    const out = [];
    const matches = (el) =>
      parts.some((p) => (p.startsWith(".") ? el._classes().includes(p.slice(1)) : el.tagName === p.toUpperCase()));
    const walk = (n) => n.children.forEach((c) => { if (matches(c)) out.push(c); walk(c); });
    walk(this);
    return nodeList(out);
  }
}

function makeSandbox({ badLocalStorage } = {}) {
  const doc = {
    activeElement: null,
    hidden: false,
    listeners: new Map(),
    createElement: (t) => { const el = new El(t); el.ownerDocument = doc; return el; },
    addEventListener(t, f) { this.listeners.set(t, f); },
    getElementById: () => null
  };
  doc.body = new El("body");
  doc.body.ownerDocument = doc;
  doc.documentElement = new El("html");
  const store = new Map();
  if (badLocalStorage) store.set("newbee.teamCollapsed", '{"unterminated');
  const localStorage = {
    getItem: (k) => (store.has(k) ? store.get(k) : null),
    setItem: (k, v) => store.set(k, String(v)),
    removeItem: (k) => store.delete(k)
  };
  const timers = [];
  const sandbox = {
    document: doc,
    window: {},
    localStorage,
    console,
    setInterval: (fn, ms) => { timers.push({ fn, ms }); return timers.length; },
    clearInterval: () => {},
    setTimeout: (fn) => { return 0; }, // 不真的等：面板里的 30ms focus 之类不需要
    clearTimeout: () => {},
    __timers: timers,
    __store: store
  };
  sandbox.window = sandbox;
  sandbox.globalThis = sandbox;
  doc.defaultView = sandbox;
  return { sandbox, doc, timers, store };
}

function boot({ badLocalStorage } = {}) {
  const env = makeSandbox({ badLocalStorage });
  vm.createContext(env.sandbox);
  vm.runInContext(SOURCE, env.sandbox, { filename: "team-panel.js" });
  return env;
}

function fakeRpc() {
  const calls = [];
  const rpc = async (method) => {
    calls.push(method);
    if (method === "colony.team.runs") return { runs: [] };
    if (method === "colony.team.templates") return { templates: [] };
    if (method === "colony.team.proposals") return { proposals: [] };
    if (method === "colony.team.sessions") return { groups: [] };
    return {};
  };
  return { rpc, calls };
}

const flush = () => new Promise((r) => setImmediate(r));

// 递归按 class 找全部节点（R4P-05 的测试要按文本挑「⟳ 刷新」）
function findAllByClass(root, cls, out = []) {
  for (const c of root.children) {
    if (c._classes().includes(cls)) out.push(c);
    findAllByClass(c, cls, out);
  }
  return out;
}

// 递归按 class 找节点（面板挂在 document.body 下多层）
function findByClass(root, cls) {
  for (const c of root.children) {
    if (c._classes().includes(cls)) return c;
    const hit = findByClass(c, cls);
    if (hit) return hit;
  }
  return null;
}

test("R2P-05：localStorage 里的坏值不能让 window.NewbeeTeamPanel 消失", () => {
  const env = boot({ badLocalStorage: true });
  const panel = env.sandbox.NewbeeTeamPanel;
  assert.equal(typeof panel, "object", "坏值下团队面板必须仍然导出（改前是 undefined → 按钮永久点不开）");
  assert.equal(typeof panel.open, "function");
  // 坏键应当被清掉，避免每次加载都再抛一次
  assert.equal(env.store.has("newbee.teamCollapsed"), false, "坏键应被清掉");
});

test("R2P-05 反向：坏值下的导出与正常值一致（open() 可用不抛错）", async () => {
  const env = boot({ badLocalStorage: true });
  const { rpc } = fakeRpc();
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  assert.doesNotThrow(() => env.sandbox.NewbeeTeamPanel.open("runs"));
});

test("R2P-04：正在编辑时，8s 轮询不得重绘面板（草稿与焦点必须保住）", async () => {
  const env = boot();
  const { rpc } = fakeRpc();
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("runs");
  await flush();

  const body = findByClass(env.doc.body, "tp-body");
  assert.ok(body, "面板应已渲染出 .tp-body");

  // 模拟用户打开内联表单并输入
  const form = new El("div");
  form.className = "tp-inline-form";
  form.ownerDocument = env.doc;
  const ta = new El("textarea");
  ta.ownerDocument = env.doc;
  ta.value = "ABC";
  form.appendChild(ta);
  body.appendChild(form);
  ta.focus();
  assert.equal(env.doc.activeElement, ta);

  const writesBefore = body.innerHTMLWrites || 0;

  // 找到 8s 轮询定时器并手动触发一次（不真的等 8 秒）
  const poll = env.timers.find((t) => t.ms === 8000);
  assert.ok(poll, "应注册 8s 轮询");
  await poll.fn();
  await flush();

  assert.ok(body.contains(ta), "正在编辑的输入节点必须仍然挂在面板里（不能被整块替换掉）");
  assert.equal(ta.value, "ABC", "草稿内容必须保留");
  assert.equal(env.doc.activeElement, ta, "焦点必须保留");
  assert.equal((body.innerHTMLWrites || 0), writesBefore, "编辑期间不得写 body.innerHTML");
});

test("R4P-05：正在编辑时，手动刷新 ⟳ 也不得清掉草稿", async () => {
  const env = boot();
  const { rpc } = fakeRpc();
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("runs");
  await flush();

  const body = findByClass(env.doc.body, "tp-body");
  const form = new El("div");
  form.className = "tp-inline-form";
  form.ownerDocument = env.doc;
  const ta = new El("textarea");
  ta.ownerDocument = env.doc;
  ta.value = "ABC 未提交的草稿";
  form.appendChild(ta);
  body.appendChild(form);
  ta.focus();

  const writesBefore = body.innerHTMLWrites || 0;
  const refresh = findAllByClass(env.doc.body, "tp-iconbtn").find((x) => x.textContent === "⟳");
  assert.ok(refresh, "面板右上角必须有刷新按钮");
  await refresh.listeners.get("click")();
  await flush();

  assert.ok(body.contains(ta), "刷新后正在编辑的输入节点必须仍在（旧实现会整块替换）");
  assert.equal(ta.value, "ABC 未提交的草稿", "草稿内容必须保留");
  assert.equal(body.innerHTMLWrites || 0, writesBefore, "有草稿时刷新不得写 body.innerHTML");
});

test("R4P-05：焦点不在表单里但有未提交值，刷新同样不得清掉草稿", async () => {
  const env = boot();
  const { rpc } = fakeRpc();
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("runs");
  await flush();

  const body = findByClass(env.doc.body, "tp-body");
  const ta = new El("textarea");
  ta.ownerDocument = env.doc;
  ta.value = "打了字但焦点跑到别的窗口";
  body.appendChild(ta);
  env.doc.activeElement = null; // 用户切走了

  const refresh = findAllByClass(env.doc.body, "tp-iconbtn").find((x) => x.textContent === "⟳");
  await refresh.listeners.get("click")();
  await flush();

  assert.ok(body.contains(ta), "有未提交值时，即使失焦也不能被刷新清掉");
  assert.equal(ta.value, "打了字但焦点跑到别的窗口");
});

test("R4P-05 反向：草稿清空后刷新必须照常重绘（守卫不能冻住面板）", async () => {
  const env = boot();
  const { rpc } = fakeRpc();
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("runs");
  await flush();

  const body = findByClass(env.doc.body, "tp-body");
  const ta = new El("textarea");
  ta.ownerDocument = env.doc;
  ta.value = "";
  body.appendChild(ta);

  const writesBefore = body.innerHTMLWrites || 0;
  const refresh = findAllByClass(env.doc.body, "tp-iconbtn").find((x) => x.textContent === "⟳");
  await refresh.listeners.get("click")();
  await flush();

  assert.ok((body.innerHTMLWrites || 0) > writesBefore, "没有草稿时刷新必须真的重绘");
});

test("R2P-04 反向：没有编辑时轮询照常刷新（守卫不能把面板冻住）", async () => {
  const env = boot();
  const { rpc } = fakeRpc();
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("runs");
  await flush();

  const body = findByClass(env.doc.body, "tp-body");
  const writesBefore = body.innerHTMLWrites || 0;

  const poll = env.timers.find((t) => t.ms === 8000);
  await poll.fn();
  await flush();

  assert.ok((body.innerHTMLWrites || 0) > writesBefore, "无编辑时轮询必须真的重绘（否则待办就不再及时）");
});

function bootWorkbench(handlers, workbench = {}) {
  const env = boot();
  El.prototype.replaceChildren = function(...nodes) {
    this.children.slice().forEach(node => this.removeChild(node));
    this.append(...nodes);
  };
  const source = fs.readFileSync(path.join(ROOT, "priv/web/team-workbench.js"), "utf8");
  vm.runInContext(source, env.sandbox, {filename: "team-workbench.js"});
  const rpc = async (method, payload) => handlers[method] ? handlers[method](payload) : fakeRpc().rpc(method);
  const panel = env.sandbox.NewbeeTeamPanel;
  panel.init({rpc, workbench: {
    session: () => ({id: "origin"}), join() {}, joinProject() {}, createGroup() {}, ...workbench
  }});
  panel.openWorkbench();
  return {env, panel, body: findByClass(env.doc.body, "tp-body")};
}

function workRow(action, state = "review") {
  return {id: "work", title: "可验收成果", kind: "conversation", state, action, target: {session_id: "origin"}};
}

test("顶栏新建入口保存目标，拒绝并发提交，并可打开原任务", async () => {
  const routed = [];
  const created = [];
  let rejectCreate;
  const {env, panel, body} = bootWorkbench({"team.workbench": () => ({
    queues: {attention: [workRow("stop_work")]}, counts: {attention: 1}
  })}, {
    navigate: async item => routed.push(item),
    create: value => { created.push(value); return new Promise((_, reject) => { rejectCreate = reject; }); }
  });
  await flush();
  assert.equal(panel.hasWorkbench(), true);
  const row = findByClass(body, "tw-row");
  assert.match(row.textContent, /可验收成果.*待验收/);
  await findByClass(row, "tw-row-main").onclick();
  assert.equal(routed[0].target.session_id, "origin");
  findByClass(env.doc.body, "tw-new").onclick();
  const choice = body.children.find(node => node._classes().includes("tw-choice") && node.children[0].textContent === "任务");
  choice.onclick();
  const form = findByClass(body, "tw-start");
  const goal = findByClass(form, "tp-textarea");
  goal.value = "要交付的结果";
  goal.oninput();
  const first = form.onsubmit({preventDefault() {}});
  await form.onsubmit({preventDefault() {}});
  assert.equal(created.length, 1);
  assert.equal(created[0].goal, goal.value);
  rejectCreate(new Error("工作区暂时不可用"));
  await first;
  assert.equal(goal.value, "要交付的结果");
  assert.equal(findByClass(form, "tw-feedback").textContent, "工作区暂时不可用");
});

test("移除需要确认，保留在已移除列表并按原 ID 恢复", async () => {
  let removed = false;
  const changes = [];
  const {body} = bootWorkbench({
    "team.workbench": () => ({
      counts: removed ? {removed: 1} : {history: 1},
      queues: removed ? {removed: [workRow("restore_work", "removed")]} : {history: [workRow("remove_work", "delivered")]}
    }),
    "conversation.work.delete": payload => { changes.push(payload); removed = true; },
    "conversation.work.restore": payload => { changes.push(payload); removed = false; }
  });
  await flush();
  const filter = name => findByClass(body, "tw-filters").children.find(node => node.textContent.startsWith(name)).onclick();
  const manage = () => findByClass(body, "tw-manage").onclick();
  const confirm = () => findByClass(body, "tp-btn-danger").onclick();
  filter("历史");
  manage();
  assert.match(body.textContent, /可恢复/);
  assert.equal(changes.length, 0);
  await confirm();
  filter("已移除");
  assert.match(findByClass(body, "tw-row").textContent, /恢复记录/);
  manage();
  await confirm();
  assert.equal(changes.length, 2);
  assert.ok(changes.every(p => p.workId === "work" && p.sessionId === "origin"));
  assert.equal(removed, false);
});


test("侧栏解散快捷入口复用团队列表的确认和保留会话参数", async () => {
  const changes = [];
  let groups = [{group_id: "g", coordinator_session_id: "owner", title: "原团队", status: "running"}];
  const {panel, body} = bootWorkbench({
    "team.workbench": () => ({groups, counts: {}, queues: {}}),
    "group.delete": attrs => { changes.push(attrs); groups = []; }
  });
  await flush();
  assert.equal(await panel.openTeamAction("hive", "g"), true);
  assert.match(body.textContent, /保留原会话和项目文件/);
  assert.equal(changes.length, 0);
  await findByClass(body, "tp-btn-danger").onclick();
  assert.equal(changes.length, 1);
  assert.equal(changes[0].groupId, "g");
  assert.equal(changes[0].sessionId, "owner");
  assert.equal(changes[0].keepSessions, true);
  assert.equal(await panel.openTeamAction("hive", "g"), false);
});


test("模板项目从推进中移除，再恢复为历史记录，不触发开工", async () => {
  let phase = "active";
  const actions = [];
  const run = {id: "run-acct", title: "记账小程序·持续优化", kind: "team", target: {colony_id: "project-colony"}};
  const snapshot = () => ({
    queues: { [phase]: [{...run, queue: phase,
      state: phase === "active" ? "working" : phase === "removed" ? "removed" : "stopped",
      action: phase === "removed" ? "restore_run" : "remove_run"}] },
    counts: { [phase]: 1 }
  });
  const {body} = bootWorkbench({
    "team.workbench": snapshot,
    "colony.team.run.remove": payload => { actions.push(["remove", payload]); phase = "removed"; },
    "colony.team.run.restore": payload => { actions.push(["restore", payload]); phase = "history"; },
    "colony.team.run.start": () => { assert.fail("恢复记录不应开工"); }
  });
  await flush();
  findByClass(body, "tw-filters").children.find(node => node.textContent.startsWith("推进中")).onclick();
  assert.match(findByClass(body, "tw-row").textContent, /模板项目.*移除项目/);
  findByClass(body, "tw-manage").onclick();
  assert.match(body.textContent, /原会话、成果和项目文件会保留/);
  assert.equal(actions.length, 0);
  await findByClass(body, "tp-btn-danger").onclick();
  assert.match(findByClass(body, "tw-row").textContent, /恢复项目/);
  findByClass(body, "tw-manage").onclick();
  await findByClass(body, "tp-btn-danger").onclick();
  assert.match(findByClass(body, "tw-row").textContent, /已结束.*移除项目/);
  assert.deepEqual(actions.map(([action, p]) => [action, p.runId, p.colonyId]), [
    ["remove", run.id, "project-colony"], ["restore", run.id, "project-colony"]
  ]);
});

test("R5/B2：seed 尾随 render() 不得清掉另一处未提交草稿", async () => {
  const env = boot();
  const calls = [];
  const rpc = async (m) => { calls.push(m);
    if (m === "colony.team.runs") return { runs: [] };
    if (m === "colony.team.templates") return { templates: [{ id: "t1", name: "产研团队", roles: [], stages: [] }] };
    if (m === "colony.team.proposals") return { proposals: [] };
    if (m === "colony.team.sessions") return { groups: [] };
    return {}; };
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("templates");
  await flush(); await flush();
  const body = findByClass(env.doc.body, "tp-body");
  const ta = new El("textarea");
  ta.ownerDocument = env.doc;
  ta.value = "用户还没提交的草稿";
  body.appendChild(ta);
  env.doc.activeElement = null;
  const seedBtn = findAllByClass(env.doc.body, "tp-btn").find((x) => (x.textContent || "").includes("安装产研团队"));
  assert.ok(seedBtn, "必须找到安装产研团队按钮");
  await seedBtn.listeners.get("click")();
  await flush(); await flush();
  assert.ok(body.contains(ta), "装模板不得清掉未提交草稿（入口守卫会被尾随 render 绕过）");
  assert.equal(ta.value, "用户还没提交的草稿");
});

test("R5/B3：captureInitialValues 给真实预填字段盖初值（追加轮次=2 不算草稿）", async () => {
  const run = { id: "r1", colony_id: "c1", name: "测试项目", round: 1, status: "halted", template: { name: "产研团队", stages: [] } };
  const detail = { run, stages: [], current_task: {}, members: [] };
  const env = boot();
  const rpc = async (m) => {
    if (m === "colony.team.runs") return { runs: [run] };
    if (m === "colony.team.templates") return { templates: [] };
    if (m === "colony.team.proposals") return { proposals: [] };
    if (m === "colony.team.sessions") return { groups: [] };
    if (m === "colony.team.run.view") return detail;
    return {}; };
  env.sandbox.NewbeeTeamPanel.init({ rpc, notify: () => {}, openSession: () => {} });
  env.sandbox.NewbeeTeamPanel.open("runs");
  await flush(); await flush();
  const body = findByClass(env.doc.body, "tp-body");
  const findText = (sub) => findAllByClass(body, "tp-btn").find((x) => (x.textContent || "").includes(sub));
  const openBtn = findText("查看详情") || findText("去处理");
  assert.ok(openBtn, "必须能展开详情");
  await openBtn.listeners.get("click")();
  await flush(); await flush();
  const extBtn = findText("提高预算并继续");
  assert.ok(extBtn, "halted 项目必须有提高预算按钮");
  await extBtn.listeners.get("click")();
  await flush();
  const input = (function walk(el) {
    if (el.tagName === "INPUT") return el;
    for (const c of el.children) { const hit = walk(c); if (hit) return hit; }
    return null;
  })(body);
  assert.ok(input, "追加轮次表单必须有数字输入框");
  assert.equal(input.value, "2");
  assert.equal(input.getAttribute("data-initial"), "2", "captureInitialValues 必须给预填字段盖初值");
  env.doc.activeElement = null;
  const wb = body.innerHTMLWrites || 0;
  const refresh = findAllByClass(env.doc.body, "tp-iconbtn").find((x) => x.textContent === "⟳");
  await refresh.listeners.get("click")();
  await flush();
  assert.ok((body.innerHTMLWrites || 0) > wb, "只有预填初值时刷新必须重绘");
});
