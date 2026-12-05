defmodule Assembler.PublishTest do
  use ExUnit.Case, async: false

  alias Assembler.Publish

  # The remote refuses a non-fast-forward push, as the entities-zone ruleset does
  # for dev/latest-tag. A publish that only works when forced fails here.
  setup do
    root = Path.join(System.tmp_dir!(), "publish-#{System.unique_integer([:positive])}")
    remote = Path.join(root, "remote.git")
    repo = Path.join(root, "work")
    File.mkdir_p!(root)
    on_exit(fn -> File.rm_rf!(root) end)

    git(root, ["init", "-q", "--bare", remote])
    git(remote, ["config", "receive.denyNonFastForwards", "true"])
    # A runner has no global identity, and one test commits in the remote itself.
    git(remote, ["config", "user.email", "t@example.com"])
    git(remote, ["config", "user.name", "t"])
    git(root, ["init", "-q", "-b", "base", repo])
    git(repo, ["config", "user.email", "t@example.com"])
    git(repo, ["config", "user.name", "t"])
    git(repo, ["config", "core.autocrlf", "false"])
    git(repo, ["remote", "add", "zone", remote])
    {:ok, repo: repo, remote: remote}
  end

  defp git(dir, args), do: {_, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)

  defp out(dir, args) do
    {text, 0} = System.cmd("git", ["-C", dir | args], stderr_to_stdout: true)
    String.trim(text)
  end

  # A root commit on its own orphan branch: each assembly is built from scratch,
  # so it shares no history with what the branch held before.
  defp assembly(repo, name, body) do
    git(repo, ["checkout", "-q", "--orphan", name])
    git(repo, ["rm", "-rfq", "--ignore-unmatch", "."])
    File.write!(Path.join(repo, "engine"), body)
    git(repo, ["add", "engine"])
    git(repo, ["commit", "-qm", name])
    out(repo, ["rev-parse", "HEAD"])
  end

  defp tip(remote), do: out(remote, ["rev-parse", "refs/heads/dev/latest-tag"])
  defp tree(dir, ref), do: out(dir, ["rev-parse", ref <> "^{tree}"])

  defp ancestor?(dir, old, new),
    do: match?({_, 0}, System.cmd("git", ["-C", dir, "merge-base", "--is-ancestor", old, new]))

  test "a new assembly that shares no history is published as a fast-forward", %{
    repo: repo,
    remote: remote
  } do
    first = assembly(repo, "first", "1\n")
    assert {:ok, :created, ^first} = Publish.fast_forward(repo, "zone", "dev/latest-tag", first)

    second = assembly(repo, "second", "2\n")

    # The driver used to do this, and the protected branch refuses it.
    assert {_, code} =
             System.cmd(
               "git",
               ["-C", repo, "push", "--force", "zone", "#{second}:refs/heads/dev/latest-tag"],
               stderr_to_stdout: true
             )

    assert code != 0
    assert tip(remote) == first

    assert {:ok, :merged, published} =
             Publish.fast_forward(repo, "zone", "dev/latest-tag", second)

    assert tip(remote) == published
    assert ancestor?(remote, first, published)
    assert tree(remote, published) == tree(repo, second)
    assert out(remote, ["rev-parse", published <> "^1"]) == first
    assert out(remote, ["rev-parse", published <> "^2"]) == second
  end

  test "the same inputs make the same publish commit", %{repo: repo} do
    first = assembly(repo, "first", "1\n")
    {:ok, :created, _} = Publish.fast_forward(repo, "zone", "dev/latest-tag", first)
    second = assembly(repo, "second", "2\n")

    {:ok, :merged, a} = Publish.fast_forward(repo, "zone", "dev/latest-tag", second)

    git(Path.join(Path.dirname(repo), "remote.git"), [
      "update-ref",
      "refs/heads/dev/latest-tag",
      first
    ])

    git(repo, ["config", "user.name", "someone-else"])
    Process.sleep(1100)
    assert {:ok, :merged, ^a} = Publish.fast_forward(repo, "zone", "dev/latest-tag", second)
  end

  test "publishing what the branch already holds pushes nothing", %{repo: repo, remote: remote} do
    first = assembly(repo, "first", "1\n")
    {:ok, :created, _} = Publish.fast_forward(repo, "zone", "dev/latest-tag", first)
    second = assembly(repo, "second", "2\n")
    {:ok, :merged, published} = Publish.fast_forward(repo, "zone", "dev/latest-tag", second)

    assert {:ok, :up_to_date, ^published} =
             Publish.fast_forward(repo, "zone", "dev/latest-tag", published)

    assert tip(remote) == published
  end

  test "an assembly built on the current tip is pushed as it is", %{repo: repo, remote: remote} do
    first = assembly(repo, "first", "1\n")
    {:ok, :created, _} = Publish.fast_forward(repo, "zone", "dev/latest-tag", first)

    File.write!(Path.join(repo, "engine"), "1+\n")
    git(repo, ["commit", "-qam", "on top"])
    next = out(repo, ["rev-parse", "HEAD"])

    assert {:ok, :fast_forward, ^next} =
             Publish.fast_forward(repo, "zone", "dev/latest-tag", next)

    assert tip(remote) == next
  end

  test "the merge is built on the tip the remote holds now, not a stale one", %{
    repo: repo,
    remote: remote
  } do
    first = assembly(repo, "first", "1\n")
    {:ok, :created, _} = Publish.fast_forward(repo, "zone", "dev/latest-tag", first)

    # Another clone moves the branch, so this clone's remote-tracking ref is stale;
    # but the publish fetches before it commits, so it builds on the new tip.
    other = assembly(repo, "other", "o\n")
    git(repo, ["push", "zone", "#{other}:refs/heads/side"])
    moved = out(remote, ["commit-tree", tree(remote, other), "-p", first, "-m", "moved"])
    git(remote, ["update-ref", "refs/heads/dev/latest-tag", moved])

    second = assembly(repo, "second", "2\n")

    assert {:ok, :merged, published} =
             Publish.fast_forward(repo, "zone", "dev/latest-tag", second)

    assert ancestor?(remote, moved, published)
    assert tree(remote, published) == tree(repo, second)
  end
end
