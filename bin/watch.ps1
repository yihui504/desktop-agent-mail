# Loaded by pair.ps1. Only the paired Claude process can run the event stream.
# The process lock expires with the watcher. The budget survives a restart.
$watchPath = Join-Path $dir 'watch.lock'

function Get-WatchLock {
  try { return [IO.File]::Open($watchPath, 'OpenOrCreate', 'ReadWrite', 'None') }
  catch [IO.IOException] {
    if (($_.Exception.HResult -band 65535) -ne 32) { throw }
    return $null
  }
}

function Get-WatchState($state) {
  if (-not $state.PSObject.Properties['watch']) { return 'off' }
  $w = $state.watch
  if ($w.stopped) { return 'stopped' }
  if ($w.remaining -le 0) { return 'limit' }
  if ([DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds() -ge $w.untilMs) { return 'expired' }
  $probe = Get-WatchLock
  if ($null -eq $probe) { return 'listening' }
  $probe.Dispose()
  return 'paused'
}

function Get-WatchSummary($state) {
  $phase = Get-WatchState $state
  if ($phase -eq 'off') { return @{state=$phase} }
  $w = $state.watch
  return [ordered]@{
    state=$phase; token=$w.token; remaining=$w.remaining
    untilUtc=[DateTimeOffset]::FromUnixTimeMilliseconds($w.untilMs).ToString('u')
  }
}

function Start-MailWatch {
  # Never keep the pair lock while sleeping, emitting output or waiting for tools.
  $guard = $null
  try {
    $lock = Get-PairLock
    try {
      $state = Get-State
      $phase = Get-WatchState $state
      if ($phase -eq 'listening') { throw 'A watcher is already running.' }
      $guard = Get-WatchLock
      if ($null -eq $guard) { throw 'Previous watcher is exiting. Check status.' }
      if ($Resume) {
        if ($phase -ne 'paused' -or $Resume -ne $state.watch.token) {
          throw 'No matching paused watch. Do not start a new one automatically.'
        }
      } else {
        if ($phase -eq 'paused') { throw 'Use -Resume with the existing token or stop the watch first.' }
        $window = [pscustomobject]@{
          token=[guid]::NewGuid().ToString('N'); stopped=$false
          untilMs=[DateTimeOffset]::UtcNow.AddSeconds($WatchSeconds).ToUnixTimeMilliseconds()
          remaining=$MaxRequests; lastId=''
        }
        $state | Add-Member -NotePropertyName watch -NotePropertyValue $window -Force
        Write-State $state
      }
      $token = $state.watch.token
    } finally { $lock.Dispose() }

    # Yield before the host's 30-minute Monitor timeout, even for longer windows.
    $clock = [Diagnostics.Stopwatch]::StartNew()
    while ($clock.Elapsed.TotalSeconds -lt 1500) {
      $event = $null
      $lock = Get-PairLock
      try {
        if (-not [IO.File]::Exists($path)) { return }
        $state = Get-State
        if (-not $state.PSObject.Properties['watch'] -or $state.watch.token -ne $token) { return }
        $w = $state.watch
        $left = $w.untilMs - [DateTimeOffset]::UtcNow.ToUnixTimeMilliseconds()
        if ($w.stopped -or $w.remaining -le 0 -or $left -le 0) { return }
        if ($state.phase -eq 'pending' -and $state.id -ne $w.lastId) {
          if ($state.id -notmatch '\A[0-9a-f]{32}\z') { throw 'Invalid request ID.' }
          $w.lastId = $state.id
          $w.remaining--
          # Save before output. A lost event leaves the question pending for manual listen.
          Write-State $state
          $event = [ordered]@{
            event='mail'; box=$Box; id=$state.id; remaining=$w.remaining
          } | ConvertTo-Json -Compress
        }
      } finally { $lock.Dispose() }
      if ($event) {
        Write-Output $event
        if ($Once -or $w.remaining -eq 0) { return }
      }
      Start-Sleep -Milliseconds ([Math]::Min([long]1000,[long]$left))
    }
  } finally {
    if ($null -ne $guard) { $guard.Dispose() }
  }
}
