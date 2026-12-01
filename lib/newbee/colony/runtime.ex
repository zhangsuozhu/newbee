defmodule Newbee.Colony.Runtime do
  @moduledoc "Supervised durable outbox dispatcher and real execution event projection."
  use GenServer
  alias Newbee.Colony.{Store, Control, Work, Task, Workflow}
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  @impl true
  def init(_) do
    Newbee.Bus.subscribe()
    recover_stale_tasks()
    Process.send_after(self(), :tick, 1_000)
    {:ok, %{}}
  end

  @stale_next_step "执行器已超过 10 分钟没有心跳，无法确认是否还在运行。请先检查执行会话、工作目录和已发生的外部操作，再点击“答复并继续”；系统不会自动重放上次操作。"

  @impl true
  def handle_info(:tick, state) do
    if Application.get_env(:newbee, :colony_background, true) do
      sweep()
      Newbee.Colony.ProjectReview.schedule()
    end

    Process.send_after(self(), :tick, 1_000)
    {:noreply, state}
  end

  @impl true
  def handle_info({:newbee_event, :web_event, {:web_event, sid, kind, payload}}, state) do
    project(sid, kind, payload)
    {:noreply, state}
  end

  def handle_info(_, state), do: {:noreply, state}

  def sweep do
    Newbee.Colony.Workflow.advance()
    recover_stale_tasks()

    Store.all("pending_messages")
    |> Enum.filter(&(&1["status"] == "waiting"))
    |> Enum.each(fn entry ->
      if not Control.blocked?(entry["colony_id"], entry["actor_bee_id"]) and
           not Enum.any?(entry["targets"], &Control.blocked?(entry["colony_id"], &1)) do
        Newbee.Colony.Interaction.resume_pending(entry)
      end
    end)

    Store.list_tasks() |> Enum.filter(& &1["resume_needed"]) |> Enum.each(&resume_work/1)

    Store.all("deliveries")
    |> Enum.filter(&(&1["status"] in ["pending", "dispatching", "accepted"]))
    |> Enum.sort_by(& &1["created_at"])
    |> Enum.each(&dispatch/1)
  end

  defp recover_stale_tasks do
    now = System.system_time(:millisecond)
    deliveries = Store.all("deliveries")

    ai_bee_ids =
      Store.all("bees")
      |> Enum.filter(&(&1["kind"] == "ai"))
      |> Enum.map(& &1["id"])
      |> MapSet.new()

    Store.list_tasks()
    |> Enum.filter(&stale_task?(&1, now, deliveries, ai_bee_ids))
    |> Enum.each(fn task -> mark_stale(task, ai_bee_ids) end)

    normalize_stale_tasks(ai_bee_ids)
  end

  defp normalize_stale_tasks(ai_bee_ids) do
    Store.list_tasks()
    |> Enum.filter(fn task ->
      task["status"] == "blocked" and
        task["next_step"] == @stale_next_step and
        is_nil(task["owner_kind"]) and
        MapSet.member?(ai_bee_ids, task["assigned_bee_id"])
    end)
    |> Enum.each(fn task ->
      Store.update("tasks", task["id"], nil, fn current ->
        {:ok, Map.put(current, "owner_kind", "ai") |> Map.put("updated_at", System.system_time(:millisecond))}
      end)
    end)
  end

  defp stale_task?(task, now, deliveries, ai_bee_ids) do
    (task["owner_kind"] == "ai" or MapSet.member?(ai_bee_ids, task["assigned_bee_id"])) and
      task["status"] in ["claimed", "running"] and
      Task.stale?(task, now) and
      not Enum.any?(deliveries, fn delivery ->
        delivery["task_id"] == task["id"] and
          delivery["status"] in ["pending", "dispatching", "accepted"]
      end) and
      not session_alive?(task["session_id"])
  end

  defp session_alive?(sid) when is_binary(sid) and sid != "" do
    case Newbee.Web.Session.lookup(sid) do
      {:ok, pid} -> Process.alive?(pid)
      _ -> false
    end
  rescue
    _ -> false
  end

  defp session_alive?(_), do: false

  defp mark_stale(task, ai_bee_ids) do
    case Store.transaction(fn data ->
           current = get_in(data, ["tasks", task["id"]])

           if current &&
                stale_task?(
                  current,
                  System.system_time(:millisecond),
                  Map.values(data["deliveries"]),
                  ai_bee_ids
                ) do
             updated =
               Map.merge(current, %{
                 "status" => "blocked",
                 "waiting_for" => "user",
                 "resume_needed" => false,
                 "next_step" => @stale_next_step,
                 "owner_kind" => "ai",
                 "updated_at" => System.system_time(:millisecond)
               })

             {:ok, {:changed, updated}, put_in(data, ["tasks", task["id"]], updated)}
           else
             {:ok, :unchanged, data}
           end
         end) do
      {:changed, updated} ->
        trace(updated, "task", @stale_next_step, %{"reason" => "heartbeat_timeout"})

      _ ->
        :ok
    end
  end

  defp resume_work(task) do
    if not Control.blocked?(task["colony_id"], task["assigned_bee_id"], task["id"]) do
      Store.transaction(fn data ->
        current = get_in(data, ["tasks", task["id"]])

        if current["resume_needed"] and current["status"] == "running" and
             not Task.terminal?(current) do
          current = Map.put(current, "resume_needed", false)

          queued =
            Enum.any?(
              Map.values(data["deliveries"]),
              &(&1["task_id"] == current["id"] and &1["status"] == "pending" and
                  &1["context_revision"] == current["context_revision"])
            )

          delivery =
            Work.new_delivery(current, %{
              "instruction" => "从已保存进度继续。先核对最新约束、代码状态与已发生的外部操作；不要直接重放上次工具调用。"
            })

          next = put_in(data, ["tasks", current["id"]], current)
          next = if queued, do: next, else: put_in(next, ["deliveries", delivery["id"]], delivery)
          {:ok, :ok, next}
        else
          {:ok, :ok, data}
        end
      end)
    end
  end

  defp dispatch(delivery) do
    with {:ok, task} <- Store.get_task(delivery["task_id"]),
         false <- Task.terminal?(task),
         false <- task["conversation"] == true and delivery["execution_generation"] != task["execution_generation"],
         false <- task["approval_required"] == true,
         false <- Control.blocked?(task["colony_id"], task["assigned_bee_id"], task["id"]) do
      if task["conversation"] != true and delivery["status"] == "pending" and
           (delivery["context_revision"] || 0) < (task["context_revision"] || 0) do
        Store.update(
          "deliveries",
          delivery["id"],
          nil,
          &{:ok, Map.put(&1, "status", "superseded")}
        )
      else
        dispatch_current(delivery, task)
      end
    else
      _ -> :ok
    end
  catch
    :exit, {:timeout, _} -> receipt_query_timeout(delivery)
    :exit, _ -> mark_unknown(delivery)
  end

  defp dispatch_current(delivery, task) do
    if is_binary(delivery["session_id"]) do
      local_dispatch(delivery, task)
    else
      case Store.get_bee(task["assigned_bee_id"]) do
        {:ok, bee} ->
          if is_binary(bee["remote_member_id"]),
            do: Newbee.Colony.Remote.dispatch(delivery, task),
            else: ensure_local_session(delivery, task)

        _ ->
          block(delivery, "负责人已离开，需要重新安排")
      end
    end
  end

  defp ensure_local_session(delivery, task) do
    with {:ok, colony} <- Store.get_colony(task["colony_id"]),
         {:ok, cwd} <- Newbee.Colony.Workspace.ensure(task, task["cwd"] || colony["cwd"]),
         {:ok, _pid, sid} <- ensure_execution(task, cwd) do
      Store.transaction(fn data ->
        current = get_in(data, ["tasks", task["id"]])
        queued = get_in(data, ["deliveries", delivery["id"]])

        if current && queued && not Task.terminal?(current) do
          next =
            data
            |> put_in(["tasks", task["id"], "session_id"], sid)
            |> put_in(["deliveries", delivery["id"], "session_id"], sid)
            |> put_in(["conversations", sid], %{
              "id" => sid,
              "colony_id" => task["colony_id"],
              "bee_id" => task["assigned_bee_id"],
              "task_id" => task["id"],
              "participants" =>
                [get_in(data, ["colonies", task["colony_id"], "queen_bee_id"]), task["assigned_bee_id"]]
                |> Enum.reject(&is_nil/1),
              "visibility" => "work"
            })
            |> update_in(["bees", task["assigned_bee_id"], "conversations"], fn ids ->
              Enum.uniq([sid | List.wrap(ids)])
            end)

          {:ok, :ok, next}
        else
          {:ok, :ok, data}
        end
      end)
    else
      error -> block(delivery, "执行会话启动失败：" <> format_failure(error))
    end
  end

  defp ensure_execution(task, cwd) do
    if task["conversation"] == true do
      # A deterministic id prevents a lost bootstrap receipt from allocating another writer.
      sid = task["session_id"] || "work-" <> task["id"]
      config = task["execution_config"] || %{}

      with :ok <- copy_setting(sid, config["provider"], &Newbee.Session.set_provider/2),
           :ok <- copy_setting(sid, config["model"], &Newbee.Session.set_model/2),
           :ok <- copy_setting(sid, config["effort"], &Newbee.Session.set_effort/2),
           {:ok, client} <- Newbee.Web.Session.client_for_session(sid),
           true <- is_binary(client.api_key) and String.trim(client.api_key) != "" do
        Newbee.Web.Session.ensure(sid, cwd)
      else
        false -> {:error, "model_unavailable", "模型凭据未配置；请在原会话的模型设置修复后重试"}
        {:error, reason} -> {:error, "model_unavailable", "模型或执行环境不可用：" <> inspect(reason)}
      end
    else
      Newbee.Web.Session.ensure(task["session_id"], cwd)
    end
  end

  defp copy_setting(_sid, nil, _setter), do: :ok
  defp copy_setting(sid, value, setter), do: setter.(sid, value)

  defp local_dispatch(delivery, task) do
    case Newbee.Web.Session.lookup(delivery["session_id"]) do
      {:ok, pid} ->
        cond do
          delivery["status"] == "accepted" ->
            if not GenServer.call(pid, {:colony_received, delivery["id"]}, 1_000),
              do: mark_unknown(delivery)

          delivery["status"] == "dispatching" ->
            if GenServer.call(pid, {:colony_received, delivery["id"]}, 1_000),
              do: :ok,
              else: mark_unknown(delivery)

          GenServer.call(pid, :peek_busy, 1_000) and task["conversation"] != true ->
            :ok

          true ->
            send_local(pid, delivery, task)
        end

      _ ->
        if delivery["status"] == "pending" do
          case Newbee.Web.Session.ensure(delivery["session_id"], nil) do
            {:ok, _, _} -> :ok
            _ -> mark_unknown(delivery)
          end
        else
          mark_unknown(delivery)
        end
    end
  end

  defp send_local(pid, delivery, task) do
    with {:ok, prepared} <- prepare(delivery, task),
         {:ok, dispatching} <-
           Store.update(
             "deliveries",
             delivery["id"],
             delivery["revision"],
             &{:ok,
              Map.merge(&1, %{
                "status" => "dispatching",
                "context_revision" =>
                  if(task["conversation"], do: delivery["context_revision"], else: task["context_revision"] || 0)
              })}
           ) do
      case GenServer.call(
             pid,
             {:colony_deliver, delivery["id"], prepared.text, prepared.images},
             5_000
           ) do
        :ok ->
          Store.update("tasks", task["id"], nil, fn current ->
            if Task.terminal?(current),
              do: {:ok, current},
              else: {:ok, Map.put(current, "status", "running")}
          end)

        {:error, :stale_execution} ->
          :ok

        {:error, reason} when reason in [:paused, :queue_full] ->
          Store.update(
            "deliveries",
            delivery["id"],
            dispatching["revision"],
            &{:ok, Map.put(&1, "status", "pending")}
          )

        _ ->
          mark_unknown(delivery)
      end
    else
      {:error, :conflict} -> :ok
      {:error, reason} -> block(delivery, "附件或投递失败：" <> format_failure(reason))
      _ -> :ok
    end
  end

  defp prepare(delivery, task) do
    text = Work.context(task, delivery["instruction"])

    if delivery["upload_ids"] == [] do
      {:ok, %{text: text, images: []}}
    else
      Newbee.Upload.prepare_prompt(delivery["upload_sid"], delivery["upload_ids"], text)
    end
  end

  defp mark_unknown(delivery), do: block(delivery, "执行回执丢失，不能确定外部操作是否完成；请检查会话后继续，系统不会自动重放。")

  # A slow Session response cannot revoke its already durable receipt. Do not resend;
  # a later sweep can query it again. Confirmed absence still takes the unknown path.
  defp receipt_query_timeout(delivery) do
    case Store.get("deliveries", delivery["id"]) do
      {:ok, %{"status" => status}} when status in ~w(accepted completed superseded paused held cancelled) -> :ok
      _ -> mark_unknown(delivery)
    end
  end

  defp block(delivery, reason) do
    Store.transaction(fn data ->
      queued = data["deliveries"][delivery["id"]]
      task = data["tasks"][delivery["task_id"]]

      current =
        task && queued && not Task.terminal?(task) && task["status"] != "pending_review" &&
          queued["status"] in ~w(pending dispatching accepted) &&
          (task["conversation"] != true || queued["execution_generation"] == task["execution_generation"])

      if current do
        queued =
          queued |> Map.merge(%{"status" => "unknown", "error" => reason}) |> Map.update("revision", 1, &(&1 + 1))

        task =
          task
          |> Map.merge(%{"status" => "blocked", "next_step" => reason, "updated_at" => now()})
          |> Map.update("revision", 1, &(&1 + 1))

        {:ok, :ok, data |> put_in(["deliveries", delivery["id"]], queued) |> put_in(["tasks", task["id"]], task)}
      else
        {:ok, :ok, data}
      end
    end)
  end

  @doc """
  把投递失败原因转成用户能看懂的文案。
  LLM 的 HTTP/传输错误会走 Client.format_error（含状态码、provider 说明与后续动作），
  其余原因保持 inspect 以便排查；block/2 会把它写进任务 next_step，直接显示在工作卡上。
  """
  def format_failure(reason) when is_binary(reason), do: reason

  def format_failure({:http_error, _, _} = error), do: Newbee.LLM.Client.format_error(error)
  def format_failure({:upstream_error, _} = error), do: Newbee.LLM.Client.format_error(error)
  def format_failure({:stream_error, _} = error), do: Newbee.LLM.Client.format_error(error)
  def format_failure({:stream_error, _, _} = error), do: Newbee.LLM.Client.format_error(error)

  def format_failure(%Req.TransportError{} = error),
    do: Newbee.LLM.Client.format_error(error)

  def format_failure(other), do: inspect(other)

  def project(sid, kind, payload) do
    case Control.binding(sid) do
      %{"task_id" => tid} = binding when is_binary(tid) ->
        case Store.get_task(tid) do
          {:ok, task} ->
            if Newbee.Colony.ConversationWork.current_event?(task, kind, payload) do
              if Newbee.Colony.ProjectRunner.local?(task) do
                Newbee.Colony.ProjectRunner.event(task, kind, payload)
              else
                Newbee.Colony.Remote.report(task, kind, payload)
                project_work(binding, task, kind, payload)
              end
            end

          _ ->
            :ok
        end

      _ ->
        :ok
    end
  end

  def project_remote(task, kind, payload),
    do:
      project_work(
        %{"bee_id" => task["assigned_bee_id"], "task_id" => task["id"]},
        task,
        kind,
        payload
      )

  defp project_work(binding, task, kind, payload) do
    activity = activity(kind, payload)

    if activity do
      Store.update(
        "tasks",
        task["id"],
        nil,
        &{:ok, Map.merge(&1, %{"activity" => activity, "activity_at" => now()})}
      )

      Store.append_trace(%{
        "colony_id" => task["colony_id"],
        "task_id" => task["id"],
        "bee_id" => binding["bee_id"],
        "type" => "tool_call",
        "channel" => "work",
        "text" => activity,
        "data" => safe_payload(payload),
        "created_at" => now()
      })
    end

    cond do
      Task.terminal?(task) or task["status"] == "pending_review" ->
        :ok

      task["conversation"] == true and kind in [:done, :text_end] and
          (task["consumed_context_revision"] || 0) < (task["context_revision"] || 0) ->
        :ok

      kind in [:done, :text_end] and Newbee.Colony.Workflow.managed?(task) and not active_delivery?(task) ->
        :ok

      kind in [:done, :text_end] and Newbee.Colony.Workflow.planning?(task) ->
        summary = value(payload, :summary) || value(payload, :body) || ""
        Newbee.Colony.Workflow.complete(task, summary, value(payload, :work_revision) || task["context_revision"])

      kind in [:done, :text_end] ->
        delivered =
          Store.all("deliveries")
          |> Enum.filter(&(&1["task_id"] == task["id"] and &1["status"] in ["accepted", "dispatching"]))
          |> Enum.sort_by(& &1["created_at"], :desc)
          |> List.first()

        work_revision =
          value(payload, :work_revision) ||
            if(task["conversation"],
              do: task["consumed_context_revision"] || 0,
              else: if(delivered, do: delivered["context_revision"], else: task["context_revision"])
            )

        settle_deliveries(task, "completed")
        summary = value(payload, :summary) || value(payload, :body) || "执行已结束，请查看会话。"

        evidence =
          Store.trace_for_colony(task["colony_id"],
            task_id: task["id"],
            channel: "work",
            limit: 100
          )
          |> Enum.map(&Map.take(&1, ~w(id seq text created_at)))

        case Work.submit(
               task["colony_id"],
               task["id"],
               %{
                 "content" => summary,
                 "work_revision" => work_revision,
                 "content_ref" => task["session_id"],
                 "evidence" => evidence
               },
               binding["bee_id"]
             ) do
          {:ok, honey} ->
            unless task["integration_required"], do: trace(task, "honey", summary, %{"honey_id" => honey["id"]})
            Newbee.Colony.Workflow.advance()
            if task["source"] == "team_run", do: Newbee.Colony.Team.stage_complete(stage_task(task["id"], task))

          _ ->
            :ok
        end

      kind == :ask ->
        settle_deliveries(task, "completed")
        question = value(payload, :question) || "需要你决定"

        Store.update(
          "tasks",
          task["id"],
          nil,
          &{:ok,
           Map.merge(&1, %{
             "status" => "blocked",
             "waiting_for" => "user",
             "next_step" => question,
             "question" =>
               if(task["conversation"],
                 do: Newbee.Colony.ConversationWork.question(task, payload),
                 else: safe_payload(payload)
               )
           })}
        )

        trace(task, "decision", question, safe_payload(payload))

      kind == :interrupted ->
        settle_deliveries(task, "paused")
        paused = Control.blocked?(task["colony_id"], task["assigned_bee_id"], task["id"])

        attrs =
          if paused do
            %{"resume_needed" => true}
          else
            %{
              "status" => "blocked",
              "waiting_for" => "user",
              "resume_needed" => false,
              "next_step" => interruption_next_step(task)
            }
          end

        Store.update("tasks", task["id"], nil, &{:ok, Map.merge(&1, attrs)})

      kind == :error ->
        settle_deliveries(task, "failed")
        message = value(payload, :message) || "执行错误"

        Store.update(
          "tasks",
          task["id"],
          nil,
          &{:ok, Map.merge(&1, %{"status" => "blocked", "next_step" => message})}
        )

        trace(task, "task", message, %{})

      true ->
        :ok
    end
  end

  defp active_delivery?(task) do
    Enum.any?(
      Store.all("deliveries"),
      &(&1["task_id"] == task["id"] and &1["status"] in ["accepted", "dispatching"] and
          &1["context_revision"] == task["context_revision"])
    )
  end

  defp settle_deliveries(task, status) do
    Store.all("deliveries")
    |> Enum.filter(&(&1["task_id"] == task["id"] and &1["status"] in ["accepted", "dispatching"]))
    |> Enum.each(fn d ->
      Store.update("deliveries", d["id"], nil, &{:ok, Map.put(&1, "status", status)})
    end)
  end

  defp trace(task, type, text, data),
    do:
      Store.append_trace(%{
        "colony_id" => task["colony_id"],
        "task_id" => task["id"],
        "bee_id" => task["assigned_bee_id"],
        "type" => type,
        "text" => text,
        "channel" => "colony",
        "data" => data,
        "created_at" => now()
      })

  defp activity(:tool_start, p), do: value(p, :title) || value(p, :name) || "执行工具"
  defp activity(:tool_result, _), do: nil
  defp activity(:tool_error, _), do: "工具执行出错"
  defp activity(:permission_ask, _), do: "等待操作授权"
  defp activity(:file_diff, p), do: "修改文件：" <> to_string(value(p, :path) || "")
  defp activity(_, _), do: nil

  defp interruption_next_step(task) do
    if Workflow.planning?(task),
      do: "方案阶段会话意外中断，已暂停当前工作。请核对已发生的外部操作后，返回任务卡继续方案讨论；不会自动重放未知操作。",
      else: "执行会话意外中断，已暂停当前工作。请核对已发生的外部操作后，点击“答复并继续”恢复；不会自动重放未知操作。"
  end

  defp value(p, key), do: Map.get(p, key) || Map.get(p, Atom.to_string(key))
  defp safe_payload(p), do: p |> Jason.encode!() |> Jason.decode!()
  defp now, do: System.system_time(:millisecond)
  # team_run 的 auto 闸门判定读的是任务快照（team.ex:494 status/result）。
  # 用 Work.submit/4 之前的快照会恒 :ignored（R2P-01：项目不闭环的根因），
  # 因此提交成功后再读一次最新任务；读不到才退回旧快照（行为与改动前一致）。
  defp stage_task(task_id, fallback) do
    case Store.get_task(task_id) do
      {:ok, fresh} -> fresh
      _ -> fallback
    end
  end
end
