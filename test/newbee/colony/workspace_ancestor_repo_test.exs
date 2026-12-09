defmodule Newbee.Colony.WorkspaceAncestorRepoTest do
  # R4P-04：源项目只是"别人的 git 仓里的一层目录"时，不得把工作区绑到祖先仓上。
  use ExUnit.Case, async: false

  alias Newbee.Colony.Workspace

  setup do
    base = Path.join(System.tmp_dir!(), "nb-anc-#{System.unique_integer([:positive])}")
    outer = Path.join(base, "outer")
    inner = Path.join(outer, "inner-project")
    File.mkdir_p!(inner)
    Application.put_env(:newbee, :global_root_override, Path.join(base, "state"))

    run = fn args, dir ->
      {out, code} = System.cmd("git", args, cd: dir, stderr_to_stdout: true)
      {String.trim(out), code}
    end

    {_, 0} = run.(["init", "-q", "."], outer)
    {_, 0} = run.(["symbolic-ref", "HEAD", "refs/heads/main"], outer)
    {_, 0} = run.(["config", "user.email", "t@t"], outer)
    {_, 0} = run.(["config", "user.name", "t"], outer)
    File.write!(Path.join(outer, "OUTER_PROJECT.txt"), "祖先项目的重要文件")
    {_, 0} = run.(["add", "-A"], outer)
    {_, 0} = run.(["commit", "-qm", "init"], outer)
    File.write!(Path.join(inner, "mycode.txt"), "用户在独立项目里的未提交代码")

    on_exit(fn ->
      Application.delete_env(:newbee, :global_root_override)
      File.rm_rf(base)
    end)

    {:ok, base: base, outer: outer, inner: inner, run: run}
  end

  test "祖先仓里的子目录：不注册 worktree、不把祖先文件铺进来", %{
    outer: outer,
    inner: inner,
    run: run
  } do
    task = %{
      "id" => "task-anc-#{System.unique_integer([:positive])}",
      "workflow" => %{"id" => "wf"},
      "workspace_source" => inner
    }

    _ = Newbee.Colony.Store.put("tasks", task)

    assert {:ok, path} = Workspace.ensure(task, inner)

    # 1) 没有把工作区注册进祖先仓
    {listing, 0} = run.(["worktree", "list", "--porcelain"], outer)
    registrations = listing |> String.split("\n") |> Enum.count(&String.starts_with?(&1, "worktree "))
    assert registrations == 1

    # 2) 用户文件在，祖先文件不在
    files = File.ls!(path)
    assert "mycode.txt" in files
    refute "OUTER_PROJECT.txt" in files

    # 3) 工作区里的 git 被显式阻断，不会穿透到祖先仓
    assert {:ok, git_body} = File.read(Path.join(path, ".git"))
    assert git_body =~ "gitdir: /nonexistent/"

    # 4) 常见操作 reset --hard 在这里**必然失败**（.git 被指向不存在的位置），
    #    这正是我们要的：git 命令明确报错，而不是把祖先文件铺进来。
    {reset_out, reset_code} = run.(["reset", "--hard", "HEAD"], path)
    assert reset_code != 0
    assert reset_out =~ "not a git repository" or reset_out =~ "不是一个 git 仓库"
    refute "OUTER_PROJECT.txt" in File.ls!(path)
    assert File.exists?(Path.join(inner, "mycode.txt"))
  end

  test "独立 git 仓仍然是 git_worktree（不得退化成文件系统副本）", %{base: base, run: run} do
    repo = Path.join(base, "standalone")
    File.mkdir_p!(repo)
    {_, 0} = run.(["init", "-q", "."], repo)
    {_, 0} = run.(["symbolic-ref", "HEAD", "refs/heads/main"], repo)
    {_, 0} = run.(["config", "user.email", "t@t"], repo)
    {_, 0} = run.(["config", "user.name", "t"], repo)
    File.write!(Path.join(repo, "a.txt"), "a")
    {_, 0} = run.(["add", "-A"], repo)
    {_, 0} = run.(["commit", "-qm", "init"], repo)
    File.write!(Path.join(repo, "dirty.txt"), "uncommitted")

    task = %{
      "id" => "task-solo-#{System.unique_integer([:positive])}",
      "workflow" => %{"id" => "wf"},
      "workspace_source" => repo
    }

    _ = Newbee.Colony.Store.put("tasks", task)

    assert {:ok, path} = Workspace.ensure(task, repo)
    {:ok, stored} = Newbee.Colony.Store.get("tasks", task["id"])
    assert get_in(stored, ["workspace", "kind"]) == "git_worktree"
    assert "dirty.txt" in File.ls!(path)
    assert is_binary(get_in(stored, ["workspace", "git_base"]))
  end

  # R4 dev 自审 D-B：`git init` 之后还没 commit 的独立项目，toplevel 是源目录、
  # `rev-parse --verify HEAD` 却失败。旧实现把这种情况并进「不是 git 仓」，
  # 于是工作区里没有 `.git` 占位，工作区的 `git add -A` 会直接改到**源项目**的索引。
  test "独立仓但 0 提交：也必须写 .git 占位，git 命令不得作用到源项目", %{base: base, run: run} do
    repo = Path.join(base, "no-commit")
    File.mkdir_p!(repo)
    {_, 0} = run.(["init", "-q", "."], repo)
    {_, 0} = run.(["symbolic-ref", "HEAD", "refs/heads/main"], repo)
    {_, 0} = run.(["config", "user.email", "t@t"], repo)
    {_, 0} = run.(["config", "user.name", "t"], repo)
    File.write!(Path.join(repo, "mycode.txt"), "用户在项目里的未提交代码")

    task = %{
      "id" => "task-nocommit-#{System.unique_integer([:positive])}",
      "workflow" => %{"id" => "wf"},
      "workspace_source" => repo
    }

    _ = Newbee.Colony.Store.put("tasks", task)

    assert {:ok, path} = Workspace.ensure(task, repo)
    {:ok, stored} = Newbee.Colony.Store.get("tasks", task["id"])
    assert get_in(stored, ["workspace", "kind"]) == "filesystem_copy"
    assert get_in(stored, ["workspace", "git_bind", "kind"]) == "blocked"
    assert get_in(stored, ["workspace", "git_bind", "reason"]) == "source_repo_has_no_commits"

    assert get_in(stored, ["workspace", "git_bind", "ancestor"]) ==
             String.trim(elem(run.(["rev-parse", "--show-toplevel"], repo), 0))

    # 工作区里的 git 必须失败，而不是穿透到源项目
    {toplevel, code} = run.(["rev-parse", "--show-toplevel"], path)
    assert code != 0
    refute toplevel =~ repo

    # 真正会污染源项目的动作：在工作区里新建文件再 `git add -A`。
    # 旧实现下这条 add 会成功并改到源项目的索引（实测 ADD_CODE=0 + 源索引出现 from_workspace）。
    File.write!(Path.join(path, "from_workspace.txt"), "work produced in workspace")
    {_, add_code} = run.(["add", "-A"], path)
    assert add_code != 0, "工作区里的 git add 必须失败（否则它作用在源项目上）"

    # 源项目的索引没有被工作区改动污染
    {status, 0} = run.(["status", "--porcelain"], repo)
    refute status =~ "from_workspace"
    assert File.read!(Path.join(repo, "mycode.txt")) == "用户在项目里的未提交代码"
  end
end
