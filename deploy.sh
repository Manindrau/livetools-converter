#!/bin/bash
#
# Build-before-replace deployment for livetools-converter.
#
# Guarantees:
#   1. The production container is NEVER stopped/removed until the candidate
#      image has been built AND validated (health + gitSha + soffice) on a
#      loopback-only side port.
#   2. The production image tag (livetools-converter:latest) is only moved
#      AFTER the new container passes its live health check.
#   3. Rollback artifacts are always preserved:
#        - image:     livetools-converter:rollback-<timestamp>
#        - container: converter-rollback-<timestamp> (previous container, kept
#                     with its ORIGINAL image, config and GIT_SHA)
#      The failed new container is renamed to converter-failed-<ts> and removed
#      only AFTER restoration is verified (health + original GIT_SHA).
#      Older rollback containers are removed only AFTER the latest deployment
#      passed live verification. No image/volume pruning is ever performed.
#   4. Interrupted deployments are recovered before the new deploy starts
#      (stopped/missing converter restored from rollback artifacts).
#
# NOTE (CI): .github/workflows/deploy.yml runs `cd ~/ToolWebsite && git pull
# origin main && bash deploy.sh` — the repository is pulled EXACTLY ONCE, before
# bash starts reading this file, so this script never pulls again (the running
# script can therefore never be rewritten under itself). When running manually,
# run `git pull` first as well.
#
# Testability: all executable work lives in main(); sourcing this file only
# defines functions/constants (mock tests source it and stub `docker`).
# Shell options are NOT set here — sourcing must not change the caller's shell
# options. `set -euo pipefail` is enabled in the execution guard before main().

# --- constants (side-effect free, safe at source time) -----------------------
APP=converter
ROLLBACK_PREFIX="${APP}-rollback"
VALIDATE_CONTAINER="${APP}-validate"
LATEST_TAG="livetools-converter:latest"
VALIDATE_URL="http://127.0.0.1:3999/health"
LIVE_URL="http://127.0.0.1:3000/health"
HEALTH_FILE=/tmp/lt-deploy-health.json
HEALTH_RETRIES=30   # 30 x 2s = 60s per health phase

# --- per-run state -----------------------------------------------------------
GIT_SHA=""
SHORT_SHA=""
CANDIDATE_TAG=""
SWAPPED=0            # 1 once we stop/replace production
ROLLBACK_DONE=0      # makes rollback() idempotent
PREV_IMAGE=""        # image ID of the container being replaced
PREV_GIT_SHA=""      # ORIGINAL GIT_SHA env of the container being replaced
ROLLBACK_CONTAINER="" # unique name for this run's parked previous container
ROLLBACK_TAG=""       # unique rollback image tag for this run
PROTECTION_DEGRADED=0 # set to 1 if any artifact name could NOT be persisted:
                      # disables automatic cleanup for this deployment (fail-closed)

log() { echo "==> $*"; }

# --- container helpers (docker is resolved at call time -> mockable) --------
container_exists() { docker inspect "$1" >/dev/null 2>&1; }

container_running() {
  [ "$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null)" = "true" ]
}

# Tri-state name verification — distinguishes Docker-CONFIRMED absence from an
# inspection FAILURE. container_exists() alone cannot (both are exit!=0).
#   PRESENT | ABSENT (Docker says "No such container") | UNKNOWN (any error)
container_name_state() {
  local rc=0 probe
  docker inspect "$1" >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 0 ]; then echo "PRESENT"; return 0; fi
  probe=$(docker inspect "$1" 2>&1) || true
  case "$probe" in
    *[Nn]o\ such*) echo "ABSENT"; return 0 ;;
  esac
  echo "UNKNOWN"
}

# Tri-state run state — only an EXACT inspection result counts:
#   true -> running, false -> stopped, anything else (empty/garbage/unavailable)
#   -> unknown. An inspection FAILURE must never be read as "stopped".
# NOTE: probe uses $(...) + case, NOT `inspect | grep` — under `set -o pipefail`
# a failing inspect would poison the pipeline even when grep matched.
container_run_state() {
  local out rc=0 probe
  out=$(docker inspect -f '{{.State.Running}}' "$1" 2>/dev/null) || rc=$?
  if [ "$rc" -eq 0 ]; then
    case "$out" in
      true)  echo "running" ;;
      false) echo "stopped" ;;
      *)     echo "unknown" ;;   # unexpected output: NOT stopped, NOT running
    esac
    return 0
  fi
  probe=$(docker inspect "$1" 2>&1) || true
  case "$probe" in
    *[Nn]o\ such*) echo "absent"; return 0 ;;
  esac
  echo "unknown"   # inspect failed for a non-"not found" reason -> fail closed
}

container_git_sha() {   # original GIT_SHA of a container, or empty
  docker inspect -f '{{range .Config.Env}}{{println .}}{{end}}' "$1" 2>/dev/null \
    | sed -n 's/^GIT_SHA=//p' | head -n1 || true
}

rollback_candidates() {   # ALL rollback containers, newest first (timestamped names sort)
  docker ps -a --format '{{.Names}}' 2>/dev/null \
    | grep "^${ROLLBACK_PREFIX}-" | sort -r || true
}

older_rollback_containers() {   # all rollback containers except $1
  docker ps -a --format '{{.Names}}' 2>/dev/null \
    | grep "^${ROLLBACK_PREFIX}-" | grep -v "^${1:-__none__}$" || true
}

# --- health helpers ----------------------------------------------------------
health_check() {   # health_check <url> — succeeds if endpoint answers 2xx
  local url="$1"
  if command -v curl >/dev/null 2>&1; then
    curl -fsS --max-time 5 "$url" > "$HEALTH_FILE" 2>/dev/null
  elif command -v wget >/dev/null 2>&1; then
    wget -q -T 5 -O "$HEALTH_FILE" "$url" 2>/dev/null
  else
    echo "ERROR: neither curl nor wget available for health check" >&2
    return 1
  fi
}

wait_healthy() {   # wait_healthy <url>
  local url="$1" i
  for ((i = 1; i <= HEALTH_RETRIES; i++)); do
    if health_check "$url"; then return 0; fi
    sleep 2
  done
  return 1
}

# gitSha extracted from a /health JSON body written to $HEALTH_FILE
health_sha_from_file() {
  sed -n 's/.*"gitSha"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' \
    "$HEALTH_FILE" 2>/dev/null | head -n1 || true
}

# Prints an inventory of every recoverable container/image. Used whenever a
# recovery step fails so operators always know what is still on the box.
# Nothing is ever deleted while printing this.
_rollback_inventory() {
  echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" >&2
  echo "CRITICAL: $1" >&2
  echo "Remaining converter containers (inspect — do NOT delete):" >&2
  docker ps -a --format '  {{.Names}} | {{.Image}} | {{.Status}}' 2>/dev/null \
    | grep -E "converter" >&2 || echo "  (none)" >&2
  echo "Available livetools images (safe rollback sources):" >&2
  docker images --format '  {{.Repository}}:{{.Tag}} | {{.ID}}' 2>/dev/null \
    | grep -E "livetools" >&2 || echo "  (none)" >&2
  if [ -n "${ROLLBACK_CONTAINER}" ] && [ "${ROLLBACK_CONTAINER}" != "${APP}" ]; then
    echo "  parked previous : docker rename ${ROLLBACK_CONTAINER} ${APP} && docker start ${APP}" >&2
  fi
  if [ -n "${PREV_IMAGE}" ]; then
    echo "  recreate        : docker run -d --name ${APP} --restart unless-stopped --stop-timeout=12 -p 3000:3000 ${PREV_IMAGE}" >&2
  fi
  echo "!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!!" >&2
  return 0
}

# ---------------------------------------------------------------------------
# Artifact protection — names of containers whose recovery FAILED must never
# be removed by cleanup, even across later successful deployments.
# Local state file (no database / external store). Overridable for tests via
# LIVETOOLS_PROTECT_FILE; default lives in $HOME (survives repo pulls/reboots).
# An entry is removed ONLY after a later, explicitly VERIFIED recovery of that
# artifact (see recover_previous success path).
# ---------------------------------------------------------------------------
_protect_file() { printf '%s' "${LIVETOOLS_PROTECT_FILE:-${HOME}/.livetools-deploy-protected}"; }

protected_add() {
  [ -n "${1:-}" ] || return 0
  local f; f=$(_protect_file)
  if ! touch "$f" 2>/dev/null; then
    PROTECTION_DEGRADED=1
    echo "ERROR: cannot create protection file '$f' — '${1}' is NOT protected; automatic cleanup DISABLED for this deployment." >&2
    return 1
  fi
  if grep -qxF "$1" "$f" 2>/dev/null; then
    return 0   # already durably recorded (read-back match)
  fi
  if ! printf '%s\n' "$1" >> "$f" 2>/dev/null; then
    PROTECTION_DEGRADED=1
    echo "ERROR: cannot append '${1}' to '$f' — NOT protected; automatic cleanup DISABLED for this deployment." >&2
    return 1
  fi
  # read-back verification: only a name we can re-read is "protected"
  if ! grep -qxF "$1" "$f" 2>/dev/null; then
    PROTECTION_DEGRADED=1
    echo "ERROR: read-back of '${1}' from '$f' failed — NOT protected; automatic cleanup DISABLED for this deployment." >&2
    return 1
  fi
  log "Protected from cleanup: $1"
  return 0
}

protected_remove() {
  [ -n "${1:-}" ] || return 0
  local f tmp rc
  f=$(_protect_file)
  [ -f "$f" ] || return 0
  tmp="$f.tmp"
  rc=0
  # grep exits 1 when NO lines remain (expected: sole entry removed); >1 = error
  grep -vxF "$1" "$f" > "$tmp" 2>/dev/null || rc=$?
  if [ "$rc" -gt 1 ]; then
    rm -f "$tmp" 2>/dev/null || true
    echo "WARNING: cannot rewrite '$f' — original protection entries left INTACT (still protected)." >&2
    return 1
  fi
  if [ ! -f "$tmp" ]; then
    echo "WARNING: temp protection file missing — original protection entries left INTACT." >&2
    return 1
  fi
  if ! mv "$tmp" "$f" 2>/dev/null; then
    rm -f "$tmp" 2>/dev/null || true
    echo "WARNING: cannot replace '$f' — original protection entries left INTACT." >&2
    return 1
  fi
  return 0
}

protected_list() {
  local f; f=$(_protect_file)
  [ -f "$f" ] || return 0
  cat "$f"
}

is_protected() {
  local f; f=$(_protect_file)
  [ -f "$f" ] && grep -qxF "${1:-}" "$f"
}

# ---------------------------------------------------------------------------
# Cleanup eligibility — the ALLOWLIST for automatic deletion.
# Absence from the protection file must NEVER mean "safe to delete": unknown
# converter-rollback-* / converter-failed-* containers are preserved. An
# artifact is deletable ONLY with an explicit, durable eligibility record, and
# eligibility is issued exclusively by a VERIFIED recovery (see the
# recover_previous success path). Missing, unreadable, corrupt or incomplete
# state => nothing is eligible => everything is preserved for manual cleanup.
# Local file only (no database/external service), overridable for tests via
# LIVETOOLS_ELIGIBLE_FILE.
# ---------------------------------------------------------------------------
_eligible_file() { printf '%s' "${LIVETOOLS_ELIGIBLE_FILE:-${HOME}/.livetools-deploy-cleanup-eligible}"; }

eligible_add() {
  [ -n "${1:-}" ] || return 0
  local f; f=$(_eligible_file)
  if ! touch "$f" 2>/dev/null; then
    echo "ERROR: cannot create eligibility file '$f' — '${1}' is RETAINED for manual cleanup." >&2
    return 1
  fi
  grep -qxF "$1" "$f" 2>/dev/null && return 0
  if ! printf '%s\n' "$1" >> "$f" 2>/dev/null; then
    echo "ERROR: cannot append '${1}' to '$f' — it is RETAINED for manual cleanup." >&2
    return 1
  fi
  if ! grep -qxF "$1" "$f" 2>/dev/null; then
    echo "ERROR: read-back of '${1}' failed — it is RETAINED for manual cleanup." >&2
    return 1
  fi
  log "Eligible for cleanup: $1 (issued by verified recovery)"
  return 0
}

# True ONLY when the name has a durable, readable eligibility record.
# Missing/unreadable/corrupt/incomplete state => false => artifact preserved.
is_eligible() {
  local f; f=$(_eligible_file)
  [ -f "$f" ] || return 1
  grep -qxF "${1:-}" "$f" 2>/dev/null
}

# Protects the given artifacts — called on every failed rollback path so a
# failed recovery's containers survive later cleanups.
# Fail-closed: a name is skipped ONLY when the container is CONFIRMED absent
# ("No such container"); any other inspection outcome (daemon error, timeout)
# treats the artifact as potentially existing and protects it anyway — a
# spurious entry is harmless, a missing entry is not.
# Returns nonzero if ANY required protection could not be persisted, so callers
# must check the result (issue: never claim protection that was not recorded).
# Never protects the live production name.
_rollback_protect_state() {
  local n rc probe failed=0
  for n in "$@"; do
    [ -n "$n" ] || continue
    [ "$n" = "${APP}" ] && continue
    rc=0
    docker inspect "$n" >/dev/null 2>&1 || rc=$?
    if [ "$rc" -ne 0 ]; then
      # distinguish "confirmed absent" from "inspection failed"
      # (case + substitution, not a pipeline — pipefail would misclassify)
      probe=$(docker inspect "$n" 2>&1) || true
      case "$probe" in
        *[Nn]o\ such*) continue ;;   # confirmed absent — nothing to protect
      esac
      :            # ambiguous (daemon/timeout) — protect anyway (fail-closed)
    fi
    if ! protected_add "$n"; then
      failed=1
      # keep going: one failed write must not lose protection of the others
    fi
  done
  return "$failed"
}

cleanup_validate() {
  docker rm -f "$VALIDATE_CONTAINER" >/dev/null 2>&1 || true
  rm -f "$HEALTH_FILE" >/dev/null 2>&1 || true
}

# ---------------------------------------------------------------------------
# recover_previous — Phase 0: heal interrupted deployments BEFORE building.
# Per candidate, in order: rename -> start -> verify RUNNING (docker inspect)
# -> wait for /health (bounded retry) -> verify the health response matches the
# candidate's ORIGINAL GIT_SHA (when available).
# Any failure: stop the candidate (release port 3000), rename it back to its
# original rollback name, PROTECT it from cleanup, try the next candidate.
# Success is reported ONLY after every check passes.
# If all candidates fail: CRITICAL inventory; every artifact preserved.
# Recovery failure does NOT abort the deploy (the new version may restore
# service) and no artifact is ever deleted here.
# ---------------------------------------------------------------------------
# Rejects a failed recovery candidate. Returns 0 only when it is SAFE to try
# the next candidate, 1 (UNSAFE) otherwise — the caller must then abort the
# recovery loop AND the deployment (recover_previous propagates it to main()).
# Safety chain, in order:
#   1. port 3000 released with a CONFIRMED stopped state (tri-state check;
#      an inspect FAILURE is never read as "stopped"),
#   2. rename-back succeeds,
#   3. the ORIGINAL name verifiably exists, the '${APP}' name verifiably is
#      free, and the restored candidate verifiably is stopped,
#   4. protection of the name is persisted AND read back successfully.
# Every failure: CRITICAL inventory; nothing removed; no success claimed.
_recover_reject_candidate() {   # $1=candidate name  $2=reason
  echo "ERROR: recovery candidate '$1' FAILED: $2" >&2
  local st rst

  # 1. Release port 3000 — with a CONFIRMED stopped state, never an assumption.
  st=$(container_run_state "$APP")
  if [ "$st" = "running" ]; then
    if ! docker stop "$APP" >/dev/null 2>&1; then
      _rollback_inventory "docker stop FAILED — the failed candidate could NOT be stopped; '${APP}' may still hold port 3000; UNSAFE — ABORTING recovery"
      return 1
    fi
    st=$(container_run_state "$APP")
    if [ "$st" != "stopped" ]; then
      _rollback_inventory "cannot CONFIRM stopped state after stop (state='${st}') — port 3000 may still be held; UNSAFE — ABORTING recovery"
      return 1
    fi
  elif [ "$st" = "unknown" ]; then
    _rollback_inventory "docker inspect FAILED — cannot confirm candidate state (never treated as stopped); UNSAFE — ABORTING recovery"
    return 1
  fi

  # 2. rename back to the original name
  if ! docker rename "$APP" "$1"; then
    _rollback_inventory "rename-back of '$1' FAILED — the failed candidate could NOT be renamed back; '${APP}' name state unclear; UNSAFE — ABORTING recovery"
    return 1
  fi

  # 3. independently verify the RESULTING container state — TRI-STATE name
  # checks (exit status alone is not enough; UNKNOWN aborts recovery).
  local nstate
  nstate=$(container_name_state "$1")
  if [ "$nstate" = "UNKNOWN" ]; then
    _rollback_inventory "original name '$1' inspection returned UNKNOWN, cannot confirm PRESENT; UNSAFE — ABORTING recovery"
    return 1
  fi
  if [ "$nstate" != "PRESENT" ]; then   # ABSENT
    _rollback_inventory "rename reported OK but ORIGINAL name '$1' does NOT exist; UNSAFE — ABORTING recovery"
    return 1
  fi
  nstate=$(container_name_state "$APP")
  if [ "$nstate" = "UNKNOWN" ]; then
    _rollback_inventory "cannot determine whether '${APP}' name is free (inspection UNKNOWN); UNSAFE — ABORTING recovery"
    return 1
  fi
  if [ "$nstate" != "ABSENT" ]; then   # PRESENT — still occupied
    _rollback_inventory "rename reported OK but '${APP}' name is STILL occupied; UNSAFE — ABORTING recovery"
    return 1
  fi
  rst=$(container_run_state "$1")
  if [ "$rst" != "stopped" ]; then
    _rollback_inventory "restored candidate '$1' is not CONFIRMED stopped (state='${rst}'); UNSAFE — ABORTING recovery"
    return 1
  fi

  # 4. persist protection (protected_add verifies by read-back)
  if ! protected_add "$1"; then
    _rollback_inventory "cannot PERSIST protection of '$1' (see ERROR above); UNSAFE — ABORTING recovery"
    return 1
  fi

  # 5. only now may the next candidate be attempted
  echo "       '$1' restored under its original name, CONFIRMED stopped and PROTECTED; safe to try the next candidate." >&2
  return 0
}

recover_previous() {
  if container_exists "$APP"; then
    if container_running "$APP"; then
      log "Production container '${APP}' is running (baseline)."
    else
      log "Production container '${APP}' exists but is STOPPED — starting it (interrupted-deploy recovery)."
      if ! docker start "$APP" >/dev/null 2>&1; then
        echo "ERROR: existing '${APP}' FAILED to start — it is preserved untouched; deploy will continue." >&2
        _rollback_inventory "could not start existing '${APP}' during baseline recovery"
      fi
    fi
    return 0
  fi

  local candidates rb cand_sha health_sha st tried=0 unsafe=0
  candidates=$(rollback_candidates)
  if [ -z "$candidates" ]; then
    log "No previous '${APP}' container and no rollback container (fresh first deploy)."
    return 0
  fi

  while IFS= read -r rb; do
    [ -z "$rb" ] && continue
    tried=$((tried + 1))
    cand_sha=$(container_git_sha "$rb")   # capture original SHA BEFORE the rename
    log "Interrupted-deploy recovery: candidate '${rb}' (original gitSha='${cand_sha:-<baked/none>}')"

    # 1. rename
    if ! docker rename "$rb" "$APP"; then
      echo "ERROR: could not rename '${rb}' — artifact preserved under its original name; trying next." >&2
      if ! protected_add "$rb"; then
        _rollback_inventory "cannot persist protection of '${rb}' (protection persistence FAILED) — UNSAFE — ABORTING recovery"
        unsafe=1
        break
      fi
      continue
    fi
    # 2. start
    if ! docker start "$APP" >/dev/null 2>&1; then
      _recover_reject_candidate "$rb" "failed to start" || { unsafe=1; break; }
      continue
    fi
    # 3. verify it remains RUNNING (tri-state; an inspect failure is NOT "running"
    #    and is NOT "stopped" — the reject path decides how to abort safely)
    st=$(container_run_state "$APP")
    if [ "$st" = "stopped" ]; then
      _recover_reject_candidate "$rb" "started but is NOT running (crashed on boot?)" || { unsafe=1; break; }
      continue
    elif [ "$st" != "running" ]; then
      _recover_reject_candidate "$rb" "cannot confirm RUNNING after start (state='${st}')" || { unsafe=1; break; }
      continue
    fi
    # 4. wait for /health with the existing bounded retry mechanism
    if ! wait_healthy "$LIVE_URL"; then
      echo "Health response at failure:" >&2
      cat "$HEALTH_FILE" 2>/dev/null >&2 || true
      docker logs --tail 20 "$APP" >&2 || true
      _recover_reject_candidate "$rb" "/health never became ready on ${LIVE_URL}" || { unsafe=1; break; }
      continue
    fi
    # 5. health response must match the candidate's original GIT_SHA (if known)
    health_sha=$(health_sha_from_file)
    if [ -n "$cand_sha" ] && [ "${health_sha}" != "${cand_sha}" ]; then
      _recover_reject_candidate "$rb" "/health gitSha='${health_sha}' != candidate original '${cand_sha}'" || { unsafe=1; break; }
      continue
    fi

    # VERIFIED recovery — lift protection AND issue durable cleanup eligibility
    # for this name (checked: a failed lift only ever leaves MORE protection in
    # place; a failed eligibility write only ever retains the artifact).
    protected_remove "$rb" || echo "WARNING: could not lift protection for '${rb}' — entry left in place (still protected)." >&2
    eligible_add "$rb" || echo "WARNING: could not record cleanup eligibility for '${rb}' — any future leftover under this name is RETAINED." >&2
    log "RECOVERED (VERIFIED): '${rb}' -> '${APP}' — running, health OK, gitSha='${health_sha:-<baked/none>}' (original)."
    return 0
  done <<< "$candidates"

  if [ "${unsafe}" -eq 1 ]; then
    _rollback_inventory "recovery ended after ${tried} candidate attempt(s) — UNSAFE state: deployment must abort BEFORE build and production swap; all artifacts preserved and PROTECTED"
    return 1
  fi
  _rollback_inventory "recovery ended after ${tried} candidate attempt(s) — every failure cleaned up safely; artifacts preserved"
  return 0   # ordinary outcome; deploy may proceed (main still gates on the status above)
}

# ---------------------------------------------------------------------------
# validate_candidate — Phase 2: health + gitSha + LibreOffice dependency.
# Loopback-only (127.0.0.1:3999); production untouched on ANY failure.
# NOTE: soffice --version proves LibreOffice is installed and executable.
#       This is NOT a file-conversion test and must not be reported as one.
# ---------------------------------------------------------------------------
validate_candidate() {
  cleanup_validate
  log "Validating candidate on 127.0.0.1:3999"
  if ! docker run -d --name "${VALIDATE_CONTAINER}" \
      -p 127.0.0.1:3999:3000 \
      -e GIT_SHA="${GIT_SHA}" \
      "${CANDIDATE_TAG}" >/dev/null; then
    echo "ERROR: could not create candidate validation container — production untouched." >&2
    cleanup_validate
    exit 1
  fi

  if ! wait_healthy "${VALIDATE_URL}"; then
    echo "Candidate failed health check. Logs:" >&2
    docker logs --tail 50 "${VALIDATE_CONTAINER}" >&2 || true
    cleanup_validate
    exit 1
  fi
  if ! grep -q "${GIT_SHA}" "$HEALTH_FILE"; then
    echo "Candidate gitSha mismatch. Health response:" >&2
    cat "$HEALTH_FILE" >&2
    cleanup_validate
    exit 1
  fi
  log "Candidate health OK, gitSha matches ${GIT_SHA}"

  if ! docker exec "${VALIDATE_CONTAINER}" soffice --headless --version; then
    echo "ERROR: LibreOffice (soffice) missing or not executable in candidate — production untouched." >&2
    cleanup_validate
    exit 1
  fi
  log "Candidate dependency check OK: soffice present (version printed above; no conversion test performed)"

  cleanup_validate
}

# ---------------------------------------------------------------------------
# preserve_and_swap — Phase 3: tag previous image, park previous container
# under a UNIQUE rollback name, then start the new container.
# Every expected failure here is handled explicitly (not via the ERR trap).
# ---------------------------------------------------------------------------
preserve_and_swap() {
  local ts
  ts=$(date +%Y%m%d%H%M%S)

  if container_exists "$APP"; then
    if ! PREV_IMAGE=$(docker inspect -f '{{.Image}}' "$APP"); then
      echo "ERROR: cannot inspect previous container image — aborting BEFORE touching production." >&2
      exit 1
    fi
    PREV_GIT_SHA=$(container_git_sha "$APP")
    ROLLBACK_TAG="livetools-converter:rollback-${ts}"
    if ! docker tag "${PREV_IMAGE}" "${ROLLBACK_TAG}"; then
      echo "ERROR: failed to tag previous image as ${ROLLBACK_TAG} — aborting BEFORE touching production." >&2
      exit 1
    fi
    ROLLBACK_CONTAINER="${ROLLBACK_PREFIX}-${ts}"
    log "Previous image preserved: ${ROLLBACK_TAG}"
    log "Previous container will be parked as: ${ROLLBACK_CONTAINER} (original config + GIT_SHA='${PREV_GIT_SHA:-<baked in image>}')"

    SWAPPED=1   # point of no return: from here on, failures trigger rollback
    if container_running "$APP"; then
      log "Stopping previous container '${APP}'"
      if ! docker stop "${APP}"; then
        echo "ERROR: docker stop failed — verifying previous container is (still) serving." >&2
        rollback || true   # identity path: verifies previous still exists/running/healthy/sha
        exit 1
      fi
    else
      log "Previous container '${APP}' already stopped."
    fi
    if ! docker rename "${APP}" "${ROLLBACK_CONTAINER}"; then
      echo "ERROR: docker rename failed — verifying previous container restoration." >&2
      rollback || true   # pre-rename state: previous still holds ${APP}; verifies it
      exit 1
    fi
  else
    log "No previous production container (fresh deploy) — nothing to park."
  fi

  log "Starting new container from ${CANDIDATE_TAG}"
  if ! docker run -d --name "${APP}" --restart unless-stopped --stop-timeout=12 \
      -e GIT_SHA="${GIT_SHA}" -p 3000:3000 "${CANDIDATE_TAG}"; then
    echo "ERROR: failed to start the new container." >&2
    rollback || true
    exit 1
  fi
  SWAPPED=1   # new container exists; unexpected later errors must roll back
}

# ---------------------------------------------------------------------------
# verify_live — Phase 4: health + gitSha of the LIVE container.
# ---------------------------------------------------------------------------
verify_live() {
  log "Verifying new container on 127.0.0.1:3000"
  if ! wait_healthy "${LIVE_URL}"; then
    echo "New container failed live health check. Logs:" >&2
    docker logs --tail 50 "${APP}" >&2 || true
    rollback || true
    exit 1
  fi
  if ! grep -q "${GIT_SHA}" "$HEALTH_FILE"; then
    echo "New container gitSha mismatch. Health response:" >&2
    cat "$HEALTH_FILE" >&2
    rollback || true
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# promote — Phase 5: move :latest ONLY after live verification.
# A promotion failure must NOT roll back a verified, healthy production
# container — it is a metadata problem, reported for manual fixing.
# ---------------------------------------------------------------------------
promote() {
  log "Promoting ${CANDIDATE_TAG} -> ${LATEST_TAG}"
  if ! docker tag "${CANDIDATE_TAG}" "${LATEST_TAG}"; then
    echo "ERROR: image tag promotion FAILED." >&2
    echo "  The new container is serving and verified; ${LATEST_TAG} still points to the previous image." >&2
    echo "  Manual fix:  docker tag ${CANDIDATE_TAG} ${LATEST_TAG}" >&2
    echo "  No rollback performed (production is healthy)." >&2
    exit 1
  fi
}

# ---------------------------------------------------------------------------
# cleanup_old_rollbacks — Phase 6: run ONLY AFTER live verification passed.
# Removes OLDER rollback containers AND leftover converter-failed-* containers
# (which by then have served their inspection purpose and whose images remain
# tagged). Keeps this deploy's rollback target. Containers only — images stay
# tagged; no docker image/volume pruning.
# ---------------------------------------------------------------------------
cleanup_old_rollbacks() {
  # Fail-closed: if any artifact name could not be persisted during this run,
  # automatic cleanup is disabled entirely for this deployment.
  if [ "${PROTECTION_DEGRADED:-0}" -eq 1 ]; then
    echo "SKIP cleanup: artifact protection FAILED earlier (PROTECTION_DEGRADED=1) — no containers are auto-removed this deployment." >&2
    return 0
  fi
  local name
  while IFS= read -r name; do
    [ -z "$name" ] && continue
    [ "$name" = "${ROLLBACK_CONTAINER}" ] && continue
    if is_protected "$name"; then
      log "Keeping PROTECTED rollback artifact ${name} (its recovery failed; never auto-removed)"
      continue
    fi
    if ! is_eligible "$name"; then
      log "Keeping UNKNOWN rollback artifact ${name} (no durable eligibility record; only verified recovery can issue one) — manual cleanup required"
      continue
    fi
    log "Removing ELIGIBLE rollback container ${name} (eligibility recorded; its image remains tagged as rollback-<ts>)"
    docker rm -f "$name" >/dev/null 2>&1 || true
  done < <(older_rollback_containers "${ROLLBACK_CONTAINER}")
  # Leftover failed containers from PREVIOUS (now-recovered) rollbacks:
  while IFS= read -r name; do
    [ -z "$name" ] && continue
    if is_protected "$name"; then
      log "Keeping PROTECTED failed-deployment container ${name} (recovery failed; never auto-removed)"
      continue
    fi
    if ! is_eligible "$name"; then
      log "Keeping UNKNOWN failed-deployment container ${name} (no durable eligibility record) — manual cleanup required"
      continue
    fi
    log "Removing ELIGIBLE failed-deployment container ${name} (eligibility recorded; kept until this deploy verified OK)"
    docker rm -f "$name" >/dev/null 2>&1 || true
  done < <(docker ps -a --format '{{.Names}}' 2>/dev/null | grep "^${APP}-failed-" || true)
}

# ---------------------------------------------------------------------------
# rollback — automatic recovery after a failed production switch.
#
# Rules:
#   * Every critical recovery command is status-checked. Success is reported
#     ONLY after the restored container is verified: exists + running +
#     /health on 127.0.0.1:3000 + original GIT_SHA. Never on mere attempts.
#   * The FAILED NEW container is renamed to converter-failed-<ts> (not
#     deleted); failed containers are removed only AFTER recovery is verified.
#   * On ANY failure: a CRITICAL block lists every remaining container/image;
#     all recoverable previous containers and images are kept intact.
#   * Idempotent (ROLLBACK_DONE). Returns 0 only on verified restoration.
# ---------------------------------------------------------------------------
rollback() {
  if [ "${ROLLBACK_DONE}" -eq 1 ]; then
    echo "Rollback already executed — skipping (idempotent)." >&2
    return 0
  fi
  ROLLBACK_DONE=1
  echo "!!!! ROLLING BACK to previous production state" >&2
  cleanup_validate

  local ts failed_name app_image="" parked_failed=0
  ts=$(date +%Y%m%d%H%M%S)
  failed_name="${APP}-failed-${ts}"

  # Reports a rollback failure: PROTECTS both artifacts from any later cleanup
  # (failed-new parked container + this run's parked previous container), then
  # prints the CRITICAL inventory. Returns 0; callers then `return 1`.
  # Sees rollback()'s local scope (failed_name) via bash dynamic scoping.
  _rb_fail() {
    if ! _rollback_protect_state "${failed_name}" "${ROLLBACK_CONTAINER}"; then
      echo "WARNING: artifact protection persistence FAILED — automatic cleanup DISABLED (PROTECTION_DEGRADED=1); rollback itself is already failing." >&2
    fi
    _rollback_inventory "$1"
  }

  # --- Step 1: park the FAILED NEW container under a unique name (no delete).
  # Only reached when the name is NOT held by the previous container itself.
  if container_exists "${APP}"; then
    app_image=$(docker inspect -f '{{.Image}}' "${APP}" 2>/dev/null || true)
    if [ -z "${PREV_IMAGE}" ] || [ "${app_image}" != "${PREV_IMAGE}" ]; then
      if ! docker rename "${APP}" "${failed_name}"; then
        _rb_fail "could not park failed container '${APP}' as '${failed_name}'"
        return 1
      fi
      parked_failed=1
      log "Parked failed new container as '${failed_name}' (kept for inspection)."
    fi
  fi

  # --- Step 2: restore the previous container (Path A: parked object exists;
  # Path B: recreate/restart from the preserved image when no object exists).
  if [ -n "${ROLLBACK_CONTAINER}" ] && container_exists "${ROLLBACK_CONTAINER}"; then
    # Path A — rename-back the parked previous container (config/GIT_SHA intact).
    if ! docker rename "${ROLLBACK_CONTAINER}" "${APP}"; then
      _rb_fail "rename-back of '${ROLLBACK_CONTAINER}' failed"
      return 1
    fi
    if ! docker start "${APP}"; then
      _rb_fail "previous container restored under '${APP}' but FAILED TO START (parked name consumed, container kept as '${APP}')"
      return 1
    fi
  elif [ -n "${PREV_IMAGE}" ]; then
    if container_exists "${APP}"; then
      # Failure happened BEFORE the rename: '${APP}' IS the previous container.
      if ! docker start "${APP}"; then
        _rb_fail "previous container '${APP}' (pre-rename state) FAILED TO START"
        return 1
      fi
      log "Previous container '${APP}' (re)started — it was never removed."
    else
      # No previous container object: recreate from the preserved IMAGE with the
      # ORIGINAL GIT_SHA — never the new deployment's SHA.
      local run_args=( -d --name "${APP}" --restart unless-stopped --stop-timeout=12 -p 3000:3000 )
      if [ -n "${PREV_GIT_SHA}" ]; then
        run_args+=( -e "GIT_SHA=${PREV_GIT_SHA}" )
        log "Recreating previous image ${PREV_IMAGE} with ORIGINAL GIT_SHA=${PREV_GIT_SHA}"
      else
        log "Recreating previous image ${PREV_IMAGE} (GIT_SHA from its baked ENV)"
      fi
      if ! docker run "${run_args[@]}" "${PREV_IMAGE}"; then
        _rb_fail "recreate of previous image '${PREV_IMAGE}' FAILED"
        return 1
      fi
    fi
  else
    # First deployment: nothing existed to restore.
    if [ "${parked_failed}" -eq 1 ]; then
      echo "Rollback: no previous production existed (first deploy). Nothing to restore." >&2
      echo "  Failed container preserved for inspection: ${failed_name}" >&2
      _rollback_protect_state "${failed_name}" || \
        echo "WARNING: could not persist protection of '${failed_name}' — automatic cleanup DISABLED (PROTECTION_DEGRADED=1)." >&2   # keep it out of later cleanups
    else
      echo "Rollback: no previous production existed (first deploy) — nothing to restore." >&2
    fi
    return 1   # service was NOT restored -> never a success result
  fi

  # --- Step 3: VERIFY the restoration (exists, running, health, GIT_SHA).
  if ! container_exists "${APP}" || ! container_running "${APP}"; then
    _rb_fail "restored '${APP}' is not present and running"
    return 1
  fi
  if ! wait_healthy "${LIVE_URL}"; then
    _rb_fail "restored '${APP}' FAILED health check on ${LIVE_URL}"
    return 1
  fi
  local env_sha health_sha
  env_sha=$(container_git_sha "${APP}")
  health_sha=$(health_sha_from_file)
  if [ -n "${PREV_GIT_SHA}" ]; then
    if [ "${env_sha}" != "${PREV_GIT_SHA}" ]; then
      _rb_fail "restored container GIT_SHA='${env_sha}' != original '${PREV_GIT_SHA}'"
      return 1
    fi
    if [ "${health_sha}" != "${PREV_GIT_SHA}" ]; then
      _rb_fail "restored /health reports gitSha='${health_sha}' != original '${PREV_GIT_SHA}'"
      return 1
    fi
  elif [ -n "${env_sha}" ] && [ "${health_sha}" != "${env_sha}" ]; then
    # No original SHA captured (very old container): env and health must agree.
    _rb_fail "restored /health gitSha='${health_sha}' disagrees with container env '${env_sha}'"
    return 1
  fi

  # --- Step 4: recovery VERIFIED — only now may the failed container be removed.
  if [ "${parked_failed}" -eq 1 ] && container_exists "${failed_name}"; then
    if docker rm -f "${failed_name}"; then
      log "Removed failed container '${failed_name}' after verified recovery."
    else
      echo "WARNING: verified recovery done but could not remove '${failed_name}' (kept for inspection)." >&2
    fi
  fi
  log "ROLLBACK VERIFIED: '${APP}' running — health OK on ${LIVE_URL}, gitSha='${health_sha:-<baked in image>}' (original)."
  return 0
}

# ---------------------------------------------------------------------------
# ERR trap: BACKSTOP for unexpected failures only. Every expected failure
# (pull, build, validate, stop, rename, run, health) is handled explicitly
# at its call site above.
# ---------------------------------------------------------------------------
on_error() {
  local code=$?
  echo "ERROR: unexpected deploy failure (exit ${code})" >&2
  if [ "${SWAPPED}" -eq 1 ]; then
    rollback || true   # rollback reports CRITICAL itself; deploy exit code stays 'code'
  else
    echo "Production container was NOT touched." >&2
    cleanup_validate
  fi
  exit "${code}"
}

# ---------------------------------------------------------------------------
# main
# ---------------------------------------------------------------------------
main() {
  cd ~/ToolWebsite

  GIT_SHA=$(git rev-parse HEAD)
  SHORT_SHA=$(git rev-parse --short HEAD)
  CANDIDATE_TAG="livetools-converter:cand-${SHORT_SHA}"
  # NOTE: `git pull origin main` is performed exactly once by the workflow,
  # BEFORE bash reads this file (see header) — no second pull here.

  # 0. heal any interrupted previous deployment FIRST. An UNSAFE recovery
  #    state aborts here — BEFORE any build or production-container operation —
  #    with container/image state preserved for manual recovery.
  if ! recover_previous; then
    echo "CRITICAL: recovery ended in an UNSAFE state — aborting deployment BEFORE build and production swap." >&2
    echo "  Nothing was removed or overwritten; container and image state preserved for manual recovery." >&2
    exit 1
  fi

  # 1. build candidate to a SEPARATE tag (production untouched on failure)
  log "Building candidate image ${CANDIDATE_TAG} (GIT_SHA=${GIT_SHA})"
  if ! docker build --build-arg GIT_SHA="${GIT_SHA}" -t "${CANDIDATE_TAG}" .; then
    echo "ERROR: candidate image build failed — production untouched." >&2
    exit 1
  fi

  # 2. validate candidate (loopback side port): health + gitSha + soffice
  validate_candidate

  # 3. preserve rollback artifacts, then swap containers
  preserve_and_swap

  # 4. live verification; failure -> automatic rollback
  verify_live

  # 5. promote image tag (verified-only); no rollback on metadata failure
  promote

  # 6. post-verification housekeeping: drop ONLY older rollback containers
  cleanup_old_rollbacks
  cleanup_validate

  echo ""
  echo "Deploy complete: ${GIT_SHA}"
  echo "  running:        ${APP} from ${CANDIDATE_TAG}"
  echo "  latest tag:     ${LATEST_TAG} (now ${SHORT_SHA})"
  if [ -n "${ROLLBACK_CONTAINER}" ]; then
    echo "  rollback image: ${ROLLBACK_TAG} (image ${PREV_IMAGE})"
    echo "  rollback cont.: ${ROLLBACK_CONTAINER} (stopped, original GIT_SHA '${PREV_GIT_SHA}')"
    echo "  manual rollback:"
    echo "      docker rm -f ${APP} && docker rename ${ROLLBACK_CONTAINER} ${APP} && docker start ${APP}"
  fi
  local prot n
  prot=$(protected_list)
  if [ -n "${prot}" ]; then
    echo "  PROTECTED artifacts (failed recoveries — kept until a later VERIFIED recovery):"
    while IFS= read -r n; do
      [ -n "$n" ] && echo "      - $n"
    done <<< "${prot}"
  fi
}

# Run only when EXECUTED (CI: bash deploy.sh); sourcing (mock tests) skips.
# Shell options are enabled HERE so sourcing never touches the caller's options.
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
  trap on_error ERR
  main "$@"
fi
