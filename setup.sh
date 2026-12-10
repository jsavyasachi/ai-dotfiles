#!/usr/bin/env bash
# setup.sh: wire up AI agent dotfiles via symlinks
# Safe to run multiple times (idempotent).
# Usage: bash setup.sh [--force]

set -euo pipefail

DOTFILES_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
BACKUP_TS="$(date +%Y%m%d_%H%M%S)"
BACKUP_DIR="$HOME/.ai-dotfiles-backup-$BACKUP_TS"

# Counters for summary
COPIED=()
SYMLINKED=()
MERGED=()
REMOVED=()
BACKED_UP=()
SKIPPED=()
INSTALLED_PLUGINS=()
PULLED=()
HF_SKILL=()

# ── helpers ──────────────────────────────────────────────────────────────────

info()    { printf '  \033[34m•\033[0m %s\n' "$*"; }
success() { printf '  \033[32m✔\033[0m %s\n' "$*"; }
warn()    { printf '  \033[33m!\033[0m %s\n' "$*"; }
error()   { printf '  \033[31m✖\033[0m %s\n' "$*" >&2; }

backup_if_needed() {
  local target="$1"
  # Nothing to back up if target doesn't exist
  [[ -e "$target" || -L "$target" ]] || return 0
  # Already a symlink into our dotfiles - skip
  if [[ -L "$target" ]]; then
    local link_dest
    link_dest="$(readlink "$target")"
    if [[ "$link_dest" == "$DOTFILES_DIR"* ]]; then
      return 0
    fi
  fi
  # Back up, mirroring the target's location under BACKUP_DIR. A flat backup
  # dir keys only on basename, so same-named entries from two agent roots
  # (e.g. ~/.codex/skills/foo and ~/.agents/skills/foo) collide and `mv`
  # aborts the whole run with "Directory not empty".
  local rel dest_dir
  rel="${target#"$HOME"/}"
  [[ "$rel" == "$target" ]] && rel="${target#/}"
  dest_dir="$BACKUP_DIR/$(dirname "$rel")"
  mkdir -p "$dest_dir"
  mv "$target" "$dest_dir/"
  BACKED_UP+=("$rel")
}

make_symlink() {
  local src="$1"
  local dest="$2"
  # Source must exist in the repo
  if [[ ! -e "$src" ]]; then
    SKIPPED+=("$(basename "$src") (not in repo yet)")
    return 0
  fi
  # Already correctly symlinked - skip (and avoid ln creating inside a dir symlink)
  if [[ -L "$dest" && "$(readlink "$dest")" == "$src" ]]; then
    SKIPPED+=("$(basename "$dest") (already symlinked)")
    return 0
  fi
  backup_if_needed "$dest"
  # Remove existing symlink before recreating - on macOS, ln -sf on a dir symlink
  # creates a new symlink *inside* the target dir instead of replacing it.
  [[ -L "$dest" ]] && rm -f "$dest"
  ln -s "$src" "$dest"
  SYMLINKED+=("$(basename "$dest")")
}

merge_managed_block() {
  local src="$1"
  local dest="$2"
  local label="$3"
  local placeholder="${4:-}"
  local replacement="${5:-}"
  local start_marker="# >>> ai-dotfiles managed: ${label}"
  local end_marker="# <<< ai-dotfiles managed: ${label}"
  local tmp_block
  local tmp_out
  local actual
  local expected

  [[ -f "$src" ]] || return 0

  tmp_block="$(mktemp)"
  tmp_out="$(mktemp)"

  {
    printf '%s\n' "$start_marker"
    if [[ -n "$placeholder" ]]; then
      sed "s|${placeholder}|${replacement}|g" "$src"
    else
      cat "$src"
    fi
    printf '%s\n' "$end_marker"
  } > "$tmp_block"

  if [[ -f "$dest" ]]; then
    awk -v start="$start_marker" -v end="$end_marker" -v repl="$tmp_block" '
      function emit_replacement(    line) {
        while ((getline line < repl) > 0) print line
        close(repl)
      }
      $0 == start {
        if (!done) {
          emit_replacement()
          done = 1
        }
        in_block = 1
        next
      }
      $0 == end {
        in_block = 0
        next
      }
      !in_block { print }
      END {
        if (!done) {
          if (NR > 0) print ""
          emit_replacement()
        }
      }
    ' "$dest" > "$tmp_out"
  else
    cp "$tmp_block" "$tmp_out"
  fi

  actual="$(cat "$dest" 2>/dev/null || true)"
  expected="$(cat "$tmp_out")"

  if [[ "$actual" == "$expected" ]]; then
    SKIPPED+=("$(basename "$dest") (already up to date)")
  else
    mkdir -p "$(dirname "$dest")"
    mv "$tmp_out" "$dest"
    MERGED+=("$(basename "$dest")")
  fi

  rm -f "$tmp_block" "$tmp_out"
}

# ── guards ────────────────────────────────────────────────────────────────────

if [[ "${EUID:-$(id -u)}" -eq 0 ]] && [[ "${1:-}" != "--force" ]]; then
  error "Running as root. Use --force to override (not recommended)."
  exit 1
fi

# ── OS detection ──────────────────────────────────────────────────────────────

OS_NAME="$(uname -s)"

# ── agents ────────────────────────────────────────────────────────────────────

# Define agents and their home directories
CLAUDE_DIR="$HOME/.claude"
OPENCODE_DIR="$HOME/.config/opencode"
AGY_ROOT="$HOME/.gemini"
AGY_CONFIG_DIR="$AGY_ROOT/config"
AGY_SKILLS_DIR="$AGY_CONFIG_DIR/skills"
LEGACY_GEMINI_COMMANDS_DIR="$AGY_ROOT/commands"
LEGACY_GEMINI_SKILLS_DIR="$AGY_ROOT/skills"
CODEX_DIR="$HOME/.codex"
CURSOR_DIR="$HOME/.cursor"
PI_DIR="$HOME/.pi/agent"

printf '\n\033[1mAI agent dotfiles setup\033[0m\n'
printf 'Dotfiles: %s\n' "$DOTFILES_DIR"
printf 'Claude:   %s\n' "$CLAUDE_DIR"
printf 'OpenCode: %s\n' "$OPENCODE_DIR"
printf 'agy:      %s\n' "$AGY_ROOT"
printf 'Codex:    %s\n' "$CODEX_DIR"
printf 'Cursor:   %s\n' "$CURSOR_DIR"
printf 'Pi:       %s\n\n' "$PI_DIR"

mkdir -p "$OPENCODE_DIR"
mkdir -p "$CLAUDE_DIR"
mkdir -p "$AGY_SKILLS_DIR"
mkdir -p "$CODEX_DIR"
mkdir -p "$CURSOR_DIR"
mkdir -p "$PI_DIR/skills" "$PI_DIR/prompts"

# Clean up legacy ~/.agents/skills symlink (Codex reads ~/.codex/skills/, not ~/.agents/skills/).
LEGACY_AGENTS_SKILLS="$HOME/.agents/skills"
if [[ -L "$LEGACY_AGENTS_SKILLS" ]]; then
  legacy_dest="$(readlink "$LEGACY_AGENTS_SKILLS")"
  if [[ "$legacy_dest" == "$DOTFILES_DIR"* ]]; then
    rm -f "$LEGACY_AGENTS_SKILLS"
    rmdir "$HOME/.agents" 2>/dev/null || true
    SYMLINKED+=("removed legacy ~/.agents/skills (Codex doesn't read this path)")
  fi
fi

# ── Universal Instructions (AI.md) ────────────────────────────────────────────

make_symlink "$DOTFILES_DIR/instructions/CLAUDE.md" "$CLAUDE_DIR/CLAUDE.md"
make_symlink "$DOTFILES_DIR/instructions/OPENCODE.md" "$OPENCODE_DIR/OPENCODE.md"
make_symlink "$DOTFILES_DIR/instructions/AGENTS.md" "$CODEX_DIR/AGENTS.md"
make_symlink "$DOTFILES_DIR/instructions/AGENTS.md" "$PI_DIR/AGENTS.md"

# agy discovers GEMINI.md and AGENTS.md by walking from the working directory
# to the repository root. Project-level AI Nativity symlinks provide its rules;
# agy has no global rules file to install here.

# ── Output style (instructions/OUTPUT-STYLE.md) ───────────────────────────────
# Kept separate from AI.md so it can load through each agent's native
# "system prompt" / "additional instructions" slot instead of its plain
# instructions file. See instructions/AI.md > Cross-agent config > Output style.

make_symlink "$DOTFILES_DIR/instructions/OUTPUT-STYLE.md" "$OPENCODE_DIR/OUTPUT-STYLE.md"
# Pi: APPEND_SYSTEM.md is its native "add to the system prompt" slot.
make_symlink "$DOTFILES_DIR/instructions/OUTPUT-STYLE.md" "$PI_DIR/APPEND_SYSTEM.md"

CLAUDE_OUTPUT_STYLES_DIR="$CLAUDE_DIR/output-styles"
mkdir -p "$CLAUDE_OUTPUT_STYLES_DIR"
CLAUDE_OUTPUT_STYLE_DEST="$CLAUDE_OUTPUT_STYLES_DIR/ai-dotfiles.md"
CLAUDE_OUTPUT_STYLE_EXPECTED="$(
  printf '%s\n' \
    '---' \
    'name: ai-dotfiles' \
    "description: 'Direct, dense, ASD-STE100 simplified technical English'" \
    'keep-coding-instructions: true' \
    '---' \
    ''
  cat "$DOTFILES_DIR/instructions/OUTPUT-STYLE.md"
)"
if [[ "$CLAUDE_OUTPUT_STYLE_EXPECTED" == "$(cat "$CLAUDE_OUTPUT_STYLE_DEST" 2>/dev/null || true)" ]]; then
  SKIPPED+=("ai-dotfiles.md (already up to date)")
else
  [[ -e "$CLAUDE_OUTPUT_STYLE_DEST" ]] && backup_if_needed "$CLAUDE_OUTPUT_STYLE_DEST"
  printf '%s\n' "$CLAUDE_OUTPUT_STYLE_EXPECTED" > "$CLAUDE_OUTPUT_STYLE_DEST"
  COPIED+=("ai-dotfiles.md")
fi

# ── Shared statusline ─────────────────────────────────────────────────────────

for dir in "$CLAUDE_DIR" "$OPENCODE_DIR"; do
  make_symlink "$DOTFILES_DIR/scripts/statusline-command.sh" "$dir/statusline-command.sh"
done

make_symlink "$DOTFILES_DIR/scripts/dirty-tree-check.sh" "$CLAUDE_DIR/dirty-tree-check.sh"

# ── Claude specific ──────────────────────────────────────────────────────────

# Memory dir: path is derived from parent of this repo (the "projects" dir)
PROJECTS_DIR="$(dirname "$DOTFILES_DIR")"
ENCODED_PROJECTS="$(printf '%s' "$PROJECTS_DIR" | tr '/' '-')"
MEMORY_PARENT="$CLAUDE_DIR/projects/${ENCODED_PROJECTS}"
MEMORY_DEST="$MEMORY_PARENT/memory"
MEMORY_SRC="$DOTFILES_DIR/extensions/memory"

if [[ -d "$MEMORY_SRC" ]]; then
  mkdir -p "$MEMORY_PARENT"
  make_symlink "$MEMORY_SRC" "$MEMORY_DEST"
fi

# Directories (symlink the whole dir so new files appear automatically)
for dir in commands skills hooks; do
  make_symlink "$DOTFILES_DIR/extensions/$dir" "$CLAUDE_DIR/$dir"
done

# ── OpenCode specific ────────────────────────────────────────────────────────

make_symlink "$DOTFILES_DIR/extensions/commands" "$OPENCODE_DIR/commands"

# OpenCode scans skills/**/SKILL.md - needs real files, not a dir symlink.
# Remove the old empty symlink and create an actual skills dir.
if [[ -L "$OPENCODE_DIR/skills" ]]; then
  rm -f "$OPENCODE_DIR/skills"
fi
mkdir -p "$OPENCODE_DIR/skills"

# ── Guard: validate SKILL.md / command frontmatter before distributing ───────
# Strict YAML parsers (Codex) reject ': ' / ' #' footguns in unquoted
# `description:` values and skip the skill at load; lenient ones (Claude) hide
# the problem. Abort here so a broken source is never symlinked or generated
# out to any agent. Same validator the git pre-commit hook uses.
FRONTMATTER_VALIDATOR="$DOTFILES_DIR/extensions/hooks/validate-skill-frontmatter.sh"
if [[ -x "$FRONTMATTER_VALIDATOR" ]]; then
  fm_files=()
  for f in "$DOTFILES_DIR"/extensions/skills/*/SKILL.md "$DOTFILES_DIR"/extensions/commands/*.md; do
    [[ -f "$f" ]] && fm_files+=("$f")
  done
  if [[ ${#fm_files[@]} -gt 0 ]] && ! "$FRONTMATTER_VALIDATOR" "${fm_files[@]}"; then
    error "Invalid SKILL.md / command frontmatter (see above). Fix before running setup.sh."
    exit 1
  fi
fi

# ── Cross-agent commands: transform extensions/commands/*.md ─────────────────
#
# Single canonical source: extensions/commands/<name>.md (Markdown + YAML
# frontmatter). Distributed to each agent in its native format:
#   - Claude / OpenCode: covered by whole-dir symlink above (.md as-is).
#   - Codex:             generate ~/.codex/skills/<name>/SKILL.md.
# agy has no TOML command format. Its reusable commands are skills, so no
# command derivative is generated here.

OPENCODE_NATIVE_SKILLS_DIR="$OPENCODE_DIR/skills"
CODEX_NATIVE_SKILLS_DIR="$CODEX_DIR/skills"
mkdir -p "$OPENCODE_NATIVE_SKILLS_DIR" "$CODEX_NATIVE_SKILLS_DIR"

for old_name in checkpoint ship handoff catchup; do
  old_gemini="$LEGACY_GEMINI_COMMANDS_DIR/$old_name.toml"
  old_codex="$CODEX_NATIVE_SKILLS_DIR/$old_name"
  old_opencode="$OPENCODE_NATIVE_SKILLS_DIR/$old_name"
  if [[ -f "$old_gemini" ]]; then
    rm -f "$old_gemini"
    REMOVED+=("$old_name.toml (legacy Gemini CLI command)")
  fi
  if [[ -d "$old_codex" ]]; then
    rm -rf "$old_codex"
    REMOVED+=("$old_name/SKILL.md (Codex)")
  fi
  if [[ -d "$old_opencode" ]]; then
    rm -rf "$old_opencode"
    REMOVED+=("$old_name/SKILL.md (OpenCode)")
  fi
done

# Remove stale Gemini CLI command TOMLs that this repo generated from skills.
for skill_src in "$DOTFILES_DIR"/extensions/skills/*/; do
  [[ -d "$skill_src" ]] || continue
  skill_name="$(basename "$skill_src")"
  stale_toml="$LEGACY_GEMINI_COMMANDS_DIR/$skill_name.toml"
  if [[ -f "$stale_toml" ]]; then
    rm -f "$stale_toml"
    REMOVED+=("$skill_name.toml (legacy Gemini CLI command)")
  fi
done

# Remove the global rules symlinks this repo created for Gemini CLI. agy reads
# GEMINI.md/AGENTS.md per project by walking up from the working directory, so
# these have no reader. Only symlinks pointing into this repo are removed.
for legacy_rule in GEMINI.md OUTPUT-STYLE.md; do
  legacy_path="$AGY_ROOT/$legacy_rule"
  [[ -L "$legacy_path" ]] || continue
  legacy_target="$(readlink "$legacy_path")"
  if [[ "$legacy_target" == "$DOTFILES_DIR/"* ]]; then
    rm -f "$legacy_path"
    REMOVED+=("$legacy_rule (legacy Gemini CLI global rules symlink)")
  fi
done

# Remove only legacy Gemini skill symlinks that point into this repo. Real
# directories and symlinks to user-owned content are preserved.
if [[ -d "$LEGACY_GEMINI_SKILLS_DIR" ]]; then
  for legacy_skill in "$LEGACY_GEMINI_SKILLS_DIR"/*; do
    [[ -L "$legacy_skill" ]] || continue
    legacy_target="$(readlink "$legacy_skill")"
    if [[ "$legacy_target" == "$DOTFILES_DIR/extensions/skills/"* ]]; then
      rm -f "$legacy_skill"
      REMOVED+=("$(basename "$legacy_skill") (legacy Gemini CLI skill symlink)")
    fi
  done
fi

# Drop the legacy Gemini CLI directories once this repo's artifacts are out of
# them. rmdir fails harmlessly if the user still keeps their own files there.
for legacy_dir in "$LEGACY_GEMINI_SKILLS_DIR" "$LEGACY_GEMINI_COMMANDS_DIR"; do
  if [[ -d "$legacy_dir" ]] && rmdir "$legacy_dir" 2>/dev/null; then
    REMOVED+=("$(basename "$legacy_dir")/ (empty legacy Gemini CLI directory)")
  fi
done

write_if_changed() {
  local dest="$1" expected="$2" label="$3"
  local tmp
  tmp="$(mktemp)"
  printf '%s' "$expected" > "$tmp"
  if [[ -f "$dest" ]] && cmp -s "$dest" "$tmp"; then
    SKIPPED+=("$label (already up to date)")
    rm -f "$tmp"
  else
    mkdir -p "$(dirname "$dest")"
    mv "$tmp" "$dest"
    COPIED+=("$label")
  fi
}

for src in "$DOTFILES_DIR"/extensions/commands/*.md; do
  [[ -e "$src" ]] || continue
  name="$(basename "$src" .md)"

  legacy_gemini_command="$LEGACY_GEMINI_COMMANDS_DIR/$name.toml"
  if [[ -f "$legacy_gemini_command" ]]; then
    rm -f "$legacy_gemini_command"
    REMOVED+=("$name.toml (legacy Gemini CLI command)")
  fi

  # Extract the true scalar value of `description:` via a real YAML parser, so
  # we get the unquoted text regardless of how the source author wrote it
  # (quoted or not). Re-quoting per target below is then always correct.
  description="$(/usr/bin/ruby -ryaml -e 'fm=File.read(ARGV[0])[/\A---\s*\n(.*?)\n---/m,1]||""; d=(YAML.safe_load(fm) rescue {}); print((d.is_a?(Hash) ? d["description"] : "").to_s)' "$src")"
  body="$(awk '/^---$/{n++; next} n>=2' "$src")"

  # Strip a single leading blank line from body if present.
  body="${body#$'\n'}"

  # Re-quote the description as a YAML single-quoted scalar so special chars
  # (': ', ' #', quotes) can never break the generated skill frontmatter.
  desc_yaml="'${description//\'/\'\'}'"

  # OpenCode SKILL.md: same YAML frontmatter format as Codex.
  opencode_out=$'---\nname: '"$name"$'\ndescription: '"$desc_yaml"$'\n---\n\n'"$body"$'\n'
  write_if_changed "$OPENCODE_NATIVE_SKILLS_DIR/$name/SKILL.md" "$opencode_out" "$name/SKILL.md (OpenCode)"

  # Codex SKILL.md: YAML frontmatter (name + description) + body.
  codex_out=$'---\nname: '"$name"$'\ndescription: '"$desc_yaml"$'\n---\n\n'"$body"$'\n'
  write_if_changed "$CODEX_NATIVE_SKILLS_DIR/$name/SKILL.md" "$codex_out" "$name/SKILL.md (Codex)"
done

# Pi prompt templates: direct .md children of ~/.pi/agent/prompts become /<name>
# commands, and Pi's `description` frontmatter and $ARGUMENTS match ours.
for src in "$DOTFILES_DIR"/extensions/commands/*.md; do
  [[ -e "$src" ]] || continue
  make_symlink "$src" "$PI_DIR/prompts/$(basename "$src")"
done

# ── Cross-agent skills: propagate extensions/skills/<name>/ ──────────────────
#
# ── Claude subagents: propagate extensions/agents/ ───────────────────────────
#
# Claude-only. OpenCode also supports markdown agents (~/.config/opencode/agents)
# but its schema differs - it takes `prompt` and provider-prefixed model names
# such as ollama/qwen2.5-coder:14b, where Claude takes a body and an alias like
# `haiku` - so one shared file cannot serve both without emitting something
# broken for one of them. agy exposes `--agent` and `agy agent` but documents no
# definition path. Codex has no subagent primitive: `codex agents` browses
# sessions, and its parallelism is separate `codex exec` processes.
CLAUDE_AGENTS_DIR="$CLAUDE_DIR/agents"
mkdir -p "$CLAUDE_AGENTS_DIR"
for agent_src in "$DOTFILES_DIR"/extensions/agents/*.md; do
  [[ -f "$agent_src" ]] || continue
  make_symlink "$agent_src" "$CLAUDE_AGENTS_DIR/$(basename "$agent_src")"
done

# Prune subagent symlinks whose source is gone (renamed or removed upstream).
if [[ -d "$CLAUDE_AGENTS_DIR" ]]; then
  for entry in "$CLAUDE_AGENTS_DIR"/*; do
    if [[ -L "$entry" && ! -e "$entry" ]]; then
      rm -f "$entry"
      REMOVED+=("$(basename "$entry") (stale subagent symlink)")
    fi
  done
fi

# ── Delegation dispatch wrappers: put on PATH ────────────────────────────────
# The codex/agy subagents call these deterministic wrappers by bare name from
# whatever repo they run in, so the wrappers live on PATH beside the codex/agy
# binaries, not only inside this checkout.
LOCAL_BIN_DIR="$HOME/.local/bin"
mkdir -p "$LOCAL_BIN_DIR"
make_symlink "$DOTFILES_DIR/scripts/agy-dispatch.sh" "$LOCAL_BIN_DIR/agy-dispatch"
make_symlink "$DOTFILES_DIR/scripts/codex-dispatch.sh" "$LOCAL_BIN_DIR/codex-dispatch"

# ── Band -> model routing helpers ────────────────────────────────────────────
# Validate config/bands.json (through the checkout's absolute path) BEFORE
# exposing the resolver that reads it, so a broken map fails setup loudly rather
# than at dispatch time. Then put the helpers on PATH beside the wrappers.
if ! python3 "$DOTFILES_DIR/scripts/bands-validate.py" "$DOTFILES_DIR/config/bands.json"; then
  echo "setup: config/bands.json failed validation - aborting" >&2
  exit 1
fi
make_symlink "$DOTFILES_DIR/scripts/band-resolve.sh" "$LOCAL_BIN_DIR/band-resolve"
make_symlink "$DOTFILES_DIR/scripts/codex-models.py" "$LOCAL_BIN_DIR/codex-models"
make_symlink "$DOTFILES_DIR/scripts/bands-drift.sh" "$LOCAL_BIN_DIR/bands-drift"

# extensions/skills/ is the canonical location for Claude (whole-dir symlink
# above). Mirror each skill subdir into OpenCode, Codex, and agy skill dirs as
# per-skill symlinks so all four agents share one source of truth.

for skill_src in "$DOTFILES_DIR"/extensions/skills/*/; do
  [[ -d "$skill_src" ]] || continue
  skill_name="$(basename "$skill_src")"
  make_symlink "${skill_src%/}" "$OPENCODE_NATIVE_SKILLS_DIR/$skill_name"
  make_symlink "${skill_src%/}" "$CODEX_NATIVE_SKILLS_DIR/$skill_name"
  make_symlink "${skill_src%/}" "$AGY_SKILLS_DIR/$skill_name"
  # Pi also reads ~/.agents/skills and warns on name collisions, so skip any
  # skill that directory already provides.
  if [[ -e "$HOME/.agents/skills/$skill_name" ]]; then
    SKIPPED+=("$skill_name (Pi: already provided by ~/.agents/skills)")
  else
    make_symlink "${skill_src%/}" "$PI_DIR/skills/$skill_name"
  fi
done

# Prune per-skill symlinks whose source no longer exists (skill renamed or
# removed). The loop above only ever adds, so without this a rename leaves a
# broken symlink behind in every native skills dir. Only dangling SYMLINKS are
# removed, never real directories, so hand-installed skills are left alone.
for native_skills_dir in "$OPENCODE_NATIVE_SKILLS_DIR" "$CODEX_NATIVE_SKILLS_DIR" "$AGY_SKILLS_DIR" "$PI_DIR/skills" "$PI_DIR/prompts"; do
  [[ -d "$native_skills_dir" ]] || continue
  for entry in "$native_skills_dir"/*; do
    if [[ -L "$entry" && ! -e "$entry" ]]; then
      rm -f "$entry"
      REMOVED+=("$(basename "$entry") (stale skill symlink in $native_skills_dir)")
    fi
  done
done

# ── Cursor ───────────────────────────────────────────────────────────────────
#
# Cursor's per-project AGENTS.md is already covered by the AI Nativity
# symlink each downstream repo creates - nothing to do here for that.
#
# Cursor's user-scoped "User Rules" only live in the Settings UI (no documented
# file path), so we cannot symlink them. Print a one-time onboarding hint and
# track it via a sentinel file. Future Cursor-side wiring (MCP, hooks) goes
# in this section.

CURSOR_SENTINEL="$CURSOR_DIR/.ai-dotfiles-onboarded"
if [[ ! -f "$CURSOR_SENTINEL" ]]; then
  CURSOR_HINT="Cursor: open Settings > Rules and paste $DOTFILES_DIR/instructions/AI.md as a User Rule (one-time)."
  touch "$CURSOR_SENTINEL"
  COPIED+=("Cursor onboarding hint (see end of summary)")
else
  CURSOR_HINT=""
  SKIPPED+=("Cursor onboarding hint (already shown)")
fi

# ── Global gitignore: ensure '.ai/' and '.worktrees/' are ignored everywhere ─

GLOBAL_IGNORE="${XDG_CONFIG_HOME:-$HOME/.config}/git/ignore"
mkdir -p "$(dirname "$GLOBAL_IGNORE")"
touch "$GLOBAL_IGNORE"
if ! grep -qxF '.ai/' "$GLOBAL_IGNORE"; then
  printf '\n# ai-dotfiles: per-repo session journal\n.ai/\n' >> "$GLOBAL_IGNORE"
  COPIED+=("global gitignore (.ai/ added)")
else
  SKIPPED+=("global gitignore (.ai/ already present)")
fi
if ! grep -qxF '.worktrees/' "$GLOBAL_IGNORE"; then
  printf '\n# ai-dotfiles: per-repo parallel-session worktrees\n.worktrees/\n' >> "$GLOBAL_IGNORE"
  COPIED+=("global gitignore (.worktrees/ added)")
else
  SKIPPED+=("global gitignore (.worktrees/ already present)")
fi

# ── git pre-commit hook: gate SKILL.md / command frontmatter ─────────────────
# Cross-agent by construction: fires on `git commit` no matter which agent
# staged the change (all commit through git), unlike a Claude-only PreToolUse
# hook. Symlinked from the repo so edits to the hook script are picked up
# without re-running setup.sh.
GIT_HOOK_SRC="$DOTFILES_DIR/extensions/hooks/pre-commit-skill-frontmatter.sh"
GIT_HOOK_DIR="$DOTFILES_DIR/.git/hooks"
if [[ -d "$GIT_HOOK_DIR" && -f "$GIT_HOOK_SRC" ]]; then
  GIT_HOOK_DEST="$GIT_HOOK_DIR/pre-commit"
  if [[ -L "$GIT_HOOK_DEST" && "$(readlink "$GIT_HOOK_DEST")" == "$GIT_HOOK_SRC" ]]; then
    SKIPPED+=("pre-commit hook (already installed)")
  else
    [[ -e "$GIT_HOOK_DEST" || -L "$GIT_HOOK_DEST" ]] && backup_if_needed "$GIT_HOOK_DEST"
    ln -sf "$GIT_HOOK_SRC" "$GIT_HOOK_DEST"
    SYMLINKED+=("pre-commit hook → extensions/hooks/pre-commit-skill-frontmatter.sh")
  fi
fi

# ── settings.json (copy logic for Claude/OpenCode) ───────────────────────────

# We still copy because symlinks are reported buggy in these agents.
# However, we use absolute paths in the final file.

sync_settings() {
  local tpl="$1"
  local dest="$2"
  local placeholder="$3"
  local replacement="$4"
  local mcp_target="${5:-}"

  [[ -f "$tpl" ]] || return 0

  local expected
  expected="$(sed "s|${placeholder}|${replacement}|g" "$tpl")"
  if [[ -n "$mcp_target" ]]; then
    expected="$(printf '%s' "$expected" | "$MCP_SYNC" merge "$mcp_target" "$MCP_MANIFEST")"
  fi
  local actual
  actual="$(cat "$dest" 2>/dev/null || true)"

  if [[ "$expected" == "$actual" ]]; then
    SKIPPED+=("$(basename "$dest") (already up to date)")
  else
    if [[ -e "$dest" && "$actual" != "$expected" ]]; then
      backup_if_needed "$dest"
    fi
    printf '%s\n' "$expected" > "$dest"
    COPIED+=("$(basename "$dest")")
  fi
}

# config/mcp-servers.json is the one MCP source for every agent. File-managed
# agents (OpenCode here, Cursor below) get it merged into their rendered config;
# CLI-managed agents (Claude, Codex, agy, Pi) are registered via their own
# `mcp add` further down (see DECISIONS.md 2026-11-22).
MCP_SYNC="$DOTFILES_DIR/scripts/sync-mcp.sh"
MCP_MANIFEST="$DOTFILES_DIR/config/mcp-servers.json"

sync_settings "$DOTFILES_DIR/config/settings.json.tpl" "$CLAUDE_DIR/settings.json" "@@CLAUDE_DIR@@" "$CLAUDE_DIR"
sync_settings "$DOTFILES_DIR/config/opencode.json.tpl" "$OPENCODE_DIR/opencode.json" "@@OPENCODE_DIR@@" "$OPENCODE_DIR" opencode

# ~/.gemini/antigravity-cli/settings.json is agy's own file - it rewrites model
# and trustedWorkspaces at runtime, so those keys are never touched here. Only
# the read-only command allowlist and enableTelemetry are managed, via a scoped
# deep-merge (config/agy-settings.json.tpl) rather than a full overwrite, so
# agy's runtime state survives every setup.sh run (see DECISIONS.md 2026-09-07).
AGY_SETTINGS_DEST="$AGY_ROOT/antigravity-cli/settings.json"
AGY_SETTINGS_BEFORE="$(cat "$AGY_SETTINGS_DEST" 2>/dev/null || true)"
if "$DOTFILES_DIR/scripts/sync-agy-settings.sh" "$DOTFILES_DIR/config/agy-settings.json.tpl" "$AGY_SETTINGS_DEST"; then
  if [[ "$(cat "$AGY_SETTINGS_DEST")" == "$AGY_SETTINGS_BEFORE" ]]; then
    SKIPPED+=("antigravity-cli/settings.json (already up to date)")
  else
    MERGED+=("antigravity-cli/settings.json")
  fi
else
  warn "agy settings merge failed"
fi

# ~/.codex/config.toml is intentionally NOT managed (removed 2026-08-03). Codex
# rewrites that file itself and now persists model, [features], [tui], and the
# Stop hook on its own. A merged block re-declared those tables, and TOML rejects
# a duplicate table - Codex hard-failed at startup with "duplicate key". Own your
# Codex config directly. MCP servers are the one exception: they go in through
# `codex mcp add`, Codex's own writer, never a managed block.
"$MCP_SYNC" merge cursor "$MCP_MANIFEST" < "$DOTFILES_DIR/config/cursor-mcp.json" > "$CURSOR_DIR/mcp.json"

# Claude keeps user-scope MCP servers in ~/.claude.json (settings.json cannot
# hold them), and Codex/agy/Pi own their MCP files, so each agent's CLI writes
# its own entry. Missing CLIs are skipped. OAuth sign-in is per agent.
if MCP_REGISTER_OUT="$("$MCP_SYNC" register "$MCP_MANIFEST")"; then
  while read -r mcp_state mcp_agent mcp_name _; do
    case "$mcp_state" in
      added) MERGED+=("MCP $mcp_name -> $mcp_agent") ;;
      *)     SKIPPED+=("MCP $mcp_name -> $mcp_agent ($mcp_state)") ;;
    esac
  done <<<"$MCP_REGISTER_OUT"
else
  warn "MCP registration failed (scripts/sync-mcp.sh register)"
fi

# ── Terminal configuration ───────────────────────────────────────────────────

# Keep user-owned terminal settings and replace only our labeled blocks.
if [[ "$OS_NAME" == "Darwin" ]]; then
  GHOSTTY_CONFIG_DIR="$HOME/Library/Application Support/com.mitchellh.ghostty"
else
  GHOSTTY_CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/ghostty"
fi

if [[ -f "$GHOSTTY_CONFIG_DIR/config.ghostty" ]]; then
  GHOSTTY_CONFIG="$GHOSTTY_CONFIG_DIR/config.ghostty"
elif [[ -f "$GHOSTTY_CONFIG_DIR/config" ]]; then
  GHOSTTY_CONFIG="$GHOSTTY_CONFIG_DIR/config"
else
  GHOSTTY_CONFIG="$GHOSTTY_CONFIG_DIR/config.ghostty"
fi

merge_managed_block "$DOTFILES_DIR/config/ghostty.conf.tpl" "$GHOSTTY_CONFIG" "ghostty AI sessions"
if [[ "$OS_NAME" == "Darwin" ]]; then
  merge_managed_block "$DOTFILES_DIR/config/ghostty-macos.conf.tpl" "$GHOSTTY_CONFIG" "ghostty macOS"
fi

# ── plugins ───────────────────────────────────────────────────────────────────

PLUGINS_FILE="$DOTFILES_DIR/config/plugins.txt"
if [[ -f "$PLUGINS_FILE" ]] && command -v claude &>/dev/null; then
  installed_list=$(claude plugin list 2>/dev/null | grep '❯' | awk '{print $2}' || true)
  while IFS= read -r line; do
    [[ "$line" =~ ^# ]] && continue
    [[ -z "$line" ]]    && continue
    plugin_id="$line"
    if echo "$installed_list" | grep -qF "$plugin_id"; then
      SKIPPED+=("$plugin_id (plugin already installed)")
    else
      if claude plugin install "$plugin_id" &>/dev/null; then
        INSTALLED_PLUGINS+=("$plugin_id")
      else
        warn "Plugin install failed: $plugin_id"
      fi
    fi
  done < "$PLUGINS_FILE"
fi

# ── Hugging Face CLI skill ─────────────────────────────────────────────────────
#
# hf-cli generates its skill live from the installed CLI version and writes
# real content straight to ~/.agents/skills/hf-cli (read directly by
# Codex/Cursor/OpenCode) - not a file this repo vendors. `hf` sometimes
# auto-symlinks that content into extensions/skills/hf-cli via its own
# project-detection heuristic (not cwd - verified unreliable to avoid by
# `cd`-ing elsewhere first), which collides with the shadow-cleanup loop
# above (it would `rm -rf` the real content next run, thinking it's a stray
# duplicate). Remove any such symlink defensively after each install instead
# of trying to prevent it (see DECISIONS.md 2026-08-10).
# huggingface_hub 2.x removed `--claude`: `-g` now links the skill into
# ~/.claude/skills itself (see DECISIONS.md 2026-12-10).

if command -v hf &>/dev/null; then
  if hf skills add -g --force &>/dev/null; then
    rm -f "$DOTFILES_DIR/extensions/skills/hf-cli"
    HF_SKILL+=("hf-cli (Claude/Codex/Cursor/OpenCode)")
  else
    warn "hf-cli skill install failed"
  fi
else
  SKIPPED+=("hf-cli skill (hf CLI not installed)")
fi

# ── Local models (Ollama) ─────────────────────────────────────────────────────

OLLAMA_CTX=16384
LOCAL_MODELS_FILE="$DOTFILES_DIR/config/local-models.txt"
OLLAMA_AVAILABLE=false

if ! command -v ollama &>/dev/null; then
  if [[ "$OS_NAME" == "Darwin" ]] && command -v brew &>/dev/null; then
    if brew install ollama; then
      command -v ollama &>/dev/null && OLLAMA_AVAILABLE=true
    else
      warn "Ollama install failed; models skipped"
    fi
  else
    warn "Ollama unavailable; install it from https://ollama.com/download"
  fi
else
  OLLAMA_AVAILABLE=true
fi

if [[ "$OLLAMA_AVAILABLE" != true ]]; then
  SKIPPED+=("Ollama local models (Ollama unavailable)")
fi

if [[ "$OLLAMA_AVAILABLE" == true ]]; then
  if [[ "$OS_NAME" == "Darwin" ]]; then
    current_ollama_ctx="$(launchctl getenv OLLAMA_CONTEXT_LENGTH 2>/dev/null || true)"
    if [[ "$current_ollama_ctx" != "$OLLAMA_CTX" ]]; then
      if launchctl setenv OLLAMA_CONTEXT_LENGTH "$OLLAMA_CTX"; then
        warn "Set Ollama context length to $OLLAMA_CTX; restart the running server to apply it"
      else
        warn "Could not set Ollama context length to $OLLAMA_CTX"
      fi
    fi
  fi

  ollama_server_available=false
  if command -v curl &>/dev/null && curl -sf --max-time 2 http://localhost:11434/api/version &>/dev/null; then
    ollama_server_available=true
  elif [[ "$OS_NAME" == "Darwin" ]] && command -v brew &>/dev/null; then
    if brew services start ollama; then
      sleep 1
      if curl -sf --max-time 2 http://localhost:11434/api/version &>/dev/null; then
        ollama_server_available=true
      fi
    else
      warn "Could not start Ollama; model pulls deferred"
    fi
  fi

  if [[ "$ollama_server_available" != true ]]; then
    warn "Ollama server unreachable; model pulls deferred"
    [[ -f "$LOCAL_MODELS_FILE" ]] && while IFS= read -r model || [[ -n "$model" ]]; do
      [[ "$model" =~ ^[[:space:]]*# ]] && continue
      [[ "$model" =~ ^[[:space:]]*$ ]] && continue
      SKIPPED+=("$model (Ollama server unreachable)")
    done < "$LOCAL_MODELS_FILE"
  elif [[ -f "$LOCAL_MODELS_FILE" ]]; then
    ollama_list="$(ollama list 2>/dev/null || true)"
    while IFS= read -r model || [[ -n "$model" ]]; do
      [[ "$model" =~ ^[[:space:]]*# ]] && continue
      [[ "$model" =~ ^[[:space:]]*$ ]] && continue
      if grep -qF -- "$model" <<< "$ollama_list"; then
        SKIPPED+=("$model (model already present)")
      else
        info "Pulling $model (this may be multi-GB)"
        if ollama pull "$model"; then
          PULLED+=("$model")
        else
          warn "Model pull failed: $model"
        fi
      fi
    done < "$LOCAL_MODELS_FILE"
  fi
fi

# ── summary ───────────────────────────────────────────────────────────────────

printf '\n\033[1mSummary\033[0m\n'

set +u
for f in "${COPIED[@]}"; do success "Copied:    $f"; done
for f in "${SYMLINKED[@]}"; do success "Symlinked: $f"; done
for f in "${MERGED[@]}"; do success "Merged:    $f"; done
for f in "${REMOVED[@]}"; do success "Removed:   $f"; done
for f in "${BACKED_UP[@]}"; do warn "Backed up: $f  →  $BACKUP_DIR/"; done
for f in "${SKIPPED[@]}"; do info "Skipped:   $f"; done
for f in "${INSTALLED_PLUGINS[@]}"; do success "Plugin:    $f"; done
for f in "${PULLED[@]}"; do success "Pulled:    $f"; done
for f in "${HF_SKILL[@]}"; do success "Refreshed: $f"; done

if [[ -n "${CURSOR_HINT:-}" ]]; then
  printf '\n\033[1mAction required\033[0m\n'
  warn "$CURSOR_HINT"
fi

if [[ ${#COPIED[@]} -eq 0 && ${#SYMLINKED[@]} -eq 0 && ${#MERGED[@]} -eq 0 && ${#REMOVED[@]} -eq 0 && ${#INSTALLED_PLUGINS[@]} -eq 0 && ${#PULLED[@]} -eq 0 ]]; then
  printf '\nNothing to do - already up to date.\n'
else
  printf '\nDone. AI agent settings are live.\n'
fi
set -u
