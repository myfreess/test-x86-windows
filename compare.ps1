$ErrorActionPreference = 'Stop'
$ProgressPreference = 'SilentlyContinue'
$installer = Join-Path $env:RUNNER_TEMP 'install.ps1'
Invoke-WebRequest https://cli.moonbitlang.com/install/powershell.ps1 -OutFile $installer
if ((Get-FileHash $installer).Hash -ne '347BEE7F836673618049F9A86C0C4DD57D5A5C6A989FFFA333FE88ECA29FCE08') { throw 'Installer changed' }
$original = [IO.File]::ReadAllText($installer).Replace("`r`n","`n")
$start = $original.IndexOf('    Write-Output "Bundling core ..."')
$end = $original.IndexOf('    Merge-MoonBitBin -MoonBin')
$commit = '      # Atomically mark the backup disposable'
if ($start -lt 0 -or $end -le $start -or !$original.Contains($commit)) { throw 'Unexpected source layout' }
$bundle = $original.Substring($start,$end-$start)
$paths = @'
      $newMoon = Join-Path $InstallRoot 'bin\moon.exe'
      $newCore = Join-Path $InstallRoot 'lib\core'
'@
# Keep the existing rollback stack live until both bundle commands succeed.
$changed = $original.Remove($start,$end-$start).Replace($commit, $paths+"`n"+$bundle+$commit)
$errorsFound = 0
foreach ($round in 1..4) {
  $order = if (($round + [int]$env:TRIAL) % 2) { 'original','changed' } else { 'changed','original' }
  foreach ($mode in $order) {
    $env:MOON_TOOLCHAIN_ROOT = "$HOME\ab-$round-$mode"
    $env:MOON_HOME = $env:MOON_TOOLCHAIN_ROOT
    $case = if ($round -eq 4) { 'held' } else { 'normal' }
    $source = if ($mode -eq 'original') { $original } else { $changed }
    $handle = [ref]([object]$null)
    if ($case -eq 'held') {
      # Simulate a lingering reader after bundle. Keep it open until the installer returns.
      $hold = '      $handle.Value = [IO.File]::Open($newMoon,"Open","Read","Read, Delete")'
      $source = $source.Replace($bundle, $bundle.TrimEnd()+"`n"+$hold+"`n")
    }
    $tag = "$round $case $mode"
    $stage = 'install'
    try {
      & ([scriptblock]::Create($source))
      if ($case -eq 'held' -and !$handle.Value) { throw 'Probe did not run' }
      $stage = 'smoke'
      $exe = "$env:MOON_TOOLCHAIN_ROOT\bin\moon.exe"
      $project = New-Item -ItemType Directory "$env:RUNNER_TEMP\app-$round-$mode"
      Push-Location $project.FullName
      try {
        '{"name":"test/probe","version":"0.1.0"}' | Set-Content moon.mod.json
        '{"is-main":true}' | Set-Content moon.pkg.json
        'fn main { println("hello") }' | Set-Content main.mbt
        & $exe build --target wasm-gc
        if ($LASTEXITCODE) { throw "build exit $LASTEXITCODE" }
      } finally { Pop-Location }
      Write-Host "RESULT $tag PASS build"
    } catch {
      $code = $_.Exception.GetBaseException().HResult -band 65535
      Write-Host "RESULT $tag FAIL $stage code=$code $_"
      if ($mode -eq 'changed' -or $stage -ne 'install' -or $code -ne 5) { $errorsFound++ }
    } finally {
      if ($handle.Value) { $handle.Value.Dispose() }
    }
  }
}
if ($errorsFound) { throw "$errorsFound unexpected failures" }
