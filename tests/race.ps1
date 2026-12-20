# Two simultaneous PowerShell 7 listeners, isolated fixture, no model or CLI calls.
# The production transport is used. The test only sends a local-only question.
#Requires -Version 7.0
$ErrorActionPreference = 'Stop'
$pair = Join-Path (Split-Path $PSScriptRoot -Parent) 'bin/pair.ps1'
$temp = Join-Path ([IO.Path]::GetTempPath()) ('mail-race-' + [guid]::NewGuid().ToString('N'))
$oldRoot = $env:DESKTOP_MAIL_ROOT
$oldThread = $env:CODEX_THREAD_ID
$thread = [guid]::NewGuid().ToString()
$session = [guid]::NewGuid().ToString()
$children = @()
function claude {
  $global:LASTEXITCODE = 0
  @{name='local'; kind='interactive'; cwd=$PWD.Path; sessionId=$session} | ConvertTo-Json
}

try {
  $env:DESKTOP_MAIL_ROOT = $temp
  $env:CODEX_THREAD_ID = $thread
  $null = & $pair bind -Box local
  foreach ($n in 1..2) {
    $start = [Diagnostics.ProcessStartInfo]::new((Join-Path $PSHOME 'pwsh.exe'))
    $start.UseShellExecute = $false
    $start.CreateNoWindow = $true
    $start.RedirectStandardOutput = $true
    $start.StandardOutputEncoding = [Text.Encoding]::UTF8
    $start.WorkingDirectory = $PWD.Path
    $start.Environment['CLAUDE_CODE_SESSION_ID'] = $session
    $null = $start.Environment.Remove('CODEX_THREAD_ID')
    foreach ($arg in @('-NoProfile','-NonInteractive','-File',$pair,'listen','-Box','local','-TimeoutSeconds','4')) {
      $start.ArgumentList.Add($arg)
    }
    $children += [Diagnostics.Process]::Start($start)
  }
  Start-Sleep -Milliseconds 800
  $request = & $pair ask -Box local -Body '并发测试' | ConvertFrom-Json
  $results = foreach ($p in $children) {
    if (-not $p.WaitForExit(12000) -or $p.ExitCode -ne 0) { throw 'Waiter failed' }
    $p.StandardOutput.ReadToEnd() | ConvertFrom-Json
  }
  $wins = @($results | Where-Object { $_.id -eq $request.id -and $_.peer_input -ceq '并发测试' })
  $timeouts = @($results | Where-Object { $_.state -eq 'no_request' })
  if ($wins.Count -ne 1 -or $timeouts.Count -ne 1) { throw 'Expected exactly one receiver' }
  Write-Output 'PASS two competing processes, one receiver and one timeout'
} finally {
  foreach ($p in $children) {
    if (-not $p.HasExited) { $p.Kill(); $p.WaitForExit() }
    $p.Dispose()
  }
  $env:DESKTOP_MAIL_ROOT = $oldRoot
  $env:CODEX_THREAD_ID = $oldThread
  if ((Split-Path $temp -Parent) -eq [IO.Path]::GetTempPath().TrimEnd('\') -and
      (Split-Path $temp -Leaf) -match '^mail-race-[0-9a-f]{32}$' -and (Test-Path -LiteralPath $temp)) {
    Remove-Item -LiteralPath $temp -Recurse -Force
  }
}
