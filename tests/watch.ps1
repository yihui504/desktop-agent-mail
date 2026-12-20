# Real PowerShell pipes, fake identities, no native queue calls.
#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$pair = Join-Path (Split-Path $PSScriptRoot -Parent) 'bin/pair.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mail-watch-' + [guid]::NewGuid().ToString('N'))
$oldRoot = $env:DESKTOP_MAIL_ROOT
$oldThread = $env:CODEX_THREAD_ID
$thread = [guid]::NewGuid().ToString()
$session = [guid]::NewGuid().ToString()
$children = @()
function claude {
  $global:LASTEXITCODE = 0
  @{name='local'; kind='interactive'; cwd=$PWD.Path; sessionId=$session} | ConvertTo-Json
}

$oldClaude = $env:CLAUDE_CODE_SESSION_ID
$script:checks = 0
function Check($ok, $message) {
  if (-not $ok) { throw $message }
  $script:checks++
}
function Denied([scriptblock]$action, $errorText) {
  try { & $action | Out-Null } catch {
    if ($_.Exception.Message -notlike "*$errorText*") { throw }
    $script:checks++
    return
  }
  throw "Expected rejection: $errorText"
}
function Start-Waiter {
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.WorkingDirectory = $PWD.Path
    $start.Environment['CLAUDE_CODE_SESSION_ID'] = $session
    $null = $start.Environment.Remove('CODEX_THREAD_ID')
    foreach ($arg in @('-NoProfile','-NonInteractive','-File',$pair,'watch','-Box','local') + $args) {
      $start.ArgumentList.Add($arg)
    }
    $p = [Diagnostics.Process]::Start($start)
    $script:children += $p
    return $p
}
function Receive-Event($p,$request,$remaining) {
  $line = $p.StandardOutput.ReadLineAsync()
  Check ($line.Wait(7000) -and $line.Result) 'No streaming event'
  $event = $line.Result | ConvertFrom-Json
  Check ($event.id -eq $request.id -and $event.event -eq 'mail' -and
    $event.remaining -eq $remaining -and -not $line.Result.Contains('PRIVATE')) 'Invalid event'
  Check ((Status).state -eq 'pending') 'Watch must not claim the message'
}
function Confirm-Exit($p) {
  Check ($p.WaitForExit(7000) -and $p.ExitCode -eq 0) 'Did not exit cleanly'
  Check (-not $p.StandardOutput.ReadToEnd()) 'Unexpected duplicate event'
}
function Status { & $pair status -Box local | ConvertFrom-Json }
function Send-Question { & $pair ask -Box local -Body 'PRIVATE 测试' | ConvertFrom-Json }
function Exchange($request) {
  $env:CLAUDE_CODE_SESSION_ID = $session
  $env:CODEX_THREAD_ID = $null
  $m = & $pair listen -Box local -Id $request.id | ConvertFrom-Json
  Check ($m.peer_input -ceq 'PRIVATE 测试') 'Unexpected request'
  $null = & $pair reply -Box local -Id $request.id -Body 'ACK'
  $env:CODEX_THREAD_ID = $thread
  $env:CLAUDE_CODE_SESSION_ID = $null
  $answer = & $pair read -Box local -Id $request.id | ConvertFrom-Json
  Check ($answer.peer_input -ceq 'ACK') 'Unexpected answer'
}
try {
  $env:DESKTOP_MAIL_ROOT = $temp
  $env:CODEX_THREAD_ID = $thread
  $env:CLAUDE_CODE_SESSION_ID = $null
  $null = & $pair bind -Box local
  Check ((Status).watch.state -eq 'off') 'Unexpected watcher'
  Denied { & $pair watch -Box local -WatchSeconds 1 } 'different chat'
  $p = Start-Waiter -MaxRequests 2 -WatchSeconds 30
  $one = Send-Question
  Receive-Event $p $one 1
  Check ((Status).watch.state -eq 'listening') 'Lost live watcher'
  $env:CLAUDE_CODE_SESSION_ID = $session
  Denied { & $pair watch -Box local -WatchSeconds 1 } 'already running'
  Start-Sleep -Milliseconds 1150
  Exchange $one
  $two = Send-Question
  Receive-Event $p $two 0
  Confirm-Exit $p
  Exchange $two
  Check ((Status).watch.state -eq 'limit') 'Did not enforce limit'

  $three = Send-Question
  $p = Start-Waiter -Once -WatchSeconds 30
  Receive-Event $p $three 1
  Confirm-Exit $p
  $paused = (Status).watch
  Check ($paused.state -eq 'paused') 'Expected paused state'
  $env:CLAUDE_CODE_SESSION_ID = $session
  Denied { & $pair watch -Box local -WatchSeconds 2 } 'existing token'
  Denied { & $pair watch -Box local -Resume ('a'*32) } 'No matching'
  Denied { & $pair watch -Box local -Resume $paused.token -MaxRequests 5 } 'cannot reset'
  $p = Start-Waiter -Resume $paused.token
  Start-Sleep -Milliseconds 1900
  $current = (Status).watch
  Check ($current.state -eq 'listening' -and $current.untilUtc -eq $paused.untilUtc -and
    $current.remaining -eq 1) 'Renewal must preserve budget and avoid redelivery'
  $p.Kill()
  $p.WaitForExit()
  Check ((Status).watch.state -eq 'paused') 'Crash left a stale lock'
  Exchange $three
  $p = Start-Waiter -Resume $paused.token -Once
  $four = Send-Question
  Receive-Event $p $four 0
  Confirm-Exit $p
  Exchange $four

  $p = Start-Waiter -WatchSeconds 1
  Confirm-Exit $p
  $expired = (Status).watch
  Check ($expired.state -eq 'expired') 'Should expire'
  $env:CLAUDE_CODE_SESSION_ID = $session
  Denied { & $pair watch -Box local -Resume $expired.token } 'No matching'
  $env:CLAUDE_CODE_SESSION_ID = $null
  $p = Start-Waiter -WatchSeconds 30
  $five = Send-Question
  Receive-Event $p $five 1
  $null = & $pair stop -Box local
  Confirm-Exit $p
  $stopped = Status
  Check ($stopped.state -eq 'pending' -and $stopped.watch.state -eq 'stopped') 'Stop discarded mail'
  $env:CLAUDE_CODE_SESSION_ID = $session
  Denied { & $pair watch -Box local -Resume $stopped.watch.token } 'No matching'
  Exchange $five
  Write-Output "PASS $checks watcher checks including streaming, restart, limits, stop and expiry"
} finally {
  foreach ($p in $children) {
    if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit() }
    $p.Dispose()
  }
  $env:CLAUDE_CODE_SESSION_ID = $oldClaude
  $env:DESKTOP_MAIL_ROOT = $oldRoot
  $env:CODEX_THREAD_ID = $oldThread
  if ((Split-Path $temp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
      (Split-Path $temp -Leaf) -match '^mail-watch-[0-9a-f]{32}$' -and (Test-Path -LiteralPath $temp)) {
    Remove-Item -LiteralPath $temp -Recurse -Force
  }
}
