# Windows: build the KI2-only core (KI2_ACCEL: ki2_bg_accel instead of KI1's
# ki_bg_accel, see docs/KI2_ACCEL.md) and lay out an SD card folder for it.
#   powershell -ExecutionPolicy Bypass -File tools\build_ki2.ps1
# Optional: -QuartusBin "C:\intelFPGA_lite\25.1std\quartus\bin64"
#           -Name KI2Accel3 -Version 1.2.7-ki2   (the card folder becomes Cores\local.<Name>,
#           so an older build under another name stays on the card next to it)
#           -Seeds 1,4,7   fitter seeds to try in turn until one fits with slack >= 0
param([string]$QuartusBin = '', [string]$Name = 'KI2Accel3', [string]$Version = '1.2.7-ki2',
      [int[]]$Seeds = @(1, 4, 7))
$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot      # the repository (this file is in tools\)
if ($QuartusBin -eq '') {
  foreach ($c in @('C:\intelFPGA_lite\25.1std\quartus\bin64', 'C:\altera_lite\25.1std\quartus\bin64',
                   'C:\intelFPGA_lite\23.1std\quartus\bin64')) {
    if (Test-Path (Join-Path $c 'quartus_sh.exe')) { $QuartusBin = $c; break }
  }
}
if (-not (Test-Path (Join-Path $QuartusBin 'quartus_sh.exe'))) { throw "quartus_sh.exe not found; pass -QuartusBin" }
Write-Host "Quartus: $QuartusBin"
$fpga = Join-Path $root 'src\fpga'
$qsf  = Join-Path $fpga 'pocket_ki.qsf'
$out  = Join-Path $fpga 'output_files'
$fit  = Join-Path $out 'pocket_ki.fit.summary'
$sta  = Join-Path $out 'pocket_ki.sta.summary'
$rbf  = Join-Path $out 'pocket_ki.rbf'
$ok = $false
# KI2_ACCEL for this build only: the project file is restored afterwards
$qsfKeep = [System.IO.File]::ReadAllText($qsf)
try {
foreach ($seed in $Seeds) {
  # the seed only moves the placement: the design is the same
  $q = $qsfKeep -replace 'set_global_assignment -name SEED \d+', "set_global_assignment -name SEED $seed"
  $q = $q + "`r`nset_global_assignment -name VERILOG_MACRO `"KI2_ACCEL=1`"`r`n"
  [System.IO.File]::WriteAllText($qsf, $q)
  $log  = Join-Path $root "build_ki2_seed$seed.log"
  Write-Host "Seed $seed ..."
  Push-Location $fpga
  $ErrorActionPreference = 'Continue'
  $start = Get-Date
  & (Join-Path $QuartusBin 'quartus_sh.exe') --flow compile pocket_ki 2>&1 | ForEach-Object { "$_" } | Out-File -FilePath $log -Encoding utf8
  $code = $LASTEXITCODE
  $ErrorActionPreference = 'Stop'
  Pop-Location
  Write-Host ("Compile time: {0:N0} min" -f ((Get-Date) - $start).TotalMinutes)
  if (Test-Path $fit) { Get-Content $fit | Select-Object -First 14 }
  $worst = $null
  if (Test-Path $sta) {
    $worst = (Get-Content $sta | Select-String 'Slack' | ForEach-Object { [double](($_ -split ':')[1].Trim()) } | Measure-Object -Minimum).Minimum
    Write-Host ("Worst timing slack over all corners: {0} ns (must not be negative)" -f $worst)
  }
  $built = ($code -eq 0) -and (Test-Path $rbf) -and ((Get-Item $rbf).LastWriteTime -ge $start)
  if ($built -and ($worst -ne $null) -and ($worst -ge 0)) { $ok = $true; Write-Host "Seed ${seed}: fits and meets timing."; break }
  if ($built) { Write-Host "Seed ${seed}: fits but timing slack is negative; trying the next seed." }
  else { Write-Host "Seed ${seed}: did not fit (see $log); trying the next seed." }
}
}
} finally { [System.IO.File]::WriteAllText($qsf, $qsfKeep) }
if (-not $ok) { Write-Host "Build FAILED with every seed. Logs: build_ki2_seed*.log"; exit 1 }
# SD card layout: Cores\local.<Name> + Assets instance + Platforms
$sd = Join-Path $root 'sd_card'
if (Test-Path $sd) { Remove-Item $sd -Recurse -Force }
$core = Join-Path $sd "Cores\local.$Name"
New-Item -ItemType Directory -Force -Path $core | Out-Null
Copy-Item (Join-Path $root 'apf\Cores\danimanx.KillerInstinct\*') $core
$j = Get-Content (Join-Path $core 'core.json') -Raw
$j = $j -replace '"shortname": "KillerInstinct"', ('"shortname": "' + $Name + '"')
$j = $j -replace '"author": "danimanx"', '"author": "local"'
$j = $j -replace '"version": "[^"]*"', ('"version": "' + $Version + '"')
$j = $j -replace '"description": "[^"]*"', '"description": "LittleInstinct KI2 build: KI2 v1.4's background renderer in hardware (ki2_bg_accel), overlapped with the CPU."'
Set-Content -Path (Join-Path $core 'core.json') -Value $j -Encoding ascii
# bitstream.rbf_r = every byte of the .rbf with its bits reversed
$tab = New-Object byte[] 256
for ($i = 0; $i -lt 256; $i++) { $r = 0; for ($b = 0; $b -lt 8; $b++) { if ($i -band (1 -shl $b)) { $r = $r -bor (1 -shl (7 - $b)) } }; $tab[$i] = [byte]$r }
$bytes = [System.IO.File]::ReadAllBytes($rbf)
for ($i = 0; $i -lt $bytes.Length; $i++) { $bytes[$i] = $tab[$bytes[$i]] }
[System.IO.File]::WriteAllBytes((Join-Path $core 'bitstream.rbf_r'), $bytes)
$inst = Join-Path $sd "Assets\killerinstinct\local.$Name"
New-Item -ItemType Directory -Force -Path $inst | Out-Null
Copy-Item (Join-Path $root 'apf\Assets\killerinstinct\danimanx.KillerInstinct\Killer Instinct 2 (v1.4).json') $inst
Copy-Item (Join-Path $root 'apf\Platforms') (Join-Path $sd 'Platforms') -Recurse
Write-Host "Core: local.$Name ($Version)"
Write-Host "SD card folders ready in $sd (copy Cores, Assets, Platforms to the card root)."
Write-Host "bitstream.rbf_r SHA-256: $((Get-FileHash (Join-Path $core 'bitstream.rbf_r')).Hash)"
