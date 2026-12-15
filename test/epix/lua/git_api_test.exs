defmodule Epix.Lua.GitApiTest do
  @moduledoc "Exercises the Lua-facing `git` API end to end through the Sandbox."
  use ExUnit.Case, async: true

  alias Epix.Git
  alias Epix.Lua.{GitApi, Sandbox}

  @moduletag :tmp_dir

  # Two bare repos: "docs" is read-only, "work" is writable on "main". A third repo
  # exists on disk but is never granted, so the agent must not be able to touch it.
  setup context do
    docs = Path.join(context.tmp_dir, "docs.git")
    work = Path.join(context.tmp_dir, "work.git")
    :ok = Git.init(docs)
    :ok = Git.init(work)

    {:ok, _} =
      Git.commit(docs, "main", [{:put, "README.md", "hello"}, {:put, "src/a.ex", "A"}], "seed")

    {:ok, _} = Git.commit(work, "main", [{:put, "start.txt", "x"}], "seed")

    {:ok, s} =
      Sandbox.start_link(
        git: [
          %{name: "docs", dir: docs},
          %{name: "work", dir: work, writable: ["main"]}
        ]
      )

    %{sandbox: s, docs: docs, work: work}
  end

  describe "grants" do
    test "repos() reports names and writability", %{sandbox: s} do
      assert {:ok, "2"} = Sandbox.eval(s, "return #git.repos()")

      assert {:ok, "false"} =
               eval_find(s, "docs", "return r.writable")

      assert {:ok, ~s("main")} =
               eval_find(s, "work", "return r.writable[1]")
    end

    test "touching an ungranted repo raises", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~s|return git.read("secret", "main", "x")|)
      assert msg =~ "not accessible"
    end

    test "every function checks the grant", %{sandbox: s} do
      calls = [
        ~s|git.read("secret", "main", "x")|,
        ~s|git.exists("secret", "main", "x")|,
        ~s|git.stat("secret", "main", "x")|,
        ~s|git.list("secret", "main")|,
        ~s|git.log("secret", "main")|,
        ~s|git.diff("secret", "main~1", "main")|,
        ~s|git.branches("secret")|,
        ~s|git.resolve("secret", "main")|,
        ~s|git.create_branch("secret", "main", "main")|,
        ~s|git.commit("secret", "main", {{op = "rm", path = "x"}}, "m")|
      ]

      for call <- calls do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ ~s(repo "secret" is not accessible), "#{call} gave: #{msg}"
      end
    end

    test "a repo is named by its grant, never by its directory", %{sandbox: s, docs: docs} do
      assert {:error, msg} = Sandbox.eval(s, ~s|return git.read("#{docs}", "main", "README.md")|)
      assert msg =~ "not accessible"
    end

    test "a non-string repo name raises", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~s|return git.read(1, "main", "README.md")|)
      assert msg =~ "repo must be a string"
    end
  end

  describe "normalize/1" do
    test "no specs means no git capability" do
      assert GitApi.normalize(nil) == nil
      assert GitApi.normalize([]) == nil
    end

    test "writable defaults to read-only and accepts :all, a list, or one branch" do
      specs = [
        %{name: "ro", dir: "/r"},
        %{name: :sym, dir: "/s", writable: :all},
        %{name: "list", dir: "/l", writable: [:main, "dev"]},
        %{name: "one", dir: "/o", writable: "main"}
      ]

      assert GitApi.normalize(specs) == %{
               "ro" => %{dir: "/r", writable: []},
               "sym" => %{dir: "/s", writable: :all},
               "list" => %{dir: "/l", writable: ["main", "dev"]},
               "one" => %{dir: "/o", writable: ["main"]}
             }
    end

    test "a malformed repo spec raises instead of being granted" do
      for bad <- [%{name: "x"}, %{dir: "/x"}, %{name: "x", dir: :not_a_path}, "x"] do
        assert_raise ArgumentError, ~r/invalid git repo spec/, fn -> GitApi.normalize([bad]) end
      end
    end

    test "an unrecognised :writable raises instead of granting writes" do
      for bad <- [true, 42, %{branch: "main"}] do
        assert_raise ArgumentError, ~r/invalid :writable/, fn ->
          GitApi.normalize([%{name: "x", dir: "/x", writable: bad}])
        end
      end
    end
  end

  describe "argument checking" do
    test "each function rejects a malformed call with its usage", %{sandbox: s} do
      calls = [
        {~s|git.read("docs", "main")|, "git.read expects (repo, rev, path)"},
        {~s|git.exists("docs", "main", 1)|, "git.exists expects (repo, rev, path)"},
        {~s|git.stat("docs", nil, "README.md")|, "git.stat expects (repo, rev, path)"},
        {~s|git.list("docs")|, "git.list expects (repo, rev[, path[, recursive]])"},
        {~s|git.log("docs", "main", "ten")|, "git.log expects (repo, rev[, limit[, path]])"},
        {~s|git.log("docs", "main", 1, 2)|, "git.log expects (repo, rev[, limit[, path]])"},
        {~s|git.diff("docs", "main")|, "git.diff expects (repo, from, to[, path])"},
        {~s|git.branches()|, "git.branches expects (repo)"},
        {~s|git.resolve("docs", 1)|, "git.resolve expects (repo, rev)"},
        {~s|git.create_branch("work", "x")|,
         "git.create_branch expects (repo, branch, from_rev)"},
        {~s|git.commit("work", "main", {})|,
         "git.commit expects (repo, branch, changes, message)"}
      ]

      for {call, usage} <- calls do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ usage, "#{call} gave: #{msg}"
      end
    end

    test "a NUL byte in a path is an error the sandbox survives", %{sandbox: s} do
      assert {:error, _} = Sandbox.eval(s, ~S|return git.read("docs", "main", "README.md\0")|)

      assert {:ok, ~s("hello")} =
               Sandbox.eval(s, ~s|return git.read("docs", "main", "README.md")|)
    end
  end

  describe "reads" do
    test "read returns bytes, or nil when absent", %{sandbox: s} do
      assert {:ok, ~s("hello")} =
               Sandbox.eval(s, ~s|return git.read("docs", "main", "README.md")|)

      assert {:ok, missing} = Sandbox.eval(s, ~s|return git.read("docs", "main", "nope")|)
      assert missing in ["nil", "null"]
    end

    test "exists distinguishes present from absent", %{sandbox: s} do
      assert {:ok, "true"} = Sandbox.eval(s, ~s|return git.exists("docs", "main", "src/a.ex")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~s|return git.exists("docs", "main", "src")|)
      assert {:ok, "false"} = Sandbox.eval(s, ~s|return git.exists("docs", "main", "gone")|)
    end

    test "stat reports type and size", %{sandbox: s} do
      assert {:ok, "5"} = Sandbox.eval(s, ~s|return git.stat("docs", "main", "README.md").size|)

      assert {:ok, ~s("file")} =
               Sandbox.eval(s, ~s|return git.stat("docs", "main", "README.md").type|)

      assert {:ok, ~s("dir")} = Sandbox.eval(s, ~s|return git.stat("docs", "main", "src").type|)
    end

    test "list returns entries with repo-relative paths", %{sandbox: s} do
      assert {:ok, "2"} = Sandbox.eval(s, ~s|return #git.list("docs", "main")|)

      assert {:ok, ~s("src/a.ex")} =
               Sandbox.eval(s, ~s|return git.list("docs", "main", "src")[1].path|)
    end

    test "recursive list flattens the tree", %{sandbox: s} do
      code = ~s|
        local n = 0
        for _, e in ipairs(git.list("docs", "main", "", true)) do
          if e.path == "src/a.ex" then n = n + 1 end
        end
        return n|

      assert {:ok, "1"} = Sandbox.eval(s, code)
    end

    test "log returns commits newest-first", %{sandbox: s} do
      assert {:ok, ~s("seed")} = Sandbox.eval(s, ~s|return git.log("docs", "main")[1].message|)
    end

    test "resolve returns a full sha, or nil", %{sandbox: s} do
      assert {:ok, "40"} = Sandbox.eval(s, ~s|return #git.resolve("docs", "main")|)

      assert {:ok, missing} = Sandbox.eval(s, ~s|return git.resolve("docs", "nope")|)
      assert missing in ["nil", "null"]
    end

    test "branches lists local branches", %{sandbox: s} do
      assert {:ok, ~s("main")} = Sandbox.eval(s, ~s|return git.branches("docs")[1].name|)
    end

    test "stat of a missing path is nil", %{sandbox: s} do
      assert {:ok, missing} = Sandbox.eval(s, ~s|return git.stat("docs", "main", "nope")|)
      assert missing?(missing)
    end

    test "list entries carry name, path, type, mode, sha and size", %{sandbox: s} do
      code = ~s|
        local e = git.list("docs", "main", "src")[1]
        return table.concat({e.name, e.path, e.type, e.mode, #e.sha, e.size}, ";")|

      assert {:ok, ~s("a.ex;src/a.ex;file;100644;40;1")} = Sandbox.eval(s, code)
    end

    test "an explicit false or nil recursive flag lists one level", %{sandbox: s} do
      for flag <- ["false", "nil"] do
        code = ~s|
          local types = {}
          for _, e in ipairs(git.list("docs", "main", "", #{flag})) do
            types[#types + 1] = e.type
          end
          table.sort(types)
          return table.concat(types, ",")|

        assert {:ok, ~s("dir,file")} = Sandbox.eval(s, code)
      end
    end

    test "list of a missing directory or an unknown rev is nil", %{sandbox: s} do
      for call <- [~s|git.list("docs", "main", "nope")|, ~s|git.list("docs", "nope")|] do
        assert {:ok, missing} = Sandbox.eval(s, "return " <> call)
        assert missing?(missing), "#{call} gave: #{missing}"
      end
    end

    test "log entries carry sha, author, email and date", %{sandbox: s} do
      code = ~s|
        local c = git.log("docs", "main")[1]
        return table.concat({#c.sha, c.author, c.email, c.date:sub(1, 2)}, ";")|

      assert {:ok, ~s("40;epix;epix@localhost;20")} = Sandbox.eval(s, code)
    end

    test "log honors a limit and a path", %{sandbox: s, docs: docs} do
      {:ok, _} = Git.commit(docs, "main", [{:put, "README.md", "hello again"}], "touch readme")

      assert {:ok, "2"} = Sandbox.eval(s, ~s|return #git.log("docs", "main")|)

      assert {:ok, ~s("1:touch readme")} =
               Sandbox.eval(
                 s,
                 ~s|local l = git.log("docs", "main", 1); return #l .. ":" .. l[1].message|
               )

      # Only the seed commit touched src/a.ex.
      assert {:ok, ~s("1:seed")} =
               Sandbox.eval(
                 s,
                 ~s|local l = git.log("docs", "main", 10, "src/a.ex"); return #l .. ":" .. l[1].message|
               )
    end

    test "log of an unknown rev is nil", %{sandbox: s} do
      assert {:ok, missing} = Sandbox.eval(s, ~s|return git.log("docs", "nope")|)
      assert missing?(missing)
    end

    test "diff returns a unified diff, optionally limited to a path", %{sandbox: s, docs: docs} do
      changes = [{:put, "README.md", "changed"}, {:put, "src/a.ex", "B"}]
      {:ok, _} = Git.commit(docs, "main", changes, "edit both")

      assert {:ok, json} = Sandbox.eval(s, ~s|return git.diff("docs", "main~1", "main")|)
      diff = Jason.decode!(json)
      assert diff =~ "+changed"
      assert diff =~ "src/a.ex"

      assert {:ok, json} = Sandbox.eval(s, ~s|return git.diff("docs", "main~1", "main", "src")|)
      diff = Jason.decode!(json)
      assert diff =~ "+B"
      refute diff =~ "README.md"
    end

    test "diff against an unknown rev raises git's reason", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~s|return git.diff("docs", "main", "nope")|)
      assert msg =~ "git.diff failed"
      assert msg =~ "nope"
    end
  end

  describe "revs that look like git options" do
    # `--output=<file>` would make git log/diff write a file on the host, even
    # through a read-only grant. None of these may touch the filesystem.
    setup %{tmp_dir: tmp_dir} do
      %{target: Path.join(tmp_dir, "escaped.txt")}
    end

    test "are refused by every read that takes a rev", %{sandbox: s, target: target} do
      out = "--output=" <> target

      for code <- [
            ~s|git.diff("docs", "#{out}", "main")|,
            ~s|git.diff("docs", "main", "#{out}")|,
            ~s|git.log("docs", "#{out}")|,
            ~s|git.read("docs", "#{out}", "README.md")|,
            ~s|git.exists("docs", "#{out}", "README.md")|,
            ~s|git.stat("docs", "#{out}", "README.md")|,
            ~s|git.list("docs", "#{out}")|,
            ~s|git.resolve("docs", "#{out}")|,
            ~s|git.create_branch("work", "copy", "#{out}")|
          ] do
        result = Sandbox.eval(s, "return " <> code)
        refute match?({:ok, text} when text not in ["nil", "false"], result), code
        refute File.exists?(target), "#{code} wrote #{target}"
      end
    end

    test "do not reveal repository internals through rev-parse", %{sandbox: s} do
      assert {:ok, "nil"} = Sandbox.eval(s, ~s|return git.resolve("docs", "--git-dir")|)
    end
  end

  describe "a grant whose directory is not a repository" do
    setup context do
      ghost = Path.join(context.tmp_dir, "ghost.git")
      {:ok, s} = Sandbox.start_link(git: [%{name: "ghost", dir: ghost}])
      %{ghost_sandbox: s}
    end

    test "branches raises git's reason", %{ghost_sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~s|return git.branches("ghost")|)
      assert msg =~ "git.branches failed"
      assert msg =~ "not a git repository"
    end
  end

  describe "writes" do
    test "commit applies a change-set to a writable branch", %{sandbox: s} do
      code = ~s|
        git.commit("work", "main", {
          {op = "put", path = "new.txt", content = "fresh"},
          {op = "mv", from = "start.txt", to = "moved.txt"},
        }, "add and move")
        return git.read("work", "main", "new.txt") .. ";" ..
          tostring(git.exists("work", "main", "start.txt")) .. ";" ..
          git.read("work", "main", "moved.txt")|

      assert {:ok, ~s("fresh;false;x")} = Sandbox.eval(s, code)
    end

    test "commit returns the new sha", %{sandbox: s} do
      assert {:ok, "40"} =
               Sandbox.eval(
                 s,
                 ~s|return #git.commit("work", "main", {{op = "put", path = "f", content = "v"}}, "c")|
               )
    end

    test "commit to a read-only repo is refused", %{sandbox: s} do
      assert {:error, msg} =
               Sandbox.eval(
                 s,
                 ~s|return git.commit("docs", "main", {{op = "put", path = "x", content = "y"}}, "no")|
               )

      assert msg =~ "not writable"
    end

    test "commit to an ungranted branch is refused", %{sandbox: s} do
      assert {:error, msg} =
               Sandbox.eval(
                 s,
                 ~s|return git.commit("work", "other", {{op = "put", path = "x", content = "y"}}, "no")|
               )

      assert msg =~ "not writable"
    end

    test "a malformed change reports which fields are needed", %{sandbox: s} do
      assert {:error, msg} =
               Sandbox.eval(
                 s,
                 ~s|return git.commit("work", "main", {{op = "put", path = "x"}}, "c")|
               )

      assert msg =~ "put"
    end

    test "create_branch on a non-writable name is refused", %{sandbox: s} do
      # "work" grants writes only to "main", so creating "main-wip" is refused.
      assert {:error, msg} =
               Sandbox.eval(s, ~s|return git.create_branch("work", "main-wip", "main")|)

      assert msg =~ "not writable"
    end

    test "a refused write leaves every ref as it was", %{sandbox: s, docs: docs, work: work} do
      {:ok, docs_tip} = Git.resolve(docs, "main")

      refused = [
        ~s|git.commit("docs", "main", {{op = "put", path = "x", content = "y"}}, "no")|,
        ~s|git.commit("work", "other", {{op = "put", path = "x", content = "y"}}, "no")|,
        ~s|git.create_branch("docs", "feature", "main")|
      ]

      for call <- refused do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ "not writable"
      end

      assert {:ok, ^docs_tip} = Git.resolve(docs, "main")
      assert {:error, :not_found} = Git.resolve(docs, "feature")
      assert {:error, :not_found} = Git.resolve(work, "other")
    end

    test "writable branches match exactly, not by prefix, case or full ref name", %{sandbox: s} do
      for branch <- ["refs/heads/main", "main/sub", "Main", " main", "main "] do
        code =
          ~s|return git.commit("work", "#{branch}", {{op = "put", path = "x", content = "y"}}, "no")|

        assert {:error, msg} = Sandbox.eval(s, code)
        assert msg =~ "not writable", "#{inspect(branch)} gave: #{msg}"
      end
    end

    test "rm and cp ops apply in order", %{sandbox: s} do
      code = ~s|
        git.commit("work", "main", {
          {op = "cp", from = "start.txt", to = "copy.txt"},
          {op = "rm", path = "start.txt"},
        }, "copy then remove")
        return git.read("work", "main", "copy.txt") .. ";" ..
          tostring(git.exists("work", "main", "start.txt"))|

      assert {:ok, ~s("x;false")} = Sandbox.eval(s, code)
    end

    test "an empty or no-op change-set raises nothing to commit", %{sandbox: s, work: work} do
      {:ok, tip} = Git.resolve(work, "main")

      for changes <- ["{}", ~s|{{op = "put", path = "start.txt", content = "x"}}|] do
        assert {:error, msg} =
                 Sandbox.eval(s, ~s|return git.commit("work", "main", #{changes}, "noop")|)

        assert msg =~ "nothing to commit"
      end

      assert {:ok, ^tip} = Git.resolve(work, "main")
    end

    test "a change on a missing source aborts the whole commit", %{sandbox: s, work: work} do
      {:ok, tip} = Git.resolve(work, "main")

      code = ~s|return git.commit("work", "main", {
        {op = "put", path = "new.txt", content = "fresh"},
        {op = "mv", from = "ghost.txt", to = "moved.txt"},
      }, "partial")|

      assert {:error, msg} = Sandbox.eval(s, code)
      assert msg =~ "missing source path"
      assert {:ok, ^tip} = Git.resolve(work, "main")
      assert {:error, :not_found} = Git.read(work, "main", "new.txt")
    end

    test "a path git refuses raises git's reason and writes nothing", %{sandbox: s, work: work} do
      {:ok, tip} = Git.resolve(work, "main")

      for path <- ["../escape", ".git/hooks/post-checkout"] do
        code =
          ~s|return git.commit("work", "main", {{op = "put", path = "#{path}", content = "x"}}, "bad")|

        assert {:error, msg} = Sandbox.eval(s, code)
        assert msg =~ "git.commit failed"
        assert msg =~ path
      end

      assert {:ok, ^tip} = Git.resolve(work, "main")
    end

    test "a malformed change-set is rejected", %{sandbox: s, work: work} do
      {:ok, tip} = Git.resolve(work, "main")

      cases = [
        # The commonest slip: a single change table without the enclosing list.
        {~s|{op = "put", path = "x", content = "y"}|, "must be a list of change tables"},
        {~s|"put x"|, "must be a list of change tables"},
        {~s|{"put"}|, "each change must be a table with an `op` field"},
        {~s|{{}}|, "each change must be a table with an `op` field"},
        {~s|{{path = "x", content = "y"}}|, "each change must be a table with an `op` field"},
        {~s|{{op = "chmod", path = "x"}}|, ~s(invalid change for op "chmod")},
        {~s|{{op = "rm"}}|, ~s(invalid change for op "rm")},
        {~s|{{op = "mv", from = "start.txt"}}|, ~s(invalid change for op "mv")},
        {~s|{{op = "cp", from = 1, to = "y"}}|, ~s(invalid change for op "cp")}
      ]

      for {changes, error} <- cases do
        assert {:error, msg} =
                 Sandbox.eval(s, ~s|return git.commit("work", "main", #{changes}, "bad")|)

        assert msg =~ error, "#{changes} gave: #{msg}"
      end

      assert {:ok, ^tip} = Git.resolve(work, "main")
    end

    test "a branch locked by a concurrent writer raises a retryable conflict",
         %{sandbox: s, work: work} do
      ref = Path.join(work, "refs/heads/main")
      assert File.regular?(ref), "expected a loose ref at #{ref}"
      File.write!(ref <> ".lock", "")

      code = ~s|return git.commit("work", "main", {{op = "put", path = "f", content = "v"}}, "c")|
      assert {:error, msg} = Sandbox.eval(s, code)
      assert msg =~ "main advanced concurrently; re-read and retry"

      File.rm!(ref <> ".lock")
      assert {:ok, _sha} = Sandbox.eval(s, code)
      assert {:ok, "v"} = Git.read(work, "main", "f")
    end

    test "create_branch cannot reset an existing branch", %{sandbox: s, work: work} do
      {:ok, tip} = Git.commit(work, "main", [{:put, "later.txt", "y"}], "later")

      assert {:error, msg} =
               Sandbox.eval(s, ~s|return git.create_branch("work", "main", "main~1")|)

      assert msg =~ ~s("main" already exists)
      assert {:ok, ^tip} = Git.resolve(work, "main")
    end
  end

  describe "writable :all" do
    setup context do
      repo = Path.join(context.tmp_dir, "all.git")
      :ok = Git.init(repo)
      {:ok, _} = Git.commit(repo, "main", [{:put, "f", "v"}], "seed")
      {:ok, s} = Sandbox.start_link(git: [%{name: "all", dir: repo, writable: :all}])
      %{all_sandbox: s, all_repo: repo}
    end

    test "any branch is writable, including newly created ones", %{all_sandbox: s} do
      code = ~s|
        git.create_branch("all", "feature", "main")
        git.commit("all", "feature", {{op = "put", path = "g", content = "w"}}, "add")
        return git.read("all", "feature", "g")|

      assert {:ok, ~s("w")} = Sandbox.eval(s, code)
    end

    test "repos() reports writable as true", %{all_sandbox: s} do
      assert {:ok, "true"} = Sandbox.eval(s, "return git.repos()[1].writable")
    end

    test "create_branch from an unresolvable rev raises", %{all_sandbox: s, all_repo: repo} do
      assert {:error, msg} =
               Sandbox.eval(s, ~s|return git.create_branch("all", "feature", "nope")|)

      assert msg =~ ~s(cannot resolve "nope")
      assert {:error, :not_found} = Git.resolve(repo, "feature")
    end

    test "a branch name cannot reach refs outside refs/heads", %{all_sandbox: s, all_repo: repo} do
      for name <- ["../tags/v1", "../../HEAD"] do
        assert {:error, _} =
                 Sandbox.eval(s, ~s|return git.create_branch("all", "#{name}", "main")|)

        assert {:error, _} =
                 Sandbox.eval(
                   s,
                   ~s|return git.commit("all", "#{name}", {{op = "put", path = "g", content = "w"}}, "x")|
                 )
      end

      assert {:error, :not_found} = Git.resolve(repo, "refs/tags/v1")
      assert {:ok, [%{name: "main"}]} = Git.branches(repo)
      assert {:ok, "ref: refs/heads/main\n"} = File.read(Path.join(repo, "HEAD"))
    end
  end

  describe "writable as a single branch name" do
    setup context do
      repo = Path.join(context.tmp_dir, "one.git")
      :ok = Git.init(repo)
      {:ok, _} = Git.commit(repo, "main", [{:put, "f", "v"}], "seed")
      {:ok, s} = Sandbox.start_link(git: [%{name: "one", dir: repo, writable: "dev"}])
      %{one_sandbox: s}
    end

    test "grants exactly that branch", %{one_sandbox: s} do
      put = ~s|{{op = "put", path = "g", content = "w"}}|
      assert {:ok, ~s(["dev"])} = Sandbox.eval(s, "return git.repos()[1].writable")
      assert {:ok, _} = Sandbox.eval(s, ~s|return git.create_branch("one", "dev", "main")|)
      assert {:ok, _} = Sandbox.eval(s, ~s|return git.commit("one", "dev", #{put}, "on dev")|)
      assert {:ok, ~s("w")} = Sandbox.eval(s, ~s|return git.read("one", "dev", "g")|)

      assert {:error, msg} = Sandbox.eval(s, ~s|return git.commit("one", "main", #{put}, "no")|)
      assert msg =~ "not writable"
    end
  end

  defp missing?(v), do: v in ["nil", "null"]

  # Runs `code` with `r` bound to the repo table named `name` from git.repos().
  defp eval_find(sandbox, name, code) do
    Sandbox.eval(sandbox, ~s|
      for _, r in ipairs(git.repos()) do
        if r.name == "#{name}" then #{code} end
      end|)
  end
end
