#!/usr/bin/env bash
set -euo pipefail

# Automatic upstream Zed -> Gradient Zed sync daemon script.
#
# Designed to run unattended via macOS launchd (every 6 hours) or manually:
#   ./script/auto-sync-upstream.sh [--force] [--dry-run]
#
# Behavior:
#   1. Fast zero-token pre-check against upstream stable vX.Y.Z tags.
#   2. If a new release exists, merges in an isolated git worktree (never touches
#      the user's main working tree) and always deletes the worktree + target/ on exit.
#   3. Auto-resolves mechanical conflicts (Cargo.lock, crates/zed/Cargo.toml version,
#      and files untouched by our fork since the merge base).
#   4. If semantic Rust conflicts remain or local cargo checks fail, invokes headless
#      `agy` inside the isolated worktree to resolve conflicts and fix API breaks.
#   5. Gates the push on zero conflict markers + passing local cargo check/tests,
#      then non-force pushes to origin/gradient-zed (which automatically triggers
#      gradient-zed-release.yml to build & publish the new macOS DMG release).

export PATH="/Users/iamqazolp/.local/bin:/Users/iamqazolp/.cargo/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export GIT_TERMINAL_PROMPT=0
export CARGO_PROFILE_DEV_DEBUG=0
export CARGO_INCREMENTAL=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
STATE_DIR="${HOME}/.local/state/gradient-zed-sync"
REPO_DIR="${GRADIENT_ZED_REPO:-${STATE_DIR}/repo.git}"
ORIGIN_URL="${GRADIENT_ZED_ORIGIN_URL:-https://github.com/iamqazolp/gradient-zed.git}"
UPSTREAM_URL="${GRADIENT_ZED_UPSTREAM_URL:-https://github.com/zed-industries/zed.git}"
LOG_FILE="${HOME}/Library/Logs/gradient-zed-sync.log"
LOCK_DIR="${STATE_DIR}/sync.lock"
WORKTREE_DIR="${STATE_DIR}/worktree"
ATTEMPTS_FILE="${STATE_DIR}/attempts"
MAX_ATTEMPTS="${MAX_ATTEMPTS:-2}"
MIN_FREE_GB="${MIN_FREE_GB:-6}"

FORCE=0
DRY_RUN=0
for arg in "$@"; do
  case "$arg" in
    --force) FORCE=1 ;;
    --dry-run) DRY_RUN=1 ;;
    -h|--help)
      echo "Usage: $0 [--force] [--dry-run]"
      exit 0
      ;;
    *)
      echo "Unknown option: $arg" >&2
      exit 2
      ;;
  esac
done

mkdir -p "${STATE_DIR}" "$(dirname "${LOG_FILE}")"

log() {
  local ts
  ts="$(date '+%Y-%m-%d %H:%M:%S')"
  echo "[${ts}] $*"
}

notify() {
  local title="$1"
  local message="$2"
  if command -v osascript >/dev/null 2>&1; then
    osascript -e "display notification \"${message//\"/\\\"}\" with title \"${title//\"/\\\"}\"" >/dev/null 2>&1 || true
  fi
}

cleanup() {
  if [[ -d "${WORKTREE_DIR}" ]]; then
    log "Cleaning up temporary worktree ${WORKTREE_DIR}..."
    git -C "${REPO_DIR}" worktree remove --force "${WORKTREE_DIR}" >/dev/null 2>&1 || true
    rm -rf "${WORKTREE_DIR}"
    git -C "${REPO_DIR}" worktree prune >/dev/null 2>&1 || true
  fi
  if [[ -d "${LOCK_DIR}" ]] && [[ "$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)" == "$$" ]]; then
    rm -rf "${LOCK_DIR}"
  fi
}
trap cleanup EXIT

acquire_lock() {
  if mkdir "${LOCK_DIR}" 2>/dev/null; then
    echo "$$" > "${LOCK_DIR}/pid"
    return 0
  fi

  local existing_pid
  existing_pid="$(cat "${LOCK_DIR}/pid" 2>/dev/null || true)"
  if [[ -n "${existing_pid}" ]] && kill -0 "${existing_pid}" 2>/dev/null; then
    log "Another sync run is already active (pid=${existing_pid}); exiting."
    exit 0
  fi

  log "Reclaiming stale lock (previous pid=${existing_pid:-unknown})."
  rm -rf "${LOCK_DIR}"
  mkdir "${LOCK_DIR}"
  echo "$$" > "${LOCK_DIR}/pid"
}

get_attempts() {
  local tag="$1"
  if [[ -f "${ATTEMPTS_FILE}" ]]; then
    awk -F: -v t="$tag" '$1 == t { print $2 }' "${ATTEMPTS_FILE}" | tail -n 1
  fi
}

record_attempt() {
  local tag="$1"
  local count="$2"
  printf '%s:%s\n' "${tag}" "${count}" > "${ATTEMPTS_FILE}"
}

clear_attempts() {
  rm -f "${ATTEMPTS_FILE}"
}

check_disk_space() {
  local avail_kb avail_gb
  avail_kb="$(df -Pk / | awk 'NR==2 { print $4 }')"
  avail_gb="$(( avail_kb / 1024 / 1024 ))"
  if (( avail_gb < MIN_FREE_GB )); then
    log "Only ${avail_gb} GiB free on / (need >= ${MIN_FREE_GB} GiB); deferring sync."
    notify "Gradient Zed Sync Deferred" "Low disk space (${avail_gb} GiB free). Free space to sync ${LATEST_TAG}."
    exit 0
  fi
}

run_local_checks() {
  local wt="$1"
  (
    cd "${wt}"
    cargo check -p gpui -p ui -p ui_input -p gradient_studio -p mermaid_render -p release_channel
    cargo test -p gradient_studio --lib
    cargo test -p mermaid_render --lib
  )
}

has_conflict_markers() {
  local wt="$1"
  grep -rnE '^(<<<<<<< |=======$|>>>>>>> )' \
    "${wt}/crates" "${wt}/.github" "${wt}/tooling" "${wt}/assets" "${wt}/script" \
    "${wt}/Cargo.toml" "${wt}/Cargo.lock" >/dev/null 2>&1
}

auto_resolve_mechanical_conflicts() {
  local wt="$1"
  local tag="$2"
  local version="${tag#v}"
  local merge_base
  merge_base="$(git -C "${wt}" merge-base HEAD "${tag}")"

  local unmerged
  unmerged="$(git -C "${wt}" diff --name-only --diff-filter=U || true)"
  [[ -z "${unmerged}" ]] && return 0

  while IFS= read -r file; do
    [[ -z "${file}" ]] && continue

    if [[ "${file}" == "Cargo.lock" ]]; then
      log "Auto-resolving Cargo.lock (--theirs; cargo check will update gradient_studio entries)."
      git -C "${wt}" checkout --theirs -- Cargo.lock
      git -C "${wt}" add Cargo.lock
      continue
    fi

    if [[ "${file}" == "crates/zed/Cargo.toml" ]]; then
      if python3 - "${wt}/crates/zed/Cargo.toml" "${version}" <<'PY'
import re, sys
path, version = sys.argv[1], sys.argv[2]
text = open(path, "r", encoding="utf-8").read()
pattern = re.compile(
    r"<<<<<<< HEAD\nversion = \"[^\"]+\"\n=======\nversion = \"" + re.escape(version) + r"\"\n>>>>>>> [^\n]+\n"
)
new_text, count = pattern.subn(f'version = "{version}"\n', text)
if count > 0 and "<<<<<<< " not in new_text:
    open(path, "w", encoding="utf-8").write(new_text)
    sys.exit(0)
sys.exit(1)
PY
      then
        log "Auto-resolving crates/zed/Cargo.toml version -> ${version}."
        git -C "${wt}" add crates/zed/Cargo.toml
        continue
      fi
    fi

    # If our fork never modified this file since the merge base, upstream's version is canonical.
    if git -C "${wt}" diff --quiet "${merge_base}" HEAD -- "${file}" 2>/dev/null; then
      log "Auto-resolving untouched upstream file: ${file} (--theirs)."
      git -C "${wt}" checkout --theirs -- "${file}"
      git -C "${wt}" add "${file}"
    fi
  done <<< "${unmerged}"
}

run_agy_resolution() {
  local wt="$1"
  local tag="$2"
  local reason="$3"

  if ! command -v agy >/dev/null 2>&1; then
    log "ERROR: agy CLI not found on PATH; cannot auto-resolve conflicts."
    return 1
  fi

  local prompt
  read -r -d '' prompt <<'EOF' || true
You are running inside an isolated git worktree of iamqazolp/gradient-zed at __WORKTREE_DIR__.
A merge of upstream Zed stable tag __LATEST_TAG__ into gradient-zed is currently in progress (__REASON__).

Complete the merge of __LATEST_TAG__ cleanly in this worktree ONLY (never touch __REPO_DIR__ directly):

1. Inspect `git status --short` and resolve ALL remaining merge conflicts cleanly.
2. Preserve all Gradient Zed fork customizations while adopting upstream __LATEST_TAG__ improvements:
   - Gradient Studio, 4-corner radial aurora mesh, dynamic paint replay in `crates/gpui/src/scene.rs` and `crates/gpui/src/window.rs`, Metal shader case 4 in `crates/gpui_apple/src/shaders.metal`, Mermaid raw-theme colors in `crates/markdown/src/mermaid.rs` and `crates/mermaid_render`.
   - AgyNotice IPC bridge and ACP auto-reconnect in `crates/acp_thread` and `crates/agent_ui/src/conversation_view.rs`.
   - 1-line collapsed terminal command cards in `crates/agent_ui/src/conversation_view/thread_view.rs`.
   - Gradient Zed app IDs (`dev.iamqazolp.GradientZed*` on macOS/Linux, `GradientZed*` on Windows) in `crates/release_channel/src/lib.rs`.
   - GitHub Releases updater routing in `crates/auto_update/src/auto_update.rs`.
   - Version `__VERSION__` in `crates/zed/Cargo.toml`, and `Cargo.lock` matching upstream __LATEST_TAG__ plus `gradient_studio`.
3. Statically audit files modified by BOTH our fork and upstream __LATEST_TAG__ (especially `crates/editor`, `crates/agent_ui`, `crates/workspace`, `crates/sidebar`, `crates/markdown`, `crates/gpui_apple/src/shaders.metal`, `crates/zed`) for any API breakage that will not compile locally due to missing local `cmake` or `metal`.
4. Verify zero conflict markers remain and run:
   `CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0 cargo check -p gpui -p ui -p ui_input -p gradient_studio -p mermaid_render -p release_channel && CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0 cargo test -p gradient_studio --lib && CARGO_PROFILE_DEV_DEBUG=0 CARGO_INCREMENTAL=0 cargo test -p mermaid_render --lib`
5. Fix any compile/test failures until all commands above exit 0.
6. Stage all resolved files and commit the merge with message: `chore: merge upstream Zed __LATEST_TAG__ into gradient-zed`.
7. Do NOT run `git push`; the calling script will run a final verification gate and push.
EOF
  prompt="${prompt//__WORKTREE_DIR__/${wt}}"
  prompt="${prompt//__LATEST_TAG__/${tag}}"
  prompt="${prompt//__VERSION__/${tag#v}}"
  prompt="${prompt//__REASON__/${reason}}"
  prompt="${prompt//__REPO_DIR__/${REPO_DIR}}"

  log "Invoking headless agy in ${wt} to resolve ${tag} (${reason})..."
  (
    cd "${wt}"
    agy -p "${prompt}" \
      --dangerously-skip-permissions \
      --disable-slash-commands \
      --effort high \
      --print-timeout 25m
  )
}

acquire_lock

if [[ ! -f "${REPO_DIR}/HEAD" && ! -d "${REPO_DIR}/.git" ]]; then
  log "Initializing isolated bare repository at ${REPO_DIR}..."
  git clone --bare --single-branch --branch gradient-zed "${ORIGIN_URL}" "${REPO_DIR}"
fi

# Ensure remotes point to canonical URLs.
if ! git -C "${REPO_DIR}" remote get-url origin >/dev/null 2>&1; then
  git -C "${REPO_DIR}" remote add origin "${ORIGIN_URL}"
fi
if ! git -C "${REPO_DIR}" remote get-url upstream >/dev/null 2>&1; then
  git -C "${REPO_DIR}" remote add upstream "${UPSTREAM_URL}"
fi

LATEST_TAG="$(git -C "${REPO_DIR}" ls-remote --tags --refs upstream 'refs/tags/v*' \
  | awk '{print $2}' \
  | sed 's|^refs/tags/||' \
  | grep -E '^v[0-9]+\.[0-9]+\.[0-9]+$' \
  | sort -V \
  | tail -n 1 || true)"

if [[ -z "${LATEST_TAG}" ]]; then
  log "Could not resolve any upstream vX.Y.Z tag (offline or transient network error)."
  exit 0
fi

# Fetch origin/gradient-zed and the single target upstream tag.
git -C "${REPO_DIR}" fetch --no-tags origin +refs/heads/gradient-zed:refs/remotes/origin/gradient-zed
git -C "${REPO_DIR}" fetch --no-tags --force upstream "refs/tags/${LATEST_TAG}:refs/tags/${LATEST_TAG}"

if git -C "${REPO_DIR}" merge-base --is-ancestor "${LATEST_TAG}" refs/remotes/origin/gradient-zed; then
  log "Up to date: origin/gradient-zed already includes ${LATEST_TAG}."
  clear_attempts
  exit 0
fi

log "New upstream Zed stable release detected: ${LATEST_TAG}"

if (( DRY_RUN == 1 )); then
  log "[dry-run] Would merge ${LATEST_TAG} into gradient-zed and push."
  exit 0
fi

PREV_ATTEMPTS="$(get_attempts "${LATEST_TAG}" || true)"
PREV_ATTEMPTS="${PREV_ATTEMPTS:-0}"
if (( FORCE == 0 )) && (( PREV_ATTEMPTS >= MAX_ATTEMPTS )); then
  log "Skipping ${LATEST_TAG}: already attempted ${PREV_ATTEMPTS}/${MAX_ATTEMPTS} times. Run with --force to retry."
  exit 0
fi

check_disk_space
record_attempt "${LATEST_TAG}" "$(( PREV_ATTEMPTS + 1 ))"

# Prepare clean isolated worktree.
if [[ -d "${WORKTREE_DIR}" ]]; then
  git -C "${REPO_DIR}" worktree remove --force "${WORKTREE_DIR}" >/dev/null 2>&1 || true
  rm -rf "${WORKTREE_DIR}"
  git -C "${REPO_DIR}" worktree prune >/dev/null 2>&1 || true
fi

git -C "${REPO_DIR}" worktree add --detach "${WORKTREE_DIR}" refs/remotes/origin/gradient-zed

log "Starting merge of ${LATEST_TAG} in isolated worktree..."
MERGE_OK=1
if ! git -C "${WORKTREE_DIR}" merge --no-ff --no-commit "${LATEST_TAG}"; then
  MERGE_OK=0
fi

if (( MERGE_OK == 0 )); then
  auto_resolve_mechanical_conflicts "${WORKTREE_DIR}" "${LATEST_TAG}"
fi

REMAINING_CONFLICTS="$(git -C "${WORKTREE_DIR}" diff --name-only --diff-filter=U || true)"
NEED_AGY=0
AGY_REASON=""

if [[ -n "${REMAINING_CONFLICTS}" ]]; then
  log "Remaining semantic conflicts require AI resolution:"
  echo "${REMAINING_CONFLICTS}"
  NEED_AGY=1
  AGY_REASON="remaining merge conflicts: $(echo "${REMAINING_CONFLICTS}" | tr '\n' ' ')"
else
  log "No semantic conflicts remain; running fast-path local checks..."
  if ! run_local_checks "${WORKTREE_DIR}"; then
    log "Fast-path local checks failed; handing off to agy..."
    NEED_AGY=1
    AGY_REASON="local cargo check/test failed after clean merge"
  fi
fi

if (( NEED_AGY == 1 )); then
  if ! run_agy_resolution "${WORKTREE_DIR}" "${LATEST_TAG}" "${AGY_REASON}"; then
    log "ERROR: agy resolution failed for ${LATEST_TAG}."
    notify "Gradient Zed Sync Failed" "Auto-sync for ${LATEST_TAG} failed. Check ~/Library/Logs/gradient-zed-sync.log"
    exit 1
  fi
fi

# Final verification gate before committing & pushing.
UNMERGED_AFTER="$(git -C "${WORKTREE_DIR}" diff --name-only --diff-filter=U || true)"
if [[ -n "${UNMERGED_AFTER}" ]]; then
  log "ERROR: Unmerged files still present after resolution: ${UNMERGED_AFTER}"
  notify "Gradient Zed Sync Failed" "Unmerged files remain for ${LATEST_TAG}."
  exit 1
fi

if has_conflict_markers "${WORKTREE_DIR}"; then
  log "ERROR: Conflict markers detected after resolution."
  notify "Gradient Zed Sync Failed" "Conflict markers remain for ${LATEST_TAG}."
  exit 1
fi

log "Running final verification gate (cargo check + unit tests)..."
if ! run_local_checks "${WORKTREE_DIR}"; then
  log "ERROR: Final verification gate failed for ${LATEST_TAG}."
  notify "Gradient Zed Sync Failed" "Local checks failed for ${LATEST_TAG}."
  exit 1
fi

# Commit if MERGE_HEAD is still active or working tree has staged/unstaged changes.
if [[ -f "${WORKTREE_DIR}/.git" ]] || [[ -d "${WORKTREE_DIR}/.git" ]]; then
  if git -C "${WORKTREE_DIR}" rev-parse -q --verify MERGE_HEAD >/dev/null 2>&1 || [[ -n "$(git -C "${WORKTREE_DIR}" status --porcelain)" ]]; then
    git -C "${WORKTREE_DIR}" add -A
    git -C "${WORKTREE_DIR}" commit -m "chore: merge upstream Zed ${LATEST_TAG} into gradient-zed"
  fi
fi

if ! git -C "${WORKTREE_DIR}" merge-base --is-ancestor "${LATEST_TAG}" HEAD; then
  log "ERROR: ${LATEST_TAG} is not an ancestor of worktree HEAD."
  exit 1
fi

if ! git -C "${WORKTREE_DIR}" merge-base --is-ancestor refs/remotes/origin/gradient-zed HEAD; then
  log "ERROR: origin/gradient-zed is not an ancestor of worktree HEAD."
  exit 1
fi

log "Pushing merged ${LATEST_TAG} to origin/gradient-zed..."
if ! git -C "${WORKTREE_DIR}" push origin HEAD:refs/heads/gradient-zed; then
  log "ERROR: git push to origin/gradient-zed failed (remote may have moved)."
  notify "Gradient Zed Sync Push Failed" "Merge for ${LATEST_TAG} succeeded, but push was rejected."
  exit 1
fi

clear_attempts

# Fast-forward non-bare checkout only if it is on gradient-zed and completely clean.
if [[ -d "${REPO_DIR}/.git" ]]; then
  CURRENT_BRANCH="$(git -C "${REPO_DIR}" rev-parse --abbrev-ref HEAD 2>/dev/null || true)"
  if [[ "${CURRENT_BRANCH}" == "gradient-zed" ]] && [[ -z "$(git -C "${REPO_DIR}" status --porcelain)" ]]; then
    git -C "${REPO_DIR}" fetch --no-tags origin +refs/heads/gradient-zed:refs/remotes/origin/gradient-zed >/dev/null 2>&1 || true
    git -C "${REPO_DIR}" merge --ff-only refs/remotes/origin/gradient-zed >/dev/null 2>&1 || true
    log "Fast-forwarded local ${REPO_DIR} checkout to origin/gradient-zed."
  fi
fi

log "SUCCESS: Synced Gradient Zed to upstream ${LATEST_TAG}. GitHub Actions release build will run automatically."
notify "Gradient Zed Synced (${LATEST_TAG})" "Merged ${LATEST_TAG}, verified tests, and triggered macOS DMG release build."
