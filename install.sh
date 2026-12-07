#!/usr/bin/env bash
# install.sh — Deploy Claude Code customisations from this repo to ~/.claude
#              via symbolic links. Safe to run repeatedly (idempotent).
#
# Target shell: bash — requires arrays, process substitution, and bash-specific
#               string ops that are not available in POSIX sh.
#
# DESTRUCTIVE OPERATIONS: six exceptions. The script never deletes or
# overwrites any existing file, directory, or symlink outright — conflicts
# are reported and skipped. The exceptions are:
#   - backup_migrate_link: renames a pre-existing real file to a
#     "<path>.pre-symlink.bak" path before replacing it with a symlink, as a
#     one-time migration. Used for CLAUDE.md and opencode.json — both are
#     repo-owned files, so there is no hand-written version that should ever
#     win over the repo's.
#   - migrate_settings_json: replaces ~/.claude/settings.json with a
#     real-file copy of the repo file, but ONLY when it is a symlink to that
#     exact repo file (left by older install.sh versions; nothing is lost,
#     the content is the repo's own). A real file or any other symlink is
#     never touched. settings.json is no longer symlink-managed: clauth owns
#     it and the repo copy is loaded via `--settings` (platforms/claude/clauth.zsh).
#   - seed_managed_file: when called with its force flag set (only from
#     --force-config), backs up a pre-existing Codex-owned real file to a
#     "<path>.pre-force-config.bak" path before overwriting it with a fresh
#     copy of the repo template.
#   - generate_command_skills' prune loop: `rm -rf` on an orphaned generated
#     command-skill directory. Double-fenced: the candidates come from
#     `find -type d` (which never matches a symlink, so a symlinked skill dir
#     is never a candidate) and are removed only when their own SKILL.md
#     still carries this converter's GENERATED banner (so a hand-authored or
#     externally-owned directory can never be a candidate either).
#   - the external-skills step (not run with --no-external): install.sh
#     itself deletes nothing here, but the sync-external-skills.sh it calls
#     can remove symlinks and skills; a skill removal goes through
#     `npx skills remove`, which deletes the skill from every agent skills
#     directory the skills CLI knows about, not only the platforms selected
#     here. That script previews and asks [y/N]
#     before changing anything unless --no-confirm is passed through. Skills
#     recorded in the lock with source Fission-AI/OpenSpec are the exception:
#     sync never removes them.
#   - the openspec step (install_openspec, not run with --no-external): its
#     `openspec init --scope global` writes the openspec-* skills into the
#     global skills directories (real files in ~/.agents/skills, symlinks in
#     ~/.claude/skills and ~/.gemini/config/skills) and rewrites any whose
#     content differs from the installed CLI version. Because the lock
#     records them, a later openspec init with a smaller profile makes
#     openspec itself remove the openspec skills it no longer needs. It runs
#     in a throwaway directory that is deleted afterwards, and has no
#     confirmation prompt or dry-run: --no-external skips it entirely.
#
# Not in that list because it only adds: register_codegraph_mcp_codex (from
# deploy_codex) runs `codex mcp add`, which appends [mcp_servers.codegraph] to an existing Codex config.toml that
# lacks it, with no backup; the rest of the file is left as is (codex-cli
# 0.173.0, verified by hand).

set -euo pipefail
IFS=$'\n\t'

# ---------------------------------------------------------------------------
# Paths — derived from the script's own location so the repo can live anywhere
# ---------------------------------------------------------------------------
REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Captured before the default below is applied, so a later check can tell
# "the user supplied this via the environment" apart from "the script fell
# back to its own default" (see the CLAUDE_CONFIG_DIR warning further down).
CLAUDE_CONFIG_DIR_FROM_ENV="${CLAUDE_CONFIG_DIR+1}"
CLAUDE_CONFIG_DIR="${CLAUDE_CONFIG_DIR:-${HOME}/.claude}"
CODEX_HOME="${CODEX_HOME:-${HOME}/.codex}"
AGENTS_HOME="${AGENTS_HOME:-${HOME}/.agents}"
OPENCODE_CONFIG_DIR="${OPENCODE_CONFIG_DIR:-${HOME}/.config/opencode}"
GEMINI_HOME="${GEMINI_HOME:-${HOME}/.gemini}"
AG_CONFIG_DIR="${GEMINI_HOME}/config"
# Test-only override (like INSTALL_CLI_TOOLS further down): the test suite
# points this at a stub so it never runs the real sync. Not in --help.
SYNC_EXTERNAL_SKILLS="${SYNC_EXTERNAL_SKILLS:-${REPO_DIR}/sync-external-skills.sh}"

# ---------------------------------------------------------------------------
# Counters
# ---------------------------------------------------------------------------
count_created=0
count_ok=0
count_skipped=0

# ---------------------------------------------------------------------------
# Helper: create one symlink, enforcing idempotency and non-destructiveness.
#   $1 = absolute path of the link to create
#   $2 = absolute path the link should point to
# ---------------------------------------------------------------------------
link_one() {
  local link_path="$1"
  local target_path="$2"

  if [ -L "$link_path" ]; then
    # Resolve the existing link destination (readlink is POSIX-safe here)
    local existing_target
    existing_target="$(readlink "$link_path")"
    if [ "$existing_target" = "$target_path" ]; then
      printf '  OK       %s\n' "$link_path"
      count_ok=$(( count_ok + 1 ))
    else
      printf '  CONFLICT %s\n           already links to: %s\n           expected:          %s — skipping\n' \
        "$link_path" "$existing_target" "$target_path"
      count_skipped=$(( count_skipped + 1 ))
    fi
  elif [ -e "$link_path" ]; then
    # A real file or directory occupies this path — never touch it
    local kind="file"
    [ -d "$link_path" ] && kind="directory"
    printf '  CONFLICT %s\n           exists as a real %s (not a symlink) — skipping\n' \
      "$link_path" "$kind"
    count_skipped=$(( count_skipped + 1 ))
  else
    ln -s "$target_path" "$link_path"
    printf '  CREATED  %s -> %s\n' "$link_path" "$target_path"
    count_created=$(( count_created + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# Mode A — whole-directory symlink
#   $1 = category name (e.g. "agents")
# ---------------------------------------------------------------------------
link_directory() {
  local category="$1"
  local repo_dir_path="${REPO_DIR}/${category}"
  local link_path="${CLAUDE_CONFIG_DIR}/${category}"

  # Only link directories that actually exist in the repo
  if [ ! -d "$repo_dir_path" ]; then
    printf '  SKIP     %s not found in repo — skipping\n' "$repo_dir_path"
    count_skipped=$(( count_skipped + 1 ))
    return
  fi

  link_one "$link_path" "$repo_dir_path"
}

# ---------------------------------------------------------------------------
# Mode B — per-item symlinks inside a mixed directory
#   $1 = category name (e.g. "skills")
# ---------------------------------------------------------------------------
link_items() {
  local category="$1"
  local repo_cat_dir="${REPO_DIR}/${category}"
  local claude_cat_dir="${CLAUDE_CONFIG_DIR}/${category}"

  if [ ! -d "$repo_cat_dir" ]; then
    printf '  SKIP     %s not found in repo — nothing to link\n' "$repo_cat_dir"
    return
  fi

  # Ensure the target category directory exists (create if absent)
  if [ ! -d "$claude_cat_dir" ]; then
    mkdir -p "$claude_cat_dir"
    printf '  MKDIR    %s\n' "$claude_cat_dir"
  fi

  # Iterate over every direct child of the repo category directory
  # Using find -maxdepth 1 with -print0 to handle any filename safely
  while IFS= read -r -d '' item_path; do
    local item_name
    item_name="$(basename "$item_path")"
    local link_path="${claude_cat_dir}/${item_name}"
    link_one "$link_path" "$item_path"
  done < <(find "$repo_cat_dir" -maxdepth 1 -mindepth 1 -print0 | sort -z)
}

# Per-item symlink from an arbitrary source dir into an arbitrary dest dir.
link_items_into() {
  local src_dir="$1" dest_dir="$2"
  [ -d "$src_dir" ] || return 0
  mkdir -p "$dest_dir"
  while IFS= read -r -d '' item_path; do
    local name
    name="$(basename "$item_path")"
    link_one "${dest_dir}/${name}" "$item_path"
  done < <(find "$src_dir" -maxdepth 1 -mindepth 1 -print0 | sort -z)
}

# Symlink every *.md under a commands dir into a flat prompts dir, flattening
# nested paths with a hyphenated prefix:
#   commands/vf/trello-board-sprint-review.md -> vf-trello-board-sprint-review.md
link_commands_flat() {
  local src_dir="$1" dest_dir="$2"
  [ -d "$src_dir" ] || return 0
  mkdir -p "$dest_dir"
  while IFS= read -r -d '' md_path; do
    local rel flat
    rel="${md_path#"$src_dir"/}"
    flat="${rel//\//-}"
    link_one "${dest_dir}/${flat}" "$md_path"
  done < <(find "$src_dir" -type f -name '*.md' -print0 | sort -z)
}

# ---------------------------------------------------------------------------
# Whole-file symlink with one-time backup migration.
#   $1 = link path (where the symlink should live)
#   $2 = repo source the link points to
# If the link path is already the correct symlink, defer to link_one. If it is
# a real (non-symlink) file, back it up to <path>.pre-symlink.bak first, then
# replace it with the symlink and tell the user it is now symlink-managed.
# ---------------------------------------------------------------------------
backup_migrate_link() {
  local link_path="$1"
  local target_path="$2"

  if [ -L "$link_path" ]; then
    link_one "$link_path" "$target_path"
    return
  fi

  if [ -e "$link_path" ]; then
    local backup="${link_path}.pre-symlink.bak"
    [ -e "$backup" ] && backup="${backup}.$(date +%s)"
    mv "$link_path" "$backup"
    ln -s "$target_path" "$link_path"
    printf '  MIGRATED %s\n           backed up existing file to: %s\n           this file is now symlink-managed by install.sh\n' \
      "$link_path" "$backup"
    count_created=$(( count_created + 1 ))
    return
  fi

  ln -s "$target_path" "$link_path"
  printf '  CREATED  %s -> %s\n' "$link_path" "$target_path"
  count_created=$(( count_created + 1 ))
}

# ---------------------------------------------------------------------------
# settings.json is deliberately NOT symlinked any more. Reason (inferred, not
# directly reproduced): clauth appears to copy it into its per-run runtime dir
# and sync it back to ~/.claude/settings.json, replacing a symlink with a
# real file. Evidence is indirect: clauth binary strings ("settings.json
# sync", "final settings.json sync"), 8 *.pre-symlink.bak backups that began
# 2 minutes after clauth was first run on 2026-09-30, and the env {}
# fingerprint. So the user-layer file is left for clauth / Claude Code to
# own, and the repo copy is loaded at launch via `--settings` instead (see
# platforms/claude/clauth.zsh).
#   $1 = user-layer settings.json path
#   $2 = this repo's platforms/claude/settings.json
# One-time migration for devices deployed by an older install.sh:
#   - symlink whose target ends in platforms/claude/settings.json (any copy
#     of this repo: another clone or git worktree, a relative target, a
#     symlinked repo path) -> replaced by a real-file copy of THIS repo's file
#   - symlink to anywhere else -> left untouched, reported as CONFLICT
#   - real file                -> left untouched
#   - missing                  -> nothing to do (Claude Code creates it)
# ---------------------------------------------------------------------------
migrate_settings_json() {
  local settings_path="$1"
  local repo_file="$2"

  if [ -L "$settings_path" ]; then
    local existing_target
    existing_target="$(readlink "$settings_path")"
    case "$existing_target" in
    */platforms/claude/settings.json | platforms/claude/settings.json)
      # Copy to a sibling temp file, then rename over the symlink: rename
      # replaces the link itself (never writes through it into any repo file).
      local tmp_copy="${settings_path}.install-tmp.$$"
      cp -- "$repo_file" "$tmp_copy"
      mv -f -- "$tmp_copy" "$settings_path"
      printf '  MIGRATED %s\n           was a symlink to %s; replaced with a real-file copy of %s\n           this file is now owned by clauth / Claude Code, not install.sh\n' \
        "$settings_path" "$existing_target" "$repo_file"
      count_created=$(( count_created + 1 ))
      ;;
    *)
      printf '  CONFLICT %s\n           symlink to: %s (not a repo settings.json) — leaving untouched;\n           clauth will replace this symlink at runtime\n' \
        "$settings_path" "$existing_target"
      count_skipped=$(( count_skipped + 1 ))
      ;;
    esac
  elif [ -e "$settings_path" ]; then
    printf '  OK       %s\n           real file, owned by clauth / Claude Code — leaving untouched\n' \
      "$settings_path"
    count_ok=$(( count_ok + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# One-time seed of a platform-owned real file from a repo template — for
# config files that the platform itself rewrites at runtime (e.g. Codex
# writes plugin/marketplace snapshot fields and TUI state back into
# config.toml). Symlinking such a file into the repo would let the platform's
# runtime writes corrupt the version-controlled template, so this always
# leaves a real, standalone file at $link_path.
#   $1 = target path (the platform-owned real file)
#   $2 = repo template path to seed it from
#   $3 = force flag (non-empty = overwrite an existing real file)
# Semantics:
#   - missing             -> copy from template (created)
#   - existing symlink    -> one-time migration: remove the symlink, copy the
#                            template in as a real file (created)
#   - existing real file  -> left untouched unless force is set, in which
#                            case it is backed up (same backup scheme as
#                            backup_migrate_link) then overwritten
# ---------------------------------------------------------------------------
seed_managed_file() {
  local link_path="$1"
  local template_path="$2"
  local force="${3:-}"

  if [ -L "$link_path" ]; then
    rm -f "$link_path"
    cp "$template_path" "$link_path"
    printf '  MIGRATED %s\n           was a repo symlink; now seeded as a real file owned by the platform\n' "$link_path"
    count_created=$(( count_created + 1 ))
    return
  fi

  if [ -e "$link_path" ]; then
    if [ -n "$force" ]; then
      local backup="${link_path}.pre-force-config.bak"
      [ -e "$backup" ] && backup="${backup}.$(date +%s)"
      mv "$link_path" "$backup"
      cp "$template_path" "$link_path"
      printf '  REWRITTEN %s\n            backed up existing file to: %s\n            re-seeded from repo template (--force-config)\n' \
        "$link_path" "$backup"
      count_created=$(( count_created + 1 ))
    else
      printf '  OK       %s\n           already seeded and owned by the platform - not overwriting (use --force-config to re-seed)\n' "$link_path"
      count_ok=$(( count_ok + 1 ))
    fi
    return
  fi

  cp "$template_path" "$link_path"
  printf '  CREATED  %s (seeded from %s)\n' "$link_path" "$template_path"
  count_created=$(( count_created + 1 ))
}

deploy_claude() {
  printf 'Deploying to Claude Code\n  target: %s\n\n' "$CLAUDE_CONFIG_DIR"
  [ -d "$CLAUDE_CONFIG_DIR" ] || mkdir -p "$CLAUDE_CONFIG_DIR"

  for category in agents rules hooks; do
    link_directory "$category"
  done

  for category in skills commands; do
    link_items "$category"
  done

  backup_migrate_link "${CLAUDE_CONFIG_DIR}/CLAUDE.md" "${REPO_DIR}/CLAUDE.md"
  migrate_settings_json "${CLAUDE_CONFIG_DIR}/settings.json" "${REPO_DIR}/platforms/claude/settings.json"

  # superpowers for Claude Code is declared in settings.json (enabledPlugins),
  # so it installs/updates through Claude Code itself, not via the CLI here.
  register_codegraph_mcp
  register_graphiti_mcp
  start_graphiti_server
}

# ---------------------------------------------------------------------------
# codegraph MCP server (Claude Code, user scope). This cannot be deployed via
# symlink like the rest of this function: user-scope MCP servers can only be
# declared in the top-level mcpServers field of ~/.claude.json, and
# settings.json has no field for it. ~/.claude.json also stores per-project
# local state, so the whole file is unsuitable for version control — the CLI
# is the only way to register this idempotently.
# `claude mcp get <name>` is the idempotency check: exit 0 = already
# registered, exit 1 = not registered (both behaviours confirmed by hand).
# `--scope user` must be passed explicitly; `claude mcp add` defaults to
# `local` scope.
# Every claude call runs under `env -u CLAUDE_CONFIG_DIR`: with it set (under
# clauth it points at a per-session runtime-<pid> dir holding its own copy of
# ~/.claude.json), `--scope user` writes to that copy instead of
# $HOME/.claude.json. Unset, the CLI targets $HOME/.claude.json.
# ---------------------------------------------------------------------------
register_codegraph_mcp() {
  if ! command -v claude > /dev/null 2>&1; then
    printf '  WARNING  claude CLI not found - skipping codegraph MCP server registration.\n'
    return
  fi

  if env -u CLAUDE_CONFIG_DIR claude mcp get codegraph > /dev/null 2>&1; then
    printf '  OK       codegraph MCP server already registered (user scope)\n'
    count_ok=$(( count_ok + 1 ))
  elif env -u CLAUDE_CONFIG_DIR claude mcp add codegraph --scope user -- codegraph serve --mcp; then
    printf '  CREATED  codegraph MCP server registered (user scope)\n'
    count_created=$(( count_created + 1 ))
  else
    printf '  WARNING  failed to register codegraph MCP server - skipping.\n'
    count_skipped=$(( count_skipped + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# graphiti MCP server (Claude Code, user scope): the long-term memory server
# from services/graphiti/. Same registration shape as register_codegraph_mcp,
# but over streamable HTTP, because the server runs in docker
# (start_graphiti_server) rather than as a child process of Claude Code.
# The URL has no trailing slash: the server answers /mcp/ with a 307 redirect
# to /mcp. Like register_codegraph_mcp, the claude calls run under
# `env -u CLAUDE_CONFIG_DIR` so the registration lands in $HOME/.claude.json.
# ---------------------------------------------------------------------------
register_graphiti_mcp() {
  if ! command -v claude > /dev/null 2>&1; then
    printf '  WARNING  claude CLI not found - skipping graphiti MCP server registration.\n'
    return
  fi

  if env -u CLAUDE_CONFIG_DIR claude mcp get graphiti > /dev/null 2>&1; then
    printf '  OK       graphiti MCP server already registered (user scope)\n'
    count_ok=$(( count_ok + 1 ))
  elif env -u CLAUDE_CONFIG_DIR claude mcp add --transport http --scope user graphiti http://127.0.0.1:8000/mcp; then
    printf '  CREATED  graphiti MCP server registered (user scope)\n'
    count_created=$(( count_created + 1 ))
  else
    printf '  WARNING  failed to register graphiti MCP server - skipping.\n'
    count_skipped=$(( count_skipped + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# Start the graphiti server (services/graphiti/docker-compose.yml) once its
# API keys exist. The keys live outside the repo, in ~/.config/graphiti/.env,
# which the compose file reads. Without that file or without docker, only
# print how to finish the setup. `up -d` is idempotent: a running, unchanged
# container is left as is. A failure only warns, like the MCP registrations.
# ---------------------------------------------------------------------------
start_graphiti_server() {
  local env_file="${HOME}/.config/graphiti/.env"
  local compose_file="${REPO_DIR}/services/graphiti/docker-compose.yml"

  if ! command -v docker > /dev/null 2>&1 || [ ! -f "$env_file" ]; then
    printf '  NOTE     graphiti server not started (needs docker and %s).\n' "$env_file"
    printf '           To start it: mkdir -p %s && install -m 600 %s %s\n' \
      "${env_file%/*}" "${REPO_DIR}/services/graphiti/.env.example" "$env_file"
    printf '           fill in the keys, then: docker compose -f %s up -d\n' "$compose_file"
    return
  fi

  if docker compose -f "$compose_file" up -d; then
    printf '  OK       graphiti server started (docker compose up -d)\n'
    count_ok=$(( count_ok + 1 ))
  else
    printf '  WARNING  docker compose up -d failed for the graphiti server - skipping.\n'
    count_skipped=$(( count_skipped + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# codegraph MCP server (Antigravity CLI). Same shape as register_codegraph_mcp
# for Claude Code: ask the platform's own CLI rather than editing its config
# file, so the script and agy never keep two copies of the same JSON.
# `agy mcp list` prints a table (or "No MCP servers configured."), so the
# idempotency check greps for a row starting with the server name.
# The bare `--` before the command is required: without it agy parses `--mcp`
# as one of its own flags.
# ---------------------------------------------------------------------------
register_codegraph_mcp_antigravity() {
  if ! command -v agy > /dev/null 2>&1; then
    printf '  WARNING  agy CLI not found - skipping codegraph MCP server registration.\n'
    return
  fi

  # Captured via command substitution (not `agy mcp list | grep -q`) so a
  # match found early in the output can never make grep -q close its stdin
  # while agy is still writing: under this script's `set -o pipefail`, that
  # SIGPIPEs agy and its non-zero (signal) exit status becomes the pipeline's
  # overall status even though the match WAS found — sending this function
  # down the "not registered" branch and running `agy mcp add` on an
  # already-registered server. Same trap as tests/test-cli-aliases.sh's
  # assert_no_codegraph_install; current output is small enough not to
  # trigger it, but that is incidental, not structural. `|| true` guards the
  # assignment itself: agy exiting non-zero here must not abort this script
  # under `set -e` — an empty capture already reads as "not registered" below,
  # same as before.
  local mcp_list_output
  mcp_list_output="$(agy mcp list 2>/dev/null)" || true

  if grep -q '^codegraph[[:space:]]' <<< "$mcp_list_output"; then
    printf '  OK       codegraph MCP server already registered (agy)\n'
    count_ok=$(( count_ok + 1 ))
  elif agy mcp add codegraph -- codegraph serve --mcp; then
    printf '  CREATED  codegraph MCP server registered (agy)\n'
    count_created=$(( count_created + 1 ))
  else
    printf '  WARNING  failed to register codegraph MCP server with agy - skipping.\n'
    count_skipped=$(( count_skipped + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# codegraph MCP server (Codex CLI). Same shape as register_codegraph_mcp:
# ask the platform's own CLI. seed_managed_file copies
# platforms/codex/config.toml whole or not at all and never merges it into an
# existing $CODEX_HOME/config.toml, so a server declared in that template
# would miss every already-seeded install.
# Call it after seed_managed_file: `codex mcp add` creates config.toml when it
# is missing, so running it first would make the seed skip the template (and
# its superpowers declarations); running it after also restores the server
# once --force-config re-seeds.
# `codex mcp get <name>` exits 0 when registered and 1 when not (codex-cli
# 0.173.0, verified by hand).
# ---------------------------------------------------------------------------
register_codegraph_mcp_codex() {
  if ! command -v codex > /dev/null 2>&1; then
    printf '  WARNING  codex CLI not found - skipping codegraph MCP server registration.\n'
    return
  fi

  if codex mcp get codegraph > /dev/null 2>&1; then
    printf '  OK       codegraph MCP server already registered (codex)\n'
    count_ok=$(( count_ok + 1 ))
  elif codex mcp add codegraph -- codegraph serve --mcp; then
    printf '  CREATED  codegraph MCP server registered (codex)\n'
    count_created=$(( count_created + 1 ))
  else
    printf '  WARNING  failed to register codegraph MCP server with codex - skipping.\n'
    count_skipped=$(( count_skipped + 1 ))
  fi
}

GEN_BANNER_MD='<!-- GENERATED by install.sh - do not edit. Source: CLAUDE.md + rules/*.md -->'

# Concatenate CLAUDE.md then rules/*.md (alphabetical) into <out>. The 32 KiB
# truncation warning is Codex-specific (project_doc_max_bytes), so it is gated
# on the second argument being "codex".
#
# Non-destructive, like link_one: if <out> already exists as a real (non-
# symlink) file with no GENERATED banner, it is reported as a CONFLICT and
# left untouched rather than overwritten. This matters beyond Codex/opencode's
# AGENTS.md (repo-only paths): Antigravity's own Customizations panel writes
# to this same GEMINI.md path when a user clicks "+ Global", so real
# hand-authored content can already be sitting there.
generate_agents_md() {
  local out="$1"
  local platform="${2:-}"

  if [ -e "$out" ] && [ ! -L "$out" ] && ! head -1 "$out" | grep -q 'GENERATED by install.sh'; then
    printf '  CONFLICT %s\n           exists as a real file with no GENERATED banner — skipping to avoid destroying hand-authored content\n' "$out"
    count_skipped=$(( count_skipped + 1 ))
    return
  fi

  [ -L "$out" ] && rm -f "$out"

  {
    printf '%s\n\n' "$GEN_BANNER_MD"
    cat "${REPO_DIR}/CLAUDE.md"
    while IFS= read -r -d '' rule; do
      printf '\n\n---\n\n'
      cat "$rule"
    done < <(find "${REPO_DIR}/rules" -maxdepth 1 -type f -name '*.md' -print0 | sort -z)
    printf '\n'
  } > "$out"

  printf '  GENERATED %s\n' "$out"

  if [ "$platform" = "codex" ]; then
    local size
    size="$(wc -c < "$out")"
    if [ "$size" -gt 32768 ]; then
      printf '  WARNING  %s is %d bytes (> 32 KiB project_doc_max_bytes); Codex will truncate.\n' "$out" "$size"
    fi
  fi
}

# Generate one TOML per agents/*.md into ~/.codex/agents, then prune orphaned
# generated TOMLs (only files that carry our generated banner are removed).
generate_codex_subagents() {
  if ! command -v python3 > /dev/null 2>&1; then
    printf '  WARNING  python3 not found - skipping Codex subagent generation.\n'
    return
  fi

  local agents_src="${REPO_DIR}/agents"
  local agents_dst="${CODEX_HOME}/agents"
  local converter="${REPO_DIR}/scripts/md-agent-to-toml.py"
  mkdir -p "$agents_dst"

  local -A wanted=()
  while IFS= read -r -d '' md_path; do
    local base
    base="$(basename "$md_path" .md)"
    wanted["$base"]=1
    local toml_path="${agents_dst}/${base}.toml"
    if python3 "$converter" "$md_path" > "${toml_path}.tmp" 2>/dev/null; then
      if [ -e "$toml_path" ] && ! head -1 "$toml_path" | grep -q 'GENERATED by install.sh'; then
        rm -f "${toml_path}.tmp"
        printf '  WARNING  %s already exists and is hand-authored (no GENERATED banner) - skipping to avoid destroying it.\n' "$toml_path"
      else
        mv "${toml_path}.tmp" "$toml_path"
        printf '  GENERATED %s\n' "$toml_path"
      fi
    else
      rm -f "${toml_path}.tmp"
      printf '  WARNING  failed to convert %s - skipping.\n' "$md_path"
    fi
  done < <(find "$agents_src" -maxdepth 1 -type f -name '*.md' -print0 | sort -z)

  while IFS= read -r -d '' toml_path; do
    local base
    base="$(basename "$toml_path" .toml)"
    if [ -z "${wanted[$base]:-}" ] && head -1 "$toml_path" | grep -q 'GENERATED by install.sh'; then
      rm -f "$toml_path"
      printf '  PRUNED   %s (no repo source)\n' "$toml_path"
    fi
  done < <(find "$agents_dst" -maxdepth 1 -type f -name '*.toml' -print0 | sort -z)
}

# Generate one opencode agent .md per agents/*.md into
# ${OPENCODE_CONFIG_DIR}/agents, then prune orphaned generated files. The
# GENERATED banner lives on the SECOND line (inside the YAML frontmatter,
# whose '---' fence must be line 1), so banner detection scans the first few
# lines rather than only line 1. Hand-authored files without the banner are
# preserved.
generate_opencode_subagents() {
  if ! command -v python3 > /dev/null 2>&1; then
    printf '  WARNING  python3 not found - skipping opencode subagent generation.\n'
    return
  fi

  local agents_src="${REPO_DIR}/agents"
  local agents_dst="${OPENCODE_CONFIG_DIR}/agents"
  local converter="${REPO_DIR}/scripts/md-agent-to-opencode.py"
  mkdir -p "$agents_dst"

  local -A wanted=()
  while IFS= read -r -d '' md_path; do
    local base
    base="$(basename "$md_path" .md)"
    wanted["$base"]=1
    local out_path="${agents_dst}/${base}.md"
    if python3 "$converter" "$md_path" > "${out_path}.tmp" 2>/dev/null; then
      if [ -e "$out_path" ] && ! head -3 "$out_path" | grep -q 'GENERATED by install.sh'; then
        rm -f "${out_path}.tmp"
        printf '  WARNING  %s already exists and is hand-authored (no GENERATED banner) - skipping to avoid destroying it.\n' "$out_path"
      else
        mv "${out_path}.tmp" "$out_path"
        printf '  GENERATED %s\n' "$out_path"
      fi
    else
      rm -f "${out_path}.tmp"
      printf '  WARNING  failed to convert %s - skipping.\n' "$md_path"
    fi
  done < <(find "$agents_src" -maxdepth 1 -type f -name '*.md' -print0 | sort -z)

  while IFS= read -r -d '' md_path; do
    local base
    base="$(basename "$md_path" .md)"
    if [ -z "${wanted[$base]:-}" ] && head -3 "$md_path" | grep -q 'GENERATED by install.sh'; then
      rm -f "$md_path"
      printf '  PRUNED   %s (no repo source)\n' "$md_path"
    fi
  done < <(find "$agents_dst" -maxdepth 1 -type f -name '*.md' -print0 | sort -z)
}

# Generate one Antigravity skill per commands/**/*.md into
# ${AG_CONFIG_DIR}/skills, flattening nested paths with a hyphen
# (commands/vf/x.md -> vf-x), then prune orphaned generated skills.
#
# This directory holds three kinds of entry: symlinks to the repo's own
# skills/, the generated command-skills written here, and symlinks bridged in
# by sync-external-skills.sh or `openspec init`. Pruning is therefore doubly
# fenced: it only considers real directories (find -type d never matches a
# symlink), and only removes one whose SKILL.md carries this converter's own
# banner text.
generate_command_skills() {
  if ! command -v python3 > /dev/null 2>&1; then
    printf '  WARNING  python3 not found - skipping Antigravity command-skill generation.\n'
    return
  fi

  local src_dir="${REPO_DIR}/commands"
  local dst_dir="${AG_CONFIG_DIR}/skills"
  local converter="${REPO_DIR}/scripts/md-command-to-antigravity-skill.py"
  [ -d "$src_dir" ] || return 0
  mkdir -p "$dst_dir"

  local -A wanted=()
  while IFS= read -r -d '' md_path; do
    local rel flat out_dir out_path
    rel="${md_path#"$src_dir"/}"
    flat="${rel//\//-}"
    flat="${flat%.md}"
    wanted["$flat"]=1
    out_dir="${dst_dir}/${flat}"
    out_path="${out_dir}/SKILL.md"

    # Guard 1: out_dir is itself a symlink — almost always the one
    # link_items_into just made to a repo skill of the same flattened name.
    # This must run before anything looks at out_path: if the symlinked
    # target happens to carry no SKILL.md yet, `[ -e "$out_path" ]` below is
    # false, so the check used to fall through to `mkdir -p "$out_dir"` (a
    # no-op on an already-existing dir) and then write SKILL.md straight
    # through the symlink into whatever external directory it points at —
    # and prune can never clean that up (find -type d skips symlinks by
    # design). So a symlinked out_dir is always skipped here, independent of
    # what (if anything) lives at the far end.
    if [ -L "$out_dir" ]; then
      printf '  SKIP     %s duplicates the repo skill "%s" - that skill already provides its own slash command, so no separate command-skill is generated.\n' "$out_path" "$flat"
      continue
    fi

    if [ -e "$out_path" ] && ! head -3 "$out_path" | grep -q 'GENERATED by install.sh'; then
      # out_dir is a real (non-symlink) directory whose SKILL.md carries no
      # banner. Two different reasons: (1) link_one hit a CONFLICT earlier
      # and left a pre-existing real directory of the same flattened name as
      # a repo skill in place (so no symlink was ever created there, and the
      # guard above never triggered) — still benign, since that skill ships
      # its own Antigravity slash command; (2) it is genuinely hand-authored
      # by the user, which is the case the WARNING protects. Tell them apart
      # so the log doesn't cry wolf on (1).
      if [ -d "${REPO_DIR}/skills/${flat}" ]; then
        printf '  SKIP     %s duplicates the repo skill "%s" - that skill already provides its own slash command, so no separate command-skill is generated.\n' "$out_path" "$flat"
      else
        printf '  WARNING  %s already exists and is hand-authored (no GENERATED banner) - skipping to avoid destroying it.\n' "$out_path"
      fi
      continue
    fi
    mkdir -p "$out_dir"
    if python3 "$converter" "$md_path" "$flat" > "${out_path}.tmp" 2>/dev/null; then
      mv "${out_path}.tmp" "$out_path"
      printf '  GENERATED %s\n' "$out_path"
    else
      rm -f "${out_path}.tmp"
      printf '  WARNING  failed to convert %s - skipping.\n' "$md_path"
    fi
  done < <(find "$src_dir" -type f -name '*.md' -print0 | sort -z)

  while IFS= read -r -d '' skill_dir; do
    local base
    base="$(basename "$skill_dir")"
    if [ -z "${wanted[$base]:-}" ] \
      && [ -f "${skill_dir}/SKILL.md" ] \
      && head -3 "${skill_dir}/SKILL.md" | grep -q 'GENERATED by install.sh from commands'; then
      rm -rf "$skill_dir"
      printf '  PRUNED   %s (no repo source)\n' "$skill_dir"
    fi
  done < <(find "$dst_dir" -maxdepth 1 -mindepth 1 -type d -print0 | sort -z)
}

# Generate one Antigravity agent .md per agents/*.md into
# ${AG_CONFIG_DIR}/agents, then prune orphaned generated files. Banner
# detection scans the first few lines because the banner sits on line 2,
# inside the YAML frontmatter whose '---' fence must be line 1.
generate_antigravity_subagents() {
  if ! command -v python3 > /dev/null 2>&1; then
    printf '  WARNING  python3 not found - skipping Antigravity subagent generation.\n'
    return
  fi

  local agents_src="${REPO_DIR}/agents"
  local agents_dst="${AG_CONFIG_DIR}/agents"
  local converter="${REPO_DIR}/scripts/md-agent-to-antigravity.py"
  mkdir -p "$agents_dst"

  local -A wanted=()
  while IFS= read -r -d '' md_path; do
    local base
    base="$(basename "$md_path" .md)"
    wanted["$base"]=1
    local out_path="${agents_dst}/${base}.md"
    if python3 "$converter" "$md_path" > "${out_path}.tmp" 2>/dev/null; then
      if [ -e "$out_path" ] && ! head -3 "$out_path" | grep -q 'GENERATED by install.sh'; then
        rm -f "${out_path}.tmp"
        printf '  WARNING  %s already exists and is hand-authored (no GENERATED banner) - skipping to avoid destroying it.\n' "$out_path"
      else
        mv "${out_path}.tmp" "$out_path"
        printf '  GENERATED %s\n' "$out_path"
      fi
    else
      rm -f "${out_path}.tmp"
      printf '  WARNING  failed to convert %s - skipping.\n' "$md_path"
    fi
  done < <(find "$agents_src" -maxdepth 1 -type f -name '*.md' -print0 | sort -z)

  while IFS= read -r -d '' md_path; do
    local base
    base="$(basename "$md_path" .md)"
    if [ -z "${wanted[$base]:-}" ] && head -3 "$md_path" | grep -q 'GENERATED by install.sh'; then
      rm -f "$md_path"
      printf '  PRUNED   %s (no repo source)\n' "$md_path"
    fi
  done < <(find "$agents_dst" -maxdepth 1 -type f -name '*.md' -print0 | sort -z)
}

deploy_codex() {
  printf 'Deploying to Codex\n  target: %s\n\n' "$CODEX_HOME"
  mkdir -p "$CODEX_HOME" "${CODEX_HOME}/agents" "${CODEX_HOME}/prompts" "${AGENTS_HOME}/skills"

  link_items_into "${REPO_DIR}/skills" "${AGENTS_HOME}/skills"
  link_commands_flat "${REPO_DIR}/commands" "${CODEX_HOME}/prompts"
  seed_managed_file "${CODEX_HOME}/config.toml" "${REPO_DIR}/platforms/codex/config.toml" "$force_config"
  register_codegraph_mcp_codex

  generate_agents_md "${CODEX_HOME}/AGENTS.md" codex
  generate_codex_subagents

  if [ -L "${CODEX_HOME}/agents.md" ]; then
    rm -f "${CODEX_HOME}/agents.md"
    printf '  REMOVED  %s (legacy lowercase symlink)\n' "${CODEX_HOME}/agents.md"
  fi

  install_superpowers "codex"
}

deploy_opencode() {
  printf 'Deploying to opencode\n  target: %s\n\n' "$OPENCODE_CONFIG_DIR"
  mkdir -p "$OPENCODE_CONFIG_DIR" "${OPENCODE_CONFIG_DIR}/agents" "${OPENCODE_CONFIG_DIR}/commands" "${AGENTS_HOME}/skills"

  link_items_into "${REPO_DIR}/skills" "${AGENTS_HOME}/skills"
  link_commands_flat "${REPO_DIR}/commands" "${OPENCODE_CONFIG_DIR}/commands"
  backup_migrate_link "${OPENCODE_CONFIG_DIR}/opencode.json" "${REPO_DIR}/platforms/opencode/opencode.json"

  generate_agents_md "${OPENCODE_CONFIG_DIR}/AGENTS.md"
  generate_opencode_subagents
}

deploy_antigravity() {
  printf 'Deploying to Antigravity CLI\n  target: %s\n\n' "$GEMINI_HOME"
  mkdir -p "$GEMINI_HOME" "${AG_CONFIG_DIR}/skills" "${AG_CONFIG_DIR}/agents"

  link_items_into "${REPO_DIR}/skills" "${AG_CONFIG_DIR}/skills"
  generate_command_skills

  # No size warning here, unlike the Codex branch. Antigravity's documented
  # 12000-character limit for a rules file is an editor-side constraint: agy
  # 1.1.22 loads ~/.gemini/GEMINI.md in full, verified with a 15132-character
  # file whose trailing content was still reachable in the model's context.
  generate_agents_md "${GEMINI_HOME}/GEMINI.md"

  generate_antigravity_subagents

  register_codegraph_mcp_antigravity

  if [ -L "${GEMINI_HOME}/AGENTS.md" ]; then
    printf '  NOTE     %s is a hand-made symlink that predates this deploy.\n' "${GEMINI_HOME}/AGENTS.md"
    printf '           Rules now ship via %s; remove it whenever convenient.\n' "${GEMINI_HOME}/GEMINI.md"
  fi
}

# install_openspec_skills <openspec binary>: (re)generate the global openspec
# skills for the selected platforms. `openspec init` refuses to run in $HOME
# and creates openspec/ in its working directory, so it runs in a throwaway
# directory removed afterwards; --scope global puts the skills in the user
# level directories (~/.agents/skills for codex and opencode, symlinks from
# ~/.claude/skills and ~/.gemini/config/skills). Every run also re-syncs the
# skills with the CLI version just installed and adds links for platforms
# selected this time. Needs network and git (openspec fetches its release tag
# from GitHub). Every failure, including not getting a temporary directory,
# only warns and counts as skipped: the guards below keep set -e from
# aborting install.sh.
OPENSPEC_TMP=""
install_openspec_skills() {
  local bin="$1" tools=() tools_csv rc=0 ready=1

  # tool ids as openspec names them
  if [ -n "$want_claude" ]; then tools+=(claude); fi
  if [ -n "$want_codex" ]; then tools+=(codex); fi
  if [ -n "$want_opencode" ]; then tools+=(opencode); fi
  if [ -n "$want_antigravity" ]; then tools+=(antigravity-cli); fi
  # ${tools[*]} joins with the first character of IFS, so set it to a comma.
  tools_csv="$(IFS=,; printf '%s' "${tools[*]}")"

  # Trap only once the directory exists; `|| ready=` keeps a mkdir failure
  # from tripping set -e.
  if OPENSPEC_TMP="$(mktemp -d)"; then
    trap 'rm -rf "$OPENSPEC_TMP"' EXIT
    trap 'rm -rf "$OPENSPEC_TMP"; exit 130' INT TERM
    mkdir "$OPENSPEC_TMP/project" || ready=""
  else
    OPENSPEC_TMP=""
    ready=""
  fi
  if [ -z "$ready" ]; then
    printf '  WARNING  could not create a temporary directory - skipping openspec skills.\n'
    count_skipped=$(( count_skipped + 1 ))
    rm -rf "$OPENSPEC_TMP"
    trap - EXIT INT TERM
    return
  fi

  (cd "$OPENSPEC_TMP/project" \
    && "$bin" init --tools "$tools_csv" --scope global --no-animation < /dev/null) \
    > "$OPENSPEC_TMP/init.log" 2>&1 || rc=$?

  if [ "$rc" -eq 0 ]; then
    printf '  INSTALLED openspec global skills (tools: %s)\n' "$tools_csv"
    count_created=$(( count_created + 1 ))
  else
    printf '  WARNING  openspec init failed (exit %s) - skipping openspec skills. Last output:\n' "$rc"
    tail -n 10 "$OPENSPEC_TMP/init.log" | sed 's/^/    /'
    count_skipped=$(( count_skipped + 1 ))
  fi

  rm -rf "$OPENSPEC_TMP"
  trap - EXIT INT TERM
}

# ---------------------------------------------------------------------------
# OpenSpec (Fission-AI) — the CLI is a plain npm package, installed with npm
# rather than `skills`; its global skills (openspec-explore, -propose, ...)
# are then written by the CLI itself (`openspec init --scope global`, see
# install_openspec_skills above), not by sync-external-skills.sh, which leaves
# lock entries with source Fission-AI/OpenSpec alone.
# The CLI install is platform-independent and runs once; the skills step is
# told which platforms were selected.
# Re-run every time to install or update to latest: installing <pkg>@latest is
# idempotent and refreshes an existing install in place.
#
# The install is always retargeted at ~/.local through a per-install --prefix,
# never npm's configured global prefix. On Arch/Manjaro the distro-packaged
# Node leaves that prefix at /usr, so a global install writes into
# /usr/lib/node_modules — root-owned, and claimed by pacman packages. That
# fails with EACCES as a normal user, and forcing it with sudo would scatter
# npm-managed files through pacman's own tree. Pinning ~/.local keeps this
# script sudo-free whatever npm is configured to do, and splits the package
# the way the user-level file hierarchy prescribes: code under
# ~/.local/lib/node_modules, entry point in ~/.local/bin. Passing --prefix per
# install leaves the user's own npm config untouched (`npm config set prefix`
# is deliberately avoided: nvm refuses to load when npm has a prefix set).
#
# The cost of overriding unconditionally: on a machine whose own global prefix
# was already writable (nvm, fnm, volta), this installs a second copy instead
# of updating the one already there, and whichever bin directory comes first
# in PATH wins. A zero exit from npm is therefore not evidence that the user
# will run the copy just installed — which is what the resolution check below
# is for. It replaces a plain "is ~/.local/bin on PATH" test because that test
# passes precisely in the case that actually hurts.
# ---------------------------------------------------------------------------
install_openspec() {
  [ -n "$skip_external" ] && return

  if ! command -v npm > /dev/null 2>&1; then
    printf '  WARNING  npm not found - skipping openspec install.\n'
    return
  fi

  local prefix="$HOME/.local"

  if npm install --global --prefix "$prefix" @fission-ai/openspec@latest; then
    printf '  INSTALLED @fission-ai/openspec@latest (%s/bin/openspec)\n' "$prefix"
    count_created=$(( count_created + 1 ))
  else
    printf '  WARNING  failed to install @fission-ai/openspec - skipping.\n'
    count_skipped=$(( count_skipped + 1 ))
    return
  fi

  local resolved
  resolved="$(command -v openspec 2> /dev/null || true)"
  if [ -z "$resolved" ]; then
    printf '  WARNING  openspec installed but not resolvable in this shell - add %s/bin to PATH.\n' "$prefix" >&2
  elif [ "$resolved" != "$prefix/bin/openspec" ]; then
    printf '  WARNING  openspec resolves to %s, which shadows the copy just installed at %s/bin/openspec.\n' "$resolved" "$prefix" >&2
  fi

  # Run the copy just installed, not whatever PATH resolves to (the shadowing
  # caveat in this function's header comment).
  if [ -x "$prefix/bin/openspec" ]; then
    install_openspec_skills "$prefix/bin/openspec"
  else
    printf '  WARNING  %s/bin/openspec not found - skipping openspec skills.\n' "$prefix"
    count_skipped=$(( count_skipped + 1 ))
  fi
}

# ---------------------------------------------------------------------------
# Superpowers plugin — installed/updated via each platform's native plugin
# manager. Re-run every time so the plugin tracks the latest version.
#   - Codex: superpowers is declared declaratively inside the seeded
#     config.toml itself ([plugins."superpowers@superpowers-dev"] +
#     [marketplaces.superpowers-dev], pointing at the obra/superpowers Git
#     repo). `codex plugin marketplace upgrade` alone reads that declaration,
#     fetches the marketplace, and installs/enables the plugin — idempotent
#     and exit-0 on repeat runs. There is no separate `codex plugin add` step:
#     the marketplace name it would require was never registered under that
#     identifier, so that call always failed.
# Claude Code and opencode are intentionally not handled here; both declare
# superpowers declaratively in their own config (settings.json enabledPlugins
# and opencode.json plugin array respectively) so each harness installs and
# updates it itself. Antigravity is also intentionally not handled here, for
# a different reason: unlike the other three, it has no plugin manager (native
# or declarative) that superpowers can hook into, so deploy_antigravity simply
# never calls this function — there is no Antigravity case in the switch below.
# ---------------------------------------------------------------------------
install_superpowers() {
  local platform="$1"

  [ -n "$skip_external" ] && return

  case "$platform" in
    codex)
      if ! command -v codex > /dev/null 2>&1; then
        printf '  WARNING  codex CLI not found - skipping superpowers plugin install.\n'
        return
      fi
      # This single command both fetches the declared marketplace and
      # installs/enables the plugin it declares; any exit-0 run is counted
      # as handled — we cannot cheaply tell "new" apart from "updated" here.
      if codex plugin marketplace upgrade; then
        printf '  INSTALLED superpowers plugin (codex)\n'
        count_created=$(( count_created + 1 ))
      else
        printf '  WARNING  failed to run codex plugin marketplace upgrade - skipping.\n'
        count_skipped=$(( count_skipped + 1 ))
      fi
      ;;
    *)
      printf '  WARNING  unknown platform %s for superpowers install - skipping.\n' "$platform"
      ;;
  esac
}

# ---------------------------------------------------------------------------
# Platform selection: flags win; otherwise ask interactively (reads /dev/tty
# so it still works when stdin is piped).
# ---------------------------------------------------------------------------
want_claude=""
want_codex=""
want_opencode=""
want_antigravity=""
skip_external=""
force_config=""
no_confirm=""

for arg in "$@"; do
  case "$arg" in
    --claude) want_claude=1 ;;
    --codex)  want_codex=1 ;;
    --opencode) want_opencode=1 ;;
    --antigravity) want_antigravity=1 ;;
    --all)    want_claude=1; want_codex=1; want_opencode=1; want_antigravity=1 ;;
    --no-external) skip_external=1 ;;
    --force-config) force_config=1 ;;
    --no-confirm) no_confirm=1 ;;
    -h|--help)
      printf 'Usage: install.sh [--claude] [--codex] [--opencode] [--antigravity] [--all] [--no-external] [--force-config] [--no-confirm]\n'
      printf '  --codex  deploy to Codex; also registers the codegraph MCP server with\n'
      # shellcheck disable=SC2016  # backticks are literal help text, not a command substitution
      printf '           `codex mcp add`, which appends [mcp_servers.codegraph] to an\n'
      printf '           existing config.toml that lacks it, without a backup.\n'
      printf '  --antigravity  deploy to the Antigravity CLI (agy) global config under ~/.gemini.\n'
      printf '  --force-config  re-seed an already-seeded Codex config.toml from the repo\n'
      printf '                  template (backs up the existing file first). Codex-only;\n'
      printf '                  no effect on Claude Code or opencode.\n'
      printf '  --no-confirm  passed unchanged to sync-external-skills.sh, skipping its\n'
      printf '                confirmation prompt.\n'
      exit 0
      ;;
    *) printf 'Unknown option: %s\n' "$arg" >&2; exit 2 ;;
  esac
done

if [ -z "$want_claude" ] && [ -z "$want_codex" ] && [ -z "$want_opencode" ] && [ -z "$want_antigravity" ]; then
  if ! { : > /dev/tty; } 2>/dev/null; then
    printf 'Error: no controlling terminal available for interactive prompts.\n' >&2
    printf 'Re-run with an explicit platform flag: --claude, --codex, --opencode, --antigravity, or --all.\n' >&2
    exit 2
  fi

  ask_yn() {
    local reply
    printf '%s [Y/n] ' "$1" > /dev/tty
    read -r reply < /dev/tty || reply=""
    case "$reply" in [nN]*) return 1 ;; *) return 0 ;; esac
  }
  ask_yn "Install for Claude Code?" && want_claude=1
  ask_yn "Install for Codex?" && want_codex=1
  ask_yn "Install for opencode?" && want_opencode=1
  ask_yn "Install for Antigravity CLI?" && want_antigravity=1
fi

if [ -z "$want_claude" ] && [ -z "$want_codex" ] && [ -z "$want_opencode" ] && [ -z "$want_antigravity" ]; then
  printf 'No platform selected - nothing to do.\n'
  exit 0
fi

# ---------------------------------------------------------------------------
# Warn (do not abort) if CLAUDE_CONFIG_DIR was inherited from the environment
# and points somewhere other than the default. Legitimate uses exist (tests,
# advanced setups), so this never blocks the run — but the common accidental
# trigger is running install.sh from inside a Claude Code session launched by
# `clauth start <profile>` (the aliases this repo installs for cl/cla/clc/...
# and clp/clpc/clpr/... all go through clauth now). CLAUDE_CONFIG_DIR for
# that session points at a per-run temporary dir under
# ~/.clauth/profiles/<profile>/runtime-<pid>-0 (confirmed by hand: the child
# process's CLAUDE_CONFIG_DIR reads that path, the numeric suffix changing on
# every invocation). Directly enumerating that whole dir while a session is
# running (not just the paths install.sh happens to touch) shows it is NOT a
# copy of ~/.claude: 47 symlinks, exactly 2 real files, 0 real directories.
# The 2 real files are .claude.json and settings.json — clauth copies both
# in rather than symlinking them, presumably so it can inject its own
# fields; everything else, including every one of the 7 paths install.sh
# deploys to, is a symlink pointing straight back to ~/.claude/<same-name>.
#
# That symlink-vs-real-file split is what makes deploying from inside such a
# session a self-contradictory half deploy, not a clean discard, across the
# 7 paths install.sh touches:
#   - agents, rules, hooks, CLAUDE.md: the mirror's entry for each is a
#     symlink to ~/.claude/<name>, not to this repo's path, so the call into
#     link_one (via link_directory for the first three, via
#     backup_migrate_link's own `[ -L ]` branch for CLAUDE.md) hits the
#     CONFLICT branch and skips — nothing happens, nothing leaks, nothing is
#     backed up, nothing vanishes.
#   - skills, commands: link_items' `[ -d "$claude_cat_dir" ]` check is true
#     for a symlink that points at a directory, so it does not create a new
#     directory inside the mirror — it walks straight through the symlink
#     and calls link_one against paths inside the REAL ~/.claude/skills and
#     ~/.claude/commands. Confirmed by hand: this writes real per-item
#     symlinks into the genuine ~/.claude, and those survive after the
#     clauth session ends — the opposite of "thrown away". In practice the
#     trigger is narrow: an item ~/.claude already links to this same repo
#     path reports OK (no write); an item linking somewhere else (e.g. a
#     different worktree) reports CONFLICT and is skipped. A persistent
#     write only happens for a repo item ~/.claude doesn't already have a
#     link for at all.
#   - settings.json: the ONLY one of these 7 paths whose mirror entry is a
#     real file (clauth's own copy). migrate_settings_json leaves a real file
#     untouched (reported OK), so nothing is written and nothing leaks; the
#     repo copy is not deployed here at all, it is loaded via `--settings`.
#
# CLAUDE_CONFIG_DIR_FROM_ENV was captured before the default was applied, so
# it only reflects a value actually supplied by the user or by clauth — not
# the script's own fallback.
# ---------------------------------------------------------------------------
if [ -n "$want_claude" ] \
  && [ -n "$CLAUDE_CONFIG_DIR_FROM_ENV" ] \
  && [ "$CLAUDE_CONFIG_DIR" != "${HOME}/.claude" ]; then
  printf '\n*** WARNING: CLAUDE_CONFIG_DIR is set in the environment ***\n' >&2
  printf 'Deploy target: %s (default would be: %s)\n' "$CLAUDE_CONFIG_DIR" "${HOME}/.claude" >&2
  printf 'This usually means install.sh is running inside a session launched by\n' >&2
  printf 'clauth start (any profile). This is not a clean deploy target: some\n' >&2
  printf 'writes can land in your real ~/.claude and persist.\n' >&2
  printf 'Re-run install.sh from a plain shell.\n\n' >&2
fi

# ---------------------------------------------------------------------------
# CLI tools bootstrap — runs before any platform deploy because the deploy
# steps call the codex CLI (codegraph MCP registration, superpowers plugin),
# the claude CLI and the agy CLI (codegraph MCP registration), all installed
# by install-cli-tools.sh. A failure here is fatal: the script's own
# `set -euo pipefail` is enough to abort (no `|| true` or other fallback is
# added on purpose), because the later deploy steps depend on these CLIs and
# would otherwise silently no-op or behave unpredictably.
# INSTALL_CLI_TOOLS is a test-only escape hatch (default: run unconditionally)
# so the test suite can skip real sudo pacman/yay installs and ~/.zshrc
# rewrites; it is intentionally left out of --help and has no matching
# command-line flag, since users should have no convenient way to skip it.
if [ "${INSTALL_CLI_TOOLS:-1}" != "0" ]; then
  "${REPO_DIR}/install-cli-tools.sh"
fi

[ -n "$want_claude" ] && deploy_claude
[ -n "$want_codex" ] && deploy_codex
[ -n "$want_opencode" ] && deploy_opencode
[ -n "$want_antigravity" ] && deploy_antigravity

# ---------------------------------------------------------------------------
# External skills — delegated to sync-external-skills.sh, which installs,
# updates and removes them per external-skills.jsonc. Runs once, after every
# selected platform is deployed. The platform flags are rebuilt from want_*
# because interactive mode has none in "$@". Its results are not counted in
# the Summary. Exit 0 also covers the user answering No at its prompt, so
# install.sh carries on; any other exit stops install.sh right here (no
# openspec install or skills, no Summary). Called inside `if !` so set -e
# cannot abort before the hint is printed.
# ---------------------------------------------------------------------------
if [ -z "$skip_external" ]; then
  platform_flags=()
  if [ -n "$want_claude" ]; then platform_flags+=(--claude); fi
  if [ -n "$want_codex" ]; then platform_flags+=(--codex); fi
  if [ -n "$want_opencode" ]; then platform_flags+=(--opencode); fi
  if [ -n "$want_antigravity" ]; then platform_flags+=(--antigravity); fi
  sync_flags=("${platform_flags[@]}")
  if [ -n "$no_confirm" ]; then sync_flags+=(--no-confirm); fi

  if ! "$SYNC_EXTERNAL_SKILLS" "${sync_flags[@]}"; then
    # printf ' %s' joins the flags; "${platform_flags[*]}" would join them
    # with IFS's first character, a newline here.
    flags_text="$(printf ' %s' "${platform_flags[@]}")"
    {
      printf '\nERROR  external skills sync failed - install.sh stopped here (openspec install, openspec skills and Summary skipped).\n'
      printf 'Fix the problem reported above, then either:\n'
      printf '  - re-run only the sync:  ./sync-external-skills.sh%s\n' "$flags_text"
      printf '  - or skip external skills for now:  ./install.sh%s --no-external\n' "$flags_text"
      printf '    (--no-external also skips the openspec install, its global skills and the Codex superpowers install)\n'
    } >&2
    exit 1
  fi
fi

# The OpenSpec CLI has no per-platform install target, so it is installed once
# regardless of which platform(s) were selected above; its global skills are
# generated for the selected platforms.
install_openspec

printf '\n=== Summary ===\n'
printf '  created:  %d\n' "$count_created"
printf '  ok:       %d\n' "$count_ok"
printf '  skipped:  %d\n' "$count_skipped"

# codegraph 的索引是逐專案的，install.sh 只負責幫本次選取的平台登記 codegraph
# 的 MCP server，不會替任何專案建立索引，故在此提醒使用者後續自行執行。登記
# 失敗或 CLI 不存在都只印 WARNING、不中止安裝，所以提示把讀者指向上方的 WARNING。
printf '\n提示：本次已嘗試為你選取的平台登記 codegraph 的 MCP server（上方若有平台印出\n'
printf '      codegraph 登記相關的 WARNING，例如 CLI 不存在或登記失敗，修正後重跑\n'
printf '      install.sh 即可）。索引是逐專案進行的，並不包含在這次安裝內。想在\n'
printf '      某個專案使用 codegraph，請到該專案根目錄執行一次「codegraph init」；\n'
printf '      已經有 .codegraph/ 目錄的專案不需要重跑。\n'
