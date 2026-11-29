# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# __PRODUCT__ updater for Windows (UPD-6..8, UPD-10, UPD-14..18). Part of the signed helper
# release; the installer also keeps a copy beside the launcher for the first run.
#   update.ps1 <state-folder> [-Now]
#   update.ps1 <state-folder> -Report   prints the report the next check would send (TEL-4), sends nothing
#   update.ps1 <state-folder> -Mine     prints the person's own numbers from the local counters (TEL-4)
# It asks the service which helper update this machine should have and checks it before anything
# changes: with the two root keys on this computer, the root-signed key list, then a release key
# from that list that is not past its end date, the signature, the manifest number and the
# manifest end date; without them (a computer installed before the two-level keys), the old
# single key. Then it downloads each file with a size limit, checks every hash, runs the new
# helper's self-test and switches one pointer; the previous helper stays. Any refusal changes
# nothing on disk, keeps the current helper running and is reported; the next check tries again.
# It also fetches the signed index, repairs the setup after a switch (and once a day), and
# reports versions and daily counts. Never prompt text.
# With the quality report on (TEL-1), the report also carries the daily counts the helper kept on this
# computer (TEL-2, TEL-3): fixed fields and numbers, never text. Every report sent with them is appended to
# state/quality-sent.log with its date (TEL-5). When the service says off, the counters are deleted (TEL-7).
param([string]$D = '', [switch]$Now, [switch]$Report, [switch]$Mine)
$ErrorActionPreference = 'Stop'
$BaseUrl = '__BASE_URL__'
$P = '__PRODUCT__'
$RootKey1 = '__UPDATE_ROOT_KEY_1__'
$RootKey2 = '__UPDATE_ROOT_KEY_2__'
if (-not $D -or -not (Test-Path (Join-Path $D 'device'))) { exit 0 }
[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12
$St = Join-Path $D 'state'; $Pl = Join-Path $D 'payload'
New-Item -ItemType Directory -Force -Path $St, $Pl | Out-Null
$Utf8 = New-Object System.Text.UTF8Encoding $false
function Epoch { return [DateTimeOffset]::UtcNow.ToUnixTimeSeconds() }
function ReadText($f, $def) { try { return [IO.File]::ReadAllText($f, $Utf8).Trim() } catch { return $def } }
function ReadRaw($f) { try { return [IO.File]::ReadAllText($f, $Utf8) } catch { return $null } }
function Write-Atom([string]$path, [string]$text) {
  $tmp = "$path.tmp.$PID"
  [IO.File]::WriteAllText($tmp, $text, $Utf8)
  Move-Item -Force $tmp $path
}
function Write-PemFile([string]$b64, [string]$file) {
  $wrapped = ($b64 -split '(.{64})' | Where-Object { $_ }) -join "`n"
  Write-Atom $file "-----BEGIN PUBLIC KEY-----`n$wrapped`n-----END PUBLIC KEY-----`n"
}
function Read-PemB64([string]$file) {
  $raw = ReadRaw $file
  if ($null -eq $raw) { return '' }
  return ($raw -replace '-----[A-Z ]+-----', '' -replace '\s', '')
}
# --- the report body: one function builds what is sent and what -Report prints (TEL-4) ---
function Test-QOn { return ((ReadText (Join-Path $St 'quality') '') -ceq 'on') }
$QFields = 'sessions', 'sessions_with_spec', 'confirmed', 'error', 'works_but', 'done', 'sync', 'tidy', 'genesis_said', 'adopt_said', 'suggested', 'suggestion_read', 'test_runs', 'test_pass', 'test_fail', 'summaries', 'reloads'
function Get-QDayFiles { # the quality days, at most 14, oldest first
  return @(Get-ChildItem $St -File -ErrorAction SilentlyContinue | Where-Object { $_.Name -cmatch '^quality-\d{4}-\d{2}-\d{2}$' } | Sort-Object Name | Select-Object -Last 14)
}
# Only the fixed TEL-2 fields and the tools counts are read from a counter file; any other line is ignored.
function Get-QualityDays {
  if (-not (Test-QOn)) { return @() }
  $days = @()
  foreach ($f in (Get-QDayFiles)) {
    $day = $f.Name.Substring(8)
    $v = @{}; $tools = [ordered]@{}
    foreach ($l in @(try { [IO.File]::ReadAllLines($f.FullName, $Utf8) } catch { @() })) {
      $a = $l.Split(' ')
      if ($a.Length -ne 2 -or $a[1] -cnotmatch '^[0-9]{1,18}$') { continue }
      $x = [long]$a[1]; if ($x -gt 1000000) { $x = 1000000 }
      if ($QFields -ccontains $a[0]) { $v[$a[0]] = $x }
      elseif ($a[0] -cmatch '^tool\.[a-z0-9-]{1,30}$' -and $tools.Count -lt 10 -and -not $tools.Contains($a[0].Substring(5))) { $tools[$a[0].Substring(5)] = $x }
    }
    $pf = Join-Path $St "quality-folders-$day"
    $pr = 0; try { $pr = @([IO.File]::ReadAllLines($pf, $Utf8) | Where-Object { $_ -ne '' }).Count } catch { }
    if ($pr -gt 1000000) { $pr = 1000000 }
    $o = [ordered]@{ day = $day }
    foreach ($n in $QFields) { if ($v.ContainsKey($n)) { $o[$n] = [long]$v[$n] } else { $o[$n] = 0 } }
    $o['projects'] = $pr
    $o['tools'] = $tools
    $days += , $o
  }
  return $days
}
# What the next report sends: @{ Body; Quality } (Quality is the quality array as sent, or '' when none is sent).
function Get-ReportBody([string]$result) {
  $today = Get-Date -Format 'yyyy-MM-dd'
  $counts = @()
  $cf = @(Get-ChildItem $St -File | Where-Object { $_.Name -match '^count-\d{4}-\d{2}-\d{2}$' } | Sort-Object Name | Select-Object -Last 14)
  foreach ($f in $cf) {
    $c = @(0, 0, 0, 0); $parts = ([IO.File]::ReadAllText($f.FullName, $Utf8).Trim() -split '\s+')
    for ($i = 0; $i -lt 4 -and $i -lt $parts.Length; $i++) { $c[$i] = [int]$parts[$i] }
    $counts += [ordered]@{ day = $f.Name.Substring(6); prompts = $c[0]; with_verses = $c[1]; verses = $c[2]; summaries = $c[3] }
  }
  $hooks = (ReadText (Join-Path $D 'hooks-registered') '') -replace '[^a-z0-9,-]', ''
  $ver = (ReadText (Join-Path $Pl 'current') 'none') -replace '[^0-9A-Za-z.-]', ''
  if (-not $ver) { $ver = 'none' }
  $res = ($result -replace '[^ -~]', '' -replace '["\\]', ''); if ($res.Length -gt 200) { $res = $res.Substring(0, 200) }
  $body = [ordered]@{ payload = $ver; result = $res; hooks = $hooks; counts = @($counts) }
  $q = @(Get-QualityDays)
  if ($q.Count) { $body['quality'] = $q }
  $json = $body | ConvertTo-Json -Depth 6 -Compress
  $qj = ''; if ($q.Count -and $json -cmatch ',"quality":(\[.*\])\}$') { $qj = $Matches[1] }
  return @{ Body = $json; Quality = $qj; CountFiles = $cf; Today = $today }
}
# status --mine: the person's own numbers, from the local counters only. It works with the report off.
function Show-Mine {
  $t = @{}
  foreach ($f in (Get-QDayFiles)) {
    foreach ($l in @(try { [IO.File]::ReadAllLines($f.FullName, $Utf8) } catch { @() })) {
      $a = $l.Split(' '); if ($a.Length -eq 2 -and $a[1] -cmatch '^[0-9]{1,18}$') { if ($t.ContainsKey($a[0])) { $t[$a[0]] += [long]$a[1] } else { $t[$a[0]] = [long]$a[1] } }
    }
  }
  $g = { param($n) if ($t.ContainsKey($n)) { return [long]$t[$n] } else { return [long]0 } }
  $out = @()
  if (-not (Test-QOn)) { $out += 'The quality report is off, so nothing is counted on this computer.' }
  $r = (& $g 'confirmed') + (& $g 'error') + (& $g 'works_but')
  $out += 'Your numbers on this computer, the last 14 days at most:'
  $out += '  Sessions:          ' + (& $g 'sessions')
  if ($r -gt 0) { $out += '  First-time-right:  ' + [long][Math]::Floor((& $g 'confirmed') * 100 / $r + 0.5) + '% (' + (& $g 'confirmed') + ' of ' + $r + ' answers)' }
  else { $out += '  First-time-right:  not enough answers yet' }
  $out += '  Test runs:         ' + (& $g 'test_runs') + ' (' + (& $g 'test_pass') + ' passed, ' + (& $g 'test_fail') + ' failed)'
  [Console]::Out.Write((($out -join "`n") + "`n"))
}
if ($Report) { [Console]::Out.Write((Get-ReportBody 'ok').Body + "`n"); exit 0 }
if ($Mine) { Show-Mine; exit 0 }

$Exe = (Get-Process -Id $PID).Path

$key = ''
foreach ($l in [IO.File]::ReadAllLines((Join-Path $D 'device'), $Utf8)) { if ($l -match '^DEVICE_KEY=([A-Za-z0-9_-]+)$') { $key = $Matches[1] } }
if (-not $key) { exit 0 }
$hours = 6; try { $hours = [int](ReadText (Join-Path $St 'check-hours') '6') } catch { }
$last = 0; try { $last = [long](ReadText (Join-Path $St 'last-check') '0') } catch { }
if (-not $Now -and (Epoch) - $last -lt $hours * 3600) { exit 0 }

# One run at a time; a lock older than an hour is from a run that died.
$Lock = Join-Path $St 'update.lock'
if (Test-Path $Lock) { if ((Get-Item $Lock).LastWriteTime -lt (Get-Date).AddHours(-1)) { Remove-Item -Recurse -Force $Lock } else { exit 0 } }
try { New-Item -ItemType Directory -Path $Lock -ErrorAction Stop | Out-Null } catch { exit 0 }
$Tmp = Join-Path $Lock 'work'; New-Item -ItemType Directory -Path $Tmp | Out-Null
$Result = 'ok'
$Clock = ''
$Cap = 5242880
try {
  Write-Atom (Join-Path $St 'last-check') "$(Epoch)`n"
  $Headers = @{ Authorization = "Bearer $key" }
  $SpkiPrefix = [byte[]](0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x02, 0x01, 0x06, 0x08, 0x2a, 0x86, 0x48, 0xce, 0x3d, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04)

  function From-B64([string]$s) {
    if (-not $s) { return $null }
    try { return [Convert]::FromBase64String($s) } catch { return $null }
  }
  function Test-Spki([string]$b64) {
    if (-not $b64 -or $b64.Length -ne 124 -or ($b64 -cnotmatch '^[A-Za-z0-9+/]+=*$')) { return $false }
    $der = From-B64 $b64
    if ($null -eq $der -or $der.Length -ne 91) { return $false }
    if ([Convert]::ToBase64String($der) -cne $b64) { return $false }
    for ($i = 0; $i -lt 27; $i++) { if ($der[$i] -ne $SpkiPrefix[$i]) { return $false } }
    return $true
  }
  function Get-KeyId([string]$b64) {
    $der = From-B64 $b64
    if ($null -eq $der) { return '' }
    $s = [Security.Cryptography.SHA256]::Create()
    try {
      $h = $s.ComputeHash($der)
      return (($h[0..7] | ForEach-Object { $_.ToString('x2') }) -join '')
    } finally { $s.Dispose() }
  }
  function Get-Sha([string]$f) {
    $s = [Security.Cryptography.SHA256]::Create()
    $fs = [IO.File]::OpenRead($f)
    try { return (($s.ComputeHash($fs) | ForEach-Object { $_.ToString('x2') }) -join '') } finally { $fs.Dispose(); $s.Dispose() }
  }
  function Test-Sig([string]$spkiB64, [byte[]]$data, [string]$sigB64) { # .NET: raw r||s signature (IEEE P1363) over SHA-256
    if (-not (Test-Spki $spkiB64) -or -not $sigB64) { return $false }
    $sig = From-B64 $sigB64
    if ($null -eq $sig -or $sig.Length -ne 64) { return $false }
    $spki = [Convert]::FromBase64String($spkiB64)
    $q = $spki[27..90]
    $ep = New-Object System.Security.Cryptography.ECParameters
    $ep.Curve = [System.Security.Cryptography.ECCurve+NamedCurves]::nistP256
    $pt = New-Object System.Security.Cryptography.ECPoint
    $pt.X = [byte[]]$q[0..31]; $pt.Y = [byte[]]$q[32..63]; $ep.Q = $pt
    $ec = [System.Security.Cryptography.ECDsa]::Create()
    try {
      $ec.ImportParameters($ep)
      return $ec.VerifyData($data, $sig, [System.Security.Cryptography.HashAlgorithmName]::SHA256)
    } catch { return $false } finally { $ec.Dispose() }
  }
  function Get-UrlCapped([string]$path, [string]$out) { # 0 ok, 1 transfer error, 2 over cap
    try {
      $req = [System.Net.WebRequest]::Create("$BaseUrl$path")
      $req.Method = 'GET'
      $req.Timeout = 60000
      $req.Headers.Add('Authorization', "Bearer $key")
      $resp = $req.GetResponse()
      try {
        if ($resp.ContentLength -gt $Cap) { return 2 }
        $stream = $resp.GetResponseStream()
        $fs = [IO.File]::Create($out)
        try {
          $buf = New-Object byte[] 65536
          $total = 0
          while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
            $total += $n
            if ($total -gt $Cap) { return 2 }
            $fs.Write($buf, 0, $n)
          }
        } finally { $fs.Dispose(); $stream.Dispose() }
      } finally { $resp.Close() }
      return 0
    } catch { return 1 }
  }
  function Get-ManifestText([string]$out) {
    $req = [System.Net.WebRequest]::Create("$BaseUrl/api/update/manifest")
    $req.Method = 'GET'
    $req.Timeout = 60000
    $req.Headers.Add('Authorization', "Bearer $key")
    $resp = $req.GetResponse()
    try {
      if ($resp.ContentLength -gt $Cap) { throw 'oversize manifest' }
      $srv = $resp.Headers['Date']
      $stream = $resp.GetResponseStream()
      $fs = [IO.File]::Create($out)
      try {
        $buf = New-Object byte[] 65536
        $total = 0
        while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
          $total += $n
          if ($total -gt $Cap) { throw 'oversize manifest' }
          $fs.Write($buf, 0, $n)
        }
      } finally { $fs.Dispose(); $stream.Dispose() }
      return $srv
    } finally { $resp.Close() }
  }

  $r1Path = Join-Path $D 'root1.pem'; $r2Path = Join-Path $D 'root2.pem'; $oldPath = Join-Path $D 'payload.pem'
  $ListPath = Join-Path $St 'keys.list'
  $KeysSeqPath = Join-Path $St 'keys.seq'
  $ManSeqPath = Join-Path $St 'manifest.seq'
  $RootStage = Join-Path $St 'roots.stage'
  $RootCommit = Join-Path $St 'roots.commit'

  function Remove-RootTmps {
    foreach ($pat in @('root1.pem.tmp.*', 'root2.pem.tmp.*')) {
      Get-ChildItem -LiteralPath $D -Filter $pat -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }
    foreach ($pat in @('keys.list.tmp.*', 'keys.seq.tmp.*')) {
      Get-ChildItem -LiteralPath $St -Filter $pat -File -ErrorAction SilentlyContinue | Remove-Item -Force -ErrorAction SilentlyContinue
    }
  }
  # Apply a committed root-key replacement idempotently, keeping RootCommit intact until all 4 files land.
  function Invoke-RootCommit {
    if (-not (Test-Path -LiteralPath $RootCommit -PathType Container)) { return }
    $fR1 = Join-Path $RootCommit 'root1.pem'
    $fR2 = Join-Path $RootCommit 'root2.pem'
    $fKl = Join-Path $RootCommit 'keys.list'
    $fKs = Join-Path $RootCommit 'keys.seq'
    foreach ($f in @($fR1, $fR2, $fKl, $fKs)) {
      if (-not (Test-Path -LiteralPath $f -PathType Leaf) -or (Get-Item -LiteralPath $f).Length -le 0) {
        throw 'incomplete root key change'
      }
    }
    Write-Atom $r1Path ([IO.File]::ReadAllText($fR1, $Utf8))
    Write-Atom $r2Path ([IO.File]::ReadAllText($fR2, $Utf8))
    Write-Atom $ListPath ([IO.File]::ReadAllText($fKl, $Utf8))
    Write-Atom $KeysSeqPath ([IO.File]::ReadAllText($fKs, $Utf8))
    $done = Join-Path $Tmp 'roots.done'
    if (Test-Path -LiteralPath $done) { Remove-Item -Recurse -Force $done }
    [IO.Directory]::Move($RootCommit, $done)
    Remove-Item -Recurse -Force $done
    Remove-RootTmps
  }
  # Finish a committed replacement or discard an uncommitted stage after a prior crash.
  function Restore-RootSwitch {
    Remove-RootTmps
    if (Test-Path -LiteralPath $RootCommit -PathType Container) {
      Invoke-RootCommit
    }
    if (Test-Path -LiteralPath $RootStage) {
      Remove-Item -Recurse -Force $RootStage
    }
  }
  Restore-RootSwitch

  # UPD-18: this file carries the two root public keys when the service has them. A computer installed
  # before the two-level keys has none: it takes them from here once, and never replaces them.
  if (-not (Test-Path $r1Path) -and -not (Test-Path $r2Path) -and $RootKey1 -and $RootKey2) {
    Write-PemFile $RootKey1 $r1Path
    Write-PemFile $RootKey2 $r2Path
  }
  $Two = $false
  if ((Test-Path $r1Path) -and (Test-Path $r2Path)) { $Two = $true }
  elseif ((Test-Path $r1Path) -or (Test-Path $r2Path)) { $Result = 'failed: one of the two root key files is missing: run the install line again'; throw 'report' }
  elseif (-not (Test-Path $oldPath)) { $Result = 'failed: no public key'; throw 'report' }

  $mf = Join-Path $Tmp 'm.kv'
  $srvDate = ''
  try { $srvDate = Get-ManifestText $mf } catch {
    if ("$_" -eq 'oversize manifest') { $Result = "failed: manifest is larger than the limit of $Cap bytes" }
    else { $Result = 'failed: manifest could not be fetched' }
    throw 'report'
  }
  if ($srvDate) {
    $dto = [DateTimeOffset]::MinValue
    if ([DateTimeOffset]::TryParse($srvDate, [ref]$dto)) {
      $skew = (Epoch) - $dto.ToUnixTimeSeconds()
      if ([Math]::Abs($skew) -gt 300) { $Clock = "; this computer's clock is ${skew}s off the service's" }
    }
  }
  $kv = @{}; foreach ($l in [IO.File]::ReadAllLines($mf, $Utf8)) { $i = $l.IndexOf('='); if ($i -gt 0) { $kv[$l.Substring(0, $i)] = $l.Substring($i + 1) } }

  function Parse-KeyListText([string]$text) {
    if (-not $text -or -not $text.EndsWith("`n") -or $text.Contains("`r")) { return $null }
    $lines = $text.Substring(0, $text.Length - 1).Split("`n")
    if ($lines.Count -lt 3) { return $null }
    if ($lines[0] -cne 'm0t-keys 1') { return $null }
    if ($lines[1] -cnotmatch '^seq ([1-9][0-9]{0,8})$') { return $null }
    $seq = [long]$Matches[1]
    $keys = @{}
    $rootsLine = $null
    for ($i = 2; $i -lt $lines.Count; $i++) {
      $ln = $lines[$i]
      if ($null -ne $rootsLine) { return $null }
      if ($ln -cmatch '^key ([0-9a-f]{16}) ([A-Za-z0-9+/]+=*) ([1-9][0-9]{0,10})$') {
        $kid = $Matches[1]; $spki = $Matches[2]; $until = [long]$Matches[3]
        if (-not (Test-Spki $spki)) { return $null }
        if ((Get-KeyId $spki) -cne $kid) { return $null }
        if ($keys.ContainsKey($kid)) { return $null }
        $keys[$kid] = @{ Id = $kid; Spki = $spki; Until = $until }
      } elseif ($ln -cmatch '^roots ([0-9a-f]{16}) ([0-9a-f]{16}) ([A-Za-z0-9+/]+=*) ([A-Za-z0-9+/]+=*)$') {
        if ($i -ne ($lines.Count - 1)) { return $null }
        $f1 = $Matches[1]; $f2 = $Matches[2]; $t1 = $Matches[3]; $t2 = $Matches[4]
        if ($f1 -ceq $f2 -or $t1 -ceq $t2) { return $null }
        if (-not (Test-Spki $t1) -or -not (Test-Spki $t2)) { return $null }
        $t1Id = Get-KeyId $t1; $t2Id = Get-KeyId $t2
        if ($t1Id -ceq $f1 -or $t1Id -ceq $f2 -or $t2Id -ceq $f1 -or $t2Id -ceq $f2) { return $null }
        $rootsLine = @{ From1 = $f1; From2 = $f2; To1 = $t1; To2 = $t2 }
      } else {
        return $null
      }
    }
    if (-not $keys.Count) { return $null }
    return @{ Seq = $seq; Keys = $keys; Roots = $rootsLine }
  }
  function Read-HeldList {
    $raw = ReadRaw $ListPath
    if ($null -eq $raw) { return $null }
    return Parse-KeyListText $raw
  }
  function Take-List([byte[]]$bodyBytes, [string]$sigB64) {
    $script:Why = ''
    if ($null -eq $bodyBytes -or $bodyBytes.Length -eq 0) { $script:Why = 'the key list is not in the right form'; return $false }
    $bodyText = [Text.Encoding]::UTF8.GetString($bodyBytes)
    $parsed = Parse-KeyListText $bodyText
    if ($null -eq $parsed) { $script:Why = 'the key list is not in the right form'; return $false }
    $r1B64 = Read-PemB64 $r1Path; $r2B64 = Read-PemB64 $r2Path
    $by = 0
    if (Test-Sig $r1B64 $bodyBytes $sigB64) { $by = 1 }
    elseif (Test-Sig $r2B64 $bodyBytes $sigB64) { $by = 2 }
    if ($by -eq 0) { $script:Why = 'the key list is not signed by a root key'; return $false }
    if ($null -ne $parsed.Roots) {
      if ($by -ne 2) { $script:Why = 'a key list that changes the root keys is signed by root key 1'; return $false }
      $held1 = Get-KeyId $r1B64; $held2 = Get-KeyId $r2B64
      if ($parsed.Roots.From1 -cne $held1 -or $parsed.Roots.From2 -cne $held2) {
        $script:Why = 'the key list replaces other root keys than the ones on this computer'
        return $false
      }
      if (Test-Path -LiteralPath $RootStage) { Remove-Item -Recurse -Force $RootStage }
      if (Test-Path -LiteralPath $RootCommit) { $script:Result = 'failed: a root key change is already waiting'; throw 'report' }
      try {
        New-Item -ItemType Directory -Path $RootStage | Out-Null
        Write-PemFile $parsed.Roots.To1 (Join-Path $RootStage 'root1.pem')
        Write-PemFile $parsed.Roots.To2 (Join-Path $RootStage 'root2.pem')
        [IO.File]::WriteAllText((Join-Path $RootStage 'keys.list'), $bodyText, $Utf8)
        [IO.File]::WriteAllText((Join-Path $RootStage 'keys.seq'), "$($parsed.Seq)`n", $Utf8)
        foreach ($f in @('root1.pem', 'root2.pem', 'keys.list', 'keys.seq')) {
          $fp = Join-Path $RootStage $f
          if (-not (Test-Path -LiteralPath $fp -PathType Leaf) -or (Get-Item -LiteralPath $fp).Length -le 0) { throw 'empty stage file' }
        }
      } catch {
        if (Test-Path -LiteralPath $RootStage) { Remove-Item -Recurse -Force $RootStage -ErrorAction SilentlyContinue }
        $script:Why = 'could not stage root keys'
        return $false
      }
      try {
        [IO.Directory]::Move($RootStage, $RootCommit)
      } catch {
        if (Test-Path -LiteralPath $RootStage) { Remove-Item -Recurse -Force $RootStage -ErrorAction SilentlyContinue }
        $script:Why = 'could not commit root keys'
        return $false
      }
      try {
        Invoke-RootCommit
      } catch {
        $script:Result = 'failed: could not apply root keys'
        throw 'report'
      }
      return $true
    } else {
      $heldSeq = 0; try { $heldSeq = [long](ReadText $KeysSeqPath '0') } catch { }
      if ($parsed.Seq -le $heldSeq) {
        $script:Why = 'the key list has a lower number than the one on this computer'
        return $false
      }
    }
    Write-Atom $ListPath $bodyText
    Write-Atom $KeysSeqPath "$($parsed.Seq)`n"
    return $true
  }
  function Parse-ManifestV2([string]$text) {
    if (-not $text -or -not $text.EndsWith("`n") -or $text.Contains("`r")) { return $null }
    $lines = $text.Substring(0, $text.Length - 1).Split("`n")
    if ($lines.Count -lt 6) { return $null }
    if ($lines[0] -cne 'm0t-payload 2') { return $null }
    if ($lines[1] -cnotmatch '^seq ([1-9][0-9]{0,8})$') { return $null }; $mSeq = [long]$Matches[1]
    if ($lines[2] -cnotmatch '^valid_until ([1-9][0-9]{0,10})$') { return $null }; $mVu = [long]$Matches[1]
    if ($lines[3] -cnotmatch '^key ([0-9a-f]{16})$') { return $null }; $mKey = $Matches[1]
    if ($lines[4] -cnotmatch '^version ([0-9A-Za-z.-]{1,40})$') { return $null }; $mVer = $Matches[1]
    if ($lines[5] -cnotmatch '^check_hours ([1-9][0-9]{0,3})$') { return $null }; $mHours = $Matches[1]
    $mFiles = @(); $seen = @{}
    for ($i = 6; $i -lt $lines.Count; $i++) {
      if ($lines[$i] -cnotmatch '^file ([a-z0-9][a-z0-9._-]{0,60}) ([0-9a-f]{64})$') { return $null }
      $fn = $Matches[1]; $fh = $Matches[2]
      if ($seen.ContainsKey($fn)) { return $null }
      $seen[$fn] = $true
      $mFiles += , @($fn, $fh)
    }
    return @{ Seq = $mSeq; ValidUntil = $mVu; KeyId = $mKey; Version = $mVer; CheckHours = $mHours; Files = $mFiles }
  }

  $mOk = $false
  $mSeq = [long]0
  $V = ''; $ChkHours = ''; $files = @()
  $heldList = $null

  if ($Two) {
    # --- (1)-(2) held state and key list: each replacement in order, then newest list ---
    $heldRaw = ReadRaw $ListPath
    $replRaw = $kv['keylist_replacements']
    if ($replRaw) {
      foreach ($t in ($replRaw -split ' ')) {
        if (-not $t) { continue }
        $parts = $t -split ':'
        if ($parts.Length -lt 3) { continue }
        $rBytes = From-B64 $parts[0]
        if ($null -eq $rBytes) { continue }
        $rText = [Text.Encoding]::UTF8.GetString($rBytes)
        if ($null -ne $heldRaw -and $rText -ceq $heldRaw) { continue }
        $null = Take-List $rBytes $parts[2]
        $heldRaw = ReadRaw $ListPath
      }
    }
    $klB64 = $kv['keylist']
    if ($klB64) {
      $kBytes = From-B64 $klB64
      $kText = if ($null -ne $kBytes) { [Text.Encoding]::UTF8.GetString($kBytes) } else { '' }
      if ($null -eq $heldRaw -or $kText -cne $heldRaw) {
        if (-not (Take-List $kBytes $kv['keylist_sig_p1363'])) {
          $Result = "failed: $Why"
          throw 'report'
        }
      }
    }
    $heldList = Read-HeldList

    # --- (3)-(5) manifest: release key in list and valid, signature, number >= held, valid_until > now ---
    if ($kv['manifest']) {
      $mBytes = From-B64 $kv['manifest']
      if ($null -eq $mBytes) { $Result = 'failed: the helper update is not in the right form'; throw 'report' }
      $mText = [Text.Encoding]::UTF8.GetString($mBytes)
      $firstLine = ($mText -split "`n", 2)[0]
      if ($firstLine -ceq 'm0t-payload 1') {
        $Result = 'failed: a helper update in the old form, which this computer no longer accepts'
        throw 'report'
      }
      $pm = Parse-ManifestV2 $mText
      if ($null -eq $pm) { $Result = 'failed: the helper update is not in the right form'; throw 'report' }
      if ($null -eq $heldList) { $Result = 'failed: no key list on this computer yet'; throw 'report' }
      if (-not $heldList.Keys.ContainsKey($pm.KeyId)) {
        $Result = 'failed: the helper update is signed by a release key that is not in the key list'
        throw 'report'
      }
      $rk = $heldList.Keys[$pm.KeyId]
      $nowEpoch = Epoch
      if ($nowEpoch -ge $rk.Until) {
        $Result = 'failed: the release key that signed the helper update is past its end date'
        throw 'report'
      }
      if (-not (Test-Sig $rk.Spki $mBytes $kv['release_sig_p1363'])) {
        $Result = 'failed: the helper update signature does not verify'
        throw 'report'
      }
      $heldManSeq = [long]0; try { $heldManSeq = [long](ReadText $ManSeqPath '0') } catch { }
      if ($pm.Seq -lt $heldManSeq) {
        $Result = 'failed: the helper update has a lower number than the one this computer holds'
        throw 'report'
      }
      if ($nowEpoch -ge $pm.ValidUntil) {
        $Result = 'failed: the helper update is past its end date'
        throw 'report'
      }
      $mSeq = $pm.Seq; $V = $pm.Version; $ChkHours = $pm.CheckHours; $files = $pm.Files
      $mOk = $true
    }
  } elseif ($kv['manifest']) {
    # A computer installed before the two-level keys: the old single key, until the release that brings the roots.
    $mBytes = From-B64 $kv['manifest']
    if ($null -eq $mBytes) { $Result = 'failed: signature check'; throw 'report' }
    if (-not $kv['sig_p1363']) {
      $Result = "failed: the service no longer signs with the old key of this computer: run the install line again from $BaseUrl"
      throw 'report'
    }
    $oldB64 = Read-PemB64 $oldPath
    if (-not (Test-Sig $oldB64 $mBytes $kv['sig_p1363'])) { $Result = 'failed: signature check'; throw 'report' }
    $mText = [Text.Encoding]::UTF8.GetString($mBytes)
    foreach ($l in $mText.Split("`n")) {
      if ($l -cmatch '^version ([0-9A-Za-z.-]+)$') { $V = $Matches[1] }
      elseif ($l -cmatch '^check_hours ([0-9]+)$') { $ChkHours = $Matches[1] }
      elseif ($l -cmatch '^file ([a-z0-9][a-z0-9._-]*) ([0-9a-f]{64})$') { $files += , @($Matches[1], $Matches[2]) }
    }
    $mOk = $true
  }

  function Test-PayloadDir([string]$dir) {
    try {
      $self = ((& $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $dir 'hook.ps1') selftest 2>$null) -join '') -ceq 'ok'
      if (-not $self) { return $false }
      $errs = $null; [void][System.Management.Automation.Language.Parser]::ParseFile((Join-Path $dir 'update.ps1'), [ref]$null, [ref]$errs)
      if ($errs -and $errs.Count) { return $false }
      return $true
    } catch { return $false }
  }
  function Test-VerifiedDir([string]$dir, $files) {
    if (-not (Test-Path -LiteralPath $dir -PathType Container)) { return $false }
    if ((Get-Item -LiteralPath $dir -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    $vf = Join-Path $dir '.verified'
    if (-not (Test-Path -LiteralPath $vf -PathType Leaf)) { return $false }
    if ((Get-Item -LiteralPath $vf -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
    $expected = @{}
    foreach ($f in $files) {
      $fn = [string]$f[0]; $fh = [string]$f[1]
      if (-not $fn -or $fn -cnotmatch '^[a-z0-9][a-z0-9._-]{0,60}$' -or $expected.ContainsKey($fn)) { return $false }
      $expected[$fn] = $fh
      $fp = Join-Path $dir $fn
      if (-not (Test-Path -LiteralPath $fp -PathType Leaf)) { return $false }
      if ((Get-Item -LiteralPath $fp -Force).Attributes -band [IO.FileAttributes]::ReparsePoint) { return $false }
      if ((Get-Sha $fp) -cne $fh) { return $false }
    }
    foreach ($item in Get-ChildItem -LiteralPath $dir -Force) {
      if ($item.Name -ceq '.verified') { continue }
      if ($item.PSIsContainer -or ($item.Attributes -band [IO.FileAttributes]::ReparsePoint) -or (-not $expected.ContainsKey($item.Name))) { return $false }
    }
    return (Test-PayloadDir $dir)
  }

  # --- (6) the helper update ---
  if ($mOk -and $V) {
    $cur = ReadText (Join-Path $Pl 'current') ''
    if ($V -cne $cur) {
      $dest = Join-Path $Pl $V
      if (-not (Test-VerifiedDir $dest $files)) {
        $new = Join-Path $Pl ".new-$V"
        if (Test-Path $new) { Remove-Item -Recurse -Force $new }
        New-Item -ItemType Directory -Path $new | Out-Null
        $okCode = 1
        foreach ($f in $files) {
          $out = Join-Path $new $f[0]
          $rc = Get-UrlCapped "/api/update/file/$($f[1])" $out
          if ($rc -eq 2) { $okCode = 2; break }
          if ($rc -ne 0) { $okCode = 0; break }
          if ((Get-Sha $out) -cne $f[1]) { $okCode = 3; break }
        }
        $self = $false
        if ($okCode -eq 1) { $self = Test-PayloadDir $new }
        if ($okCode -eq 1 -and $self) {
          [IO.File]::WriteAllText((Join-Path $new '.verified'), '', $Utf8)
          if (Test-Path $dest) { Remove-Item -Recurse -Force $dest }
          Move-Item $new $dest
        } else {
          Remove-Item -Recurse -Force $new
          if ($okCode -eq 1) { $Result = "failed: self-test of $V" }
          elseif ($okCode -eq 2) { $Result = "failed: a file of $V is larger than the limit of $Cap bytes" }
          elseif ($okCode -eq 3) { $Result = "failed: a file of $V does not match its hash" }
          else { $Result = "failed: download of $V" }
          throw 'report'
        }
      }
      if ($Two -and $mSeq -gt 0) { Write-Atom $ManSeqPath "$mSeq`n" }
      if ($ChkHours) { Write-Atom (Join-Path $St 'check-hours') "$ChkHours`n" }
      if ($cur) { Write-Atom (Join-Path $Pl 'previous') "$cur`n" }
      Write-Atom (Join-Path $Pl 'current') "$V`n"
      $prev = ReadText (Join-Path $Pl 'previous') ''
      foreach ($x in Get-ChildItem $Pl -Directory) { if ($x.Name -cne $V -and $x.Name -cne $prev) { Remove-Item -Recurse -Force $x.FullName } }
      if (Test-Path (Join-Path $St 'last-repair')) { Remove-Item -Force (Join-Path $St 'last-repair') }
    } else {
      if ($Two -and $mSeq -gt 0) { Write-Atom $ManSeqPath "$mSeq`n" }
      if ($ChkHours) { Write-Atom (Join-Path $St 'check-hours') "$ChkHours`n" }
    }
  }

  $hooksOffPath = Join-Path $D 'hooks-off'
  if ($kv['hooks'] -ceq 'off') {
    if (-not (Test-Path $hooksOffPath)) { [IO.File]::WriteAllText($hooksOffPath, '', $Utf8) }
  } elseif (Test-Path $hooksOffPath) {
    Remove-Item -Force $hooksOffPath
  }

  # --- the quality report and the weekly question (TEL-1, TEL-7, TEL-9) ---
  # Only an exact "quality=on" turns counting on. Anything else is off, and off deletes every local counter.
  if ($kv['quality'] -ceq 'on') { Write-Atom (Join-Path $St 'quality') "on`n" }
  else {
    Write-Atom (Join-Path $St 'quality') "off`n"
    Get-ChildItem $St -File | Where-Object { $_.Name -cmatch '^(quality-\d{4}-\d{2}-\d{2}|quality-folders-\d{4}-\d{2}-\d{2}|quality-salt|quality-suggested)$' } | Remove-Item -Force
  }
  $fdPath = Join-Path $St 'feedback-due'
  if ($kv['feedback'] -ceq 'due') { if (-not (Test-Path $fdPath)) { [IO.File]::WriteAllText($fdPath, '', $Utf8) } }
  elseif (Test-Path $fdPath) { Remove-Item -Force $fdPath }

  # --- (7) the index of the rulebook release this account is served ---
  $ih = $kv['index_sha256']
  if ($ih -and $ih -cne (ReadText (Join-Path $D 'index.sha256') '')) {
    $ixf = Join-Path $Tmp 'ix'
    $good = $false
    $ixKeyB64 = ''
    if ($Two) {
      $ik = $kv['index_key']
      if ($ik -and ($ik -cmatch '^[0-9a-f]{16}$') -and ($null -ne $heldList) -and $heldList.Keys.ContainsKey($ik)) {
        $rk = $heldList.Keys[$ik]
        if ((Epoch) -lt $rk.Until) { $ixKeyB64 = $rk.Spki }
      }
    } else {
      $ixKeyB64 = Read-PemB64 $oldPath
    }
    if ($ixKeyB64) {
      $rc = Get-UrlCapped "/api/update/file/$ih" $ixf
      if ($rc -eq 0 -and ((Get-Sha $ixf) -ceq $ih) -and (Test-Sig $ixKeyB64 ([IO.File]::ReadAllBytes($ixf)) $kv['index_sig_p1363'])) {
        $good = $true
      }
    }
    if ($good) { Move-Item -Force $ixf (Join-Path $D 'index.tsv'); Write-Atom (Join-Path $D 'index.sha256') "$ih`n" }
    else { $Result = 'failed: index check' }
  }

  # --- repair: after a switch, and once a day (connects tools installed since; refreshes our own entries) ---
  $cur = ReadText (Join-Path $Pl 'current') ''
  $lr = 0; try { $lr = [long](ReadText (Join-Path $St 'last-repair') '0') } catch { }
  if ($env:M0T_NO_REPAIR) { Write-Atom (Join-Path $St 'last-repair') "$(Epoch)`n" }
  elseif ($cur -and (Test-Path (Join-Path (Join-Path $Pl $cur) 'install.ps1')) -and (Epoch) - $lr -ge 86400) {
    Write-Atom (Join-Path $St 'last-repair') "$(Epoch)`n"
    & $Exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path (Join-Path $Pl $cur) 'install.ps1') -Repair -FromUpdater *> $null
    if ($LASTEXITCODE -ne 0) { $Result = 'failed: repair' }
  }
} catch {
  if ("$_" -ne 'report' -and $Result -eq 'ok') {
    $errMsg = "$_" -replace '[^ -~]', ''
    $Result = 'failed: ' + $errMsg.Substring(0, [Math]::Min(150, $errMsg.Length))
  }
} finally {
  # --- report: versions, result, which tools have helpers, daily counts. Never prompt text. ---
  try {
    $rb = Get-ReportBody "$Result$Clock"
    if ($key) {
      Invoke-WebRequest -Uri "$BaseUrl/api/update/report" -Method POST -Headers $Headers -ContentType 'application/json' -Body $rb.Body -UseBasicParsing -TimeoutSec 30 | Out-Null
      foreach ($f in $rb.CountFiles) { if ($f.Name.Substring(6) -ne $rb.Today) { Remove-Item -Force $f.FullName } }
      # TEL-5: every report that carried quality days is kept here, with its date.
      if ($rb.Quality) { [IO.File]::AppendAllText((Join-Path $St 'quality-sent.log'), ((Get-Date -Format 'yyyy-MM-dd HH:mm:ss') + ' {"quality":' + $rb.Quality + "}`n"), $Utf8) }
    }
    Get-ChildItem $St -File | Where-Object { ($_.Name -like 'session-*' -or $_.Name -like 'tool-*') -and $_.LastWriteTime -lt (Get-Date).AddDays(-2) } | Remove-Item -Force
    Get-ChildItem $St -File | Where-Object { ($_.Name -cmatch '^(quality-\d{4}-\d{2}-\d{2}|quality-folders-\d{4}-\d{2}-\d{2})$') -and $_.LastWriteTime -lt (Get-Date).AddDays(-15) } | Remove-Item -Force
  } catch { }
  Remove-Item -Recurse -Force $Lock -ErrorAction SilentlyContinue
}
exit 0
