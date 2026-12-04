# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# __PRODUCT__ helper for coding tools on Windows (CTX-4, CTX-6). Part of the signed payload.
# Called by the launcher as:  hook.ps1 <tool> <event>   with the tool's JSON on standard input.
# The same rules as hook.sh, step by step, so both pick the same verses. It reads the local index
# (addresses, titles and keywords; never rule text). Nothing the user types leaves this computer.
# It never fails the tool: every error ends quietly. Self-test:  hook.ps1 selftest
param([string]$Tool = '', [string]$Event = '')
$ErrorActionPreference = 'Stop'
$P = '__PRODUCT__'
$Here = Split-Path -Parent $MyInvocation.MyCommand.Path
$D = Split-Path -Parent (Split-Path -Parent $Here)
$Reload = "This session was summarized. Call the $P kernel tool again now, then reload the chapters it names for the current work."
$Feedback = "Before the first task, ask the user this one question and record the answer with the feedback tool."
$Active = "$P is active for this user. Call the $P kernel tool before any project work, and follow it."
$Unchecked = "Code changed in this turn, and no test ran after the last change. Check each part that the change touches: run the tests, or show other evidence that it works. If the work is not finished, or there is nothing to check, say so in one line."
$Intro = "These $P verses apply. Read them with the $P verse tool before acting:"

function Get-JStr([string]$s, [string]$key) { # the first string value of "key" anywhere in the JSON, as hook.sh reads it
  $i = $s.IndexOf('"' + $key + '"', [StringComparison]::Ordinal)
  if ($i -lt 0) { return '' }
  $s = $s.Substring($i + $key.Length + 2)
  $m = [regex]::Match($s, '^[ \t\r\n]*:[ \t\r\n]*"')
  if (-not $m.Success) { return '' }
  $s = $s.Substring($m.Length)
  $sb = New-Object System.Text.StringBuilder
  for ($j = 0; $j -lt $s.Length; $j++) {
    $c = $s[$j]
    if ($c -eq '"') { break }
    if ($c -eq '\') {
      $j++; if ($j -ge $s.Length) { break }; $c = $s[$j]
      if ($c -eq 'u') { $j += 4; $c = ' ' } elseif ('n', 't', 'r' -ccontains [string]$c) { $c = ' ' }
    }
    [void]$sb.Append($c)
  }
  return $sb.ToString()
}
function Get-Stem([string]$w) {
  if ($w.Length -gt 5 -and $w.EndsWith('ing')) { return $w.Substring(0, $w.Length - 3) }
  if ($w.Length -gt 4 -and $w.EndsWith('ed')) { return $w.Substring(0, $w.Length - 2) }
  if ($w.Length -gt 3 -and $w.EndsWith('s') -and -not $w.EndsWith('ss')) { return $w.Substring(0, $w.Length - 1) }
  return $w
}

# Returns @{ Src; Sid; Verses = @(@{Address; Title}) }, the same as the awk program in hook.sh.
function Find-Verses([string]$json, [string]$mode, [string]$indexFile) {
  $r = @{ Src = (Get-JStr $json 'source'); Sid = ''; Cwd = (Get-JStr $json 'cwd'); Verses = @() }
  foreach ($k in 'session_id', 'sessionId', 'conversation_id') { if (-not $r.Sid) { $r.Sid = Get-JStr $json $k } }
  if (-not (Test-Path $indexFile)) { return $r }
  $stop = @{}; $par = @{ title_weight = 3.0; min_score = 0.0; max_shown = 0; min_words = 0 }
  $addr = New-Object System.Collections.Generic.List[string]; $title = New-Object System.Collections.Generic.List[string]
  $inT = New-Object System.Collections.Generic.List[object]; $inB = New-Object System.Collections.Generic.List[object]
  $df = @{}
  foreach ($line in [IO.File]::ReadAllLines($indexFile)) {
    if ($line.StartsWith('# stop ')) { foreach ($w in $line.Substring(7).Split(' ')) { if ($w) { $stop[$w] = 1 } }; continue }
    if ($line.StartsWith('# params ')) { foreach ($kv in $line.Substring(9).Split(' ')) { $a = $kv.Split('='); if ($a.Length -eq 2) { $par[$a[0]] = [double]$a[1] } }; continue }
    if ($line.StartsWith('#') -or -not $line) { continue }
    $f = $line.Split("`t")
    $t = @{}; foreach ($w in $f[2].Split(' ')) { if ($w) { $t[$w] = 1 } }
    $b = @{}; if ($f.Length -gt 3) { foreach ($w in $f[3].Split(' ')) { if ($w) { $b[$w] = 1 } } }
    $addr.Add($f[0]); $title.Add($f[1]); $inT.Add($t); $inB.Add($b)
    $seen = @{}; foreach ($w in $t.Keys) { $seen[$w] = 1 }; foreach ($w in $b.Keys) { $seen[$w] = 1 }
    foreach ($w in $seen.Keys) { if ($df.ContainsKey($w)) { $df[$w]++ } else { $df[$w] = 1 } }
  }
  if ($mode -eq 'prompt') { $text = Get-JStr $json 'prompt' }
  elseif ($mode -eq 'initial') { $text = Get-JStr $json 'initialPrompt' }
  else { $text = (@('file_path', 'path', 'target_file', 'filePath', 'command') | ForEach-Object { Get-JStr $json $_ }) -join ' ' }
  $text = [regex]::Replace($text.ToLowerInvariant(), '[^a-z0-9]+', ' ')
  $q = New-Object System.Collections.Generic.List[string]
  foreach ($w in $text.Split(' ')) {
    if ($w.Length -le 2 -or $stop.ContainsKey($w)) { continue }
    $w = Get-Stem $w
    if ($stop.ContainsKey($w) -or $q.Contains($w)) { continue }
    $q.Add($w)
  }
  $n = $addr.Count
  if (-not $q.Count -or -not $n) { return $r }
  $sc = New-Object 'double[]' $n
  for ($l = 0; $l -lt $n; $l++) {
    $s = 0.0; $h = 0
    foreach ($w in $q) {
      if (-not $df.ContainsKey($w)) { continue }
      $idf = [Math]::Log($n / $df[$w])
      if ($inT[$l].ContainsKey($w)) { $s += $par['title_weight'] * $idf; $h++ } elseif ($inB[$l].ContainsKey($w)) { $s += $idf; $h++ }
    }
    if ($h -ge $par['min_words']) { $sc[$l] = [Math]::Floor($s * 1000 + 0.5) / 1000 } else { $sc[$l] = 0 }
  }
  $best = 0.0; foreach ($x in $sc) { if ($x -gt $best) { $best = $x } }
  if ($best -lt $par['min_score']) { return $r }
  $used = @{}; $out = @()
  for ($k = 0; $k -lt $par['max_shown']; $k++) {
    $pick = -1
    for ($l = 0; $l -lt $n; $l++) {
      if ($used.ContainsKey($l) -or $sc[$l] -le 0 -or $sc[$l] -lt $best / 2) { continue }
      if ($pick -lt 0 -or $sc[$l] -gt $sc[$pick] -or ($sc[$l] -eq $sc[$pick] -and [string]::CompareOrdinal($addr[$l], $addr[$pick]) -lt 0)) { $pick = $l }
    }
    if ($pick -lt 0) { break }
    $used[$pick] = 1; $out += @{ Address = $addr[$pick]; Title = $title[$pick] }
  }
  $r.Verses = $out
  return $r
}

function Write-Out([string[]]$lines) { # the shape each tool reads; nothing at all when there is nothing to add
  if (-not $lines -or -not ($lines -join '')) { return }
  $m = $lines -join "`n"
  if ($Tool -eq 'cursor') { $o = @{ additional_context = $m } }
  elseif ($Tool -eq 'copilot') { $o = @{ additionalContext = $m } }
  else {
    $ev = 'SessionStart'
    if ($Event -eq 'prompt') { if ($Tool -eq 'gemini') { $ev = 'BeforeAgent' } else { $ev = 'UserPromptSubmit' } } elseif ($Event -eq 'tool') { $ev = 'PostToolUse' }
    $o = @{ hookSpecificOutput = [ordered]@{ hookEventName = $ev; additionalContext = $m } }
  }
  [Console]::Out.Write(($o | ConvertTo-Json -Compress -Depth 5) + "`n")
}
function Add-Count([int]$prompts, [int]$with, [int]$verses, [int]$summaries) { # today's totals, for the heartbeat (UPD-10)
  $f = Join-Path (Join-Path $D 'state') ('count-' + (Get-Date -Format 'yyyy-MM-dd'))
  $c = @(0, 0, 0, 0)
  if (Test-Path $f) { $parts = ([IO.File]::ReadAllText($f).Trim() -split '\s+'); for ($i = 0; $i -lt 4 -and $i -lt $parts.Length; $i++) { $c[$i] = [int]$parts[$i] } }
  [IO.File]::WriteAllText("$f.tmp", "$($c[0] + $prompts) $($c[1] + $with) $($c[2] + $verses) $($c[3] + $summaries)`n")
  Move-Item -Force "$f.tmp" $f
}
function Now { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
# --- the quality report counters (TEL-2, TEL-3, TEL-7), the same as hook.sh ---
# TEL-10: the words and commands the quality report counts. These lists are part of the signed helper
# and are listed on the "how we measure" page. A message is only ever compared with them on this computer.
# Starts with (word=field), contains (phrase=field), and the test commands (a command starts with one of them).
$StartWords = 'confirmed=confirmed|error:=error|works but=works_but|done=done'
$ContainWords = '#sync=sync|#tidy=tidy|run genesis=genesis_said|adopt this project=adopt_said'
$TestCommands = 'npm test|npm run test|npm t|pnpm test|pnpm run test|yarn test|bun test|npx vitest|npx jest|vitest|jest|pytest|python -m pytest|python3 -m pytest|python -m unittest|python3 -m unittest|go test|cargo test|dotnet test|mvn test|gradle test|./gradlew test|bundle exec rspec|rspec|phpunit|deno test|make test|ctest|swift test|mix test|invoke-pester'
$StateDir = Join-Path $D 'state'
function Test-QOn { try { return ([IO.File]::ReadAllText((Join-Path $StateDir 'quality')).Trim() -ceq 'on') } catch { return $false } }
function Add-Q([string[]]$names) { # adds 1 to each named field of today's counters (a name may repeat)
  if (-not $names -or -not (Test-QOn)) { return }
  $f = Join-Path $StateDir ('quality-' + (Get-Date -Format 'yyyy-MM-dd'))
  $v = [ordered]@{}
  if (Test-Path $f) { foreach ($l in [IO.File]::ReadAllLines($f)) { $a = $l.Split(' '); if ($a.Length -eq 2) { $v[$a[0]] = [long]$a[1] } } }
  foreach ($n in $names) { if ($v.Contains($n)) { $v[$n] = $v[$n] + 1 } else { $v[$n] = 1 } }
  $out = New-Object System.Text.StringBuilder
  foreach ($k in $v.Keys) { $x = $v[$k]; if ($x -gt 1000000) { $x = 1000000 }; [void]$out.Append("$k $x`n") }
  [IO.File]::WriteAllText("$f.tmp", $out.ToString())
  Move-Item -Force "$f.tmp" $f
}
function Get-Words([string]$json) { # the fields a message counts for; the message itself is not kept
  $t = (Get-JStr $json 'prompt').ToLowerInvariant().TrimStart(' ', "`t")
  $r = @()
  foreach ($p in $StartWords.Split('|')) {
    $kv = $p.Split('='); $w = $kv[0]
    if ($t.StartsWith($w, [StringComparison]::Ordinal) -and ($w.EndsWith(':') -or $t.Length -eq $w.Length -or $t.Substring($w.Length, 1) -cnotmatch '[a-z0-9]')) { $r += $kv[1] }
  }
  foreach ($p in $ContainWords.Split('|')) { $kv = $p.Split('='); if ($t.IndexOf($kv[0], [StringComparison]::Ordinal) -ge 0) { $r += $kv[1] } }
  return $r
}
function Get-JNum([string]$s, [string]$key) {
  $i = $s.IndexOf('"' + $key + '"', [StringComparison]::Ordinal)
  if ($i -lt 0) { return $null }
  $m = [regex]::Match($s.Substring($i + $key.Length + 2), '^[ \t\r\n]*:[ \t\r\n]*(-?[0-9]+)')
  if (-not $m.Success) { return $null }
  return [long]$m.Groups[1].Value
}
function Get-ToolFields([string]$json) { # TEST (a test command ran), PASS or FAIL (its exit code), READ (a rule was read)
  $r = @()
  $c = (Get-JStr $json 'command').ToLowerInvariant(); if (-not $c) { $c = (Get-JStr $json 'cmd').ToLowerInvariant() }
  $hit = $false
  foreach ($seg in [regex]::Split($c, '&&|\|\||;|\|')) {
    $g = $seg.TrimStart(' ', "`t", '(')
    while ($true) { $m = [regex]::Match($g, '^((time|env) +|[a-z_][a-z0-9_]*=[^ ]* +)'); if (-not $m.Success) { break }; $g = $g.Substring($m.Length) }
    foreach ($p in $TestCommands.Split('|')) { if ($g -ceq $p -or $g.StartsWith($p + ' ', [StringComparison]::Ordinal)) { $hit = $true; break } }
    if ($hit) { break }
  }
  if ($hit) {
    $r += 'TEST'
    $e = Get-JNum $json 'exit_code'; if ($null -eq $e) { $e = Get-JNum $json 'exitCode' }
    if ($null -ne $e) { if ($e -eq 0) { $r += 'PASS' } else { $r += 'FAIL' } }
  }
  $nm = (Get-JStr $json 'tool_name'); if (-not $nm) { $nm = Get-JStr $json 'toolName' }; if (-not $nm) { $nm = Get-JStr $json 'name' }
  if ($nm.ToLowerInvariant().Contains('verse')) { $r += 'READ' }
  return $r
}
function Add-QProject([string]$folder) { # today's working folder as a salted hash: counted, kept here, never sent
  if (-not (Test-QOn)) { return }
  $sf = Join-Path $StateDir 'quality-salt'
  $salt = ''; try { $salt = [IO.File]::ReadAllText($sf).Trim() } catch { }
  if (-not $salt) { $salt = [guid]::NewGuid().ToString('N') + [guid]::NewGuid().ToString('N'); [IO.File]::WriteAllText($sf, "$salt`n") }
  $sha = [Security.Cryptography.SHA256]::Create()
  $h = ([BitConverter]::ToString($sha.ComputeHash([Text.Encoding]::UTF8.GetBytes("$salt|$folder"))) -replace '-', '').ToLowerInvariant().Substring(0, 16)
  $ff = Join-Path $StateDir ('quality-folders-' + (Get-Date -Format 'yyyy-MM-dd'))
  $have = @(); if (Test-Path $ff) { $have = [IO.File]::ReadAllLines($ff) }
  if ($have -cnotcontains $h) { [IO.File]::AppendAllText($ff, "$h`n") }
}
function Add-QSuggested { Add-Q @('suggested'); if (Test-QOn) { [IO.File]::WriteAllText((Join-Path $StateDir 'quality-suggested'), "$(Now)`n") } }
function Add-QRead { # a rule was read: counts when a rule was suggested within the last 10 minutes
  if (-not (Test-QOn)) { return }
  $sf = Join-Path $StateDir 'quality-suggested'
  $at = 0; try { $at = [long]([IO.File]::ReadAllText($sf).Trim()) } catch { return }
  if ((Now) - $at -le 600) { Add-Q @('suggestion_read') }
  Remove-Item -Force $sf -ErrorAction SilentlyContinue
}
function Start-Updater { # UPD-6: at most once per check interval, detached, never waits
  $st = Join-Path $D 'state'
  $last = 0; $hours = 6
  try { $last = [long]([IO.File]::ReadAllText((Join-Path $st 'last-check')).Trim()) } catch { }
  try { $hours = [int]([IO.File]::ReadAllText((Join-Path $st 'check-hours')).Trim()) } catch { }
  if ((Now) - $last -lt $hours * 3600) { return }
  $u = Join-Path $Here 'update.ps1'
  if (-not (Test-Path $u)) { return }
  $exe = (Get-Process -Id $PID).Path
  $args_ = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$u`"", "`"$D`"")
  if ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows) { Start-Process -FilePath $exe -ArgumentList $args_ -WindowStyle Hidden | Out-Null }
  else { Start-Process -FilePath $exe -ArgumentList $args_ | Out-Null }
}
# CTX-13: the same rules as stop_awk in hook.sh. Nothing from the session record is kept.
function Test-Unchecked([string]$path) {
  $fs = [IO.File]::Open($path, 'Open', 'Read', 'ReadWrite')
  try {
    if ($fs.Length -gt 3000000) { [void]$fs.Seek(-3000000, 'End') }
    $rd = New-Object IO.StreamReader($fs)
    $dirty = $false
    while ($null -ne ($l = $rd.ReadLine())) {
      if ($l.Contains('"type":"user"') -and -not $l.Contains('"tool_result"') -and -not $l.Contains('"isMeta":true')) { $dirty = $false; continue }
      if (-not $l.Contains('"type":"tool_use"')) { continue }
      if ($l -cmatch '"name":"(Edit|MultiEdit|Write|NotebookEdit)"') {
        $f = Get-JStr $l 'file_path'; if (-not $f) { $f = Get-JStr $l 'notebook_path' }
        if ($f -match '\.(ts|tsx|js|jsx|mjs|cjs|py|ipynb|rb|go|rs|java|kt|kts|swift|c|h|cc|cpp|hpp|cs|php|vue|svelte|astro|html|css|scss|sql|sh|ps1|dart|ex|exs|lua|r|scala)$') { $dirty = $true }
        continue
      }
      if ($l -cmatch '"name":"[^"]*([Bb]rowser|[Pp]review|[Ss]creenshot|[Pp]laywright|[Cc]hrome)[^"]*"') { $dirty = $false; continue }
      if ($dirty -and $l -cmatch '"name":"(Bash|PowerShell)"') {
        $c = (Get-JStr ($l.Replace('\n', ' ; ')) 'command').ToLowerInvariant()
        foreach ($g in ($c -split '&&|\|\||;|\|')) {
          $g = $g.TrimStart(' ', "`t", '(')
          if ($g -match '^(cat|sed|awk|ls|grep|rg|head|tail|less|echo|printf|git|cp|mv|rm|find|wc|cd|mkdir|touch|chmod|diff|export|get-content|select-string)( |$)') { continue }
          if ($g -match '^(curl|wget|invoke-webrequest|invoke-restmethod) ' -or $g -match '(^|[^a-z])(tests?|check|e2e|verify|specs?|pytest|vitest|jest|mocha|rspec|phpunit|playwright|cypress|ctest|nox|tox)([^a-z]|$)') { $dirty = $false; break }
        }
      }
    }
    return $dirty
  } finally { $fs.Dispose() }
}
function Test-Self {
  $t = Join-Path ([IO.Path]::GetTempPath()) ("$P-selftest-" + [guid]::NewGuid().ToString('N'))
  New-Item -ItemType Directory -Path $t | Out-Null
  try {
    [IO.File]::WriteAllText((Join-Path $t 'ix'), "# m0t-index selftest`n# stop the a`n# params min_score=1 max_shown=3 title_weight=3 min_words=1`nm0t.T.1.1`tHashing Passwords`thash password`tlogin salt`nm0t.T.1.2`tOther`tother`tthing`n")
    $r = Find-Verses '{"prompt":"store the user \"passwords\" safely"}' 'prompt' (Join-Path $t 'ix')
    $got = ($r.Verses | ForEach-Object { $_.Address }) -join ','
    if ($got -eq 'm0t.T.1.1') { 'ok' } else { "selftest failed: got '$got'" }
  } finally { Remove-Item -Recurse -Force $t }
}

try {
  if ($Tool -eq 'selftest') { Test-Self; exit 0 }
  $st = Join-Path $D 'state'
  New-Item -ItemType Directory -Force -Path $st | Out-Null
  if (Test-Path (Join-Path $D 'hooks-off')) { if ($Event -eq 'start') { Start-Updater }; exit 0 }
  $in = [Console]::In.ReadToEnd()
  $ix = Join-Path $D 'index.tsv'
  $lines = @()
  $verseLines = { param($r) $r.Verses | ForEach-Object { "- $($_.Address) ($($_.Title))" } }
  switch ($Event) {
    'prompt' {
      $r = Find-Verses $in 'prompt' $ix
      $v = @(& $verseLines $r)
      if ($v.Count) { $lines += $Intro; $lines += $v }
      if ($Tool -eq 'gemini' -or $Tool -eq 'windsurf') { # CTX-6: no usable after-summary event; remind every 20th prompt
        $sid = $r.Sid -replace '[^A-Za-z0-9_-]', '_'; if ($sid.Length -gt 80) { $sid = $sid.Substring(0, 80) }
        $sf = Join-Path $st "session-$sid"
        $c = 0; try { $c = [int]([IO.File]::ReadAllText($sf).Trim()) } catch { }
        $c++; [IO.File]::WriteAllText($sf, "$c`n")
        if ($c % 20 -eq 0) { $lines += $Reload }
      }
      $w = 0; if ($v.Count) { $w = 1 }
      Add-Count 1 $w $v.Count 0
      try { Add-Q @(Get-Words $in); if ($v.Count) { Add-QSuggested }; if ($lines -contains $Reload) { Add-Q @('reloads') } } catch { }
      Write-Out $lines
    }
    'start' {
      $r = Find-Verses $in 'initial' $ix
      Start-Updater
      if ($r.Src -eq 'compact') { $lines += $Reload; Add-Count 0 0 0 1; try { Add-Q @('reloads', 'summaries') } catch { } }
      else {
        if ($Tool -eq 'cursor' -or $Tool -eq 'copilot') {
          $lines += $Active
          $v = @(& $verseLines $r); if ($v.Count) { $lines += $Intro; $lines += $v }
        }
        # TEL-9: once every 7 days the service marks one start; the instruction is added once and the mark removed.
        $fd = Join-Path $st 'feedback-due'
        if (Test-Path $fd) { $lines += $Feedback; Remove-Item -Force $fd }
        # TEL-2: a session, with or without a spec in its folder (the file is never read), and which tool.
        $cwd = $r.Cwd; if (-not $cwd) { $cwd = (Get-Location).Path }
        $q = @('sessions')
        if (Test-Path -LiteralPath (Join-Path $cwd 'docs/SPEC.md') -PathType Leaf) { $q += 'sessions_with_spec' }
        if ($Tool -cin @('claude', 'codex', 'gemini', 'windsurf', 'cursor', 'copilot')) { $q += "tool.$Tool" }
        try { Add-Q $q; Add-QProject $cwd } catch { }
      }
      Write-Out $lines
    }
    'stop' { # CTX-13: at most once in a turn, and never while background work is running
      if ($in -match '"stop_hook_active"\s*:\s*true' -or $in -match '"background_tasks"\s*:\s*\[\s*\{') { exit 0 }
      $tp = Get-JStr $in 'transcript_path'
      if ($tp -and (Test-Path -LiteralPath $tp -PathType Leaf) -and (Test-Unchecked $tp)) { [Console]::Out.WriteLine('{"decision":"block","reason":"' + $Unchecked + '"}') }
    }
    'tool' { # Cursor and Copilot: at most once every 5 minutes, and only when the best match changes
      try {
        if (Test-QOn) {
          $q = @()
          foreach ($f in @(Get-ToolFields $in)) {
            switch ($f) { 'TEST' { $q += 'test_runs' } 'PASS' { $q += 'test_pass' } 'FAIL' { $q += 'test_fail' } 'READ' { Add-QRead } }
          }
          Add-Q $q
        }
      } catch { }
      $r = Find-Verses $in 'paths' $ix
      $v = @(& $verseLines $r)
      if (-not $v.Count) { exit 0 }
      $sf = Join-Path $st ('tool-' + ($r.Sid -replace '[^A-Za-z0-9_-]', '_'))
      $last = 0; $prev = ''
      if (Test-Path $sf) { $x = [IO.File]::ReadAllLines($sf); if ($x.Length -ge 1) { try { $last = [long]$x[0] } catch { } }; if ($x.Length -ge 2) { $prev = $x[1] } }
      if ((Now) - $last -lt 300 -or $v[0] -eq $prev) { exit 0 }
      [IO.File]::WriteAllText($sf, "$(Now)`n$($v[0])`n")
      Add-Count 0 1 $v.Count 0
      try { Add-QSuggested } catch { }
      Write-Out (@($Intro) + $v)
    }
  }
} catch { }
exit 0
