/* The workbench reads durable records and calls the owning feature for changes. */
(() => {
  "use strict";
  const labels = {
    review: "待验收", confirm: "待确认交付", answer: "待答复", approval: "待审批",
    blocked: "需处理阻塞", queued: "排队中", working: "推进中", delivered: "已交付",
    finished: "已完成", stopped: "已结束", removed: "已移除"
  };
  const kinds = {conversation: "会话任务", team: "模板项目", proposal: "组建提案", colony: "蜂群任务", hive: "会话协作任务", remote_task: "跨机任务"};
  const queues = {attention: "待处理", active: "推进中", history: "历史", removed: "已移除"};
  const actions = {
    stop_work: ["停止任务", "结束这项工作并转入历史。已产生的会话与成果会保留。"],
    remove_work: ["移除记录", "从历史列表移到「已移除」。可恢复，原会话和项目文件会保留。"],
    restore_work: ["恢复记录"],
    remove_run: ["移除项目", "未结束的项目任务会被取消，不再派发后续阶段。原会话、成果和项目文件会保留；已发生的改动不会撤回。可恢复项目记录，不会自动重启。"],
    restore_run: ["恢复项目", "恢复到历史列表，不会重新派发任务。"],
    archive_template: ["移除模板", "移到「已移除」，可随时恢复。已有项目可继续运行。"],
    restore_template: ["恢复模板"],
    cancel_colony_task: ["取消任务", "结束该蜂群任务并转入历史。"],
    cancel_hive_task: ["取消任务", "取消此工作项，任务和执行会话仍保留在历史中。"],
    cancel_remote_task: ["取消任务", "撤回这张任务票据，不会中断已运行的远端执行。票据保留在历史中。"],
    dissolve_hive: ["解散团队", "移除协作看板及组内聊天，保留原会话和项目文件。有未结束的工作项时不能解散。"],
    dissolve_colony: ["解散蜂群", "停止这个蜂群的工作并撤销群成员访问。项目文件会保留。"],
    dissolve_remote: ["解散跨机群", "删除这个跨机群以及它的聊天、任务票据和共享记录。此操作无法恢复。"],
    disconnect_remote: ["移除连接", "从本机移除群连接及本地缓存，远端群继续保留。"]
  };
  const creationTypes = [
    ["task", "任务", "委托给当前会话，或放进一个团队"],
    ["colony", "蜂群", "管理本地或跨设备的执行成员"],
    ["hive", "会话协作组", "用当前会话建立协作看板"],
    ["remote", "跨机协作群", "建立跨机器协作并生成加群码"],
    ["proposal", "组建提案", "让团队主理人起草角色与流程，供你审批"],
    ["template", "内置团队模板", "安装可直接使用的产研团队模板"]
  ];

  function element(tag, cls, text) {
    const node = document.createElement(tag);
    if (cls) node.className = cls;
    if (text != null) node.textContent = text;
    return node;
  }
  function button(text, action, cls = "tp-btn tp-btn-sm") {
    const node = element("button", cls, text);
    node.type = "button";
    node.onclick = action;
    return node;
  }
  function commandId() {
    return globalThis.crypto?.randomUUID?.() || `workbench-${Date.now()}-${Math.random().toString(36).slice(2)}`;
  }

  function build({rpc, session, navigate, create, join, joinProject, createGroup, changed, renderAgain, showView, report, templates, refreshTemplates, refreshRuns, templateDetails}) {
    let snapshot = null;
    let request = null;
    let bucket = "attention";
    let showArchivedTemplates = false;
    let query = "";
    let error = "";
    let draft = null;
    let confirmAction = null;
    let pending = false;

    async function refresh() {
      if (request) return request;
      request = (async () => {
        try {
          snapshot = await rpc("team.workbench", {});
          error = "";
        } catch (e) {
          error = e?.message || "工作台暂时不可用";
        }
      })().finally(() => { request = null; });
      return request;
    }

    async function afterChange(kind) {
      if (request) await request;
      const reload = [refresh()];
      if (kind === "template") reload.push(refreshTemplates());
      if (kind === "team") reload.push(refreshRuns());
      await Promise.allSettled(reload);
      if (changed) Promise.resolve().then(changed).catch(() => {});
    }

    function groups() {
      return [
        ...(snapshot?.groups || []).map(group => ({kind: "hive", id: group.group_id, title: group.title,
          target: {session_id: group.coordinator_session_id, group_id: group.group_id, revision: group.revision},
          label: `会话协作组 · ${group.member_count || 0} 位成员 · ${group.task_count || 0} 项任务`,
          action: "dissolve_hive", canCreate: group.status === "running"})),
        ...(snapshot?.colonies || []).map(colony => ({kind: "colony", id: colony.id, title: colony.name,
          target: {colony_id: colony.id}, label: "蜂群 · 成员、任务与成果",
          action: "dissolve_colony", canCreate: true})),
        ...(snapshot?.remote || []).map(group => ({kind: "remote", id: group.id, title: group.name,
          target: {group_id: group.id}, label: `跨机群 · ${group.device_count || 0} 台设备`,
          action: group.remote ? "disconnect_remote" : "dissolve_remote", canCreate: !group.remote}))
      ];
    }

    function openCreate(type = "choose", preset = {}) {
      if (pending) return;
      confirmAction = null;
      draft = {type, context: session(), goal: "", name: "", mode: "single", template: "", destination: "", artifact: "", ...preset};
      renderAgain();
    }

    function leaveTransient() {
      if (pending || (!draft && !confirmAction)) return false;
      draft = null;
      confirmAction = null;
      renderAgain();
      return true;
    }

    function inputField(form, item, key, label, options = {}) {
      const wrapper = element("label", "tw-field");
      wrapper.append(element("span", "tp-label", label));
      const field = options.multiline ? element("textarea", "tp-textarea") : element("input", "tp-input");
      field.id = `team-workbench-${key}`;
      field.value = item[key];
      field.maxLength = options.maxLength || 2000;
      field.required = options.required !== false;
      field.placeholder = options.placeholder || "";
      field.oninput = () => { item[key] = field.value; };
      wrapper.append(field);
      form.append(wrapper);
      return field;
    }

    function selectField(form, label, choices, value, update) {
      const wrapper = element("label", "tw-field");
      wrapper.append(element("span", "tp-label", label));
      const field = element("select", "tp-input");
      field.setAttribute("aria-label", label);
      for (const [key, text] of choices) {
        const option = element("option", "", text);
        option.value = key;
        field.append(option);
      }
      field.value = choices.some(([key]) => key === value) ? value : (choices[0]?.[0] || "");
      field.onchange = () => update(field.value);
      wrapper.append(field);
      form.append(wrapper);
      return field;
    }

    function drawTaskFields(form, item) {
      const destinations = groups().filter(group => group.canCreate);
      const groupKey = group => `${group.kind}:${group.id}`;
      selectField(form, "任务位置", [["", "当前会话"], ...destinations.map(group => [groupKey(group), `${group.title}（${group.label.split(" · ")[0]}）`])],
        item.destination, value => { item.destination = value; renderAgain(); });
      const destination = destinations.find(group => groupKey(group) === item.destination);
      if (item.destination && !destination) {
        form.append(element("p", "tw-feedback", "该团队已不可用，请重新选择任务位置。"));
      }
      if (destination) inputField(form, item, "name", "任务名称", {maxLength: 80});
      inputField(form, item, "goal", destination ? "任务目标" : "工作目标", {multiline: true, placeholder: "填写目标、交付物和验收要求"});
      if (!destination) {
        selectField(form, "执行方式", [["single", "单项委托"], ["project", "项目分工"], ["project_remote", "跨设备分工"], ["template", "阶段模板"]],
          item.mode, value => { item.mode = value; renderAgain(); });
        if (item.mode === "template") {
          const choices = templates().filter(template => !template.archived).map(template => [template.id, template.name]);
          item.template = selectField(form, "团队模板", choices, item.template, value => { item.template = value; }).value;
          if (!choices.length) form.append(element("p", "tw-meta", "可从「新建」安装内置团队模板。"));
        }
      }
      if (destination?.kind === "hive") {
        inputField(form, item, "artifact", "验收文件（项目内相对路径）", {maxLength: 512, placeholder: "例如 report.md"});
      }
      return destination;
    }

    async function createRecord(item, destination) {
      if (item.destination && !destination) throw new Error("该团队已不可用，请重新选择任务位置");
      const name = item.name.trim();
      const goal = item.goal.trim();
      const artifact = item.artifact.trim();
      const signature = JSON.stringify([item.type, name, goal, item.mode, item.template, item.destination, artifact]);
      if (item.signature !== signature) {
        item.signature = signature;
        item.commandId = commandId();
      }
      if (item.type === "template") return rpc("colony.team.template.seed", {});
      if (item.type === "proposal") return rpc("colony.team.proposal.start", {goal});
      if (item.type === "colony") return rpc("colony.create", {name, goal, cwd: item.context?.cwd});
      if (item.type === "hive") {
        if (!item.context?.id) throw new Error("请先打开要加入协作组的会话");
        return rpc("group.create", {title: name, goal, sessionId: item.context.id, commandId: item.commandId});
      }
      if (!destination) {
        if (!item.context?.id || session()?.id !== item.context.id) throw new Error("当前会话已切换，请重新打开新建表单");
        if (!goal) throw new Error("请填写工作目标");
        if (item.mode === "template" && !item.template) throw new Error("请先安装团队模板");
        return create({goal, mode: item.mode, template: item.template, context: item.context});
      }
      const {colony_id, group_id, revision, session_id} = destination.target;
      if (!name || !goal) throw new Error("请填写任务名称和目标");
      if (destination.kind === "colony") return rpc("colony.task.create", {colonyId: colony_id, title: name, description: goal});
      if (destination.kind === "remote") return rpc("xgroup.task.create", {groupId: group_id, title: name, description: goal, idempotencyKey: item.commandId});
      if (!artifact) throw new Error("请填写验收文件的相对路径");
      return rpc("hive.task.create", {groupId: group_id, sessionId: session_id, expectedRevision: revision, commandId: item.commandId,
        title: name, description: goal, acceptance: [{kind: "file_exists", path: artifact}]});
    }

    function drawCreate(body) {
      const item = draft;
      const back = button(item.type === "choose" ? "返回" : "返回新建选项", () => {
        if (pending) return;
        if (item.type === "choose") leaveTransient();
        else openCreate();
      }, "tp-btn tp-btn-ghost");
      back.disabled = pending;
      body.append(back);
      if (item.type === "choose") {
        body.append(element("h2", "tp-section-title tw-section", "新建"));
        for (const [type, label, description] of creationTypes) {
          const choice = button("", () => {
            if (type === "remote") { draft = null; showView("connections"); createGroup(); }
            else openCreate(type);
          }, "tp-card tw-row-main tw-choice");
          choice.append(element("strong", "", label), element("span", "tw-meta", description));
          body.append(choice);
        }
        return;
      }

      const title = creationTypes.find(([type]) => type === item.type)?.[1];
      const form = element("form", "tp-inline-form tw-start");
      form.append(element("h2", "tp-section-title", `新建${title}`));
      let destination;
      if (item.type === "task") destination = drawTaskFields(form, item);
      if (item.type === "proposal") inputField(form, item, "goal", "团队目标", {multiline: true});
      if (item.type === "hive" || item.type === "colony") {
        inputField(form, item, "name", "团队名称", {maxLength: 80});
        inputField(form, item, "goal", "团队目标", {multiline: true, required: false});
      }
      if (item.type === "template") form.append(element("p", "tw-meta", "内置模板包含产品、设计、架构、开发和测试阶段。"));
      const submit = element("button", "tp-btn tp-btn-primary", item.type === "template" ? "安装模板" : "确认新建");
      submit.type = "submit";
      submit.disabled = pending;
      const feedback = element("div", "tw-feedback", item.error);
      feedback.setAttribute("role", "status");
      form.append(submit, feedback);
      form.onsubmit = async event => {
        event.preventDefault();
        if (pending) return;
        pending = submit.disabled = back.disabled = true;
        feedback.textContent = "正在提交…";
        try {
          await createRecord(item, destination);
          await afterChange(item.type);
          draft = null;
          const newQueue = item.type === "proposal" || item.type === "task";
          if (newQueue) { bucket = "active"; query = ""; }
          if (item.type === "template") showArchivedTemplates = false;
          showView(item.type === "template" ? "templates" : newQueue ? "workbench" : "connections");
          report(item.type === "template" ? "已安装产研团队模板" : "已新建", "ok");
        } catch (e) {
          item.error = e?.message || "新建失败，请重试";
          feedback.textContent = item.error;
          if (/revision|版本|状态.*更新/i.test(item.error)) { await refresh(); renderAgain(); }
        } finally {
          pending = submit.disabled = back.disabled = false;
        }
      };
      body.append(form);
    }

    async function open(item) {
      if (item.kind === "template") { templateDetails(item.id); return; }
      try { await navigate(item); }
      catch (e) { report(e?.message || "无法打开这项记录", "err"); }
    }

    function runAction(item) {
      const {session_id: sessionId, colony_id: colonyId, group_id: groupId, revision: expectedRevision} = item.target;
      const work = {sessionId, workId: item.id};
      switch (item.action) {
        case "stop_work": return rpc("conversation.work.control", {...work, action: "stop"});
        case "remove_work": return rpc("conversation.work.delete", work);
        case "restore_work": return rpc("conversation.work.restore", work);
        case "remove_run": return rpc("colony.team.run.remove", {colonyId, runId: item.id});
        case "restore_run": return rpc("colony.team.run.restore", {colonyId, runId: item.id});
        case "archive_template": return rpc("colony.team.template.archive", {templateId: item.id});
        case "restore_template": return rpc("colony.team.template.restore", {templateId: item.id});
        case "cancel_colony_task": return rpc("colony.work.abandon", {colonyId, taskId: item.id});
        case "cancel_hive_task": return rpc("hive.task.update", {groupId, sessionId, taskId: item.id, status: "cancelled", expectedRevision, commandId: commandId()});
        case "cancel_remote_task": return rpc("xgroup.task.transition", {taskId: item.id, event: "cancel"});
        case "dissolve_hive": return rpc("group.delete", {groupId, sessionId, keepSessions: true});
        case "dissolve_colony": return rpc("colony.dissolve", {colonyId});
        case "dissolve_remote":
        case "disconnect_remote": return rpc("xgroup.delete", {groupId});
        default: throw new Error("这项操作已不可用");
      }
    }

    async function applyAction(item) {
      if (pending) return;
      pending = true;
      renderAgain();
      try {
        await runAction(item);
        await afterChange(item.kind);
        confirmAction = null;
        if (item.kind === "team") {
          bucket = item.action === "remove_run" ? "removed" : "history";
          query = "";
          showView("workbench");
        }
        report(`已${actions[item.action][0]}`, "ok");
      } catch (e) {
        await refresh();
        const current = snapshot?.queues?.[item.queue]?.find(row => row.kind === item.kind && row.id === item.id);
        confirmAction = {item: current?.action === item.action ? current : item, error: e?.message || "操作失败"};
      } finally {
        pending = false;
        renderAgain();
      }
    }

    function drawConfirm(body) {
      const {item, error: actionError} = confirmAction;
      const [label, consequence] = actions[item.action];
      const box = element("div", "tp-card tw-confirm");
      box.append(element("h2", "tp-section-title", `${label}「${item.title}」`));
      if (consequence) box.append(element("p", "tw-meta", consequence));
      const toolbar = element("div", "tw-actions");
      const back = button("返回", leaveTransient);
      const submit = button(pending ? "正在处理…" : `确认${label}`, () => applyAction(item), "tp-btn tp-btn-danger");
      back.disabled = submit.disabled = pending;
      toolbar.append(back, submit);
      box.append(toolbar);
      if (actionError) {
        const feedback = element("p", "tw-feedback", actionError);
        feedback.setAttribute("role", "alert");
        box.append(feedback);
      }
      body.append(box);
    }

    function drawTransient(body) {
      if (draft) drawCreate(body);
      else if (confirmAction) drawConfirm(body);
      else return false;
      return true;
    }

    function drawRow(item, meta, group = false) {
      const row = element("div", "tp-card tw-row");
      const title = item.title || "未命名";
      const detail = item.state === "removed"
        ? element("div", "tw-row-main")
        : button("", () => open(group && item.kind === "colony" ? {...item, id: null} : item), "tw-row-main");
      detail.append(element("strong", "", title), element("span", "tw-meta", meta));
      if (detail.tagName === "BUTTON") detail.setAttribute("aria-label", `查看${title}`);
      row.append(detail);
      const operation = actions[item.action];
      if (operation) {
        const actionButton = button(operation[0], () => {
          confirmAction = {item};
          renderAgain();
        }, "tp-btn tp-btn-sm tw-manage");
        actionButton.setAttribute("aria-label", `${operation[0]} ${title}`);
        row.append(actionButton);
      }
      return row;
    }

    function drawQueue(body) {
      if (error) body.append(element("p", "tw-feedback", error));
      const toolbar = element("div", "tw-actions tw-filters");
      for (const [key, label] of Object.entries(queues)) {
        if (key === "removed" && bucket !== "removed" && !snapshot?.counts?.removed) continue;
        const count = snapshot?.counts?.[key] || 0;
        const control = button(`${label} · ${count}`, () => { bucket = key; renderAgain(); });
        control.setAttribute("aria-pressed", String(bucket === key));
        toolbar.append(control);
      }
      const search = element("input", "tp-input");
      search.placeholder = "搜索当前列表";
      search.setAttribute("aria-label", search.placeholder);
      search.value = query;
      const rows = element("div", "tw-rows");
      function fill() {
        const matches = (snapshot?.queues?.[bucket] || []).filter(item =>
          String(item.title || "").toLowerCase().includes(query.toLowerCase().trim()));
        rows.replaceChildren(...matches.map(item => drawRow(item, `${kinds[item.kind] || "任务"} · ${labels[item.state] || "推进中"}`)));
        if (!matches.length) {
          const empty = snapshot ? (query ? "没有匹配的任务" : `暂无${queues[bucket]}任务`) : "正在加载任务";
          rows.append(element("p", "tp-empty", empty));
        }
        if ((snapshot?.counts?.[bucket] || 0) > (snapshot?.queues?.[bucket]?.length || 0)) {
          rows.append(element("p", "tw-meta", "显示最近 100 项，完整记录可在原工作区查阅。"));
        }
      }
      search.oninput = () => { query = search.value; fill(); };
      fill();
      body.append(toolbar, search, rows);
    }

    function drawConnections(body) {
      const toolbar = element("div", "tw-actions");
      toolbar.append(button("加入协作群", join), button("加入项目执行", joinProject));
      body.append(toolbar);
      if (error) body.append(element("p", "tw-feedback", error));
      const entries = groups();
      if (!entries.length) { body.append(element("p", "tp-empty", "暂无团队。可用顶部「新建」建立团队。")); return; }
      for (const group of entries) body.append(drawRow(group, group.label, true));
    }

    function drawTemplates(body) {
      const entries = templates();
      const archivedCount = entries.filter(item => item.archived === true).length;
      if (archivedCount || showArchivedTemplates) {
        const toolbar = element("div", "tw-actions tw-filters");
        for (const [archived, label] of [[false, "可用模板"], [true, `已移除 · ${archivedCount}`]]) {
          const control = button(label, () => { showArchivedTemplates = archived; renderAgain(); });
          control.setAttribute("aria-pressed", String(showArchivedTemplates === archived));
          toolbar.append(control);
        }
        body.append(toolbar);
      }
      const visible = entries.filter(item => (item.archived === true) === showArchivedTemplates);
      if (!visible.length) {
        body.append(element("p", "tp-empty", showArchivedTemplates ? "暂无已移除模板" : "暂无可用模板。可从顶部「新建」安装。"));
        return;
      }
      for (const template of visible) {
        const item = {kind: "template", id: template.id, title: template.name, target: {},
          action: template.archived ? "restore_template" : "archive_template", state: template.archived ? "removed" : "available"};
        body.append(drawRow(item, `${template.roles.length} 角色 · ${template.stages.length} 阶段`));
      }
    }

    function confirmTeamAction(kind, id) {
      const team = groups().find(item => item.kind === kind && item.id === id);
      if (!team) return false;
      confirmAction = {item: team};
      renderAgain();
      return true;
    }

    function projectRemoveButton(run) {
      return button(actions.remove_run[0], () => {
        confirmAction = {item: {kind: "team", id: run.id, title: run.name, target: {colony_id: run.colony_id}, action: "remove_run"}};
        renderAgain();
      });
    }

    return {refresh, drawQueue, drawConnections, drawTemplates, drawTransient, openCreate, leaveTransient, confirmTeamAction, projectRemoveButton,
      isPending: () => pending, hasTransient: () => Boolean(draft || confirmAction),
      attention: () => snapshot ? (snapshot.counts.attention || 0) : null};
  }
  window.NewbeeTeamWorkbench = {build};
})();
