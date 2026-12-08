"""The files a branch changed, compared with the repository's main branch.

Git is asked for the committed changes of the current branch since it forked from the
main branch (``main...HEAD``, the same list a pull request shows). Uncommitted edits are
not part of it. No model is involved, so the list is only as fresh as the last time it
was worked out.
"""

from __future__ import annotations

import subprocess
from dataclasses import dataclass
from pathlib import Path

# Git normally answers in well under a second. A slow or stuck call is given up on.
GIT_TIMEOUT_S = 20
# Main branch names tried in order when the remote does not say which one is the default.
_FALLBACK_BRANCHES = ("main", "master")


@dataclass(frozen=True)
class ChangedFiles:
    """The main branch's name, and the changed files as paths from the project root."""

    base: str
    files: list[str]


def _git(root: Path, *args: str) -> str | None:
    """Return the standard output of ``git`` run in ROOT, or None when git fails."""
    try:
        done = subprocess.run(["git", "-C", str(root), *args], capture_output=True, text=True,
                              timeout=GIT_TIMEOUT_S, check=False)
    except (OSError, subprocess.SubprocessError):
        return None
    return done.stdout if done.returncode == 0 else None


def default_branch(root: Path) -> str | None:
    """Return the name of the repository's main branch, or None when it cannot be told.

    The remote's default branch comes first: a clone records it as ``origin/HEAD``. Without
    that, a local ``main`` or ``master`` is used.
    """
    remote_head = _git(root, "symbolic-ref", "--quiet", "--short", "refs/remotes/origin/HEAD")
    if remote_head and remote_head.strip().startswith("origin/"):
        return remote_head.strip()[len("origin/"):]
    for name in _FALLBACK_BRANCHES:
        if _git(root, "show-ref", "--verify", "--quiet", f"refs/heads/{name}") is not None:
            return name
    return None


def changed_files(root: Path) -> ChangedFiles | None:
    """Return the files the current branch changed compared with the main branch, or None.

    None means the comparison could not be made: there is no main branch, the folder is not
    a git repository, or the branch has no commit to compare. Deleted files are left out,
    because the reader cannot show them. Paths are relative to ROOT, which may be a folder
    inside the repository; files outside it are not listed.
    """
    name = default_branch(root)
    if name is None:
        return None
    # The remote's branch is the one a pull request is compared with, so it is used when it
    # is there. A local branch is used otherwise.
    base = f"origin/{name}" if _git(root, "rev-parse", "--verify", "--quiet",
                                    f"refs/remotes/origin/{name}") is not None else name
    listed = _git(root, "diff", "-z", "--name-only", "--diff-filter=d", "--relative", f"{base}...HEAD", "--")
    if listed is None:
        return None
    return ChangedFiles(base=name, files=[path for path in listed.split("\0") if path])
