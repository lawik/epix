defmodule Epix.GitUnavailableTest do
  @moduledoc """
  Exercises how `Epix.Git`, and the Lua APIs built on it, degrade on a host
  without a `git` executable.

  `git` is hidden by pointing `PATH` at an empty directory. That is global VM
  state, so this module runs synchronously: ExUnit starts sync modules only after
  every async one has finished, so no other test sees the altered `PATH`.
  """
  use ExUnit.Case, async: false

  alias Epix.Git
  alias Epix.Lua.{FsApi, GitApi, Sandbox}

  @moduletag :tmp_dir

  setup context do
    # The repo is built while git is still on PATH; only the calls under test lack it.
    git_dir = Path.join(context.tmp_dir, "repo.git")
    :ok = Git.init(git_dir)
    {:ok, _} = Git.commit(git_dir, "main", [{:put, "f", "v"}], "seed")

    path = System.get_env("PATH")
    empty = Path.join(context.tmp_dir, "empty-bin")
    File.mkdir_p!(empty)
    System.put_env("PATH", empty)

    on_exit(fn ->
      if path, do: System.put_env("PATH", path), else: System.delete_env("PATH")
    end)

    %{git_dir: git_dir}
  end

  test "Epix.Git returns :git_unavailable instead of raising", %{git_dir: git_dir, tmp_dir: tmp} do
    refute Git.available?()

    assert {:error, :git_unavailable} = Git.init(Path.join(tmp, "new.git"))
    assert {:error, :git_unavailable} = Git.branches(git_dir)
    assert {:error, :git_unavailable} = Git.diff(git_dir, "main~1", "main")
    assert {:error, :git_unavailable} = Git.commit(git_dir, "main", [{:put, "g", "w"}], "x")

    # Reads fold every failure into "absent".
    assert {:error, :not_found} = Git.read(git_dir, "main", "f")
    refute Git.exists?(git_dir, "main", "f")
    refute Git.repo?(git_dir)
  end

  test "the sandbox offers neither the git nor the fs table", %{git_dir: git_dir, tmp_dir: tmp} do
    {:ok, s} =
      Sandbox.start_link(
        git: [%{name: "r", dir: git_dir, writable: :all}],
        fs: Path.join(tmp, "fs"),
        namespaces: ["proj"]
      )

    assert {:ok, "true"} = Sandbox.eval(s, "return git == nil and fs == nil")
  end

  test "if git vanishes after the git table is installed, calls raise a readable error",
       %{git_dir: git_dir} do
    lua = GitApi.install(Lua.new(), %{repos: %{"r" => %{dir: git_dir, writable: :all}}})

    assert_raise Lua.RuntimeException, ~r/git\.branches failed: git is unavailable/, fn ->
      Lua.eval!(lua, ~S|return git.branches("r")|)
    end

    assert_raise Lua.RuntimeException, ~r/git\.commit failed: git is unavailable/, fn ->
      Lua.eval!(
        lua,
        ~S|return git.commit("r", "main", {{op = "put", path = "g", content = "w"}}, "x")|
      )
    end
  end

  test "saving fs changes reports git as unavailable", %{tmp_dir: tmp} do
    root = Path.join(tmp, "fs")

    assert {:error, message} = FsApi.commit(root, %{"proj" => %{"a.txt" => {:put, "A"}}})

    assert message ==
             ~s(filesystem changes for namespace "proj" could not be saved: git is unavailable)
  end
end
