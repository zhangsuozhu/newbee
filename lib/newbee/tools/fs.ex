defmodule Newbee.Tools.Fs do
  # -- 宽容参数：路径/内容多形态归一 --
  defp normalize_path(path) when is_binary(path), do: path
  defp normalize_path(path) when is_atom(path), do: to_string(path)
  defp normalize_path(%{path: p}) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path(%{"path" => p}) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path(%{dir: p}) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path(%{"dir" => p}) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path(%{file: p}) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path(%{"file" => p}) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path([p]) when is_binary(p) or is_atom(p), do: normalize_path(p)
  defp normalize_path(other) when is_list(other) and length(other) == 1, do: normalize_path(hd(other))
  defp normalize_path(other), do: to_string(other)

  defp normalize_content(c) when is_binary(c), do: c
  defp normalize_content(%{content: c}) when is_binary(c), do: c
  defp normalize_content(%{"content" => c}) when is_binary(c), do: c
  defp normalize_content(c) when is_list(c), do: IO.iodata_to_binary(c)
  defp normalize_content(c) when is_number(c), do: to_string(c)
  defp normalize_content(nil), do: ""
  defp normalize_content(c), do: to_string(c)

  @moduledoc """
  Writes/deletes/listing; prefer `Newbee.read/1` for reads.

  Tolerant path args: `binary` | `atom` | `%{path: p}` | `%{"path" => p}` | `[p]` all normalize to a path value;
  `write` content also takes `binary` | `%{content: c}`.

  - Writes land in Staging first (Newbee.Staging), flushed to disk on /approve — the rollback promise of the lenient sandbox;
  - `read/1` returns `{:ok, content} | {:error, reason}`, `read!/1` returns content directly (raises when missing); paths stay inside the project tree (workspace isolation).

  ## Functions
  - `read(path)` — read a file; `{:ok, content} | {:error, reason}`.
  - `read!(path)` — read a file; raises `File.Error` when missing.
  - `write(path, content)` — staged write; returns entry `id` (integer) or `:direct`; needs `/approve` to hit disk.
  - `write!(path, content)` — write through to disk (dangerous, skips staging); `:ok` on success, emits an inline diff event.
  - `append!(path, content)` — append to a file, straight to disk; `:ok`.
  - `rm(path)` — delete a file; `:ok | {:error, reason}`.
  - `rm_rf(path)` — recursive delete (hazardous, audited); `{:ok, [deleted]} | {:error, reason}`.
  - `exists?(path)` — whether the file exists.
  - `guard_path(path)` — workspace isolation check; `:ok` when legal, else `{:error, %{reason: :out_of_bounds, hint: _}}`.
  - `guard_path!(path)` — bang variant; raises `ArgumentError` on illegal paths.
  - `guard_read_path(path)` — read-only variant of the guard (allows in-tree `deps`/`_build` symlinks for reads); same `:ok | {:error, _}` shape.
  - `ls(dir)` — list one directory level; `[entry]` (dirs end with `/`) or `{:error, reason}`.
  - `tree(root)` — walk the project tree (skips `_build/deps/.git/node_modules/cover`); relative-path `[String.t()]`.
  - `size(path)` — file size in bytes, `non_neg_integer()`; `0` when missing.
  - `write_base64(path, base64)` — base64 write, no Elixir escaping involved.
  - `write_content(path, content)` — smart write: `base64:`-prefixed content is decoded first.

  ## Runnable example
      {:ok, c} = Newbee.Tools.Fs.read("README.md")
        {:ok, c} = Newbee.Tools.Fs.read(%{path: "README.md"})
        {:ok, c} = Newbee.Tools.Fs.read(:"README.md")
        {:ok, c} = Newbee.Tools.Fs.read(["README.md"])
      c = Newbee.Tools.Fs.read!("mix.exs")
      id_or_direct = Newbee.Tools.Fs.write("tmp/hello.txt", "hello")
      :ok = Newbee.Tools.Fs.write!("tmp/a.txt", "direct")
      :ok = Newbee.Tools.Fs.append!("tmp/log.txt", "line\n")
      true = Newbee.Tools.Fs.exists?("mix.exs")
      :ok = Newbee.Tools.Fs.guard_path("tmp/safe.txt")
      :ok = Newbee.Tools.Fs.guard_path!("tmp/safe.txt")
      :ok = Newbee.Tools.Fs.guard_read_path("deps/demo/lib/demo.ex")
      Newbee.Tools.Fs.ls("lib/newbee/tools")
      Newbee.Tools.Fs.tree(".") |> Enum.take(3)
      Newbee.Tools.Fs.size("mix.exs")
      :ok = Newbee.Tools.Fs.rm("tmp/hello.txt")
      {:ok, _deleted} = Newbee.Tools.Fs.rm_rf("tmp/generated")
    :ok = Newbee.Tools.Fs.write_base64("tmp/out.txt", Base.encode64("hello"))
    :ok = Newbee.Tools.Fs.write_content("tmp/out2.txt", "base64:" <> Base.encode64(content))
  """

  @spec guard_read_path(binary()) :: :ok | {:error, map()}
  @doc """
  Read-safety check for the edit surface (`Edit.show` needs it read-only).

  R5/B1: `deps` / `_build` under a Colony workspace are absolute symlinks to the
  source project's real directories. `guard_path/1` (write isolation) rejects them
  as `:out_of_bounds`, which also blocked **read-only** inspection of dependency
  sources. This read guard deliberately differs from the write guard:

    * paths inside the current project tree are always `:ok`;
    * paths that traverse an in-tree `deps` / `_build` symlink are `:ok` for reads;
    * everything else is decided exactly like `guard_path/1`.

  It never grants writes: `write` / `write!` / `append!` / `rm` / `rm_rf` keep using
  `guard_path/1`, so these links stay read-only.
  """
  def guard_read_path(path), do: read_guard(path)

  defp read_guard(path) do
    path = normalize_path(path)

    case read_link_grant(path) do
      :ok -> :ok
      :no -> guard_path(path)
    end
  end

  # Grant only when the *resolved* path lands inside the resolved artifact dir.
  # `deps/../x` resolves outside that dir, so it falls through to guard_path/1.
  defp read_link_grant(path) do
    {root, _newbee_roots} = resolved_roots()

    case safe_resolve(path) do
      {:ok, real} ->
        cond do
          inside?(real, root) -> :no
          true -> artifact_grant?(path, root, real)
        end

      :too_deep ->
        :no
    end
  end

  defp artifact_grant?(path, root, real) do
    cwd = File.cwd!()
    abs_segs = absolutize(path, cwd)
    root_segs = absolutize(root, cwd)

    with n when is_integer(n) <- prefix_len(abs_segs, root_segs),
         name when name in ["deps", "_build"] <- Enum.at(abs_segs, n),
         link_abs <- join_abs(Enum.take(abs_segs, n + 1)),
         true <- match?({:ok, %File.Stat{type: :symlink}}, File.lstat(link_abs)),
         {:ok, target} <- safe_resolve(link_abs),
         true <- inside?(real, target) do
      :ok
    else
      _ -> :no
    end
  end

  defp prefix_len([], _root), do: 0
  defp prefix_len(_segs, []), do: 0

  defp prefix_len([h | t], [h | rest]) do
    case prefix_len(t, rest) do
      n when is_integer(n) -> n + 1
      other -> other
    end
  end

  defp prefix_len(_, _), do: nil

  @doc "Read a file. Returns {:ok, content} | {:error, reason}."
  def read(path) do
    path = normalize_path(path)
    File.read(path)
  end

  @doc "Read a file (raises when missing)."
  def read!(path) do
    path = normalize_path(path)
    File.read!(path)
  end

  @doc "Staged file write; returns the staging entry id.

  No Staging process runs on evaluator nodes — proxies back to the host VM via Newbee.Host;
  falls back to a direct write when the host has no staging area (app not started)."
  def write(path, content) do
    path = normalize_path(path)
    content = normalize_content(content)

    with :ok <- guard_path(path) do
      case Newbee.Host.call(Newbee.Staging, :stage, [path, content, :fs_write]) do
        id when is_integer(id) ->
          id

        _ ->
          # 主 VM 暂存区不可用（badrpc / 未启动）：直接落盘
          File.mkdir_p!(Path.dirname(path))
          File.write!(path, content)
          :direct
      end
    end
  end

  @doc "Write a file straight to disk, no staging. Dangerous, use sparingly. Emits an inline diff event after writing."
  def write!(path, content) do
    path = normalize_path(path)
    content = normalize_content(content)
    guard_path!(path)
    old = if File.exists?(path), do: File.read!(path), else: ""
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content)
    emit_diff(path, old, content)
    :ok
  end

  @doc "Append to a file (straight to disk — appends do not stage)."
  def append!(path, content) do
    path = normalize_path(path)
    content = normalize_content(content)
    guard_path!(path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, content, [:append])
    :ok
  end

  @doc "Delete a file. Returns :ok | {:error, reason}."
  def rm(path) do
    path = normalize_path(path)
    with :ok <- guard_path(path), do: File.rm(path)
  end

  @doc "Recursive delete (high risk, audited)."
  def rm_rf(path) do
    path = normalize_path(path)

    with :ok <- guard_path(path) do
      Newbee.Host.emit(:audit, {:audit, :dangerous_code, ["File.rm_rf!", path]})
      File.rm_rf(path)
    end
  end

  # 内联 diff 事件（§5.1）：节点上经 Host 代理回主 VM 总线
  defp emit_diff(path, old, new) do
    if old != new do
      Newbee.Host.emit(
        :file_diff,
        {:file_diff, path, Enum.join(Newbee.Diff.lines(old, new), "\n"), Newbee.Diff.stats(old, new)}
      )
    end

    :ok
  end

  @doc """
  Workspace isolation: write ops stay inside the project tree or the *own session* scope
  of `~/.newbee`; non-bang calls return a structured error, bang calls still raise `ArgumentError`.

  归属判定基于**解析后的真实路径**：旧实现先做 `Path.expand`（纯词法折叠）再比字符串前缀，
  `deps/../x`、`link/../x` 这类"看起来在树内"的路径会被放行，而内核按符号链接实际写到树外。
  现在从根开始逐段解析符号链接（`realpath -m` 语义：缺失的尾段按字面保留），纯 Elixir，不 fork。

  `~/.newbee` 不再整树放行：产品自身状态（配置、事件流、记忆、角色/技能/插件源、别的会话的
  transcript 与制品）一律 `:cross_session`；共享暂存区（`staging/`、`spill/`、`cache/`、
  `.newbee-tmp/`）与用户自建的临时目录保持可写。

  Soft boundary: raw File.write! inside run_elixir bypasses it — it constrains the recommended API;
  hard isolation is audit/snapshot.
  """
  def guard_path(path) do
    path = normalize_path(path)
    {root, newbee_roots} = resolved_roots()

    case safe_resolve(path) do
      {:ok, real} -> decide(path, real, root, newbee_roots)
      :too_deep -> {:error, %{reason: :out_of_bounds, hint: "Symlink chain too deep: #{path}"}}
    end
  end

  # 符号链接环/超长链是"路径不可判定"，按拒绝处理而不是让异常冒到调用方。
  defp safe_resolve(path) do
    {:ok, resolve_path(path)}
  rescue
    ArgumentError -> :too_deep
  end

  defp decide(path, real, root, newbee_roots) do
    cond do
      inside?(real, root) ->
        :ok

      base = Enum.find(newbee_roots, &inside?(real, &1)) ->
        case newbee_scope(real, base) do
          :ok -> :ok
          :deny -> {:error, refusal(path, real, :cross_session)}
        end

      true ->
        {:error, refusal(path, real, :out_of_bounds)}
    end
  end

  defp refusal(path, real, reason) do
    hint =
      case reason do
        :cross_session ->
          "Cross-session write refused: #{path} 不在本会话作用域内（允许：sessions/<本会话>、" <>
            "session-artifacts/<本会话>、staging/、spill/、cache/、.newbee-tmp/）"

        _ ->
          "Out-of-tree write refused: #{path} (write long output under .newbee-tmp/)"
      end

    %{reason: reason, hint: hint, path: path, resolved: real}
  end

  # 逐段解析符号链接 + `..` 弹栈。`realpath -m` 语义：不存在的尾段按字面保留。
  @max_symlink_hops 40
  @roots_cache {__MODULE__, :resolved_roots}
  @cwd_segments_cache {__MODULE__, :cwd_segments}

  defp resolved_roots do
    cwd = File.cwd!()
    # GlobalStore 根可以被 :global_root_override 改（测试与产品都在用），必须进缓存键，
    # 否则同一个进程先跑测试再跑产品就会拿着上一个根做判定。
    state_root = Newbee.GlobalStore.root()

    case Process.get(@roots_cache) do
      {^cwd, ^state_root, root, newbee_roots} ->
        {root, newbee_roots}

      _ ->
        root = resolve_path(cwd)

        newbee_roots =
          [Path.join(System.user_home!(), ".newbee"), state_root]
          |> Enum.reject(&(is_nil(&1) or &1 == ""))
          |> Enum.map(&resolve_path/1)
          |> Enum.uniq()

        Process.put(@roots_cache, {cwd, state_root, root, newbee_roots})
        Process.put(@cwd_segments_cache, {cwd, absolutize(cwd, cwd), root})
        {root, newbee_roots}
    end
  end

  # 工程树内的路径占绝大多数。cwd 的真实路径已缓存，所以只解析 cwd 之后的那几段，
  # 不必每次从 `/` 重走一遍（`lstat` 是这个函数的主要成本）。
  defp resolve_path(path) do
    {cwd, cwd_segs, cwd_real} = cwd_cache()
    segs = absolutize(path, cwd)

    if String.starts_with?(path, "/") or not under_segments?(segs, cwd_segs) do
      join_abs(walk_components(segs, [], 0))
    else
      rest = Enum.drop(segs, length(cwd_segs))
      join_abs(walk_components(rest, Path.split(cwd_real) |> Enum.reject(&(&1 in ["/", "."])), 0))
    end
  end

  defp cwd_cache do
    cwd = File.cwd!()

    case Process.get(@cwd_segments_cache) do
      {^cwd, segs, real} ->
        {cwd, segs, real}

      _ ->
        segs = absolutize(cwd, cwd)
        real = join_abs(walk_components(segs, [], 0))
        Process.put(@cwd_segments_cache, {cwd, segs, real})
        {cwd, segs, real}
    end
  end

  defp under_segments?(_segs, []), do: true
  defp under_segments?([s | rest], [s | crets]), do: under_segments?(rest, crets)
  defp under_segments?(_, _), do: false

  defp join_abs([]), do: "/"
  defp join_abs(segs), do: "/" <> Enum.join(segs, "/")

  # `realpath -m` 语义：只做"绝对化 + 逐段解析"，**不**在解析符号链接前折叠 `..`
  # （`Path.expand` 的词法折叠正是旧实现逃逸的根因）。`~` 仍按用户家目录展开。

  defp absolutize(path, cwd) do
    segs =
      case Path.split(path) do
        ["~" | rest] -> Path.split(System.user_home!()) ++ rest
        ["/" | _] = abs -> abs
        rel -> Path.split(cwd) ++ rel
      end

    Enum.reject(segs, &(&1 in ["/", "."]))
  end

  defp walk_components([], acc, _hops), do: acc

  # 只有「展开符号链接」才消耗 hops。旧版把普通路径段也计数，45 层深的合法目录
  # （node_modules / Java 包名那种）会被判成「符号链接过深」而拒绝 —— 自审 D-C。
  defp walk_components(_segs, _acc, hops) when hops > @max_symlink_hops,
    do: raise(ArgumentError, "symlink too deep")

  defp walk_components([".." | rest], acc, hops), do: walk_components(rest, Enum.drop(acc, -1), hops)

  defp walk_components([seg | rest], acc, hops) do
    candidate = "/" <> Enum.join(acc ++ [seg], "/")

    case File.lstat(candidate) do
      {:ok, %File.Stat{type: :symlink}} ->
        target = File.read_link!(candidate)
        segs = Path.split(target) |> Enum.reject(&(&1 in ["/", "."]))
        base = if Path.type(target) == :absolute, do: [], else: acc
        walk_components(segs ++ rest, base, hops + 1)

      {:error, :enoent} ->
        # 缺失段之下不可能再出现符号链接，剩下的段可以按字面折叠；但 `..` 会把我们带回
        # 已存在的目录（那里可能有链接），所以一弹回已存在区域就交回 walk_components。
        # 旧版在这里直接收工，`nonexist/../../escaped.txt` 被判成工程树内、内核却写到树外
        # （自审 D-A：实测 LANDED_OUTSIDE=true）。
        walk_missing(rest, acc ++ [seg])

      _ ->
        walk_components(rest, acc ++ [seg], hops)
    end
  end

  defp walk_missing(segs, acc), do: walk_missing(segs, acc, 0)

  defp walk_missing([], acc, _depth), do: acc
  defp walk_missing([".." | rest], acc, 0), do: walk_components([".." | rest], acc, 0)
  defp walk_missing([".." | rest], acc, depth), do: walk_missing(rest, Enum.drop(acc, -1), depth - 1)
  defp walk_missing([seg | rest], acc, depth), do: walk_missing(rest, acc ++ [seg], depth + 1)

  defp inside?(path, base), do: path == base or String.starts_with?(path, base <> "/")

  # 产品自身状态：状态根下**默认拒绝**，只有共享暂存区、本会话作用域与用户 `tmp-*` 放行。
  # 旧版是"名单之外的目录一律放行"（fail-open）：`xgroups/`（跨设备群的 store 与连接凭据）、
  # `bundles/`、`deepseek.json`（含 API key）实测全部可写（自审 D-F），且产品以后新增的状态
  # 目录不会自动受保护。改成 fail-closed 后新增目录自动纳入，名单只用于放宽。
  # `tmp-*` 是 R3/R4 既有承诺：用户可以在 `~/.newbee/tmp-x/` 放临时文件。
  @newbee_shared ~w(staging spill cache .newbee-tmp)

  defp newbee_scope(real, base) do
    case real |> Path.relative_to(base) |> Path.split() |> Enum.reject(&(&1 in ["", "."])) do
      [] ->
        # 状态根**自身**：`rm_rf` 它等于一次删掉全部会话/记忆/凭据（自审 D-E：实测返回 {:ok, []}）。
        # 旧版 `Path.split(".") == ["."]` 不落到 `[]` 分支，于是走默认放行。
        :deny

      [top | rest] ->
        cond do
          top in ["sessions", "session-artifacts"] -> own_session_scope?(rest)
          top in @newbee_shared -> :ok
          String.starts_with?(top, "tmp-") -> :ok
          true -> :deny
        end
    end
  end

  # 会话作用域按**精确会话 id**判定。arch 版还放行 `sid <> "-"` 前缀，于是本会话能写
  # `sessions/<自己 id>-别话-后缀.jsonl`（自审 D-G：实测 `abc-evil.jsonl` → :ok）。
  # 产品自己的会话文件只有 `<sid>.jsonl` 与 `<sid>/…` 两种形态（session.ex 内部直写，
  # 不经守卫），所以精确匹配不会挡住任何产品写路径。
  defp own_session_scope?([head | _]) do
    name = String.replace_suffix(head, ".jsonl", "")

    case current_session() do
      {:ok, sid} when is_binary(sid) and sid != "" ->
        if name == sid, do: :ok, else: :deny

      _ ->
        :deny
    end
  end

  defp own_session_scope?(_), do: :deny

  # 会话身份只认主节点签发的能力令牌（与 Media 同源）；CLI/TUI 直跑退回主节点 current。
  defp current_session do
    case Process.get({Newbee.Tools.Media, :capability}) do
      token when is_binary(token) ->
        resolve_capability(token)

      _ ->
        case Process.get({Newbee.Tools.Hive, :context}) do
          %{capability: token} when is_binary(token) -> resolve_capability(token)
          _ -> fallback_session()
        end
    end
  end

  defp resolve_capability(token) do
    case Newbee.Host.call(Newbee.Collaboration.Capability, :resolve, [token]) do
      {:ok, %{session_id: sid}} when is_binary(sid) -> {:ok, sid}
      _ -> :error
    end
  end

  defp fallback_session do
    case Newbee.Host.call(Newbee.Session, :current_id, []) do
      id when is_binary(id) and id != "" -> {:ok, id}
      _ -> :error
    end
  end

  @doc "Bang variant of workspace isolation; raises ArgumentError on illegal paths."
  def guard_path!(path) do
    path = normalize_path(path)

    case guard_path(path) do
      :ok -> :ok
      {:error, %{hint: hint}} -> raise ArgumentError, hint
    end
  end

  @doc "Whether a file exists."
  def exists?(path) do
    path = normalize_path(path)
    File.exists?(path)
  end

  @doc "List one directory level."
  def ls(dir) do
    dir = normalize_path(dir)

    case File.ls(dir) do
      {:ok, entries} ->
        Enum.map(entries, fn e ->
          p = Path.join(dir, e)
          if File.dir?(p), do: e <> "/", else: e
        end)

      {:error, _} = err ->
        err
    end
  end

  @doc "Walk the project tree (skips _build/deps/.git). Returns relative paths."
  def tree(root \\ ".") do
    root = normalize_path(root)

    # 有界漫步：裸 "**" 在根目录下会把全量结果装进内存（2026-09-08 事故）。
    Newbee.FsWalk.files(root, include_dirs: true, prune_dir: &skip_tree_segment?/1)
    |> Enum.reject(fn p ->
      p =~ ~r{/(_build|deps|\.git|node_modules|cover)/}
    end)
    |> Enum.map(&Path.relative_to(&1, root))
  end

  defp skip_tree_segment?(seg), do: seg in ~w(_build deps .git node_modules cover)

  @doc "File size in bytes."
  def size(path) do
    path = normalize_path(path)

    case File.stat(path) do
      {:ok, stat} -> stat.size
      _ -> 0
    end
  end

  @doc false
  def write(%{path: p, content: c}), do: write(p, c)
  @doc false
  def write(%{"path" => p, "content" => c}), do: write(p, c)
  @doc false
  def write(%{path: p, text: c}), do: write(p, c)
  @doc false
  def write(%{"path" => p, "text" => c}), do: write(p, c)
  @doc false
  def write(%{file: p, content: c}), do: write(p, c)
  @doc false
  def write(%{"file" => p, "content" => c}), do: write(p, c)

  @doc false
  def write!(%{path: p, content: c}), do: write!(p, c)
  @doc false
  def write!(%{"path" => p, "content" => c}), do: write!(p, c)
  @doc false
  def write!(%{path: p, text: c}), do: write!(p, c)
  @doc false
  def write!(%{"path" => p, "text" => c}), do: write!(p, c)

  @doc false
  def append!(%{path: p, content: c}), do: append!(p, c)
  @doc false
  def append!(%{"path" => p, "content" => c}), do: append!(p, c)

  @doc "Base64 write, fully dodging Elixir escaping. `content_base64` holds base64 content; pass `Base.encode64(content)` directly."
  def write_base64(path, base64) when is_binary(path) and is_binary(base64) do
    path = normalize_path(path)

    case Base.decode64(String.trim(base64)) do
      {:ok, content} -> write!(path, content)
      :error -> {:error, :invalid_base64}
    end
  end

  @doc false
  def write_base64(%{path: p, content_base64: b}) when is_binary(p) and is_binary(b), do: write_base64(p, b)
  @doc false
  def write_base64(%{"path" => p, "content_base64" => b}) when is_binary(p) and is_binary(b), do: write_base64(p, b)
  @doc false
  def write_base64(%{path: p, base64: b}) when is_binary(p) and is_binary(b), do: write_base64(p, b)
  @doc false
  def write_base64(%{"path" => p, "base64" => b}) when is_binary(p) and is_binary(b), do: write_base64(p, b)
  @doc false
  def write_base64(%{file: p, content_base64: b}) when is_binary(p) and is_binary(b), do: write_base64(p, b)

  @doc "Smart write: content starting with a `base64:` prefix is base64-decoded, otherwise written as-is. Takes all shapes."
  def write_content(path, content) when is_binary(path) and is_binary(content) do
    path = normalize_path(path)

    cond do
      String.starts_with?(content, "base64:") ->
        base64 = String.trim_leading(content, "base64:")

        case Base.decode64(String.trim(base64)) do
          {:ok, decoded} -> write!(path, decoded)
          :error -> {:error, :invalid_base64}
        end

      true ->
        write!(path, content)
    end
  end

  @doc false
  def write_content(%{path: p, content: c}) when is_binary(p) and is_binary(c), do: write_content(p, c)
  @doc false
  def write_content(%{"path" => p, "content" => c}) when is_binary(p) and is_binary(c), do: write_content(p, c)
end
