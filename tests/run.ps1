# Run with Windows PowerShell 5.1 or PowerShell 7 on Windows.
# No real Claude, Codex queue, GitHub or user configuration is touched.
$ErrorActionPreference = 'Stop'
$repo = Split-Path $PSScriptRoot -Parent
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mail test ' + [guid]::NewGuid().ToString('N'))
$oldRoot = $env:DESKTOP_MAIL_ROOT
$oldThread = $env:CODEX_THREAD_ID
$oldSession = $env:CLAUDE_CODE_SESSION_ID
$oldHome = $env:AGENT_MAIL_HOME
$thread = [guid]::NewGuid().ToString()
$session = [guid]::NewGuid().ToString()
$script:count = 0
$script:duplicate = $false
$script:queued = [Collections.Generic.List[object]]::new()
$script:exitCode = 0
$script:simulateTimeout = $false

function Assert-Check($value, $label) {
  if (-not $value) { throw "FAIL: $label" }
  $script:count++
}
function Expect-Failure([scriptblock]$call,[string]$why) {
  try { & $call | Out-Null } catch {
    if ($_.Exception.Message -notlike "*$why*") { throw }
    $script:count++
    return
  }
  throw "Did not reject: $why"
}
function claude {
  if ($args[0] -ne 'agents') { throw 'Unexpected command' }
  $global:LASTEXITCODE = 0
  $entry = @{name='sample'; kind='interactive'; cwd=$PWD.Path; sessionId=$session}
  $list = @($entry, @{kind='interactive'; cwd=$PWD.Path; sessionId=$session})
  if ($duplicate) { $list += $entry }
  ConvertTo-Json -InputObject $list -Compress
}
function Invoke-Pair { & $pair @args | ConvertFrom-Json }
function Select-Client([string]$client) {
  $env:CODEX_THREAD_ID = if ($client -eq 'codex') { $thread } else { $null }
  $env:CLAUDE_CODE_SESSION_ID = if ($client -eq 'claude') { $session } else { $null }
}

[void][IO.Directory]::CreateDirectory($temp)
Push-Location -LiteralPath $temp
try {
  $env:DESKTOP_MAIL_ROOT = Join-Path $temp '信箱'
  $env:AGENT_MAIL_HOME = Join-Path $temp 'legacy'
  $pair = Join-Path $temp 'pair.ps1'
  Copy-Item -LiteralPath (Join-Path $repo 'bin/pair.ps1') -Destination $pair
  Copy-Item -LiteralPath (Join-Path $repo 'bin/watch.ps1') -Destination $temp
  # The test copy cannot invoke the real native launcher.
  $mock = @'
function Find-Codex([switch]$NativeOnly) { if ($NativeOnly) { 'only-a-test.exe' } }
function Invoke-Native([string]$exe, [string[]]$argv, [int]$timeoutMs) {
  if ($exe -ne 'only-a-test.exe' -or $timeoutMs -lt 1) { throw 'Wrong queue call' }
  $queued.Add($argv)
  if ($simulateTimeout) { throw 'Timeout' }
  return @{Code=$exitCode}
}
'@
  [IO.File]::WriteAllText((Join-Path $temp 'transport.ps1'), $mock)

  Select-Client codex
  $script:duplicate = $true
  Expect-Failure { & $pair bind -Box sample } 'Expected one'
  $script:duplicate = $false
  Assert-Check ((Invoke-Pair bind -Box sample).state -eq 'idle') 'binding'
  Assert-Check ((Invoke-Pair bind -Box sample).state -eq 'idle') 'idempotent binding'
  Expect-Failure { & $pair status -Box unknown } 'Bind the box'
  Push-Location -LiteralPath $repo
  try { Expect-Failure { & $pair status -Box sample } 'Wrong project' } finally { Pop-Location }
  $env:CODEX_THREAD_ID = [guid]::NewGuid().ToString()
  Expect-Failure { & $pair status -Box sample } 'different chat'
  Select-Client codex
  Expect-Failure { & $pair ask -Box sample -Body ('文' * 12000) } 'UTF-8'
  $request = Invoke-Pair ask -Box sample -Body "中文 'one' & two"
  $id = $request.id
  Assert-Check ($request.state -eq 'pending' -and $request.notification -eq 'off') 'local by default'
  Expect-Failure { & $pair ask -Box sample -Body 'duplicate' } 'existing exchange'
  Expect-Failure { & $pair listen -Box sample } 'different chat'
  Expect-Failure { & $pair unbind -Box sample } 'Finish the exchange'
  Expect-Failure { & $pair read -Id $id -Box sample } 'No reply'
  Select-Client claude
  $env:CLAUDE_CODE_SESSION_ID = [guid]::NewGuid().ToString()
  Expect-Failure { & $pair listen -Box sample } 'different chat'
  Select-Client claude
  Expect-Failure { & $pair reply -Box sample -Id $id -Body 'too soon' } 'Only one'
  $first = Invoke-Pair listen -Box sample
  Assert-Check ($first.peer_input -ceq "中文 'one' & two" -and $first.id -eq $id) 'UTF-8 receive'
  Assert-Check ((Invoke-Pair listen -Box sample).state -eq 'no_request') 'claim once'
  Assert-Check ((Invoke-Pair listen -Box sample -Id $id).id -eq $id) 'explicit recovery'
  Expect-Failure { & $pair reply -Box sample -Id 'wrong' -Body 'wrong' } 'Wrong exchange'
  Expect-Failure { & $pair reply -Box sample -Id $id -Body 'wrong' -Queue } 'requester'
  $message = "第二行" + [char]10 + '$(no-code) & "quote"'
  [IO.File]::WriteAllText((Join-Path $temp '消息 body.txt'), $message)
  $reply = Invoke-Pair reply -Box sample -Id $id -BodyFile '消息 body.txt'
  Assert-Check ($reply.state -eq 'replied' -and $queued.Count -eq 0) 'no notification by default'
  Expect-Failure { & $pair reply -Box sample -Id $id -Body 'again' } 'Only one'
  Expect-Failure { & $pair read -Box sample -Id $id } 'different chat'
  Select-Client codex
  Assert-Check ((Invoke-Pair read -Box sample -Id $id).peer_input -ceq $message) 'file and newline'
  Assert-Check ((Invoke-Pair status -Box sample).state -eq 'read') 'separate read state'
  $pending = Invoke-Pair ask -Box sample -Body 'cancel' -Queue
  Expect-Failure { & $pair cancel -Box sample -Id $id } 'Wrong exchange'
  Assert-Check ((Invoke-Pair cancel -Box sample -Id $pending.id).state -eq 'cancelled') 'cancel'
  Select-Client claude
  Assert-Check ((Invoke-Pair listen -Box sample).state -eq 'no_request') 'cancel not delivered'
  foreach ($outcome in 'queued','failed','unknown') {
    Select-Client codex
    $request = Invoke-Pair ask -Box sample -Body 'never put this question in CLI' -Queue
    Select-Client claude
    $null = Invoke-Pair listen -Box sample
    $script:exitCode = [int]($outcome -eq 'failed')
    $script:simulateTimeout = ($outcome -eq 'unknown')
    $reply = Invoke-Pair reply -Box sample -Id $request.id -Body 'private response'
    Assert-Check ($reply.notification -eq $outcome) "queue $outcome"
    $call = $queued[$queued.Count-1]
    Assert-Check ($call.Count -eq 5 -and ($call[0..3] -join ' ') -eq "queue --thread $thread --message") 'fixed destination'
    Assert-Check ($call[4].Contains($request.id) -and $call[4] -notmatch 'private|question') 'notice only'
    Expect-Failure { & $pair reply -Box sample -Id $request.id -Body 'again' } 'Only one'
    Select-Client codex
    Assert-Check ((Invoke-Pair read -Box sample -Id $request.id).peer_input -ceq 'private response') 'local recovery'
  }
  Assert-Check ($queued.Count -eq 3) 'no retry'
  $legacy = Join-Path $repo 'bin/mail.ps1'
  & $legacy send -From codex -To claude -Box demo -Topic 'test' -Body 'legacy ok' | Out-Null
  Assert-Check ((& $legacy inbox -For claude -Box demo | Out-String) -match 'legacy ok') 'legacy inbox'
  Assert-Check ((Invoke-Pair unbind -Box sample).state -eq 'unbound') 'release the pair'
  Expect-Failure { & $pair status -Box sample } 'Bind the box'
  Write-Output "PASS $count checks, PowerShell $($PSVersionTable.PSVersion)"
} finally {
  Pop-Location
  $env:DESKTOP_MAIL_ROOT = $oldRoot
  $env:CODEX_THREAD_ID = $oldThread
  $env:CLAUDE_CODE_SESSION_ID = $oldSession
  $env:AGENT_MAIL_HOME = $oldHome
  if ((Split-Path $temp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
      (Split-Path $temp -Leaf) -match '^mail test [0-9a-f]{32}$') {
    Remove-Item -LiteralPath $temp -Recurse -Force
  }
}
