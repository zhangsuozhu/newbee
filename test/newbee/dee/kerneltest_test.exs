defmodule Newbee.Agent.LoopTest do
  use ExUnit.Case, async: false
  alias Newbee.Agent.Loop
  alias Newbee.DEE.Evaluator
  alias Newbee.LLM.Client

  defmodule SteeringOwner do
    use GenServer
    def start_link(items), do: GenServer.start_link(__MODULE__, items)
    def init(items), do: {:ok, items}
    def handle_call(:take_steering, _from, [item | rest]), do: {:reply, {:ok, item}, rest}
    def handle_call(:take_steering, _from, []), do: {:reply, :none, []}
  end

  defp tool_msg(code, id \\ "call_1") do
    %{
      "role" => "assistant",
      "content" => "",
      "tool_calls" => [
        %{
          "id" => id,
          "type" => "function",
          "function" => %{"name" => "run_elixir", "arguments" => Jason.encode!(%{code: code})}
        }
      ]
    }
  end

  defp done_msg(summary) do
    %{
      "role" => "assistant",
      "content" => "final text",
      "tool_calls" => [
        %{
          "id" => "call_done",
          "type" => "function",
          "function" => %{"name" => "done", "arguments" => Jason.encode!(%{summary: summary})}
        }
      ]
    }
  end

  test "新会话用生成后的真实 session id 补齐 cache_key" do
    {:ok, ev} = Evaluator.start(mode: :local)

    {:ok, kernel} =
      Loop.start_link(
        client: Client.new(api_key: "test", cache_key: nil),
        evaluator: ev,
        client_fun: scripted([])
      )

    state = :sys.get_state(kernel)
    assert state.client.cache_key == "newbee-" <> state.session.id
    assert state.client.responses_checkpoint == Path.join(state.session.dir, "responses-continuation.json")

    switched = Client.new(api: "openai-responses", api_key: "test", responses_continuation: true)
    assert :ok = Loop.switch_model(kernel, switched)
    assert :sys.get_state(kernel).client.responses_checkpoint == state.client.responses_checkpoint

    GenServer.stop(kernel)
    Newbee.Session.delete(state.session.id)
  end

  @tag timeout: 120_000
  test "完整循环：run_elixir → 回填 → done，绑定留在求值器" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn _messages, _on_text -> {:ok, tool_msg("x = 40 + 2"), %{"total_tokens" => 10}} end,
      fn messages, _on_text ->
        # 断言工具结果被回填进 messages
        assert Enum.any?(messages, fn m ->
                 m["role"] == "tool" and m["content"] =~ "42"
               end)

        {:ok, done_msg("算完了"), %{"total_tokens" => 5}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session: false,
        client_fun: scripted(script)
      )

    assert {:done, "算完了"} = Loop.submit(kernel, "算个 42")
    # 绑定持久
    assert Enum.any?(Evaluator.bindings_summary(ev), &(&1.name == :x))
    # token 记账
    assert Loop.usage(kernel)["total_tokens"] == 15
  end

  test "模型只输出文本时 turn 结束" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn _messages, on_text ->
        on_text.("直接回答")
        {:ok, %{"role" => "assistant", "content" => "直接回答", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} = Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))
    assert {:text, "直接回答"} = Loop.submit(kernel, "hi")
  end

  test "忙时输入在下一次模型调用前注入同一个 turn" do
    {:ok, ev} = Evaluator.start(mode: :local)
    item = %{id: "steer1", kind: "text", origin: "user", text: "改用更小的改动"}
    {:ok, owner} = SteeringOwner.start_link([item])

    script = [
      fn _messages, _on_text ->
        {:ok, %{"role" => "assistant", "content" => "先检查现状", "tool_calls" => []}, %{}}
      end,
      fn messages, _on_text ->
        assert Enum.any?(messages, &(&1["role"] == "user" and &1["content"] == "改用更小的改动"))
        {:ok, %{"role" => "assistant", "content" => "已转向", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, owner: owner, client_fun: scripted(script))

    assert {:text, "已转向"} = Loop.submit(kernel, "开始")
  end

  test "internal system recovery submit uses a system message" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn messages, _on_text ->
        assert Enum.any?(messages, fn message ->
                 message["role"] == "system" and message["content"] == "恢复原任务并检查工作区"
               end)

        {:ok, %{"role" => "assistant", "content" => "继续执行", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:text, "继续执行"} = Loop.submit_system(kernel, "恢复原任务并检查工作区")
  end

  test "done 工具调用也回填 tool 响应（历史不留悬空 tool_calls）" do
    {:ok, ev} = Evaluator.start(mode: :local)
    script = [fn _m, _t -> {:ok, done_msg("完"), %{}} end]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:done, "完"} = Loop.submit(kernel, "x")

    msgs = :sys.get_state(kernel).messages
    # 新顺序：tool 紧跟 tool_calls，UI done 排在 tool 之后（2026-09-08 stall 调查）
    assert Enum.count(msgs) >= 3
    tool = Enum.at(msgs, -2)
    last = List.last(msgs)
    assert tool["role"] == "tool"
    assert tool["tool_call_id"] == "call_done"
    assert tool["content"] == "✓ done"
    assert last["role"] == "assistant"
    assert last["done"] == true
    assert last["content"] == "完"
  end

  test "恢复含悬空 tool_calls 的 transcript：载入时补占位（DeepSeek 400 根因）" do
    {:ok, ev} = Evaluator.start(mode: :local)
    sid = "test_repair_#{:erlang.unique_integer([:positive])}"
    s = Newbee.Session.open(sid)
    Newbee.Session.append(s, %{"role" => "user", "content" => "hi"})
    # 崩溃现场：assistant 带了 tool_calls，tool 响应永远没写进去
    Newbee.Session.append(s, tool_msg("1 + 1", "call_orphan"))

    script = [
      fn messages, _t ->
        assert Enum.any?(messages, fn m ->
                 m["role"] == "tool" and m["tool_call_id"] == "call_orphan" and
                   m["content"] =~ "outcome_unknown"
               end)

        {:ok, %{"role" => "assistant", "content" => "ok", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session_id: sid,
        client_fun: scripted(script)
      )

    assert {:text, "ok"} = Loop.submit(kernel, "继续")
    Newbee.Session.delete(sid)
  end

  test "模型返回空正文且无工具调用：不落空 assistant，且续跑而不是静默收尾（上游 400 根因）" do
    {:ok, ev} = Evaluator.start(mode: :local)
    counter = start_supervised!({Agent, fn -> 0 end})

    script =
      List.duplicate(
        fn _messages, _on_text ->
          case Agent.get_and_update(counter, fn n -> {n + 1, n + 1} end) do
            1 -> {:ok, %{"role" => "assistant", "content" => " \n "}, %{}}
            _ -> {:ok, %{"role" => "assistant", "content" => "fine"}, %{}}
          end
        end,
        4
      )

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    # 空回复不再是"这一轮的答案"：注入提醒后续跑，拿到真正的内容
    assert {:text, "fine"} = Loop.submit(kernel, "hi")

    msgs = :sys.get_state(kernel).messages

    refute Enum.any?(msgs, fn m ->
             m["role"] == "assistant" and String.trim(m["content"] || "") == "" and
               (m["tool_calls"] || []) == []
           end)
  end

  test "上游空流连着来：续跑用尽后明确报错，不再静默收尾" do
    {:ok, ev} = Evaluator.start(mode: :local)
    counter = start_supervised!({Agent, fn -> 0 end})

    script =
      List.duplicate(
        fn _messages, _on_text ->
          Agent.update(counter, &(&1 + 1))
          {:ok, %{"role" => "assistant", "content" => ""}, %{}}
        end,
        6
      )

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:error, {:empty_response, :empty_response}} = Loop.submit(kernel, "hi")

    # 首次 + 2 次自动续跑（@incomplete_turn_retries）后放弃，交给上层报错
    assert Agent.get(counter, & &1) == 3
  end

  test "max_tokens 截断：注入截断提醒后续跑，而不是当成说完" do
    {:ok, ev} = Evaluator.start(mode: :local)
    test_pid = self()

    script = [
      fn _messages, _on_text ->
        {:ok, %{"role" => "assistant", "content" => "半截", "_stop_reason" => "max_tokens"}, %{}}
      end,
      fn messages, _on_text ->
        send(test_pid, {:second_call_contents, Enum.map(messages, & &1["content"])})
        {:ok, %{"role" => "assistant", "content" => "完整回答"}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:text, "完整回答"} = Loop.submit(kernel, "hi")
    assert_received {:second_call_contents, contents}
    assert Enum.any?(contents, &(&1 =~ "[Truncated]"))
  end

  test "工具结果后只写计划不调工具：注入提醒自动续跑，不静默收尾" do
    {:ok, ev} = Evaluator.start(mode: :local)
    test_pid = self()

    script = [
      fn _messages, _on_text -> {:ok, tool_msg("x = 7 * 6"), %{}} end,
      fn _messages, _on_text ->
        {:ok, %{"role" => "assistant", "content" => "现在我去核对结果再继续。"}, %{}}
      end,
      fn messages, _on_text ->
        send(test_pid, {:nudged, Enum.map(messages, & &1["content"])})
        {:ok, done_msg("核对完成"), %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:done, "核对完成"} = Loop.submit(kernel, "算个 42 再核对")
    assert_received {:nudged, contents}
    assert Enum.any?(contents, &(&1 =~ "[Plan-only text]"))
  end

  test "工具后模型给出长结论：正常收尾，不误判伪收尾" do
    {:ok, ev} = Evaluator.start(mode: :local)

    long = String.duplicate("这是完整结论与证据说明。", 40)

    script = [
      fn _messages, _on_text -> {:ok, tool_msg("1 + 1"), %{}} end,
      fn _messages, _on_text -> {:ok, %{"role" => "assistant", "content" => long}, %{}} end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:text, ^long} = Loop.submit(kernel, "分析一下")
  end

  test "首轮短文本直接答疑：不注入计划提醒" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn _messages, _on_text -> {:ok, %{"role" => "assistant", "content" => "好的，没问题。"}, %{}} end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:text, "好的，没问题。"} = Loop.submit(kernel, "打个招呼")
  end

  test "热加载后的活动 Loop：提交前清理旧空 assistant" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn messages, _on_text ->
        refute Enum.any?(messages, fn m ->
                 m["role"] == "assistant" and String.trim(m["content"] || "") == "" and
                   (m["tool_calls"] || []) == []
               end)

        {:ok, %{"role" => "assistant", "content" => "fine", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session: false,
        client_fun: scripted(script)
      )

    :sys.replace_state(kernel, fn state ->
      %{state | messages: state.messages ++ [%{"role" => "assistant", "content" => ""}]}
    end)

    assert {:text, "fine"} = Loop.submit(kernel, "继续")
  end

  test "恢复含空 assistant 的 transcript：载入时丢弃（上游 400 根因）" do
    {:ok, ev} = Evaluator.start(mode: :local)
    sid = "test_repair_empty_#{:erlang.unique_integer([:positive])}"
    s = Newbee.Session.open(sid)
    Newbee.Session.append(s, %{"role" => "user", "content" => "hi"})
    # 污染现场：模型某轮返回了空正文且无工具调用的 assistant
    Newbee.Session.append(s, %{"role" => "assistant", "content" => "   "})
    Newbee.Session.append(s, %{"role" => "assistant", "content" => "ok", "tool_calls" => []})

    script = [
      fn messages, _t ->
        refute Enum.any?(messages, fn m ->
                 m["role"] == "assistant" and String.trim(m["content"] || "") == "" and
                   (m["tool_calls"] || []) == []
               end)

        {:ok, %{"role" => "assistant", "content" => "fine", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session_id: sid,
        client_fun: scripted(script)
      )

    assert {:text, "fine"} = Loop.submit(kernel, "继续")
    Newbee.Session.delete(sid)
  end

  test "恢复会话逐字复用首次 system prompt" do
    {:ok, ev} = Evaluator.start(mode: :local)
    sid = "test_prefix_resume_#{System.unique_integer([:positive, :monotonic])}_#{System.system_time(:microsecond)}"

    {:ok, first} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session_id: sid,
        client_fun: fn messages, _on_text ->
          assert List.first(messages)["role"] == "system"
          {:ok, %{"role" => "assistant", "content" => "one", "tool_calls" => []}, %{}}
        end
      )

    assert {:text, "one"} = Loop.submit(first, "first")
    first_prompt = :sys.get_state(first).messages |> List.first() |> Map.fetch!("content")
    GenServer.stop(first)

    {:ok, resumed} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session_id: sid,
        client_fun: fn messages, _on_text ->
          assert List.first(messages)["content"] == first_prompt
          {:ok, %{"role" => "assistant", "content" => "two", "tool_calls" => []}, %{}}
        end
      )

    assert {:text, "two"} = Loop.submit(resumed, "second")
    Newbee.Session.delete(sid)
  end

  test "Esc 中断：client 返回 {:interrupted, content} 时 turn 立即终止" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn _messages, on_text ->
        on_text.("部分生成")
        {:interrupted, "部分生成"}
      end
    ]

    {:ok, kernel} = Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))
    assert {:interrupted, "部分生成"} = Loop.submit(kernel, "hi")

    # 部分生成的 assistant 消息不入历史（避免悬空 tool_calls）
    msgs = :sys.get_state(kernel).messages
    refute Enum.any?(msgs, &(&1["role"] == "assistant" and &1["content"] == "部分生成"))
  end

  test "中断标志：新一轮提交自动清除（上一轮残留不影响下一轮）" do
    # R2P-02：中断位按会话 scope 隔离，不再有 VM 级全局位；
    # 这里用显式 scope 复刻"上一轮残留的 Esc 位"，断言新回合开始时被清掉。
    scope = Newbee.LLM.Client.register_interrupt_scope()
    client = %Newbee.LLM.Client{interrupt_scope: scope}
    Newbee.LLM.Client.interrupt(client)
    assert Newbee.LLM.Client.interrupted?(client)

    {:ok, ev} = Evaluator.start(mode: :local)
    script = [fn _messages, _on_text -> {:ok, %{"role" => "assistant", "content" => "ok", "tool_calls" => []}, %{}} end]
    {:ok, kernel} = Loop.start_link(client: client, evaluator: ev, session: false, client_fun: scripted(script))
    assert {:text, "ok"} = Loop.submit(kernel, "hi")
    refute Newbee.LLM.Client.interrupted?(client)
    refute Newbee.LLM.Client.interrupted?()
  end

  test "观察者异常不杀死回合 Loop" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [fn _messages, _on_text -> {:ok, %{"role" => "assistant", "content" => "ok", "tool_calls" => []}, %{}} end]

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session: false,
        render: fn _event -> raise "render failed" end,
        client_fun: scripted(script)
      )

    assert {:text, "ok"} = Loop.submit(kernel, "hi")
    assert Process.alive?(kernel)
  end

  test "中断标志在 execute_calls 阶段生效：不发起下一个工具调用" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn _messages, _on_text ->
        {:ok, tool_msg("1 + 1", "call_1"), %{}}
      end
    ]

    {:ok, kernel} = Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    # 会话级中断：通过 Loop.interrupt(kernel) 置本会话 client 的 scope flag。
    # submit 同步执行 turn，interrupt 需在 turn 进行中由外部触发——这里先置 flag
    # 再 submit，验证 execute_calls 第一个工具前即 halt（scope 在 init 时已注入 client）。
    Newbee.Agent.Loop.interrupt(kernel)
    assert {:interrupted, nil} = Loop.submit(kernel, "hi")
    # 中断只作用本会话 scope：另一会话的 client（不同 scope）不受影响
    other = %{interrupt_scope: Newbee.LLM.Client.new_interrupt_scope()}
    refute Newbee.LLM.Client.interrupted?(other)
  end

  test "正文 Elixir 代码块 fallback 执行后继续 turn" do
    {:ok, ev} = Evaluator.start(mode: :local)

    script = [
      fn _messages, _on_text ->
        {:ok,
         %{
           "role" => "assistant",
           "content" => "```elixir\nx = 40 + 2\nIO.inspect(x)\n```",
           "tool_calls" => []
         }, %{}}
      end,
      fn messages, _on_text ->
        fallback_call =
          Enum.find(messages, fn message ->
            message["role"] == "assistant" and
              Enum.any?(message["tool_calls"] || [], &String.starts_with?(&1["id"], "fallback-"))
          end)

        [call] = fallback_call["tool_calls"]

        assert Enum.any?(messages, fn message ->
                 message["role"] == "tool" and message["tool_call_id"] == call["id"] and
                   message["content"] =~ "42"
               end)

        assert Enum.any?(messages, &(&1["role"] == "system" and &1["content"] =~ "run_elixir"))
        {:ok, %{"role" => "assistant", "content" => "fallback complete", "tool_calls" => []}, %{}}
      end,
      fn _messages, _on_text ->
        # 上一条是 tool 结果、正文只是短收尾 → 计划文本守卫会续跑一次；
        # 这一轮给出终态文本以结束 turn。
        {:ok,
         %{
           "role" => "assistant",
           "content" => "fallback complete",
           "tool_calls" => [
             %{
               "id" => "call_done",
               "type" => "function",
               "function" => %{"name" => "done", "arguments" => Jason.encode!(%{"summary" => "fallback complete"})}
             }
           ]
         }, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session: false, client_fun: scripted(script))

    assert {:done, "fallback complete"} = Loop.submit(kernel, "run fallback")
    assert Enum.any?(Evaluator.bindings_summary(ev), &(&1.name == :x))
    assert Process.alive?(kernel)
  end

  defp scripted(script) do
    {:ok, agent} = Agent.start_link(fn -> script end)

    fn messages, on_text ->
      fun =
        Agent.get_and_update(agent, fn
          [f | rest] -> {f, rest}
          [] -> {nil, []}
        end)

      if fun, do: fun.(messages, on_text), else: {:error, :script_exhausted}
    end
  end

  @tag timeout: 60_000
  test "恢复含 usage/media 审计行的 transcript：请求历史过滤掉（Incorrect role information 根因）" do
    {:ok, ev} = Evaluator.start(mode: :local)

    sid = Integer.to_string(:erlang.unique_integer([:positive])) <> "_audit_rows"
    s = Newbee.Session.open(sid)
    Newbee.Session.append(s, %{"role" => "user", "content" => "hi"})
    Newbee.Session.append(s, %{"role" => "usage", "usage" => %{"total_tokens" => 10}})
    Newbee.Session.append(s, %{"role" => "assistant", "content" => "看图", "tool_calls" => []})
    Newbee.Session.append(s, %{"role" => "media", "content" => %{"url" => "/tmp/x.png"}})
    Newbee.Session.append(s, %{"role" => "usage", "usage" => %{"total_tokens" => 20}})

    script = [
      fn messages, _t ->
        roles = messages |> Enum.map(& &1["role"]) |> Enum.uniq()
        refute "usage" in roles, "usage 审计行泄漏进请求历史"
        refute "media" in roles, "media 审计行泄漏进请求历史"
        assert Enum.any?(messages, &(&1["role"] == "assistant" and &1["content"] == "看图"))
        {:ok, %{"role" => "assistant", "content" => "ok", "tool_calls" => []}, %{}}
      end
    ]

    {:ok, kernel} =
      Loop.start_link(client: %{}, evaluator: ev, session_id: sid, client_fun: scripted(script))

    assert {:text, "ok"} = Loop.submit(kernel, "继续")
    Newbee.Session.delete(sid)
  end

  test "切换会话根会同步 evaluator、元数据和 system prompt" do
    original = File.cwd!()
    base = Path.join(System.tmp_dir!(), "newbee-loop-root-#{System.unique_integer([:positive])}")
    root_a = Path.join(base, "a")
    root_b = Path.join(base, "b")
    sid = "test_workspace_root_#{System.unique_integer([:positive])}"
    File.mkdir_p!(root_a)
    File.mkdir_p!(root_b)
    {:ok, ev} = Evaluator.start(mode: :local, cwd: root_a)

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session_id: sid,
        root: root_a,
        client_fun: scripted([])
      )

    on_exit(fn ->
      if Process.alive?(kernel), do: GenServer.stop(kernel)
      if Process.alive?(ev), do: GenServer.stop(ev)
      if File.dir?(original), do: File.cd!(original)
      Newbee.Session.delete(sid)
      File.rm_rf!(base)
    end)

    assert Newbee.Session.cwd(sid) == root_a
    assert {:ok, ^root_b} = Loop.set_root(kernel, root_b)

    state = :sys.get_state(kernel)
    prompt = hd(state.messages)["content"]
    assert state.root == root_b
    assert Newbee.Session.cwd(sid) == root_b
    assert prompt =~ "Current project root: #{root_b}"
    refute prompt =~ "Current project root: #{root_a}\n"
    assert Newbee.Session.system_prompt(state.session) == prompt
    assert Evaluator.info(ev).cwd == root_b
    assert %{status: :ok, value: cwd_value, cwd: ^root_b} = Evaluator.eval(ev, "File.cwd!()")
    assert cwd_value == inspect(root_b)
  end

  test "进入同仓库 worktree 后自动把它提升为会话根" do
    original = File.cwd!()
    base = Path.join(System.tmp_dir!(), "newbee-loop-worktree-#{System.unique_integer([:positive])}")
    repo = Path.join(base, "repo")
    worktree = Path.join(base, "worktree")
    File.mkdir_p!(repo)
    File.write!(Path.join(repo, "base.txt"), "base\n")
    assert {_, 0} = System.cmd("git", ["-C", repo, "init", "-q"])
    assert {_, 0} = System.cmd("git", ["-C", repo, "add", "base.txt"])

    assert {_, 0} =
             System.cmd("git", [
               "-C",
               repo,
               "-c",
               "user.email=test@local",
               "-c",
               "user.name=test",
               "commit",
               "-q",
               "-m",
               "base"
             ])

    assert {_, 0} =
             System.cmd("git", ["-C", repo, "worktree", "add", "-q", "-b", "session-worktree", worktree])

    {:ok, ev} = Evaluator.start(mode: :local, cwd: repo)
    test_pid = self()
    code = "File.cd!(" <> inspect(worktree) <> ")"

    script = [
      fn _messages, _on_text -> {:ok, tool_msg(code), %{}} end,
      fn _messages, _on_text -> {:ok, done_msg("worktree ready"), %{}} end
    ]

    {:ok, kernel} =
      Loop.start_link(
        client: %{},
        evaluator: ev,
        session: false,
        root: repo,
        render: fn event -> send(test_pid, event) end,
        client_fun: scripted(script)
      )

    on_exit(fn ->
      if Process.alive?(kernel), do: GenServer.stop(kernel)
      if Process.alive?(ev), do: GenServer.stop(ev)
      if File.dir?(original), do: File.cd!(original)
      File.rm_rf!(base)
    end)

    assert {:done, "worktree ready"} = Loop.submit(kernel, "switch")
    assert_receive {:workspace_changed, ^worktree}

    state = :sys.get_state(kernel)
    assert state.root == worktree
    assert Evaluator.info(ev).cwd == worktree
    assert hd(state.messages)["content"] =~ "Current project root: #{worktree}"
    assert %{status: :ok, value: cwd_value, cwd: ^worktree} = Evaluator.eval(ev, "File.cwd!()")
    assert cwd_value == inspect(worktree)
  end
end

:ok
