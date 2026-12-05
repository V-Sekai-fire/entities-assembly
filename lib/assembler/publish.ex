defmodule Assembler.Publish do
  @moduledoc """
  Write an assembled release to a protected branch as a fast-forward.

  Every assembly is built from scratch, so its head does not descend from what the
  branch held before. The branch's ruleset refuses a non-fast-forward push, so the
  driver cannot force it. In its place it pushes a merge commit whose tree is the
  assembled tree and whose parents are the branch's current tip and the assembled
  head: the push is a fast-forward, the published tree is the assembled tree, and
  the assembled head (the commit the release tag names) is in the branch history.
  """

  @bot_name "v-sekai-fire-persona[bot]"
  @bot_email "327205944+v-sekai-fire-persona[bot]@users.noreply.github.com"

  @doc """
  Publish `assembled` (a commit in `repo`) to `branch` on `remote`.

  Returns `{:ok, action, sha}`, where `action` is `:created` (the branch did not
  exist), `:up_to_date` (the branch already holds `assembled`), `:fast_forward`
  (the tip is an ancestor of `assembled`) or `:merged` (a merge commit was made),
  and `sha` is what the branch holds afterwards. A push is never forced, so a
  branch that moved between the fetch and the push is refused, not overwritten.
  """
  def fast_forward(repo, remote, branch, assembled, opts \\ []) do
    message = Keyword.get(opts, :message, "Publish #{assembled}")

    with {:ok, assembled} <- rev_parse(repo, assembled <> "^{commit}"),
         {:ok, current} <- remote_tip(repo, remote, branch) do
      case plan(repo, current, assembled, message) do
        {:ok, :up_to_date, sha} -> {:ok, :up_to_date, sha}
        {:ok, action, sha} -> with :ok <- push(repo, remote, sha, branch), do: {:ok, action, sha}
        err -> err
      end
    end
  end

  defp plan(_repo, nil, assembled, _message), do: {:ok, :created, assembled}
  defp plan(_repo, current, current, _message), do: {:ok, :up_to_date, current}

  defp plan(repo, current, assembled, message) do
    case git(repo, ["merge-base", "--is-ancestor", current, assembled]) do
      {_, 0} -> {:ok, :fast_forward, assembled}
      {_, 1} -> merge_commit(repo, current, assembled, message)
      {out, code} -> {:error, "git merge-base --is-ancestor exited #{code}:\n#{out}"}
    end
  end

  # The date is the newer of the two parents' committer times, so a rerun on the
  # same inputs makes the same commit, as Assembler.Run does for its merges.
  defp merge_commit(repo, current, assembled, message) do
    with {:ok, tree} <- rev_parse(repo, assembled <> "^{tree}"),
         {:ok, date} <- newest_time(repo, [current, assembled]) do
      env = [
        {"GIT_AUTHOR_DATE", date},
        {"GIT_COMMITTER_DATE", date},
        {"GIT_AUTHOR_NAME", @bot_name},
        {"GIT_AUTHOR_EMAIL", @bot_email},
        {"GIT_COMMITTER_NAME", @bot_name},
        {"GIT_COMMITTER_EMAIL", @bot_email}
      ]

      case git(repo, ["commit-tree", tree, "-p", current, "-p", assembled, "-m", message], env) do
        {out, 0} -> {:ok, :merged, String.trim(out)}
        {out, code} -> {:error, "git commit-tree exited #{code}:\n#{out}"}
      end
    end
  end

  # Fetched right before the commit is made, so its first parent is the tip the
  # push has to fast-forward from.
  defp remote_tip(repo, remote, branch) do
    case git(repo, ["ls-remote", "--exit-code", remote, "refs/heads/" <> branch]) do
      {_, 2} ->
        {:ok, nil}

      {_, 0} ->
        ref = "refs/remotes/#{remote}/#{branch}"

        case git(repo, ["fetch", "--no-tags", remote, "+refs/heads/#{branch}:#{ref}"]) do
          {_, 0} -> rev_parse(repo, ref)
          {out, code} -> {:error, "git fetch #{remote} #{branch} exited #{code}:\n#{out}"}
        end

      {out, code} ->
        {:error, "git ls-remote #{remote} exited #{code}:\n#{out}"}
    end
  end

  defp push(repo, remote, sha, branch) do
    case git(repo, ["push", remote, "#{sha}:refs/heads/#{branch}"]) do
      {_, 0} -> :ok
      {out, code} -> {:error, "git push #{remote} #{branch} exited #{code}:\n#{out}"}
    end
  end

  defp newest_time(repo, refs) do
    case git(repo, ["log", "--no-walk", "--format=%ct" | refs]) do
      {out, 0} ->
        newest = out |> String.split() |> Enum.map(&String.to_integer/1) |> Enum.max()
        {:ok, "#{newest} +0000"}

      {out, code} ->
        {:error, "git log exited #{code}:\n#{out}"}
    end
  end

  defp rev_parse(repo, ref) do
    case git(repo, ["rev-parse", "--verify", "--quiet", ref]) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, _} -> {:error, "cannot resolve #{ref}:\n#{out}"}
    end
  end

  defp git(repo, args, env \\ []),
    do: System.cmd("git", ["-C", repo] ++ args, stderr_to_stdout: true, env: env)
end
