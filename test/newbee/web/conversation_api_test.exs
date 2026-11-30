defmodule Newbee.Web.ConversationApiTest do
  use ExUnit.Case, async: false
  alias Newbee.Colony.{Store, ConversationWork, Work, Workspace}
  @moduletag :tmp_dir
  setup %{tmp_dir: root} do
    Store.clear_all()
    File.mkdir_p!(root)
    sid = "api-origin-" <> Integer.to_string(System.unique_integer([:positive]))
    :ok = Newbee.Session.set_cwd(sid, root)
    :ok = Newbee.Session.mark_created(sid)
    server = start_supervised!({Bandit, plug: Newbee.Web.Router, port: 0, ip: {127, 0, 0, 1}})
    {:ok, {_, port}} = ThousandIsland.listener_info(server)
    %{root: root, sid: sid, base: "http://127.0.0.1:#{port}"}
  end

  defp rpc(ctx, method, payload),
    do:
      Req.post!(ctx.base <> "/api/" <> method,
        json: %{rpcId: "conversation-test", payload: Map.put(payload, :sessionId, ctx.sid)}
      ).body["result"]

  defp ready!(ctx, changed) do
    result = rpc(ctx, "conversation.work.start", %{text: "修复CSV导出并验证", requestId: "start"})
    task = result["ok"]["work"]
    assert is_map(task)
    {:ok, stored} = ConversationWork.fetch(ctx.sid, task["id"])
    {:ok, path} = Workspace.ensure(stored, ctx.root)
    if changed, do: File.write!(Path.join(path, "export.txt"), "fixed\n")

    {:ok, stored} =
      Store.update("tasks", task["id"], nil, fn t ->
        workflow = Map.put(t["workflow"], "phase", "executing")
        {:ok, Map.merge(t, %{"mode" => "execution", "status" => "running", "workflow" => workflow})}
      end)

    {:ok, _} =
      Work.submit(
        stored["colony_id"],
        stored["id"],
        %{"content" => "已修复并验证；测试替身提供确定结果", "evidence" => ["测试中直接核对真实文件内容"]},
        stored["assigned_bee_id"]
      )

    stored["id"]
  end

  test "project mode is explicit, returns its own coordination budget, and is part of the receipt", ctx do
    input = %{text: "逐模块迁移导出", requestId: "project-start"}

    assert %{"error" => %{"code" => "bad_request"}} =
             rpc(ctx, "conversation.work.start", Map.put(input, :mode, "other"))

    assert [] == ConversationWork.list(ctx.sid)

    request = Map.put(input, :mode, "project")

    assert %{"ok" => %{"work" => %{"id" => id, "coordination" => coordination}}} =
             rpc(ctx, "conversation.work.start", request)

    assert %{"strategy" => "project", "phase" => "planning", "concurrency" => 6} = coordination
    assert %{"ok" => %{"work" => %{"id" => ^id}}} = rpc(ctx, "conversation.work.start", request)
    assert %{"error" => %{"code" => "request_conflict"}} = rpc(ctx, "conversation.work.start", input)
  end

  test "cross-device mode has separate idempotency and does not issue invites over HTTP", ctx do
    input = %{text: "分机器验证项目", requestId: "start-remote"}

    assert %{"ok" => %{"work" => %{"id" => id, "coordination" => %{"pool" => "remote"}}}} =
             rpc(ctx, "conversation.work.start", Map.put(input, :mode, "project_remote"))

    assert %{"error" => %{"code" => "request_conflict"}} =
             rpc(ctx, "conversation.work.start", Map.put(input, :mode, "project"))

    assert %{"error" => %{"code" => "https_required"}} = rpc(ctx, "conversation.work.projectInvite", %{workId: id})

    assert %{"error" => %{"code" => "forbidden"}} =
             rpc(ctx, "conversation.work.projectRevoke", %{workId: id, beeId: "other"})
  end

  test "terminal work can be deleted and restored through the authenticated HTTP API", ctx do
    id = ready!(ctx, true)

    assert %{"ok" => %{"work" => %{"status" => "done"}}} =
             rpc(ctx, "conversation.work.apply", %{
               workId: id,
               patchSha256: rpc(ctx, "conversation.work.review", %{workId: id})["ok"]["review"]["patch_sha256"],
               requestId: "delete-apply"
             })

    {:ok, task} = ConversationWork.fetch(ctx.sid, id)
    honey = Store.list_honey() |> Enum.find(&(&1["task_id"] == id))
    trace_count = Store.all("trace") |> length()
    assert %{"ok" => %{"deleted" => true}} = rpc(ctx, "conversation.work.delete", %{workId: id})
    assert %{"ok" => %{"works" => [], "has_hidden" => true}} = rpc(ctx, "conversation.work.list", %{})
    assert {:ok, %{"conversation_hidden" => true}} = ConversationWork.fetch(ctx.sid, id)
    assert Enum.any?(Store.all("trace"), &(&1["data"]["action"] == "conversation_work_delete"))
    assert length(Store.all("trace")) > trace_count
    assert Store.get_task(id) == {:ok, Map.put(task, "conversation_hidden", true)}
    assert Store.get("honey", honey["id"]) == {:ok, honey}

    assert :ok = Store.restore()
    assert %{"ok" => %{"works" => [], "has_hidden" => true}} = rpc(ctx, "conversation.work.list", %{})
    assert %{"ok" => %{"works" => [%{"id" => ^id}]}} = rpc(ctx, "conversation.work.restore", %{})
    assert [%{"id" => ^id}] = rpc(ctx, "conversation.work.list", %{})["ok"]["works"]
    assert Enum.any?(Store.all("trace"), &(&1["data"]["action"] == "conversation_work_restore"))
  end

  test "workbench can restore a specific removed record, scoped to its original session", ctx do
    start_supervised!({Newbee.Collaboration.Coordinator, path: Path.join(ctx.root, "workbench-events.jsonl")})

    removed =
      for request <- ~w(first second) do
        %{"ok" => %{"work" => %{"id" => id}}} =
          rpc(ctx, "conversation.work.start", %{text: request, requestId: request})

        assert %{"ok" => _} = rpc(ctx, "conversation.work.control", %{workId: id, action: "stop"})
        assert %{"ok" => %{"deleted" => true}} = rpc(ctx, "conversation.work.delete", %{workId: id})
        id
      end

    assert removed |> Enum.sort() ==
             rpc(ctx, "team.workbench", %{})["ok"]["queues"]["removed"]
             |> Enum.map(& &1["id"])
             |> Enum.sort()

    [first, second] = removed
    foreign = %{ctx | sid: ctx.sid <> "-foreign"}
    :ok = Newbee.Session.mark_created(foreign.sid)
    assert %{"error" => _} = rpc(foreign, "conversation.work.restore", %{workId: first})

    assert %{"ok" => %{"works" => [%{"id" => ^first}]}} =
             rpc(ctx, "conversation.work.restore", %{workId: first})

    assert [%{"id" => ^second, "action" => "restore_work"}] =
             rpc(ctx, "team.workbench", %{})["ok"]["queues"]["removed"]
  end

  test "archiving a template keeps its ID and excludes it from new project starts", ctx do
    assert %{"ok" => %{"template" => %{"id" => id}}} = rpc(ctx, "colony.team.template.seed", %{})

    assert %{"ok" => %{"template" => %{"id" => ^id, "archived" => true}}} =
             rpc(ctx, "colony.team.template.archive", %{templateId: id})

    assert :ok = Store.restore()
    assert %{"ok" => %{"templates" => []}} = rpc(ctx, "colony.team.templates", %{})

    assert %{"ok" => %{"templates" => [%{"id" => ^id, "archived" => true}]}} =
             rpc(ctx, "colony.team.templates", %{includeArchived: true})

    assert %{"error" => %{"code" => "archived_template"}} =
             rpc(ctx, "colony.team.run.start", %{templateId: id, goal: "测试归档限制", cwd: ctx.root})

    assert %{"ok" => %{"template" => %{"id" => ^id, "archived" => false}}} =
             rpc(ctx, "colony.team.template.restore", %{templateId: id})

    assert %{"ok" => %{"templates" => [%{"id" => ^id}]}} = rpc(ctx, "colony.team.templates", %{})
  end

  test "workbench team dissolution requires the coordinator and retains member sessions", ctx do
    start_supervised!({Newbee.Collaboration.Coordinator, path: Path.join(ctx.root, "workbench-events.jsonl")})
    member = %{ctx | sid: ctx.sid <> "-member"}
    :ok = Newbee.Session.set_cwd(member.sid, ctx.root)
    :ok = Newbee.Session.mark_created(member.sid)
    assert %{"ok" => %{"group_id" => id}} = rpc(ctx, "group.create", %{title: "测试团队"})

    assert %{"ok" => _} =
             rpc(member, "group.member.add", %{groupId: id, actorSessionId: ctx.sid})

    assert %{"error" => %{"code" => "forbidden_role"}} =
             rpc(member, "group.delete", %{groupId: id, keepSessions: true})

    [%{"revision" => revision}] = rpc(ctx, "team.workbench", %{})["ok"]["groups"]

    assert %{"ok" => %{"task" => %{"task_id" => tid}}} =
             rpc(ctx, "hive.task.create", %{
               groupId: id,
               title: "待取消任务",
               expectedRevision: revision,
               commandId: "create-regression-task",
               acceptance: [%{"kind" => "file_exists", "path" => "result.txt"}]
             })

    assert %{"error" => %{"code" => "busy"}} = rpc(ctx, "group.delete", %{groupId: id, keepSessions: true})

    active = rpc(ctx, "team.workbench", %{})["ok"]["queues"]["active"]

    assert %{"action" => "cancel_hive_task", "target" => %{"revision" => latest}} =
             Enum.find(active, &(&1["id"] == tid))

    assert %{"ok" => %{"task" => %{"status" => "cancelled"}}} =
             rpc(ctx, "hive.task.update", %{
               groupId: id,
               taskId: tid,
               expectedRevision: latest,
               commandId: "cancel-regression-task",
               status: "cancelled"
             })

    assert %{"ok" => %{"deleted" => ^id, "members_deleted" => []}} =
             rpc(ctx, "group.delete", %{groupId: id, keepSessions: true})

    assert %{"ok" => %{"groups" => []}} = rpc(ctx, "team.workbench", %{})
    assert member.sid in Newbee.Session.list()
    assert ctx.sid in Newbee.Session.list()
  end

  test "HTTP start → persist → review → apply → finalize → retry uses the same work and files", ctx do
    File.write!(Path.join(ctx.root, "export.txt"), "old\n")
    id = ready!(ctx, true)
    start_supervised!({Newbee.Collaboration.Coordinator, path: Path.join(ctx.root, "workbench-events.jsonl")})
    attention = rpc(ctx, "team.workbench", %{})["ok"]["queues"]["attention"]
    assert %{"kind" => "conversation", "state" => "review"} = Enum.find(attention, &(&1["id"] == id))
    review = rpc(ctx, "conversation.work.review", %{workId: id})["ok"]["review"]
    assert review["file_count"] == 1
    assert review["files"] |> hd() |> Map.get("path") == "export.txt"
    assert review["target_root"] == ctx.root
    assert File.read!(Path.join(ctx.root, "export.txt")) == "old\n"

    result =
      rpc(ctx, "conversation.work.apply", %{workId: id, patchSha256: review["patch_sha256"], requestId: "apply-1"})

    assert result["ok"]["work"]["status"] == "done"
    assert result["ok"]["work"]["apply_state"] == "applied"
    assert File.read!(Path.join(ctx.root, "export.txt")) == "fixed\n"
    assert :ok = Store.restore()
    snapshot = rpc(ctx, "team.workbench", %{})["ok"]["queues"]
    refute Enum.any?(snapshot["attention"], &(&1["id"] == id))
    assert %{"kind" => "conversation", "state" => "delivered"} = Enum.find(snapshot["history"], &(&1["id"] == id))

    again =
      rpc(ctx, "conversation.work.apply", %{workId: id, patchSha256: review["patch_sha256"], requestId: "apply-1"})

    assert again["ok"]["work"]["id"] == id
    assert again["ok"]["work"]["status"] == "done"
    history = rpc(ctx, "session.history", %{})["ok"]["messages"]
    assert Enum.any?(history, &String.contains?(&1["text"] || &1["content"] || "", "修复CSV"))
    assert Enum.any?(history, &String.contains?(&1["text"] || &1["content"] || "", "已修复并验证"))
  end

  test "user changes after review remain intact and never become a falsely completed work", ctx do
    File.write!(Path.join(ctx.root, "export.txt"), "old\n")
    id = ready!(ctx, true)
    review = rpc(ctx, "conversation.work.review", %{workId: id})["ok"]["review"]
    File.write!(Path.join(ctx.root, "export.txt"), "user-new-change\n")

    result =
      rpc(ctx, "conversation.work.apply", %{workId: id, patchSha256: review["patch_sha256"], requestId: "apply-1"})

    assert result["error"]["code"] == "workspace_conflict"
    assert File.read!(Path.join(ctx.root, "export.txt")) == "user-new-change\n"
    {:ok, task} = ConversationWork.fetch(ctx.sid, id)
    assert task["status"] == "pending_review"
    assert task["application"] == nil
  end

  test "plain text result can complete without file application, changed files cannot", ctx do
    id = ready!(ctx, false)
    assert rpc(ctx, "conversation.work.review", %{workId: id})["ok"]["review"]["no_changes"]
    done = rpc(ctx, "conversation.work.complete", %{workId: id, requestId: "complete-1"})
    assert done["ok"]["work"]["status"] == "done"
    assert done["ok"]["work"]["apply_state"] == "text_accepted"

    assert rpc(ctx, "conversation.work.complete", %{workId: id, requestId: "complete-1"})["ok"]["work"]["status"] ==
             "done"
  end

  test "a different session cannot read, answer or apply this work; caller's root is ignored", ctx do
    result = rpc(ctx, "conversation.work.start", %{text: "修复导出", requestId: "start", root: "/", cwd: "/"})
    work = result["ok"]["work"]
    assert work["source_root"] == ctx.root
    other_sid = ctx.sid <> "-other"
    :ok = Newbee.Session.set_cwd(other_sid, ctx.root)
    :ok = Newbee.Session.mark_created(other_sid)
    other = %{ctx | sid: other_sid}

    for {method, payload} <- [
          {"conversation.work.input", %{text: "跨会话注入", requestId: "attack"}},
          {"conversation.work.review", %{}},
          {"conversation.work.answer", %{questionId: "fake", text: "yes", requestId: "attack"}},
          {"conversation.work.apply", %{patchSha256: String.duplicate("0", 64), requestId: "attack"}}
        ] do
      assert rpc(other, method, Map.put(payload, :workId, work["id"]))["error"]["code"] == "not_found"
    end

    assert rpc(other, "conversation.work.list", %{})["ok"]["works"] == []
  end

  test "real page serves the integrated work card and original chat remains the default", ctx do
    html = Req.get!(ctx.base <> "/").body
    assert html =~ "/conversation-work.css"
    assert html =~ "/conversation-work.js"
    assert html =~ "/app.js"
    assert Req.get!(ctx.base <> "/conversation-work.js").body =~ "NewbeeConversationWork"
  end

  test "an answer from the main composer keeps its uploaded file through receipt retries and history", ctx do
    {:ok, upload} = Newbee.Upload.store(ctx.sid, "requirements.txt", "text/plain", "keep CSV compatibility\n")
    started = rpc(ctx, "conversation.work.start", %{text: "修复导出", requestId: "with-answer"})
    id = started["ok"]["work"]["id"]

    {:ok, _} =
      Store.update("tasks", id, nil, fn task ->
        {:ok,
         Map.merge(task, %{
           "status" => "blocked",
           "question" => %{"id" => "format-question", "question" => "以哪个要求为准？", "state" => "open"}
         })}
      end)

    answer = %{
      workId: id,
      questionId: "format-question",
      text: "以附件为准",
      requestId: "attached-answer",
      uploadIds: [upload.id]
    }

    assert %{"ok" => receipt} = rpc(ctx, "conversation.work.answer", answer)
    assert %{"ok" => retry} = rpc(ctx, "conversation.work.answer", answer)
    assert receipt["input_id"] == retry["input_id"]
    {:ok, task} = ConversationWork.fetch(ctx.sid, id)
    input = List.last(task["inputs"])
    assert input["upload_ids"] == [upload.id]
    {:ok, delivery} = Store.get("deliveries", input["delivery_id"])
    assert delivery["upload_ids"] == [upload.id]
    assert delivery["upload_sid"] == ctx.sid

    assert {:ok, prompt} =
             Newbee.Upload.prepare_prompt(delivery["upload_sid"], delivery["upload_ids"], delivery["instruction"])

    assert prompt.text =~ "requirements.txt"
    history = rpc(ctx, "session.history", %{})["ok"]["messages"]
    assert Enum.any?(history, &(&1["role"] == "user" and String.contains?(&1["content"], "requirements.txt")))

    assert %{"error" => %{"code" => "request_conflict"}} =
             rpc(ctx, "conversation.work.answer", Map.put(answer, :uploadIds, []))
  end
end
