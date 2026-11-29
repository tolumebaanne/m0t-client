# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# m0t tidy check (Windows PowerShell 5.1+ or PowerShell 7). It only lists; it never moves or deletes anything.
# Run it from anywhere inside the project. Output: one "<reason><TAB><path>" line per finding.
$ErrorActionPreference = 'SilentlyContinue'
# Call git only when it exists: a missing command inside a condition would abort the whole statement.
$hasGit = [bool](Get-Command git -ErrorAction SilentlyContinue)
$root = $null
if ($hasGit) { $root = (& git rev-parse --show-toplevel 2>$null) }
if (-not $root) { $root = (Get-Location).Path }
Set-Location $root
$root = (Get-Location).Path
$tmp = '_to_be_deleted'
if (Test-Path 'docs/LAYOUT.md') {
  $m = Select-String -Path 'docs/LAYOUT.md' -Pattern '(?i)temporary folder[^`]*`([^`]+)`' | Select-Object -First 1
  if ($m) { $tmp = $m.Matches[0].Groups[1].Value.TrimEnd('/') }
}
$litter = '(?i)(\.(log|tmp|temp|bak|old|orig|rej|swp|swo)|~|(^|/)\.DS_Store|(^|/)Thumbs\.db|(^|/)desktop\.ini)$|(^|/)(scratch|tmp_|temp_|old_|copy of |copy_of_)[^/]*$|[._-](copy|old|backup)(\.[^/]*)?$'
function Test-Skip([string]$p) { return ($p -eq $tmp) -or $p.StartsWith("$tmp/") -or ($p -eq 'docs/.local') -or $p.StartsWith('docs/.local/') -or $p.StartsWith('.git/') }
function Get-Rel([string]$full) { return $full.Substring($root.Length).TrimStart('\', '/').Replace('\', '/') }
$found = New-Object System.Collections.Generic.List[string]
$inRepo = $false
if ($hasGit) { $inRepo = ((& git rev-parse --is-inside-work-tree 2>$null) -eq 'true') }
if ($inRepo) {
  foreach ($f in @(& git ls-files --others --exclude-standard)) {
    if (-not $f -or (Test-Skip $f)) { continue }
    if ($f -match $litter) { $found.Add("untracked, looks temporary`t$f") } else { $found.Add("untracked`t$f") }
  }
  foreach ($f in @(& git ls-files --others --ignored --exclude-standard --directory)) {
    if ($f -and -not (Test-Skip $f) -and ($f -match $litter)) { $found.Add("ignored, looks temporary`t$f") }
  }
  foreach ($f in @(& git ls-files)) {
    if ($f -and -not (Test-Skip $f) -and ($f -match $litter)) { $found.Add("committed, looks temporary`t$f") }
  }
} else {
  Get-ChildItem -Recurse -File -Force | Where-Object { $_.FullName -notmatch '[\\/](\.git|node_modules)([\\/]|$)' } | ForEach-Object {
    $f = Get-Rel $_.FullName
    if (-not (Test-Skip $f) -and ($f -match $litter)) { $found.Add("looks temporary`t$f") }
  }
}
Get-ChildItem -Recurse -Directory -Force | Where-Object { $_.FullName -notmatch '[\\/](\.git|node_modules)([\\/]|$)' } | ForEach-Object {
  if (-not (Get-ChildItem -Force -LiteralPath $_.FullName | Select-Object -First 1)) {
    $d = Get-Rel $_.FullName
    if (-not (Test-Skip $d)) { $found.Add("empty folder`t$d") }
  }
}
$found | Sort-Object -Unique
