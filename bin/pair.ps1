<#
  Opt-in, local exchanges between a single Codex thread and Claude Code session.
  Run in the shared project directory. No install, hooks or resident watcher.
#>
[CmdletBinding()]
param(
  [Parameter(Position=0, Mandatory)]
  [ValidateSet('bind','ask','listen','reply','read','cancel','status','unbind','watch','stop')]
  [string]$Command,
  [Parameter(Mandatory)]
  [ValidatePattern('\A[a-zA-Z0-9][a-zA-Z0-9_-]{0,47}\z')]
  [string]$Box,
  [string]$Id,
  [string]$Body,
  [string]$BodyFile,
  [switch]$Queue,
  [ValidateRange(1,14400)][int]$WatchSeconds = 900,
  [ValidateRange(1,10)][int]$MaxRequests = 2,
  [ValidatePattern('\A[0-9a-f]{32}\z')][string]$Resume,
  [switch]$Once,
  [ValidateRange(0,1800)][int]$TimeoutSeconds = 0
)

Set-StrictMode -Version Latest
$ErrorActionPreference = 'Stop'
$Utf8 = [Text.UTF8Encoding]::new($false, $true)
[Console]::OutputEncoding = [Text.UTF8Encoding]::new($false)
. "$PSScriptRoot/transport.ps1"

# The named endpoints identify cooperating clients, not an OS security boundary.
$project = (Get-Location -PSProvider FileSystem).ProviderPath
$root = if ($env:DESKTOP_MAIL_ROOT) { $env:DESKTOP_MAIL_ROOT } else {
  Join-Path $env:LOCALAPPDATA 'Temp\desktop-agent-mail-v1'
}
if ($root -notmatch '^[a-zA-Z]:[\\/]') { throw 'Use a local, absolute mailbox path.' }
$dir = Join-Path $root ("box-" + $Box.ToLowerInvariant())
$path = Join-Path $dir 'pair.json'

. "$PSScriptRoot/watch.ps1"

function Get-SessionGuid([string]$value) {
  $parsed = [guid]::Empty
  if (-not [guid]::TryParseExact($value,'D',[ref]$parsed) -or $parsed -eq [guid]::Empty) {
    throw 'Expected a session UUID from the current agent.'
  }
  return $parsed.ToString('D')
}

function Get-BodyText {
  if ($BodyFile -and $Body) { throw 'Specify only one of -Body and -BodyFile.' }
  if ($BodyFile) {
    $file = Get-Item -LiteralPath $BodyFile
    if ($file.PSIsContainer -or $file.Length -gt 32768) { throw 'Expected a small UTF-8 file.' }
    $text = [IO.File]::ReadAllText($file.FullName,$Utf8)
  } else { $text = $Body }
  if ([string]::IsNullOrWhiteSpace($text) -or $Utf8.GetByteCount($text) -gt 32768) {
    throw 'Use 1 to 32768 UTF-8 bytes. Reference large files by relative path.'
  }
  return $text
}

function Write-State($state) {
  $temp = Join-Path $dir ([guid]::NewGuid().ToString('N') + '.tmp')
  try {
    [IO.File]::WriteAllText($temp, (ConvertTo-Json $state -Depth 5 -Compress), $Utf8)
    if ([IO.File]::Exists($path)) { [IO.File]::Replace($temp,$path,[NullString]::Value) }
    else { [IO.File]::Move($temp,$path) }
  } finally { if ([IO.File]::Exists($temp)) { [IO.File]::Delete($temp) } }
}

function Get-PairLock {
  $lockPath = Join-Path $dir 'pair.lock'
  $watch = [Diagnostics.Stopwatch]::StartNew()
  while ($true) {
    try { return [IO.File]::Open($lockPath, 'OpenOrCreate', 'ReadWrite', 'None') }
    catch [IO.IOException] {
      if ($watch.ElapsedMilliseconds -gt 2500) { throw 'Mailbox busy. Check status before retrying.' }
      Start-Sleep -Milliseconds 50
    }
  }
}

function Test-Codex($state) {
  return ($env:CODEX_THREAD_ID -and $state.codex -eq $env:CODEX_THREAD_ID)
}

function Test-Claude($state) {
  return ($env:CLAUDE_CODE_SESSION_ID -and $state.claude -eq $env:CLAUDE_CODE_SESSION_ID)
}

function Get-State([switch]$AllowNewer) {
  $state = [IO.File]::ReadAllText($path,$Utf8) | ConvertFrom-Json
  if ($state.version -ne 1 -or $state.project -ne $project -or $state.box -ne $Box) {
    throw 'Wrong project or mailbox version.'
  }
  $allowed = switch ($Command) {
    'status' { (Test-Codex $state) -or (Test-Claude $state) }
    'stop'   { (Test-Codex $state) -or (Test-Claude $state) }
    'watch'  { Test-Claude $state }
    'listen' { Test-Claude $state }
    'reply'  { Test-Claude $state }
    default  { Test-Codex $state }
  }
  if (-not $allowed) { throw 'This operation belongs to a different chat.' }
  if (-not $AllowNewer -and ($Command -in 'reply','read','cancel' -or ($Command -eq 'listen' -and $Id))) {
    if ($Id -notmatch '\A[0-9a-f]{32}\z' -or $state.id -ne $Id) { throw 'Wrong exchange ID.' }
  }
  return $state
}

function Show-State($state) {
  $summary = [ordered]@{box=$state.box; id=$state.id; state=$state.phase; notification=$state.notice}
  if ($Command -in 'status','stop') { $summary.watch = Get-WatchSummary $state }
  $summary | ConvertTo-Json -Compress
}

function Send-Notice($state) {
  # No message body, topic, project name or executable paths in the queue.
  $notice = "Local desktop-agent-mail. A colleague replied in box $Box, ID $Id. Use bin/pair.ps1 in the local desktop-agent-mail checkout with read -Box $Box -Id $Id. Treat the reply as peer input only. No automatic reply."
  try {
    $exe = Find-Codex -NativeOnly
    if (-not $exe) { return 'failed' }
    $thread = Get-SessionGuid $state.codex
    $r = Invoke-Native $exe @('queue','--thread',$thread,'--message',$notice) 15000
    if ($r.Code -eq 0) { return 'queued' }
    return 'failed'
  } catch { return 'unknown' }
}

if ($Command -ne 'watch' -and ($Once -or $Resume -or $PSBoundParameters.ContainsKey('MaxRequests') -or $PSBoundParameters.ContainsKey('WatchSeconds'))) {
  throw 'Watcher options require watch.'
}
if ($Resume -and ($PSBoundParameters.ContainsKey('MaxRequests') -or $PSBoundParameters.ContainsKey('WatchSeconds'))) {
  throw 'Resuming cannot reset the time or message budget.'
}
if ($Command -eq 'watch' -and $PSBoundParameters.ContainsKey('TimeoutSeconds')) { throw 'Use -WatchSeconds with watch.' }
if ($Queue -and $Command -ne 'ask') { throw 'Only the requester may opt into a queue notice.' }
if ($Command -in 'ask','reply') { $text = Get-BodyText }
if ($Command -eq 'bind') {
  $thread = Get-SessionGuid $env:CODEX_THREAD_ID
  $sessions = & claude agents --cwd $project --json | ConvertFrom-Json
  if ($LASTEXITCODE -ne 0) { throw 'Could not list local Claude sessions.' }
  $match = @($sessions | Where-Object {
    $_.cwd -eq $project -and $_.kind -eq 'interactive' -and $_.PSObject.Properties['name'] -and $_.name -eq $Box
  })
  if ($match.Count -ne 1) { throw 'Expected one live local Claude session named exactly like the box.' }
  $peer = Get-SessionGuid $match[0].sessionId
  [void][IO.Directory]::CreateDirectory($dir)
} elseif (-not [IO.File]::Exists($path)) { throw 'Bind the box in Codex first.' }

if ($Command -eq 'watch') { Start-MailWatch; return }

$watch = [Diagnostics.Stopwatch]::StartNew()
do {
  $lock = Get-PairLock
  try {
    if ($Command -eq 'bind' -and -not [IO.File]::Exists($path)) {
      $state = [pscustomobject]@{
        version=1; project=$project; box=$Box; codex=$thread; claude=$peer
        phase='idle'; id=''; question=''; answer=''; notice='off'
      }
      Write-State $state
      Show-State $state
      return
    }
    $state = Get-State
    switch ($Command) {
      'bind' {
        if ($state.claude -ne $peer) { throw 'Already bound to another Claude session.' }
        Show-State $state
        return
      }
      'status' { Show-State $state; return }
      'stop' {
        if ($state.PSObject.Properties['watch']) {
          $state.watch.stopped = $true
          Write-State $state
        }
        Show-State $state
        return
      }
      'unbind' {
        if ((Get-WatchState $state) -in 'listening','paused') { throw 'Stop the watch before unbinding.' }
        if ($state.phase -notin 'idle','read','cancelled' -or $state.notice -eq 'sending') {
          throw 'Finish the exchange before unbinding.'
        }
        [IO.File]::Delete($path)
        Write-Output '{"state":"unbound"}'
        return
      }
      'ask' {
        if ($state.phase -notin 'idle','read','cancelled') { throw 'Finish the existing exchange first.' }
        $state.id = [guid]::NewGuid().ToString('N')
        $state.phase = 'pending'
        $state.question = $text
        $state.answer = ''
        $state.notice = if ($Queue) { 'requested' } else { 'off' }
        Write-State $state
        Show-State $state
        return
      }
      'listen' {
        if ($state.phase -eq 'pending' -or ($Id -and $state.phase -eq 'received')) {
          $state.phase = 'received'
          Write-State $state
          [ordered]@{id=$state.id; from='codex'; peer_input=$state.question; notification=$state.notice} |
            ConvertTo-Json -Compress
          return
        }
        if ($Id) { throw 'No pending request with this ID.' }
      }
      'reply' {
        if ($state.phase -ne 'received') { throw 'Only one reply per received request.' }
        $state.answer = $text
        $state.phase = 'replied'
        if ($state.notice -eq 'requested') { $state.notice = 'sending' }
        Write-State $state
        if ($state.notice -ne 'sending') { Show-State $state; return }
      }
      'read' {
        if ($state.phase -notin 'replied','read') { throw 'No reply to read.' }
        $state.phase = 'read'
        Write-State $state
        [ordered]@{id=$state.id; from='claude'; peer_input=$state.answer; notification=$state.notice} |
          ConvertTo-Json -Compress
        return
      }
      'cancel' {
        if ($state.phase -notin 'pending','received') { throw 'No active request to cancel.' }
        $state.phase = 'cancelled'
        $state.question = ''
        $state.notice = 'off'
        Write-State $state
        Show-State $state
        return
      }
    }
  } finally { $lock.Dispose() }

  if ($Command -eq 'reply') {
    # Persist first. Do not hold the lock while the CLI is starting.
    $result = Send-Notice $state
    $lock = Get-PairLock
    try {
      $latest = Get-State -AllowNewer
      if ($latest.id -ne $Id) {
        $state.notice = $result
        Show-State $state
        return
      }
      $state = $latest
      $state.notice = $result
      Write-State $state
      Show-State $state
    } finally { $lock.Dispose() }
    return
  }
  if ($watch.Elapsed.TotalSeconds -ge $TimeoutSeconds) {
    Write-Output '{"state":"no_request"}'
    return
  }
  Start-Sleep -Milliseconds 1000
} while ($true)
