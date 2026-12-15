defmodule Epix.Lua.FsApiTest do
  @moduledoc "Exercises the Lua-facing `fs` virtual filesystem end to end through the Sandbox."
  use ExUnit.Case, async: true

  alias Epix.Git
  alias Epix.Lua.{FsApi, Sandbox}

  @moduletag :tmp_dir

  setup context do
    root = Path.join(context.tmp_dir, "fs")
    File.mkdir_p!(root)
    {:ok, s} = Sandbox.start_link(fs: root, namespaces: ["proj", "notes"])
    %{sandbox: s, root: root}
  end

  defp repo(root, ns), do: Path.join(root, ns <> ".git")

  # A run's writes are only visible to later runs once committed, so most tests
  # write in one eval and observe in the next.
  defp missing?(v), do: v in ["nil", "null"]

  describe "read-your-writes within a single run" do
    test "a read sees a write made earlier in the same run", %{sandbox: s} do
      code = ~S"""
      fs.write("proj", "a.txt", "hello")
      return fs.read("proj", "a.txt")
      """

      assert {:ok, ~s("hello")} = Sandbox.eval(s, code)
    end

    test "list reflects writes made in the same run", %{sandbox: s} do
      assert {:ok, "1"} =
               Sandbox.eval(s, ~S|fs.write("proj", "p.txt", "1"); return #fs.list("proj")|)
    end

    test "move sees a write made in the same run", %{sandbox: s} do
      code = ~S"""
      fs.write("proj", "tmp.txt", "data")
      fs.move("proj", "tmp.txt", "final.txt")
      return fs.read("proj", "final.txt")
      """

      assert {:ok, ~s("data")} = Sandbox.eval(s, code)
    end
  end

  describe "one run is one commit" do
    test "writes persist to the bare repo and to later runs", %{sandbox: s, root: root} do
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.write("proj", "dir/a.txt", "v1")|)

      # A human can read the namespace as an ordinary bare repo.
      assert {:ok, "v1"} = Git.read(repo(root, "proj"), "main", "dir/a.txt")
      # And a later run sees the committed file.
      assert {:ok, ~s("v1")} = Sandbox.eval(s, ~S|return fs.read("proj", "dir/a.txt")|)
    end

    test "all writes in a run collapse into a single commit", %{sandbox: s, root: root} do
      code = ~S"""
      fs.write("proj", "a.txt", "A")
      fs.write("proj", "b.txt", "B")
      fs.write("proj", "sub/c.txt", "C")
      """

      assert {:ok, _} = Sandbox.eval(s, code)
      assert {:ok, [commit]} = Git.log(repo(root, "proj"), "main")
      assert commit.message =~ "fs:"
      assert {:ok, "A"} = Git.read(repo(root, "proj"), "main", "a.txt")
      assert {:ok, "C"} = Git.read(repo(root, "proj"), "main", "sub/c.txt")
    end

    test "a run that raises commits nothing", %{sandbox: s, root: root} do
      # The bad arity raises after the write; the run's changes die with the VM.
      code = ~S"""
      fs.write("proj", "ghost.txt", "nope")
      return fs.read("proj")
      """

      assert {:error, _} = Sandbox.eval(s, code)
      refute Git.repo?(repo(root, "proj"))
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.read("proj", "ghost.txt")|)
      assert missing?(gone)
    end

    test "namespaces are isolated repos", %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "P")|)
      Sandbox.eval(s, ~S|fs.write("notes", "a.txt", "N")|)
      assert {:ok, "P"} = Git.read(repo(root, "proj"), "main", "a.txt")
      assert {:ok, "N"} = Git.read(repo(root, "notes"), "main", "a.txt")
    end

    test "one run can save several namespaces", %{sandbox: s, root: root} do
      assert {:ok, _} =
               Sandbox.eval(
                 s,
                 ~S|fs.write("proj", "a.txt", "P"); fs.write("notes", "b.txt", "N")|
               )

      assert {:ok, "P"} = Git.read(repo(root, "proj"), "main", "a.txt")
      assert {:ok, "N"} = Git.read(repo(root, "notes"), "main", "b.txt")
    end

    test "rewriting identical content adds no commit", %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "same")|)
      assert {:ok, _} = Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "same")|)
      assert {:ok, [_only]} = Git.log(repo(root, "proj"), "main")
    end

    test "a file written and removed in the same run leaves no commit", %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "keep.txt", "k")|)

      assert {:ok, _} =
               Sandbox.eval(s, ~S|fs.write("proj", "tmp.txt", "t"); fs.remove("proj", "tmp.txt")|)

      assert {:ok, [_only]} = Git.log(repo(root, "proj"), "main")
      assert {:error, :not_found} = Git.read(repo(root, "proj"), "main", "tmp.txt")
    end
  end

  describe "saving failures" do
    test "a path git refuses fails the run and saves nothing", %{sandbox: s, root: root} do
      for path <- [".git/config", "a//b", "a/./b"] do
        assert {:error, msg} = Sandbox.eval(s, ~s|fs.write("proj", "#{path}", "x")|)
        assert msg =~ ~s(filesystem changes for namespace "proj" could not be saved)
        assert msg =~ path
      end

      assert {:error, :not_found} = Git.resolve(repo(root, "proj"), "main")
    end

    test "a root that cannot hold repositories fails the run", %{tmp_dir: tmp} do
      blocker = Path.join(tmp, "not-a-dir")
      File.write!(blocker, "")
      {:ok, s} = Sandbox.start_link(fs: blocker, namespaces: ["proj"])

      assert {:error, msg} = Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "x")|)
      assert msg =~ ~s(filesystem changes for namespace "proj" could not be saved)

      # Reads do not need a repo; they find nothing.
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.read("proj", "a.txt")|)
      assert missing?(gone)
    end

    test "a branch that stays locked fails the run instead of retrying forever",
         %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "v1")|)
      ref = Path.join(repo(root, "proj"), "refs/heads/main")
      assert File.regular?(ref), "expected a loose ref at #{ref}"
      File.write!(ref <> ".lock", "")

      assert {:error, msg} = Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "v2")|)
      assert msg =~ ~s(filesystem changes for namespace "proj" could not be saved)
      assert {:ok, "v1"} = Git.read(repo(root, "proj"), "main", "a.txt")

      File.rm!(ref <> ".lock")
      assert {:ok, _} = Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "v2")|)
      assert {:ok, "v2"} = Git.read(repo(root, "proj"), "main", "a.txt")
    end
  end

  describe "commit/2" do
    test "a namespace without pending changes is skipped", %{root: root} do
      assert :ok = FsApi.commit(root, %{})
      assert :ok = FsApi.commit(root, %{"proj" => %{}})
      refute File.exists?(repo(root, "proj"))
    end

    test "lowers puts and tombstones into one commit", %{root: root} do
      :ok = FsApi.commit(root, %{"proj" => %{"a.txt" => {:put, "A"}, "b.txt" => {:put, "B"}}})
      :ok = FsApi.commit(root, %{"proj" => %{"a.txt" => :tombstone, "c.txt" => {:put, "C"}}})

      assert {:ok, [latest, _first]} = Git.log(repo(root, "proj"), "main")
      assert latest.message == "fs: 1 written, 1 removed"
      assert {:error, :not_found} = Git.read(repo(root, "proj"), "main", "a.txt")
      assert {:ok, "C"} = Git.read(repo(root, "proj"), "main", "c.txt")
    end
  end

  describe "read / write" do
    test "read of a missing file is nil", %{sandbox: s} do
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.read("proj", "nope")|)
      assert missing?(gone)
    end

    test "write overwrites an existing file", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "f.txt", "v1")|)
      Sandbox.eval(s, ~S|fs.write("proj", "f.txt", "v2")|)
      assert {:ok, ~s("v2")} = Sandbox.eval(s, ~S|return fs.read("proj", "f.txt")|)
    end

    test "write rejects a non-string content", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~S|return fs.write("proj", "f.txt", 42)|)
      assert msg =~ "must be a string"
    end

    test "binary content round-trips via the bytes helpers", %{sandbox: s, root: root} do
      # The PNG signature, delivered as base64 and written as a binary file.
      Sandbox.eval(s, ~S|fs.write("proj", "sig.bin", bytes.from_base64("iVBORw0KGgo="))|)

      assert {:ok, <<0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A>>} =
               Git.read(repo(root, "proj"), "main", "sig.bin")

      # And the model can read the raw bytes back as legible text.
      assert {:ok, ~s("89504e470d0a1a0a")} =
               Sandbox.eval(s, ~S|return bytes.hex(fs.read("proj", "sig.bin"))|)
    end
  end

  describe "remove" do
    test "removes a file", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "x.txt", "1")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.remove("proj", "x.txt")|)
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.read("proj", "x.txt")|)
      assert missing?(gone)
    end

    test "removes a directory and everything under it", %{sandbox: s} do
      Sandbox.eval(s, ~S"""
      fs.write("proj", "d/a.txt", "1")
      fs.write("proj", "d/e/b.txt", "2")
      fs.write("proj", "keep.txt", "k")
      """)

      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.remove("proj", "d")|)
      assert {:ok, a} = Sandbox.eval(s, ~S|return fs.read("proj", "d/a.txt")|)
      assert {:ok, b} = Sandbox.eval(s, ~S|return fs.read("proj", "d/e/b.txt")|)
      assert missing?(a) and missing?(b)
      assert {:ok, ~s("k")} = Sandbox.eval(s, ~S|return fs.read("proj", "keep.txt")|)
    end

    test "removing a missing path errors", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~S|return fs.remove("proj", "nope")|)
      assert msg =~ "does not exist"
    end

    test "the rest of the run no longer sees a removed file", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "x.txt", "1"); fs.write("proj", "y.txt", "2")|)

      code = ~S"""
      fs.remove("proj", "x.txt")
      return tostring(fs.read("proj", "x.txt")) .. ";" ..
        tostring(fs.exists("proj", "x.txt")) .. ";" .. #fs.list("proj")
      """

      assert {:ok, ~s("nil;false;1")} = Sandbox.eval(s, code)
    end

    test "removing the same file twice errors and rolls back the run", %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "x.txt", "1")|)

      assert {:error, msg} =
               Sandbox.eval(s, ~S|fs.remove("proj", "x.txt"); fs.remove("proj", "x.txt")|)

      assert msg =~ "does not exist"
      assert {:ok, "1"} = Git.read(repo(root, "proj"), "main", "x.txt")
    end
  end

  describe "move" do
    test "renames a file across runs", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "from.txt", "payload")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.move("proj", "from.txt", "to.txt")|)
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.read("proj", "from.txt")|)
      assert missing?(gone)
      assert {:ok, ~s("payload")} = Sandbox.eval(s, ~S|return fs.read("proj", "to.txt")|)
    end

    test "relocates a whole directory", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "old/a.txt", "1"); fs.write("proj", "old/b.txt", "2")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.move("proj", "old", "new")|)
      assert {:ok, ~s("1")} = Sandbox.eval(s, ~S|return fs.read("proj", "new/a.txt")|)
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.read("proj", "old/a.txt")|)
      assert missing?(gone)
    end

    test "moving a directory leaves a sibling sharing its prefix alone", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "a/x.txt", "1"); fs.write("proj", "ab/y.txt", "2")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.move("proj", "a", "c")|)

      code = ~S"""
      return tostring(fs.read("proj", "c/x.txt")) .. ";" ..
        tostring(fs.read("proj", "ab/y.txt")) .. ";" .. tostring(fs.exists("proj", "a"))
      """

      assert {:ok, ~s("1;2;false")} = Sandbox.eval(s, code)
    end

    test "moving a file onto itself keeps it", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "m.txt", "keep me")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.move("proj", "m.txt", "m.txt")|)
      assert {:ok, ~s("keep me")} = Sandbox.eval(s, ~S|return fs.read("proj", "m.txt")|)
    end

    test "moving a file onto itself in the run that wrote it keeps it", %{sandbox: s} do
      code =
        ~S|fs.write("proj", "m.txt", "v"); fs.move("proj", "m.txt", "m.txt"); return fs.read("proj", "m.txt")|

      assert {:ok, ~s("v")} = Sandbox.eval(s, code)
      assert {:ok, ~s("v")} = Sandbox.eval(s, ~S|return fs.read("proj", "m.txt")|)
    end

    test "moving a directory into its own subdirectory keeps every file", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "d/a.txt", "1"); fs.write("proj", "d/sub/b.txt", "2")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.move("proj", "d", "d/sub")|)

      code = ~S"""
      return tostring(fs.read("proj", "d/sub/a.txt")) .. ";" ..
        tostring(fs.read("proj", "d/sub/sub/b.txt")) .. ";" ..
        tostring(fs.read("proj", "d/a.txt"))
      """

      assert {:ok, ~s("1;2;nil")} = Sandbox.eval(s, code)
    end

    test "moving a missing path errors", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~S|return fs.move("proj", "nope", "x")|)
      assert msg =~ ~s(fs.move: "nope" does not exist)
    end
  end

  describe "list / exists / stat" do
    setup %{sandbox: s} do
      Sandbox.eval(s, ~S"""
      fs.write("proj", "top.txt", "T")
      fs.write("proj", "src/a.txt", "A")
      fs.write("proj", "src/deep/b.txt", "B")
      """)

      :ok
    end

    test "list of the root shows files and directories", %{sandbox: s} do
      assert {:ok, "2"} = Sandbox.eval(s, ~S|return #fs.list("proj")|)

      find_src = ~S"""
      for _, e in ipairs(fs.list("proj")) do
        if e.name == "src" then return e.type end
      end
      """

      assert {:ok, ~s("dir")} = Sandbox.eval(s, find_src)
    end

    test "recursive list flattens to files", %{sandbox: s} do
      assert {:ok, "3"} = Sandbox.eval(s, ~S|return #fs.list("proj", "", true)|)
    end

    test "a nil path means the root (as the model tends to pass it)", %{sandbox: s} do
      assert {:ok, "3"} = Sandbox.eval(s, ~S|return #fs.list("proj", nil, true)|)
      assert {:ok, "2"} = Sandbox.eval(s, ~S|return #fs.list("proj", nil)|)
    end

    test "an explicit false or nil recursive flag lists one level", %{sandbox: s} do
      assert {:ok, "2"} = Sandbox.eval(s, ~S|return #fs.list("proj", "", false)|)
      assert {:ok, "2"} = Sandbox.eval(s, ~S|return #fs.list("proj", "", nil)|)
    end

    test "a subdirectory lists with repo-relative paths and sizes", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, ~S|return fs.list("proj", "src/")|)

      assert [
               %{"name" => "a.txt", "path" => "src/a.txt", "type" => "file", "size" => 1},
               %{"name" => "deep", "path" => "src/deep", "type" => "dir", "size" => 0}
             ] = Jason.decode!(json)
    end

    test "a listing can be returned directly as a table", %{sandbox: s} do
      assert {:ok, json} = Sandbox.eval(s, ~S|return fs.list("proj")|)
      names = json |> Jason.decode!() |> Enum.map(& &1["name"]) |> Enum.sort()
      assert names == ["src", "top.txt"]
    end

    test "list of a missing directory is nil", %{sandbox: s} do
      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.list("proj", "nope")|)
      assert missing?(gone)
    end

    test "exists reports files and implied directories", %{sandbox: s} do
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.exists("proj", "top.txt")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.exists("proj", "src")|)
      assert {:ok, "true"} = Sandbox.eval(s, ~S|return fs.exists("proj", "src/deep")|)
      assert {:ok, "false"} = Sandbox.eval(s, ~S|return fs.exists("proj", "nope")|)
    end

    test "stat reports type and size", %{sandbox: s} do
      assert {:ok, "1"} = Sandbox.eval(s, ~S|return fs.stat("proj", "top.txt").size|)
      assert {:ok, ~s("file")} = Sandbox.eval(s, ~S|return fs.stat("proj", "top.txt").type|)
      assert {:ok, ~s("dir")} = Sandbox.eval(s, ~S|return fs.stat("proj", "src").type|)

      assert {:ok, gone} = Sandbox.eval(s, ~S|return fs.stat("proj", "nope")|)
      assert missing?(gone)
    end
  end

  describe "grants and paths" do
    test "namespaces() lists the accessible areas", %{sandbox: s} do
      assert {:ok, "2"} = Sandbox.eval(s, ~S|return #fs.namespaces()|)
    end

    test "an ungranted namespace raises", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~S|return fs.read("secret", "x")|)
      assert msg =~ "not accessible"
    end

    test "path traversal is rejected", %{sandbox: s} do
      assert {:error, msg} = Sandbox.eval(s, ~S|return fs.write("proj", "../escape", "x")|)
      assert msg =~ ".."
    end

    test "every operation checks the grant", %{sandbox: s, root: root} do
      calls = [
        ~S|fs.read("secret", "x")|,
        ~S|fs.write("secret", "x", "y")|,
        ~S|fs.remove("secret", "x")|,
        ~S|fs.move("secret", "x", "y")|,
        ~S|fs.list("secret")|,
        ~S|fs.exists("secret", "x")|,
        ~S|fs.stat("secret", "x")|
      ]

      for call <- calls do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ ~s(namespace "secret" is not accessible), "#{call} gave: #{msg}"
      end

      refute File.exists?(repo(root, "secret"))
    end

    test "a non-string namespace raises", %{sandbox: s} do
      for call <- [~S|fs.read(42, "x")|, ~S|fs.list(nil)|] do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ "namespace must be a string"
      end
    end

    test "a revoked namespace is refused from the next run on", %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "P")|)
      :ok = Sandbox.set_namespaces(s, ["notes"])

      assert {:error, msg} = Sandbox.eval(s, ~S|return fs.read("proj", "a.txt")|)
      assert msg =~ "not accessible"
      assert {:ok, "P"} = Git.read(repo(root, "proj"), "main", "a.txt")
    end

    test "traversal is rejected in every path a mutation takes", %{sandbox: s, root: root} do
      Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "A")|)

      calls = [
        ~S|fs.write("proj", "sub/../../escape", "x")|,
        ~S|fs.remove("proj", "../notes.git")|,
        ~S|fs.move("proj", "../notes.git", "x")|,
        ~S|fs.move("proj", "a.txt", "../escape")|
      ]

      for call <- calls do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ "must not contain '..'", "#{call} gave: #{msg}"
      end

      assert {:ok, "A"} = Git.read(repo(root, "proj"), "main", "a.txt")
    end

    test "a traversing read finds nothing outside the namespace", %{sandbox: s} do
      # Both repos exist on disk side by side under the root.
      Sandbox.eval(s, ~S|fs.write("proj", "p.txt", "P"); fs.write("notes", "n.txt", "N")|)

      for call <- [~S|fs.read("proj", "../notes.git/HEAD")|, ~S|fs.stat("proj", "../notes.git")|] do
        assert {:ok, gone} = Sandbox.eval(s, "return " <> call)
        assert missing?(gone), "#{call} gave: #{gone}"
      end

      assert {:ok, "false"} = Sandbox.eval(s, ~S|return fs.exists("proj", "../notes.git")|)
    end

    test "an empty path is rejected, so the root itself cannot be removed", %{sandbox: s} do
      Sandbox.eval(s, ~S|fs.write("proj", "a.txt", "A")|)

      calls = [
        ~S|fs.write("proj", "", "x")|,
        ~S|fs.remove("proj", "/")|,
        ~S|fs.move("proj", "./", "elsewhere")|,
        ~S|fs.move("proj", "a.txt", "")|
      ]

      for call <- calls do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ "path must not be empty", "#{call} gave: #{msg}"
      end

      assert {:ok, ~s("A")} = Sandbox.eval(s, ~S|return fs.read("proj", "a.txt")|)
    end

    test "leading slashes and ./ name the same repo-relative file", %{sandbox: s, root: root} do
      assert {:ok, _} =
               Sandbox.eval(s, ~S"""
               fs.write("proj", "/a.txt", "A")
               fs.write("proj", "./b.txt", "B")
               fs.write("proj", "/.//c.txt", "C")
               """)

      for {name, content} <- [{"a.txt", "A"}, {"b.txt", "B"}, {"c.txt", "C"}] do
        assert {:ok, ^content} = Git.read(repo(root, "proj"), "main", name)
      end

      assert {:ok, ~s("A;B")} =
               Sandbox.eval(
                 s,
                 ~S|return fs.read("proj", "./a.txt") .. ";" .. fs.read("proj", "/b.txt")|
               )
    end
  end

  describe "argument checking" do
    test "each function rejects a malformed call with its usage", %{sandbox: s} do
      calls = [
        {~S|fs.read("proj")|, "fs.read expects (namespace, path)"},
        {~S|fs.write("proj", "a.txt")|, "fs.write expects (namespace, path, content)"},
        {~S|fs.write("proj", 1, "x")|, "fs.write expects (namespace, path, content)"},
        {~S|fs.remove("proj")|, "fs.remove expects (namespace, path)"},
        {~S|fs.move("proj", "a.txt")|, "fs.move expects (namespace, from, to)"},
        {~S|fs.list("proj", 42)|, "fs.list expects (namespace[, path[, recursive]])"},
        {~S|fs.list()|, "fs.list expects (namespace[, path[, recursive]])"},
        {~S|fs.exists("proj")|, "fs.exists expects (namespace, path)"},
        {~S|fs.stat("proj", {})|, "fs.stat expects (namespace, path)"}
      ]

      for {call, usage} <- calls do
        assert {:error, msg} = Sandbox.eval(s, "return " <> call)
        assert msg =~ usage, "#{call} gave: #{msg}"
      end
    end
  end

  describe "normalize/1" do
    test "accepts a root directory, bare or as [root: dir]" do
      assert FsApi.normalize("/data/fs") == %{root: "/data/fs"}
      assert FsApi.normalize(root: "/data/fs") == %{root: "/data/fs"}
    end

    test "anything else leaves fs disabled" do
      for opt <- [nil, [], [root: nil], [root: :dir], 42] do
        assert FsApi.normalize(opt) == nil, "#{inspect(opt)} enabled fs"
      end
    end

    test "a [root: dir] option enables fs end to end", %{root: root} do
      {:ok, s} = Sandbox.start_link(fs: [root: root], namespaces: ["proj"])
      assert {:ok, _} = Sandbox.eval(s, ~S|fs.write("proj", "k.txt", "kw")|)
      assert {:ok, "kw"} = Git.read(repo(root, "proj"), "main", "k.txt")
    end
  end
end
