#!/usr/bin/env bash
# graphiti-memory-context.sh - Claude Code SessionStart hook.
#
# When the local Graphiti MCP server (services/graphiti/) answers its health
# check, print the long-term-memory instructions: Claude Code adds a
# SessionStart hook's plain stdout (exit 0) to the session context. When the
# server is down, print nothing, so the agent is never told to use tools that
# are not reachable.
#
# stdin: the hook's JSON input; only `cwd` is read (falls back to $PWD).
# Project group: basename of the main worktree of the outermost repo that
# contains the session's repo, so every worktree of a repo shares one group and
# a repo nested inside another's working tree (e.g. voice-fusion/backend, which
# voice-fusion ignores) shares the outer repo's group; submodules are not
# merged. Each byte outside A-Za-z0-9_- is replaced by '-' (graphiti-core
# accepts only ^[a-zA-Z0-9_-]+$). Outside a git repo only the shared `personal`
# group is offered.
# Always exits 0: a memory hint must never block a session.
set -uo pipefail

input="$(cat 2>/dev/null || true)"

curl -fsS --max-time 1 http://127.0.0.1:8000/health > /dev/null 2>&1 || exit 0

cwd=""
if command -v jq > /dev/null 2>&1; then
  cwd="$(printf '%s' "$input" | jq -r '.cwd // empty' 2>/dev/null || true)"
fi
[ -n "$cwd" ] || cwd="$PWD"

main_worktree() {
  git -C "$1" worktree list --porcelain 2>/dev/null | sed -n '1s/^worktree //p'
}

project_group=""
repo="$(main_worktree "$cwd")"
# show-toplevel of the parent is a strict ancestor, so the walk ends; the
# inequality stops it at /.
while [ -n "$repo" ] \
  && outer="$(git -C "$repo/.." rev-parse --show-toplevel 2>/dev/null)" \
  && [ -n "$outer" ] && [ "$outer" != "$repo" ]; do
  repo="$outer"
done
[ -z "$repo" ] || repo="$(main_worktree "$repo")"
if [ -n "$repo" ]; then
  project_group="$(printf '%s' "${repo##*/}" | LC_ALL=C tr -c 'A-Za-z0-9_-' '-')"
fi

personal_rule="what holds across projects goes to \`personal\`."
if [ -n "$project_group" ]; then
  groups="- project: \`${project_group}\`
- cross-project: \`personal\`"
  search_groups="both groups above"
  group_rule="what holds only for this project goes to the project group;
${personal_rule}"
else
  groups="- cross-project: \`personal\`"
  search_groups="\`personal\`"
  group_rule="$personal_rule"
fi

cat <<EOF
## Graphiti long-term memory

The graphiti MCP tools are available. Groups for this session:
${groups}

**Search**: when starting a task where past decisions, workflow habits, earlier work
on the same feature or bug, or the known behavior of a tool or environment could
change the approach, call \`search_memory_facts\` / \`search_nodes\` with
\`group_ids\` set to ${search_groups}. Memory can be stale: when it conflicts with
the current code or files, the files win.

**Write** with \`add_memory\` only for these:
- a decision the user makes or confirms that sets direction beyond the current task,
  with its reason
- a development workflow habit or method the user states or confirms
- the outcome of a feature or bug fix once merged, or confirmed done by the user:
  what it delivered; for a bug, its root cause and fix
- actual behavior of a tool or environment that holds across projects and would
  change how you work next time

**Do not write**: the process behind an outcome (how a task was split, the back-and-forth
of a design discussion, open questions), code content readable from the repo, rules
already in CLAUDE.md or rules files, transient state, any key, token, password or other
people's personal data.

**Group**: ${group_rule}

**Format**: \`name\` is a one-line title; \`group_id\` is one of the groups above;
\`episode_body\` is written in English, readable on its own, and states the subject
and the date; \`source\` is \`text\`.
EOF
exit 0
