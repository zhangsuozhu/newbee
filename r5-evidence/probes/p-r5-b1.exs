# p-r5-b1.exs — R5/B1 复核：workspace deps/_build 符号链接只读放行，写仍拒，逃逸仍拒。
base = Path.join(System.tmp_dir!(), "r5-b1-#{System.unique_integer([:positive])}")
source = Path.join(base, "source")
ws = Path.join([source, ".newbee", "workspaces", "colony-x"])
File.mkdir_p!(Path.join(source, "deps/demo/lib"))
File.write!(Path.join(source, "deps/demo/lib/demo.ex"), "defmodule Demo do\nend\n")
File.mkdir_p!(Path.join(source, "_build/test/lib/demo/ebin"))
File.mkdir_p!(ws)
File.write!(Path.join(ws, "README.md"), "own")
File.ln_s!(Path.join(source, "deps"), Path.join(ws, "deps"))
File.ln_s!(Path.join(source, "_build"), Path.join(ws, "_build"))
File.cd!(ws)

check = fn label, path ->
  g = case Newbee.Tools.Fs.guard_path(path) do :ok -> "ok"; {:error, %{reason: r}} -> "err:" <> Atom.to_string(r) end
  rg = case Newbee.Tools.Fs.guard_read_path(path) do :ok -> "ok"; {:error, %{reason: r}} -> "err:" <> Atom.to_string(r) end
  show = try do case Newbee.Tools.Edit.show(path) do %{tag: _} -> "SNAPSHOT"; _ -> "OTHER" end rescue e -> "RAISED:" <> inspect(e.__struct__) end
  IO.puts("#{label} READGUARD=#{rg} WRITEGUARD=#{g} SHOW=#{show} PATH=#{path}")
end

check.("own", "README.md")
check.("deps-read", "deps/demo/lib/demo.ex")
check.("build-read", "_build/test/lib/demo/ebin/x.beam")
check.("deps-escape", "deps/../escaped.txt")
check.("outside", "../escaped.txt")

write = try do Newbee.Tools.Fs.write!("deps/demo/lib/demo.ex", "mutated") rescue e -> "RAISED:" <> inspect(e.__struct__) end
IO.puts("WRITE_THROUGH_DEPS=#{write} UNCHANGED=#{File.read!(Path.join(source, "deps/demo/lib/demo.ex")) == "defmodule Demo do\nend\n"}")
File.cd!(System.tmp_dir!()); File.rm_rf!(base); IO.puts("CLEANED=true")
