#!/usr/bin/env bash

set -o pipefail

_et="$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/err-trap.sh"
[[ -r $_et ]] && . "$_et"; declare -F err_trap_install >/dev/null && err_trap_install; unset _et

NOTIFY_DIR="${PROVISIONER_NOTIFY_DIR:-/var/lib/provisioner/notify}"
JOURNAL="${NOTIFY_DIR}/events.log"
STATUS_OUT="${NOTIFY_DIR}/notify.status"
CONF_FILE="${PROVISIONER_NOTIFY_CONF:-/etc/provisioner/notify.conf}"
_SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd)" || _SELF_DIR=""
NOTIFY_ETC_DIR="${PROVISIONER_NOTIFY_ETC_DIR:-/etc/provisioner}"

if [[ -n ${PROVISIONER_PUSHOVER_CONF:-} ]]; then
  CREDS_FILE="$PROVISIONER_PUSHOVER_CONF"
elif [[ -r "${NOTIFY_ETC_DIR}/pushover.conf" ]]; then
  CREDS_FILE="${NOTIFY_ETC_DIR}/pushover.conf"
elif [[ -r "${NOTIFY_ETC_DIR}/pushover.estate.conf" ]]; then
  CREDS_FILE="${NOTIFY_ETC_DIR}/pushover.estate.conf"
else
  CREDS_FILE="${NOTIFY_ETC_DIR}/pushover.conf"
fi

ROUTES_FILE=""
for _c in "${PROVISIONER_NOTIFY_ROUTES:-}" \
          "${NOTIFY_ETC_DIR}/notify-routes.tab" \
          "${NOTIFY_ETC_DIR}/notify-routes.estate.tab" \
          "${_SELF_DIR:+${_SELF_DIR}/notify-routes.default.tab}" \
          /usr/local/lib/provisioner/notify-routes.default.tab; do
  [[ -n $_c && -r $_c ]] && { ROUTES_FILE="$_c"; break; }
done
BUILTIN_ROUTES='*  no  normal  -'

NOTIFY_ENABLED=1
NOTIFY_API_URL="https://api.pushover.net/1/messages.json"
NOTIFY_CONNECT_TIMEOUT=5
NOTIFY_MAX_TIME=15
NOTIFY_RETRIES=2
NOTIFY_RETRY_DELAY=3
NOTIFY_ESTATE="${PROVISIONER_ESTATE:-}"
NOTIFY_EMERGENCY_RETRY=60
NOTIFY_EMERGENCY_EXPIRE=3600
NOTIFY_PHONE=on

_ts() { date -u +%Y-%m-%dT%H:%M:%SZ; }
_log() { printf '[notify] %s %s\n' "$(_ts)" "$*" >&2; }

_num() {
  local v="$1" def="$2" lo="$3" hi="$4"
  [[ $v =~ ^[0-9]+$ ]] || { printf '%s' "$def"; return 0; }
  (( v < lo )) && { printf '%s' "$lo"; return 0; }
  (( v > hi )) && { printf '%s' "$hi"; return 0; }
  printf '%s' "$v"
}

_read_kv() {
  local f="$1" key="$2" line v
  [[ -r $f ]] || return 1
  while IFS= read -r line || [[ -n $line ]]; do
    line="${line%$'\r'}"
    line="${line#$'\xEF\xBB\xBF'}"
    [[ $line =~ ^[[:space:]]*# ]] && continue
    [[ $line =~ ^[[:space:]]*${key}[[:space:]]*[=:][[:space:]]*(.*)$ ]] || continue
    v="${BASH_REMATCH[1]}"
    v="${v%"${v##*[![:space:]]}"}"
    v="${v#\"}"; v="${v%\"}"; v="${v#\'}"; v="${v%\'}"
    printf '%s' "$v"; return 0
  done < "$f"
  return 1
}

if [[ -r $CONF_FILE ]]; then
  for _k in NOTIFY_ENABLED NOTIFY_API_URL NOTIFY_CONNECT_TIMEOUT NOTIFY_MAX_TIME \
            NOTIFY_RETRIES NOTIFY_RETRY_DELAY NOTIFY_ESTATE \
            NOTIFY_EMERGENCY_RETRY NOTIFY_EMERGENCY_EXPIRE NOTIFY_PHONE; do
    _v="$(_read_kv "$CONF_FILE" "$_k")" && [[ -n $_v ]] && printf -v "$_k" '%s' "$_v"
  done
fi
NOTIFY_ENABLED="${PROVISIONER_NOTIFY_ENABLED:-$NOTIFY_ENABLED}"
NOTIFY_ESTATE="${PROVISIONER_ESTATE:-$NOTIFY_ESTATE}"
NOTIFY_API_URL="${PROVISIONER_NOTIFY_API_URL:-$NOTIFY_API_URL}"
NOTIFY_SCOPE="${PROVISIONER_NOTIFY_SCOPE:-default}"

NOTIFY_CONNECT_TIMEOUT="$(_num "$NOTIFY_CONNECT_TIMEOUT" 5 1 30)"
NOTIFY_MAX_TIME="$(_num "$NOTIFY_MAX_TIME" 15 2 60)"
NOTIFY_RETRIES="$(_num "$NOTIFY_RETRIES" 2 0 5)"
NOTIFY_RETRY_DELAY="$(_num "$NOTIFY_RETRY_DELAY" 3 0 30)"
NOTIFY_EMERGENCY_RETRY="$(_num "$NOTIFY_EMERGENCY_RETRY" 60 30 600)"
NOTIFY_EMERGENCY_EXPIRE="$(_num "$NOTIFY_EMERGENCY_EXPIRE" 3600 60 10800)"

_scrub() {
  local _s
  _s="$(printf '%s' "$*" \
    | tr '\n\r\t\000' '    ' \
    | sed -E \
        -e 's/-----BEGIN[^-]*PRIVATE KEY-----.*-----END[^-]*PRIVATE KEY-----/[redacted-key]/g' \
        -e 's/([0-9]{1,3}\.){3}[0-9]{1,3}(\/[0-9]{1,2})?/[redacted-addr]/g' \
        -e 's/([0-9a-fA-F]{2}[:-]){5}[0-9a-fA-F]{2}/[redacted-mac]/g' \
        -e 's/\b[0-9a-fA-F]{4}\.[0-9a-fA-F]{4}\.[0-9a-fA-F]{4}\b/[redacted-mac]/g' \
        -e 's/[0-9a-fA-F:]*::[0-9a-fA-F:]*/[redacted-addr6]/g' \
        -e 's/\b([0-9a-fA-F]{1,4}:){3,7}[0-9a-fA-F]{1,4}\b/[redacted-addr6]/g' \
        -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}/[redacted-host]/g' \
        -e 's/[A-Za-z0-9._%+-]+@[A-Za-z0-9-]+/[redacted-host]/g' \
        -e 's/(token|password|passphrase|secret|user_key|api_key)[[:space:]]*[=:][[:space:]]*[^[:space:]]+/\1=[redacted]/gI')"
  printf '%s' "${_s:0:900}"
}

_resolve_route() {
  local event="$1" glob send prio once line
  R_SEND=0; R_PRIO="normal"; R_ONCE=0; R_GLOB="(builtin default)"
  local table
  if [[ -n $ROUTES_FILE && -r $ROUTES_FILE ]]; then table="$(cat "$ROUTES_FILE" 2>/dev/null)"
  else table="$BUILTIN_ROUTES"; fi
  local _reset_glob=0
  [[ $- == *f* ]] || { set -f; _reset_glob=1; }
  while IFS= read -r line; do
    line="${line//$'\r'/}"
    line="${line#$'\xEF\xBB\xBF'}"
    line="${line%%#*}"
    [[ -z ${line//[[:space:]]/} ]] && continue
    set -- $line
    glob="${1:-}"; send="${2:-no}"; prio="${3:-normal}"; once="${4:--}"
    [[ -n $glob ]] || continue
    if [[ $event == $glob ]]; then
      R_GLOB="$glob"
      case "${send,,}" in yes|true|1|on) R_SEND=1 ;; *) R_SEND=0 ;; esac
      case "${prio,,}" in low|normal|high|emergency) R_PRIO="${prio,,}" ;; *) R_PRIO="normal" ;; esac
      case "${once,,}" in once|yes|true|1) R_ONCE=1 ;; *) R_ONCE=0 ;; esac
      break
    fi
  done <<< "$table"
  (( _reset_glob == 1 )) && set +f
  return 0
}

_prio_num() {
  case "$1" in low) printf '%s' -1 ;; high) printf '%s' 1 ;; emergency) printf '%s' 2 ;; *) printf '%s' 0 ;; esac
}

_journal() {
  local line
  line="$(_ts) $*"
  if install -d -m 0700 "$NOTIFY_DIR" 2>/dev/null; then
    printf '%s\n' "$line" >> "$JOURNAL" 2>/dev/null || _log "could not append to ${JOURNAL} (record kept in this log only)"
    chmod 0600 "$JOURNAL" 2>/dev/null || true
    printf '%s\n' "$line" > "$STATUS_OUT" 2>/dev/null || true
    chmod 0600 "$STATUS_OUT" 2>/dev/null || true
  else
    _log "could not create ${NOTIFY_DIR} (record kept in this log only)"
  fi
  _log "$*"
}

NOTIFY_LOG="${PROVISIONER_NOTIFY_LOG:-/var/log/provisioner/notify.log}"
_send_log() {
  [[ -n $NOTIFY_LOG ]] || return 0
  {
    local _src _ld
    _e() { local v="${1//\\/\\\\}"; printf '%s' "${v//\"/\\\"}"; }
    _src="$(cat "/proc/${PPID}/comm" 2>/dev/null)"
    _ld="$(dirname "$NOTIFY_LOG")"
    [[ -d $_ld ]] || install -d -m 0750 "$_ld"
    [[ -e $NOTIFY_LOG ]] || install -m 0640 /dev/null "$NOTIFY_LOG"
    printf 'ts=%s host=%s source="%s" event=%s title="%s" prio=%s outcome=%s reason=%s http=%s attempts=%s message="%s"\n' \
      "$(date +%Y-%m-%dT%H:%M:%S%z)" "$(hostname -s 2>/dev/null || echo unknown)" \
      "$(_e "$(printf '%s' "${PROVISIONER_NOTIFY_SOURCE:-${_src:-unknown}}" | tr '\n\r' '  ')")" "${EVENT_KEY:-$EVENT}" \
      "$(_e "$(printf '%s' "${NOTIFY_ESTATE:-provisioner}" | tr '\n\r' '  ')")" "${R_PRIO:-normal}" \
      "$1" "${2:--}" "${3:--}" "${4:--}" "$(_e "${SAFE_DETAIL:-${EVENT}}")" >> "$NOTIFY_LOG"
  } 2>/dev/null || true
  return 0
}

EVENT="${1:-}"
if [[ -z $EVENT ]]; then
  printf 'usage: %s <event.name> [detail …]\n' "$(basename "$0")" >&2
  exit 2
fi
shift
DETAIL="$*"

STATUS_SRC=""
if [[ -n $DETAIL && -f $DETAIL && -r $DETAIL ]]; then
  STATUS_SRC="$DETAIL"; DETAIL=""
  case "$EVENT" in
    host.upgrade.started|host.upgrade.done|host.upgrade.failed)
      _u_from="$(_read_kv "$STATUS_SRC" from)"        || _u_from=""
      [[ -n $_u_from ]] || _u_from="$(_read_kv "$STATUS_SRC" pve_major)" || _u_from=""
      _u_to="$(_read_kv "$STATUS_SRC" to)"            || _u_to=""
      [[ -n $_u_to   ]] || _u_to="$(_read_kv "$STATUS_SRC" target_major)" || _u_to=""
      _u_phase="$(_read_kv "$STATUS_SRC" failed_at)"  || _u_phase=""
      [[ -n $_u_phase ]] || _u_phase="$(_read_kv "$STATUS_SRC" phase)" || _u_phase=""
      _u_err="$(_read_kv "$STATUS_SRC" error)"        || _u_err=""
      [[ -n $_u_err ]] || _u_err="$(_read_kv "$STATUS_SRC" result)" || _u_err=""
      [[ $_u_phase == failed ]] && _u_phase=""
      _u_err="${_u_err#failed:}"
      case "$EVENT" in
        host.upgrade.started)
          if [[ -n $_u_from && -n $_u_to ]]; then DETAIL="Upgrading Proxmox ${_u_from} → ${_u_to}."
          elif [[ -n $_u_to ]];               then DETAIL="Upgrading Proxmox to ${_u_to}."
          else                                     DETAIL="Upgrading Proxmox."; fi
          DETAIL="${DETAIL} The box will reboot a few times."
          ;;
        host.upgrade.done)
          if [[ -n $_u_to ]];      then DETAIL="Proxmox upgrade finished — now on ${_u_to}."
          elif [[ -n $_u_from ]];  then DETAIL="Proxmox upgrade finished — now on ${_u_from}."
          else                          DETAIL="Proxmox upgrade finished."; fi
          ;;
        host.upgrade.failed)
          if [[ -n $_u_phase && -n $_u_err ]]; then DETAIL="Proxmox upgrade failed during ${_u_phase}: ${_u_err}."
          elif [[ -n $_u_phase ]];             then DETAIL="Proxmox upgrade failed during ${_u_phase}."
          elif [[ -n $_u_err ]];               then DETAIL="Proxmox upgrade failed: ${_u_err}."
          else                                      DETAIL="Proxmox upgrade failed."; fi
          DETAIL="${DETAIL} Needs you."
          ;;
      esac
      ;;
    *)
      for _k in phase result from to pve_major target_major error note; do
        _v="$(_read_kv "$STATUS_SRC" "$_k")" && [[ -n $_v ]] && DETAIL="${DETAIL:+${DETAIL} }${_k}=${_v}"
      done
      ;;
  esac
fi

_resolve_route "$EVENT"
case "${NOTIFY_PHONE,,}" in on|yes|true|1) ;; *) R_SEND=0 ;; esac
SAFE_DETAIL="$(_scrub "$DETAIL")"
EVENT_KEY="$(printf '%s' "$EVENT" | tr -c 'A-Za-z0-9._-' '_')"
SCOPE_KEY="$(printf '%s' "$NOTIFY_SCOPE" | tr -c 'A-Za-z0-9._-' '_')"
_nosend_tag=""
[[ ${PROVISIONER_NOTIFY_NO_SEND:-0} == 1 ]] && _nosend_tag=" nosend=1"
_base="event=${EVENT} glob=${R_GLOB} estate=${NOTIFY_ESTATE:-unset}${_nosend_tag}${SAFE_DETAIL:+ detail=\"${SAFE_DETAIL}\"}"

_quiet_on() {
  local qf="${NOTIFY_DIR}/quiet" exp="" lab="" now
  [[ -r $qf ]] || return 1
  read -r exp lab < "$qf" 2>/dev/null || true
  [[ $exp =~ ^[0-9]{1,12}$ ]] || return 1
  printf -v now '%(%s)T' -1
  case "$lab" in
    hand*)           (( exp > now + 14400 )) && return 1 ;;
    decommission-*)  (( exp > now + 43200 )) && return 1 ;;
    *) return 1 ;;
  esac
  (( exp > now ))
}
if [[ $EVENT != decommission.verdict.* ]] && _quiet_on; then
  _journal "route=quiet ${_base}"
  exit 0
fi

if (( R_SEND == 0 )); then
  _journal "route=log-only ${_base}"
  exit 0
fi
if [[ ${NOTIFY_ENABLED} == 0 ]]; then
  _journal "route=disabled ${_base}"
  exit 0
fi

if [[ ${PROVISIONER_NOTIFY_NO_SEND:-0} == 1 ]]; then
  _send_log skipped record-only
  _journal "route=pushover result=record-only prio=${R_PRIO} ${_base} — caller asked for record-only (shutdown in progress); nothing sent"
  exit 0
fi

LATCH_DIR="${NOTIFY_DIR}/once/${SCOPE_KEY}"
LATCH="${LATCH_DIR}/${EVENT_KEY}"
if (( R_ONCE == 1 )) && [[ -e $LATCH ]]; then
  _journal "route=pushover result=suppressed-duplicate scope=${SCOPE_KEY} prio=${R_PRIO} ${_base}"
  exit 0
fi

PUSH_TOKEN=""; PUSH_USER=""
if [[ -r $CREDS_FILE ]]; then
  PUSH_TOKEN="$(_read_kv "$CREDS_FILE" PUSHOVER_TOKEN)" || PUSH_TOKEN=""
  PUSH_USER="$(_read_kv "$CREDS_FILE" PUSHOVER_USER)" || PUSH_USER=""
fi
if [[ ! $PUSH_TOKEN =~ ^[A-Za-z0-9]{20,40}$ || ! $PUSH_USER =~ ^[A-Za-z0-9]{20,40}$ ]]; then
  if [[ -r $CREDS_FILE ]]; then
    _send_log skipped unconfigured-malformed
    _journal "route=pushover result=unconfigured-malformed prio=${R_PRIO} ${_base} — ${CREDS_FILE} present but does not carry a well-formed PUSHOVER_TOKEN/PUSHOVER_USER pair"
  else
    _send_log skipped unconfigured
    _journal "route=pushover result=unconfigured prio=${R_PRIO} ${_base} — no ${CREDS_FILE} on this node (log-only; stage it to enable pushes)"
  fi
  exit 0
fi
if ! command -v curl >/dev/null 2>&1; then
  _send_log skipped no-curl
  _journal "route=pushover result=no-curl prio=${R_PRIO} ${_base} — curl absent on this node; record kept, nothing sent"
  exit 0
fi

umask 077
CFG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/provisioner-notify.XXXXXX" 2>/dev/null)" || CFG_DIR=""
if [[ -z $CFG_DIR ]]; then
  _send_log failed no-tmpdir
  _journal "route=pushover result=no-tmpdir prio=${R_PRIO} ${_base} — could not create a private temp dir; record kept, nothing sent"
  exit 0
fi
_cleanup() { [[ -n ${CFG_DIR:-} && -d $CFG_DIR ]] && rm -rf "$CFG_DIR" 2>/dev/null; return 0; }
_on_signal() {
  _send_log failed aborted-signal
  _journal "route=pushover result=aborted-signal prio=${R_PRIO} ${_base} — interrupted by a signal mid-send; nothing further attempted"
  _cleanup
  exit 0
}
trap _cleanup EXIT
trap _on_signal INT TERM HUP
CFG="${CFG_DIR}/curl.cfg"

_cfgesc() { local s="$1"; s="${s//\\/\\\\}"; s="${s//\"/\\\"}"; printf '%s' "$s"; }
TITLE="${NOTIFY_ESTATE:-provisioner}"
BODY="${SAFE_DETAIL:-${EVENT}}"
{
  printf 'url = "%s"\n'                 "$(_cfgesc "$NOTIFY_API_URL")"
  printf 'data-urlencode = "token=%s"\n' "$(_cfgesc "$PUSH_TOKEN")"
  printf 'data-urlencode = "user=%s"\n'  "$(_cfgesc "$PUSH_USER")"
  printf 'data-urlencode = "title=%s"\n' "$(_cfgesc "$TITLE")"
  printf 'data-urlencode = "message=%s"\n' "$(_cfgesc "$BODY")"
  printf 'data = "priority=%s"\n'       "$(_prio_num "$R_PRIO")"
  if [[ $R_PRIO == emergency ]]; then
    printf 'data = "retry=%s"\n'  "$NOTIFY_EMERGENCY_RETRY"
    printf 'data = "expire=%s"\n' "$NOTIFY_EMERGENCY_EXPIRE"
  fi
  printf 'connect-timeout = %s\n' "$NOTIFY_CONNECT_TIMEOUT"
  printf 'max-time = %s\n'        "$NOTIFY_MAX_TIME"
  printf 'silent\nshow-error\noutput = /dev/null\nwrite-out = "%%{http_code}"\n'
} > "$CFG" 2>/dev/null || {
  _send_log failed cfg-write-failed
  _journal "route=pushover result=cfg-write-failed prio=${R_PRIO} ${_base}"
  exit 0
}
chmod 0600 "$CFG" 2>/dev/null || true
PUSH_TOKEN=""; PUSH_USER=""

attempt=1; total=$(( 1 + NOTIFY_RETRIES )); result="unknown"; code=""
while (( attempt <= total )); do
  if command -v timeout >/dev/null 2>&1; then
    code="$(timeout -k 2 "$(( NOTIFY_MAX_TIME + 5 ))" curl --config "$CFG" 2>/dev/null)"; rc=$?
  else
    code="$(curl --config "$CFG" 2>/dev/null)"; rc=$?
  fi
  code="${code//[^0-9]/}"
  if (( rc == 0 )) && [[ $code =~ ^2[0-9][0-9]$ ]]; then
    result="ok"; break
  elif (( rc == 0 )) && [[ $code =~ ^4[0-9][0-9]$ ]]; then
    result="http-${code}"
    _log "pushover rejected the request (HTTP ${code}) — not retrying (a 4xx cannot succeed on a retry)"
    break
  elif (( rc == 0 )); then
    result="http-${code:-000}"
  elif (( rc == 28 || rc == 124 || rc == 137 )); then
    result="timeout"
  elif (( rc == 6 || rc == 7 )); then
    result="unreachable"
  else
    result="curl-rc-${rc}"
  fi
  if (( attempt >= total )); then break; fi
  _log "send attempt ${attempt}/${total} failed (${result}) — retrying in ${NOTIFY_RETRY_DELAY}s"
  sleep "$NOTIFY_RETRY_DELAY"
  attempt=$(( attempt + 1 ))
done

if (( R_ONCE == 1 )); then
  install -d -m 0700 "$LATCH_DIR" 2>/dev/null && : > "$LATCH" 2>/dev/null || true
fi
if [[ $result == ok ]]; then _send_log ok ok "${code:-none}" "${attempt}/${total}"
else _send_log failed "$result" "${code:-none}" "${attempt}/${total}"; fi
_journal "route=pushover result=${result} http=${code:-none} attempts=${attempt}/${total} prio=${R_PRIO} scope=${SCOPE_KEY} ${_base}"
[[ $result == ok ]] || _log "NOTIFICATION NOT DELIVERED (${result}) — the record is in ${JOURNAL}; the lap is unaffected"
exit 0
