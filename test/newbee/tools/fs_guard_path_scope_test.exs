defmodule Newbee.Tools.FsGuardPathScopeTest do
  # guard_path 的归属判定：解析后的真实路径 vs 内核落点必须一致（R4P-01）
  use ExUnit.Case, async: false

  alias Newbee.Tools.Fs

  setup do
    base = Path.join(System.tmp_dir!(), "nb-guard-#{System.unique_integer([:positive])}")
    project = Path.join(base, "project")
    outside = Path.join(base, "outside")
    File.mkdir_p!(Path.join(project, "sub"))
    File.mkdir_p!(outside)
    File.ln_s!(outside, Path.join(project, "link"))
    File.ln_s!(Path.join(project, "sub"), Path.join(project, "self"))
    File.ln_s!("../outside", Path.join(project, "rel"))

    on_exit(fn -> File.rm_rf(base) end)
    {:ok, base: base, project: project, outside: outside}
  end

  # 注意：guard_path 以 File.cwd!() 为工程根，测试期间必须真的切进去。
  defp in_project(project, fun) do
    previous = File.cwd!()
    File.cd!(project)

    try do
      fun.()
    after
      File.cd!(previous)
    end
  end

  test "符号链接 + .. 不得被判成树内（旧实现的核心缺陷）", %{project: project, outside: outside} do
    in_project(project, fn ->
      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_path("link/../escaped.txt")
      refute File.exists?(Path.join(Path.dirname(project), "escaped.txt"))
      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_path("rel/x.txt")
      refute File.exists?(Path.join(outside, "x.txt"))
    end)
  end

  test "符号链接环被判拒绝而不是抛异常", %{project: project} do
    in_project(project, fn ->
      File.ln_s!("loop2", Path.join(project, "loop1"))
      File.ln_s!("loop1", Path.join(project, "loop2"))
      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_path("loop1/x.txt")
    end)
  end

  test "树内路径（含 .. 归一）仍然放行", %{project: project} do
    in_project(project, fn ->
      assert :ok = Fs.guard_path("ok.txt")
      assert :ok = Fs.guard_path("sub/../ok2.txt")
      assert :ok = Fs.guard_path("self/../ok3.txt")
      assert :ok = Fs.guard_path("sub/deep/../../ok4.txt")
    end)
  end

  test "产品状态根按会话隔离（R4P-02）", %{} do
    state = Newbee.GlobalStore.root()

    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "model.json"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "model.json.v1.bak"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "config.json"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "rules.json"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "events.jsonl"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "sessions/other.jsonl"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "session-artifacts/other/a.png"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "personas/main.json"))

    # 共享暂存区与用户临时目录必须继续可写，否则 /approve 与调试输出全断
    assert :ok = Fs.guard_path(Path.join(state, "staging/1.json"))
    assert :ok = Fs.guard_path(Path.join(state, "spill/abc.txt"))
    assert :ok = Fs.guard_path(Path.join(state, "cache/x.bin"))
    assert :ok = Fs.guard_path(Path.join(state, "tmp-x/y.txt"))
  end

  # R4 dev 自审 D-F：产品状态根曾按「名单之内拒绝、名单之外放行」（fail-open）判定，
  # `xgroups/`（跨设备群 store + 连接凭据）、`bundles/`、`deepseek.json`（含 API key）
  # 实测全部可写。现在改成 fail-closed：名单只用来放宽。
  test "状态根下未知目录与凭据类文件默认拒绝（fail-closed，R4 dev D-F）" do
    state = Newbee.GlobalStore.root()

    for rel <- [
          "xgroups/store-dev.json",
          "xgroups/worker-connections.json",
          "bundles/gene.json",
          "deepseek.json",
          "deepseek.json.bak",
          "agents/a/result.json",
          "evaluations/e.json",
          "submissions/s.json",
          "bindings/x.etf",
          "browser/tmp/x",
          "environment.json",
          "dev.flags",
          "某个以后才新增的状态目录/x.json"
        ] do
      assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, rel)),
             "#{rel} 必须被拒绝（fail-closed）"
    end
  end

  # 自审 D-E：状态根自身曾被判 :ok，于是 rm_rf 状态根等于一次删掉全部会话/记忆/凭据。
  test "状态根自身不得被判为可写（R4 dev D-E）" do
    state = Newbee.GlobalStore.root()
    assert state != "/"
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(state)
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(state <> "/")
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(state <> "/.")
  end

  # 自审 D-A：绝对化之后的中间段如果**不存在**，旧实现在那里直接按字面拼接收工，
  # 于是 `nonexist/../../escaped.txt` 被判成树内，而 write! 会 mkdir_p 后写到树外。
  test "不存在的中间段 + .. 也不得逃出工程树（R4 dev D-A）" do
    base = Path.join(System.tmp_dir!(), "nb-guard-enoent-#{System.unique_integer([:positive])}")
    project = Path.join(base, "project")
    File.mkdir_p!(project)
    on_exit(fn -> File.rm_rf(base) end)

    in_project(project, fn ->
      for path <- [
            "nonexist/../../escaped.txt",
            "a/b/../../../escaped.txt",
            "nonexist/../sub/../../escaped.txt"
          ] do
        assert {:error, %{reason: :out_of_bounds}} = Fs.guard_path(path), "#{path} 必须被拒绝"
        assert_raise ArgumentError, ~r/Out-of-tree write refused/, fn -> Fs.write!(path, "x") end
      end

      # 真的没有被写出去（守卫判错但写成功时的兜底）
      refute File.exists?(Path.join(base, "escaped.txt"))
      refute File.exists?(Path.join(Path.dirname(base), "escaped.txt"))
    end)
  end

  # 自审 D-C：hops 曾按「每段路径」计数，45 层深的合法目录被判成「符号链接过深」。
  test "深目录（45 段，全部真实存在）必须放行；超长符号链接链必须拒绝（R4 dev D-C）" do
    base = Path.join(System.tmp_dir!(), "nb-guard-deep-#{System.unique_integer([:positive])}")
    deep = Path.join([base | Enum.map(1..45, fn i -> "d#{i}" end)])
    File.mkdir_p!(deep)
    on_exit(fn -> File.rm_rf(base) end)

    in_project(base, fn ->
      assert :ok = Fs.guard_path(deep)
      assert :ok = Fs.write!(Path.join(deep, "f.txt"), "deep ok")
      assert File.read!(Path.join(deep, "f.txt")) == "deep ok"

      # 45 跳符号链接链仍然必须被判拒绝（上限 40 针对的是「展开次数」）
      Enum.each(1..45, fn i ->
        File.ln_s!("chain#{i + 1}", Path.join(base, "chain#{i}"))
      end)

      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_path(Path.join(base, "chain1"))
    end)
  end

  test "真实细节：本会话自己的 transcript 允许，别人的拒绝" do
    state = Newbee.GlobalStore.root()
    sid = "sid-under-test"
    Newbee.Session.set_current(sid)
    on_exit(fn -> Newbee.Session.set_current(nil) end)

    assert :ok = Fs.guard_path(Path.join(state, "sessions/#{sid}.jsonl"))
    assert :ok = Fs.guard_path(Path.join(state, "session-artifacts/#{sid}/a.png"))
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "sessions/sid-other.jsonl"))

    assert {:error, %{reason: :cross_session}} =
             Fs.guard_path(Path.join(state, "session-artifacts/sid-other/a.png"))
  end

  # 自审 D-G：arch 版还放行 `sid <> "-"` 前缀，于是本会话能写
  # `sessions/<自己 id>-别话-后缀.jsonl`（实测 :ok）。会话作用域必须按精确 id 判定。
  test "会话作用域只认精确 id，不得用前缀猜（R4 dev D-G）" do
    state = Newbee.GlobalStore.root()
    sid = "sid-scope"
    Newbee.Session.set_current(sid)
    on_exit(fn -> Newbee.Session.set_current(nil) end)

    for rel <- [
          "sessions/#{sid}-evil.jsonl",
          "sessions/#{sid}.evil.jsonl",
          "sessions/#{sid}x.jsonl",
          "sessions/#{sid}-other/sneaky.jsonl",
          "session-artifacts/#{sid}-evil/a.png",
          "session-artifacts/#{sid}.evil/a.png"
        ] do
      assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, rel)),
             "#{rel} 不是本会话的文件，必须拒绝"
    end

    # 无会话身份时，任何会话文件都拒绝（fail-closed）
    Newbee.Session.set_current(nil)
    assert {:error, %{reason: :cross_session}} = Fs.guard_path(Path.join(state, "sessions/#{sid}.jsonl"))
  end

  # R5/B1: Colony 工作区用绝对符号链接把 deps/_build 接到源项目。
  # 写守卫必须继续拒绝（不能借放行写穿到源项目），但只读入口必须能打开。
  test "工作区 deps/_build 符号链接：只读放行、写入拒绝、.. 逃逸拒绝（R5 B1）" do
    base = Path.join(System.tmp_dir!(), "nb-guard-r5-#{System.unique_integer([:positive])}")
    source = Path.join(base, "source")
    ws = Path.join([source, ".newbee", "workspaces", "colony-x"])
    File.mkdir_p!(Path.join(source, "deps/demo/lib"))
    File.write!(Path.join(source, "deps/demo/lib/demo.ex"), "defmodule Demo do\nend\n")
    File.mkdir_p!(Path.join(source, "_build/test/lib/demo/ebin"))
    File.write!(Path.join(source, "_build/test/lib/demo/ebin/demo.beam"), "beam")
    File.mkdir_p!(ws)
    File.ln_s!(Path.join(source, "deps"), Path.join(ws, "deps"))
    File.ln_s!(Path.join(source, "_build"), Path.join(ws, "_build"))
    on_exit(fn -> File.rm_rf(base) end)

    in_project(ws, fn ->
      # 只读放行
      assert :ok = Fs.guard_read_path("deps/demo/lib/demo.ex")
      assert :ok = Fs.guard_read_path("_build/test/lib/demo/ebin/demo.beam")
      assert %{tag: _} = Newbee.Tools.Edit.show("deps/demo/lib/demo.ex")

      # 写入仍拒绝（放行没打开写口子）
      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_path("deps/demo/lib/demo.ex")
      assert_raise ArgumentError, fn -> Fs.write!("deps/demo/lib/demo.ex", "mutated") end

      # Edit.patch 写路径仍走写守卫：只读放行不能变成可写穿透
      snap = Newbee.Tools.Edit.show("deps/demo/lib/demo.ex")

      assert_raise Newbee.Tools.Edit.RejectError, fn ->
        Newbee.Tools.Edit.patch(%{
          path: "deps/demo/lib/demo.ex",
          tag: snap.tag,
          edits: [%{op: :replace, range: 1..1, content: "defmodule Mutated do\nend"}]
        })
      end

      assert File.read!(Path.join(source, "deps/demo/lib/demo.ex")) == "defmodule Demo do\nend\n"

      # .. 逃逸仍拒绝（deps/../x 落回工作区根之外的真实路径时拒绝）
      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_read_path("deps/../escaped.txt")
      assert {:error, %{reason: :out_of_bounds}} = Fs.guard_read_path("../escaped.txt")
    end)
  end
end
