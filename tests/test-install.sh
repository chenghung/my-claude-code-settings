#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
fail=0
pass() { printf 'PASS %s\n' "$1"; }
bad()  { printf 'FAIL %s\n' "$1"; fail=1; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
# Every install.sh run in this file - and every program it starts - sees a
# HOME under $T, so no run can reach the real HOME even if a call site forgets
# --no-external or one of the directory overrides below.
export HOME="$T/home"
mkdir -p "$HOME"
# Safety guard: abort the whole suite if HOME is not under $T.
if [[ "$HOME" != "$T"/* ]]; then
  printf 'FATAL HOME=%s is not under %s - aborting\n' "$HOME" "$T" >&2
  exit 1
fi
export CLAUDE_CONFIG_DIR="$T/claude"
export CODEX_HOME="$T/codex"
export AGENTS_HOME="$T/agents"
export GEMINI_HOME="$T/gemini"
# Default export so the agy stub's `${AGY_STUB_LOG:?}` expansion (further
# down) can never abort on an unset variable, even if some future call site
# forgets to (re)assign it before invoking the stub; scenario-specific blocks
# below reassign this to their own log path, which keeps the export attribute.
export AGY_STUB_LOG="$T/agy-stub.log"
# Test-only escape hatch: skip install-cli-tools.sh so this suite never
# triggers real sudo pacman/yay installs.
export INSTALL_CLI_TOOLS=0
# Test-only override, same idea as INSTALL_CLI_TOOLS: install.sh runs this
# stub instead of the real sync-external-skills.sh, which would run the real
# `npx skills add/remove` over the network. Exported before the first
# install.sh run so it covers the whole file. The stub appends its argv to
# SYNC_STUB_LOG, prints install-like lines (used to prove install.sh does not
# count them) and exits with SYNC_STUB_EXIT (default 0).
export SYNC_EXTERNAL_SKILLS="$T/sync-stub"
export SYNC_STUB_LOG="$T/sync-stub.log"
cat > "$SYNC_EXTERNAL_SKILLS" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${SYNC_STUB_LOG:?}"
printf '  INSTALLED fake-skill (claude-code)\n'
printf '  CREATED  fake\n'
exit "${SYNC_STUB_EXIT:-0}"
STUB
chmod +x "$SYNC_EXTERNAL_SKILLS"

# ---- Codex: every --codex run in this file before the external-skills
# section goes through run_codex, whose PATH puts a codex stub first, so no
# run reaches the real codex (deploy_codex calls `codex mcp get/add` to
# register codegraph). The stub reads and writes $CODEX_HOME/config.toml like
# the real CLI: `mcp get` answers from whether config.toml has the
# [mcp_servers.<name>] table unless CODEX_MCP_GET_EXIT overrides it; `mcp add`
# appends that table (creating the file, as the real CLI does) unless
# CODEX_MCP_ADD_EXIT makes it fail. The external-skills section further down
# uses its own codex stub under a closed PATH.
CODEX_STUB_BIN="$T/codex-stub-bin"
mkdir -p "$CODEX_STUB_BIN"
cat > "$CODEX_STUB_BIN/codex" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CODEX_MCP_STUB_LOG:?}"
cfg="${CODEX_HOME:?}/config.toml"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "get" ]; then
  if [ -n "${CODEX_MCP_GET_EXIT:-}" ]; then exit "$CODEX_MCP_GET_EXIT"; fi
  if grep -qxF "[mcp_servers.${3:-}]" "$cfg" 2>/dev/null; then exit 0; fi
  exit 1
fi
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "add" ]; then
  if [ "${CODEX_MCP_ADD_EXIT:-0}" != "0" ]; then exit "$CODEX_MCP_ADD_EXIT"; fi
  printf '\n[mcp_servers.%s]\ncommand = "codegraph"\nargs = ["serve", "--mcp"]\n' "${3:-}" >> "$cfg"
fi
exit 0
STUB
chmod +x "$CODEX_STUB_BIN/codex"
export CODEX_MCP_STUB_LOG="$T/codex-mcp-stub.log"
: > "$CODEX_MCP_STUB_LOG"
# Shadow guard: abort the suite if the stub does not win on PATH.
if [ "$(PATH="$CODEX_STUB_BIN:$PATH" command -v codex)" != "$CODEX_STUB_BIN/codex" ]; then
  printf 'FATAL codex stub does not shadow PATH - aborting\n' >&2
  exit 1
fi
run_codex() { # $1 = log path; the rest are extra install.sh flags
  local log="$1"
  shift
  # shellcheck disable=SC2030,SC2031  # PATH is deliberately modified only inside this subshell; reading the outer PATH is intended
  ( export PATH="$CODEX_STUB_BIN:$PATH"; "$REPO/install.sh" --codex "$@" > "$log" 2>&1 )
}

run_codex "$T/log1" --no-external

if test -L "$AGENTS_HOME/skills/deep-thinking"; then pass skills-symlink; else bad skills-symlink; fi
if test -L "$CODEX_HOME/prompts/vf-trello-board-sprint-review.md"; then pass cmd-flatten; else bad cmd-flatten; fi
if test -f "$CODEX_HOME/config.toml"; then pass config-seeded; else bad config-seeded; fi

# AGENTS.md is generated and contains CLAUDE.md + rules content
if test -f "$CODEX_HOME/AGENTS.md"; then pass agents-md-exists; else bad agents-md-exists; fi
if grep -q 'Think Before Coding' "$CODEX_HOME/AGENTS.md"; then pass agents-md-claude; else bad agents-md-claude; fi
if grep -q 'Routing Table' "$CODEX_HOME/AGENTS.md"; then pass agents-md-rules; else bad agents-md-rules; fi
if grep -q 'ripgrep' "$CODEX_HOME/AGENTS.md"; then pass agents-md-search-rule; else bad agents-md-search-rule; fi
if grep -q 'CodeGraph' "$CODEX_HOME/AGENTS.md"; then pass agents-md-codegraph; else bad agents-md-codegraph; fi

# Subagent TOMLs are generated
if test -f "$CODEX_HOME/agents/docker-expert.toml"; then pass toml-exists; else bad toml-exists; fi
if head -1 "$CODEX_HOME/agents/docker-expert.toml" | grep -q 'GENERATED by install.sh'; then pass toml-banner; else bad toml-banner; fi

# Idempotent second run
run_codex "$T/log2" --no-external
if grep -q 'CONFLICT' "$T/log2"; then bad idempotent; else pass idempotent; fi

# Prune removes an orphaned generated TOML
printf '# GENERATED by install.sh from agents/*.md - do not edit.\nname = "gone"\n' > "$CODEX_HOME/agents/gone.toml"
run_codex "$T/log3" --no-external
if test ! -f "$CODEX_HOME/agents/gone.toml"; then pass prune; else bad prune; fi

# Prune does NOT remove a hand-authored TOML (no banner)
printf 'name = "handmade"\n' > "$CODEX_HOME/agents/handmade.toml"
run_codex "$T/log4" --no-external
if test -f "$CODEX_HOME/agents/handmade.toml"; then pass keep-handmade; else bad keep-handmade; fi

# Generate step does NOT overwrite a hand-authored TOML that collides with a
# repo agent name (docker-expert.toml collides with agents/docker-expert.md)
printf 'name = "my-handwritten"\n' > "$CODEX_HOME/agents/docker-expert.toml"
run_codex "$T/log5" --no-external
if grep -q 'my-handwritten' "$CODEX_HOME/agents/docker-expert.toml"; then pass keep-handmade-collision; else bad keep-handmade-collision; fi
if head -1 "$CODEX_HOME/agents/docker-expert.toml" | grep -q 'GENERATED by install.sh'; then bad keep-handmade-collision-banner; else pass keep-handmade-collision-banner; fi

# ---- codegraph MCP registration (Codex): real behavior, not string match ----
# Scenario A: codegraph not registered (mcp get exits 1) -> install.sh must
# call `codex mcp add codegraph -- codegraph serve --mcp`.
export CODEX_HOME="$T/codex-mcp-notreg"
: > "$CODEX_MCP_STUB_LOG"
export CODEX_MCP_GET_EXIT=1
run_codex "$T/log_codex_mcp1" --no-external
unset CODEX_MCP_GET_EXIT
if grep -qxF 'mcp add codegraph -- codegraph serve --mcp' "$CODEX_MCP_STUB_LOG"; then pass codex-mcp-registers-when-absent; else bad codex-mcp-registers-when-absent; fi
if grep -qF 'CREATED  codegraph MCP server registered (codex)' "$T/log_codex_mcp1"; then pass codex-mcp-registers-reported; else bad codex-mcp-registers-reported; fi
if grep -qxF '[marketplaces.superpowers-dev]' "$CODEX_HOME/config.toml" && grep -qxF '[mcp_servers.codegraph]' "$CODEX_HOME/config.toml"; then pass codex-mcp-fresh-keeps-template; else bad codex-mcp-fresh-keeps-template; fi

# Scenario B: codegraph already registered (mcp get exits 0) -> install.sh
# must ask (`mcp get codegraph`) and must NOT call `codex mcp add`.
export CODEX_HOME="$T/codex-mcp-reg"
: > "$CODEX_MCP_STUB_LOG"
export CODEX_MCP_GET_EXIT=0
run_codex "$T/log_codex_mcp2" --no-external
unset CODEX_MCP_GET_EXIT
if grep -qxF 'mcp get codegraph' "$CODEX_MCP_STUB_LOG" && ! grep -q '^mcp add' "$CODEX_MCP_STUB_LOG"; then pass codex-mcp-skips-when-registered; else bad codex-mcp-skips-when-registered; fi
if grep -qF 'OK       codegraph MCP server already registered (codex)' "$T/log_codex_mcp2"; then pass codex-mcp-skips-reported; else bad codex-mcp-skips-reported; fi

# Scenario C: an already-seeded config.toml with a custom field and no
# codegraph (the original bug: a server declared only in the template never
# reached such installs). Registration order is guarded by A and D, not here.
# The stub is stateful, so the second run sees the table the first one added.
export CODEX_HOME="$T/codex-mcp-existing"
mkdir -p "$CODEX_HOME"
printf 'model = "custom-model"\n' > "$CODEX_HOME/config.toml"
: > "$CODEX_MCP_STUB_LOG"
run_codex "$T/log_codex_mcp3" --no-external
run_codex "$T/log_codex_mcp4" --no-external
if grep -qxF 'model = "custom-model"' "$CODEX_HOME/config.toml"; then pass codex-mcp-existing-keeps-custom; else bad codex-mcp-existing-keeps-custom; fi
if [ "$(grep -cxF '[mcp_servers.codegraph]' "$CODEX_HOME/config.toml")" = 1 ] && [ "$(grep -c '^mcp add' "$CODEX_MCP_STUB_LOG")" = 1 ]; then pass codex-mcp-existing-registers-once; else bad codex-mcp-existing-registers-once; fi
if grep -qF 'OK       codegraph MCP server already registered (codex)' "$T/log_codex_mcp4"; then pass codex-mcp-existing-second-run-ok; else bad codex-mcp-existing-second-run-ok; fi

# Scenario D: --force-config on Scenario C's CODEX_HOME backs up the file,
# re-seeds the template, and registers codegraph again.
: > "$CODEX_MCP_STUB_LOG"
run_codex "$T/log_codex_mcp5" --no-external --force-config
if grep -qxF 'model = "custom-model"' "$CODEX_HOME/config.toml.pre-force-config.bak" 2>/dev/null; then pass codex-mcp-force-config-backup; else bad codex-mcp-force-config-backup; fi
if grep -qxF 'mcp add codegraph -- codegraph serve --mcp' "$CODEX_MCP_STUB_LOG" && grep -qxF '[marketplaces.superpowers-dev]' "$CODEX_HOME/config.toml" && grep -qxF '[mcp_servers.codegraph]' "$CODEX_HOME/config.toml"; then pass codex-mcp-force-config-reregisters; else bad codex-mcp-force-config-reregisters; fi

# Scenario E: `codex mcp add` fails -> WARNING, install continues (exit 0,
# summary still printed).
export CODEX_HOME="$T/codex-mcp-addfail"
: > "$CODEX_MCP_STUB_LOG"
export CODEX_MCP_ADD_EXIT=1
rc=0
run_codex "$T/log_codex_mcp6" --no-external || rc=$?
unset CODEX_MCP_ADD_EXIT
if [ "$rc" = 0 ] && grep -qF 'WARNING  failed to register codegraph MCP server with codex' "$T/log_codex_mcp6" && grep -qF '=== Summary ===' "$T/log_codex_mcp6"; then pass codex-mcp-add-failure-warns-and-continues; else bad codex-mcp-add-failure-warns-and-continues; fi
export CODEX_HOME="$T/codex"

# ---- opencode ----
export OPENCODE_CONFIG_DIR="$T/opencode"
"$REPO/install.sh" --opencode --no-external > "$T/log_oc1" 2>&1

# skills reuse the shared ~/.agents/skills dir
if test -L "$AGENTS_HOME/skills/deep-thinking"; then pass oc-skills; else bad oc-skills; fi
# commands flattened into opencode commands dir
if test -L "$OPENCODE_CONFIG_DIR/commands/vf-trello-board-sprint-review.md"; then pass oc-cmd; else bad oc-cmd; fi
# opencode.json symlinked
if test -L "$OPENCODE_CONFIG_DIR/opencode.json"; then pass oc-config; else bad oc-config; fi
# AGENTS.md generated with rules content
if grep -q 'Routing Table' "$OPENCODE_CONFIG_DIR/AGENTS.md"; then pass oc-agents-md; else bad oc-agents-md; fi
# subagent md generated; frontmatter fence on line 1, banner on line 2
if test -f "$OPENCODE_CONFIG_DIR/agents/docker-expert.md"; then pass oc-agent-exists; else bad oc-agent-exists; fi
if head -1 "$OPENCODE_CONFIG_DIR/agents/docker-expert.md" | grep -qx -- '---'; then pass oc-agent-fm; else bad oc-agent-fm; fi
if head -3 "$OPENCODE_CONFIG_DIR/agents/docker-expert.md" | grep -q 'GENERATED by install.sh'; then pass oc-agent-banner; else bad oc-agent-banner; fi
# a read-only agent has write disabled
if grep -q 'write: false' "$OPENCODE_CONFIG_DIR/agents/adversarial-thinker.md"; then pass oc-agent-readonly; else bad oc-agent-readonly; fi

# idempotent second run
"$REPO/install.sh" --opencode --no-external > "$T/log_oc2" 2>&1
if grep -q 'CONFLICT' "$T/log_oc2"; then bad oc-idempotent; else pass oc-idempotent; fi

# prune orphaned generated agent md (banner on second line)
printf -- '---\n# GENERATED by install.sh from agents/*.md - do not edit.\ndescription: "gone"\nmode: subagent\n---\nx\n' > "$OPENCODE_CONFIG_DIR/agents/gone.md"
"$REPO/install.sh" --opencode --no-external > "$T/log_oc3" 2>&1
if test ! -f "$OPENCODE_CONFIG_DIR/agents/gone.md"; then pass oc-prune; else bad oc-prune; fi

# keep hand-authored agent md (no banner)
printf -- '---\ndescription: "handmade"\nmode: subagent\n---\nx\n' > "$OPENCODE_CONFIG_DIR/agents/handmade.md"
"$REPO/install.sh" --opencode --no-external > "$T/log_oc4" 2>&1
if test -f "$OPENCODE_CONFIG_DIR/agents/handmade.md"; then pass oc-keep-handmade; else bad oc-keep-handmade; fi

# ---- codegraph MCP registration (Claude Code): real behavior, not string match ----
# Stub `claude` logs every invocation ($* per call, one line) and lets
# `mcp get codegraph`'s exit code be controlled via CLAUDE_MCP_GET_EXIT, so
# both branches of register_codegraph_mcp can be exercised without a real
# claude CLI or network access.
STUB_BIN="$T/stub-bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/claude" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${CLAUDE_STUB_LOG:?}"
# One line per call, aligned with CLAUDE_STUB_LOG: was CLAUDE_CONFIG_DIR set?
if [ -n "${CLAUDE_CONFIG_DIR+x}" ]; then printf 'set\n'; else printf 'unset\n'; fi >> "${CLAUDE_STUB_LOG}.cfgdir"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "get" ]; then
  exit "${CLAUDE_MCP_GET_EXIT:-0}"
fi
exit 0
STUB
chmod +x "$STUB_BIN/claude"
# Stub `docker` logs every invocation ($* per call, one line) and exits with
# DOCKER_STUB_EXIT (default 0), so start_graphiti_server never reaches the
# real docker daemon.
cat > "$STUB_BIN/docker" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${DOCKER_STUB_LOG:?}"
exit "${DOCKER_STUB_EXIT:-0}"
STUB
chmod +x "$STUB_BIN/docker"
export DOCKER_STUB_LOG="$T/docker-stub.log"

# Scenario A: codegraph not yet registered (mcp get exits 1) -> install.sh
# must call `claude mcp add codegraph --scope user -- codegraph serve --mcp`.
export CLAUDE_CONFIG_DIR="$T/claude-notreg"
CLAUDE_STUB_LOG="$T/claude-stub-notreg.log"
: > "$CLAUDE_STUB_LOG"
# shellcheck disable=SC2030,SC2031  # PATH/CLAUDE_MCP_GET_EXIT are deliberately modified only inside this subshell (same idiom as run_settings_deploy below)
( export PATH="$STUB_BIN:$PATH" CLAUDE_STUB_LOG CLAUDE_MCP_GET_EXIT=1; "$REPO/install.sh" --claude --no-external > "$T/log_claude_notreg" 2>&1 )
if grep -qxF 'mcp add codegraph --scope user -- codegraph serve --mcp' "$CLAUDE_STUB_LOG"; then pass codegraph-mcp-registers-when-absent; else bad codegraph-mcp-registers-when-absent; fi
if grep -qxF 'mcp add --transport http --scope user graphiti http://127.0.0.1:8000/mcp' "$CLAUDE_STUB_LOG"; then pass graphiti-mcp-registers-when-absent; else bad graphiti-mcp-registers-when-absent; fi
# CLAUDE_CONFIG_DIR is exported above; every `claude mcp get/add` call must
# still see it unset, so the registration lands in $HOME/.claude.json instead
# of a clauth runtime copy. Scenario A makes 4 calls (get + add, twice).
if [ "$(wc -l < "$CLAUDE_STUB_LOG")" -eq 4 ] \
  && [ "$(wc -l < "$CLAUDE_STUB_LOG.cfgdir")" -eq 4 ] \
  && ! grep -qx 'set' "$CLAUDE_STUB_LOG.cfgdir"; then pass mcp-registration-runs-without-claude-config-dir; else bad mcp-registration-runs-without-claude-config-dir; fi

# Scenario B: codegraph already registered (mcp get exits 0) -> install.sh
# must NOT call `claude mcp add` at all.
export CLAUDE_CONFIG_DIR="$T/claude-reg"
CLAUDE_STUB_LOG="$T/claude-stub-reg.log"
: > "$CLAUDE_STUB_LOG"
# shellcheck disable=SC2030,SC2031  # PATH/CLAUDE_MCP_GET_EXIT are deliberately modified only inside this subshell (same idiom as run_settings_deploy below)
( export PATH="$STUB_BIN:$PATH" CLAUDE_STUB_LOG CLAUDE_MCP_GET_EXIT=0; "$REPO/install.sh" --claude --no-external > "$T/log_claude_reg" 2>&1 )
if grep -q '^mcp add' "$CLAUDE_STUB_LOG"; then bad codegraph-mcp-skips-when-registered; else pass codegraph-mcp-skips-when-registered; fi
if grep -qF 'graphiti' "$CLAUDE_STUB_LOG" && ! grep -q '^mcp add' "$CLAUDE_STUB_LOG"; then pass graphiti-mcp-skips-when-registered; else bad graphiti-mcp-skips-when-registered; fi

# ---- graphiti server start (start_graphiti_server) ----
# docker is stubbed via STUB_BIN; the key file is $HOME/.config/graphiti/.env
# under this suite's temp HOME. Each case gets a fresh CLAUDE_CONFIG_DIR.
GRAPHITI_ENV="$HOME/.config/graphiti/.env"
GRAPHITI_COMPOSE_CALL="compose -f $REPO/services/graphiti/docker-compose.yml up -d"
run_graphiti_deploy() { # $1 = log path, $2 = DOCKER_STUB_EXIT
  : > "$DOCKER_STUB_LOG"
  CLAUDE_STUB_LOG="$T/claude-stub-graphiti.log"
  : > "$CLAUDE_STUB_LOG"
  # Shadow guard (gating): claude and docker must resolve to the stubs.
  # shellcheck disable=SC2031  # reading the outer PATH is intended
  if [ "$(PATH="$STUB_BIN:$PATH" command -v docker 2>/dev/null || true)" != "$STUB_BIN/docker" ] \
    || [ "$(PATH="$STUB_BIN:$PATH" command -v claude 2>/dev/null || true)" != "$STUB_BIN/claude" ]; then
    bad graphiti-deploy-shadow-guard
    : > "$1"
    return 0
  fi
  # shellcheck disable=SC2030,SC2031  # PATH is deliberately modified only inside this subshell
  ( export PATH="$STUB_BIN:$PATH" CLAUDE_STUB_LOG CLAUDE_MCP_GET_EXIT=0 DOCKER_STUB_EXIT="$2"; "$REPO/install.sh" --claude --no-external > "$1" 2>&1 ) || printf 'install.sh exited non-zero\n' >> "$1"
}

# No .env -> docker compose is not called; a how-to hint is printed.
export CLAUDE_CONFIG_DIR="$T/claude-graphiti-noenv"
rm -f "$GRAPHITI_ENV"
run_graphiti_deploy "$T/log_graphiti_noenv" 0
if grep -q '^compose' "$DOCKER_STUB_LOG"; then bad graphiti-no-env-skips-compose; else pass graphiti-no-env-skips-compose; fi
if grep -qF 'NOTE     graphiti server not started' "$T/log_graphiti_noenv" && grep -qF '.env.example' "$T/log_graphiti_noenv"; then pass graphiti-no-env-prints-hint; else bad graphiti-no-env-prints-hint; fi

# .env present -> exactly the compose up call.
export CLAUDE_CONFIG_DIR="$T/claude-graphiti-env"
mkdir -p "${GRAPHITI_ENV%/*}"
printf 'ANTHROPIC_API_KEY=x\nOPENAI_API_KEY=y\n' > "$GRAPHITI_ENV"
run_graphiti_deploy "$T/log_graphiti_env" 0
if grep -qxF "$GRAPHITI_COMPOSE_CALL" "$DOCKER_STUB_LOG"; then pass graphiti-env-runs-compose-up; else bad graphiti-env-runs-compose-up; fi
if grep -qF 'OK       graphiti server started' "$T/log_graphiti_env"; then pass graphiti-compose-ok-reported; else bad graphiti-compose-ok-reported; fi

# compose fails -> WARNING, install.sh still finishes (Summary printed, exit 0).
export CLAUDE_CONFIG_DIR="$T/claude-graphiti-fail"
run_graphiti_deploy "$T/log_graphiti_fail" 1
if grep -qF 'WARNING  docker compose up -d failed for the graphiti server' "$T/log_graphiti_fail" \
  && grep -qF '=== Summary ===' "$T/log_graphiti_fail" \
  && ! grep -qF 'install.sh exited non-zero' "$T/log_graphiti_fail"; then pass graphiti-compose-failure-warns-and-continues; else bad graphiti-compose-failure-warns-and-continues; fi
rm -f "$GRAPHITI_ENV"

# ---- settings.json is no longer symlinked: migration cases ----
# install.sh stops symlinking ~/.claude/settings.json (clauth owns it; the
# repo copy is loaded with `--settings`, see platforms/claude/clauth.zsh).
# Devices deployed by an older install.sh still hold the symlink, so each
# starting state gets a fresh CLAUDE_CONFIG_DIR and the stubbed claude (the
# codegraph registration step must never reach the real CLI):
#   symlink to the repo file -> real-file copy; real file -> untouched;
#   missing -> nothing created; symlink elsewhere -> untouched.
REPO_SETTINGS="$REPO/platforms/claude/settings.json"
REPO_SETTINGS_SUM="$(sha256sum "$REPO_SETTINGS" | cut -d' ' -f1)"
run_settings_deploy() { # $1 = log path; uses the current CLAUDE_CONFIG_DIR
  CLAUDE_STUB_LOG="$T/claude-stub-settings.log"
  : > "$CLAUDE_STUB_LOG"
  # Shadow guard (gating): `claude` is the only external program the --claude
  # deploy runs that could reach a real, stateful binary. It must resolve to
  # the stub under the exact PATH the subshell below uses; otherwise the
  # deploy is NOT run at all and the case fails loudly.
  # shellcheck disable=SC2031  # PATH is only ever set per-command/subshell here; reading the outer PATH is intended
  if [ "$(PATH="$STUB_BIN:$PATH" command -v claude 2>/dev/null || true)" != "$STUB_BIN/claude" ]; then
    bad settings-deploy-claude-shadow-guard
    : > "$1"
    return 0
  fi
  # shellcheck disable=SC2030,SC2031  # PATH is deliberately modified only inside this subshell (same idiom as the scenarios above)
  ( export PATH="$STUB_BIN:$PATH" CLAUDE_STUB_LOG CLAUDE_MCP_GET_EXIT=0; "$REPO/install.sh" --claude --no-external > "$1" 2>&1 )
}

# Case 1: symlink to the repo file -> replaced by a real-file copy.
export CLAUDE_CONFIG_DIR="$T/claude-settings-link"
mkdir -p "$CLAUDE_CONFIG_DIR"
ln -s "$REPO_SETTINGS" "$CLAUDE_CONFIG_DIR/settings.json"
run_settings_deploy "$T/log_settings_link"
if test -f "$CLAUDE_CONFIG_DIR/settings.json" && test ! -L "$CLAUDE_CONFIG_DIR/settings.json"; then pass settings-symlink-becomes-real-file; else bad settings-symlink-becomes-real-file; fi
if [ "$(sha256sum "$CLAUDE_CONFIG_DIR/settings.json" | cut -d' ' -f1)" = "$REPO_SETTINGS_SUM" ]; then pass settings-migrated-copy-matches-repo; else bad settings-migrated-copy-matches-repo; fi
if grep -q "MIGRATED $CLAUDE_CONFIG_DIR/settings.json" "$T/log_settings_link"; then pass settings-migrated-reported; else bad settings-migrated-reported; fi
# no backup file, no leftover temp copy
if compgen -G "$CLAUDE_CONFIG_DIR/settings.json.*" >/dev/null; then bad settings-migration-leaves-no-extra-files; else pass settings-migration-leaves-no-extra-files; fi
# the repo file itself is neither replaced nor modified
if { test -f "$REPO_SETTINGS" && test ! -L "$REPO_SETTINGS" && [ "$(sha256sum "$REPO_SETTINGS" | cut -d' ' -f1)" = "$REPO_SETTINGS_SUM" ]; }; then pass settings-repo-file-untouched; else bad settings-repo-file-untouched; fi
# CLAUDE.md keeps its backup_migrate_link symlink behaviour
if test -L "$CLAUDE_CONFIG_DIR/CLAUDE.md"; then pass settings-claude-md-still-symlinked; else bad settings-claude-md-still-symlinked; fi
# A second run sees a real file: reported OK, content unchanged, no CONFLICT
run_settings_deploy "$T/log_settings_link2"
if grep -q "OK       $CLAUDE_CONFIG_DIR/settings.json" "$T/log_settings_link2" && ! grep -q 'CONFLICT' "$T/log_settings_link2"; then pass settings-migration-idempotent; else bad settings-migration-idempotent; fi

# Case 2: a real file is left untouched (content and not replaced).
export CLAUDE_CONFIG_DIR="$T/claude-settings-real"
mkdir -p "$CLAUDE_CONFIG_DIR"
printf '{"hand":"written"}\n' > "$CLAUDE_CONFIG_DIR/settings.json"
run_settings_deploy "$T/log_settings_real"
if { test ! -L "$CLAUDE_CONFIG_DIR/settings.json" && [ "$(cat "$CLAUDE_CONFIG_DIR/settings.json")" = '{"hand":"written"}' ]; }; then pass settings-real-file-untouched; else bad settings-real-file-untouched; fi
if grep -q "OK       $CLAUDE_CONFIG_DIR/settings.json" "$T/log_settings_real"; then pass settings-real-file-reported-ok; else bad settings-real-file-reported-ok; fi
if compgen -G "$CLAUDE_CONFIG_DIR/settings.json.*" >/dev/null; then bad settings-real-file-no-backup; else pass settings-real-file-no-backup; fi

# Case 3: missing -> nothing is created and nothing is reported about it.
export CLAUDE_CONFIG_DIR="$T/claude-settings-missing"
run_settings_deploy "$T/log_settings_missing"
if { test ! -e "$CLAUDE_CONFIG_DIR/settings.json" && test ! -L "$CLAUDE_CONFIG_DIR/settings.json"; }; then pass settings-missing-stays-missing; else bad settings-missing-stays-missing; fi
if grep -q "$CLAUDE_CONFIG_DIR/settings.json" "$T/log_settings_missing"; then bad settings-missing-not-reported; else pass settings-missing-not-reported; fi
if grep -qE '^  (MIGRATED|CONFLICT|OK) .*settings\.json' "$T/log_settings_missing"; then bad settings-missing-no-status-line; else pass settings-missing-no-status-line; fi

# Extra: a symlink pointing somewhere other than any repo settings.json is not ours to
# replace; it is reported as CONFLICT and left as is.
export CLAUDE_CONFIG_DIR="$T/claude-settings-foreign"
mkdir -p "$CLAUDE_CONFIG_DIR"
printf '{"foreign":true}\n' > "$T/foreign-settings.json"
ln -s "$T/foreign-settings.json" "$CLAUDE_CONFIG_DIR/settings.json"
run_settings_deploy "$T/log_settings_foreign"
if { test -L "$CLAUDE_CONFIG_DIR/settings.json" && [ "$(readlink "$CLAUDE_CONFIG_DIR/settings.json")" = "$T/foreign-settings.json" ]; }; then pass settings-foreign-symlink-untouched; else bad settings-foreign-symlink-untouched; fi
if grep -q "CONFLICT $CLAUDE_CONFIG_DIR/settings.json" "$T/log_settings_foreign"; then pass settings-foreign-symlink-reported; else bad settings-foreign-symlink-reported; fi
# The CONFLICT message says clauth will replace the link at runtime.
if grep -q 'clauth will replace this symlink at runtime' "$T/log_settings_foreign"; then pass settings-foreign-conflict-explains; else bad settings-foreign-conflict-explains; fi

# A symlink to a DIFFERENT copy of this repo (another clone / git worktree)
# is also migrated, to a copy of THIS repo's file - never of the other one.
export CLAUDE_CONFIG_DIR="$T/claude-settings-otherclone"
mkdir -p "$CLAUDE_CONFIG_DIR" "$T/other clone/platforms/claude"
printf '{"other":"clone"}\n' > "$T/other clone/platforms/claude/settings.json"
ln -s "$T/other clone/platforms/claude/settings.json" "$CLAUDE_CONFIG_DIR/settings.json"
run_settings_deploy "$T/log_settings_otherclone"
if { test -f "$CLAUDE_CONFIG_DIR/settings.json" && test ! -L "$CLAUDE_CONFIG_DIR/settings.json" && [ "$(sha256sum "$CLAUDE_CONFIG_DIR/settings.json" | cut -d' ' -f1)" = "$REPO_SETTINGS_SUM" ]; }; then pass settings-otherclone-symlink-migrated-to-this-repo; else bad settings-otherclone-symlink-migrated-to-this-repo; fi
if [ "$(cat "$T/other clone/platforms/claude/settings.json")" = '{"other":"clone"}' ]; then pass settings-otherclone-file-untouched; else bad settings-otherclone-file-untouched; fi
if grep -q "MIGRATED $CLAUDE_CONFIG_DIR/settings.json" "$T/log_settings_otherclone"; then pass settings-otherclone-reported; else bad settings-otherclone-reported; fi

# A relative symlink target (resolving to a repo copy) is migrated too.
export CLAUDE_CONFIG_DIR="$T/claude-settings-relative"
mkdir -p "$CLAUDE_CONFIG_DIR"
ln -s "../other clone/platforms/claude/settings.json" "$CLAUDE_CONFIG_DIR/settings.json"
run_settings_deploy "$T/log_settings_relative"
if { test -f "$CLAUDE_CONFIG_DIR/settings.json" && test ! -L "$CLAUDE_CONFIG_DIR/settings.json" && [ "$(sha256sum "$CLAUDE_CONFIG_DIR/settings.json" | cut -d' ' -f1)" = "$REPO_SETTINGS_SUM" ]; }; then pass settings-relative-symlink-migrated; else bad settings-relative-symlink-migrated; fi


# ---- Antigravity CLI ----
# Stub `agy` before any --antigravity run: once register_codegraph_mcp_antigravity
# exists, an unstubbed run would reach the real agy on this machine and mutate
# the developer's live MCP config. AGY_MCP_HAS_CODEGRAPH switches the two
# branches of that function; the log lets later scenarios assert on calls.
cat > "$STUB_BIN/agy" <<'STUB'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${AGY_STUB_LOG:?}"
if [ "${1:-}" = "mcp" ] && [ "${2:-}" = "list" ]; then
  if [ "${AGY_MCP_HAS_CODEGRAPH:-0}" = "1" ]; then
    printf 'NAME        TYPE   STATUS   COMMAND/URL\n'
    printf 'codegraph   stdio  enabled  codegraph serve --mcp\n'
  else
    printf 'No MCP servers configured.\n'
  fi
fi
exit 0
STUB
chmod +x "$STUB_BIN/agy"

# Every --antigravity invocation in this file goes through this helper, which
# appends whatever install.sh flags the caller passes after the log path, so
# none of them can ever escape to the real agy binary regardless of which
# flags a given scenario needs. (The external-skills section further down
# deploys Antigravity through --all instead; it runs under its own closed
# PATH, which holds this same agy stub.)
: > "$AGY_STUB_LOG"
run_antigravity() {
  local log="$1"
  shift
  # shellcheck disable=SC2031  # PATH is deliberately modified only inside this subshell; reading the outer PATH is intended
  ( export PATH="$STUB_BIN:$PATH" AGY_STUB_LOG; "$REPO/install.sh" --antigravity "$@" > "$log" 2>&1 )
}

# Synthetic fixture for generate_command_skills' duplicate-skill SKIP branch:
# stage a pre-existing symlink for commands/solution-survey.md to simulate
# the destination already being occupied by a same-named skill symlink.
mkdir -p "$T/synthetic-skill" "$T/gemini/config/skills"
ln -s "$T/synthetic-skill" "$T/gemini/config/skills/solution-survey"

run_antigravity "$T/log_ag1" --no-external

# repo skills are symlinked into agy's global skills dir
if test -L "$T/gemini/config/skills/deep-thinking"; then pass ag-skills-symlink; else bad ag-skills-symlink; fi

# commands become generated skills, with nested paths flattened
if test -f "$T/gemini/config/skills/vf-trello-board-sprint-review/SKILL.md"; then pass ag-cmd-skill; else bad ag-cmd-skill; fi
if sed -n '2p' "$T/gemini/config/skills/vf-trello-board-sprint-review/SKILL.md" | grep -q 'GENERATED by install.sh'; then pass ag-cmd-skill-banner; else bad ag-cmd-skill-banner; fi
if grep -qx 'name: vf-trello-board-sprint-review' "$T/gemini/config/skills/vf-trello-board-sprint-review/SKILL.md"; then pass ag-cmd-skill-name; else bad ag-cmd-skill-name; fi

# generate_command_skills' SKIP branch: commands/solution-survey.md
# collides with the pre-existing symlink staged above, exercising Guard 1
# (destination is already a symlink) without mutating the repo.
if grep -qE 'SKIP.*solution-survey' "$T/log_ag1"; then pass ag-cmd-skill-skip-duplicate; else bad ag-cmd-skill-skip-duplicate; fi

# GEMINI.md carries CLAUDE.md + every rule, in full
if test -f "$T/gemini/GEMINI.md"; then pass ag-gemini-md; else bad ag-gemini-md; fi
if grep -q 'Think Before Coding' "$T/gemini/GEMINI.md"; then pass ag-gemini-claude; else bad ag-gemini-claude; fi
if grep -q 'Routing Table' "$T/gemini/GEMINI.md"; then pass ag-gemini-rules; else bad ag-gemini-rules; fi
if grep -q 'ripgrep' "$T/gemini/GEMINI.md"; then pass ag-gemini-search-rule; else bad ag-gemini-search-rule; fi

# subagents are generated in Antigravity's own frontmatter dialect
if test -f "$T/gemini/config/agents/docker-expert.md"; then pass ag-agent-file; else bad ag-agent-file; fi
if sed -n '2p' "$T/gemini/config/agents/docker-expert.md" | grep -q 'GENERATED by install.sh'; then pass ag-agent-banner; else bad ag-agent-banner; fi
if grep -qx 'subagent: true' "$T/gemini/config/agents/docker-expert.md"; then pass ag-agent-subagent; else bad ag-agent-subagent; fi
if grep -q '^tools:' "$T/gemini/config/agents/docker-expert.md"; then bad ag-agent-no-tools; else pass ag-agent-no-tools; fi

# idempotent second run
run_antigravity "$T/log_ag2" --no-external
if grep -q 'CONFLICT' "$T/log_ag2"; then bad ag-idempotent; else pass ag-idempotent; fi

# prune removes an orphaned generated command-skill, and only that
mkdir -p "$T/gemini/config/skills/gone-cmd"
printf -- '---\n# GENERATED by install.sh from commands/*.md - do not edit.\nname: gone-cmd\ndescription: "x"\n---\nbody\n' > "$T/gemini/config/skills/gone-cmd/SKILL.md"
run_antigravity "$T/log_ag3" --no-external
if test ! -d "$T/gemini/config/skills/gone-cmd"; then pass ag-cmd-prune; else bad ag-cmd-prune; fi
if test -L "$T/gemini/config/skills/deep-thinking"; then pass ag-prune-spares-symlinks; else bad ag-prune-spares-symlinks; fi

# prune does NOT remove a hand-authored skill dir (no banner)
mkdir -p "$T/gemini/config/skills/handmade"
printf -- '---\nname: handmade\ndescription: "x"\n---\nbody\n' > "$T/gemini/config/skills/handmade/SKILL.md"
run_antigravity "$T/log_ag4" --no-external
if test -f "$T/gemini/config/skills/handmade/SKILL.md"; then pass ag-keep-handmade; else bad ag-keep-handmade; fi

# Generate step does NOT overwrite a hand-authored command-skill that
# collides with a repo command's flattened name (mirrors the Codex
# keep-handmade-collision test above; vf-trello-board-sprint-review has no
# same-named repo skill, so this exercises the generic hand-authored guard
# rather than the repo-skill-duplicate SKIP path).
printf -- '---\nname: my-handwritten\ndescription: "x"\n---\nbody\n' > "$T/gemini/config/skills/vf-trello-board-sprint-review/SKILL.md"
run_antigravity "$T/log_ag5" --no-external
if grep -q 'my-handwritten' "$T/gemini/config/skills/vf-trello-board-sprint-review/SKILL.md"; then pass ag-keep-handmade-collision; else bad ag-keep-handmade-collision; fi
if head -3 "$T/gemini/config/skills/vf-trello-board-sprint-review/SKILL.md" | grep -q 'GENERATED by install.sh'; then bad ag-keep-handmade-collision-banner; else pass ag-keep-handmade-collision-banner; fi

# GEMINI.md overwrite guard: a hand-authored file with no banner must be left
# alone. Unlike Codex/opencode's AGENTS.md (repo-only paths), GEMINI.md is
# also the path Antigravity's own Customizations panel writes to when a user
# clicks "+ Global", so real user content can already be sitting there before
# install.sh ever runs. Uses a fresh GEMINI_HOME so the pre-seeded content
# here can't collide with the generated GEMINI.md already produced above.
GEMINI_CONFLICT_HOME="$T/gemini-conflict"
mkdir -p "$GEMINI_CONFLICT_HOME"
printf 'my hand-authored global rules\n' > "$GEMINI_CONFLICT_HOME/GEMINI.md"
export GEMINI_HOME="$GEMINI_CONFLICT_HOME"
run_antigravity "$T/log_ag_gemini_conflict" --no-external
if grep -qxF 'my hand-authored global rules' "$GEMINI_CONFLICT_HOME/GEMINI.md"; then pass ag-gemini-md-conflict-preserved; else bad ag-gemini-md-conflict-preserved; fi
if grep -qF "CONFLICT ${GEMINI_CONFLICT_HOME}/GEMINI.md" "$T/log_ag_gemini_conflict"; then pass ag-gemini-md-conflict-logged; else bad ag-gemini-md-conflict-logged; fi
export GEMINI_HOME="$T/gemini"

# ---- codegraph MCP registration (Antigravity): real behavior, not string match ----
# Scenario A: codegraph absent -> install.sh must register it.
export GEMINI_HOME="$T/gemini-mcp-notreg"
AGY_STUB_LOG="$T/agy-stub-notreg.log"
: > "$AGY_STUB_LOG"
export AGY_MCP_HAS_CODEGRAPH=0
run_antigravity "$T/log_ag_mcp1" --no-external
unset AGY_MCP_HAS_CODEGRAPH
if grep -qxF 'mcp add codegraph -- codegraph serve --mcp' "$AGY_STUB_LOG"; then pass ag-mcp-registers-when-absent; else bad ag-mcp-registers-when-absent; fi

# Scenario B: codegraph already listed -> install.sh must NOT call `agy mcp add`.
export GEMINI_HOME="$T/gemini-mcp-reg"
AGY_STUB_LOG="$T/agy-stub-reg.log"
: > "$AGY_STUB_LOG"
export AGY_MCP_HAS_CODEGRAPH=1
run_antigravity "$T/log_ag_mcp2" --no-external
unset AGY_MCP_HAS_CODEGRAPH
if grep -q '^mcp add' "$AGY_STUB_LOG"; then bad ag-mcp-skips-when-registered; else pass ag-mcp-skips-when-registered; fi

# ---- external skills: install.sh hands them to sync-external-skills.sh ----
# These scenarios omit --no-external, so install.sh reaches the sync call,
# install_openspec (npm) and Codex's install_superpowers (codex). Safety
# layers, on top of the sync stub exported at the top of this file:
#   - run_ext / run_ext_tty refuse to run install.sh unless
#     SYNC_EXTERNAL_SKILLS still points at that stub.
#   - HOME is a directory under $T.
#   - PATH is closed: only test-owned dirs, nothing from the real PATH, so no
#     name can resolve to a real binary. EXT_BIN holds an npx guard (must
#     never be called; it logs UNEXPECTED and exits 1) and npm and codex
#     stubs that log their calls; STUB_BIN holds the claude and agy stubs
#     from above; PASS_BIN links the harmless real tools install.sh needs.
#     A name missing from these dirs cannot escape: it fails as "command not
#     found" or is skipped with install.sh's "... not found" warning, and
#     ext_guard fails the scenario on any "not found" in its log.
EXT="$T/ext"
EXT_BIN="$EXT/stub-bin"
PASS_BIN="$EXT/pass-bin"
mkdir -p "$EXT_BIN" "$PASS_BIN" "$EXT/home"
export NPX_GUARD_LOG="$EXT/npx-guard.log"
export NPM_STUB_LOG="$EXT/npm-stub.log"
export CODEX_STUB_LOG="$EXT/codex-stub.log"
# openspec stub: argv in OPENSPEC_STUB_LOG, its cwd and stdin target in
# OPENSPEC_STUB_ENV_LOG; OPENSPEC_STUB_EXIT sets its exit code (default 0).
# It lives where install.sh looks for the copy it just installed
# ($HOME/.local/bin, HOME=$EXT/home), not on PATH.
export OPENSPEC_STUB_LOG="$EXT/openspec-stub.log"
export OPENSPEC_STUB_ENV_LOG="$EXT/openspec-stub-env.log"
export TMPDIR="$EXT/tmp"
OPENSPEC_STUB="$EXT/home/.local/bin/openspec"
cat > "$EXT_BIN/npx" <<'STUB'
#!/usr/bin/env bash
printf 'UNEXPECTED %s\n' "$*" >> "${NPX_GUARD_LOG:?}"
exit 1
STUB
cat > "$EXT_BIN/npm" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${NPM_STUB_LOG:?}"
exit "${NPM_STUB_EXIT:-0}"
STUB
mkdir -p "$(dirname "$OPENSPEC_STUB")"
cat > "$OPENSPEC_STUB" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${OPENSPEC_STUB_LOG:?}"
printf 'cwd=%s stdin=%s\n' "$PWD" "$(readlink /proc/self/fd/0)" >> "${OPENSPEC_STUB_ENV_LOG:?}"
# imitate init's side effect in the working directory
mkdir -p openspec/changes
printf 'stub output line\n'
exit "${OPENSPEC_STUB_EXIT:-0}"
STUB
cat > "$EXT_BIN/codex" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${CODEX_STUB_LOG:?}"
exit 0
STUB
chmod +x "$EXT_BIN/npx" "$EXT_BIN/npm" "$EXT_BIN/codex" "$OPENSPEC_STUB"
for tool in bash env dirname basename mkdir ln cp mv rm find sort cat head grep wc readlink date python3 mktemp tail sed; do
  ln -s "$(command -v "$tool")" "$PASS_BIN/$tool"
done
EXT_PATH="$EXT_BIN:$STUB_BIN:$PASS_BIN"
SCRIPT_CMD="$(command -v script)"
export CLAUDE_CONFIG_DIR="$EXT/claude" CODEX_HOME="$EXT/codex" AGENTS_HOME="$EXT/agents"
export OPENCODE_CONFIG_DIR="$EXT/opencode" GEMINI_HOME="$EXT/gemini"

# ext_prep <scenario> <log>: empty every stub log and the scenario log;
# returns 1 (scenario marked failed, install.sh must not run) when
# SYNC_EXTERNAL_SKILLS is not the stub.
ext_prep() {
  : > "$SYNC_STUB_LOG"; : > "$NPX_GUARD_LOG"; : > "$NPM_STUB_LOG"; : > "$CODEX_STUB_LOG"; : > "$2"
  : > "$OPENSPEC_STUB_LOG"; : > "$OPENSPEC_STUB_ENV_LOG"
  rm -rf "${TMPDIR:?}"; mkdir -p "$TMPDIR"
  [ "$SYNC_EXTERNAL_SKILLS" = "$T/sync-stub" ] && return 0
  bad "$1-sync-stub-guard"
  return 1
}

# run_ext <scenario> <log> <install.sh args...>: one run, stdin /dev/null.
# run_ext_tty <scenario> <log> <typed input> <install.sh args...>: one run
# inside a pseudo terminal from script(1), the input typed into it.
# Both set RC (255 when the run was refused).
RC=0
run_ext() {
  local name="$1" log="$2"
  shift 2
  RC=255
  ext_prep "$name" "$log" || return 0
  RC=0
  HOME="$EXT/home" PATH="$EXT_PATH" TMPDIR="${RUN_TMPDIR:-$TMPDIR}" CLAUDE_STUB_LOG="$EXT/claude-stub.log" \
    "$REPO/install.sh" "$@" > "$log" 2>&1 < /dev/null || RC=$?
}
run_ext_tty() {
  local name="$1" log="$2" input="$3" cmd
  shift 3
  RC=255
  ext_prep "$name" "$log" || return 0
  printf -v cmd '%q ' "$REPO/install.sh" "$@"
  RC=0
  printf '%s' "$input" \
    | HOME="$EXT/home" PATH="$EXT_PATH" CLAUDE_STUB_LOG="$EXT/claude-stub.log" SHELL="$PASS_BIN/bash" \
      "$SCRIPT_CMD" -qec "$cmd" /dev/null > "$log" 2>&1 || RC=$?
}

# ext_guard <scenario> <log>: the npx guard was never called, and nothing in
# the run fell outside the closed PATH.
ext_guard() {
  if [ ! -s "$NPX_GUARD_LOG" ]; then pass "$1-npx-guard-not-called"; else bad "$1-npx-guard-not-called"; fi
  if grep -q 'not found' "$2"; then bad "$1-closed-path-complete"; else pass "$1-closed-path-complete"; fi
}

# graphiti server, docker missing but its key file present: the hint is
# printed instead of a compose call. The PATH is closed like EXT_PATH but
# without STUB_BIN's docker stub: EXT_BIN, PASS_BIN and a directory that
# holds only the claude stub.
mkdir -p "$T/claude-only-bin"
ln -s "$STUB_BIN/claude" "$T/claude-only-bin/claude"
NODOCKER_PATH="$EXT_BIN:$PASS_BIN:$T/claude-only-bin"
export CLAUDE_CONFIG_DIR="$EXT/claude-nodocker"
mkdir -p "$EXT/home/.config/graphiti"
printf 'ANTHROPIC_API_KEY=x\nOPENAI_API_KEY=y\n' > "$EXT/home/.config/graphiti/.env"
# Shadow guard (gating): no docker may resolve under this PATH, and claude
# must resolve to the stub; otherwise the run is skipped and the case fails.
if ext_prep graphiti-no-docker "$EXT/log_nodocker" \
  && { [ -z "$(PATH="$NODOCKER_PATH" command -v docker 2>/dev/null || true)" ] \
    && [ "$(PATH="$NODOCKER_PATH" command -v claude 2>/dev/null || true)" = "$T/claude-only-bin/claude" ]; }; then
  HOME="$EXT/home" PATH="$NODOCKER_PATH" CLAUDE_STUB_LOG="$EXT/claude-stub.log" \
    "$REPO/install.sh" --claude --no-external > "$EXT/log_nodocker" 2>&1 < /dev/null || printf 'install.sh exited non-zero\n' >> "$EXT/log_nodocker"
  if grep -qF 'NOTE     graphiti server not started' "$EXT/log_nodocker" && ! grep -qF 'install.sh exited non-zero' "$EXT/log_nodocker"; then pass graphiti-no-docker-prints-hint; else bad graphiti-no-docker-prints-hint; fi
  ext_guard graphiti-no-docker "$EXT/log_nodocker"
else
  bad graphiti-no-docker-guard
fi
rm -f "$EXT/home/.config/graphiti/.env"
export CLAUDE_CONFIG_DIR="$EXT/claude"

# Platform flags are passed to sync unchanged; success leads on to Summary.
run_ext flags "$EXT/log_flags" --claude --codex
if [ "$(cat "$SYNC_STUB_LOG")" = '--claude --codex' ]; then pass sync-gets-platform-flags; else bad sync-gets-platform-flags; fi
if [ "$RC" -eq 0 ] && grep -qF '=== Summary ===' "$EXT/log_flags"; then pass sync-success-reaches-summary; else bad sync-success-reaches-summary; fi
# Positive controls for the --no-external scenario below: without that flag,
# openspec (npm) and Codex superpowers (codex) do run under these stubs.
if [ -s "$NPM_STUB_LOG" ]; then pass ext-runs-openspec; else bad ext-runs-openspec; fi
if [ -s "$OPENSPEC_STUB_LOG" ]; then pass ext-runs-openspec-init; else bad ext-runs-openspec-init; fi
if grep -qxF 'plugin marketplace upgrade' "$CODEX_STUB_LOG"; then pass ext-runs-codex-superpowers; else bad ext-runs-codex-superpowers; fi
ext_guard flags "$EXT/log_flags"

# --all expands to the four platform flags; --no-confirm is passed through.
run_ext all "$EXT/log_all" --all --no-confirm
if [ "$(cat "$SYNC_STUB_LOG")" = '--claude --codex --opencode --antigravity --no-confirm' ]; then pass sync-gets-all-and-no-confirm; else bad sync-gets-all-and-no-confirm; fi
ext_guard all "$EXT/log_all"

# Interactive mode has no platform flag in "$@": the sync flags must be
# rebuilt from the answers (only Claude Code selected here).
run_ext_tty interactive "$EXT/log_tty" $'y\nn\nn\nn\n'
if [ "$(cat "$SYNC_STUB_LOG")" = '--claude' ]; then pass sync-gets-interactive-flags; else bad sync-gets-interactive-flags; fi
ext_guard interactive "$EXT/log_tty"

# --no-external skips sync, openspec and Codex superpowers.
run_ext noext "$EXT/log_noext" --claude --codex --no-external
if [ ! -s "$SYNC_STUB_LOG" ]; then pass no-external-skips-sync; else bad no-external-skips-sync; fi
if [ ! -s "$NPM_STUB_LOG" ]; then pass no-external-skips-openspec; else bad no-external-skips-openspec; fi
if [ ! -s "$OPENSPEC_STUB_LOG" ]; then pass no-external-skips-openspec-init; else bad no-external-skips-openspec-init; fi
if grep -qF 'plugin marketplace upgrade' "$CODEX_STUB_LOG"; then bad no-external-skips-codex-superpowers; else pass no-external-skips-codex-superpowers; fi
ext_guard noext "$EXT/log_noext"

# A failed sync stops install.sh at once: exit 1, a hint naming both ways
# out, no Summary, no openspec.
export SYNC_STUB_EXIT=1
run_ext syncfail "$EXT/log_syncfail" --claude --codex
unset SYNC_STUB_EXIT
if [ "$RC" -eq 1 ]; then pass sync-fail-exits-1; else bad sync-fail-exits-1; fi
if grep -qF './sync-external-skills.sh --claude --codex' "$EXT/log_syncfail"; then pass sync-fail-hint-rerun; else bad sync-fail-hint-rerun; fi
if grep -qF -e '--no-external' "$EXT/log_syncfail"; then pass sync-fail-hint-no-external; else bad sync-fail-hint-no-external; fi
if grep -qF '=== Summary ===' "$EXT/log_syncfail"; then bad sync-fail-no-summary; else pass sync-fail-no-summary; fi
if [ ! -s "$NPM_STUB_LOG" ]; then pass sync-fail-skips-openspec; else bad sync-fail-skips-openspec; fi
if [ ! -s "$OPENSPEC_STUB_LOG" ]; then pass sync-fail-skips-openspec-init; else bad sync-fail-skips-openspec-init; fi
ext_guard syncfail "$EXT/log_syncfail"

# Sync output is not counted: on two fresh Claude dirs, the run with sync
# (whose stub prints INSTALLED/CREATED lines) differs from the --no-external
# run only by install_openspec's two created (npm stub and openspec stub exit 0:
# one for the CLI install, one for the global skills).
summary_value() { sed -n "s/^  $1: *//p" "$2"; } # $1 = created|skipped, $2 = log
export CLAUDE_CONFIG_DIR="$EXT/claude-count-noext"
run_ext count-noext "$EXT/log_count_noext" --claude --no-external
ext_guard count-noext "$EXT/log_count_noext"
export CLAUDE_CONFIG_DIR="$EXT/claude-count-ext"
run_ext count-ext "$EXT/log_count_ext" --claude
ext_guard count-ext "$EXT/log_count_ext"
if grep -qF 'INSTALLED fake-skill' "$EXT/log_count_ext"; then pass count-sync-output-present; else bad count-sync-output-present; fi
created_noext="$(summary_value created "$EXT/log_count_noext")"
created_ext="$(summary_value created "$EXT/log_count_ext")"
skipped_noext="$(summary_value skipped "$EXT/log_count_noext")"
skipped_ext="$(summary_value skipped "$EXT/log_count_ext")"
if [ -n "$created_noext" ] && [ -n "$created_ext" ] && [ "$created_ext" -eq $(( created_noext + 2 )) ]; then pass sync-not-counted-created; else bad sync-not-counted-created; fi
if [ -n "$skipped_noext" ] && [ "$skipped_ext" = "$skipped_noext" ]; then pass sync-not-counted-skipped; else bad sync-not-counted-skipped; fi
export CLAUDE_CONFIG_DIR="$EXT/claude"

# ---- openspec global skills: `openspec init` after the CLI install ----
# The stub records argv, cwd and stdin; TMPDIR is $EXT/tmp, so a leftover
# throwaway directory shows up as a non-empty $EXT/tmp.
# Platform flags map to openspec tool ids (antigravity -> antigravity-cli).
run_ext osinit-all "$EXT/log_osinit_all" --all --no-confirm
if [ "$(cat "$OPENSPEC_STUB_LOG")" = 'init --tools claude,codex,opencode,antigravity-cli --scope global --no-animation' ]; then pass openspec-init-argv-all; else bad openspec-init-argv-all; fi
if [ "$(grep -c . "$OPENSPEC_STUB_LOG")" -eq 1 ]; then pass openspec-init-runs-once; else bad openspec-init-runs-once; fi
if grep -qF 'INSTALLED openspec global skills (tools: claude,codex,opencode,antigravity-cli)' "$EXT/log_osinit_all"; then pass openspec-init-reports-installed; else bad openspec-init-reports-installed; fi
# cwd is a throwaway directory under TMPDIR (never HOME), stdin is /dev/null.
if grep -qE "^cwd=$TMPDIR/[^/]+/project stdin=/dev/null\$" "$OPENSPEC_STUB_ENV_LOG"; then pass openspec-init-cwd-and-stdin; else bad openspec-init-cwd-and-stdin; fi
if [ -z "$(ls -A "$TMPDIR")" ]; then pass openspec-init-tmpdir-removed; else bad openspec-init-tmpdir-removed; fi
if [ ! -e "$EXT/home/openspec" ]; then pass openspec-init-not-in-home; else bad openspec-init-not-in-home; fi
ext_guard osinit-all "$EXT/log_osinit_all"

# Only the selected platforms are passed.
run_ext osinit-two "$EXT/log_osinit_two" --claude --codex
if [ "$(cat "$OPENSPEC_STUB_LOG")" = 'init --tools claude,codex --scope global --no-animation' ]; then pass openspec-init-argv-selected; else bad openspec-init-argv-selected; fi
run_ext osinit-ag "$EXT/log_osinit_ag" --antigravity
if [ "$(cat "$OPENSPEC_STUB_LOG")" = 'init --tools antigravity-cli --scope global --no-animation' ]; then pass openspec-init-argv-antigravity; else bad openspec-init-argv-antigravity; fi

# CLI install fails (npm exits 1): no init, WARNING, install.sh carries on.
export NPM_STUB_EXIT=1
run_ext osinit-npmfail "$EXT/log_osinit_npmfail" --claude
unset NPM_STUB_EXIT
if [ ! -s "$OPENSPEC_STUB_LOG" ]; then pass openspec-init-skipped-on-npm-fail; else bad openspec-init-skipped-on-npm-fail; fi
if [ "$RC" -eq 0 ] && grep -qF '=== Summary ===' "$EXT/log_osinit_npmfail"; then pass openspec-npm-fail-reaches-summary; else bad openspec-npm-fail-reaches-summary; fi
ext_guard osinit-npmfail "$EXT/log_osinit_npmfail"

# init fails (e.g. no network): WARNING with the tool output, counted as
# skipped (one more than the passing run, which has the same CLI install),
# created one lower, exit 0, Summary reached, throwaway directory removed.
run_ext osinit-ok "$EXT/log_osinit_ok" --claude
export OPENSPEC_STUB_EXIT=1
run_ext osinit-fail "$EXT/log_osinit_fail" --claude
unset OPENSPEC_STUB_EXIT
if [ "$RC" -eq 0 ] && grep -qF '=== Summary ===' "$EXT/log_osinit_fail"; then pass openspec-init-fail-continues; else bad openspec-init-fail-continues; fi
if grep -qF 'WARNING  openspec init failed (exit 1)' "$EXT/log_osinit_fail" && grep -qF 'stub output line' "$EXT/log_osinit_fail"; then pass openspec-init-fail-warns; else bad openspec-init-fail-warns; fi
if grep -qF 'INSTALLED openspec global skills' "$EXT/log_osinit_fail"; then bad openspec-init-fail-no-installed-line; else pass openspec-init-fail-no-installed-line; fi
if [ "$(summary_value skipped "$EXT/log_osinit_fail")" -eq $(( $(summary_value skipped "$EXT/log_osinit_ok") + 1 )) ]; then pass openspec-init-fail-counts-skipped; else bad openspec-init-fail-counts-skipped; fi
if [ "$(summary_value created "$EXT/log_osinit_fail")" -eq $(( $(summary_value created "$EXT/log_osinit_ok") - 1 )) ]; then pass openspec-init-fail-not-counted-created; else bad openspec-init-fail-not-counted-created; fi
if [ -z "$(ls -A "$TMPDIR")" ]; then pass openspec-init-fail-tmpdir-removed; else bad openspec-init-fail-tmpdir-removed; fi
ext_guard osinit-fail "$EXT/log_osinit_fail"

# No temporary directory (TMPDIR points at a missing path, so mktemp fails):
# install.sh must not abort; WARNING, skipped one higher than the passing run,
# init never runs, exit 0, Summary reached.
RUN_TMPDIR="$EXT/no-such-tmp" run_ext osinit-notmp "$EXT/log_osinit_notmp" --claude
if [ "$RC" -eq 0 ] && grep -qF '=== Summary ===' "$EXT/log_osinit_notmp"; then pass openspec-notmp-continues; else bad openspec-notmp-continues; fi
if grep -qF 'WARNING  could not create a temporary directory' "$EXT/log_osinit_notmp"; then pass openspec-notmp-warns; else bad openspec-notmp-warns; fi
if [ ! -s "$OPENSPEC_STUB_LOG" ]; then pass openspec-notmp-no-init; else bad openspec-notmp-no-init; fi
if [ "$(summary_value skipped "$EXT/log_osinit_notmp")" -eq $(( $(summary_value skipped "$EXT/log_osinit_ok") + 1 )) ]; then pass openspec-notmp-counts-skipped; else bad openspec-notmp-counts-skipped; fi
ext_guard osinit-notmp "$EXT/log_osinit_notmp"

# --help documents --no-confirm and keeps the test-only variable hidden.
run_ext help "$EXT/log_help" --help
if grep -qF -e '--no-confirm' "$EXT/log_help"; then pass help-mentions-no-confirm; else bad help-mentions-no-confirm; fi
if grep -qF 'SYNC_EXTERNAL_SKILLS' "$EXT/log_help"; then bad help-hides-sync-variable; else pass help-hides-sync-variable; fi
ext_guard help "$EXT/log_help"

# --all must include antigravity
if grep -qE '^\s*--all\).*want_antigravity=1' "$REPO/install.sh"; then pass ag-in-all; else bad ag-in-all; fi

# ---- INSTALL_CLI_TOOLS=0 must actually skip install-cli-tools.sh, not just avoid crashing ----
# install-cli-tools.sh's own startup message is a marker: if the bootstrap
# step never ran, that message can never appear in install.sh's captured
# output (INSTALL_CLI_TOOLS=0 is exported for this whole suite, so any prior
# log works as the sample; log_claude_reg from scenario B above is used).
if grep -qF '開始安裝 CLI 工具' "$T/log_claude_reg"; then bad install-cli-tools-actually-skipped; else pass install-cli-tools-actually-skipped; fi

# ---- regression guard: the retired --claude-personal mechanism must never
# reappear in install.sh's source. clauth's per-run CLAUDE_CONFIG_DIR mirror
# (see the CLAUDE_CONFIG_DIR warning further up in install.sh) now covers
# both reasons that mechanism used to exist - a second, isolated credentials
# dir and cross-subscription session sharing - so there is no live code path
# that should ever reintroduce these identifiers. install-cli-tools.sh has
# its own guard for the parallel ".claude-personal" directory string in the
# alias block (tests/test-cli-aliases.sh); this one is install.sh's, since a
# merge conflict or a copy-pasted fragment from an old branch could drop
# either piece back in independently of the other. ----
for identifier in '--claude-personal' CLAUDE_PERSONAL_CONFIG_DIR deploy_claude_personal; do
  # -e (not a bare pattern argument) is required here: "--claude-personal"
  # starts with "--", so grep would otherwise parse it as an unrecognized
  # option rather than the search pattern, print a usage error to stderr,
  # exit non-zero, and fall into the `|| pass` branch below for the wrong
  # reason - a false PASS that never actually searched for anything.
  if grep -qF -e "$identifier" "$REPO/install.sh"; then bad "no-${identifier#--}-left-in-install-sh"; else pass "no-${identifier#--}-left-in-install-sh"; fi
done

exit $fail
