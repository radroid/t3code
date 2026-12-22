#!/usr/bin/env bash
#
# coil upstream sync — merge upstream/main into the fork's main and verify.
#
# Implements the mechanical core of A4 (daily sync), as amended 2026-09-02: the fork MERGES
# upstream rather than rebasing onto it. `main` only ever fast-forwards, no step rewrites
# history and no step force-pushes, so worktrees, tags, open PRs and in-flight branches all
# stay anchored. Locally testable and reused by .github/workflows/coil-upstream-sync.yml.
# Writes a machine-readable status file and uses exit codes so a caller (workflow or agent)
# can decide whether to push / escalate.
#
#   exit 0  = clean merge, verification green  -> caller may push (a plain fast-forward)
#   exit 10 = upstream unchanged, nothing to do (no-op)
#   exit 20 = merge conflict (merge aborted, working tree restored, nothing pushed)
#   exit 30 = merge clean but verification failed (nothing pushed)
#
# There is no dropped-patch exit any more (it used to be 40). A rebase replays each fork
# commit and can silently drop one that upstream absorbed; a merge replays nothing, so every
# fork commit stays reachable from `main` by construction and there is nothing to detect.
#
# Status file (default: ./coil-sync-status.json) always written before exit.
#
# Env:
#   UPSTREAM_REMOTE   (default: upstream)
#   UPSTREAM_BRANCH   (default: main)
#   LOCAL_BRANCH      (default: main)
#   RUN               command prefix for package scripts (default: "vp run")
#   VERIFY            space-separated script names (default: "check test")
#   STATUS_FILE       (default: ./coil-sync-status.json)
#   SKIP_VERIFY=1     merge only, skip verification (used by callers that verify separately)
#   LOCKFILE_INSTALL  command that re-resolves pnpm-lock.yaml when it is the only conflict
#                     (default: "vp i -- --no-frozen-lockfile --yes")
#   DEPS_INSTALL      command run before verify when the merge changed dependencies (default: "vp i")
#
set -uo pipefail

UPSTREAM_REMOTE="${UPSTREAM_REMOTE:-upstream}"
UPSTREAM_BRANCH="${UPSTREAM_BRANCH:-main}"
LOCAL_BRANCH="${LOCAL_BRANCH:-main}"
RUN="${RUN:-vp run}"
VERIFY="${VERIFY:-check test}"
STATUS_FILE="${STATUS_FILE:-./coil-sync-status.json}"
SKIP_VERIFY="${SKIP_VERIFY:-0}"
# CI defaults pnpm to --frozen-lockfile, which would refuse the very re-resolution this is for.
LOCKFILE_INSTALL="${LOCKFILE_INSTALL:-vp i -- --no-frozen-lockfile --yes}"
DEPS_INSTALL="${DEPS_INSTALL:-vp i}"

# --- json status helper (no jq dependency) ----------------------------------
json_escape() { python3 -c 'import json,sys; print(json.dumps(sys.stdin.read()))' <<<"$1"; }

write_status() {
  # args: kind result [detail]
  local kind="$1" result="$2" detail="${3:-}"
  {
    printf '{\n'
    printf '  "kind": "daily",\n'
    printf '  "result": "%s",\n' "$result"
    printf '  "upstream_range": %s,\n' "$(json_escape "${UPSTREAM_RANGE:-}")"
    printf '  "upstream_head": %s,\n' "$(json_escape "${UPSTREAM_HEAD:-}")"
    printf '  "conflicted_files": %s,\n' "$(json_escape "${CONFLICTED:-}")"
    printf '  "culprit_commits": %s,\n' "$(json_escape "${CULPRITS:-}")"
    printf '  "failing_step": %s,\n' "$(json_escape "${FAILING_STEP:-}")"
    printf '  "patch_manifest": %s,\n' "$(json_escape "${MANIFEST:-}")"
    printf '  "detail": %s\n' "$(json_escape "$detail")"
    printf '}\n'
  } >"$STATUS_FILE"
}

fail() { echo "ERROR: $*" >&2; }

# These upstream workflows, and the upstream tests that read them, are intentionally absent from
# the fork. Keep this policy beside the merge that can reintroduce them: a modify/delete conflict
# is resolved as deleted, and an upstream delete-then-readd is removed before the merge commit is
# created.
retire_upstream_workflows() {
  local path
  while IFS= read -r path; do
    [[ -z "$path" ]] && continue
    if [[ -n "$(git ls-files -- "$path")" ]]; then
      git rm -f -- "$path" >/dev/null
      echo "→ preserving retired workflow deletion: $path"
    fi
  done <<'EOF'
.github/workflows/ci.yml
.github/workflows/cursor-hygiene-webhook.yml
.github/workflows/deploy-relay.yml
.github/workflows/desktop-macos-preview.yml
.github/workflows/desktop-macos-preview-publish.yml
.github/workflows/issue-labels.yml
.github/workflows/issue-vouch.yml
.github/workflows/mobile-android-apk.yml
.github/workflows/mobile-eas-preview.yml
.github/workflows/mobile-eas-preview-fork.yml
.github/workflows/mobile-eas-production.yml
.github/workflows/mobile-fingerprint-check.yml
.github/workflows/mobile-showcase-screenshots.yml
.github/workflows/pr-size.yml
.github/workflows/pr-vouch.yml
.github/workflows/publish-aur.yml
.github/workflows/release-desktop.yml
.github/workflows/relay-preview.yml
.github/workflows/relay-preview-cleanup.yml
.github/workflows/release.yml
.github/workflows/stale-needs-more-info.yml
.github/workflows/thread-transfer-report.yml
.github/workflows/web-preview.yml
scripts/notify-discord-release.test.ts
EOF
}

command -v git >/dev/null || { fail "git not found"; exit 1; }

# --- fetch upstream ----------------------------------------------------------
echo "→ fetching $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
if ! git fetch "$UPSTREAM_REMOTE" "$UPSTREAM_BRANCH" --tags --quiet; then
  FAILING_STEP="fetch"
  write_status daily error "could not fetch $UPSTREAM_REMOTE/$UPSTREAM_BRANCH"
  exit 1
fi

UPSTREAM_HEAD="$(git rev-parse "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")"
LOCAL_HEAD="$(git rev-parse "$LOCAL_BRANCH")"
MERGE_BASE="$(git merge-base "$LOCAL_BRANCH" "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH")"

# Patch manifest = the fork's own commits, i.e. everything on local that upstream does not
# have. --no-merges drops the sync merges themselves, which are not fork changes; the list is
# the same before and after a merge, since a merge never rewrites a commit.
MANIFEST="$(git log --oneline --no-merges "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH..$LOCAL_BRANCH" | head -100 || true)"

# --- no-op if upstream hasn't advanced beyond our merge base ----------------
if [[ "$MERGE_BASE" == "$UPSTREAM_HEAD" ]]; then
  echo "→ upstream unchanged since last sync; nothing to do"
  write_status daily noop "upstream/$UPSTREAM_BRANCH already merged"
  exit 10
fi

UPSTREAM_RANGE="$(git log --oneline "$MERGE_BASE..$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" | head -100 || true)"
UPSTREAM_COUNT="$(git rev-list --count "$MERGE_BASE..$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" || echo 0)"
FORK_COUNT="$(git rev-list --count --no-merges "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH..$LOCAL_BRANCH" || echo 0)"

echo "→ merging $UPSTREAM_REMOTE/$UPSTREAM_BRANCH ($UPSTREAM_COUNT commits) into $LOCAL_BRANCH ($FORK_COUNT fork commits)"
# Checked, not assumed. An unclean tree (or a missing branch) makes this fail, and an unchecked
# failure leaves the script merging into whatever branch happened to be out — then reporting ok.
git checkout -q "$LOCAL_BRANCH" || {
  FAILING_STEP="checkout"
  write_status daily error "could not check out $LOCAL_BRANCH"
  exit 1
}

# --no-ff so the sync is always one reviewable merge commit with a subject that names the
# absorbed range, even in the degenerate case where the fork has nothing of its own left.
# --no-commit leaves one policy step before the commit: retired upstream workflows stay deleted.
MERGE_MSG="chore(coil): merge $UPSTREAM_REMOTE/$UPSTREAM_BRANCH $(git rev-parse --short "$UPSTREAM_HEAD") ($UPSTREAM_COUNT commits)"

if ! git merge --no-ff --no-commit "$UPSTREAM_REMOTE/$UPSTREAM_BRANCH"; then
  ORIGINAL_CONFLICTS="$(git diff --name-only --diff-filter=U | sort -u | tr '\n' ' ')"
  if [[ ! -e "$(git rev-parse --git-path MERGE_HEAD)" ]]; then
    fail "merge failed before starting: $ORIGINAL_CONFLICTS"
    write_status daily error "merge failed before creating MERGE_HEAD"
    exit 1
  fi

  retire_upstream_workflows
  REMAINING_CONFLICTS="$(git diff --name-only --diff-filter=U | sort -u | tr '\n' ' ')"
  CONFLICTED="$REMAINING_CONFLICTS"
  # The lockfile is never merged by hand: the fork's is upstream's plus its own importers and
  # security pins, so when it is the only conflict, start from upstream's and re-resolve. Verify
  # still runs on the result. Any other conflict escalates exactly as before.
  if [[ "$REMAINING_CONFLICTS" == "pnpm-lock.yaml " ]]; then
    echo "→ re-resolving pnpm-lock.yaml from upstream's: $LOCKFILE_INSTALL"
    if git checkout --theirs -- pnpm-lock.yaml && bash -c "$LOCKFILE_INSTALL" &&
      git add -- pnpm-lock.yaml; then
      REMAINING_CONFLICTS=""
      CONFLICTED=""
    else
      LOCKFILE_FAILED=" (re-resolving it failed)"
    fi
  fi
  if [[ -z "$REMAINING_CONFLICTS" ]]; then
    echo "→ all merge conflicts were retired upstream workflows or the lockfile"
  else
    # Which upstream commits touched the conflicted files (the likely culprits).
    if [[ -n "$REMAINING_CONFLICTS" ]]; then
      # shellcheck disable=SC2086
      CULPRITS="$(git log --oneline "$MERGE_BASE..$UPSTREAM_REMOTE/$UPSTREAM_BRANCH" -- $REMAINING_CONFLICTS | head -40 || true)"
    fi
    git merge --abort || true
    fail "merge conflict in: $REMAINING_CONFLICTS${LOCKFILE_FAILED:-}"
    # `git merge --abort` restores the pre-merge tree, but it can itself fail. Confirm the merge
    # really is gone before claiming it: nothing pushes either way, but a half-aborted merge left
    # in the checkout is the one outcome a human has to be told about. Only merge residue counts —
    # an unrelated local edit is not this script's business to report or to clean up.
    if [[ -n "$(git ls-files --unmerged)" ]] || [[ -e "$(git rev-parse --git-path MERGE_HEAD)" ]]; then
      fail "merge --abort did not restore the checkout; it is still mid-merge. Recover by hand ('git merge --abort', or 'git reset --hard $LOCAL_HEAD' if you have nothing else in the tree)"
      write_status daily conflict "merge aborted but the checkout is still mid-merge; needs manual recovery to $LOCAL_HEAD"
      exit 20
    fi
    write_status daily conflict "merge aborted; working tree restored${LOCKFILE_FAILED:-}"
    exit 20
  fi
fi

retire_upstream_workflows
# Upstream's pre-commit hook gates authoring, not merges; the verify step below is the gate.
if ! git commit --no-verify -m "$MERGE_MSG"; then
  FAILING_STEP="commit"
  write_status daily error "merge resolved but the merge commit could not be created"
  exit 1
fi

# --- verify ------------------------------------------------------------------
if [[ "$SKIP_VERIFY" == 1 ]]; then
  echo "→ SKIP_VERIFY set; merge clean, leaving verification to caller"
  write_status daily merged "merge clean; verification skipped"
  exit 0
fi

# The caller installed against the pre-merge tree, so a cleanly merged lockfile or a new
# workspace package would otherwise verify against missing node_modules.
if ! git diff --quiet "$LOCAL_HEAD" HEAD -- pnpm-lock.yaml pnpm-workspace.yaml package.json '**/package.json'; then
  echo "→ the merge changed dependencies; installing: $DEPS_INSTALL"
  if ! bash -c "$DEPS_INSTALL"; then
    FAILING_STEP="install"
    fail "verification step 'install' failed"
    write_status daily verify-failed "merge clean but 'install' failed"
    exit 30
  fi
fi

# Each verify script is one `$RUN <script>`, except `test`, which runs the web suite on its own
# after everything else. coil-ci.yml gives web its own runner for the same reason: alongside
# mobile and desktop on one ubuntu-latest runner, `MessagesTimeline.test.tsx` blows the 30s its
# `beforeAll` pins in-file (3 of 3 runs at the 2026-10-08 sync), and `--hookTimeout` cannot
# override an in-file value. `@t3tools/monorepo` is the root package, whose `test` is
# `vp run -r test` and would re-run web. Web runs as two shards so each gets a fresh headless
# Chromium, which lost its page late in one full run (see coil-ci.yml's test_web).
# --testTimeout because apps/web pins 15s (tuned for upstream's blacksmith runners), too tight
# for an upstream CPU-bound test here. 120s is the highest any package configures
# (apps/server), so it never LOWERS a package's own budget. --hookTimeout is NOT implied by
# --testTimeout: a beforeAll/beforeEach carries its own budget.
# ensure:electron runs first so parallel desktop test files do not race Electron's first-import
# download.
# Keep in sync with `.github/workflows/coil-ci.yml`.
# The -t skips two upstream server tests these runners break (see coil-ci.yml's test_server) and
# one that reads the retired desktop-macos-preview-publish.yml (see coil-ci.yml's test).
# Its pattern has no spaces because each command below is word-split.
TEST_FLAGS="--testTimeout=120000 --hookTimeout=120000 -t ^(?!.*(compares\\sthe\\schecked-out\\sbranch\\swithout\\sa\\sfull\\sstatus|opens\\sa\\sloopback\\sserver\\sto\\sprivate\\snetworks|packages\\sthe\\smacOS\\spreview.s\\sPR\\sbundle\\sas\\suntrusted))"
for script in $VERIFY; do
  if [[ "$script" == "test" ]]; then
    commands=(
      "$RUN --filter @t3tools/desktop ensure:electron"
      "$RUN --filter !@t3tools/monorepo --filter !@t3tools/web test $TEST_FLAGS"
      "$RUN --filter @t3tools/web test --shard 1/2 $TEST_FLAGS"
      "$RUN --filter @t3tools/web test --shard 2/2 $TEST_FLAGS"
    )
  else
    commands=("$RUN $script")
  fi
  for cmd in "${commands[@]}"; do
    echo "→ verify: $cmd"
    # shellcheck disable=SC2086
    if ! $cmd; then
      FAILING_STEP="$script"
      fail "verification step '$script' failed"
      write_status daily verify-failed "merge clean but '$script' failed"
      exit 30
    fi
  done
done

write_status daily ok "merge clean and verification green"
echo "✓ sync clean and verified"
exit 0
