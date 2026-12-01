defmodule Newbee.Web.ColonyTeamApiTest do
  use ExUnit.Case, async: false
  alias Newbee.Colony.{Store, Engine, Team, TeamTemplate, Work}
  @opts Newbee.Web.Router.init([])

  setup do
    Store.clear_all()
    {:ok, colony} = Engine.create_colony(%{"name" => "团队 RPC"})
    %{cid: colony["id"], actor: colony["queen_bee_id"]}
  end

  defp rpc(method, payload, token \\ nil) do
    conn =
      Plug.Test.conn(:post, "/api/" <> method, Jason.encode!(%{rpcId: "t-1", payload: payload}))
      |> Plug.Conn.put_req_header("content-type", "application/json")

    conn =
      if token, do: Plug.Conn.put_req_header(conn, "authorization", "Bearer " <> token), else: conn

    conn = Newbee.Web.Router.call(conn, @opts)
    assert conn.status == 200
    Jason.decode!(conn.resp_body)["result"]
  end

  test "模板种子→列表→开项目→阶段验收全链路（RPC）", %{} do
    assert %{"ok" => %{"template" => template}} = rpc("colony.team.template.seed", %{})
    assert template["name"] == "产研团队"
    assert %{"ok" => %{"templates" => [^template]}} = rpc("colony.team.templates", %{})

    assert %{"ok" => %{"run" => run}} =
             rpc("colony.team.run.start", %{
               "templateId" => template["id"],
               "goal" => "记账小程序",
               "name" => "记账项目"
             })

    assert %{"ok" => %{"runs" => [listed]}} = rpc("colony.team.runs", %{"colonyId" => run["colony_id"]})
    assert listed["id"] == run["id"]

    assert %{"ok" => view} = rpc("colony.team.run.view", %{"colonyId" => run["colony_id"], "runId" => run["id"]})
    assert Enum.at(view["stages"], 0)["state"] == "current"
    task_id = view["current_task"]["id"]

    # 模拟阶段成果提交（执行器路径），然后 RPC 验收
    {:ok, task} = Store.get_task(task_id)

    {:ok, honey} =
      Work.submit(
        task["colony_id"],
        task["id"],
        %{"content" => "PRD v1", "work_revision" => task["context_revision"]},
        task["assigned_bee_id"]
      )

    assert %{"ok" => %{"run" => advanced}} =
             rpc("colony.team.run.review", %{
               "colonyId" => run["colony_id"],
               "runId" => run["id"],
               "honeyId" => honey["id"],
               "verdict" => "accept",
               "note" => "通过"
             })

    assert advanced["stage_index"] == 1
  end

  test "主界面无 colonyId 发起提案：自动建临时组建群（回归：曾报蜂群不存在）", %{cid: _cid} do
    assert %{"ok" => %{"proposal" => proposal}} =
             rpc("colony.team.proposal.start", %{"goal" => "组建一支运维团队"})

    assert proposal["status"] == "planning"
    assert is_binary(proposal["colony_id"])
    {:ok, colony} = Store.get_colony(proposal["colony_id"])
    assert colony["name"] =~ "团队组建"
  end

  test "提案→草案→批准（RPC）", %{cid: cid} do
    assert %{"ok" => %{"proposal" => proposal}} =
             rpc("colony.team.proposal.start", %{"colonyId" => cid, "goal" => "组建产研团队"})

    {:ok, task} = Store.get_task(proposal["task_id"])
    {:ok, _} = Team.plan_complete(task, Jason.encode!(TeamTemplate.product_team()))

    assert %{"ok" => %{"proposals" => [listed]}} = rpc("colony.team.proposals", %{"colonyId" => cid})
    assert listed["status"] == "draft_ready"

    assert %{"ok" => %{"template" => template, "proposal" => approved}} =
             rpc("colony.team.proposal.decide", %{
               "colonyId" => cid,
               "proposalId" => proposal["id"],
               "decision" => "approve"
             })

    assert approved["status"] == "approved"
    assert template["source"] == "proposal"
  end

  test "跨蜂群访问提案/项目被拒绝", %{cid: cid} do
    {:ok, other} = Engine.create_colony(%{"name" => "别的群"})
    {:ok, proposal} = Team.start_proposal(%{"goal" => "目标", "colony_id" => cid}, nil)

    assert %{"error" => %{"code" => "forbidden"}} =
             rpc("colony.team.proposal.decide", %{
               "colonyId" => other["id"],
               "proposalId" => proposal["id"],
               "decision" => "reject"
             })
  end

  test "成员凭据不能审批提案或验收阶段（owner-only）", %{cid: cid} do
    {:ok, invite} = Newbee.Colony.Membership.invite(cid, colony_admin(cid), %{"kind" => "human"})
    {:ok, %{"token" => token}} = Newbee.Colony.Membership.redeem(invite["code"], "同事甲")
    {:ok, proposal} = Team.start_proposal(%{"goal" => "目标", "colony_id" => cid}, nil)
    {:ok, task} = Store.get_task(proposal["task_id"])
    {:ok, _} = Team.plan_complete(task, Jason.encode!(TeamTemplate.product_team()))

    assert %{"error" => %{"code" => "forbidden"}} =
             rpc(
               "colony.team.proposal.decide",
               %{"colonyId" => cid, "proposalId" => proposal["id"], "decision" => "approve"},
               token
             )

    # 只读列表对成员开放
    assert %{"ok" => %{"proposals" => _}} = rpc("colony.team.proposals", %{"colonyId" => cid}, token)
  end

  @tag :tmp_dir
  test "workbench can remove and restore the same project without losing its work or restarting it", %{
    tmp_dir: dir,
    cid: other
  } do
    start_supervised!({Newbee.Collaboration.Coordinator, path: Path.join(dir, "hive.jsonl")})
    definition = put_in(TeamTemplate.product_team(), ["stages", Access.at(0), "gate"], "auto")
    {:ok, template} = Team.save_template(definition, nil)

    {:ok, run} =
      Team.start_run(%{"template_id" => template["id"], "name" => "会计工具·持续优化", "goal" => "保留项目成果", "cwd" => dir}, nil)

    %{"id" => id, "colony_id" => cid, "current_task_id" => tid} = run
    admin = colony_admin(cid)
    {:ok, stage} = Store.get_task(tid)
    {:ok, honey} = Work.submit(cid, tid, %{"content" => "already delivered stage"}, stage["assigned_bee_id"])
    {:ok, accepted} = Work.review(cid, honey["id"], "accept", admin)

    # A finished stage must not present the still-active project as delivered.
    assert %{"kind" => "team", "action" => "remove_run", "state" => "working", "queue" => "active"} = workbench_row(id)

    child =
      Newbee.Colony.Task.new(%{
        "title" => "child",
        "colony_id" => cid,
        "parent_task_id" => tid,
        "assigned_bee_id" => stage["assigned_bee_id"],
        "status" => "running"
      })

    unrelated = Newbee.Colony.Task.new(%{"title" => "unrelated", "colony_id" => cid})
    :ok = Store.put_task(child)
    :ok = Store.put_task(unrelated)

    {:ok, child_honey} =
      Work.submit(cid, child["id"], %{"content" => "keep unreviewed material"}, stage["assigned_bee_id"])

    delivery = Work.new_delivery(child) |> Map.put("status", "accepted")
    :ok = Store.put("deliveries", delivery)
    remote_delivery = Work.new_delivery(child)
    :ok = Store.put("deliveries", remote_delivery)
    assert {:ok, %{"status" => "remote_pending"}} = Newbee.Colony.Remote.dispatch(remote_delivery, child)
    sid = "project-removal-#{System.unique_integer([:positive])}"
    :ok = Newbee.Session.set_cwd(sid, dir)
    :ok = Newbee.Session.mark_created(sid)

    :ok =
      Store.put("conversations", %{
        "id" => sid,
        "colony_id" => cid,
        "bee_id" => stage["assigned_bee_id"],
        "task_id" => tid
      })

    File.write!(Path.join(dir, "deliverable.md"), "untouched\n")

    payload = %{"colonyId" => cid, "runId" => id}
    assert %{"error" => %{"code" => "forbidden"}} = rpc("colony.team.run.remove", Map.put(payload, "colonyId", other))
    {:ok, invite} = Newbee.Colony.Membership.invite(cid, admin, %{"kind" => "human"})
    {:ok, %{"token" => token}} = Newbee.Colony.Membership.redeem(invite["code"], "项目成员")
    assert %{"error" => %{"code" => "forbidden"}} = rpc("colony.team.run.remove", payload, token)

    assert %{"ok" => %{"run" => %{"id" => ^id, "status" => "stopped", "removed" => true} = removed}} =
             rpc("colony.team.run.remove", payload)

    assert %{"ok" => %{"run" => ^removed}} = rpc("colony.team.run.remove", payload)
    assert :ok = Store.restore()
    assert %{"queue" => "removed", "action" => "restore_run"} = workbench_row(id)
    assert [] == Team.list_runs(colony_id: cid)
    refute Enum.any?(Team.session_map(), &(&1["run_id"] == id))
    assert {:ok, %{"status" => "done"}} = Store.get_task(tid)
    assert {:ok, %{"status" => "cancelled"}} = Store.get_task(child["id"])
    assert {:ok, %{"status" => "cancelled"}} = Store.get("deliveries", delivery["id"])
    assert {:ok, %{"status" => "cancelled"}} = Store.get("deliveries", remote_delivery["id"])
    assert {:error, :conflict} = Newbee.Colony.Remote.dispatch(remote_delivery, child)
    assert {:ok, %{"status" => "cancelled"}} = Store.get("deliveries", remote_delivery["id"])
    assert {:ok, ^unrelated} = Store.get_task(unrelated["id"])
    assert {:ok, ^accepted} = Store.get_honey(honey["id"])
    assert {:ok, ^child_honey} = Store.get_honey(child_honey["id"])
    assert {:error, "terminal", _} = Work.review(cid, child_honey["id"], "accept", admin)
    late_receipt = Map.merge(stage, %{"status" => "done", "result" => honey["id"]})
    assert {:ok, :ignored} = Team.stage_complete(late_receipt)
    assert {:ok, _} = Store.get("conversations", sid)
    assert sid in Newbee.Session.list()
    assert File.read!(Path.join(dir, "deliverable.md")) == "untouched\n"

    assert %{"error" => %{"code" => "forbidden"}} = rpc("colony.team.run.restore", payload, token)

    assert %{"ok" => %{"run" => %{"id" => ^id, "current_task_id" => ^tid, "status" => "stopped", "removed" => false}}} =
             rpc("colony.team.run.restore", payload)

    assert %{"queue" => "history", "state" => "stopped", "action" => "remove_run"} = workbench_row(id)
    assert [%{"id" => ^id, "needs_action" => false}] = Team.list_runs(colony_id: cid)
    assert Enum.any?(Team.session_map(), &(&1["run_id"] == id))

    assert %{"error" => %{"code" => "invalid_phase"}} =
             rpc("colony.team.run.finish", Map.put(payload, "decision", "iterate"))
  end

  defp workbench_row(id) do
    %{"ok" => %{"queues" => queues}} = rpc("team.workbench", %{})
    queues |> Map.values() |> List.flatten() |> Enum.find(&(&1["id"] == id))
  end

  defp colony_admin(cid) do
    {:ok, colony} = Store.get_colony(cid)
    colony["queen_bee_id"]
  end
end
