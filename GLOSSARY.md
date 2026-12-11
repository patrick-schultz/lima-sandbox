# Glossary

**Project**
A repo whose main checkout is directly in `~/dev`, e.g. `~/dev/vortex`. The sandbox shares all of
`~/dev` at its host path, so every Project is visible there.

**Workspace**
A colocated jj workspace of a repo, and therefore also a git worktree. Lives at
`~/dev/workspaces/<repo>/<name>`, whether jj, T3 Code, Zed, or a person created it.
_Avoid_: worktree (except when talking about what a tool created before adoption)

**Adopt**
Turn a git worktree that a tool created into a Workspace, by giving it jj workspace metadata.

**Park**
Remove a Workspace's directory once the tool's branch points at its work, so the tool can recreate
it from that branch. The reverse of creating and Adopting it.

**Cargo workspace**
A Rust cargo workspace. Always qualified, since a Workspace usually contains one.

**uv workspace**
A Python project managed by uv, together with its member projects. Always qualified, since a
Workspace may contain one.
