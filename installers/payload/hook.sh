#!/bin/sh
# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# __PRODUCT__ helper for coding tools on macOS and Linux (CTX-4, CTX-6). Part of the signed payload.
# Called by the launcher as:  hook.sh <tool> <event>   with the tool's JSON on standard input.
#   tool:  claude | codex | gemini | windsurf | cursor | copilot
#   event: prompt (a message was sent) | start (a session started or was summarized) | tool (after a tool use)
#          stop (Claude Code is about to end its turn, CTX-13)
# It reads the local index (addresses, titles and keywords; never rule text) and adds the verses that
# apply. Nothing the user types leaves this computer. It never fails the tool: every error exits 0.
# Self-test:  hook.sh selftest

P="__PRODUCT__"
HERE="$(cd "$(dirname "$0")" && pwd)"
D="$(cd "$HERE/../.." && pwd)"   # the state folder: <state>/payload/<version>/hook.sh
TOOL="${1:-}"; EVENT="${2:-}"
LC_ALL=C; export LC_ALL

RELOAD="This session was summarized. Call the $P kernel tool again now, then reload the chapters it names for the current work."
FEEDBACK="Before the first task, ask the user this one question and record the answer with the feedback tool."
ACTIVE="$P is active for this user. Call the $P kernel tool before any project work, and follow it."
UNCHECKED="Code changed in this turn, and no test ran after the last change. Check each part that the change touches: run the tests, or show other evidence that it works. If the work is not finished, or there is nothing to check, say so in one line."
INTRO="These $P verses apply. Read them with the $P verse tool before acting:"

# --- matching: one awk program, the same rules as the service's reference matcher ---
# Input files: the tool's JSON, then the index. Prints "SRC <source>", "SID <session>", then one
# "V <address> <title>" line (tab separated) per verse, best first.
awk_jstr='
function jstr(s, key,   i, j, c, out, n) {
  i = index(s, "\"" key "\"")
  if (!i) return ""
  s = substr(s, i + length(key) + 2)
  if (!match(s, /^[ \t\r\n]*:[ \t\r\n]*"/)) return ""
  s = substr(s, RLENGTH + 1); out = ""; n = length(s)
  for (j = 1; j <= n; j++) {
    c = substr(s, j, 1)
    if (c == "\"") break
    if (c == "\\") { j++; c = substr(s, j, 1); if (c == "u") { j += 4; c = " " } else if (c == "n" || c == "t" || c == "r") c = " " }
    out = out c
  }
  return out
}
'

match_awk="$awk_jstr"'
function stem(w) {
  if (length(w) > 5 && w ~ /ing$/) return substr(w, 1, length(w) - 3)
  if (length(w) > 4 && w ~ /ed$/) return substr(w, 1, length(w) - 2)
  if (length(w) > 3 && w ~ /s$/ && w !~ /ss$/) return substr(w, 1, length(w) - 1)
  return w
}
FNR == NR { json = json $0 "\n"; next }
/^# stop / { k = split($0, a, " "); for (i = 3; i <= k; i++) stop[a[i]] = 1; next }
/^# params / { k = split($0, a, " "); for (i = 3; i <= k; i++) { split(a[i], kv, "="); par[kv[1]] = kv[2] + 0 }; next }
/^#/ { next }
{ n++; addr[n] = $1; title[n] = $2; nt = split($3, t, " "); for (i = 1; i <= nt; i++) inT[n, t[i]] = 1
  nb = split($4, b, " "); for (i = 1; i <= nb; i++) inB[n, b[i]] = 1
  delete seen; for (i = 1; i <= nt; i++) seen[t[i]] = 1; for (i = 1; i <= nb; i++) seen[b[i]] = 1
  for (w in seen) df[w]++ }
END {
  src = jstr(json, "source"); sid = jstr(json, "session_id"); if (sid == "") sid = jstr(json, "sessionId"); if (sid == "") sid = jstr(json, "conversation_id")
  print "SRC\t" src; print "SID\t" sid; print "CWD\t" jstr(json, "cwd")
  if (mode == "prompt") text = jstr(json, "prompt")
  else if (mode == "initial") text = jstr(json, "initialPrompt")
  else if (mode == "paths") text = jstr(json, "file_path") " " jstr(json, "path") " " jstr(json, "target_file") " " jstr(json, "filePath") " " jstr(json, "command")
  text = tolower(text); gsub(/[^a-z0-9]+/, " ", text)
  k = split(text, ws, " "); nq = 0
  for (i = 1; i <= k; i++) { w = ws[i]; if (length(w) <= 2 || (w in stop)) continue; w = stem(w); if ((w in stop) || (w in q)) continue; q[w] = 1; nq++ }
  if (!nq || !n) exit
  tw = ("title_weight" in par) ? par["title_weight"] : 3
  for (l = 1; l <= n; l++) {
    s = 0; h = 0
    for (w in q) { if (!(w in df)) continue; idf = log(n / df[w]); if ((l, w) in inT) { s += tw * idf; h++ } else if ((l, w) in inB) { s += idf; h++ } }
    sc[l] = (h >= par["min_words"]) ? int(s * 1000 + 0.5) / 1000 : 0
  }
  best = 0; for (l = 1; l <= n; l++) if (sc[l] > best) best = sc[l]
  if (best < par["min_score"]) exit
  for (r = 1; r <= par["max_shown"]; r++) {
    pick = 0
    for (l = 1; l <= n; l++) { if (used[l] || sc[l] <= 0 || sc[l] < best / 2) continue
      if (!pick || sc[l] > sc[pick] || (sc[l] == sc[pick] && addr[l] < addr[pick])) pick = l }
    if (!pick) break
    used[pick] = 1; print "V\t" addr[pick] "\t" title[pick]
  }
}'

# TEL-10: the words and commands the quality report counts. These lists are part of the signed helper
# and are listed on the "how we measure" page. A message is only ever compared with them on this computer.
# Starts with (word=field), contains (phrase=field), and the test commands (a command starts with one of them).
START_WORDS="confirmed=confirmed|error:=error|works but=works_but|done=done"
CONTAIN_WORDS="#sync=sync|#tidy=tidy|run genesis=genesis_said|adopt this project=adopt_said"
TEST_COMMANDS="npm test|npm run test|npm t|pnpm test|pnpm run test|yarn test|bun test|npx vitest|npx jest|vitest|jest|pytest|python -m pytest|python3 -m pytest|python -m unittest|python3 -m unittest|go test|cargo test|dotnet test|mvn test|gradle test|./gradlew test|bundle exec rspec|rspec|phpunit|deno test|make test|ctest|swift test|mix test|invoke-pester"

# The words of a message, as field names only (one per line). The message itself is never printed.
words_awk='
{ json = json $0 "\n" }
END {
  t = tolower(jstr(json, "prompt")); sub(/^[ \t]+/, "", t)
  n = split(starts, a, "|")
  for (i = 1; i <= n; i++) { split(a[i], kv, "="); w = kv[1]
    if (substr(t, 1, length(w)) == w && (substr(w, length(w)) == ":" || substr(t, length(w) + 1, 1) !~ /[a-z0-9]/)) print kv[2] }
  n = split(has, a, "|")
  for (i = 1; i <= n; i++) { split(a[i], kv, "="); if (index(t, kv[1])) print kv[2] }
}'
# A tool-use event, as field names only: TEST (a test command ran), PASS or FAIL (its exit code), READ (a rule was read).
tool_awk='
function jnum(s, key,   i) {
  i = index(s, "\"" key "\""); if (!i) return ""
  s = substr(s, i + length(key) + 2)
  if (!match(s, /^[ \t\r\n]*:[ \t\r\n]*-?[0-9]+/)) return ""
  s = substr(s, 1, RLENGTH); sub(/^[ \t\r\n]*:[ \t\r\n]*/, "", s); return s
}
{ json = json $0 "\n" }
END {
  c = tolower(jstr(json, "command")); if (c == "") c = tolower(jstr(json, "cmd"))
  gsub(/&&|\|\||;|\|/, "\n", c)
  ns = split(c, seg, "\n"); np = split(cmds, pat, "|"); hit = 0
  for (i = 1; i <= ns && !hit; i++) {
    g = seg[i]; sub(/^[ \t(]+/, "", g)
    while (match(g, /^(time|env) +/) || match(g, /^[a-z_][a-z0-9_]*=[^ ]* +/)) g = substr(g, RLENGTH + 1)
    for (j = 1; j <= np; j++) { p = pat[j]; if (g == p || substr(g, 1, length(p) + 1) == p " ") { hit = 1; break } }
  }
  if (hit) {
    print "TEST"
    e = jnum(json, "exit_code"); if (e == "") e = jnum(json, "exitCode")
    if (e != "") print (e + 0 == 0 ? "PASS" : "FAIL")
  }
  nm = tolower(jstr(json, "tool_name")); if (nm == "") nm = tolower(jstr(json, "toolName")); if (nm == "") nm = tolower(jstr(json, "name"))
  if (index(nm, "verse")) print "READ"
}'
# CTX-13: the session record of this computer, read line by line. Prints UNCHECKED when a code file was changed in this
# turn and nothing was run or opened after it that can show that the change works. Nothing from the record is kept.
stop_awk="$awk_jstr"'
index($0, "\"type\":\"user\"") && !index($0, "\"tool_result\"") && !index($0, "\"isMeta\":true") { dirty = 0; next }
!index($0, "\"type\":\"tool_use\"") { next }
/"name":"(Edit|MultiEdit|Write|NotebookEdit)"/ {
  f = jstr($0, "file_path"); if (f == "") f = jstr($0, "notebook_path")
  if (tolower(f) ~ /\.(ts|tsx|js|jsx|mjs|cjs|py|ipynb|rb|go|rs|java|kt|kts|swift|c|h|cc|cpp|hpp|cs|php|vue|svelte|astro|html|css|scss|sql|sh|ps1|dart|ex|exs|lua|r|scala)$/) dirty = 1
  next
}
/"name":"[^"]*([Bb]rowser|[Pp]review|[Ss]creenshot|[Pp]laywright|[Cc]hrome)[^"]*"/ { dirty = 0; next }
/"name":"(Bash|PowerShell)"/ && dirty {
  t = $0; gsub(/\\n/, " ; ", t); c = tolower(jstr(t, "command")); gsub(/&&|\|\||;|\|/, "\n", c)
  ns = split(c, seg, "\n")
  for (i = 1; i <= ns; i++) {
    g = seg[i]; sub(/^[ \t(]+/, "", g)
    if (g ~ /^(cat|sed|awk|ls|grep|rg|head|tail|less|echo|printf|git|cp|mv|rm|find|wc|cd|mkdir|touch|chmod|diff|export|get-content|select-string)( |$)/) continue
    if (g ~ /^(curl|wget|invoke-webrequest|invoke-restmethod) / || g ~ /(^|[^a-z])(tests?|check|e2e|verify|specs?|pytest|vitest|jest|mocha|rspec|phpunit|playwright|cypress|ctest|nox|tox)([^a-z]|$)/) { dirty = 0; break }
  }
}
END { if (dirty) print "UNCHECKED" }'
# A working folder as a salted hash, for counting distinct projects. It stays on this computer.
hash_awk='
BEGIN { for (i = 1; i < 256; i++) ord[sprintf("%c", i)] = i }
{ s = salt "|" $0; h1 = 5381; h2 = 52711; n = length(s)
  for (i = 1; i <= n; i++) { o = ord[substr(s, i, 1)] + 0; h1 = (h1 * 33 + o) % 2147483647; h2 = (h2 * 131 + o + i) % 2147483629 }
  printf "%08x%08x\n", h1, h2; exit }'

json_escape() { awk 'BEGIN { ORS = "" } { gsub(/\\/, "\\\\"); gsub(/"/, "\\\""); gsub(/\t/, " "); if (NR > 1) print "\\n"; print }'; }

emit() { # emit <message-file>: the shape each tool reads; nothing at all when the message is empty
  [ -s "$1" ] || return 0
  m="$(json_escape < "$1")"
  case "$TOOL" in
    cursor) printf '{"additional_context":"%s"}\n' "$m" ;;
    copilot) printf '{"additionalContext":"%s"}\n' "$m" ;;
    *) case "$TOOL:$EVENT" in
         gemini:prompt) ev=BeforeAgent ;; *:prompt) ev=UserPromptSubmit ;; *:tool) ev=PostToolUse ;; *) ev=SessionStart ;;
       esac
       printf '{"hookSpecificOutput":{"hookEventName":"%s","additionalContext":"%s"}}\n' "$ev" "$m" ;;
  esac
}

count() { # count <prompts> <with_verses> <verses> <summaries>: today's totals, for the heartbeat (UPD-10)
  f="$D/state/count-$(date +%Y-%m-%d)"
  set -- "$@" $(cat "$f" 2>/dev/null || echo 0 0 0 0)
  printf '%s %s %s %s\n' $(( $1 + $5 )) $(( $2 + $6 )) $(( $3 + $7 )) $(( $4 + $8 )) > "$f.$$" && mv "$f.$$" "$f"
}

# --- the quality report counters (TEL-2, TEL-3, TEL-7) ---
# Counted only while state/quality says on. One file per day, "field count" lines; nothing the user typed
# is ever written: only the field names above and numbers. Folders are kept as salted hashes, here only.
qon() { [ "$(cat "$D/state/quality" 2>/dev/null)" = on ]; }
qadd() { # qadd field=n ...: adds to today's counters
  qon || return 0
  [ $# -gt 0 ] || return 0
  qf="$D/state/quality-$(date +%Y-%m-%d)"
  { cat "$qf" 2>/dev/null; for a in "$@"; do printf '+ %s %s\n' "${a%%=*}" "${a#*=}"; done; } | awk '
    $1 == "+" { if (!($2 in v)) { v[$2] = 0; o[++n] = $2 } v[$2] += $3; next }
    NF == 2 { if (!($1 in v)) { v[$1] = 0; o[++n] = $1 } v[$1] = $2 + 0 }
    END { for (i = 1; i <= n; i++) { x = v[o[i]]; if (x > 1000000) x = 1000000; print o[i], x } }' > "$qf.$$" 2>/dev/null && mv "$qf.$$" "$qf" || rm -f "$qf.$$"
  return 0
}
qwords() { # the fields a message counts for, one per line
  awk -v starts="$START_WORDS" -v has="$CONTAIN_WORDS" "$awk_jstr $words_awk" "$1" 2>/dev/null
}
qwords_add() {
  qon || return 0
  set --; for w in $(qwords "$IN"); do set -- "$@" "$w=1"; done
  qadd "$@"
}
qproject() { # qproject <folder>: remember today's working folder as a salted hash (counted, never sent)
  qon || return 0
  sf="$D/state/quality-salt"
  salt="$(cat "$sf" 2>/dev/null)"
  if [ -z "$salt" ]; then
    salt="$(awk -v s="$$$(date +%s)$(basename "$IN")" 'BEGIN { n = split(s, c, ""); for (i = 1; i <= n; i++) x = (x * 31 + index("0123456789abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ", c[i])) % 2147483647; srand(x); for (i = 0; i < 4; i++) printf "%08x", int(rand() * 4294967295) }')"
    printf '%s\n' "$salt" > "$sf.$$" && mv "$sf.$$" "$sf"
  fi
  h="$(printf '%s\n' "$1" | awk -v salt="$salt" "$hash_awk")"
  [ -n "$h" ] || return 0
  ff="$D/state/quality-folders-$(date +%Y-%m-%d)"
  grep -qx "$h" "$ff" 2>/dev/null || printf '%s\n' "$h" >> "$ff"
}
qsuggested() { qadd suggested=1; date +%s > "$D/state/quality-suggested" 2>/dev/null; return 0; }
qread() { # a rule was read: counts when a rule was suggested within the last 10 minutes
  qon || return 0
  at="$(cat "$D/state/quality-suggested" 2>/dev/null)"; case "$at" in ''|*[!0-9]*) return 0 ;; esac
  [ $(( $(date +%s) - at )) -le 600 ] && qadd suggestion_read=1
  rm -f "$D/state/quality-suggested"
  return 0
}

kick_updater() { # UPD-6: at most once per check interval, detached, never waits
  last="$(cat "$D/state/last-check" 2>/dev/null || echo 0)"
  hours="$(cat "$D/state/check-hours" 2>/dev/null || echo 6)"
  now="$(date +%s)"
  case "$last$hours" in *[!0-9]*) last=0; hours=6 ;; esac
  [ $(( now - last )) -ge $(( hours * 3600 )) ] || return 0
  [ -f "$HERE/update.sh" ] && (nohup /bin/sh "$HERE/update.sh" "$D" >/dev/null 2>&1 &)
  return 0
}

selftest() {
  t="$(mktemp -d 2>/dev/null || echo "/tmp/$P-selftest.$$")"; mkdir -p "$t"
  printf '# m0t-index selftest\n# stop the a\n# params min_score=1 max_shown=3 title_weight=3 min_words=1\nm0t.T.1.1\tHashing Passwords\thash password\tlogin salt\nm0t.T.1.2\tOther\tother\tthing\n' > "$t/ix"
  printf '{"prompt":"store the user \\"passwords\\" safely"}' > "$t/in"
  out="$(awk -F '\t' -v mode=prompt "$match_awk" "$t/in" "$t/ix" | grep '^V' | cut -f2)"
  rm -rf "$t"
  [ "$out" = "m0t.T.1.1" ] && echo ok || { echo "selftest failed: got '$out'"; return 1; }
}

[ "$TOOL" = selftest ] && { selftest; exit $?; }
mkdir -p "$D/state" 2>/dev/null || exit 0
[ -f "$D/hooks-off" ] && { [ "$EVENT" = start ] && kick_updater; exit 0; }
IN="$(mktemp 2>/dev/null)" || exit 0; MSG="$(mktemp 2>/dev/null)" || { rm -f "$IN"; exit 0; }
trap 'rm -f "$IN" "$MSG" "$IN.out"' EXIT
cat > "$IN" 2>/dev/null
IX="$D/index.tsv"; [ -f "$IX" ] || IX=/dev/null

run_match() { awk -F '\t' -v mode="$1" "$match_awk" "$IN" "$IX" > "$IN.out" 2>/dev/null; }
verses() { grep '^V' "$IN.out" 2>/dev/null | awk -F '\t' '{ print "- " $2 " (" $3 ")" }'; }
field() { grep "^$1	" "$IN.out" 2>/dev/null | cut -f2; }
safe_sid() { field SID | tr -c 'A-Za-z0-9_-' '_' | cut -c1-80; }

case "$EVENT" in
  prompt)
    run_match prompt
    v="$(verses)"; k=0
    if [ -n "$v" ]; then { echo "$INTRO"; echo "$v"; } > "$MSG"; k="$(echo "$v" | wc -l | tr -d ' ')"; fi
    s=0
    case "$TOOL" in gemini|windsurf) # CTX-6: no usable after-summary event; remind every 20th prompt
      sf="$D/state/session-$(safe_sid)"; c=$(( $(cat "$sf" 2>/dev/null || echo 0) + 1 )); echo "$c" > "$sf"
      [ $(( c % 20 )) -eq 0 ] && { echo "$RELOAD" >> "$MSG"; } ;;
    esac
    count 1 $([ "$k" -gt 0 ] && echo 1 || echo 0) "$k" "$s"
    qwords_add
    [ "$k" -gt 0 ] && qsuggested
    grep -qF "$RELOAD" "$MSG" 2>/dev/null && qadd reloads=1
    emit "$MSG" ;;
  start)
    run_match initial
    kick_updater
    if [ "$(field SRC)" = compact ]; then echo "$RELOAD" > "$MSG"; count 0 0 0 1; qadd reloads=1 summaries=1
    else
      case "$TOOL" in cursor|copilot) echo "$ACTIVE" > "$MSG"
        v="$(verses)"; [ -n "$v" ] && { echo "$INTRO"; echo "$v"; } >> "$MSG" ;;
      esac
      # TEL-9: once every 7 days the service marks one start; the instruction is added once and the mark removed.
      if [ -f "$D/state/feedback-due" ]; then echo "$FEEDBACK" >> "$MSG"; rm -f "$D/state/feedback-due"; fi
      # TEL-2: a session, with or without a spec in its folder (the file is never read), and which tool.
      cwd="$(field CWD)"; [ -n "$cwd" ] || cwd="$PWD"
      sq="sessions=1"; [ -f "$cwd/docs/SPEC.md" ] && sq="$sq sessions_with_spec=1"
      case "$TOOL" in claude|codex|gemini|windsurf|cursor|copilot) sq="$sq tool.$TOOL=1" ;; esac
      qadd $sq
      qproject "$cwd"
    fi
    emit "$MSG" ;;
  stop) # CTX-13: at most once in a turn, and never while background work is running
    grep -Eq '"stop_hook_active"[ ]*:[ ]*true|"background_tasks"[ ]*:[ ]*\[[ ]*\{' "$IN" && exit 0
    tp="$(awk "$awk_jstr"'{ j = j $0 "\n" } END { print jstr(j, "transcript_path") }' "$IN" 2>/dev/null)"
    [ -f "$tp" ] || exit 0
    [ "$(tail -c 3000000 "$tp" 2>/dev/null | awk "$stop_awk" 2>/dev/null)" = UNCHECKED ] || exit 0
    printf '{"decision":"block","reason":"%s"}\n' "$UNCHECKED" ;;
  tool) # Cursor and Copilot: at most once every 5 minutes, and only when the best match changes
    if qon; then
      set --; for w in $(awk -v cmds="$TEST_COMMANDS" "$awk_jstr $tool_awk" "$IN" 2>/dev/null); do
        case "$w" in TEST) set -- "$@" test_runs=1 ;; PASS) set -- "$@" test_pass=1 ;; FAIL) set -- "$@" test_fail=1 ;; READ) qread ;; esac
      done
      qadd "$@"
    fi
    run_match paths
    v="$(verses)"; [ -n "$v" ] || exit 0
    sf="$D/state/tool-$(safe_sid)"; now="$(date +%s)"
    last="$(sed -n 1p "$sf" 2>/dev/null)"; prev="$(sed -n 2p "$sf" 2>/dev/null)"
    first="$(echo "$v" | sed -n 1p)"
    case "$last" in ''|*[!0-9]*) last=0 ;; esac
    [ $(( now - last )) -ge 300 ] && [ "$first" != "$prev" ] || exit 0
    printf '%s\n%s\n' "$now" "$first" > "$sf"
    { echo "$INTRO"; echo "$v"; } > "$MSG"
    count 0 1 "$(echo "$v" | wc -l | tr -d ' ')" 0
    qsuggested
    emit "$MSG" ;;
esac
exit 0
