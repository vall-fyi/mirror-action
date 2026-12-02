#!/usr/bin/env bash
# vAll Mirror Action (https://mirror.vall.fyi): keep a copy of this repo on another git host.
#   direct (default): clone every branch and tag from the source and push them to MIRROR_REMOTE from this runner, in
#                     backup mode (append-only; a force-moved ref's old tip is kept under refs/vall-backup/<UTC ts>/…)
#                     or mirror mode (the destination matches the source: force-pushes and deletes propagate).
#                     With VALL_KEY set, the result is reported to Mirror (POST /api/v1/reports).
#   vall:             ask Mirror to sync the repo (POST /api/v1/trigger with VALL_KEY, scope mirror:trigger).
# Runs as a GitHub Action, a Forgejo/Gitea Action and in GitLab CI (gitlab/mirror.gitlab-ci.yml). Needs bash, git, curl.
set -euo pipefail
shopt -s extglob

VIA="${MIRROR_VIA:-direct}"
VALL_URL="${VALL_URL:-https://mirror.vall.fyi}"; VALL_URL="${VALL_URL%/}"
REPO="${MIRROR_REPO:-${GITHUB_REPOSITORY:-${CI_PROJECT_PATH:-}}}"
RUN_URL="${CI_JOB_URL:-}"
[ -n "${GITHUB_RUN_ID:-}" ] && RUN_URL="${GITHUB_SERVER_URL:-https://github.com}/${GITHUB_REPOSITORY}/actions/runs/${GITHUB_RUN_ID}"
log() { printf '%s\n' "$*" >&2; }
die() { log "mirror: $*"; exit 1; }
json_str() { printf '%s' "$1" | head -c 1500 | tr '\n\r\t"\\' '     '; }

if [ "$VIA" = "vall" ]; then
  [ -n "${VALL_KEY:-}" ] || die "set vall-key (VALL_KEY): a Mirror token with Trigger access"
  [ -n "$REPO" ] || die "set repo (owner/name)"
  curl -fsS -X POST -H "Authorization: Bearer ${VALL_KEY}" -H "content-type: application/json" \
    --data "{\"repo\":\"$(json_str "$REPO")\"}" "${VALL_URL}/api/v1/trigger" >/dev/null || die "Mirror refused the trigger (is the repo connected and given a destination?)"
  log "mirror: sync of ${REPO} requested from ${VALL_URL}"
  exit 0
fi
[ "$VIA" = "direct" ] || die "via is direct or vall"

REMOTE="${MIRROR_REMOTE:?set remote (MIRROR_REMOTE): the destination repo URL}"
MODE="${MIRROR_MODE:-backup}"; [ "$MODE" = "backup" ] || [ "$MODE" = "mirror" ] || die "mode is backup or mirror"
SAFE_REMOTE="$(printf '%s' "$REMOTE" | sed -E 's#//[^/@]*@#//#')"
WORK="$(mktemp -d)"; trap 'rm -rf "$WORK"' EXIT
OUT="$WORK/out.log"; : > "$OUT"
CHANGED=0

report() { # result message
  [ -n "${VALL_KEY:-}" ] && [ -n "$REPO" ] || return 0
  curl -fsS -X POST -H "Authorization: Bearer ${VALL_KEY}" -H "content-type: application/json" "${VALL_URL}/api/v1/reports" --data \
    "{\"repo\":\"$(json_str "$REPO")\",\"destination\":\"$(json_str "$SAFE_REMOTE")\",\"result\":\"$1\",\"refsChanged\":${CHANGED},\"message\":\"$(json_str "$2")\",\"runUrl\":\"$(json_str "$RUN_URL")\"}" \
    >/dev/null || log "mirror: couldn't report to ${VALL_URL} (the push itself is unaffected)"
}
fail() { report failed "$1"; die "$1"; }

# git with no user/system config, the destination's credentials in a header (never in argv or URLs) or an SSH key file
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 GIT_TERMINAL_PROMPT=0
SRC_CFG=() DST_CFG=()
b64() { printf '%s' "$1" | base64 | tr -d '\n'; }
if [ -n "${MIRROR_SOURCE_TOKEN:-}" ]; then SRC_CFG=(-c "http.extraHeader=Authorization: Basic $(b64 "x-access-token:${MIRROR_SOURCE_TOKEN}")"); fi
if [ -n "${MIRROR_TOKEN:-}" ]; then
  DST_CFG=(-c "http.extraHeader=Authorization: Basic $(b64 "${MIRROR_USERNAME:-git}:${MIRROR_TOKEN}")")
elif [ -n "${MIRROR_SSH_KEY:-}" ]; then
  printf '%s\n' "$MIRROR_SSH_KEY" > "$WORK/key"; chmod 600 "$WORK/key"
  if [ -n "${MIRROR_KNOWN_HOSTS:-}" ]; then printf '%s\n' "$MIRROR_KNOWN_HOSTS" > "$WORK/known_hosts"; CHECK=yes; else : > "$WORK/known_hosts"; CHECK=accept-new; fi
  export GIT_SSH_COMMAND="ssh -F /dev/null -i $WORK/key -o IdentitiesOnly=yes -o UserKnownHostsFile=$WORK/known_hosts -o StrictHostKeyChecking=$CHECK -o BatchMode=yes"
fi
dst() { git "${DST_CFG[@]}" "$@"; }

# 1. every branch and tag of the source (the GitHub repo by default; GitLab CI passes CI_REPOSITORY_URL)
SOURCE="${MIRROR_SOURCE:-${GITHUB_SERVER_URL:-https://github.com}/${REPO}.git}"
git "${SRC_CFG[@]}" clone --quiet --bare "$SOURCE" "$WORK/src.git" 2>>"$OUT" || fail "couldn't clone the source: $(tail -n1 "$OUT")"
cd "$WORK/src.git"

# 2. ref patterns: include (empty = all) then exclude; "main" = refs/heads/main or refs/tags/main; * stops at /, ** doesn't
glob() { local p="${1//\*\*/__ALL__}"; p="${p//\*/*([!\/])}"; printf '%s' "${p//__ALL__/*}"; }
match1() { local ref="$1" p="$2"; if [[ "$p" == refs/* ]]; then [[ "$ref" == $(glob "$p") ]]; else [[ "$ref" == $(glob "refs/heads/$p") || "$ref" == $(glob "refs/tags/$p") ]]; fi; }
wanted() {
  local ref="$1" p ok=1
  [ "$ref" = refs/heads/vall-mirror/meta ] && return 1
  if [ -n "${MIRROR_INCLUDE:-}" ]; then ok=0; for p in $MIRROR_INCLUDE; do match1 "$ref" "$p" && ok=1 && break; done; fi
  [ "$ok" = 1 ] || return 1
  for p in ${MIRROR_EXCLUDE:-}; do match1 "$ref" "$p" && return 1; done
  return 0
}
declare -A SRC DST
while read -r sha ref; do wanted "$ref" && SRC[$ref]=$sha; done < <(git for-each-ref --format='%(objectname) %(refname)' refs/heads refs/tags)
[ "${#SRC[@]}" -gt 0 ] || fail "the source has no branches or tags to push"
LS="$(dst ls-remote "$REMOTE" 2>>"$OUT")" || fail "couldn't reach the destination: $(tail -n1 "$OUT")"
while read -r sha ref; do
  [ -n "$ref" ] || continue
  case "$ref" in refs/heads/*|refs/tags/*) [[ "$ref" == *'^{}' ]] || { wanted "$ref" && DST[$ref]=$sha; } ;; esac
done <<< "$LS"

# 3. LFS objects first (when git-lfs is installed and the repo uses LFS)
if [ "${MIRROR_LFS:-true}" = "true" ] && git lfs version >/dev/null 2>&1 && git grep -q -e filter=lfs "${SRC[@]}" -- .gitattributes ':(glob)**/.gitattributes' 2>/dev/null; then
  git "${SRC_CFG[@]}" -c remote.origin.url="$SOURCE" -c lfs.url="${SOURCE%/}/info/lfs" lfs fetch --all origin >>"$OUT" 2>&1 || log "mirror: LFS fetch failed, pushing what's there"
  dst -c lfs.url="${REMOTE%/}/info/lfs" lfs push --all "$REMOTE" >>"$OUT" 2>&1 || fail "LFS push failed: $(tail -n1 "$OUT")"
fi

# 4. push
SPECS=() KEEP=()
TS="$(date -u +%Y%m%dT%H%M%SZ)"
FETCHED=0
for ref in "${!SRC[@]}"; do
  new="${SRC[$ref]}" old="${DST[$ref]:-}"
  [ "$new" = "$old" ] && continue
  if [ -z "$old" ] || [ "$MODE" = "mirror" ]; then SPECS+=("+$new:$ref"); continue; fi
  if ! git cat-file -e "$old" 2>/dev/null && [ "$FETCHED" = 0 ]; then
    dst fetch --quiet --no-tags "$REMOTE" '+refs/heads/*:refs/vall-dest/heads/*' '+refs/tags/*:refs/vall-dest/tags/*' 2>>"$OUT" || true; FETCHED=1
  fi
  if [[ "$ref" == refs/heads/* ]] && git merge-base --is-ancestor "$old" "$new" 2>/dev/null; then SPECS+=("$new:$ref"); continue; fi
  KEEP+=("$old:refs/vall-backup/$TS/${ref#refs/}"); SPECS+=("+$new:$ref")
done
if [ "$MODE" = "mirror" ]; then for ref in "${!DST[@]}"; do [ -n "${SRC[$ref]:-}" ] || SPECS+=(":$ref"); done; fi
CHANGED="${#SPECS[@]}"
if [ "$CHANGED" = 0 ]; then log "mirror: ${SAFE_REMOTE} is up to date"; report ok "up to date"; exit 0; fi
if [ "${#KEEP[@]}" -gt 0 ]; then dst push --porcelain "$REMOTE" "${KEEP[@]}" >>"$OUT" 2>&1 || fail "couldn't keep the old tips: $(tail -n1 "$OUT")"; fi
dst push --porcelain "$REMOTE" "${SPECS[@]}" >>"$OUT" 2>&1 || fail "push failed: $(tail -n2 "$OUT" | tr '\n' ' ')"
sed -E 's#//[^/@ ]*@#//#g' "$OUT" | grep -v '^Done$' >&2 || true
KEPT=""; [ "${#KEEP[@]}" -gt 0 ] && KEPT=", kept ${#KEEP[@]} old tips under refs/vall-backup/$TS/"
log "mirror: pushed ${CHANGED} refs to ${SAFE_REMOTE} (${MODE}${KEPT})"
report ok "${CHANGED} refs (${MODE})"
