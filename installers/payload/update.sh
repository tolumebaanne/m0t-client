#!/bin/sh
# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# __PRODUCT__ updater for macOS and Linux (UPD-6..8, UPD-10, UPD-14..18). Part of the signed payload; the
# installer also keeps a copy beside the launcher for the first run.
#   update.sh <state-folder> [--now]
#   update.sh <state-folder> --report   prints the report the next check would send (TEL-4), sends nothing
#   update.sh <state-folder> --mine     prints the person's own numbers from the local counters (TEL-4)
# It asks the service which helper update this machine should have and checks it before anything changes:
# with the two root keys on this computer, the root-signed key list, then a release key from that list
# that is not past its end date, the signature, the manifest number and the manifest end date; without
# them (a computer installed before the two-level keys), the old single key. Then it downloads each file
# with a size limit, checks every hash, runs the new helper's self-test and switches one pointer. The
# previous helper stays. Any refusal changes nothing on disk, keeps the current helper running and is
# reported; the next check tries again. It also fetches the signed index, repairs the setup after a
# switch (and once a day), and reports versions and daily counts. Never prompt text.
# With the quality report on (TEL-1), the report also carries the daily counts the helper kept on this
# computer (TEL-2, TEL-3): fixed fields and numbers, never text. Every report sent with them is appended to
# state/quality-sent.log with its date (TEL-5). When the service says off, the counters are deleted (TEL-7).
# Plain POSIX sh with curl, openssl (or LibreSSL), sed, grep, awk, head, fold and od; no other runtime.

D="${1:-}"; NOW="${2:-}"
[ -n "$D" ] && [ -f "$D/device" ] || exit 0
BASE_URL="__BASE_URL__"
P="__PRODUCT__"
LC_ALL=C; export LC_ALL
umask 077

# --- the report body: one function builds what is sent and what `--report` prints (TEL-4) ---
qon() { [ "$(cat "$D/state/quality" 2>/dev/null)" = on ]; }
# The quality days (at most 14, oldest first) as JSON objects. Only the fixed TEL-2 fields and the tools
# counts are read from a counter file; any other line is ignored. Prints nothing when the report is off.
quality_json() {
  qon || return 0
  _out=""
  for _f in $(ls "$D/state" 2>/dev/null | grep '^quality-[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}$' | sort | tail -n 14); do
    _day="${_f#quality-}"
    _pr="$(grep -c '' "$D/state/quality-folders-$_day" 2>/dev/null)"; case "$_pr" in ''|*[!0-9]*) _pr=0 ;; esac
    _out="$_out$(awk -v day="$_day" -v projects="$_pr" '
      BEGIN { n = split("sessions sessions_with_spec confirmed error works_but done sync tidy genesis_said adopt_said suggested suggestion_read test_runs test_pass test_fail summaries reloads", F, " ")
        for (i = 1; i <= n; i++) ok[F[i]] = 1 }
      NF == 2 && $2 ~ /^[0-9]+$/ {
        x = $2 + 0; if (x > 1000000) x = 1000000
        if ($1 in ok) v[$1] = x
        else if ($1 ~ /^tool\.[a-z0-9-]+$/ && length($1) <= 35 && nt < 10 && !(substr($1, 6) in tv)) { tv[substr($1, 6)] = x; tn[++nt] = substr($1, 6) }
      }
      END {
        if (projects > 1000000) projects = 1000000
        printf "{\"day\":\"%s\"", day
        for (i = 1; i <= n; i++) printf ",\"%s\":%d", F[i], v[F[i]] + 0
        printf ",\"projects\":%d,\"tools\":{", projects
        for (i = 1; i <= nt; i++) printf "%s\"%s\":%d", (i > 1 ? "," : ""), tn[i], tv[tn[i]]
        printf "}}"
      }' "$D/state/$_f"),"
  done
  printf '%s' "${_out%,}"
}
# Sets BODY (what the next report sends) and QJSON (its quality array, empty when none is sent).
build_body() {
  hooks="$(cat "$D/hooks-registered" 2>/dev/null | tr -cd 'a-z0-9,-')"
  ver="$(cat "$D/payload/current" 2>/dev/null | tr -cd '0-9A-Za-z.-')"
  counts=""
  for f in $(ls "$D/state" 2>/dev/null | grep '^count-[0-9-]*$' | sort | tail -n 14); do
    set -- $(cat "$D/state/$f" 2>/dev/null) 0 0 0 0
    counts="$counts{\"day\":\"${f#count-}\",\"prompts\":${1:-0},\"with_verses\":${2:-0},\"verses\":${3:-0},\"summaries\":${4:-0}},"
  done
  QJSON="$(quality_json)"
  qpart=""; [ -n "$QJSON" ] && qpart=",\"quality\":[$QJSON]"
  BODY="{\"payload\":\"${ver:-none}\",\"result\":\"$(printf '%s' "$RESULT${CLOCK:-}" | tr -cd ' -~' | tr -d '"\\' | cut -c1-200)\",\"hooks\":\"$hooks\",\"counts\":[${counts%,}]$qpart}"
}
RESULT=ok
# status --mine: the person's own numbers, from the local counters only. It works with the report off.
mine() {
  qon || echo "The quality report is off, so nothing is counted on this computer."
  for _f in $(ls "$D/state" 2>/dev/null | grep '^quality-[0-9]\{4\}-[0-9]\{2\}-[0-9]\{2\}$' | sort | tail -n 14); do cat "$D/state/$_f"; done | awk '
    $2 ~ /^[0-9]+$/ { v[$1] += $2 }
    END {
      r = v["confirmed"] + v["error"] + v["works_but"]
      print "Your numbers on this computer, the last 14 days at most:"
      print "  Sessions:          " v["sessions"] + 0
      if (r > 0) print "  First-time-right:  " int(v["confirmed"] * 100 / r + 0.5) "% (" v["confirmed"] + 0 " of " r " answers)"
      else print "  First-time-right:  not enough answers yet"
      print "  Test runs:         " v["test_runs"] + 0 " (" v["test_pass"] + 0 " passed, " v["test_fail"] + 0 " failed)"
    }'
}
case "$NOW" in
  --report) CLOCK=""; build_body; printf '%s\n' "$BODY"; exit 0 ;;
  --mine) mine; exit 0 ;;
esac
mkdir -p "$D/state" "$D/payload" || exit 0

# One run at a time; a lock older than an hour is from a run that died.
LOCK="$D/state/update.lock"
if ! mkdir "$LOCK" 2>/dev/null; then
  [ -n "$(find "$LOCK" -maxdepth 0 -mmin +60 2>/dev/null)" ] && rm -rf "$LOCK" && mkdir "$LOCK" 2>/dev/null || exit 0
fi
TMP="$LOCK/work"; mkdir -p "$TMP"
trap 'rm -rf "$LOCK"' EXIT

KEY="$(sed -n 's/^DEVICE_KEY=\([A-Za-z0-9_-]*\)$/\1/p' "$D/device" | head -n1)"
[ -n "$KEY" ] || exit 0
hours="$(cat "$D/state/check-hours" 2>/dev/null || echo 6)"; case "$hours" in ''|*[!0-9]*) hours=6 ;; esac
last="$(cat "$D/state/last-check" 2>/dev/null || echo 0)"; case "$last" in ''|*[!0-9]*) last=0 ;; esac
[ "$NOW" = --now ] || [ $(( $(date +%s) - last )) -ge $(( hours * 3600 )) ] || exit 0
# State files are written to a temporary name, then renamed: a crash leaves the old file or the new one.
put() { cat > "$1.tmp.$$" && mv "$1.tmp.$$" "$1"; }
date +%s | put "$D/state/last-check"

# The key travels in a header read from standard input, so it never shows in the process list.
post() { printf 'header = "Authorization: Bearer %s"\nheader = "content-type: application/json"\n' "$KEY" | curl -fsS --max-time 30 --config - -o /dev/null --data "$2" "$BASE_URL$1"; }
b64d() { openssl base64 -d -A; }
sha() { openssl dgst -sha256 -r "$1" | cut -d' ' -f1; }
verify() { openssl dgst -sha256 -verify "$D/payload.pem" -signature "$2" "$1" >/dev/null 2>&1; }
# vfy <public-key-pem> <data-file> <der-signature-file>
vfy() { openssl dgst -sha256 -verify "$1" -signature "$3" "$2" >/dev/null 2>&1; }
pem_of() { printf -- '-----BEGIN PUBLIC KEY-----\n%s\n-----END PUBLIC KEY-----\n' "$(printf '%s\n' "$1" | fold -w 64)"; }
# A key ID: the first 16 hex digits of the SHA-256 of the key (base64 SPKI, or a PEM file).
keyid_b64() { printf '%s' "$1" | b64d | openssl dgst -sha256 -r | cut -c1-16; }
keyid_pem() { keyid_b64 "$(sed '/-----/d' "$1" | tr -d '\n\r')"; }
num() { case "$1" in ''|*[!0-9]*) echo 0 ;; *) echo "$1" ;; esac; }
# Checks base64 SPKI: P-256 uncompressed, 91 bytes with the fixed SPKI prefix + 04 marker.
spki_ok() {
  [ "${#1}" = 124 ] || return 1
  printf '%s' "$1" | b64d > "$TMP/spki" 2>/dev/null || return 1
  [ "$(wc -c < "$TMP/spki" | tr -d ' ')" = 91 ] || return 1
  [ "$(head -c 27 "$TMP/spki" | od -An -tx1 | tr -d ' \t\r\n')" = "3059301306072a8648ce3d020106082a8648ce3d03010703420004" ]
}
lf_only() {
  [ -s "$1" ] && ! grep -q "$(printf '\r')" "$1" && [ "$(tail -c1 "$1" | wc -l | tr -d ' ')" = 1 ]
}
# Downloads at most CAP bytes; returns 2 when the file is larger than the limit, 1 on transfer failure.
# Optional 3rd arg writes HTTP response headers to that file.
CAP=5242880
getc() {
  _url="$1"; _out="$2"; _hdr="${3:-}"
  rm -f "$TMP/curl.err"
  set -- --max-time 60 --config -
  [ -n "$_hdr" ] && set -- "$@" -D "$_hdr"
  { printf 'header = "Authorization: Bearer %s"\n' "$KEY" | curl -fsS "$@" "$BASE_URL$_url" 2>/dev/null || : > "$TMP/curl.err"; } | head -c $((CAP + 1)) > "$_out"
  [ "$(wc -c < "$_out" | tr -d ' ')" -le "$CAP" ] || { rm -f "$TMP/curl.err"; return 2; }
  if [ -f "$TMP/curl.err" ]; then rm -f "$TMP/curl.err"; return 1; fi
  return 0
}

fail() { RESULT="failed: $1"; }

report() {
  today="$(date +%Y-%m-%d)"
  build_body
  if post /api/update/report "$BODY"; then
    # Days before today are final once sent; today's file keeps counting and is sent again next time.
    for f in $(ls "$D/state" 2>/dev/null | grep '^count-[0-9-]*$'); do [ "${f#count-}" = "$today" ] || rm -f "$D/state/$f"; done
    # TEL-5: every report that carried quality days is kept here, with its date.
    [ -n "$QJSON" ] && printf '%s {"quality":[%s]}\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$QJSON" >> "$D/state/quality-sent.log"
  fi
  find "$D/state" -name 'session-*' -mtime +2 -exec rm -f {} + 2>/dev/null
  find "$D/state" -name 'tool-*' -mtime +2 -exec rm -f {} + 2>/dev/null
  find "$D/state" \( -name 'quality-[0-9]*' -o -name 'quality-folders-[0-9]*' \) -mtime +15 -exec rm -f {} + 2>/dev/null
}

LIST="$D/state/keys.list"
ROOT_STAGE="$D/state/roots.stage"
ROOT_COMMIT="$D/state/roots.commit"
clean_root_tmps() {
  rm -f "$D/root1.pem.tmp."* "$D/root2.pem.tmp."* "$D/state/keys.list.tmp."* "$D/state/keys.seq.tmp."*
}
# Apply a committed root-key replacement idempotently, keeping ROOT_COMMIT intact until all 4 files land.
apply_root_commit() {
  [ -d "$ROOT_COMMIT" ] || return 0
  [ -s "$ROOT_COMMIT/root1.pem" ] && [ -s "$ROOT_COMMIT/root2.pem" ] && [ -s "$ROOT_COMMIT/keys.list" ] && [ -s "$ROOT_COMMIT/keys.seq" ] || return 1
  put "$D/root1.pem" < "$ROOT_COMMIT/root1.pem" &&
  put "$D/root2.pem" < "$ROOT_COMMIT/root2.pem" &&
  put "$LIST" < "$ROOT_COMMIT/keys.list" &&
  put "$D/state/keys.seq" < "$ROOT_COMMIT/keys.seq" || return 1
  rm -rf "$TMP/roots.done"
  mv "$ROOT_COMMIT" "$TMP/roots.done" && rm -rf "$TMP/roots.done"
  clean_root_tmps
}
# Finish a committed replacement or discard an uncommitted stage after a prior crash.
recover_roots() {
  clean_root_tmps
  if [ -d "$ROOT_COMMIT" ]; then
    apply_root_commit || return 1
  fi
  rm -rf "$ROOT_STAGE"
  return 0
}
switch_roots() {
  rm -rf "$ROOT_STAGE"
  [ ! -e "$ROOT_COMMIT" ] || { WHY="a root key change is already waiting"; return 2; }
  mkdir -p "$ROOT_STAGE" &&
  pem_of "$1" > "$ROOT_STAGE/root1.pem" &&
  pem_of "$2" > "$ROOT_STAGE/root2.pem" &&
  cat "$3" > "$ROOT_STAGE/keys.list" &&
  printf '%s\n' "$4" > "$ROOT_STAGE/keys.seq" &&
  [ -s "$ROOT_STAGE/root1.pem" ] && [ -s "$ROOT_STAGE/root2.pem" ] && [ -s "$ROOT_STAGE/keys.list" ] && [ -s "$ROOT_STAGE/keys.seq" ] || {
    rm -rf "$ROOT_STAGE"; WHY="could not stage root keys"; return 1
  }
  mv "$ROOT_STAGE" "$ROOT_COMMIT" || { rm -rf "$ROOT_STAGE"; WHY="could not commit root keys"; return 1; }
  apply_root_commit || { WHY="could not apply root keys"; return 2; }
  return 0
}

command -v openssl >/dev/null 2>&1 || { fail "openssl is not installed"; report; exit 0; }
recover_roots || { fail "could not finish root key change"; report; exit 0; }

# UPD-18: this file carries the two root public keys when the service has them. A computer installed
# before the two-level keys has none: it takes them from here once, and never replaces them.
ROOT1="__UPDATE_ROOT_KEY_1__"; ROOT2="__UPDATE_ROOT_KEY_2__"
if [ ! -f "$D/root1.pem" ] && [ ! -f "$D/root2.pem" ] && [ -n "$ROOT1" ] && [ -n "$ROOT2" ]; then
  pem_of "$ROOT1" | put "$D/root1.pem"
  pem_of "$ROOT2" | put "$D/root2.pem"
fi
TWO=0
if [ -f "$D/root1.pem" ] && [ -f "$D/root2.pem" ]; then TWO=1
elif [ -f "$D/root1.pem" ] || [ -f "$D/root2.pem" ]; then fail "one of the two root key files is missing: run the install line again"; report; exit 0
elif [ ! -f "$D/payload.pem" ]; then fail "no public key"; report; exit 0
fi

rc=0; getc /api/update/manifest "$TMP/m.kv" "$TMP/m.h" || rc=$?
if [ "$rc" = 2 ]; then fail "manifest is larger than the limit of $CAP bytes"; report; exit 0
elif [ "$rc" != 0 ]; then fail "manifest could not be fetched"; report; exit 0
fi
kv() { sed -n "s/^$1=//p" "$TMP/m.kv" | head -n1; }

# The local clock decides every end date. The service's clock is only reported, so that a wrong clock is seen.
CLOCK=""
srv="$(sed -n 's/^[Dd]ate: *//p' "$TMP/m.h" | tr -d '\r' | head -n1)"
st="$(awk -v d="$srv" 'BEGIN {
  split("Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec", mn, " ")
  for (i = 1; i <= 12; i++) m[mn[i]] = i
  gsub(/[,:]/, " ", d)
  n = split(d, a, " ")
  if (n < 8 || !(a[3] in m)) exit 1
  y = a[4] + 0; mo = m[a[3]]; da = a[2] + 0
  if (mo <= 2) { y--; mo += 12 }
  days = int(365 * y) + int(y / 4) - int(y / 100) + int(y / 400) + int((153 * (mo - 3) + 2) / 5) + da - 719469
  print days * 86400 + (a[5] + 0) * 3600 + (a[6] + 0) * 60 + (a[7] + 0)
}' 2>/dev/null || true)"
case "$st" in ''|*[!0-9]*) ;; *) skew=$(( $(date +%s) - st )); [ "${skew#-}" -gt 300 ] && CLOCK="; this computer's clock is ${skew}s off the service's" ;; esac

# list_ok <file>: the key list in its exact form; every key ID is the hash of its key, and no ID twice.
list_ok() {
  lf_only "$1" || return 1
  [ "$(sed -n 1p "$1")" = "m0t-keys 1" ] || return 1
  sed -n 2p "$1" | grep -Eq '^seq [1-9][0-9]{0,8}$' || return 1
  sed -n '3,$p' "$1" | grep -Evq '^(key [0-9a-f]{16} [A-Za-z0-9+/]+=* [1-9][0-9]{0,10}|roots [0-9a-f]{16} [0-9a-f]{16} [A-Za-z0-9+/]+=* [A-Za-z0-9+/]+=*)$' && return 1
  grep -q '^key ' "$1" || return 1
  r="$(grep -n '^roots ' "$1" | cut -d: -f1)"
  [ -z "$r" ] || [ "$r" = "$(wc -l < "$1" | tr -d ' ')" ] || return 1
  [ -z "$(sed -n 's/^key \([0-9a-f]*\) .*/\1/p' "$1" | sort | uniq -d)" ] || return 1
  while read -r w a b c d; do
    if [ "$w" = key ]; then
      spki_ok "$b" && [ "$(keyid_b64 "$b")" = "$a" ] || return 1
    elif [ "$w" = roots ]; then
      [ "$a" != "$b" ] && [ "$c" != "$d" ] && spki_ok "$c" && spki_ok "$d" || return 1
    fi
  done < "$1"
  return 0
}
manifest_ok() {
  lf_only "$1" || return 1
  [ "$(sed -n 1p "$1")" = "m0t-payload 2" ] || return 1
  sed -n 2p "$1" | grep -Eq '^seq [1-9][0-9]{0,8}$' || return 1
  sed -n 3p "$1" | grep -Eq '^valid_until [1-9][0-9]{0,10}$' || return 1
  sed -n 4p "$1" | grep -Eq '^key [0-9a-f]{16}$' || return 1
  sed -n 5p "$1" | grep -Eq '^version [0-9A-Za-z.-]{1,40}$' || return 1
  sed -n 6p "$1" | grep -Eq '^check_hours [1-9][0-9]{0,3}$' || return 1
  sed -n '7,$p' "$1" | grep -Evq '^file [a-z0-9][a-z0-9._-]{0,60} [0-9a-f]{64}$' && return 1
  [ -z "$(sed -n '7,$s/^file \([^ ]*\) .*/\1/p' "$1" | sort | uniq -d)" ]
}
# take_list <body> <der>: UPD-14, UPD-17: accept a key list when root key 1 or 2 signed it with a higher
# number. A list with a roots line is a replacement: only root key 2 signs it, it names the two root keys
# held now, its new keys are new, and it is taken whatever its number. Sets WHY when it refuses.
take_list() {
  WHY=""
  list_ok "$1" || { WHY="the key list is not in the right form"; return 1; }
  by=0
  if vfy "$D/root1.pem" "$1" "$2"; then by=1; elif vfy "$D/root2.pem" "$1" "$2"; then by=2; fi
  [ "$by" != 0 ] || { WHY="the key list is not signed by a root key"; return 1; }
  ls_seq="$(sed -n 's/^seq //p' "$1")"
  ls_roots="$(sed -n 's/^roots //p' "$1")"
  if [ -n "$ls_roots" ]; then
    [ "$by" = 2 ] || { WHY="a key list that changes the root keys is signed by root key 1"; return 1; }
    set -- "$1" $ls_roots
    [ "$2" = "$(keyid_pem "$D/root1.pem")" ] && [ "$3" = "$(keyid_pem "$D/root2.pem")" ] || { WHY="the key list replaces other root keys than the ones on this computer"; return 1; }
    for k in "$4" "$5"; do case "$(keyid_b64 "$k")" in "$2"|"$3") WHY="a new root key is one of the old ones"; return 1 ;; esac; done
    switch_roots "$4" "$5" "$1" "$ls_seq" || return $?
    return 0
  elif [ "$ls_seq" -le "$(num "$(cat "$D/state/keys.seq" 2>/dev/null)")" ]; then
    WHY="the key list has a lower number than the one on this computer"; return 1
  fi
  put "$LIST" < "$1"
  printf '%s\n' "$ls_seq" | put "$D/state/keys.seq"
  return 0
}

MOK=0; MSEQ=""
M="$(kv manifest)"
if [ "$TWO" = 1 ]; then
  # --- (2) the key list: each replacement of the root keys in order, then the newest list ---
  for t in $(kv keylist_replacements); do
    printf '%s' "${t%%:*}" | b64d > "$TMP/r.body" 2>/dev/null || continue
    t="${t#*:}"
    printf '%s' "${t%%:*}" | b64d > "$TMP/r.der" 2>/dev/null || continue
    cmp -s "$TMP/r.body" "$LIST" 2>/dev/null && continue
    # A replacement that names other root keys was applied before, or is for another computer: skipped.
    rc=0; take_list "$TMP/r.body" "$TMP/r.der" || rc=$?
    if [ "$rc" = 2 ]; then fail "$WHY"; break; fi
  done
  KL="$(kv keylist)"
  if [ -n "$KL" ] && [ "$RESULT" = ok ]; then
    printf '%s' "$KL" | b64d > "$TMP/k.body" 2>/dev/null || : > "$TMP/k.body"
    printf '%s' "$(kv keylist_sig_der)" | b64d > "$TMP/k.der" 2>/dev/null || : > "$TMP/k.der"
    if ! cmp -s "$TMP/k.body" "$LIST" 2>/dev/null && ! take_list "$TMP/k.body" "$TMP/k.der"; then fail "$WHY"; fi
  fi
  # --- (3)-(5) the manifest: release key in list & valid, signature, number >= held, valid_until > now ---
  if [ -n "$M" ] && [ "$RESULT" = ok ]; then
    printf '%s' "$M" | b64d > "$TMP/manifest" 2>/dev/null || : > "$TMP/manifest"
    printf '%s' "$(kv release_sig_der)" | b64d > "$TMP/manifest.sig" 2>/dev/null || : > "$TMP/manifest.sig"
    now="$(date +%s)"
    MSEQ="$(sed -n 2p "$TMP/manifest" | sed -n 's/^seq \([1-9][0-9]*\)$/\1/p')"
    MVU="$(sed -n 3p "$TMP/manifest" | sed -n 's/^valid_until \([1-9][0-9]*\)$/\1/p')"
    MKEY="$(sed -n 4p "$TMP/manifest" | sed -n 's/^key \([0-9a-f]\{16\}\)$/\1/p')"
    if [ "$(sed -n 1p "$TMP/manifest")" = "m0t-payload 1" ]; then fail "a helper update in the old form, which this computer no longer accepts"
    elif ! manifest_ok "$TMP/manifest"; then fail "the helper update is not in the right form"
    elif [ ! -f "$LIST" ]; then fail "no key list on this computer yet"
    else
      kline="$(grep "^key $MKEY " "$LIST" 2>/dev/null | head -n1)"
      if [ -z "$kline" ]; then fail "the helper update is signed by a release key that is not in the key list"
      elif [ "$now" -ge "$(echo "$kline" | cut -d' ' -f4)" ]; then fail "the release key that signed the helper update is past its end date"
      elif ! { pem_of "$(echo "$kline" | cut -d' ' -f3)" > "$TMP/rel.pem" && vfy "$TMP/rel.pem" "$TMP/manifest" "$TMP/manifest.sig"; }; then fail "the helper update signature does not verify"
      elif [ "$MSEQ" -lt "$(num "$(cat "$D/state/manifest.seq" 2>/dev/null)")" ]; then fail "the helper update has a lower number than the one this computer holds"
      elif [ "$now" -ge "$MVU" ]; then fail "the helper update is past its end date"
      else MOK=1
      fi
    fi
  fi
elif [ -n "$M" ]; then
  # A computer installed before the two-level keys: the old single key, until the release that brings the roots.
  printf '%s' "$M" | b64d > "$TMP/manifest" 2>/dev/null || : > "$TMP/manifest"
  if [ -z "$(kv sig_der)" ]; then fail "the service no longer signs with the old key of this computer: run the install line again from $BASE_URL"
  else
    printf '%s' "$(kv sig_der)" | b64d > "$TMP/manifest.sig" 2>/dev/null || : > "$TMP/manifest.sig"
    if verify "$TMP/manifest" "$TMP/manifest.sig"; then MOK=1; else fail "signature check"; fi
  fi
fi

payload_selftest() {
  [ "$(/bin/sh "$1/hook.sh" selftest 2>/dev/null)" = ok ] && /bin/sh -n "$1/update.sh" 2>/dev/null
}
verified_ok() {
  _vd="$1"; _vm="$2"
  [ -d "$_vd" ] && [ ! -L "$_vd" ] && [ -f "$_vd/.verified" ] && [ ! -L "$_vd/.verified" ] || return 1
  _seen=0
  for _p in "$_vd"/* "$_vd"/.[!.]* "$_vd"/..?*; do
    [ -e "$_p" ] || [ -L "$_p" ] || continue
    _base="${_p##*/}"
    [ -f "$_p" ] && [ ! -L "$_p" ] || return 1
    [ "$_base" = ".verified" ] || _seen=$((_seen + 1))
  done
  _want=0; _names=" "
  while read -r _w _n _h _extra; do
    [ "$_w" = file ] || continue
    [ -z "$_extra" ] || return 1
    case "$_n" in ''|*/*|.*) return 1 ;; esac
    case "$_names" in *" $_n "*) return 1 ;; esac
    _names="$_names$_n "
    [ -f "$_vd/$_n" ] && [ ! -L "$_vd/$_n" ] || return 1
    [ "$(sha "$_vd/$_n")" = "$_h" ] || return 1
    _want=$((_want + 1))
  done < "$_vm"
  [ "$_seen" -eq "$_want" ] || return 1
  payload_selftest "$_vd"
}

# --- (6) the helper update ---
if [ "$MOK" = 1 ]; then
  V="$(sed -n 's/^version \([0-9A-Za-z.-]*\)$/\1/p' "$TMP/manifest" | head -n1)"
  H="$(sed -n 's/^check_hours \([0-9]*\)$/\1/p' "$TMP/manifest" | head -n1)"
  CUR="$(cat "$D/payload/current" 2>/dev/null)"
  if [ -n "$V" ] && [ "$V" != "$CUR" ]; then
    if verified_ok "$D/payload/$V" "$TMP/manifest"; then
      :  # already here, hashes match, and checked (going back after a withdraw)
    else
      NEW="$D/payload/.new-$V"; rm -rf "$NEW"; mkdir -p "$NEW"
      ok=1
      while read -r word name hash; do
        [ "$word" = file ] || continue
        case "$name" in ''|*/*|.*) ok=0; break ;; esac
        rc=0; getc "/api/update/file/$hash" "$NEW/$name" || rc=$?
        if [ "$rc" = 2 ]; then ok=2; break; fi
        if [ "$rc" != 0 ]; then ok=0; break; fi
        [ "$(sha "$NEW/$name")" = "$hash" ] || { ok=3; break; }
      done < "$TMP/manifest"
      if [ "$ok" = 1 ] && payload_selftest "$NEW"; then
        : > "$NEW/.verified"; rm -rf "$D/payload/$V"; mv "$NEW" "$D/payload/$V"
      else
        rm -rf "$NEW"
        case "$ok" in
          1) fail "self-test of $V" ;;
          2) fail "a file of $V is larger than the limit of $CAP bytes" ;;
          3) fail "a file of $V does not match its hash" ;;
          *) fail "download of $V" ;;
        esac
      fi
    fi
    if [ "$RESULT" = ok ]; then
      [ "$TWO" = 1 ] && [ -n "$MSEQ" ] && printf '%s\n' "$MSEQ" | put "$D/state/manifest.seq"
      [ -n "$H" ] && printf '%s\n' "$H" | put "$D/state/check-hours"
      [ -n "$CUR" ] && printf '%s\n' "$CUR" | put "$D/payload/previous"
      printf '%s\n' "$V" | put "$D/payload/current"
      # Keep only the current and the previous helper.
      keep_prev="$(cat "$D/payload/previous" 2>/dev/null)"
      for x in $(ls "$D/payload" 2>/dev/null); do
        case "$x" in current|previous|"$V"|"$keep_prev") ;; *) [ -d "$D/payload/$x" ] && rm -rf "$D/payload/$x" ;; esac
      done
      rm -f "$D/state/last-repair"
    fi
  elif [ -n "$V" ]; then
    [ "$TWO" = 1 ] && [ -n "$MSEQ" ] && printf '%s\n' "$MSEQ" | put "$D/state/manifest.seq"
    [ -n "$H" ] && printf '%s\n' "$H" | put "$D/state/check-hours"
  fi
fi

# Nothing below runs when a key list or helper update was refused: refuse leaves disk state unchanged.
if [ "$RESULT" != ok ]; then
  report
  exit 0
fi

if [ "$(kv hooks)" = off ]; then [ -f "$D/hooks-off" ] || : > "$D/hooks-off"; else rm -f "$D/hooks-off"; fi

# --- the quality report and the weekly question (TEL-1, TEL-7, TEL-9) ---
# Only an exact "quality=on" turns counting on. Anything else is off, and off deletes every local counter.
if [ "$(kv quality)" = on ]; then
  printf 'on\n' | put "$D/state/quality"
else
  printf 'off\n' | put "$D/state/quality"
  rm -f "$D"/state/quality-[0-9]* "$D"/state/quality-folders-[0-9]* "$D/state/quality-salt" "$D/state/quality-suggested"
fi
if [ "$(kv feedback)" = due ]; then [ -f "$D/state/feedback-due" ] || : > "$D/state/feedback-due"; else rm -f "$D/state/feedback-due"; fi

# --- (7) the index of the rulebook release this account is served ---
# With the root keys, the index must be signed by a release key from the list that is not past its end date.
IH="$(kv index_sha256)"
if [ -n "$IH" ] && [ "$IH" != "$(cat "$D/index.sha256" 2>/dev/null)" ]; then
  printf '%s' "$(kv index_sig_der)" | b64d > "$TMP/ix.sig" 2>/dev/null || : > "$TMP/ix.sig"
  ixok=0
  if [ "$TWO" = 1 ]; then
    IK="$(kv index_key)"
    case "$IK" in *[!0-9a-f]*|'') IK="" ;; esac
    [ "${#IK}" = 16 ] || IK=""
    ikl=""; [ -n "$IK" ] && ikl="$(grep "^key $IK " "$LIST" 2>/dev/null | head -n1)"
    if [ -n "$ikl" ] && [ "$(date +%s)" -lt "$(echo "$ikl" | cut -d' ' -f4)" ]; then
      pem_of "$(echo "$ikl" | cut -d' ' -f3)" > "$TMP/ix.pem"
      getc "/api/update/file/$IH" "$TMP/ix" && [ "$(sha "$TMP/ix")" = "$IH" ] && vfy "$TMP/ix.pem" "$TMP/ix" "$TMP/ix.sig" && ixok=1
    fi
  else
    getc "/api/update/file/$IH" "$TMP/ix" && [ "$(sha "$TMP/ix")" = "$IH" ] && verify "$TMP/ix" "$TMP/ix.sig" && ixok=1
  fi
  if [ "$ixok" = 1 ]; then
    mv "$TMP/ix" "$D/index.tsv" && printf '%s\n' "$IH" | put "$D/index.sha256"
  else
    fail "index check"
  fi
fi

# --- repair: after a switch, and once a day (connects tools installed since; refreshes our own entries) ---
CUR="$(cat "$D/payload/current" 2>/dev/null)"
lr="$(cat "$D/state/last-repair" 2>/dev/null || echo 0)"; case "$lr" in ''|*[!0-9]*) lr=0 ;; esac
if [ -n "${M0T_NO_REPAIR:-}" ]; then
  date +%s | put "$D/state/last-repair"   # the installer that started this run has just repaired
elif [ -n "$CUR" ] && [ -f "$D/payload/$CUR/install.sh" ] && [ $(( $(date +%s) - lr )) -ge 86400 ]; then
  date +%s | put "$D/state/last-repair"
  bash "$D/payload/$CUR/install.sh" --repair --from-updater >/dev/null 2>&1 < /dev/null || fail "repair"
fi

report
exit 0
