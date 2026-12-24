#!/usr/bin/env bash
set -euo pipefail

_et="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/../bootstrap/err-trap.sh"
[[ -r $_et ]] && . "$_et"; declare -F err_trap_install >/dev/null && err_trap_install; unset _et

REMOTE_ROOT=/srv/dev
if [ -n "${DEVCOPY_REMOTE_ROOT:-}" ]; then
  if [ "${DEVCOPY_TEST:-}" = 1 ]; then REMOTE_ROOT=$DEVCOPY_REMOTE_ROOT
  else printf 'dev-container-move: ignoring DEVCOPY_REMOTE_ROOT (test-only); using /srv/dev\n' >&2; fi
fi
REMOTE_OWNER=devcontainer
SERVER_SCRIPT=/usr/local/sbin/provisioner-dev-containers
if [ "${DEVCOPY_TEST:-}" = 1 ]; then
  SERVER_SCRIPT=${DEVCOPY_SERVER_SCRIPT:-$SERVER_SCRIPT}; REMOTE_OWNER=${DEVCOPY_OWNER:-$REMOTE_OWNER}
fi
ROOT_UID_VAL=0
[ "${DEVCOPY_TEST:-}" != 1 ] || ROOT_UID_VAL=${DEVCOPY_ROOT_UID:-0}
STAGE_REL=.provisioner-devcopy
REPO_DIR_SELF="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
KINDS=(repos memory conversations logins)
FETCH_ALL=(repos memory conversations logins hostconf materialized worktrees)

EXCL_COMMON=(--exclude='__pycache__/')
EXCL_REPOS=(--exclude='node_modules/' --exclude='.genesis/'
  --exclude='vault_pass' --exclude='.venv/' --exclude='.terraform/' --exclude='/.claude/worktrees/'
  --exclude='/wt-*/')
EXCL_MATERIALIZED=()
EXCL_WORKTREES=(--exclude='node_modules/' --exclude='.venv/' --exclude='.terraform/')
EXCL_HOSTCONF=()
EXCL_MEMORY=()
EXCL_CONVERSATIONS=(--exclude='/*/memory/')
EXCL_LOGINS=(--exclude='/projects/' --exclude='/shell-snapshots/' --exclude='/debug/'
  --exclude='/cache/' --exclude='/paste-cache/' --exclude='/telemetry/' --exclude='/statsig/'
  --exclude='/ide/' --exclude='/downloads/' --exclude='/image-cache/' --exclude='/session-env/'
  --exclude='*.log')
CHMOD_DATA='Du+rwx,Fu+rw,Dg=rx,Do=,Fg=r,Fo=,Du-s,Dg-s,Fu-s,Fg-s'
CHMOD_LOGINS='Du+rwx,Fu+rw,Dg=,Do=,Fg=,Fo=,Du-s,Dg-s,Fu-s,Fg-s'

log()  { printf '%s\n' "$*" >&2; }
die()  { printf 'dev-container-move: %s\n' "$*" >&2; exit 1; }
sq()   { printf "'%s'" "${1//\'/\'\\\'\'}"; }

usage() { sed -n '2,13p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2; exit 2; }

[ $# -ge 1 ] || usage
CMD=$1; shift
case "$CMD" in copy|remove|fetch|kept) ;; -h|--help) usage ;; *) usage ;; esac

HOST=${DEVSERVER_HOST:-}; SUSER=${DEVSERVER_USER:-${USER:-}}; SUSER_SET=${DEVSERVER_USER:+1}
REPO_SRC=${DEVCOPY_REPO_DIR:-}; MEM_SRC=${DEVCOPY_MEMORY_DIR:-}
LOGINS_SRC=${DEVCOPY_LOGINS_DIR:-}; CONV_SRC=${DEVCOPY_CONVERSATIONS_DIR:-}
GH_SRC=${DEVCOPY_GH_DIR:-}; HOSTCONF_SRC=${DEVCOPY_HOSTCONF_DIR:-}; GITCONFIG_SRC=${DEVCOPY_GITCONFIG:-}; VOLUME=${DEVCOPY_VOLUME:-}; IMAGE=${DEVCOPY_IMAGE:-}
DRY=0; REPLACE=0; WITH_WT=0; NAME=""; POS=(); MATERIALIZED_SRC=${DEVCOPY_MATERIALIZED_DIR:-}; WORKTREES_SRC=${DEVCOPY_WORKTREES_DIR:-}
while [ $# -gt 0 ]; do
  case "$1" in
    --host) HOST=${2:?}; shift 2 ;;            --user) SUSER=${2:?}; SUSER_SET=1; shift 2 ;;
    --repo-dir) REPO_SRC=${2:?}; shift 2 ;;    --memory-dir) MEM_SRC=${2:?}; shift 2 ;;
    --logins-dir) LOGINS_SRC=${2:?}; shift 2 ;; --conversations-dir) CONV_SRC=${2:?}; shift 2 ;;
    --gh-dir) GH_SRC=${2:?}; shift 2 ;;        --host-conf-dir) HOSTCONF_SRC=${2:?}; shift 2 ;;
    --gitconfig-file) GITCONFIG_SRC=${2:?}; shift 2 ;;   --volume) VOLUME=${2:?}; shift 2 ;;
    --image) IMAGE=${2:?}; shift 2 ;;
    --materialized-dir) MATERIALIZED_SRC=${2:?}; shift 2 ;;   --worktrees-dir) WORKTREES_SRC=${2:?}; shift 2 ;;
    --with-worktrees) [ "$CMD" = copy ] || die "--with-worktrees is a copy flag"; WITH_WT=1; shift ;;
    --dry-run) [ "$CMD" = copy ] || die "--dry-run is a copy flag"; DRY=1; shift ;;
    --keep-old-and-replace) [ "$CMD" = copy ] || die "--keep-old-and-replace is a copy flag"; REPLACE=1; shift ;;
    -*) die "unknown flag: $1" ;;
    *) POS+=("$1"); shift ;;
  esac
done
FKIND=""; DEST=""
if [ "$CMD" = fetch ]; then
  [ "${#POS[@]}" -ge 2 ] && [ "${#POS[@]}" -le 3 ] || die "fetch takes: <all|repos|memory|conversations|logins|hostconf|materialized|worktrees> <container> [<dest>]"
  FKIND=${POS[0]}; NAME=${POS[1]}; DEST=${POS[2]:-${DEVCOPY_FETCH_DIR:-${HOME}/dev-container-fetch}}
  case "$FKIND" in all) FKINDS="${FETCH_ALL[*]}" ;; repos|memory|conversations|logins|hostconf|materialized|worktrees) FKINDS=$FKIND ;;
    *) die "say what to fetch: all, repos, memory, conversations, logins, hostconf, materialized or worktrees" ;; esac
else
  [ "${#POS[@]}" -le 1 ] || die "one container at a time"
  NAME=${POS[0]:-}
fi

[[ "$NAME" =~ ^[a-z0-9][a-z0-9-]{0,40}$ ]] || die "give one container name (lower-case letters, digits, dashes)"
DECL_FILE="${REPO_DIR_SELF}/ansible/group_vars/devserver.yml"
if [ -f "$DECL_FILE" ]; then
  DECLARED="$(sed -n 's/^[[:space:]]*-\{0,1\}[[:space:]]*name:[[:space:]]*\([a-z0-9-]*\)[[:space:]]*$/\1/p' "$DECL_FILE")"
  grep -qxF "$NAME" <<<"$DECLARED" || die "'${NAME}' is not a development container this estate declares"
fi

if [ "$DRY" -eq 0 ]; then
  [ -n "$HOST" ] || die "say where the development server is: --host or DEVSERVER_HOST"
  [[ "$HOST" =~ ^[A-Za-z0-9._:-]+$ ]] || die "the host is not a plain name or address"
  [[ "$SUSER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]] || die "set your server account: --user or DEVSERVER_USER"
fi

WORK="$(umask 077; mktemp -d "${TMPDIR:-/tmp}/devcopy.XXXXXX")"
SSHCFG="${WORK}/ssh_config"
STAGE_REMOTE="${STAGE_REL}/${NAME}"; [ "$CMD" != fetch ] || STAGE_REMOTE="${STAGE_REL}/fetch-${NAME}"
PARTIAL=""
cleanup() {
  if [ "$CMD" != remove ] && [ -f "$SSHCFG" ] && [ "${STAGED:-0}" = 1 ]; then
    ssh -F "$SSHCFG" -- "$TARGET" "rm -rf $(sq "$STAGE_REMOTE")" >/dev/null 2>&1 || \
      log "could not remove ~/${STAGE_REMOTE} on the server; delete it by hand (it holds logins)"
  fi
  [ -z "$PARTIAL" ] || rm -rf "$PARTIAL"
  rm -rf "$WORK"
}
trap cleanup EXIT
trap 'exit 130' INT TERM HUP

TARGET=devserver
write_ssh_config() {
  local h low l
  if [[ ! "$HOST" =~ ^[0-9.]+$ && "$HOST" != *:* ]]; then
    h="$(ssh -G -- "$HOST" 2>/dev/null | sed -n 's/^hostname //p' | head -1)" || h=""
    if [ -n "$h" ] && [ "${h,,}" != "${HOST,,}" ]; then TARGET=$HOST; fi
    low=${HOST,,}
    if [ "$TARGET" = devserver ] && [ "$HOST" != "$low" ]; then
      l="$(ssh -G -- "$low" 2>/dev/null | sed -n 's/^hostname //p' | sed -n 1p)" || l=""
      if [ -n "$l" ] && [ "${l,,}" != "$low" ]; then
        die "'${HOST}' is not a name in your ssh settings, but '${low}' is (upper and lower case count): use --host ${low}. Nothing was contacted"
      fi
    fi
  fi
  {
    if [ "$TARGET" = devserver ]; then printf 'Host devserver\n  HostName %s\n  User %s\n' "$HOST" "$SUSER"
    else printf 'Host %s\n' "$HOST"; [ -z "$SUSER_SET" ] || printf '  User %s\n' "$SUSER"; fi
    printf '  ConnectTimeout 15\n  ControlMaster auto\n  ControlPath %s/cm\n  ControlPersist 10\n' "$WORK"
    printf 'Include ~/.ssh/config\n'; } >"$SSHCFG"
}
rsh() { local o=(); while [ "${1:-}" = -t ]; do o+=(-t); shift; done; ssh -F "$SSHCFG" ${o[@]+"${o[@]}"} -- "$@"; }

check_connect() {
  local err="${WORK}/ssh.err" why
  rsh "$TARGET" true 2>"$err" && return 0
  why="$(sed '/^[[:space:]]*$/d' "$err" | tail -n1)"
  die "could not connect to ${HOST}: ${why:-ssh failed}"
}

remote_sudo() {
  local script=$1 a cmd; shift
  cmd="sudo -- bash -c $(sq "$script") devcopy"
  for a in "$@"; do cmd+=" $(sq "$a")"; done
  rsh -t "$TARGET" "$cmd"
}

excl_decl() {
  local -n _x="EXCL_${1^^}"; local e
  printf 'EX_%s=(' "$1"; for e in "${EXCL_COMMON[@]}" "${_x[@]}"; do printf ' %s' "$(sq "$e")"; done; printf ' )'
}
if command -v sha256sum >/dev/null 2>&1; then SUMCMD=(sha256sum); else SUMCMD=(shasum -a 256); fi

GUARD='set -eu; n=$1; root=$2
for k in repos memory conversations logins; do d="$root/$k/$n"
  if [ -L "$d" ] || [ ! -d "$d" ] || [ "$(readlink -f "$d")" != "$d" ]; then
    echo "devcopy: no folder $d on this server" >&2; exit 3; fi; done'

HR_CHECK='hr="$root/hostconf"
if [ -L "$hr" ] || { [ -e "$hr" ] && { [ ! -d "$hr" ] || [ "$(stat -c %u "$hr")" != "$ROOT_UID" ]; }; }; then echo "devcopy: the host settings place $hr is a link, or not a real folder owned by root; refusing" >&2; exit 4; fi'

FIND_CN='
cn="code-$n"; docker inspect "$cn" >/dev/null 2>&1 || cn=$(docker ps -a --filter "label=devcontainer.local_folder=$root/repos/$n" --format "{{.Names}}" | sed -n 1p)'
COPY_GUARD="${GUARD}
[ -x \"\${4:-/nonexistent}\" ] && [ -r \"\${5:-/nonexistent}\" ] || { echo \"devcopy: the server's program \${4:-?} or its settings file \${5:-?} is missing; nothing was sent\" >&2; exit 6; }"

if [ "$CMD" = kept ]; then
  write_ssh_config; check_connect
  KEPT_SCRIPT="${GUARD}
k=\"\$root/kept/\$n\"
if [ ! -d \"\$k\" ] || [ -L \"\$k\" ]; then echo \"devcopy: nothing is kept for \$n\" >&2; exit 0; fi
du -sh \"\$k\"/* >&2 || true
echo \"devcopy: kept for \$n, in \$k (root only, not in the nightly backup); remove one with: sudo rm -rf <path above>\" >&2"
  remote_sudo "$KEPT_SCRIPT" "$NAME" "$REMOTE_ROOT" || die "could not list what is kept for '${NAME}'"
  exit 0
fi

if [ "$CMD" = remove ]; then
  printf 'This DELETES everything imported for "%s" on the development server (repos with .materialized and\n' "$NAME" >&2
  printf 'worktrees, memory, conversations, logins, host settings and git identity) and stops that container.\n' >&2
  printf 'Other containers are not touched.\n' >&2
  printf 'Commits that are on no remote and work that is not on GitHub (worktrees too) are DELETED with it, and nothing is\n' >&2
  printf 'fetched first: if you may want a copy back, stop and run: fetch all %s\n' "$NAME" >&2
  FDEST="${DEVCOPY_FETCH_DIR:-${HOME}/dev-container-fetch}"
  LASTOK="$(find "${FDEST}/${NAME}" -mindepth 2 -maxdepth 2 -name COMPLETE 2>/dev/null | LC_ALL=C sort | tail -n 1)" || LASTOK=""
  if [ -n "$LASTOK" ]; then
    printf 'A complete fetch of "%s" is on this machine: %s\n  (%s).\n' "$NAME" "$(dirname -- "$LASTOK")" "$(sed -n 1p "$LASTOK")" >&2
    printf 'It does not hold the gitignored files of the checkout, nor files in folders the copy always leaves out (see its line above): those are deleted with the rest.\n' >&2
  else
    printf 'NO complete fetch of "%s" was found in %s (only "fetch all", ending in MATCH, counts; one kind alone or one marked INCOMPLETE does not).\n' "$NAME" "$FDEST" >&2
  fi
  printf 'Type the container name to confirm: ' >&2
  read -r ANSWER || ANSWER=""
  [ "$ANSWER" = "$NAME" ] || die "not confirmed; nothing was deleted"
  write_ssh_config; check_connect
  REMOVE_SCRIPT="ROOT_UID=${ROOT_UID_VAL}
${GUARD}${FIND_CN}
${HR_CHECK}
hd=\"\$root/hostconf/\$n\"
if [ -L \"\$hd\" ]; then echo \"devcopy: a link where this container's host settings are; nothing was removed\" >&2; exit 4; fi
if [ -n \"\$cn\" ]; then
  docker stop \"\$cn\" >/dev/null
  [ \"\$(docker inspect -f '{{.State.Running}}' \"\$cn\")\" != true ] || { echo \"devcopy: \$cn is still running; nothing deleted\" >&2; exit 4; }
fi
e=\$(mktemp -d)
for k in repos memory conversations logins; do
  rsync -r --delete --omit-dir-times \"\$e\"/ \"\$root/\$k/\$n\"/
done
if [ -d \"\$hd\" ]; then rsync -r --delete --omit-dir-times \"\$e\"/ \"\$hd\"/; rmdir \"\$hd\"; fi
rmdir \"\$e\"
if [ -d \"\$root/kept/\$n\" ] && [ ! -L \"\$root/kept/\$n\" ]; then ks=\$(du -sh \"\$root/kept/\$n\" | cut -f1); echo \"devcopy: NOT removed: old repositories, overwritten logins and memory that earlier copies kept for \$n (\$ks) stay in \$root/kept/\$n; delete them with: sudo rm -rf \$root/kept/\$n\" >&2; fi
echo \"devcopy: removed what was imported for \$n (repos with .materialized and worktrees, memory, conversations, logins, host settings); container \${cn:-(none)} is stopped\" >&2"
  remote_sudo "$REMOVE_SCRIPT" "$NAME" "$REMOTE_ROOT" || die "remove failed or '${NAME}' is not on the server; nothing else was touched"
  log "Done. Revoke the container's tokens at the provider if you will not copy it again."
  log "Keys left in the server account's home by an OLDER version of this tool (~/.config/prometheus-devcontainer, ~/.gitconfig) are not touched: delete them by hand."
  exit 0
fi

if [ "$CMD" = fetch ]; then
  case "/${DEST}/" in */../*) die "no .. in the folder name; give the full path" ;; esac
  case "$DEST" in /*) ;; *) DEST="${PWD}/${DEST}" ;; esac
  anc=$DEST; rest=""
  while [ ! -d "$anc" ] && [ "$anc" != / ]; do rest="/$(basename "$anc")${rest}"; anc=$(dirname "$anc"); done
  DEST_ABS="$(cd "$anc" && pwd -P)${rest}"
  case "${DEST_ABS}/" in "${REPO_DIR_SELF}/"*|"$(cd "$REPO_DIR_SELF" && pwd -P)/"*)
    die "the fetched copy holds logins: choose a folder outside this repository" ;; esac
  write_ssh_config; check_connect
  STAGED=1
  rsh "$TARGET" "rm -rf $(sq "$STAGE_REMOTE") && umask 077 && mkdir -p $(sq "$STAGE_REMOTE") && chmod 700 $(sq "$STAGE_REL") $(sq "$STAGE_REMOTE")" \
    || die "cannot create the staging folder on the server"
  STAGE_HOME="$(rsh "$TARGET" 'cd && pwd' | tail -n1)"
  [[ "$STAGE_HOME" =~ ^/.+ ]] || die "the server did not give a home folder"
  STAGE_ABS="${STAGE_HOME}/${STAGE_REMOTE}"
  [[ "$STAGE_ABS" == */.provisioner-devcopy/* && "$STAGE_ABS" != *..* ]] || die "bad staging path"
  EXDECL=""
  for k in "${FETCH_ALL[@]}"; do EXDECL+="$(excl_decl "$k")"$'\n'; done
  FETCH_BODY='st=$3; kinds=$4
case "$st" in *..*) echo "devcopy: bad staging path" >&2; exit 4;; /?*/.provisioner-devcopy/?*) ;; *) echo "devcopy: bad staging path" >&2; exit 4;; esac
own=${SUDO_USER:-$(id -un)}
asown() { if [ "$(id -u)" = 0 ]; then setpriv --reuid="$ou" --regid="$og" --clear-groups --no-new-privs --inh-caps=-all --bounding-set=-all "$@"; else "$@"; fi; }
pz=0; if [ "$(docker inspect -f "{{.State.Running}}" "$cn" 2>/dev/null)" = true ]; then docker pause "$cn" >/dev/null && pz=1; fi
trap '"'"'chown -R "$own" "$st"; [ "$pz" = 0 ] || docker unpause "$cn" >/dev/null 2>&1'"'"' EXIT
for k in $kinds; do
  case "$k" in hostconf) s="$root/hostconf/$n/conf";; materialized) s="$root/repos/$n/.materialized";; worktrees) s="$root/repos/$n/.claude/worktrees";; *) s="$root/$k/$n";; esac
  d="$st/$k"; mkdir -p "$d"
  if [ "$k" = hostconf ] || [ "$k" = materialized ] || [ "$k" = worktrees ]; then
    if [ -d "$s" ] && [ ! -L "$s" ] && [ "$(readlink -f "$s")" = "$s" ]; then declare -n x="EX_$k"; rsync -rlpt --safe-links "${x[@]}" "$s/" "$d/"; unset -n x
    else echo "devcopy: no $k folder on the server for $n; nothing to fetch for it" >&2; fi
    if [ "$k" = hostconf ] && [ -f "$root/hostconf/$n/gitconfig" ] && [ ! -L "$root/hostconf/$n/gitconfig" ]; then cp "$root/hostconf/$n/gitconfig" "$st/gitconfig"; fi
  elif [ "$k" = repos ]; then
    [ -d "$s/.git" ] && [ ! -L "$s/.git" ] || { echo "devcopy: $s is not a checkout" >&2; exit 6; }
    ou=$(stat -c %u "$s"); og=$(stat -c %g "$s"); [ "$ou" != 0 ] || { echo "devcopy: $s is owned by root" >&2; exit 6; }
    sr=$(readlink -f "$s"); l="$st/.repos.list"
    keep() { local f dn r; declare -A okd=(); while IFS= read -r -d "" f; do
        dn=$(dirname -- "$f")
        if [ -z "${okd[$dn]:-}" ]; then
          r=$(readlink -f -- "$s/$dn" 2>/dev/null || true)
          case "$r" in "$sr"|"$sr"/*) okd[$dn]=1 ;; *) okd[$dn]=0 ;; esac
        fi
        [ "${okd[$dn]}" = 1 ] || continue
        case "/$f" in */node_modules/*|*/.venv/*|*/.terraform/*|*/.genesis/*|*/__pycache__/*|/vault_pass|/.claude/worktrees/*|/wt-*) printf "%s\0" "$f" >>"$l.skip"; continue ;; esac
        if [ -e "$s/$f" ] || [ -L "$s/$f" ]; then printf "%s\0" "$f"; fi; done; }
    gl() { asown env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/nonexistent GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null \
        git --no-optional-locks --no-pager -c core.pager=cat -c core.fsmonitor=false -c core.hooksPath=/dev/null -C "$s" "$@"; }
    set -o pipefail
    : >"$l.skip"
    gl ls-files -z --cached | keep >"$l.t"
    gl ls-files -z --others --exclude-standard -- . ":(exclude).materialized" ":(exclude).claude/worktrees" | keep >"$l.u"
    { printf ".git\0"; cat "$l.t" "$l.u"; } >"$l"
    rsync -rlpt --safe-links --files-from="$l" --from0 "${EX_repos[@]}" "$s/" "$d/"
    nu=0; while IFS= read -r -d "" f; do if [ -e "$d/$f" ] || [ -L "$d/$f" ]; then nu=$((nu+1)); fi; done <"$l.u"
    ni=$(gl ls-files -z --others --ignored --exclude-standard -- . ":(exclude).materialized" ":(exclude).claude/worktrees" | tr -cd "\0" | wc -c)
    nk=$(tr -cd "\0" <"$l.skip" | wc -c)
    { echo "untracked=$nu"; echo "ignored=$ni"; echo "skipped=$nk"; tr "\0" "\n" <"$l.skip" | sed "s#/.*##" | LC_ALL=C sort -u | sed -n 1,15p | sed "s/^/skipped_name=/"; gl ls-files -z --others --ignored --exclude-standard --directory -- . ":(exclude).materialized" ":(exclude).claude/worktrees" | tr "\0" "\n" | sed -n 1,15p | sed "s/^/ignored_name=/"; } >"$st/repos.report"
    set +o pipefail
    rm -f "$l" "$l.t" "$l.u" "$l.skip"
  else
    declare -n x="EX_$k"; rsync -rlpt --safe-links "${x[@]}" "$s/" "$d/"; unset -n x
  fi
  chown -R "$own" "$d"
done
case " $kinds " in *" memory "*) ( cd "$root/memory/$n" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum ) >"$st/memory.sha256";; esac
chmod -R u+rwX,go-rwx "$st"
echo "devcopy: staged $kinds for $n" >&2'
  remote_sudo "${EXDECL}${GUARD}${FIND_CN}
${FETCH_BODY}" "$NAME" "$REMOTE_ROOT" "$STAGE_ABS" "$FKINDS" || die "the folder check or read failed (is '${NAME}' on the server?); nothing was fetched"

  mk=(); [ -d "$DEST_ABS" ] || mk+=("$DEST_ABS"); [ -d "${DEST_ABS}/${NAME}" ] || mk+=("${DEST_ABS}/${NAME}")
  mkdir -p "${DEST_ABS}/${NAME}"; [ "${#mk[@]}" -eq 0 ] || chmod 700 "${mk[@]}"
  PARTIAL="$(umask 077; mktemp -d "${DEST_ABS}/${NAME}/.fetching.XXXXXX")"
  for k in $FKINDS; do
    mkdir -p "${PARTIAL}/${k}"
    rsync -rlpt --safe-links -e "ssh -F '${SSHCFG}'" "${TARGET}:${STAGE_REMOTE}/${k}/" "${PARTIAL}/${k}/" \
      || die "bringing ${k} down failed; staging and the partial folder will be removed"
  done
  case " $FKINDS " in *" hostconf "*)
    if rsh "$TARGET" "[ -f $(sq "${STAGE_REMOTE}/gitconfig") ]"; then
      rsync -p -e "ssh -F '${SSHCFG}'" "${TARGET}:${STAGE_REMOTE}/gitconfig" "${PARTIAL}/gitconfig" \
        || die "bringing the git identity down failed; staging and the partial folder will be removed"
    fi ;; esac
  case " $FKINDS " in *" repos "*)
    rsync -t -e "ssh -F '${SSHCFG}'" "${TARGET}:${STAGE_REMOTE}/repos.report" "${PARTIAL}/repos.report" \
      || die "could not read the server's count of files that stay behind; nothing was kept" ;; esac
  have_mem=0; case " $FKINDS " in *" memory "*) have_mem=1 ;; esac
  if [ "$have_mem" = 1 ]; then
    rsync -t -e "ssh -F '${SSHCFG}'" "${TARGET}:${STAGE_REMOTE}/memory.sha256" "${PARTIAL}/memory.sha256" \
      || die "could not read the server's memory checksums; nothing was kept"
  fi
  rsh "$TARGET" "rm -rf $(sq "$STAGE_REMOTE")" && STAGED=0 \
    || log "could not remove ~/${STAGE_REMOTE} on the server; delete it by hand (it holds logins)"
  FINAL="${DEST_ABS}/${NAME}/$(date +%Y-%m-%d)"
  [ ! -e "$FINAL" ] && [ ! -L "$FINAL" ] || FINAL="${DEST_ABS}/${NAME}/$(date +%Y-%m-%d-%H%M%S)"
  i=1; B=$FINAL; while [ -e "$FINAL" ] || [ -L "$FINAL" ]; do i=$((i+1)); FINAL="${B}-${i}"; done
  mv "$PARTIAL" "$FINAL" || die "could not name the fetched folder"
  PARTIAL=""
  log "Fetched ${FKIND} of ${NAME} into ${FINAL}"
  verdict=0
  N_NEW=0; N_STAY=0; N_LEFT=0
  if [ -f "${FINAL}/repos.report" ]; then
    N_NEW="$(sed -n 's/^untracked=\([0-9]*\)$/\1/p' "${FINAL}/repos.report" | sed -n 1p)"; N_STAY="$(sed -n 's/^ignored=\([0-9]*\)$/\1/p' "${FINAL}/repos.report" | sed -n 1p)"
    N_LEFT="$(sed -n 's/^skipped=\([0-9]*\)$/\1/p' "${FINAL}/repos.report" | sed -n 1p)"
    N_NEW=${N_NEW:-0}; N_STAY=${N_STAY:-0}; N_LEFT=${N_LEFT:-0}
    log "Checkout: ${N_NEW} file(s) that were never added to git were brought too (with the tracked ones)."
    log "  ${N_STAY} gitignored file(s) STAY on the server and are NOT in this fetch (caches, build output, local settings, key files). Top-level names:"
    sed -n 's/^ignored_name=//p' "${FINAL}/repos.report" | LC_ALL=C tr -c '[:alnum:]._/\n -' '?' | sed 's/^/    /' >&2
    log "  ${N_LEFT} file(s) in folders the copy always leaves out (node_modules, .venv, .terraform, .genesis, __pycache__, vault_pass, worktrees) STAY on the server and are NOT in this fetch, whether tracked or never added. Top-level names:"
    sed -n 's/^skipped_name=//p' "${FINAL}/repos.report" | LC_ALL=C tr -c '[:alnum:]._/\n -' '?' | sed 's/^/    /' >&2
  fi
  if [ "$have_mem" = 1 ]; then
    here="$(cd "${FINAL}/memory" && find . -type f -print0 | LC_ALL=C sort -z | xargs -0 -r "${SUMCMD[@]}")"
    hbytes="$(cd "${FINAL}/memory" && find . -type f -print0 | xargs -0 -r cat | wc -c | tr -d ' ')"
    sdig="$(printf '%s\n' "$(cat "${FINAL}/memory.sha256")" | "${SUMCMD[@]}" | cut -c1-16)"; hdig="$(printf '%s\n' "$here" | "${SUMCMD[@]}" | cut -c1-16)"
    log "Memory on the server: $(grep -c . "${FINAL}/memory.sha256") files, list digest ${sdig}"
    log "Memory here: $(grep -c . <<<"$here") files, ${hbytes} bytes, list digest ${hdig}"
    if [ "$here" = "$(cat "${FINAL}/memory.sha256")" ]; then log "MATCH: the memory folder is identical on both sides ($(grep -c . <<<"$here") files)"
    else
      log "MISMATCH: the memory folder differs between the server and here; fetch again"; verdict=1
      : > "${FINAL}/INCOMPLETE"
      log "The fetched folder is marked INCOMPLETE (file INCOMPLETE inside it); do not restore from it."
    fi
  else
    log "Memory was not fetched, so there is no checksum check."
  fi
  if [ "$FKIND" = all ] && [ "$verdict" = 0 ]; then
    printf 'fetched everything the tool can bring; %s never-added files were brought; %s ignored files and %s files in folders the copy always leaves out stayed on the server\n' "$N_NEW" "$N_STAY" "$N_LEFT" >"${FINAL}/COMPLETE"
  fi
  log "To restore it: see 'Restore from a fetched copy' in docs/handbook/DEV-CONTAINER-MOVE.md (host settings: --host-conf-dir <it>/hostconf --gitconfig-file <it>/gitconfig; --materialized-dir <it>/materialized; --worktrees-dir <it>/worktrees with --with-worktrees)"
  exit "$verdict"
fi

read_volume() {
  local volume=$1 image=$2 dest=$3 tries="${DEVCOPY_READ_TRIES:-5}" pause="${DEVCOPY_READ_PAUSE:-2}" try=1 ps
  while :; do
    find "$dest" -mindepth 1 -delete || die "could not empty ${dest} before reading the logins"
    ps=(0 0)
    docker run --rm --pull never --network none --read-only --cap-drop ALL \
      -v "${volume}:/v:ro" --entrypoint tar "$image" -C /v -cf - . | tar -xf - -C "$dest" || ps=("${PIPESTATUS[@]}")
    [ "${ps[1]}" -eq 0 ] || die "could not unpack the logins read from docker volume ${volume} (writer exit ${ps[1]})"
    [ "${ps[0]}" -eq 0 ] && break
    [ "${ps[0]}" -eq 1 ] || die "could not read docker volume ${volume} (reader exit ${ps[0]})"
    [ "$try" -lt "$tries" ] || die "the container kept writing to its logins while they were read (${tries} tries in a row), so no consistent copy could be made. Stop or idle the session in the container for a moment and run the copy again"
    log "the logins changed while being read (try ${try} of ${tries}); reading them again"
    try=$((try+1)); sleep "$pause"
  done
}

json_ok() {
  if command -v python3 >/dev/null 2>&1; then python3 -I -c 'import json,sys; json.load(open(sys.argv[1]))' "$1" >/dev/null 2>&1
  elif command -v jq >/dev/null 2>&1; then jq -e . "$1" >/dev/null 2>&1
  else die "cannot check the logins: neither python3 nor jq is installed here"; fi
}
check_logins_json() {
  local f
  for f in .credentials.json .claude.json; do
    [ -e "$1/$f" ] || { log "  ${f}: not among the logins that were read; the server will have no ${f} for this container"; continue; }
    json_ok "$1/$f" || die "the copied ${f} does not parse as JSON (it was probably torn while being read); nothing was sent. Run the copy again"
  done
}

if [ -z "$REPO_SRC" ]; then
  [ "$NAME" = prometheus ] || die "give the checkout of ${NAME}: --repo-dir"
  REPO_SRC=$REPO_DIR_SELF
fi
[ -d "$REPO_SRC" ] || die "checkout not found: ${REPO_SRC}"
REPO_SRC="$(cd "$REPO_SRC" && pwd)"
[ -n "$MEM_SRC" ] || MEM_SRC="${HOME}/.claude/projects/$(printf '%s' "$REPO_SRC" | sed 's#/#-#g')/memory"
if [ -z "$LOGINS_SRC" ]; then
  [ -n "$VOLUME" ] || VOLUME="${NAME}-devc-claude"
  [ -n "$IMAGE" ] || IMAGE="$(docker images --format '{{.Repository}}' 2>/dev/null | grep -E '^vsc-prometheus-.*-uid$' | head -1 || true)"
  [ -n "$IMAGE" ] || die "cannot read the container's logins: no --logins-dir and no devcontainer image (--image)"
  LOGINS_SRC="${WORK}/claude"; mkdir -p "$LOGINS_SRC"
  docker volume inspect "$VOLUME" >/dev/null 2>&1 || die "docker volume ${VOLUME} does not exist (pass --volume, or --logins-dir)"
  read_volume "$VOLUME" "$IMAGE" "$LOGINS_SRC"
  check_logins_json "$LOGINS_SRC"
fi
[ -n "$CONV_SRC" ] || CONV_SRC="${LOGINS_SRC}/projects"
SRC_repos=$REPO_SRC; SRC_memory=$MEM_SRC; SRC_conversations=$CONV_SRC; SRC_logins=$LOGINS_SRC
for k in "${KINDS[@]}"; do v="SRC_$k"; [ -d "${!v}" ] || die "nothing to copy for ${k}: ${!v} does not exist (override with its flag)"; done
git -C "$REPO_SRC" rev-parse --git-dir >/dev/null 2>&1 || die "${REPO_SRC} is not a git checkout"
REPO_LIST="${WORK}/repos.list"
{ printf '.git\0'
  git -C "$REPO_SRC" ls-files -z --cached | while IFS= read -r -d '' f; do
    if [ -e "${REPO_SRC}/${f}" ] || [ -L "${REPO_SRC}/${f}" ]; then printf '%s\0' "$f"; fi
  done; } >"$REPO_LIST"
files_from() {
  if [ "$1" = repos ]; then printf '%s\n' "--files-from=${REPO_LIST}" --from0
  elif [ "$1" = worktrees ]; then printf '%s\n' "--files-from=${WT_LIST}" --from0; fi
}
[ -z "$GH_SRC" ] || [ -d "$GH_SRC" ] || die "gh folder not found: ${GH_SRC}"
GH_GIVEN=1; [ -n "$GH_SRC" ] || GH_GIVEN=0
[ -n "$GH_SRC" ] || { [ ! -d "${HOME}/.config/gh" ] || GH_SRC="${HOME}/.config/gh"; }
[ -n "$HOSTCONF_SRC" ] || HOSTCONF_SRC="${HOME}/.config/prometheus-devcontainer"
[ -n "$GITCONFIG_SRC" ] || GITCONFIG_SRC="${HOME}/.gitconfig"
gh_token() { grep -qE '^[[:space:]]*oauth_token:[[:space:]]*[^[:space:]]' "$1/hosts.yml" 2>/dev/null; }
OWN_GH=0; if gh_token "${LOGINS_SRC}/gh"; then OWN_GH=1; fi
if [ -n "$GH_SRC" ] && ! gh_token "$GH_SRC"; then
  log "  gh: ${GH_SRC} holds no GitHub token (it may sit in the desktop's keyring); not sent"; GH_SRC=""
elif [ -n "$GH_SRC" ] && [ "$GH_GIVEN" = 0 ] && [ "$OWN_GH" = 1 ]; then
  log "  gh: the container's own GitHub login is sent with its logins; the desktop's is not needed"; GH_SRC=""
fi
if [ "$OWN_GH" = 0 ] && [ -e "${LOGINS_SRC}/gh/hosts.yml" ]; then EXCL_LOGINS+=(--exclude='/gh/hosts.yml'); fi
if [ "$OWN_GH" = 0 ] && [ -z "$GH_SRC" ]; then log "  gh: NO GitHub token found here; on the server you will have to run: gh auth login -h github.com --web"; fi
SRC_materialized="${MATERIALIZED_SRC:-${REPO_SRC}/.materialized}"; SRC_worktrees="${WORKTREES_SRC:-${REPO_SRC}/.claude/worktrees}"; SRC_hostconf=$HOSTCONF_SRC
extras=()
for k in materialized hostconf; do
  v="SRC_$k"
  if [ -d "${!v}" ]; then extras+=("$k"); else log "  ${k}: ${!v} is not here; skipped"; fi
done
WT_LIST="${WORK}/worktrees.list"; WT_CARRIED=(); WT_SKIPPED=(); WT_GD=""
wt_find_gitdir() {
  local gd alt; WT_GD=""
  [ -f "${wtd}.git" ] || return 0
  gd="$(sed -n 's/^gitdir: *//p' "${wtd}.git" | sed -n 1p)"
  case "$gd" in /*) ;; *) gd="${wtd}${gd}" ;; esac
  if [ -d "$gd" ]; then WT_GD=$gd; return 0; fi
  alt="${REPO_SRC}/.git/worktrees/$(basename "$gd")"
  if [ -d "$alt" ]; then WT_GD=$alt; fi
}
wtgit() {
  if [ -f "${wtd}.git" ] && [ -z "$WT_GD" ]; then return 1; fi
  if [ -n "$WT_GD" ]; then ( cd "$wtd" && GIT_DIR=$WT_GD GIT_WORK_TREE=. git "$@" ); else ( cd "$wtd" && git "$@" ); fi
}
if [ "$WITH_WT" = 1 ]; then
  if [ -d "$SRC_worktrees" ]; then
    : > "$WT_LIST"
    for wtd in "$SRC_worktrees"/*/; do
      [ -d "$wtd" ] || continue
      wtn="$(basename "$wtd")"
      if [ ! -e "${wtd}.git" ]; then WT_SKIPPED+=("${wtn} (not a git worktree)"); continue; fi
      wt_find_gitdir
      wt_ok=1
      if [ -d "${wtd}.git" ]; then wt_scope="HEAD --branches"; else wt_scope="HEAD"; fi
      wt_ahead="$(wtgit rev-list --count $wt_scope --not --remotes 2>/dev/null)" || wt_ok=0
      wt_stash=""; if [ -d "${wtd}.git" ]; then wtgit stash list >"${WORK}/wt.stash" 2>/dev/null || wt_ok=0; if [ -s "${WORK}/wt.stash" ]; then wt_stash=1; fi; fi
      wtgit status --porcelain >"${WORK}/wt.status" 2>/dev/null || wt_ok=0
      if [ -s "${WORK}/wt.status" ]; then wt_dirty=1; else wt_dirty=""; fi
      if [ "$wt_ok" = 0 ] || [ -z "$wt_ahead" ]; then WT_SKIPPED+=("${wtn} (state unreadable: NOT carried; look at it by hand)"); continue
      elif [ "$wt_ahead" -gt 0 ]; then WT_CARRIED+=("${wtn} (${wt_ahead} commits on no remote)")
      elif [ -n "$wt_dirty" ]; then WT_CARRIED+=("${wtn} (tree not clean)")
      elif [ -n "$wt_stash" ]; then WT_CARRIED+=("${wtn} (has a stash)")
      else WT_SKIPPED+=("${wtn}"); continue; fi
      if ! wtgit ls-files -z --cached --others --exclude-standard >"${WORK}/wt.files" 2>/dev/null; then
        unset 'WT_CARRIED[${#WT_CARRIED[@]}-1]'; WT_SKIPPED+=("${wtn} (its file list could not be read: NOT carried; look at it by hand)"); continue
      fi
      { printf '%s/.git\0' "$wtn"
        while IFS= read -r -d '' f; do
          if [ -e "${wtd}${f}" ] || [ -L "${wtd}${f}" ]; then printf '%s/%s\0' "$wtn" "$f"; fi
        done <"${WORK}/wt.files"; } >> "$WT_LIST"
    done
    if [ "${#WT_CARRIED[@]}" -gt 0 ]; then extras+=(worktrees); fi
    log "  worktrees: ${#WT_CARRIED[@]} carried, ${#WT_SKIPPED[@]} skipped (all on GitHub and clean, or not a worktree)"
    for wtn in ${WT_CARRIED[@]+"${WT_CARRIED[@]}"}; do log "    carried: ${wtn}"; done
    for wtn in ${WT_SKIPPED[@]+"${WT_SKIPPED[@]}"}; do log "    skipped: ${wtn}"; done
  else log "  worktrees: ${SRC_worktrees} is not here; skipped"; fi
fi
HAVE_GITCONFIG=0
if [ -f "$GITCONFIG_SRC" ]; then HAVE_GITCONFIG=1; else log "  gitconfig: ${GITCONFIG_SRC} is not here; skipped"; fi

link_outside() {
  local -a parts; local p depth=0
  case $2 in /*) return 0 ;; esac
  IFS=/ read -ra parts <<<"$1/$2"
  for p in "${parts[@]}"; do
    case "$p" in ""|.) ;; ..) depth=$((depth-1)); [ "$depth" -ge 0 ] || return 0 ;; *) depth=$((depth+1)) ;; esac
  done
  return 1
}
SKIPPED=(); SKIP_KEYS=0
excl_for() { local -n _e="EXCL_${1^^}"; printf '%s\n' "${EXCL_COMMON[@]}" "${_e[@]}"; }
num() { sed -n "s/^$1: *\([0-9,.]*\).*/\1/p" | head -1 | tr -d ',.'; }

log "Would send to the development server as container '${NAME}':"
legs=("${KINDS[@]}" ${extras[@]+"${extras[@]}"}); [ -z "$GH_SRC" ] || legs+=(gh)
for k in "${legs[@]}"; do
  if [ "$k" = gh ]; then src=$GH_SRC; EXCL_GH=(); else v="SRC_$k"; src=${!v}; fi
  mapfile -t ex < <(excl_for "$k")
  mapfile -t ff < <(files_from "$k")
  out="$(rsync -rlt -n --stats --out-format='%i %n' "${ff[@]}" "${ex[@]}" "${src}/" "${WORK}/.dry/" 2>&1)" || die "cannot read ${src}"
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    tgt="$(readlink -- "${src}/${rel}" 2>/dev/null)" || continue
    if link_outside "$(dirname -- "$rel")" "$tgt"; then
      SKIPPED+=("${k}: ${rel}")
      case "$k" in logins|hostconf|materialized|gh) SKIP_KEYS=$((SKIP_KEYS+1)) ;; esac
    fi
  done < <(sed -n 's/^cL[^ ]* //p' <<<"$out")
  sent=$(num 'Number of regular files transferred' <<<"$out"); bytes=$(num 'Total transferred file size' <<<"$out")
  all=$(num 'Total file size' <<<"$out")
  if [ -z "$sent" ] || [ -z "$bytes" ] || [ -z "$all" ]; then die "could not read rsync's summary for ${k}"; fi
  printf '  %-14s %s files, %s bytes   (left behind: %s bytes)  <- %s\n' "$k" "$sent" "$bytes" \
    "$(( all - bytes ))" "$src" >&2
done
if [ "$HAVE_GITCONFIG" = 1 ]; then
  printf '  %-14s %s files   (written to this container only, replacing the one it has)  <- %s\n' gitconfig 1 "$GITCONFIG_SRC" >&2
fi
N_UNTRACKED="$(git -C "$REPO_SRC" ls-files -z --others --exclude-standard -- . ':(exclude).materialized' ':(exclude).claude/worktrees' 2>/dev/null | tr -cd '\0' | wc -c | tr -d ' ')" || N_UNTRACKED=""
N_IGNORED="$(git -C "$REPO_SRC" ls-files -z --others --ignored --exclude-standard 2>/dev/null | tr -cd '\0' | wc -c | tr -d ' ')" || N_IGNORED=""
cnt_say() { if [ -n "$1" ]; then printf '%s' "$1"; else printf 'an unknown number (could not be counted)'; fi; }
log "Left behind on purpose: $(cnt_say "$N_UNTRACKED") untracked and $(cnt_say "$N_IGNORED") gitignored files in the checkout (git add what you"
if [ "$WITH_WT" = 1 ]; then wt_say=".claude/worktrees (all but the ones listed above)"; else wt_say=".claude/worktrees (--with-worktrees carries only those with work not on GitHub)"; fi
log "  want kept; .materialized is sent as its own part), ${wt_say}, node_modules,"
log "  caches, shell snapshots, debug logs, and each project's memory inside conversations."
log "Kept: the whole .git, every tracked file (modified or not), .credentials.json, .claude.json, gh/,"
log "  the host settings folder and .materialized/ (secrets: owner-only on the server)."
log "If a session of this container was copied by an OLDER version of this tool, its keys are not mounted any more: it has none at its next"
log "  start until this copy has run. Do not restart such a session with the new code before this copy."
if [ "${#SKIPPED[@]}" -gt 0 ]; then
  log "LEFT OUT: ${#SKIPPED[@]} link(s) point outside the folder they sit in, and the copy does not send them:"
  for rel in "${SKIPPED[@]}"; do log "    ${rel}"; done
  if [ "$SKIP_KEYS" -gt 0 ]; then log "  ${SKIP_KEYS} of them sit in the logins, host settings, gh or .materialized: a key or a login may be missing, so this copy will end as NOT a full copy."; fi
fi
[ "$DRY" -eq 0 ] || { log "Dry run: nothing was sent."; exit 0; }

printf 'Send this? Type yes to continue: ' >&2
read -r ANSWER || ANSWER=""
[ "$ANSWER" = yes ] || die "not confirmed; nothing was sent"
if [ "$REPLACE" = 1 ]; then
  printf 'You asked to REPLACE what the server holds: if it holds work the copy lacks, the WHOLE old checkout (tree, .git, worktrees) is kept under another name and the\n' >&2
  printf 'copy takes its place. Memory, conversations and logins it overwrites are kept in dated folders either way. Type the container name to confirm: ' >&2
  read -r ANSWER || ANSWER=""
  [ "$ANSWER" = "$NAME" ] || die "not confirmed; nothing was sent"
fi
write_ssh_config; check_connect

SERVER_CFG="${REMOTE_ROOT}/dev-containers.json"
remote_sudo "$COPY_GUARD" "$NAME" "$REMOTE_ROOT" - "$SERVER_SCRIPT" "$SERVER_CFG" && rc=0 || rc=$?
if [ "$rc" -eq 6 ]; then
  die "the server has no ${SERVER_SCRIPT} or no ${SERVER_CFG}: the estate's development-container setup has not run there; nothing was sent"
elif [ "$rc" -eq 255 ]; then
  die "could not connect to ${HOST}: ssh failed during the folder check"
elif [ "$rc" -ne 0 ]; then
  die "'${NAME}' has no folders on the server (is the lap recent enough?); nothing was sent"
fi

STAGED=1
rsh "$TARGET" "rm -rf $(sq "$STAGE_REMOTE") && umask 077 && mkdir -p $(sq "$STAGE_REMOTE") && chmod 700 $(sq "$STAGE_REL") $(sq "$STAGE_REMOTE") && cd $(sq "$STAGE_REMOTE") && mkdir -p repos repos/.claude memory conversations logins hostconf" \
  || die "cannot create the staging folder on the server"
for k in "${legs[@]}"; do
  case "$k" in
    gh) src=$GH_SRC; dst="${STAGE_REMOTE}/logins/gh" ;;
    materialized) src=$SRC_materialized; dst="${STAGE_REMOTE}/repos/.materialized" ;;
    worktrees) src=$SRC_worktrees; dst="${STAGE_REMOTE}/repos/.claude/worktrees" ;;
    *) v="SRC_$k"; src=${!v}; dst="${STAGE_REMOTE}/${k}" ;;
  esac
  mapfile -t ex < <(excl_for "$k")
  mapfile -t ff < <(files_from "$k")
  rsync -rlpt --safe-links "${ff[@]}" "${ex[@]}" -e "ssh -F ${SSHCFG}" "${src}/" "${TARGET}:${dst}/" \
    || die "sending ${k} failed; staging will be removed"
done
if [ "$HAVE_GITCONFIG" = 1 ]; then
  rsync -pt -e "ssh -F ${SSHCFG}" "$GITCONFIG_SRC" "${TARGET}:${STAGE_REMOTE}/gitconfig" \
    || die "sending gitconfig failed; staging will be removed"
fi

FSCK_REMOTE='cd "$1" || exit 2; bad=0
for g in .git .claude/worktrees/*/.git; do
  [ -d "$g" ] && [ ! -L "$g" ] || continue
  env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/nonexistent GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git --no-optional-locks --no-pager -c core.fsmonitor=false -c core.hooksPath=/dev/null --git-dir="$g" fsck --connectivity-only --no-dangling >/dev/null 2>&1 || { echo "devcopy: the copy of $g is not whole" >&2; bad=1; }
done
exit $bad'
rsh "$TARGET" "bash -c $(sq "$FSCK_REMOTE") fsck $(sq "${STAGE_REMOTE}/repos")" \
  || die "the copy of the checkout that reached the server is not whole (the container on the laptop probably committed while it was read); nothing was changed on the server and staging will be removed. Copy again"

OWN_TUNNEL_PY='import sys, re, ipaddress
nets = []
for ln in sys.stdin:
    t = ln.split()
    key = "inet" if "inet" in t else ("inet6" if "inet6" in t else None)
    if len(t) < 4 or key is None or re.match(r"(lo|docker0|veth.*|virbr.*|br-[0-9a-f]{12})$", t[1]):
        continue
    try:
        nets.append(ipaddress.ip_interface(t[t.index(key) + 1]).network)
    except ValueError:
        pass
if not nets:
    sys.exit(3)
want = []
try:
    for ln in open(sys.argv[1], errors="replace"):
        m = re.match(r"\s*AllowedIPs\s*=\s*(.*)$", ln, re.I)
        if m:
            for x in m.group(1).split(","):
                if x.strip():
                    want.append(ipaddress.ip_network(x.strip(), strict=False))
except (OSError, ValueError):
    sys.exit(3)
for w in want:
    for n in nets:
        if w.version == n.version and w.overlaps(n):
            sys.exit(0)
sys.exit(4)'

CHECK_SCRIPT='rt=""; pz=0; tmp=""; SW=(); OLD=(); refuse=0; hard=0; seen=""; ASIDE=""; FORCE=${FORCE_REPLACE:-0}
KEPT="$root/kept/$n"; ASIDE_P=""
LANDED="$root/hostconf/$n/landed.list"; LANDEDX="$root/hostconf/$n/landed.index"
stamp=$(date +%Y%m%d%H%M%S)
ou=$(id -u "$OWNER"); og=$(id -g "$OWNER"); su=$(stat -c %u "$st"); sg=$(stat -c %g "$st")
GQ=(env -i PATH=/usr/sbin:/usr/bin:/sbin:/bin HOME=/nonexistent GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null git --no-optional-locks --no-pager -c core.pager=cat -c core.fsmonitor=false -c core.hooksPath=/dev/null)
asu() { local u=$1 g=$2; shift 2; if [ "$(id -u)" = 0 ]; then setpriv --reuid="$u" --regid="$g" --clear-groups --no-new-privs --inh-caps=-all --bounding-set=-all "$@"; else "$@"; fi; }
back() { [ "$was" != true ] || docker start "$cn" >/dev/null 2>&1 || true; }
revert_swaps() { local i g o; for ((i=${#SW[@]}-2; i>=0; i-=2)); do g=${SW[i]}; o=${SW[i+1]}; [ -z "$o" ] || { rm -rf "$g/.git"; mv -T "$o" "$g/.git"; echo "devcopy: the previous repository in $g was put back" >&2; }; done; SW=(); rm -f "$KEPT/cutoff"; }
restore_aside() { [ -z "$ASIDE_P" ] || { rm -rf "$rd"; mv -T "$ASIDE_P" "$rd" && echo "devcopy: the previous checkout was put back" >&2; ASIDE_P=""; }; }
kept_make() {
  if [ -L "$root/kept" ] || { [ -e "$root/kept" ] && { [ ! -d "$root/kept" ] || [ "$(stat -c %u "$root/kept")" != "$ROOT_UID" ]; }; }; then echo "devcopy: the place for kept things, $root/kept, is a link or not a real folder owned by root; refusing" >&2; exit 4; fi
  [ -d "$root/kept" ] || mkdir "$root/kept"; chown root:root "$root/kept"; chmod 0700 "$root/kept"
  [ -d "$KEPT" ] || mkdir "$KEPT"; chown root:root "$KEPT"; chmod 0700 "$KEPT"
}
cleanup() { revert_swaps; restore_aside; back; [ "$pz" = 0 ] || docker unpause "$cn" >/dev/null 2>&1 || true; [ -z "$rt" ] || rm -f "$rt"; [ -z "$tmp" ] || rm -rf "$tmp"; }
trap cleanup EXIT
say() { case "$seen" in *"|$*|"*) ;; *) echo "devcopy: REFUSED: $*" >&2; seen="$seen|$*|" ;; esac; refuse=1; }
say_hard() { say "$*"; hard=1; }
landed_same() { local h; [ "$main" = 1 ] && [ -f "$LANDED" ] && [ ! -L "$2" ] && [ -f "$2" ] || return 1; h=$(sha256sum "$2" | cut -d" " -f1); grep -qxF -- "$h $1" "$LANDED"; }
repo_check() {
  local W=$1 SG=$2 X=$3 XG=$4 lab=$5 main=$6 c ref sha nm="" nf=0 k=0 e xy p px=() meta
  [ -e "$SG" ] || return 0
  if [ -L "$SG" ] || [ ! -d "$SG" ]; then say "$lab: its git folder on the server is a link or not a folder, so what it holds cannot be compared"; return 0; fi
  if [ ! -d "$XG" ]; then say "$lab: the copy has no git record for it, so what the server holds there would be lost"; return 0; fi
  asu "$su" "$sg" "${GQ[@]}" --git-dir="$XG" rev-list --all </dev/null >"$tmp/reach.raw" 2>/dev/null || { say "$lab: the copy could not be read"; return 0; }
  if [ "$main" = 1 ]; then
    for e in "$XG"/worktrees/*/; do [ -d "$e" ] || continue; asu "$su" "$sg" "${GQ[@]}" --git-dir="$e" rev-list HEAD </dev/null >>"$tmp/reach.raw" 2>/dev/null || true; done
  fi
  LC_ALL=C sort -u "$tmp/reach.raw" >"$tmp/reach"
  asu "$ou" "$og" "${GQ[@]}" --git-dir="$SG" for-each-ref --format="%(objectname) %(refname)" </dev/null >"$tmp/refs" 2>/dev/null || { say "$lab: its refs on the server could not be read"; return 0; }
  c=$(asu "$ou" "$og" "${GQ[@]}" --git-dir="$SG" rev-parse -q --verify "HEAD^{commit}" </dev/null 2>/dev/null) || c=""
  [ -z "$c" ] || printf "%s HEAD\n" "$c" >>"$tmp/refs"
  if [ "$main" = 1 ]; then
    for e in "$SG"/worktrees/*/; do
      [ -d "$e" ] || continue
      c=$(asu "$ou" "$og" "${GQ[@]}" --git-dir="$e" rev-parse -q --verify "HEAD^{commit}" </dev/null 2>/dev/null) || c=""
      [ -z "$c" ] || printf "%s worktree-%s\n" "$c" "$(basename "$e")" >>"$tmp/refs"
    done
  fi
  : >"$tmp/lack.in"
  while read -r sha ref; do
    case "$ref" in refs/remotes/*) continue ;; esac
    c=$(asu "$ou" "$og" "${GQ[@]}" --git-dir="$SG" rev-parse -q --verify "$sha^{commit}" </dev/null 2>/dev/null) || continue
    if grep -qxF -- "$c" "$tmp/reach"; then continue; fi
    printf "%s\n" "$c" >>"$tmp/lack.in"
    case "$ref" in refs/heads/*) nm="$nm ${ref#refs/heads/}" ;; refs/tags/*) nm="$nm tag:${ref#refs/tags/}" ;; refs/stash) nm="$nm stash" ;; *) nm="$nm ${ref#refs/}" ;; esac
  done <"$tmp/refs"
  if [ -s "$tmp/lack.in" ]; then
    asu "$ou" "$og" "${GQ[@]}" --git-dir="$SG" rev-list --stdin <"$tmp/lack.in" 2>/dev/null | LC_ALL=C sort -u | LC_ALL=C comm -23 - "$tmp/reach" >"$tmp/lack.out" || true
    k=$(grep -c . "$tmp/lack.out" || true)
    say "$lab: the server holds $k commit(s) that the copy from the laptop does not have (on:$nm). The copy would replace them. Bring them to the laptop first with: bin/dev-container-move.sh fetch repos $n   then merge or push them there, and copy again. To replace it anyway, keeping the whole old tree: copy again with --keep-old-and-replace"
  fi
  if [ "$main" = 1 ]; then px=(-- . ":(exclude).materialized" ":(exclude).claude/worktrees" ":(exclude).git.provisioner-*"); fi
  asu "$ou" "$og" "${GQ[@]}" -C "$W" --git-dir="$SG" --work-tree="$W" status --porcelain -z --untracked-files=all --no-renames ${px[@]+"${px[@]}"} </dev/null >"$tmp/st" 2>/dev/null || { say "$lab: its files on the server could not be read"; return 0; }
  while IFS= read -r -d "" e; do
    xy=${e:0:2}; p=${e:3}
    if landed_same "$p" "$W/$p"; then continue; fi
    if [ -L "$X/$p" ] || [ -e "$X/$p" ]; then
      if [ -L "$W/$p" ] || [ -L "$X/$p" ]; then
        if [ -L "$W/$p" ] && [ -L "$X/$p" ] && [ "$(readlink "$W/$p")" = "$(readlink "$X/$p")" ]; then continue; fi
      elif cmp -s "$W/$p" "$X/$p"; then continue; fi
    else
      case "$xy" in *D*) continue ;; esac
    fi
    nf=$((nf+1))
  done <"$tmp/st"
  if [ "$nf" -gt 0 ]; then say "$lab: $nf file(s) on the server were changed or added there and the copy does not carry them. The copy would overwrite them or leave them out. Bring them to the laptop first with: bin/dev-container-move.sh fetch repos $n   and copy again, or copy again with --keep-old-and-replace to keep the whole old tree"; fi
  if asu "$ou" "$og" "${GQ[@]}" --git-dir="$SG" diff-index --cached --no-renames -z HEAD </dev/null >"$tmp/di" 2>/dev/null; then
    asu "$su" "$sg" "${GQ[@]}" --git-dir="$XG" ls-files -s </dev/null >"$tmp/xidx" 2>/dev/null || : >"$tmp/xidx"
    k=0
    while IFS= read -r -d "" meta && IFS= read -r -d "" p; do
      set -- $meta
      case "$5" in D*) continue ;; esac
      e=$(printf "%s %s 0\t%s" "$2" "$4" "$p")
      if grep -qxF -- "$e" "$tmp/xidx"; then continue; fi
      if [ "$main" = 1 ] && [ -f "$LANDEDX" ] && grep -qxF -- "$e" "$LANDEDX"; then continue; fi
      k=$((k+1))
    done <"$tmp/di"
    if [ "$k" -gt 0 ]; then say "$lab: $k staged change(s) in the index on the server are not in the copy and would be lost. Bring them to the laptop first with: bin/dev-container-move.sh fetch repos $n   and copy again, or copy again with --keep-old-and-replace to keep the whole old tree"; fi
  fi
  k=0
  if [ "$main" = 1 ] && [ -d "$SG/worktrees" ]; then
    for e in "$SG"/worktrees/*/; do [ -d "$e" ] || continue; [ -d "$XG/worktrees/$(basename "$e")" ] || k=$((k+1)); done
    if [ "$k" -gt 0 ]; then say "$lab: $k git worktree record(s) on the server are not in the copy and would be lost. Bring them to the laptop first with: bin/dev-container-move.sh fetch repos $n   and copy again"; fi
  fi
  return 0
}
land_git() {
  local s=$1 g=$2 o="" nw="$2/.git.provisioner-new"
  [ -d "$s/.git" ] && [ ! -L "$s/.git" ] || return 0
  rm -rf "$nw"
  rsync -rlptog --no-specials --no-devices --safe-links --chown="$OWNER:$OWNER" --chmod="$CM_DATA" "$s/.git/" "$nw/" || return 1
  chown "$OWNER:$OWNER" "$nw"; chmod 0750 "$nw"
  if [ -e "$g/.git" ] || [ -L "$g/.git" ]; then kept_make; o="$KEPT/$3-$stamp"; printf "%s %s\n" "$o" "$g" >>"$KEPT/cutoff"; mv -T "$g/.git" "$o" || { rm -rf "$nw"; return 1; }; fi
  mv -T "$nw" "$g/.git" || { [ -z "$o" ] || mv -T "$o" "$g/.git"; return 1; }
  SW+=("$g" "$o")
  [ -z "$o" ] || OLD+=("$o")
}
repos_land() {
  local sw w dw
  : >"$tmp/gone.lst"
  if [ -d "$d/.git" ] && [ ! -L "$d/.git" ]; then
    asu "$ou" "$og" "${GQ[@]}" --git-dir="$d/.git" --work-tree="$d" ls-files -z </dev/null 2>/dev/null | LC_ALL=C sort -z >"$tmp/old.lst" || true
    asu "$su" "$sg" "${GQ[@]}" --git-dir="$st/repos/.git" ls-files -z </dev/null 2>/dev/null | LC_ALL=C sort -z >"$tmp/new.lst" || true
    if [ -s "$tmp/new.lst" ]; then LC_ALL=C comm -z -23 "$tmp/old.lst" "$tmp/new.lst" >"$tmp/gone.lst" || true; fi
  fi
  land_git "$st/repos" "$d" git.old || { echo "devcopy: the new repository could not be put in place; the previous one is back and nothing was lost" >&2; exit 10; }
  for sw in "$st/repos/.claude/worktrees"/*/; do
    [ -d "${sw}.git" ] && [ ! -L "${sw}.git" ] || continue
    w=$(basename "$sw"); dw="$d/.claude/worktrees/$w"
    if [ -L "$d/.claude" ] || [ -L "$d/.claude/worktrees" ] || [ -L "$dw" ]; then echo "devcopy: a link where the worktrees go; refusing" >&2; exit 4; fi
    mkdir -p "$dw"
    land_git "${sw%/}" "$dw" "wt-$w-git.old" || { echo "devcopy: the repository of worktree $w could not be put in place; the previous one is back and nothing was lost" >&2; exit 10; }
  done
  rsync -rlptog --no-specials --no-devices --safe-links --exclude=/.git/ "--exclude=/.claude/worktrees/*/.git/" --chown="$OWNER:$OWNER" --chmod="$CM_DATA" "$st/repos/" "$d/"
  SW=(); ASIDE_P=""; rm -f "$KEPT/cutoff"
  ( cd "$st/repos" && find . \( -path ./.git -o -path ./.materialized -o -path ./.claude \) -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 -r sha256sum ) | sed "s/^\([0-9a-f]*\)  \.\//\1 /" >"$tmp/landed.list"
  asu "$su" "$sg" "${GQ[@]}" --git-dir="$st/repos/.git" ls-files -s </dev/null >"$tmp/landed.index" 2>/dev/null || : >"$tmp/landed.index"
  for w in landed.list landed.index; do
    rm -f "$root/hostconf/$n/.$w.new"
    cp "$tmp/$w" "$root/hostconf/$n/.$w.new"; chown "$OWNER:$OWNER" "$root/hostconf/$n/.$w.new"; chmod 0600 "$root/hostconf/$n/.$w.new"; mv -T "$root/hostconf/$n/.$w.new" "$root/hostconf/$n/$w"
  done
  if [ -s "$tmp/gone.lst" ]; then asu "$ou" "$og" sh -c "cd \"\$1\" && xargs -0 -r rm -f --" sh "$d" <"$tmp/gone.lst"; fi
}
data_check() {
  local k a b nd nn
  for k in memory conversations logins; do
    rsync -rnc --safe-links --out-format="%i %n" "$st/$k/" "$root/$k/$n/" 2>/dev/null | sed -n "s/^>f[^+][^ ]* //p" | LC_ALL=C sort >"$tmp/a.$k" || true
    rsync -rnc --update --safe-links --out-format="%i %n" "$st/$k/" "$root/$k/$n/" 2>/dev/null | sed -n "s/^>f[^+][^ ]* //p" | LC_ALL=C sort >"$tmp/b.$k" || true
    nn=$(LC_ALL=C comm -23 "$tmp/a.$k" "$tmp/b.$k" | grep -c . || true)
    if [ "$nn" -gt 0 ]; then say "$k: $nn file(s) on the server differ from the laptop and are NEWER (what the server session wrote since the first copy). Bring them to the laptop first with: bin/dev-container-move.sh fetch $k $n   or copy again with --keep-old-and-replace; the overwritten files are kept in a dated folder either way"; fi
  done
}
data_land() {
  local bk="$KEPT/$k.overwritten-$stamp" cnt
  kept_make
  rsync -rlptog --no-specials --no-devices --safe-links --checksum --backup "--backup-dir=$bk" --chown="$OWNER:$OWNER" --chmod="$cm" "$st/$k/" "$d/"
  if [ -d "$bk" ]; then
    chown -R root:root "$bk"; chmod -R u+rwX,go-rwx "$bk"
    cnt=$(find "$bk" -type f | grep -c . || true)
    echo "devcopy: $cnt file(s) of $k that differed on the server were overwritten; the old versions are kept in $bk (remove it with: sudo rm -rf $bk)" >&2
  fi
}
run_checks() {
  local o sw w dw gi
  refuse=0
  if [ -f "$KEPT/cutoff" ]; then
    while read -r o g; do
      if [ ! -e "$g/.git" ] && [ -d "$o" ]; then say_hard "a previous copy was cut off between its two renames: the git folder of $g is missing and the old one is kept as $o. Put it back first with: sudo mv -T $o $g/.git   and copy again"; fi
    done <"$KEPT/cutoff"
  fi
  if [ ! -e "$rd/.git" ] && [ -n "$(find "$rd" -mindepth 1 -maxdepth 1 ! -name ".git.provisioner-*" 2>/dev/null | sed -n 1p)" ]; then
    for o in "$rd"/.git.provisioner-old-*; do
      [ -d "$o" ] || continue
      say_hard "the checkout has no .git here and a previous one was set aside by a copy that was cut off: $o. Put it back first with: sudo mv -T $o $rd/.git   and copy again"
      break
    done
  fi
  repo_check "$rd" "$rd/.git" "$st/repos" "$st/repos/.git" "the checkout" 1
  for sw in "$st/repos/.claude/worktrees"/*/; do
    [ -d "$sw" ] || continue
    w=$(basename "$sw"); dw="$rd/.claude/worktrees/$w"
    if [ -d "$dw" ] && [ ! -L "$dw" ]; then
      if [ -d "$dw/.git" ] && [ ! -L "$dw/.git" ]; then repo_check "$dw" "$dw/.git" "${sw%/}" "${sw}.git" "worktree $w" 0
      elif [ -f "$dw/.git" ]; then gi=$(sed -n "s/^gitdir: *//p" "$dw/.git" | sed -n 1p); gi=${gi##*/}; repo_check "$dw" "$rd/.git/worktrees/$gi" "${sw%/}" "$st/repos/.git/worktrees/$gi" "worktree $w" 0; fi
    fi
  done
  data_check
}
refused_exit() {
  if [ "$hard" != 0 ] || { [ "$refuse" != 0 ] && [ "$FORCE" != 1 ]; }; then echo "devcopy: nothing on the server was changed; the container was only paused or stopped for a moment" >&2; exit 9; fi
}
aside_all() {
  local o="$KEPT/checkout.old-$stamp" new avail size
  new=$(du -sk "$st/repos" | cut -f1); avail=$(df -Pk "$root/repos" | sed -n 2p | tr -s " " | cut -d" " -f4)
  if [ "$avail" -le $((new + new / 10 + 1024)) ]; then echo "devcopy: not enough room on the server for the new copy ($new KiB needed, $avail KiB free); nothing was changed" >&2; exit 11; fi
  kept_make
  mv -T "$rd" "$o"; ASIDE_P="$o"; mkdir "$rd"; chown "$OWNER:$OWNER" "$rd"; chmod 0750 "$rd"
  size=$(du -sh "$o" | cut -f1)
  ASIDE="$o ($size)"
}
say_old() { local o; [ -z "$ASIDE" ] || echo "devcopy: the WHOLE previous checkout (tree, .git, worktrees, .materialized) was kept as $ASIDE, in the place only root reads. Once you have checked that nothing in it is missing, remove it with: sudo rm -rf ${ASIDE%% *}" >&2; for o in ${OLD[@]+"${OLD[@]}"}; do echo "devcopy: the repository that was on the server before was KEPT as $o (nothing was deleted). Once you have checked that nothing in it is missing, remove it with: sudo rm -rf $o" >&2; done; }
tmp=$(mktemp -d)
rd="$root/repos/$n"
if [ "$(docker inspect -f "{{.State.Running}}" "$cn" 2>/dev/null)" = true ]; then docker pause "$cn" >/dev/null && pz=1; fi
run_checks
refused_exit
if [ "$refuse" != 0 ]; then
  new=$(du -sk "$st/repos" | cut -f1); avail=$(df -Pk "$root/repos" | sed -n 2p | tr -s " " | cut -d" " -f4)
  if [ "$avail" -le $((new + new / 10 + 1024)) ]; then echo "devcopy: not enough room on the server for the new copy ($new KiB needed, $avail KiB free); nothing was changed" >&2; exit 11; fi
fi
if [ "$pz" = 1 ]; then docker unpause "$cn" >/dev/null; pz=0; fi
[ -z "$cn" ] || docker stop "$cn" >/dev/null
run_checks
refused_exit
if [ "$refuse" != 0 ]; then aside_all; fi'

APPLY_SCRIPT="${GUARD}${FIND_CN}
st=\$3; sc=\$4; cfg=\$5
case \"\$st\" in *..*) echo \"devcopy: bad staging path\" >&2; exit 4;; /?*/.provisioner-devcopy/?*) ;; *) echo \"devcopy: bad staging path\" >&2; exit 4;; esac
[ -x \"\$sc\" ] && [ -r \"\$cfg\" ] || { echo \"devcopy: the server's program or its settings file is missing\" >&2; exit 6; }
h=\$(python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[\"user_home\"])' \"\$cfg\")
case \"\$h\" in *..*|/|/root|/root/*) echo \"devcopy: the server account's home is not usable\" >&2; exit 4;; /?*) ;; *) echo \"devcopy: the server account's home is not usable\" >&2; exit 4;; esac
${HR_CHECK}
hd=\"\$root/hostconf/\$n\"; hc=\"\$hd/conf\"
if [ -L \"\$hd\" ] || [ -L \"\$hc\" ] || [ -L \"\$hd/gitconfig\" ] || [ -L \"\$hc/refused-tunnels\" ]; then echo \"devcopy: a link where the host settings go; refusing\" >&2; exit 4; fi
was=\$(docker inspect -f '{{.State.Running}}' \"\$cn\" 2>/dev/null) || was=false
${CHECK_SCRIPT}
[ -d \"\$hr\" ] || mkdir \"\$hr\"; chown root:root \"\$hr\"; chmod 0711 \"\$hr\"
${HR_CHECK}
for x in \"\$hd\" \"\$hc\"; do [ -d \"\$x\" ] || mkdir \"\$x\"; chown \"\$OWNER:\$OWNER\" \"\$x\"; chmod 0700 \"\$x\"; done
rm -f \"\$hc\"/.refused.* \"\$hd\"/.gitconfig.*
rt=\$(mktemp \"\$hc/.refused.XXXXXX\")
if [ -L \"\$root/repos/\$n/.materialized\" ] || [ -L \"\$root/repos/\$n/.materialized/devcontainer-wg\" ] || [ -L \"\$root/repos/\$n/.materialized/devcontainer-wg.parked\" ] || [ -L \"\$root/repos/\$n/.materialized/devcontainer-wg.refused\" ]; then echo \"devcopy: a link where the tunnel profiles are kept; refusing\" >&2; exit 4; fi
sm=\"\$st/repos/.materialized\"; m0=\"\$root/repos/\$n/.materialized\"
for d in devcontainer-wg devcontainer-wg.parked devcontainer-wg.refused; do
  if [ -d \"\$m0/\$d\" ] && [ ! -L \"\$m0/\$d\" ]; then
    mkdir -p \"\$sm/\$d\"
    for t in \"\$m0/\$d\"/*.conf; do [ -f \"\$t\" ] && [ ! -L \"\$t\" ] && cp -pn \"\$t\" \"\$sm/\$d/\" || true; done
  fi
done
for d in devcontainer-wg.refused devcontainer-wg devcontainer-wg.parked; do
  for t in \"\$sm/\$d\"/*.conf; do
    [ -f \"\$t\" ] || continue
    b=\$(basename \"\$t\" .conf)
    { ip -o -4 addr show scope global; ip -o -6 addr show scope global; } 2>/dev/null | python3 -I -c \"\$6\" \"\$t\" && r=0 || r=\$?
    [ \"\$r\" != 4 ] || continue
    grep -qxF -- \"\$b\" \"\$rt\" || printf '%s\\n' \"\$b\" >> \"\$rt\"
    if [ \"\$d\" != devcontainer-wg.refused ]; then mkdir -p \"\$sm/devcontainer-wg.refused\"; mv -f \"\$t\" \"\$sm/devcontainer-wg.refused/\"; fi
    if [ \"\$r\" = 0 ]; then echo \"devcopy: tunnel \$b REFUSED: it is this machine's own estate's tunnel (it routes networks this machine sits in) and would take over those networks; it is kept in devcontainer-wg.refused and never brought up here\" >&2
    else echo \"devcopy: tunnel \$b REFUSED: it could not be checked against this machine's own addresses; it is kept in devcontainer-wg.refused\" >&2; fi
  done
done
if [ -d \"\$sm/devcontainer-wg\" ]; then
  mkdir -p \"\$sm/devcontainer-wg.parked\"; mv -f \"\$sm/devcontainer-wg\"/*.conf \"\$sm/devcontainer-wg.parked/\" 2>/dev/null || true; rm -rf \"\$sm/devcontainer-wg\"
fi
if [ -d \"\$sm/devcontainer-wg.parked\" ]; then echo \"devcopy: tunnel profiles PARKED: this container starts with no estate tunnel (the laptop's container holds the same keys)\" >&2; fi
for k in repos memory conversations logins; do
  d=\"\$root/\$k/\$n\"
  if [ \"\$k\" = logins ]; then mode=0700; cm=\"\$CM_LOGINS\"; else mode=0750; cm=\"\$CM_DATA\"; fi
  if [ \"\$k\" = repos ]; then repos_land; else data_land; fi
  chown \"\$OWNER:\$OWNER\" \"\$d\"; chmod \"\$mode\" \"\$d\"
done
if [ -d \"\$st/hostconf\" ]; then
  rsync -rlptog --no-specials --no-devices --safe-links --chown=\"\$OWNER:\$OWNER\" --chmod=\"\$CM_LOGINS\" \"\$st/hostconf/\" \"\$hc/\"
  chown \"\$OWNER:\$OWNER\" \"\$hc\"; chmod 0700 \"\$hc\"
fi
if [ -f \"\$st/gitconfig\" ]; then
  g=\$(mktemp \"\$hd/.gitconfig.XXXXXX\"); cat \"\$st/gitconfig\" > \"\$g\"; chown \"\$OWNER:\$OWNER\" \"\$g\"; chmod 0600 \"\$g\"; mv -T \"\$g\" \"\$hd/gitconfig\"; echo \"devcopy: .gitconfig written for this container\" >&2
fi
if [ -e \"\$h/.config/prometheus-devcontainer\" ] || [ -e \"\$h/.gitconfig\" ]; then
  echo \"devcopy: NOTE: an older copy left keys in the server account's home (\$h/.config/prometheus-devcontainer, \$h/.gitconfig), readable by every container under that account. No container mounts them now (a session an older copy started has no keys at its next start until this copy has run: do not restart it with the new program before); delete them by hand once nothing else needs them\" >&2
fi
m=\"\$root/repos/\$n/.materialized\"
if [ -d \"\$m\" ] && [ ! -L \"\$m\" ]; then
  find \"\$m\" -type d -exec chmod 0700 {} +
  find \"\$m\" -type f -exec chmod 0600 {} +
fi
for d in devcontainer-wg devcontainer-wg.parked devcontainer-wg.refused; do
  if [ -L \"\$m0/\$d\" ]; then echo \"devcopy: a link where the tunnel profiles are kept; refusing\" >&2; exit 4; fi
  [ -d \"\$m0/\$d\" ] || continue
  for t in \"\$m0/\$d\"/*.conf; do [ -e \"\$t\" ] || [ -L \"\$t\" ] || continue; [ -e \"\$sm/\$d/\$(basename \"\$t\")\" ] || rm -f \"\$t\"; done
  rmdir \"\$m0/\$d\" 2>/dev/null || true
done
chown \"\$OWNER:\$OWNER\" \"\$rt\"; chmod 0600 \"\$rt\"; mv -T \"\$rt\" \"\$hc/refused-tunnels\"; rt=\"\"
bad=\$( { for t in \"\$hd\" \"\$m\"; do [ ! -d \"\$t\" ] || find \"\$t\" \\( \\( -type d ! -perm 0700 \\) -o \\( -type f ! -perm 0600 \\) -o ! -user \"\$OWNER\" \\) -printf '%m %u %p\\n'; done; wt=\"\$root/repos/\$n/.claude/worktrees\"; [ ! -d \"\$wt\" ] || find \"\$wt\" ! -user \"\$OWNER\" -printf '%m %u %p\\n'; } | head -5)
if [ -n \"\$bad\" ]; then echo \"devcopy: refusing to start: these are not owner-only (mode owner path):\" >&2; echo \"\$bad\" >&2; say_old; exit 8; fi
say_old
rm -rf \"\$st\"
runuser -u \"\$OWNER\" -- \"\$sc\" --config \"\$cfg\" up --force \"\$n\" || { back; if [ \"\$was\" = true ] && [ \"\$(docker inspect -f '{{.State.Running}}' \"\$cn\" 2>/dev/null)\" = true ]; then echo \"devcopy: the server's up for \$n failed; code-\$n is running again with its OLD mounts\" >&2; else echo \"devcopy: the server's up for \$n failed and code-\$n is NOT running (the up may have removed it); the copied data is in place: run \$sc --config \$cfg up --force \$n as \$OWNER once the cause is fixed\" >&2; fi; exit 7; }
rm -rf \"\$tmp\"; trap - EXIT
echo \"devcopy: copied; container code-\$n recreated with the new mounts\" >&2"
STAGE_HOME="$(rsh "$TARGET" 'cd && pwd' | tail -n1)"
[[ "$STAGE_HOME" =~ ^/.+ ]] || die "the server did not give a home folder"
STAGE_ABS="${STAGE_HOME}/${STAGE_REMOTE}"
[[ "$STAGE_ABS" == */.provisioner-devcopy/* && "$STAGE_ABS" != *..* ]] || die "bad staging path"
APPLY_ENV="FORCE_REPLACE=${REPLACE}; ROOT_UID=${ROOT_UID_VAL}; OWNER=${REMOTE_OWNER}; CM_DATA=${CHMOD_DATA}; CM_LOGINS=${CHMOD_LOGINS}"
if remote_sudo "${APPLY_ENV}
${APPLY_SCRIPT}" "$NAME" "$REMOTE_ROOT" "$STAGE_ABS" "$SERVER_SCRIPT" "$SERVER_CFG" "$OWN_TUNNEL_PY"; then
  STAGED=0
else
  rc=$?
  case "$rc" in
    9) die "refused: what the server holds would be lost by this copy (the reasons are listed above); nothing on the server was changed and staging will be removed" ;;
    11) die "not enough room on the server for the copy; nothing on the server was changed and staging will be removed" ;;
    10) die "the new repository could not be put in place; the previous one was put back and nothing was lost; staging will be removed. Re-run the copy once the cause is fixed" ;;
    *) die "the final step failed; staging will be removed. Re-run the copy once the cause is fixed" ;;
  esac
fi
log "Copied; code-${NAME} was recreated by the server with the new mounts."
if [ -d "${SRC_materialized}/devcontainer-wg" ]; then
  log "Tunnels: parked on the server, because two containers with the same keys break both. Stop the laptop's container"
  log "  first; then, in the server's: cd /workspace/.materialized && mv devcontainer-wg.parked devcontainer-wg && sudo /usr/local/bin/wg-up.sh"
  log "  (the estate's OWN tunnel, if the copy found one, is in devcontainer-wg.refused and stays there: it is never brought up on this estate's own server)"
fi
log "Next: ssh to the server and run: sudo docker exec -it code-${NAME} bash   (then: claude) - see docs/handbook/DEV-CONTAINER-MOVE.md"
if [ "$SKIP_KEYS" -gt 0 ]; then
  log "NOT A FULL COPY: ${#SKIPPED[@]} link(s) were left out (listed above); ${SKIP_KEYS} of them sit in the logins, host settings, gh or .materialized, so a key or a login may be missing on the server. Make them real files on the laptop and copy again."
  exit 3
elif [ "${#SKIPPED[@]}" -gt 0 ]; then
  log "Note: ${#SKIPPED[@]} link(s) that point outside their folder were left out (listed above); the rest is complete."
fi
