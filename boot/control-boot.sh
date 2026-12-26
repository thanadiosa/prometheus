#!/bin/bash
set -uo pipefail

set -E; exec {_et_fd}>&2 || _et_fd=2
trap 'case "${BASH_COMMAND%%[=[:space:]]*}" in "["|"[["|test|"((") ;; *) printf "WARN  %s:%s: unchecked command failed (exit %s), carrying on: %s (arguments not shown)\n" "${0##*/}" "$LINENO" "$?" "${BASH_COMMAND%%[=[:space:]]*}" >&"$_et_fd" ;; esac' ERR

STATE_DIR="/etc/provisioner"
HELPER_FILE="${STATE_DIR}/helper"
ESTATE_FILE="${STATE_DIR}/estate"
SSH_DIR="${STATE_DIR}/ssh"
CONTROL_VMID="$(tr -d '[:space:]' < "${STATE_DIR}/control-vmid" 2>/dev/null || true)"
CONTROL_VMID="${CONTROL_VMID:-101}"
DEPLOY_KEY="${SSH_DIR}/github_deploy"
GIT_ASKPASS_HELPER="${STATE_DIR}/git-askpass.sh"
FETCH_ONE="${STATE_DIR}/fetch-one.sh"

PROVISIONER_REPO_DIR_BAKED="/opt/provisioner"
REPO_DIR="${PROVISIONER_REPO_DIR:-$PROVISIONER_REPO_DIR_BAKED}"
REPO_URL="git@github.com:parrhasia/prometheus.git"
CONTROL_INIT="${REPO_DIR}/bootstrap/control-init.sh"
VERSION_FILE="${STATE_DIR}/version"
BUILD_COMMIT_FILE="${STATE_DIR}/build-commit"
BUILD_TAG_KIND_FILE="${STATE_DIR}/build-tag-kind"

REMOTE_DIR_FILE="${STATE_DIR}/remote-dir"
if [[ -n ${PROVISIONER_REMOTE_DIR+x} ]]; then
  REMOTE_DIR="$PROVISIONER_REMOTE_DIR"
elif [[ -f $REMOTE_DIR_FILE ]]; then
  REMOTE_DIR="$(tr -d '[:space:]' < "$REMOTE_DIR_FILE")"
else
  REMOTE_DIR=""
fi

log() { printf '\n[control-boot] %s\n' "$*" >&2; }
die() { printf '\n[control-boot] ERROR: %s\n' "$*" >&2; exit 1; }
[[ -d $STATE_DIR ]] || install -d -m 0700 "$STATE_DIR" || die "could not create ${STATE_DIR}"
( umask 022; printf '%s\n' "$REPO_DIR" > "${STATE_DIR}/repo-dir" ) || die "could not write ${STATE_DIR}/repo-dir"

ref_is_sane() {
  local r="${1:-}" t
  [[ -n $r ]] || return 1
  [[ $r == *..* ]] && return 1
  [[ $r =~ ^[A-Za-z0-9][A-Za-z0-9._/+-]{0,127}$ ]] || return 1
  t="${r#refs/tags/}"; t="${t#tags/}"
  [[ $t =~ ^[vV]?[0-9]+\.[0-9]+(\.[0-9]+)*([-+].*)?$ && ! $t =~ ^[0-9]{2}\.(0[1-9]|1[0-2])\.(00[1-9]|0[1-9][0-9]|[1-9][0-9]{2})$ ]] && return 1
  return 0
}

PROVISIONER_VERSION="${PROVISIONER_VERSION:-}"
version_where="the environment (PROVISIONER_VERSION)"
if [[ -z $PROVISIONER_VERSION && -f $VERSION_FILE ]]; then
  PROVISIONER_VERSION="$(head -n 1 "$VERSION_FILE" | tr -d '[:space:]')"
  version_where="this node's cloud-init snippet (${VERSION_FILE})"
fi
case "$PROVISIONER_VERSION" in
  newest|NEWEST) PROVISIONER_VERSION=""; log "version says 'newest' (from ${version_where}) — building the repo's default branch" ;;
esac
if [[ -n $PROVISIONER_VERSION ]] && ! ref_is_sane "$PROVISIONER_VERSION"; then
  die "$(printf 'the requested provisioner version %q is not a usable git ref.' "$PROVISIONER_VERSION")
It came from ${version_where}.
A version is a YY.MM.NNN tag (expected like 26.10.001; old names such as 0.2.0 are gone), a branch,
or a full commit sha: letters, digits and . _ / + - only, no leading '-', no '..', at most 128 characters.
NOT falling back to the newest code: building something other than the version this node is
labelled with is worse than not building at all."
fi
if [[ -n $PROVISIONER_VERSION ]]; then
  log "building provisioner version '${PROVISIONER_VERSION}' (from ${version_where})"
else
  log "no version pinned (no ${VERSION_FILE}, no PROVISIONER_VERSION) — building the newest code, as every node did before a version could be pinned"
fi

LEGACY_AGAIN_FILE="${STATE_DIR}/restore-legacy-again"
PROVISIONER_RESTORE_LEGACY_AGAIN="${PROVISIONER_RESTORE_LEGACY_AGAIN:-}"
if [[ -z $PROVISIONER_RESTORE_LEGACY_AGAIN && -f $LEGACY_AGAIN_FILE ]]; then
  PROVISIONER_RESTORE_LEGACY_AGAIN="$(head -n 1 "$LEGACY_AGAIN_FILE" | tr -d '[:space:]')"
fi
[[ $PROVISIONER_RESTORE_LEGACY_AGAIN == none ]] && PROVISIONER_RESTORE_LEGACY_AGAIN=""
if [[ -n $PROVISIONER_RESTORE_LEGACY_AGAIN && $PROVISIONER_RESTORE_LEGACY_AGAIN != all \
      && ( ! $PROVISIONER_RESTORE_LEGACY_AGAIN =~ ^[A-Za-z0-9_][A-Za-z0-9_-]{0,63}(,[A-Za-z0-9_][A-Za-z0-9_-]{0,63})*$ || ,${PROVISIONER_RESTORE_LEGACY_AGAIN}, == *,all,* ) ]]; then
  die "$(printf 'the "migrate again" request %q is not usable: item names separated by commas, or all.' "$PROVISIONER_RESTORE_LEGACY_AGAIN")"
fi
[[ -n $PROVISIONER_RESTORE_LEGACY_AGAIN ]] && log "this run was asked to migrate again from the old system: ${PROVISIONER_RESTORE_LEGACY_AGAIN}"

MASTER_OK_FILE="${STATE_DIR}/vault-master-ok"
if [[ ${PROVISIONER_VAULT_MASTER_OK:-} != 1 && -f $MASTER_OK_FILE ]]; then
  [[ "$(head -n 1 "$MASTER_OK_FILE" | tr -d '[:space:]')" == 1 ]] && PROVISIONER_VAULT_MASTER_OK=1
fi
[[ ${PROVISIONER_VAULT_MASTER_OK:-} == 1 ]] || unset PROVISIONER_VAULT_MASTER_OK
[[ ${PROVISIONER_VAULT_MASTER_OK:-} == 1 ]] && log "the vault key staged on the helper was declared to be the password itself (PROVISIONER_VAULT_MASTER_OK=1)"
LOCK_DIFF_FILE="${STATE_DIR}/lock-diff-ok"
if [[ ${PROVISIONER_LOCK_DIFF_OK:-} != 1 && -f $LOCK_DIFF_FILE ]]; then
  [[ "$(head -n 1 "$LOCK_DIFF_FILE" | tr -d '[:space:]')" == 1 ]] && PROVISIONER_LOCK_DIFF_OK=1
fi
[[ ${PROVISIONER_LOCK_DIFF_OK:-} == 1 ]] || unset PROVISIONER_LOCK_DIFF_OK
[[ ${PROVISIONER_LOCK_DIFF_OK:-} == 1 ]] && log "this run accepts a difference from its version's lock (PROVISIONER_LOCK_DIFF_OK=1)"

ESTATES_COMMIT_FILE="${STATE_DIR}/estates-commit"
if [[ -z ${PROVISIONER_ESTATES_COMMIT:-} && -f $ESTATES_COMMIT_FILE ]]; then
  _ec="$(head -n 1 "$ESTATES_COMMIT_FILE" | tr -d '[:space:]')"
  [[ $_ec =~ ^[0-9a-f]{40}$ ]] && PROVISIONER_ESTATES_COMMIT="$_ec"
  unset _ec
fi
[[ ${PROVISIONER_ESTATES_COMMIT:-} =~ ^[0-9a-f]{40}$ ]] || unset PROVISIONER_ESTATES_COMMIT
[[ -n ${PROVISIONER_ESTATES_COMMIT:-} ]] && log "this build is held to estate settings commit ${PROVISIONER_ESTATES_COMMIT} (PROVISIONER_ESTATES_COMMIT)"

CLEAR_POOL_FILE="${STATE_DIR}/clear-old-pool"
PROVISIONER_CLEAR_OLD_POOL="${PROVISIONER_CLEAR_OLD_POOL:-}"
if [[ -z $PROVISIONER_CLEAR_OLD_POOL && -f $CLEAR_POOL_FILE ]]; then
  PROVISIONER_CLEAR_OLD_POOL="$(head -n 1 "$CLEAR_POOL_FILE" | tr -d '[:space:]')"
fi
rm -f "$CLEAR_POOL_FILE"
[[ $PROVISIONER_CLEAR_OLD_POOL == none ]] && PROVISIONER_CLEAR_OLD_POOL=""
if [[ -n $PROVISIONER_CLEAR_OLD_POOL && ! $PROVISIONER_CLEAR_OLD_POOL =~ ^[A-Za-z][A-Za-z0-9_.:-]{0,63}$ ]]; then
  die "$(printf 'the "clear the old pool" request %q is not usable: a plain pool name.' "$PROVISIONER_CLEAR_OLD_POOL")"
fi
[[ -n $PROVISIONER_CLEAR_OLD_POOL ]] && log "this run was asked to clear the pool a previous install left: ${PROVISIONER_CLEAR_OLD_POOL}"

RETRY_REFUSED_HINT="reboot this node"
RETRY_MAX_ATTEMPTS="${PROVISIONER_FETCH_RETRIES:-8}"
RETRY_BASE_DELAY="${PROVISIONER_FETCH_BASE_DELAY:-5}"
RETRY_MAX_DELAY="${PROVISIONER_FETCH_MAX_DELAY:-60}"
retry_backoff() {
  local attempt=1 delay="$RETRY_BASE_DELAY" rc
  while :; do
    "$@"; rc=$?
    (( rc == 0 )) && return 0
    if (( rc == 2 )); then log "the helper REFUSED the credential - not retrying (a repeat can lock the login); fix the helper password and ${RETRY_REFUSED_HINT:-re-run}"; return 2; fi
    (( attempt >= RETRY_MAX_ATTEMPTS )) && return 1
    log "fetch attempt ${attempt}/${RETRY_MAX_ATTEMPTS} failed — helper may be transiently unreachable; retrying in ${delay}s"
    sleep "$delay"
    attempt=$(( attempt + 1 ))
    delay=$(( delay * 2 )); (( delay > RETRY_MAX_DELAY )) && delay="$RETRY_MAX_DELAY"
  done
}

fetch_one() {
  bash "$FETCH_ONE" "$1" "$2"
}

[[ $EUID -eq 0 ]]        || die "must run as root (systemd boot-chain context)"
[[ -f $HELPER_FILE ]]    || die "missing $HELPER_FILE — needle.sh should have written it"
for bin in ssh scp ssh-keygen git docker; do
  command -v "$bin" >/dev/null 2>&1 || die "required binary not found: $bin (expected in baked image)"
done

helper="$(tr -d '[:space:]' < "$HELPER_FILE")"
[[ $helper == *@* ]]     || die "helper is not user@host: '$helper'"
helper_host="${helper#*@}"

if [[ -f $ESTATE_FILE ]]; then
  estate="$(tr -d '[:space:]' < "$ESTATE_FILE")"
  log "estate: ${estate}"
else
  estate=""
  log "WARN: ${ESTATE_FILE} missing (older needle snippet?) — pipeline will use its default estate"
fi
[[ -z ${estate:-} || ${estate} =~ ^[a-z][a-z0-9-]{0,30}$ ]] \
  || die "invalid estate name '${estate}' - must be a plain lower-case name (letters, digits, '-')"

foreign_estate_dir() {
  local est="${1:-}" rd="${2:-}" last parent
  [[ -n $est && -n $rd ]] || return 1
  while [[ $rd == */ ]]; do rd="${rd%/}"; done
  [[ $rd == */* ]] || return 1
  last="${rd##*/}"; parent="${rd%/*}"
  [[ ${parent##*/} == helper ]] || return 1
  [[ -n $last && $last != "$est" ]] || return 1
  printf '%s' "$last"
}
foreign_estate_sentence() {
  printf "this box says it is %s but the seedbox directory it was pointed at is %s's — the hook was started for the wrong estate; re-run it for %s." "${1:-}" "${2:-}" "${1:-}"
}
if wrong_estate_dir="$(foreign_estate_dir "$estate" "$REMOTE_DIR")"; then
  remote_dir_where="${REMOTE_DIR_FILE}, written by needle.sh's cloud-init snippet"
  [[ -n ${PROVISIONER_REMOTE_DIR+x} ]] && remote_dir_where="PROVISIONER_REMOTE_DIR in this node's environment"
  die "$(foreign_estate_sentence "$estate" "$wrong_estate_dir")
The directory is '${REMOTE_DIR}', from ${remote_dir_where}; the estate name is from ${ESTATE_FILE}.
Nothing has been fetched: this node would otherwise pull ${wrong_estate_dir}'s vault password and open ${estate}'s vault with it, and report that the vault password is wrong.
Fix it on the PVE HOST, not here — the pair is threaded hook → needle → this node's cloud-init — and re-run the hook for ${estate}."
fi

SECRETS_REMOTE="${REMOTE_DIR:+${REMOTE_DIR}/}secrets"
DEPLOY_KEY_REMOTE="${SECRETS_REMOTE:+${SECRETS_REMOTE}/}github_deploy"

install -d -m 0700 "$STATE_DIR" "$SSH_DIR"

install -d -m 0711 /var/lib/provisioner

HELPER_CRED_FILE="${STATE_DIR}/helper-cred"
HELPER_ID_FILE="${STATE_DIR}/helper-id"
LEGACY_HELPER_ID="/root/.ssh/id_ed25519"
CRED_WAIT_TIMEOUT="${PROVISIONER_CRED_WAIT_TIMEOUT:-300}"
CRED_WAIT_POLL="${PROVISIONER_CRED_WAIT_POLL:-2}"

await_helper_credential() {
  local deadline=$(( SECONDS + CRED_WAIT_TIMEOUT )) next=0
  while (( SECONDS < deadline )); do
    [[ -s $HELPER_CRED_FILE ]] && return 0
    if (( SECONDS >= next )); then
      log "waiting for the PVE host to push the helper credential ($(( deadline - SECONDS ))s left)"
      next=$(( SECONDS + 30 ))
    fi
    sleep "$CRED_WAIT_POLL"
  done
  [[ -s $HELPER_CRED_FILE ]]
}

helper_cred_mode=""
if await_helper_credential; then
  helper_cred_mode="$(tr -d '[:space:]' < "$HELPER_CRED_FILE")"
  log "helper credential present (auth: ${helper_cred_mode}) — injected by the PVE host over the guest agent"
elif [[ -s "${STATE_DIR}/helper-pass" || -s $LEGACY_HELPER_ID ]]; then
  log "WARN: no credential arrived from the PVE host within ${CRED_WAIT_TIMEOUT}s, but this image carries a LEGACY BAKED credential — proceeding on it (a seed from before the credential was handed over)"
else
  die "no helper credential after ${CRED_WAIT_TIMEOUT}s and none baked into this image.
The PVE host pushes it over the QEMU guest agent immediately after starting this VM; nothing arrived at ${HELPER_CRED_FILE}.
On the PVE host: 'journalctl -u provisioner-boot' (look for the [needle] credential hand-off lines) and 'qm agent ${CONTROL_VMID} ping'.
Failing here rather than waiting: without the credential this node cannot fetch one byte from the helper, and an unbounded wait would wedge the lap with nobody watching."
fi

if [[ ! -s $HELPER_ID_FILE && ! -s "${STATE_DIR}/helper-pass" && -s $LEGACY_HELPER_ID ]]; then
  printf '%s\n' "$LEGACY_HELPER_ID" > "${STATE_DIR}/helper-key-path"
  chmod 0644 "${STATE_DIR}/helper-key-path"
  log "recorded ${STATE_DIR}/helper-key-path -> ${LEGACY_HELPER_ID} (legacy baked key; without it the timer-driven readers of ${STATE_DIR} find no credential and ship nothing)"
fi

install -d -m 0755 /etc/ssh/ssh_config.d
printf 'Host %s\n    AddressFamily inet\n' "$helper_host" \
  > /etc/ssh/ssh_config.d/00-provisioner-helper-ipv4.conf

[[ -r $FETCH_ONE ]] || die "missing ${FETCH_ONE} — needle's cloud-init should have written it; without it this node has no way to reach the helper"
log "pulling GitHub deploy key from helper (${DEPLOY_KEY_REMOTE})"
retry_backoff fetch_one "$DEPLOY_KEY_REMOTE" "$DEPLOY_KEY" \
  || { rc=$?; rm -f "$DEPLOY_KEY"
       (( rc == 2 )) && die "the helper refused the credential while pulling the deploy key (${DEPLOY_KEY_REMOTE}); not retried, because repeated failed logins lock a seedbox account. Fix the helper password and reboot this node."
       die "could not pull the GitHub deploy key after ${RETRY_MAX_ATTEMPTS} attempts (${DEPLOY_KEY_REMOTE} on helper) — helper unreachable for the whole retry window, or the key is not staged (review R3).
This node cannot clone the provisioner repo without it, and there is no staged copy of the boot logic to fall back to."; }
[[ -s $DEPLOY_KEY ]] || { rm -f "$DEPLOY_KEY"; die "the deploy key fetched from ${DEPLOY_KEY_REMOTE} is EMPTY — re-stage it on the helper and reboot this node."; }
chmod 0600 "$DEPLOY_KEY"

GITHUB_HOST_KEYS="$(printf '%s\n' \
  'github.com ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIOMqqnkVzrm0SdG6UOoqKLsabgH5C9okWi0dh2l9GKJl' \
  'github.com ecdsa-sha2-nistp256 AAAAE2VjZHNhLXNoYTItbmlzdHAyNTYAAAAIbmlzdHAyNTYAAABBBEmKSENjQEezOmxkZMy7opKgwFB9nkt5YRrYMjNuG5N87uRgg6CLrbo5wAdT/y6v0mKV0U2w0WZ2YB/++Tpockg=' \
  'github.com ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABgQCj7ndNxQowgcQnjshcLrqPEiiphnt+VTTvDP6mHBL9j1aNUkY4Ue1gvwnGLVlOhGeYrnZaMgRK6+PKCUXaDbC7qtbW8gIkhL7aGCsOr/C56SJMy/BCZfxd1nWzAOxSDPgVsmerOBYfNqltV9/hWCqBywINIR+5dIg6JTJ72pcEpEjcYgXkE2YEFXV1JHnsKgbLWNlhScqb2UmyRkQyytRLtL+38TGxkxCflmO+5Z8CSSNY7GidjMIZ7Q4zMjA2n1nGrlTDkzwDCsw+wqFPGQA179cnfGWOWRVruj16z6XyvxvjJwbz0wQZ75XK5tKSb7FNyeIEs4TT4jk+S4dhPeAUC5y+bDYirYgM4GC7uEnztnZyaVWQ7B381AK4Qdrwt51ZqExKbQpTUNn+EjqoTwvqNj4kqx5QUCI0ThS/YkOxJCXmPUWZbhjpCg56i+2aB6CmK2JGhn57K5mj0MNdBXA4/WnwH6XoPWJzK5Nyu2zB3nAZp+S5hpQs+p1vN1/wsjk=')"
git_credential_setup() {
  if head -c 64 "$DEPLOY_KEY" 2>/dev/null | grep -q -- '-----BEGIN'; then
    log "github credential is an SSH key — cloning over SSH"
    install -d -m 0700 /root/.ssh
    [[ -n ${GITHUB_HOST_KEYS:-} ]] || die "no GitHub host keys are carried by this script - refusing to clone without them. Nothing has been provisioned."
    printf '%s\n' "$GITHUB_HOST_KEYS" > /root/.ssh/known_hosts_github
    chmod 0644 /root/.ssh/known_hosts_github
    export GIT_SSH_COMMAND="ssh -i ${DEPLOY_KEY} -o IdentitiesOnly=yes -o StrictHostKeyChecking=yes -o UserKnownHostsFile=/root/.ssh/known_hosts_github -o GlobalKnownHostsFile=/dev/null"
  else
    log "github credential is a token — cloning over HTTPS"
    printf '%s' "$(tr -d '[:space:]' < "$DEPLOY_KEY")" > "$DEPLOY_KEY"
    REPO_URL="https://x-access-token@github.com/parrhasia/prometheus.git"
    printf '#!/usr/bin/env bash\nexec cat %q\n' "$DEPLOY_KEY" > "$GIT_ASKPASS_HELPER"
    chmod 0700 "$GIT_ASKPASS_HELPER"
    export GIT_ASKPASS="$GIT_ASKPASS_HELPER" GIT_TERMINAL_PROMPT=0
  fi
}
git_credential_setup

resolve_ref() {
  local d="$1" r="$2" c sha
  for c in "refs/tags/${r}" "refs/remotes/origin/${r}" "$r"; do
    if sha="$(git -C "$d" rev-parse --verify --quiet "${c}^{commit}" 2>/dev/null)" && [[ -n $sha ]]; then
      printf '%s' "$sha"; return 0
    fi
  done
  return 1
}
default_ref() {
  local d="$1" s
  s="$(git -C "$d" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)" \
    || { git -C "$d" remote set-head origin -a >/dev/null 2>&1 || true
         s="$(git -C "$d" symbolic-ref --quiet refs/remotes/origin/HEAD 2>/dev/null)" || s=""; }
  [[ -n $s ]] && { printf '%s' "${s#refs/remotes/}"; return 0; }
  printf 'origin/main'
}

install -d -m 0755 "$(dirname "$REPO_DIR")" 2>/dev/null || true
if [[ -d "${REPO_DIR}/.git" ]]; then
  log "updating the provisioner checkout at ${REPO_DIR}"
  git -C "$REPO_DIR" fetch --prune --tags --force origin \
    || die "git fetch failed for the existing checkout at ${REPO_DIR}.
Check outbound network/DNS to github.com from this node (OPNsense may not be up yet — this rides the bootstrap lifeline) and that the deploy key at ${DEPLOY_KEY_REMOTE} still grants READ on parrhasia/prometheus. Or remove ${REPO_DIR} and reboot this node to clone fresh."
  if [[ -z $PROVISIONER_VERSION ]] && git -C "$REPO_DIR" symbolic-ref --quiet HEAD >/dev/null 2>&1; then
    git -C "$REPO_DIR" pull --ff-only \
      || die "git pull failed for the existing checkout at ${REPO_DIR}.
A local modification or a diverged branch stops a fast-forward. Inspect it, or remove ${REPO_DIR} and reboot this node to clone fresh."
  fi
else
  log "cloning the provisioner repo into ${REPO_DIR}"
  _repo_preexisted=0; [[ -e $REPO_DIR || -L $REPO_DIR ]] && _repo_preexisted=1
  clone_once() {
    git clone "$REPO_URL" "$REPO_DIR" && return 0
    if (( ! _repo_preexisted )) && [[ -n $REPO_DIR && $REPO_DIR != / ]]; then rm -rf -- "$REPO_DIR"; fi
    return 1
  }
  retry_backoff clone_once \
    || die "git clone failed — this node could not fetch the provisioner code.
The boot chain runs the REPO's code, so there is no staged copy to fall back to.
Check, in this order:
  • outbound network / DNS from this node to github.com (OPNsense is not up yet — this rides the bootstrap lifeline)
  • the deploy key staged at ${DEPLOY_KEY_REMOTE} on the helper — is it still valid, and does it grant READ on parrhasia/prometheus?
  • git's own words above"
  [[ -n $PROVISIONER_VERSION ]] && { retry_backoff git -C "$REPO_DIR" fetch --tags --force origin >/dev/null 2>&1 || true; }
fi

if [[ -n $PROVISIONER_VERSION ]]; then
  pinned_sha="$(resolve_ref "$REPO_DIR" "$PROVISIONER_VERSION")" \
    || die "the provisioner version '${PROVISIONER_VERSION}' (from ${version_where}) does not exist in parrhasia/prometheus.
It was looked for as a tag, as a branch on origin, and as a commit sha — none resolved, after a full fetch.
NOT falling back to the newest code: this node's PVE host built its own half of the lap from '${PROVISIONER_VERSION}', so a controller on some other version is the split this issue exists to close."
  git -C "$REPO_DIR" checkout --detach "$pinned_sha" \
    || die "could not check out provisioner version '${PROVISIONER_VERSION}' (${pinned_sha}) in ${REPO_DIR}.
git refuses a checkout that would overwrite a locally modified file — deliberate, so a debugging edit on this node is never silently discarded. Inspect ${REPO_DIR}, or remove it and reboot this node to clone fresh."
  log "checkout pinned at version '${PROVISIONER_VERSION}' → ${pinned_sha}"
elif ! git -C "$REPO_DIR" symbolic-ref --quiet HEAD >/dev/null 2>&1; then
  _newest="$(default_ref "$REPO_DIR")"
  log "this checkout is detached (a previous boot pinned a version) and nothing is pinned now — moving it back to ${_newest}"
  git -C "$REPO_DIR" checkout --detach "$_newest" \
    || die "could not move the detached checkout at ${REPO_DIR} back onto ${_newest}.
A locally modified file stops it. Inspect ${REPO_DIR}, or remove it and reboot this node to clone fresh."
  unset _newest
fi

_handed=""
if [[ -n ${PROVISIONER_BUILD_COMMIT:-} ]]; then _handed="$PROVISIONER_BUILD_COMMIT"
elif [[ -f $BUILD_COMMIT_FILE ]]; then _handed="$(head -n 1 "$BUILD_COMMIT_FILE" | tr -d '[:space:]')"; fi
if [[ $_handed =~ ^[0-9a-f]{40}$ ]]; then
  if [[ -n $PROVISIONER_VERSION ]]; then
    _label_sha="$(resolve_ref "$REPO_DIR" "$PROVISIONER_VERSION")" || _label_sha=""
    [[ $_label_sha == "$_handed" ]] \
      || die "the version '${PROVISIONER_VERSION}' now points at ${_label_sha:-nothing} but the PVE host verified and built ${_handed}.
The name moved between the two steps. NOT building either: the control node runs exactly the commit that was verified.
Nothing has been provisioned on this node. Fix the version (or retry the whole lap) once it is stable."
  fi
  git -C "$REPO_DIR" cat-file -e "${_handed}^{commit}" 2>/dev/null \
    || die "the commit the PVE host verified (${_handed}) is not in the clone this node made, so it cannot be built here.
Nothing has been provisioned on this node."
  git -C "$REPO_DIR" checkout --detach "$_handed" \
    || die "could not check out the verified commit ${_handed} in ${REPO_DIR}.
git refuses a checkout that would overwrite a locally modified file. Inspect ${REPO_DIR}, or remove it and reboot this node to clone fresh."
  log "checkout set to the commit the PVE host verified: ${_handed}"
else
  log "WARN: no verified commit id was handed over by the PVE host (${BUILD_COMMIT_FILE} absent or 'none') - building what the version resolves to; the release-signature check below still applies"
fi
unset _handed _label_sha
_handed_kind=""
if [[ -n ${PROVISIONER_BUILD_TAG_KIND:-} ]]; then _handed_kind="$PROVISIONER_BUILD_TAG_KIND"
elif [[ -f ${BUILD_TAG_KIND_FILE:-/nonexistent} ]]; then _handed_kind="$(head -n 1 "$BUILD_TAG_KIND_FILE" | tr -d '[:space:]')"; fi
_vbc_candidates_allowed() { [[ $_handed_kind == candidate ]]; }

HOOK_RELEASE_SIGNERS="$(printf '%s\n' \
  'release-signer-c ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIFScXABmjMwGYwdM0faS75E9HVT9lC1KEyqo0hR+IxYN')"

HOOK_CANDIDATE_SIGNERS="$(printf '%s\n' \
  'candidate-signer-1 ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIKLyTfr2K5WmLnkyTmxqeE/N0h6p3/Zq+tGHxgIJBzQJ')"

_vbc_tag_ok() {
  local d="$1" allowed="$2" kind="$3" sha="$4" tag raw hobj htype hname vout vco slot msg
  local -a G=(git -C "$d" -c core.fsmonitor=false -c core.hooksPath=/dev/null)
  tag="${kind}/${sha}"
  "${G[@]}" fetch --quiet --force origin "+refs/tags/${tag}:refs/tags/${tag}" >/dev/null 2>&1 || true
  [[ "$("${G[@]}" cat-file -t "refs/tags/${tag}" 2>/dev/null)" == tag ]] \
    || { echo "there is no signed (annotated) tag ${tag} for this commit"; return 1; }
  raw="$("${G[@]}" cat-file tag "refs/tags/${tag}" 2>/dev/null)" || { echo "cannot read tag ${tag}"; return 1; }
  hobj="$(sed -n '1s/^object //p' <<<"$raw")"; htype="$(sed -n '2s/^type //p' <<<"$raw")"; hname="$(sed -n '3s/^tag //p' <<<"$raw")"
  [[ $htype == commit && $hobj == "$sha" && $hname == "$tag" ]] \
    || { echo "tag ${tag} does not name exactly this commit (it names ${htype:-?} ${hobj:-?} as ${hname:-?})"; return 1; }
  [[ "$("${G[@]}" rev-parse --verify --quiet "refs/tags/${tag}^{commit}" 2>/dev/null)" == "$sha" ]] \
    || { echo "tag ${tag} does not resolve to this commit"; return 1; }
  vout="$("${G[@]}" -c gpg.format=ssh -c gpg.ssh.program=ssh-keygen -c gpg.program=false -c gpg.x509.program=false -c "gpg.ssh.allowedSignersFile=${allowed}" verify-tag "refs/tags/${tag}" 2>&1)" \
    || {
      if [[ $kind == gate && -s "$(dirname "$allowed")/allowed-candidate-only" ]]; then
        vco="$("${G[@]}" -c gpg.format=ssh -c gpg.ssh.program=ssh-keygen -c gpg.program=false -c gpg.x509.program=false -c "gpg.ssh.allowedSignersFile=$(dirname "$allowed")/allowed-candidate-only" verify-tag "refs/tags/${tag}" 2>&1)" \
          && { slot="$(sed -n 's/^Good .* signature for \([A-Za-z0-9][A-Za-z0-9._@-]*\) with .*/\1/p' <<<"$vco" | head -n 1)"
               echo "tag ${tag} is signed by ${slot:-a candidate-only key}, a CANDIDATE-ONLY signer: that key may sign candidate tags, never a gate tag"; return 1; }
      fi
      echo "the signature on tag ${tag} is not from a release key: $(tr '\n' ' ' <<<"$vout" | cut -c1-160)"; return 1; }
  msg="$(sed -n '/^$/,$p' <<<"$raw" | sed '/^-----BEGIN SSH SIGNATURE-----$/,$d')"
  if [[ $kind == candidate ]]; then
    ! grep -qx 'mutants=all' <<<"$msg" && grep -qx "candidate ${sha}" <<<"$msg" && grep -q 'CANDIDATE tag, not a gate pass' <<<"$msg" \
      || { echo "tag ${tag} is not a plain candidate tag (it must say it is a candidate and not a gate pass, and never mutants=all)"; return 1; }
  else
    grep -qx 'mutants=all' <<<"$msg" \
      || { echo "tag ${tag} does not say mutants=all, so its gate run did not check every suite's break-tests"; return 1; }
  fi
  return 0
}

_vbc_judge() {
  local d="$1" allowed="$2" want="${3:-}" sha kind why ok="" reasons="" rr lv st ignf
  local -a G=(git -C "$d" -c core.fsmonitor=false -c core.hooksPath=/dev/null)
  if [[ -n $want ]]; then
    [[ $want =~ ^[0-9a-f]{40}$ ]] && "${G[@]}" cat-file -e "${want}^{commit}" 2>/dev/null && sha="$want" \
      || { echo "the commit to be judged (${want:0:40}) is not a full commit id that this clone holds"; return 1; }
  else
    sha="$("${G[@]}" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" && [[ $sha =~ ^[0-9a-f]{40}$ ]] \
      || { echo "the checkout has no readable commit"; return 1; }
  fi
  for kind in gate candidate; do
    if why="$(_vbc_tag_ok "$d" "$([[ $kind == candidate ]] && echo "$(dirname "$allowed")/allowed-candidate" || echo "$allowed")" "$kind" "$sha")"; then
      if [[ $kind == candidate ]] && ! _vbc_candidates_allowed "$d" "$allowed"; then
        reasons+="${reasons:+; }the commit has a valid candidate tag, but this estate is not declared in the engine repository's newest fully tested version (estates/<name>/<name>.yml on main), so it builds fully tested versions only"; continue
      fi
      ok="$kind"; break
    fi
    reasons+="${reasons:+; }${why}"
  done
  [[ -n $ok ]] || { echo "$reasons"; return 1; }
  [[ -z $want ]] || { echo "$ok"; return 0; }
  rr="$("${G[@]}" for-each-ref refs/replace 2>/dev/null)" || { echo "git could not list the replace refs of ${d}, so the checkout cannot be judged"; return 1; }
  [[ -z $rr ]] \
    || { echo "the checkout carries replace refs, which can swap what git shows for what is signed"; return 1; }
  "${G[@]}" diff-index --quiet HEAD -- 2>/dev/null || { echo "a tracked file in ${d} differs from the signed commit"; return 1; }
  lv="$("${G[@]}" ls-files -v 2>/dev/null)" || { echo "git could not list the files of ${d}, so a hidden change cannot be ruled out"; return 1; }
  [[ -z "$(grep -v '^H ' <<<"$lv")" ]] \
    || { echo "a file in ${d} is hidden from git's change check (assume-unchanged / skip-worktree)"; return 1; }
  st="$("${G[@]}" status --porcelain --untracked-files=all 2>/dev/null)" || { echo "git could not read the state of ${d}, so the checkout cannot be judged"; return 1; }
  [[ -z $st ]] \
    || { echo "${d} holds files that are not in the signed commit"; return 1; }
  ignf="$(dirname "$allowed")/ignored-files"
  "${G[@]}" ls-files -z -o -i --exclude-standard > "$ignf" 2>/dev/null || { echo "git could not list the ignored files of ${d}, so a runnable leftover cannot be ruled out"; return 1; }
  while IFS= read -r -d '' ign; do
    if [[ $ign =~ \.(sh|bash|py|pl|rb)$ || -x "${d}/${ign}" ]]; then
      echo "${d} holds an ignored file that could be run and is not in the signed commit"; return 1
    fi
  done < "$ignf"
  echo "$ok"
  return 0
}

verify_build_commit() {
  local d="$1" want="${2:-}" scratch allowed line n=0 rc gmaj gmin
  export GIT_NO_REPLACE_OBJECTS=1
  unset GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG_GLOBAL GIT_CONFIG_SYSTEM GIT_DIR GIT_WORK_TREE
  command -v ssh-keygen >/dev/null 2>&1 || { echo "ssh-keygen is not installed, so no signature can be checked"; return 1; }
  read -r gmaj gmin < <(git --version 2>/dev/null | sed -n 's/^git version \([0-9][0-9]*\)\.\([0-9][0-9]*\).*/\1 \2/p')
  { [[ ${gmaj:-0} -gt 2 ]] || { [[ ${gmaj:-0} -eq 2 && ${gmin:-0} -ge 34 ]]; }; } \
    || { echo "git ${gmaj:-?}.${gmin:-?} on this host is older than 2.34 and cannot verify ssh signatures; install a newer git (Debian 12 and Proxmox VE 8 carry one)"; return 1; }
  scratch="$(mktemp -d)" || { echo "no scratch folder for the signer list"; return 1; }
  chmod 0700 "$scratch"
  allowed="${scratch}/allowed-signers"; : > "$allowed"; : > "${scratch}/allowed-candidate-only"
  local seen="" key name
  while IFS= read -r line; do
    if [[ $line =~ ^([A-Za-z0-9][A-Za-z0-9._@-]*)[[:space:]]+ssh-ed25519[[:space:]]+(AAAAC3NzaC1lZDI1NTE5[A-Za-z0-9+/]+=*)$ ]]; then
      name="${BASH_REMATCH[1]}"; key="${BASH_REMATCH[2]}"
      case " $seen " in *" $key "*) rm -rf "$scratch"; echo "the signer key of ${name} is listed twice (a key may be on one list only); this hook refuses every commit until that is fixed"; return 1 ;; esac
      seen+="$key "
      printf '%s namespaces="git" ssh-ed25519 %s\n' "$name" "$key" >> "$allowed"; n=$((n + 1))
    fi
  done <<< "$HOOK_RELEASE_SIGNERS"
  while IFS= read -r line; do
    if [[ $line =~ ^([A-Za-z0-9][A-Za-z0-9._@-]*)[[:space:]]+ssh-ed25519[[:space:]]+(AAAAC3NzaC1lZDI1NTE5[A-Za-z0-9+/]+=*)$ ]]; then
      name="${BASH_REMATCH[1]}"; key="${BASH_REMATCH[2]}"
      case " $seen " in *" $key "*) rm -rf "$scratch"; echo "the signer key of ${name} is on both the release list and the candidate-only list (or listed twice); this hook refuses every commit until that is fixed"; return 1 ;; esac
      seen+="$key "
      printf '%s namespaces="git" ssh-ed25519 %s\n' "$name" "$key" >> "${scratch}/allowed-candidate-only"
    fi
  done <<< "${HOOK_CANDIDATE_SIGNERS:-}"
  cat "$allowed" "${scratch}/allowed-candidate-only" > "${scratch}/allowed-candidate"
  if (( n == 0 )); then echo "this hook carries no release keys"; rc=1
  else rc=0; _vbc_judge "$d" "$allowed" "$want" || rc=$?; fi
  rm -rf "$scratch"
  return $rc
}

export GIT_NO_REPLACE_OBJECTS=1
if ! _sig_why="$(verify_build_commit "$REPO_DIR")"; then
  die "the commit to be built is not signed by the release key (${_sig_why}).
Nothing from the checkout was run and nothing has been provisioned on this node."
fi
_build_kind="${_sig_why:-}"
unset _sig_why
if [[ $_build_kind == candidate ]]; then
  log "WARNING: THIS IS A CANDIDATE BUILD: this node builds a commit signed only as a candidate by a release signer, which is NOT a passed gate run (the PVE host's estate is a test estate)."
fi
unset _build_kind
[[ ! -r "${REPO_DIR}/bootstrap/prerelease-gate.sh" ]] || _pr_why="$(bash "${REPO_DIR}/bootstrap/prerelease-gate.sh" "$REPO_DIR" "$PROVISIONER_VERSION" "${estate:-}" env)" || die "${_pr_why}"

[[ -r $CONTROL_INIT ]] \
  || die "the checkout at ${REPO_DIR} has no bootstrap/control-init.sh — either the clone is incomplete or this commit predates the split of the boot logic into the repo.
${PROVISIONER_VERSION:+A version is pinned ('${PROVISIONER_VERSION}'), so this is most likely a ref from BEFORE the boot chain was split — pick a newer version, or unpin the estate.
}Remove ${REPO_DIR} and reboot this node."

REPO_COMMIT="$(git -C "$REPO_DIR" rev-parse HEAD 2>/dev/null)" || REPO_COMMIT=""
REPO_COMMIT_DESC="$(git -C "$REPO_DIR" log -1 --format='%h %cI %s' 2>/dev/null)" || REPO_COMMIT_DESC=""
if [[ -n $REPO_COMMIT ]]; then
  log "running the provisioner repo at ${REPO_COMMIT_DESC:-$REPO_COMMIT} (${REPO_DIR}) — version=${PROVISIONER_VERSION:-newest} — this is the code this node executes, not a copy staged on the helper"
else
  log "WARN: cloned/updated ${REPO_DIR} but could not read its commit (git rev-parse failed) — the lap continues UNIDENTIFIED"
fi

export PROVISIONER_REPO_DIR="$REPO_DIR"
export PROVISIONER_REPO_COMMIT="$REPO_COMMIT"
export PROVISIONER_VERSION
export PROVISIONER_RESTORE_LEGACY_AGAIN
[[ ${PROVISIONER_LOCK_DIFF_OK:-} == 1 ]] && export PROVISIONER_LOCK_DIFF_OK
[[ -n ${PROVISIONER_ESTATES_COMMIT:-} ]] && export PROVISIONER_ESTATES_COMMIT
export PROVISIONER_CLEAR_OLD_POOL
[[ ${PROVISIONER_VAULT_MASTER_OK:-} == 1 ]] && export PROVISIONER_VAULT_MASTER_OK
export PROVISIONER_REMOTE_DIR="$REMOTE_DIR"
export PROVISIONER_HELPER="$helper"
[[ -n $estate ]] && export PROVISIONER_ESTATE="$estate"

rm -f "$LEGACY_AGAIN_FILE"
rm -f "$LOCK_DIFF_FILE"
rm -f "$CLEAR_POOL_FILE"
log "handing off to the checkout's control-init: ${CONTROL_INIT}"
exec /bin/bash "$CONTROL_INIT"

die "could not exec ${CONTROL_INIT} — the checkout is present but unrunnable"
