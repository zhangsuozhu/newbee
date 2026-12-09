defmodule Newbee.Colony.ControlBlockedSessionTest do
  use ExUnit.Case, async: false

  alias Newbee.Colony.{Control, Store}

  setup do
    Store.clear_all()
    :ok = Store.put_colony(%{"id" => "col_test", "name" => "T", "status" => "active", "created_at" => 1})
    :ok = Store.put_bee(%{"id" => "bee_test", "kind" => "ai", "colony_id" => "col_test", "status" => "idle"})
    :ok
  end

  defp bind_task(sid, tid, task) do
    :ok =
      Store.put("conversations", %{
        "id" => sid,
        "colony_id" => "col_test",
        "bee_id" => "bee_test",
        "task_id" => tid,
        "visibility" => "work"
      })

    :ok = Store.put_task(task)
  end

  defp task(id, status, extra \\ %{}) do
    Map.merge(
      %{
        "id" => id,
        "colony_id" => "col_test",
        "assigned_bee_id" => "bee_test",
        "status" => status,
        "parent_task_id" => nil,
        "context_revision" => 0
      },
      extra
    )
  end

  test "terminal bound task does not strand foreground input" do
    for status <- ~w(done cancelled failed) do
      bind_task("sid_" <> status, "task_" <> status, task("task_" <> status, status))
      assert Control.blocked_session?("sid_" <> status) == false
      assert Control.loop_blocked?({:web_session, "sid_" <> status}) == false
    end
  end

  test "running bound task under work pause stays blocked" do
    bind_task("sid_run", "task_run", task("task_run", "running"))
    assert Control.blocked_session?("sid_run") == false

    :ok =
      Store.put("controls", %{
        "id" => Control.key("col_test", "work", "task_run"),
        "colony_id" => "col_test",
        "scope" => "work",
        "target_id" => "task_run",
        "paused" => true,
        "action" => "pause",
        "revision" => 1
      })

    # Work pause is enforced via blocked?/3 for dispatch; the session gate
    # only holds on colony/bee pause so foreground text is not stranded by
    # a stale binding. Assert the work gate itself is honoured by blocked?/3.
    assert Control.blocked?("col_test", "bee_test", "task_run") == true
  end

  test "colony pause still blocks the session" do
    bind_task("sid_col", "task_col", task("task_col", "done"))

    :ok =
      Store.put("controls", %{
        "id" => Control.key("col_test", "colony", "col_test"),
        "colony_id" => "col_test",
        "scope" => "colony",
        "target_id" => "col_test",
        "paused" => true,
        "action" => "pause",
        "revision" => 1
      })

    assert Control.blocked_session?("sid_col") == true
  end

  test "stale non-conversation delivery still blocks" do
    bind_task("sid_stale", "task_stale", task("task_stale", "running", %{"context_revision" => 2}))

    :ok =
      Store.put("deliveries", %{
        "id" => "dlv_stale",
        "task_id" => "task_stale",
        "status" => "accepted",
        "context_revision" => 1
      })

    assert Control.blocked_session?("sid_stale") == true
  end

  test "missing task stays blocked via work gate for dispatch but not session" do
    bind_task("sid_missing", "task_missing", task("task_missing", "running"))
    # Delete the task row by clearing and re-binding conversation only;
    # blocked?/3 must remain true (missing task), blocked_session? must not
    # strand on a dangling binding alone.
    Store.clear_all()
    :ok = Store.put_colony(%{"id" => "col_test", "name" => "T", "status" => "active", "created_at" => 1})
    :ok = Store.put_bee(%{"id" => "bee_test", "kind" => "ai", "colony_id" => "col_test", "status" => "idle"})

    :ok =
      Store.put("conversations", %{
        "id" => "sid_missing",
        "colony_id" => "col_test",
        "bee_id" => "bee_test",
        "task_id" => "task_missing",
        "visibility" => "work"
      })

    assert Control.blocked?("col_test", "bee_test", "task_missing") == true
    assert Control.blocked_session?("sid_missing") == false
  end
end
