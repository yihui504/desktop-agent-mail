# Codex desktop кладёт codex.exe в папку с хэшем версии; после обновления она меняется.
function Find-Codex([switch]$NativeOnly) {
  if (-not $NativeOnly -and $env:AGENT_MAIL_CODEX -and (Test-Path $env:AGENT_MAIL_CODEX)) { return $env:AGENT_MAIL_CODEX }
  $root = Join-Path $env:LOCALAPPDATA 'OpenAI\Codex\bin'
  if (Test-Path $root) {
    $exe = Get-ChildItem -Path $root -Filter 'codex.exe' -Recurse -ErrorAction SilentlyContinue |
      Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($exe) { return $exe.FullName }
  }
  $cmd = if ($NativeOnly) {
    Get-Command codex.exe -CommandType Application -ErrorAction SilentlyContinue | Select-Object -First 1
  } else { Get-Command codex -ErrorAction SilentlyContinue }
  if ($cmd) { return $cmd.Source }
  return $null
}

# PowerShell 5.1 искажает кавычки и переносы в аргументах внешних программ,
# поэтому собираем командную строку сами по правилам Windows и запускаем через .NET.
function Format-NativeArg([string]$a) {
  '"' + (($a -replace '(\\*)"', '$1$1\"') -replace '(\\+)$', '$1$1') + '"'
}

function Invoke-Native([string]$exe, [string[]]$argv, [int]$timeoutMs = -1) {
  $psi = New-Object Diagnostics.ProcessStartInfo
  $psi.FileName = $exe
  $psi.Arguments = ($argv | ForEach-Object { Format-NativeArg $_ }) -join ' '
  $psi.CreateNoWindow = $true
  $psi.UseShellExecute = $false
  $psi.RedirectStandardOutput = $true
  $psi.RedirectStandardError = $true
  $psi.StandardOutputEncoding = $Utf8
  $psi.StandardErrorEncoding = $Utf8
  $p = [Diagnostics.Process]::Start($psi)
  try {
    $errTask = $p.StandardError.ReadToEndAsync()
    $outTask = $p.StandardOutput.ReadToEndAsync()
    if (-not $p.WaitForExit($timeoutMs)) {
      try { $p.Kill() } catch {}
      throw 'Queue acceptance unknown after timeout. Do not retry automatically.'
    }
    if ($timeoutMs -ge 0 -and -not [Threading.Tasks.Task]::WaitAll([Threading.Tasks.Task[]]@($outTask,$errTask), 1000)) {
      throw 'Could not confirm queue output.'
    }
    return @{ Code = $p.ExitCode; Out = $outTask.Result + $errTask.Result }
  } finally { $p.Dispose() }
}
