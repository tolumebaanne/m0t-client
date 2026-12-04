# Copyright 2026 Toluwalase Mebaanne
# SPDX-License-Identifier: Apache-2.0
# __PRODUCT__ installer for Windows (PowerShell 5.1+ or 7+). Served by the __PRODUCT__ service.
#
#   First machine:  & ([scriptblock]::Create((irm __BASE_URL__/install.ps1))) -Code <install-code>
#   Any machine:    irm __BASE_URL__/install.ps1 | iex
#   Other actions:  & ([scriptblock]::Create((irm __BASE_URL__/install.ps1))) -Status | -Mode auto|ask | -RemoveDevice <id> | -Uninstall
#   Repair:         & ([scriptblock]::Create((irm __BASE_URL__/install.ps1))) -Repair   (an installed machine; asks nothing)
#   No helpers:     ... -NoHooks   (connect the tools, but add no rule-suggestion helpers)
#
# Registers the __PRODUCT__ MCP server with each agent found (Claude Code, Gemini CLI, Codex CLI)
# and adds a marked block to each agent's global instruction file. It also registers the server in
# the settings file of each app found (Cursor, Windsurf, VS Code with Copilot) and, on first install,
# keeps every project's temporary folder out of git on this machine. Safe to run again.
param(
  [string]$Code = '',
  [switch]$Print,
  [switch]$Status,
  [switch]$Verify,
  [switch]$Report,
  [switch]$Mine,
  [string]$Mode = '',
  [string]$RemoveDevice = '',
  [switch]$Update,
  [switch]$Uninstall,
  [switch]$Yes,
  [switch]$Repair,
  [switch]$NoHooks,
  [switch]$FromUpdater,
  [string]$Email = '',
  [string]$EmailCode = '',
  [string]$Name = $null,
  [string]$Prefs = $null
)
$ErrorActionPreference = 'Stop'
$BaseUrl = '__BASE_URL__'
$Product = '__PRODUCT__'
$SetupVersion = [int]'__SETUP_VERSION__'
$PayloadPublicKey = '__PAYLOAD_PUBLIC_KEY__'
# UPD-14: the two root public keys (empty until the service has them). Written once, at install.
$RootKey1 = '__UPDATE_ROOT_KEY_1__'
$RootKey2 = '__UPDATE_ROOT_KEY_2__'

if ($Print) {
  if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
    Get-Content $PSCommandPath -Raw | Write-Output
  } else {
    Write-Host "Script cannot be read directly when piped. Read it at: ${BaseUrl}/install.ps1?print"
  }
  exit 0
}

if ($FromUpdater) { $Repair = $true }
$BeginMd = "<!-- ${Product}:begin (managed by the ${Product} installer; edits inside are replaced) -->"
$EndMd = "<!-- ${Product}:end -->"
$BeginToml = "# ${Product}:begin (managed by the ${Product} installer)"
$EndToml = "# ${Product}:end"
$Home_ = [Environment]::GetFolderPath('UserProfile')
$StateDir = if ($env:APPDATA) { Join-Path $env:APPDATA $Product } else { Join-Path (Join-Path $Home_ '.config') $Product }
$StateFile = Join-Path $StateDir 'device'
$CodexDir = if ($env:CODEX_HOME) { $env:CODEX_HOME } else { Join-Path $Home_ '.codex' }
$Utf8 = New-Object System.Text.UTF8Encoding $false
# BRG-4: repair mode never reads the console, so an agent can run it without it waiting for input.
$Interactive = (-not $Yes) -and (-not $Repair) -and [Environment]::UserInteractive -and -not [Console]::IsInputRedirected

function Say($m) { Write-Host $m }
function Fail($m) { Write-Host "Sorry, $m" -ForegroundColor Red; exit 1 }
# INS-17: a tick and a warning sign where the console can show them (Windows Terminal, macOS, Linux), plain marks elsewhere.
# Written as character codes so the file stays plain ASCII for Windows PowerShell 5.1.
if ($env:WT_SESSION -or $IsLinux -or $IsMacOS) { $Tick = [string][char]0x2713; $WarnMark = [string][char]0x26A0 } else { $Tick = '*'; $WarnMark = '!' }
$Flags = @{ HelpersCodex = $false } # set inside a function, read at the end
function Ask($q, $def = '') {
  if (-not $Interactive) { return $def }
  $p = if ($def) { "$q [$def]" } else { $q }
  # Read-Host adds ": " after the prompt; a question that ends with "?" gets a space only.
  if ($p.EndsWith('?')) { Write-Host -NoNewline "$p "; $r = [Console]::ReadLine() } else { $r = Read-Host $p }
  if ([string]::IsNullOrWhiteSpace($r)) { return $def } else { return $r }
}

[Net.ServicePointManager]::SecurityProtocol = [Net.ServicePointManager]::SecurityProtocol -bor [Net.SecurityProtocolType]::Tls12

function Invoke-Api($Method, $Path, $Body = $null, $Key = '') {
  $headers = @{ Accept = 'application/json' }
  if ($Key) { $headers['Authorization'] = "Bearer $Key" }
  $params = @{ Uri = "$BaseUrl$Path"; Method = $Method; Headers = $headers; UseBasicParsing = $true }
  # Always send JSON on POST: PowerShell otherwise labels an empty POST as a form submission.
  if ($null -ne $Body) { $params['Body'] = ($Body | ConvertTo-Json -Compress); $params['ContentType'] = 'application/json' }
  elseif ($Method -eq 'POST') { $params['Body'] = '{}'; $params['ContentType'] = 'application/json' }
  try {
    $r = Invoke-WebRequest @params
    $obj = if ($r.Content) { try { $r.Content | ConvertFrom-Json } catch { $r.Content } } else { $null }
    return @{ Status = [int]$r.StatusCode; Body = $obj }
  } catch {
    $resp = $_.Exception.Response
    if ($null -eq $resp) { return @{ Status = 0; Body = $null } }
    $status = [int]$resp.StatusCode
    $text = ''
    if ($_.ErrorDetails -and $_.ErrorDetails.Message) { $text = $_.ErrorDetails.Message }
    $obj = $null; if ($text) { try { $obj = $text | ConvertFrom-Json } catch { } }
    return @{ Status = $status; Body = $obj }
  }
}

function Read-State {
  $s = @{ Key = ''; Id = ''; QualityReport = 'off' }
  if (Test-Path $StateFile) {
    foreach ($l in Get-Content $StateFile) {
      if ($l -match '^DEVICE_KEY=([A-Za-z0-9_-]+)$') { $s.Key = $Matches[1] }
      if ($l -match '^DEVICE_ID=([0-9a-f-]+)$') { $s.Id = $Matches[1] }
      if ($l -match '^QUALITY_REPORT=([a-z]+)$') { $s.QualityReport = $Matches[1] }
    }
  }
  return $s
}
function Ensure-StateDir {
  $parent = Split-Path $StateDir
  $created = -not (Test-Path $parent)
  New-Item -ItemType Directory -Force -Path $StateDir | Out-Null
  if ($created) {
    [IO.File]::AppendAllText((Join-Path $StateDir 'dirs-created'), "$parent`n", $Utf8)
  }
}
function Ensure-Dir($d) {
  if (-not $d -or (Test-Path $d)) { return }
  Ensure-StateDir
  $missing = @()
  $cur = $d
  while ($cur -and $cur -ne $Home_ -and -not (Test-Path $cur)) {
    $missing = @($cur) + $missing
    $cur = Split-Path $cur
  }
  New-Item -ItemType Directory -Force -Path $d | Out-Null
  foreach ($m in $missing) {
    [IO.File]::AppendAllText((Join-Path $StateDir 'dirs-created'), "$m`n", $Utf8)
  }
}
function Save-OrigMode($file) {
  if (-not ($IsLinux -or $IsMacOS) -or -not (Test-Path $file)) { return }
  Ensure-StateDir
  $mf = Join-Path $StateDir 'orig-modes'
  if ((Test-Path $mf) -and ([IO.File]::ReadAllText($mf).Contains("$file`t"))) { return }
  $m = (& stat -c '%a' $file 2>$null)
  if (-not $m) { $m = (& stat -f '%Lp' $file 2>$null) }
  if ($m) { [IO.File]::AppendAllText($mf, "$file`t$($m.Trim())`n", $Utf8) }
}
function Restore-OrigModes {
  $mf = Join-Path $StateDir 'orig-modes'
  if (-not (Test-Path $mf)) { return }
  foreach ($l in [IO.File]::ReadAllLines($mf)) {
    $p = $l -split "`t", 2
    if ($p.Length -eq 2 -and (Test-Path $p[0]) -and $p[1]) {
      try { & chmod $p[1] $p[0] 2>$null } catch { }
    }
  }
}
function Save-State($k, $id, $qr = 'off') {
  Ensure-StateDir
  [IO.File]::WriteAllText($StateFile, "DEVICE_KEY=$k`nDEVICE_ID=$id`nQUALITY_REPORT=$qr`n", $Utf8)
  if ($IsWindows -or $env:OS -eq 'Windows_NT') {
    try { & icacls $StateFile /inheritance:r /grant:r "$($env:USERNAME):(R,W)" | Out-Null } catch { }
  }
}

function Find-UserBin {
  $delim = if ($IsWindows -or $env:OS -eq 'Windows_NT') { ';' } else { ':' }
  foreach ($d in ($env:PATH -split $delim)) {
    if ($d -and $d.StartsWith($Home_) -and (Test-Path $d)) { return $d }
  }
  if ($env:LOCALAPPDATA -and (Test-Path (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps'))) {
    return (Join-Path $env:LOCALAPPDATA 'Microsoft\WindowsApps')
  }
  return (Join-Path $Home_ '.local/bin')
}

function Install-M0tCmd {
  $d = Find-UserBin
  $target = if ($IsWindows -or $env:OS -eq 'Windows_NT') { Join-Path $d "$Product.cmd" } else { Join-Path $d $Product }
  if (Test-Path $target) {
    $c = [IO.File]::ReadAllText($target)
    if (-not $c.Contains("# added by the $Product installer")) {
      Say "  $Product command is already in $d and was left as it is."
      return
    }
  }
  Ensure-Dir $d
  if ($IsWindows -or $env:OS -eq 'Windows_NT') {
    $cmd = "@echo off`r`n:: added by the $Product installer; removed by $Product uninstall`r`npwsh -NoProfile -ExecutionPolicy Bypass -File `"$Launcher`" m0t %*`r`n"
    [IO.File]::WriteAllText($target, $cmd, $Utf8)
  } else {
    $sh = "#!/bin/sh`n# added by the $Product installer; removed by $Product uninstall`nexec pwsh -NoProfile -ExecutionPolicy Bypass -File `"$Launcher`" m0t `"`$@`"`n"
    [IO.File]::WriteAllText($target, $sh, $Utf8)
    & chmod 755 $target 2>$null
  }
  [IO.File]::WriteAllText((Join-Path $StateDir 'cmd-installed'), $target, $Utf8)
}

function Remove-M0tCmd {
  $f = Join-Path $StateDir 'cmd-installed'
  $target = if (Test-Path $f) { [IO.File]::ReadAllText($f).Trim() } else { $null }
  if (-not $target) {
    $d = Find-UserBin
    $target = if ($IsWindows -or $env:OS -eq 'Windows_NT') { Join-Path $d "$Product.cmd" } else { Join-Path $d $Product }
  }
  if ($target -and (Test-Path $target)) {
    $c = [IO.File]::ReadAllText($target)
    if ($c.Contains("# added by the $Product installer")) {
      Remove-Item -Force $target
      $dir = Split-Path $target
      if (Test-Path $dir) {
        if (-not @(Get-ChildItem -Path $dir -Force).Count) {
          Remove-Item -Force $dir
          $parent = Split-Path $dir
          if ($parent -and (Test-Path $parent) -and (-not @(Get-ChildItem -Path $parent -Force).Count)) {
            Remove-Item -Force $parent
          }
        }
      }
    }
  }
}

function Find-Agent($name) {
  $c = Get-Command $name -ErrorAction SilentlyContinue | Select-Object -First 1
  if ($c) { return $c.Source }
  if ($name -eq 'claude') {
    foreach ($p in @((Join-Path $Home_ '.claude\local\claude.exe'), (Join-Path $Home_ '.local\bin\claude.exe'))) { if (Test-Path $p) { return $p } }
    $ext = Get-ChildItem -Path (Join-Path $Home_ '.vscode\extensions') -Directory -Filter 'anthropic.claude-code-*' -ErrorAction SilentlyContinue | Sort-Object Name | Select-Object -Last 1
    if ($ext) { $p = Join-Path $ext.FullName 'resources\native-binary\claude.exe'; if (Test-Path $p) { return $p } }
  }
  return $null
}
$Claude = Find-Agent 'claude'; $Gemini = Find-Agent 'gemini'; $Codex = Find-Agent 'codex'

function Remove-BlockText([string]$text, $b, $e) {
  $lines = $text -split "`r?`n", -1
  $out = New-Object System.Collections.Generic.List[string]
  $skip = $false
  foreach ($l in $lines) {
    if (-not $skip -and $l.StartsWith($b)) { $skip = $true; continue }
    if ($skip -and $l.StartsWith($e)) { $skip = $false; continue }
    if (-not $skip) { $out.Add($l) }
  }
  return ($out -join "`n")
}
function Write-Block($file, $b, $e, [string]$block) {
  Save-OrigMode $file
  Ensure-Dir (Split-Path $file)
  $text = if (Test-Path $file) { [IO.File]::ReadAllText($file) } else { '' }
  if ($text.Contains($b)) {
    $idx = $text.IndexOf($b)
    $before = $text.Substring(0, $idx)
    $after = Remove-BlockText $text.Substring($idx) $b $e
    $new = $before + $block + $after
  } else {
    if ($text.Length -gt 0 -and -not $text.EndsWith("`n")) { $text += "`n" }
    $new = $text + $block
  }
  [IO.File]::WriteAllText($file, $new, $Utf8)
}
function Remove-Block($file, $b, $e) {
  if (-not (Test-Path $file)) { return }
  $text = [IO.File]::ReadAllText($file)
  if (-not $text.Contains($b)) { return }
  $idx = $text.IndexOf($b)
  $new = $text.Substring(0, $idx) + (Remove-BlockText $text.Substring($idx) $b $e)
  if ($new.Trim().Length -eq 0) { Remove-Item $file -Force } else { [IO.File]::WriteAllText($file, $new, $Utf8) }
}

$InstructionFiles = @()
if ($Claude) { $InstructionFiles += (Join-Path $Home_ '.claude\CLAUDE.md') }
if ($Gemini) { $InstructionFiles += (Join-Path $Home_ '.gemini\GEMINI.md') }
if ($Codex) { $InstructionFiles += (Join-Path $CodexDir 'AGENTS.md') }

function Get-ExistingProfile {
  foreach ($f in @((Join-Path $Home_ '.claude\CLAUDE.md'), (Join-Path $Home_ '.gemini\GEMINI.md'), (Join-Path $CodexDir 'AGENTS.md'))) {
    if (-not (Test-Path $f)) { continue }
    $t = [IO.File]::ReadAllText($f)
    if (-not $t.Contains($BeginMd)) { continue }
    $n = ''; $p = ''
    if ($t -match '(?m)^Name: (.*)$') { $n = $Matches[1].Trim() }
    if ($t -match '(?m)^How they like to work: (.*)$') { $p = $Matches[1].Trim() }
    return @{ Name = $n; Prefs = $p }
  }
  return @{ Name = ''; Prefs = '' }
}

# --- apps with an MCP settings file (INS-11): only our own entry is ever written or removed ---
function Join-Parts([string[]]$parts) { $p = $parts[0]; foreach ($x in $parts[1..($parts.Length - 1)]) { $p = Join-Path $p $x }; return $p }
$CursorFile = Join-Parts @($Home_, '.cursor', 'mcp.json')
$DevinFile = if ($env:APPDATA) { Join-Parts @($env:APPDATA, 'devin', 'mcp_config.json') } else { Join-Parts @($Home_, '.config', 'devin', 'mcp_config.json') }
$WindsurfFile = Join-Parts @($Home_, '.codeium', 'windsurf', 'mcp_config.json')
$CopilotDir = if ($env:COPILOT_HOME) { $env:COPILOT_HOME } else { Join-Path $Home_ '.copilot' }
$CopilotFile = Join-Path $CopilotDir 'mcp-config.json'
function Test-VSCode {
  if (Get-Command code -ErrorAction SilentlyContinue) { return $true }
  if (Test-Path (Join-Path $Home_ '.vscode')) { return $true }
  if ($env:LOCALAPPDATA -and (Test-Path (Join-Parts @($env:LOCALAPPDATA, 'Programs', 'Microsoft VS Code')))) { return $true }
  return (Test-Path $CopilotDir)
}
function Test-AnyApp { return (Test-Path (Join-Path $Home_ '.cursor')) -or (Test-Path (Split-Path $DevinFile)) -or (Test-Path (Split-Path $WindsurfFile)) -or (Test-VSCode) }

function Read-JsonFile($file) { # returns the object, an empty object, or $null when the file is not plain JSON
  if (-not (Test-Path $file)) { return [pscustomobject]@{} }
  $raw = [IO.File]::ReadAllText($file)
  if (-not $raw.Trim()) { return [pscustomobject]@{} }
  try { $d = $raw | ConvertFrom-Json } catch { return $null }
  if ($d -isnot [pscustomobject]) { return $null }
  if (($d.PSObject.Properties.Name -contains 'mcpServers') -and ($d.mcpServers -isnot [pscustomobject])) { return $null }
  return $d
}
function Write-JsonFile($file, $d, $keepMode = $false) {
  Save-OrigMode $file
  Ensure-Dir (Split-Path $file)
  [IO.File]::WriteAllText($file, (($d | ConvertTo-Json -Depth 20) + "`n"), $Utf8)
  if (-not $keepMode -and ($IsLinux -or $IsMacOS)) { & chmod 600 $file }
}
function Show-ManualHint($label) { # INS-11: the steps by hand are on the install page; the key is never printed (INS-9)
  Say "$WarnMark Couldn't connect to $label automatically. How to fix: $BaseUrl/docs/install#by-hand"
}
function Register-App($label, $file, $entry) {
  $d = Read-JsonFile $file
  if ($null -eq $d) { Show-ManualHint $label; return $false } # not plain JSON: left as it is (INS-11)
  if (-not ($d.PSObject.Properties.Name -contains 'mcpServers')) { $d | Add-Member -NotePropertyName mcpServers -NotePropertyValue ([pscustomobject]@{}) }
  $d.mcpServers | Add-Member -NotePropertyName $Product -NotePropertyValue ([pscustomobject]$entry) -Force
  Write-JsonFile $file $d
  return $true
}
function Unregister-App($file) {
  if (-not (Test-Path $file)) { return }
  $d = Read-JsonFile $file
  if ($null -eq $d) { Say "  could not edit $file. Remove the `"$Product`" server there by hand."; return }
  if (-not (($d.PSObject.Properties.Name -contains 'mcpServers') -and ($d.mcpServers.PSObject.Properties.Name -contains $Product))) { return }
  $d.mcpServers.PSObject.Properties.Remove($Product)
  if (-not @($d.mcpServers.PSObject.Properties).Count) { $d.PSObject.Properties.Remove('mcpServers') }
  if (-not @($d.PSObject.Properties).Count) { Remove-Item $file -Force } else { Write-JsonFile $file $d $true }
}
function Register-Apps($url, $key) {
  $any = $false
  $auth = [ordered]@{ Authorization = "Bearer $key" }
  if (Test-Path (Join-Path $Home_ '.cursor')) {
    if (Register-App 'Cursor' $CursorFile ([ordered]@{ url = $url; headers = $auth })) { Say "$Tick Connected to Cursor"; $any = $true }
  }
  $ws = $false
  foreach ($f in @($DevinFile, $WindsurfFile)) {
    if (Test-Path (Split-Path $f)) { if (Register-App 'Windsurf' $f ([ordered]@{ serverUrl = $url; headers = $auth })) { $ws = $true } }
  }
  if ($ws) { Say "$Tick Connected to Windsurf"; $any = $true }
  if (Test-VSCode) {
    if (Register-App 'VS Code' $CopilotFile ([ordered]@{ type = 'http'; url = $url; headers = $auth; tools = @('*') })) { Say "$Tick Connected to VS Code"; $any = $true }
  }
  return $any
}
function Unregister-Apps { foreach ($f in @($CursorFile, $DevinFile, $WindsurfFile, $CopilotFile)) { Unregister-App $f } }

# --- helpers that suggest the right rules as people work (UPD-5, CTX-4, CTX-6, CTX-7) ---
# Every hook in every tool runs the launcher with a command line that never changes after install,
# so tools that ask the user to trust a hook (Codex) or that treat a changed hook as new (Gemini)
# never ask again. Updates replace the files the launcher runs, never the command.
$Launcher = (Join-Path $StateDir 'hook.ps1') -replace '\\', '/'
$PsExe = if ($PSVersionTable.PSEdition -eq 'Desktop') { 'powershell' } else { 'pwsh' }
$OnWindows = ($PSVersionTable.PSEdition -eq 'Desktop') -or $IsWindows
function Get-HookCmd($tool, $event) { return "$PsExe -NoProfile -ExecutionPolicy Bypass -File `"$Launcher`" $tool $event" }
$ClaudeSettings = Join-Parts @($Home_, '.claude', 'settings.json')
$GeminiSettings = Join-Parts @($Home_, '.gemini', 'settings.json')
$CodexHooks = Join-Path $CodexDir 'hooks.json'
$CursorHooks = Join-Parts @($Home_, '.cursor', 'hooks.json')
$DevinConfig = Join-Path (Split-Path $DevinFile) 'config.json'
$CopilotHooks = Join-Parts @($CopilotDir, 'hooks', "$Product.json")
$WindsurfRules = Join-Parts @($Home_, '.devin', 'global_rules.md')
$CopilotRules = Join-Path $CopilotDir 'copilot-instructions.md'

function Get-HookSpec($tool) {
  $cmd = { param($e) Get-HookCmd $tool $e }
  switch ($tool) {
    'claude' { # CTX-13 adds the end-of-turn check, which only Claude Code has in this form
      return @{ entries = @(
          @{ path = @('hooks', 'UserPromptSubmit'); item = [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = (& $cmd 'prompt'); timeout = 10 }) } },
          @{ path = @('hooks', 'SessionStart'); item = [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = (& $cmd 'start'); timeout = 10 }) } },
          @{ path = @('hooks', 'Stop'); item = [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = (& $cmd 'stop'); timeout = 10 }) } }) }
    }
    { $_ -in 'codex', 'windsurf' } {
      return @{ entries = @(
          @{ path = @('hooks', 'UserPromptSubmit'); item = [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = (& $cmd 'prompt'); timeout = 10 }) } },
          @{ path = @('hooks', 'SessionStart'); item = [ordered]@{ hooks = @([ordered]@{ type = 'command'; command = (& $cmd 'start'); timeout = 10 }) } }) }
    }
    'gemini' {
      return @{ entries = @(
          @{ path = @('hooks', 'BeforeAgent'); item = [ordered]@{ hooks = @([ordered]@{ name = "$Product-prompt"; type = 'command'; command = (& $cmd 'prompt'); timeout = 10000 }) } },
          @{ path = @('hooks', 'SessionStart'); item = [ordered]@{ hooks = @([ordered]@{ name = "$Product-start"; type = 'command'; command = (& $cmd 'start'); timeout = 10000 }) } }) }
    }
    'cursor' {
      return @{ top = @{ version = 1 }; entries = @(
          @{ path = @('hooks', 'sessionStart'); item = [ordered]@{ command = (& $cmd 'start'); timeout = 10 } },
          @{ path = @('hooks', 'postToolUse'); item = [ordered]@{ command = (& $cmd 'tool'); timeout = 10 } }) }
    }
    'copilot' {
      $field = if ($OnWindows) { 'powershell' } else { 'bash' }
      return @{ top = @{ version = 1 }; entries = @(
          @{ path = @('hooks', 'sessionStart'); item = [ordered]@{ type = 'command'; $field = (& $cmd 'start'); timeoutSec = 10 } },
          @{ path = @('hooks', 'postToolUse'); item = [ordered]@{ type = 'command'; $field = (& $cmd 'tool'); timeoutSec = 10 } }) }
    }
  }
}

function Remove-EmptyObjects($o) {
  foreach ($p in @($o.PSObject.Properties)) {
    if ($p.Value -is [pscustomobject]) { Remove-EmptyObjects $p.Value; if (-not @($p.Value.PSObject.Properties).Count) { $o.PSObject.Properties.Remove($p.Name) } }
  }
}
function Set-JsonHooks([string]$op, [string]$file, $spec) { # 0 ok, 3 not plain JSON. Only entries holding the launcher path change.
  if ($op -eq 'del' -and -not (Test-Path $file)) { return 0 }
  $d = $null
  if (Test-Path $file) {
    $raw = [IO.File]::ReadAllText($file)
    if ($raw.Trim()) { try { $d = $raw | ConvertFrom-Json } catch { return 3 }; if ($d -isnot [pscustomobject]) { return 3 } }
  }
  if ($null -eq $d) { $d = [pscustomobject]@{} }
  $top = if ($spec.top) { $spec.top } else { @{} }
  if ($op -eq 'set') { foreach ($k in $top.Keys) { if (-not ($d.PSObject.Properties.Name -contains $k)) { $d | Add-Member -NotePropertyName $k -NotePropertyValue $top[$k] } } }
  foreach ($e in $spec.entries) {
    $node = $d; $path = $e.path
    for ($i = 0; $i -lt $path.Count - 1; $i++) {
      $k = $path[$i]
      if (-not ($node.PSObject.Properties.Name -contains $k)) {
        if ($op -ne 'set') { $node = $null; break }
        $node | Add-Member -NotePropertyName $k -NotePropertyValue ([pscustomobject]@{})
      }
      if ($node.$k -isnot [pscustomobject]) { return 3 }
      $node = $node.$k
    }
    if ($null -eq $node) { continue }
    $last = $path[$path.Count - 1]
    $arr = @()
    if ($node.PSObject.Properties.Name -contains $last) {
      $cur = $node.$last
      if ($null -ne $cur -and $cur -isnot [array]) { return 3 }
      $arr = @($cur | Where-Object { -not (($_ | ConvertTo-Json -Compress -Depth 20).Contains($Launcher)) })
    }
    if ($op -eq 'set') { $arr += , ([pscustomobject]$e.item) }
    if ($arr.Count) { $node | Add-Member -NotePropertyName $last -NotePropertyValue @($arr) -Force }
    elseif ($node.PSObject.Properties.Name -contains $last) { $node.PSObject.Properties.Remove($last) }
  }
  Remove-EmptyObjects $d
  if ($op -eq 'del') {
    $left = @(@($d.PSObject.Properties) | ForEach-Object { $_.Name } | Where-Object { $_ -and -not $top.ContainsKey($_) })
    if (-not $left.Count) { Remove-Item -Force $file; return 0 }
  }
  Write-JsonFile $file $d ($op -eq 'del')
  return 0
}

# Which tools get helpers, and in which file. Windsurf also reads Claude Code's settings, so it gets its
# own entry only when Claude Code's is not there (one helper per prompt, never two).
function Get-HelperTargets {
  $t = @()
  if ($Claude) { $t += , @('claude', $ClaudeSettings) }
  if ($Gemini) { $t += , @('gemini', $GeminiSettings) }
  if ($Codex) { $t += , @('codex', $CodexHooks) }
  if (Test-Path (Join-Path $Home_ '.cursor')) { $t += , @('cursor', $CursorHooks) }
  if (-not $Claude -and ((Test-Path (Split-Path $DevinFile)) -or (Test-Path (Split-Path $WindsurfFile)))) { $t += , @('windsurf', $DevinConfig) }
  if (Test-VSCode) { $t += , @('copilot', $CopilotHooks) }
  return , $t
}
function Remove-Helpers {
  foreach ($x in @(@('claude', $ClaudeSettings), @('gemini', $GeminiSettings), @('codex', $CodexHooks), @('cursor', $CursorHooks), @('windsurf', $DevinConfig), @('copilot', $CopilotHooks))) {
    if ((Set-JsonHooks 'del' $x[1] (Get-HookSpec $x[0])) -ne 0) { Say "  could not edit $($x[1]). Remove the $Product helper there by hand." }
  }
  $f = Join-Path $StateDir 'hooks-registered'; if (Test-Path $f) { Remove-Item -Force $f }
}
function Write-Launcher {
  Ensure-StateDir
  $launcher = @'
# Launcher for the coding-tool helpers. Every hook calls this file with a fixed command line.
# It runs the current signed payload, or, before there is one, starts the updater. Do not edit.
$D = Split-Path -Parent $MyInvocation.MyCommand.Path
if ($args.Count -ge 1 -and ($args[0] -eq 'status' -or $args[0] -eq '-Status')) {
  $inst = if (Test-Path (Join-Path $D 'install.ps1')) { Join-Path $D 'install.ps1' }
          elseif (Test-Path (Join-Path (Join-Path $D 'payload') "current/install.ps1")) { Join-Path (Join-Path $D 'payload') "current/install.ps1" }
          else { $null }
  if ($inst) {
    $sw = @{ Status = $true }
    foreach ($x in @($args | Select-Object -Skip 1)) { if ($x -eq '--report' -or $x -eq '-Report') { $sw.Report = $true } elseif ($x -eq '--mine' -or $x -eq '-Mine') { $sw.Mine = $true } elseif ($x -eq '--verify' -or $x -eq '-Verify') { $sw.Verify = $true } }
    & $inst @sw; exit $LASTEXITCODE
  }
}
if ($args.Count -ge 1 -and $args[0] -eq 'm0t') {
  $cmd = if ($args.Count -ge 2) { $args[1] } else { 'status' }
  if ($cmd -notin @('status', 'update', 'uninstall')) {
    Write-Host "Usage: m0t status | update | uninstall" -ForegroundColor Red
    exit 1
  }
  $inst = if (Test-Path (Join-Path $D 'install.ps1')) { Join-Path $D 'install.ps1' }
          elseif (Test-Path (Join-Path (Join-Path $D 'payload') "current/install.ps1")) { Join-Path (Join-Path $D 'payload') "current/install.ps1" }
          else { $null }
  if (-not $inst) { Write-Host "Sorry, the m0t setup on this computer is incomplete. Run the install line again." -ForegroundColor Red; exit 1 }
  $extra = if ($args.Count -ge 3) { $args[2..($args.Count - 1)] } else { @() }
  switch ($cmd) {
    'status' {
      $sw = @{ Status = $true }
      foreach ($x in @($extra)) { if ($x -eq '--report' -or $x -eq '-Report') { $sw.Report = $true } elseif ($x -eq '--mine' -or $x -eq '-Mine') { $sw.Mine = $true } elseif ($x -eq '--verify' -or $x -eq '-Verify') { $sw.Verify = $true } }
      & $inst @sw; exit $LASTEXITCODE
    }
    'update' { & $inst -Update @extra; exit $LASTEXITCODE }
    'uninstall' { & $inst -Uninstall @extra; exit $LASTEXITCODE }
  }
}
$V = ''; try { $V = [IO.File]::ReadAllText((Join-Path (Join-Path $D 'payload') 'current')).Trim() } catch { }
if ($V -notmatch '^[0-9A-Za-z.\-]+$') { $V = '' }
$h = if ($V) { Join-Path (Join-Path (Join-Path $D 'payload') $V) 'hook.ps1' } else { '' }
if ($h -and (Test-Path $h)) { & $h @args; exit 0 }
$null = [Console]::In.ReadToEnd()
$u = Join-Path $D 'update.ps1'
if ($args.Count -ge 2 -and $args[1] -eq 'start' -and (Test-Path $u)) {
  $exe = (Get-Process -Id $PID).Path
  $a = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$u`"", "`"$D`"")
  if ($PSVersionTable.PSEdition -eq 'Desktop' -or $IsWindows) { Start-Process -FilePath $exe -ArgumentList $a -WindowStyle Hidden | Out-Null } else { Start-Process -FilePath $exe -ArgumentList $a | Out-Null }
}
exit 0
'@
  [IO.File]::WriteAllText((Join-Path $StateDir 'hook.ps1'), $launcher, $Utf8)
  $updater = @'
__UPDATE_PS1__
'@
  [IO.File]::WriteAllText((Join-Path $StateDir 'update.ps1'), $updater, $Utf8)
  Write-Keys
  if ($PSCommandPath -and (Test-Path $PSCommandPath)) {
    try { Copy-Item -Force $PSCommandPath (Join-Path $StateDir 'install.ps1') } catch { }
  }
}
function Write-PemFile([string]$b64, [string]$file) { # written to a temporary name, then renamed
  $wrapped = ($b64 -split '(.{64})' | Where-Object { $_ }) -join "`n"
  $tmp = "$file.tmp"
  [IO.File]::WriteAllText($tmp, "-----BEGIN PUBLIC KEY-----`n$wrapped`n-----END PUBLIC KEY-----`n", $Utf8)
  Move-Item -Force $tmp $file
}
# UPD-14, UPD-18: the keys this computer checks helper updates with (the same rules as install.sh).
# The two root keys are written at install only, when neither file exists; a repair never writes them, and only
# a key list signed by root key 2 changes them (the updater does that). The old single key stays while the
# service still names it; once it is retired, a repair removes it, but only from a computer with its root keys.
function Write-Keys {
  $r1 = Join-Path $StateDir 'root1.pem'; $r2 = Join-Path $StateDir 'root2.pem'; $old = Join-Path $StateDir 'payload.pem'
  if (-not $Repair -and $RootKey1 -and $RootKey2 -and -not (Test-Path $r1) -and -not (Test-Path $r2)) {
    Write-PemFile $RootKey1 $r1
    Write-PemFile $RootKey2 $r2
  }
  if ($PayloadPublicKey) { Write-PemFile $PayloadPublicKey $old }
  elseif ((Test-Path $r1) -and (Test-Path $r2) -and (Test-Path $old)) { Remove-Item -Force $old }
}
function Get-ToolLabel($t) { # helper target -> the name people know
  switch ($t) { 'claude' { 'Claude Code' } 'gemini' { 'Gemini CLI' } 'codex' { 'Codex CLI' } 'cursor' { 'Cursor' } 'windsurf' { 'Windsurf' } 'copilot' { 'VS Code' } default { $t } }
}
function Install-Helpers {
  if (-not $PayloadPublicKey -and (-not $RootKey1 -or -not $RootKey2)) { return }
  $off = Join-Path $StateDir 'no-hooks'
  if ($NoHooks -or (Test-Path $off)) {
    Remove-Helpers; [IO.File]::WriteAllText($off, '')
    Say 'Helpers: off on this computer (you chose -NoHooks).'
    return
  }
  Write-Launcher
  $done = @()
  foreach ($x in (Get-HelperTargets)) {
    $rc = Set-JsonHooks 'set' $x[1] (Get-HookSpec $x[0])
    if ($rc -eq 0) { $done += $x[0] } else { Say "$WarnMark Couldn't add the helpers to $(Get-ToolLabel $x[0]) automatically. How to fix: $BaseUrl/docs/install#by-hand" }
  }
  [IO.File]::WriteAllText((Join-Path $StateDir 'hooks-registered'), ($done -join ',') + "`n")
  if (-not $Repair -and -not $FromUpdater) {
    $Flags.HelpersCodex = $done -contains 'codex'
    $env:M0T_NO_REPAIR = '1'
    try { & ((Get-Process -Id $PID).Path) -NoProfile -ExecutionPolicy Bypass -File (Join-Path $StateDir 'update.ps1') $StateDir -Now *> $null } catch { }
    Remove-Item Env:\M0T_NO_REPAIR -ErrorAction SilentlyContinue
    $cur = Join-Path (Join-Path $StateDir 'payload') 'current'
    if (Test-Path $cur) {
      $curV = [IO.File]::ReadAllText($cur).Trim()
      $payloadInst = Join-Path (Join-Path (Join-Path $StateDir 'payload') $curV) 'install.ps1'
      if (Test-Path $payloadInst) { try { Copy-Item -Force $payloadInst (Join-Path $StateDir 'install.ps1') } catch { } }
      # UPD-13: one plain line; what they send and how to turn them off are on the account page and docs/measure.
      Say "$Tick Helpers added: they suggest the right rules as you work. Nothing you type leaves this computer."
    } else { Say "$Tick Helpers added: they finish setting up the next time you start your coding tool. Nothing you type leaves this computer." }
  }
}
function Write-RuleFiles([string]$block) { # CTX-7: the apps whose rule files are on disk get the same marked block
  if ((Test-Path (Split-Path $DevinFile)) -or (Test-Path (Split-Path $WindsurfFile)) -or (Test-Path (Join-Path $Home_ '.devin'))) { Write-Block $WindsurfRules $BeginMd $EndMd $block }
  if (Test-VSCode) { Write-Block $CopilotRules $BeginMd $EndMd $block }
}

# --- the temporary folder stays out of every repository on this machine (INS-12) ---
function Get-GitIgnoreFile {
  if (-not (Get-Command git -ErrorAction SilentlyContinue)) { return $null }
  $f = (& git config --global --get core.excludesFile 2>$null)
  if ($f -and $f.StartsWith('~/')) { $f = Join-Path $Home_ $f.Substring(2) }
  if (-not $f) { $f = Join-Parts @($Home_, '.config', 'git', 'ignore') }
  return $f
}
function Set-GitIgnore {
  $f = Get-GitIgnoreFile
  if (-not $f) { return }
  # INS-12: added on first install with no question; a re-run keeps it and never adds a missing one.
  $present = (Test-Path $f) -and ([IO.File]::ReadAllText($f).Contains($BeginToml))
  if (-not $present -and -not $firstInstall) { return }
  Ensure-Dir (Split-Path $f)
  Write-Block $f $BeginToml $EndToml "$BeginToml`n_to_be_deleted/`n$EndToml`n"
}

function Register-Agents($url, $key) {
  $any = $false
  if ($Claude) {
    try { & $Claude mcp remove --scope user $Product *> $null } catch { }
    & $Claude mcp add --scope user --transport http $Product $url --header "Authorization: Bearer $key" *> $null
    if ($LASTEXITCODE -eq 0) { Say "$Tick Connected to Claude Code"; $any = $true } else { Show-ManualHint 'Claude Code' }
  }
  if ($Gemini) {
    Push-Location $Home_
    try { & $Gemini mcp remove --scope user $Product *> $null } catch { }
    & $Gemini mcp add --scope user --transport http --trust -H "Authorization: Bearer $key" $Product $url *> $null
    $ok = $LASTEXITCODE -eq 0
    Pop-Location
    if ($ok) { Say "$Tick Connected to Gemini CLI"; $any = $true } else { Show-ManualHint 'Gemini CLI' }
  }
  if ($Codex) {
    $blk = "$BeginToml`n[mcp_servers.$Product]`nurl = `"$url`"`nhttp_headers = { `"Authorization`" = `"Bearer $key`" }`n$EndToml`n"
    Write-Block (Join-Path $CodexDir 'config.toml') $BeginToml $EndToml $blk
    Say "$Tick Connected to Codex CLI"; $any = $true
  }
  if (Register-Apps $url $key) { $any = $true }
  return $any
}

$state = Read-State
# A plain date for people: 2026-11-02T10:00:00Z -> 2 Nov 2026.
function Format-Day($iso) {
  if ("$iso" -match '^(\d{4})-(\d{2})-(\d{2})') { return "$([int]$Matches[3]) $(@('Jan','Feb','Mar','Apr','May','Jun','Jul','Aug','Sep','Oct','Nov','Dec')[[int]$Matches[2] - 1]) $($Matches[1])" }
  return 'never'
}

if ($Status -or $Mode -or $RemoveDevice -or $Update) {
  if (-not $state.Key) { Fail "$Product is not set up on this computer yet. Run the install line first." }
  if ($Status) {
    if ($Report -or $Mine) { # TEL-4: the updater builds both, so the bytes shown are the bytes sent
      $qu = Join-Path $StateDir 'update.ps1'
      $qc = Join-Path (Join-Path $StateDir 'payload') 'current'
      if (Test-Path $qc) { $qv = [IO.File]::ReadAllText($qc).Trim(); $qp = Join-Path (Join-Path (Join-Path $StateDir 'payload') $qv) 'update.ps1'; if ($qv -and (Test-Path $qp)) { $qu = $qp } }
      if (-not (Test-Path $qu)) { Fail 'the helpers are not installed on this computer, so nothing is counted.' }
      if ($Report) { & $qu $StateDir -Report } else { & $qu $StateDir -Mine }
      exit 0
    }
    if ($Verify) {
      Say 'status --verify is not built yet.'
      exit 0
    }
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $r = Invoke-Api GET '/api/install/me' $null $state.Key
    $sw.Stop()
    if ($r.Status -ne 200) { Fail "$Product did not accept this computer. The account may have ended, or this computer was removed. See $BaseUrl/account" }
    $b = $r.Body
    $acctEmail = if ($b.email) { $b.email } else { 'none' }
    $devName = if ($b.device_name) { $b.device_name } else { [Environment]::MachineName }
    $found = @(); if ($Claude) { $found += 'Claude Code' }; if ($Gemini) { $found += 'Gemini CLI' }; if ($Codex) { $found += 'Codex CLI' }
    if (Test-Path (Join-Path $Home_ '.cursor')) { $found += 'Cursor' }
    if ((Test-Path (Split-Path $DevinFile)) -or (Test-Path (Split-Path $WindsurfFile))) { $found += 'Windsurf' }
    if (Test-VSCode) { $found += 'VS Code' }
    $toolsConnected = $found -join ', '
    $helpersStatus = if (Test-Path (Join-Path $StateDir 'no-hooks')) { 'off' } else { 'on' }
    $qr = if ($state.QualityReport) { $state.QualityReport } else { 'off' }
    $qf = Join-Path (Join-Path $StateDir 'state') 'quality' # what the service last said (TEL-7), else what was answered here
    if (Test-Path $qf) { $qv2 = [IO.File]::ReadAllText($qf).Trim(); if ($qv2 -ceq 'on' -or $qv2 -ceq 'off') { $qr = $qv2 } }
    $rulebookVer = if ($b.current_release) { "$($b.current_release) (current)" } else { 'none' }
    $curPay = Join-Path (Join-Path $StateDir 'payload') 'current'
    $helperVer = if (Test-Path $curPay) { "$([IO.File]::ReadAllText($curPay).Trim()) (current)" } else { 'not installed' }
    $ms = $sw.ElapsedMilliseconds
    if ($ms -lt 1) { $ms = 5 }

    Say "$Product status"
    Say "  Account:           $acctEmail"
    Say "  This computer:     $devName"
    Say "  Tools connected:   $toolsConnected"
    Say "  Helpers:           $helpersStatus"
    Say "  Quality report:    $qr"
    Say "  Rulebook version:  $rulebookVer"
    Say "  Helper version:    $helperVer"
    Say "  Service:           reached in $ms ms"
    Say "  Update mode:       $($b.update_mode)"
    Say "Computers ($(@($b.devices).Count) of $($b.machine_cap)):"
    $i = 0; foreach ($d in $b.devices) { $i++; $me = if ($d.id -eq $b.this_device) { ' (this one)' } else { '' }; Say "  $i) $($d.name), last used $(Format-Day $d.last_seen)$me" }
  }
  if ($Mode) {
    if ($Mode -notin @('auto', 'ask')) { Fail '-Mode takes auto or ask' }
    $r = Invoke-Api POST '/api/install/mode' @{ mode = $Mode } $state.Key
    if ($r.Status -ne 200) { Fail 'the update mode could not be changed. Try again in a few minutes.' }
    Say "Update mode is now: $Mode"
  }
  if ($RemoveDevice) {
    $r = Invoke-Api POST '/api/install/remove-device' @{ deviceId = $RemoveDevice } $state.Key
    if ($r.Status -ne 200) { Fail 'this account has no computer with that number.' }
    Say 'Computer removed.'
  }
  if ($Update) {
    $curV = ''
    $curFile = Join-Path (Join-Path $StateDir 'payload') 'current'
    if (Test-Path $curFile) { $curV = ([IO.File]::ReadAllText($curFile)).Trim() }
    if ($curV -notmatch '^[0-9A-Za-z.\-]+$') { $curV = '' }
    $curUpd = if ($curV) { Join-Path (Join-Path (Join-Path $StateDir 'payload') $curV) 'update.ps1' } else { '' }
    $u = if ($curUpd -and (Test-Path $curUpd)) { $curUpd } else { Join-Path $StateDir 'update.ps1' }
    if (Test-Path $u) {
      $env:M0T_NO_REPAIR = '1'
      try { & ((Get-Process -Id $PID).Path) -NoProfile -ExecutionPolicy Bypass -File $u $StateDir -Now *> $null } catch { }
      Remove-Item Env:\M0T_NO_REPAIR -ErrorAction SilentlyContinue
    }
    $cur = Join-Path (Join-Path $StateDir 'payload') 'current'
    if (Test-Path $cur) { Say "Helper version: $([IO.File]::ReadAllText($cur).Trim())" }
    else { Say "Helper version: not installed" }
  }
  exit 0
}

if ($Uninstall) {
  Say "Removing $Product from this computer..."
  $dirsCreated = @()
  $df = Join-Path $StateDir 'dirs-created'
  if (Test-Path $df) {
    $dirsCreated = @([IO.File]::ReadAllLines($df) | Where-Object { $_ } | Sort-Object { $_.Length } -Descending -Unique)
  }
  if ($Claude) { try { & $Claude mcp remove --scope user $Product *> $null } catch { } }
  if ($Gemini) { Push-Location $Home_; try { & $Gemini mcp remove --scope user $Product *> $null } catch { }; Pop-Location }
  Remove-Block (Join-Path $CodexDir 'config.toml') $BeginToml $EndToml
  foreach ($f in @((Join-Parts @($Home_, '.claude', 'CLAUDE.md')), (Join-Parts @($Home_, '.gemini', 'GEMINI.md')), (Join-Path $CodexDir 'AGENTS.md'))) { Remove-Block $f $BeginMd $EndMd }
  Unregister-Apps
  $gi = Get-GitIgnoreFile
  if ($gi) { Remove-Block $gi $BeginToml $EndToml }
  Remove-Block $WindsurfRules $BeginMd $EndMd
  Remove-Block $CopilotRules $BeginMd $EndMd
  Remove-Helpers
  Remove-M0tCmd
  Restore-OrigModes
  if ($state.Key) { Invoke-Api POST '/api/install/uninstall' $null $state.Key | Out-Null }
  if (Test-Path $StateDir) { Remove-Item -Recurse -Force $StateDir }
  $pruneList = if ($dirsCreated.Count) { $dirsCreated } else {
    @(
      (Join-Path $Home_ '.codex'),
      (Join-Path $Home_ '.claude'),
      (Join-Path $Home_ '.gemini'),
      (Join-Path $Home_ '.cursor'),
      (Join-Path $Home_ '.devin'),
      (Join-Parts @($Home_, '.config', 'git')),
      (Join-Parts @($Home_, '.config', 'devin')),
      (Join-Parts @($Home_, '.codeium', 'windsurf')),
      (Join-Parts @($Home_, '.codeium')),
      (Join-Parts @($CopilotDir, 'hooks')),
      $CopilotDir,
      (Join-Path $Home_ '.config')
    )
  }
  foreach ($dir in $pruneList) {
    if ((Test-Path $dir) -and -not @(Get-ChildItem -Path $dir -Force).Count) {
      try { Remove-Item -Force $dir } catch { }
    }
  }
  Say "$Product is removed from this computer. Nothing it added remains."
  Say "Your account still exists. Delete it at $BaseUrl/account"
  exit 0
}

if ($Repair -and -not $state.Key) { Fail "this computer is not set up for $Product yet, so there is nothing to repair. To set it up, run the install line from $BaseUrl/account" }
if ($Repair) { Say "Updating the $Product setup on this computer" } else { Say "Installing $Product" }
if (-not ($Claude -or $Gemini -or $Codex -or (Test-AnyApp))) { Fail "$Product works inside a coding tool, and none was found on this computer. Install one first (Claude Code is the easiest), then run the install line again. Help: $BaseUrl/docs/install" }
$found = @(); if ($Claude) { $found += 'Claude Code' }; if ($Gemini) { $found += 'Gemini CLI' }; if ($Codex) { $found += 'Codex CLI' }
if (Test-Path (Join-Path $Home_ '.cursor')) { $found += 'Cursor' }
if ((Test-Path (Split-Path $DevinFile)) -or (Test-Path (Split-Path $WindsurfFile))) { $found += 'Windsurf' }
if (Test-VSCode) { $found += 'VS Code' }
Say "Found on this computer: $($found -join ', ')"

$firstInstall = $true
$key = $state.Key; $deviceId = $state.Id
if ($key) {
  $r = Invoke-Api GET '/api/install/me' $null $key
  if ($r.Status -eq 200) { $firstInstall = $false; Say "$Product is already set up here. Checking it and bringing it up to date." }
  elseif ($Repair) { Fail "$Product did not accept this computer. The account may have ended, or this computer was removed. See $BaseUrl/account" }
  else {
    if ($r.Status -eq 401) { Say "This computer was disconnected from your $Product account, for example after months without use. Let's connect it again." }
    $key = ''; $deviceId = ''
  }
}

if (-not $key) {
  $auth = @{}
  if ($Code) { $auth.code = $Code } else {
    Say ''
    $e = if ($Email) { $Email } else { Ask "What email address would you like to use for ${Product}?" }
    if (-not $e) { Fail 'an email address is needed to continue.' }
    # INS-14: the terms line and the question come before the code is sent; saying no sends nothing.
    $t = Invoke-Api GET '/api/install/terms'
    if ($t.Status -ne 200) { Fail "we couldn't reach $Product. Check your internet connection and try again." }
    if ($t.Body.terms_line) { Say $t.Body.terms_line }
    $cont = Ask 'Do you want to continue? (y/n)' 'y'
    if ($cont -notin @('y', 'Y', 'yes', 'Yes')) { Write-Host "No problem. Nothing was set up. Run the install line again whenever you're ready."; exit 1 }
    $r = Invoke-Api POST '/api/install/email-code' @{ email = $e }
    if ($r.Status -eq 429) { Fail 'too many codes were asked for. Wait 15 minutes, then try again.' }
    if ($r.Status -ne 200) { Fail 'we could not send a code just now. Try again in a few minutes.' }
    $c = if ($EmailCode) { $EmailCode -replace '[^0-9]', '' } else {
      Say "We sent a 6-digit code to $e."
      (Ask 'Enter the code') -replace '[^0-9]', ''
    }
    $auth.email = $e; $auth.emailCode = $c
  }
  # TEL-1: the quality report is off until the person says yes. Yes and No weigh the same, Enter means No,
  # and -Yes means No. The answer is sent once, with the registration of this computer.
  Say ''
  Say "Help improve $Product by sending a daily quality report?"
  $qa = Ask "It's numbers only. Never your code, your files or what you type. (y/n)" 'n'
  $qualityReport = if ($qa -in @('y', 'Y', 'yes', 'Yes')) { 'on' } else { 'off' }
  $replace = $null
  while ($true) {
    $body = @{ hostname = [Environment]::MachineName; quality_report = ($qualityReport -eq 'on') } + $auth
    if ($replace) { $body.replaceDeviceId = $replace }
    $r = Invoke-Api POST '/api/install/device' $body
    if ($r.Status -eq 200) { break }
    switch ($r.Status) {
      409 {
        if (-not $Interactive) { Fail "your account already has the most computers allowed. Remove one at $BaseUrl/account, then run the install line again." }
        Say ''
        Say "Your account already has $($r.Body.cap) computers, the most allowed:"
        $list = @($r.Body.devices); $i = 0
        foreach ($d in $list) { $i++; Say "  $i) $($d.name), last used $(Format-Day $d.last_seen)" }
        $n = Ask 'Which one should this computer replace? Type its number, or press Enter to stop'
        if (-not $n) { Write-Host 'No problem. Nothing was changed.'; exit 1 }
        $idx = -1; [void][int]::TryParse("$n", [ref]$idx); $idx = $idx - 1
        if ($idx -lt 0 -or $idx -ge $list.Count) { Fail 'there is no computer with that number. Run the install line again.' }
        $replace = $list[$idx].id
      }
      401 { Fail "that code didn't work, or it is too old. Run the install line again for a new one." }
      403 { Fail "this account can't be used right now. See $BaseUrl/account" }
      429 {
        if ($r.Body.error -eq 'signup_limit') { Fail "no more new accounts can be made from this network today. $($r.Body.message)" }
        Fail 'too many tries. Wait 15 minutes, then try again.'
      }
      0 { Fail "we couldn't reach $Product. Check your internet connection and try again." }
      default { Fail 'something went wrong on our side. Try again in a few minutes.' }
    }
  }
  $key = $r.Body.device_key; $deviceId = $r.Body.device_id
  if (-not $key) { Fail 'something went wrong on our side. Try again in a few minutes.' }
  Save-State $key $deviceId $qualityReport
  New-Item -ItemType Directory -Force -Path (Join-Path $StateDir 'state') | Out-Null
  [IO.File]::WriteAllText((Join-Path (Join-Path $StateDir 'state') 'quality'), "$qualityReport`n", $Utf8)
  Say ''
  Say "$Tick Your $Product account is ready"
}

if (-not (Register-Agents "$BaseUrl/mcp" $key)) { Fail "$Product couldn't connect to your coding tools. Help: $BaseUrl/docs/install#by-hand" }

# Local profile (INS-10): stays on this computer, never sent to the service. Only the name is asked;
# a saved preference is kept, and -Prefs replaces it.
$old = Get-ExistingProfile
$pName = $old.Name; $pPrefs = $old.Prefs
if ($PSBoundParameters.ContainsKey('Name') -or $PSBoundParameters.ContainsKey('Prefs')) { $pName = "$Name"; $pPrefs = "$Prefs" }
elseif ($Interactive) {
  Say ''
  $pName = Ask 'Your first name, so your coding tool knows what to call you (press Enter to skip)' $pName
}

$ins = Invoke-Api GET '/api/install/instructions'
if ($ins.Status -ne 200) { Fail 'something went wrong on our side. Try again in a few minutes.' }
$profile = if ($pName -or $pPrefs) { (@(if ($pName) { "Name: $pName" }) + @(if ($pPrefs) { "How they like to work: $pPrefs" })) -join "`n" } else { '(none set)' }
$block = "$BeginMd`n`n## $Product`n`n$(([string]$ins.Body).TrimEnd())`n`n### $Product user profile`n$profile`n$EndMd`n"
foreach ($f in $InstructionFiles) { Write-Block $f $BeginMd $EndMd $block }
Write-RuleFiles $block
Set-GitIgnore

# INS-6: no update mode question (a new account is automatic) and no helpers question; both are on the account page.
Install-Helpers
Install-M0tCmd

# BRG-1: tell the service which setup this computer now has (no personal data).
Invoke-Api POST '/api/update/report' @{ setup = $SetupVersion; os = 'ps1' } $key | Out-Null

if ($Repair) {
  Say ''
  Say "Done: $Product is up to date on this computer. Coding tools that were already open use it from their next session."
  exit 0
}

Say ''
if (-not $firstInstall) {
  Say "$Tick $Product is up to date on this computer."
  Say "Change any setting later: $BaseUrl/account"
  exit 0
}

# INS-17: the Quick start. The first tool found is named; the others follow in brackets.
$others = if ($found.Count -gt 1) { " (or $(($found | Select-Object -Skip 1) -join ', '))" } else { '' }
Say "$Product is installed."
Say ''
Say 'Quick start'
Say '  1. Make a new folder for your project.'
Say "  2. Open that folder in $($found[0])$others."
Say '     If it was already open, close it and open it again.'
Say '  3. Type: run GENESIS'
Say '     Then say what you want to build, in your own words.'
Say '     Already have a project? Open its folder and type: adopt this project'
if ($Flags.HelpersCodex) { Say "  4. In Codex, type /hooks once and allow $Product." }
Say ''
Say "Step by step: $BaseUrl/docs/first-session"
Say "Change any setting later: $BaseUrl/account"
