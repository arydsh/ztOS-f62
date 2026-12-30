<#
Start the phone's internal storage from the storage test image, and check what
comes back against what LineageOS said about it.

  powershell -ExecutionPolicy Bypass -File f62-port\scripts\storage-on-phone.ps1

The phone has to be running that image (flash-boot.ps1 test -Image storage).
Reads the partition tables and the BOOT partition, nothing else, and writes
nothing. BOOT holds the test image, so its checksum is known.

If the phone hangs, it goes back to recovery by itself within a minute. The last
lines before that are then in /sys/fs/pstore/pmsg-ramoops-0.
#>
param([string]$Files, [string]$Log)
$ErrorActionPreference = 'Stop'
$port = Split-Path -Parent $PSScriptRoot
if (-not $Files) { $Files = Join-Path (Split-Path -Parent $port) 'phone-files' }
if (-not $Log) { $Log = Join-Path $port 'out\storage-boot-dmesg.txt' }
$shell = Join-Path $PSScriptRoot 'rescue-shell.ps1'
$bad = 0

function Invoke-Rescue($cmd, $seconds = 30) {
	$out = & powershell -NoProfile -ExecutionPolicy Bypass -File $shell $cmd -Seconds $seconds
	$script:code = $LASTEXITCODE
	return @($out)
}

function Show-Check($ok, $good, $wrong) {
	if ($ok) { Write-Host "ok     $good" } else { Write-Host "FAIL   $wrong"; $script:bad++ }
}

$r = Invoke-Rescue 'uname -r; ls /bin/zufs'
if ($code -ne 0 -or $r -notcontains '/bin/zufs') { Write-Host 'STOP: the storage test image is not running on the phone'; exit 1 }

Write-Host '--- zufs'
$r = Invoke-Rescue 'zufs' 45
$zufs = $code
$r | ForEach-Object { Write-Host $_ }
$k = Invoke-Rescue 'dmesg'
[IO.File]::WriteAllText($Log, (($k -join "`n") + "`n"))
Write-Host "--- checks (the kernel's log is in $Log)"
Show-Check ($zufs -eq 0) 'the storage started' "zufs ended with $zufs"
if ($zufs -ne 0) { exit 1 }

# name and size in KB of every disk and partition, as LineageOS saw them
$want = @{}
Get-Content -LiteralPath (Join-Path $Files 'partitions.txt') | Where-Object { $_ -match '^\s*\d+\s+\d+\s+(\d+)\s+(sd\w+)\s*$' } | ForEach-Object { $want[$Matches[2]] = $Matches[1] }
$have = @{}
Invoke-Rescue 'cat /proc/partitions' | Where-Object { $_ -match '^\s*\d+\s+\d+\s+(\d+)\s+(sd\w+)\s*$' } | ForEach-Object { $have[$Matches[2]] = $Matches[1] }
$off = @(@($want.Keys) + @($have.Keys) | Sort-Object -Unique | Where-Object { $want[$_] -ne $have[$_] })
Show-Check ($want.Count -gt 0 -and $off.Count -eq 0) "$($have.Count) disks and partitions, all with the size LineageOS gives" "different from LineageOS: $($off -join ' ')"

# which partition is called what (LineageOS lists whole disks there too: sda -> sda)
$names = @{}
Get-Content -LiteralPath (Join-Path $Files 'by-name.txt') | Where-Object { $_ -match '(\S+) -> /dev/block/(sd[a-z]+\d+)\s*$' } | ForEach-Object { $names[$Matches[2]] = $Matches[1] }
$list = @{}; $writable = @()
Invoke-Rescue 'zufs list' | Where-Object { $_ -match '^(sd\w+) (\S+) \d+ MB ro=(\d)' } | ForEach-Object {
	if ($Matches[2] -ne '-') { $list[$Matches[1]] = $Matches[2] }
	if ($Matches[3] -ne '1') { $writable += $Matches[1] }
}
$off = @(@($names.Keys) + @($list.Keys) | Sort-Object -Unique | Where-Object { $names[$_] -cne $list[$_] })
Show-Check ($names.Count -gt 0 -and $off.Count -eq 0) "$($names.Count) partition names, the same as in LineageOS" "other names than in LineageOS: $($off -join ' ')"
Show-Check ($list.Count -gt 0 -and $writable.Count -eq 0) 'every one is read-only' "writable: $($writable -join ' ')"

# what is read is right: BOOT holds the image this PC wrote
$sha = @(Get-Content -LiteralPath (Join-Path $Files 'test-images-written.txt'))[-1].Trim()
$r = (Invoke-Rescue 'zufs sum boot' 60) -join ' '
Show-Check ($r.StartsWith($sha)) 'BOOT reads back exactly as this PC wrote it (59 MB)' "BOOT reads as $r, not $sha"

$dev = $list.Keys | Where-Object { $list[$_] -eq 'boot' }
$r = (Invoke-Rescue ('read a x < /proc/uptime; for i in 1 2 3 4 5; do echo 3 > /proc/sys/vm/drop_caches; dd if=/dev/' + $dev + ' of=/dev/null bs=1048576 2> /dev/null; done; read b x < /proc/uptime; echo $a $b') 60) -join ' '
$a, $b = $r -split ' ' | ForEach-Object { [double]::Parse($_, [Globalization.CultureInfo]::InvariantCulture) }
Write-Host "speed  $([Math]::Round(5 * 61.865984 / [Math]::Max($b - $a, 0.01))) MB/s, reading BOOT five times"

$k = Invoke-Rescue 'dmesg'
[IO.File]::WriteAllText($Log, (($k -join "`n") + "`n"))
# in this exact case: ramoops is no Oops
$wrong = @($k | Where-Object { $_ -cmatch 'Unable to handle|Internal error|BUG:|WARNING:|Oops|event: |I/O error|link startup failed' })
Show-Check ($wrong.Count -eq 0) 'no storage or kernel fault in the log' ($wrong | Select-Object -First 5 | Out-String)
$k | Where-Object { $_ -match 'power mode|max gear|refused setting|scsi .*Direct-Access|1 us tick' } | ForEach-Object { Write-Host "log    $($_.Substring(0, [Math]::Min(150, $_.Length)))" }
if ($bad) { Write-Host 'PHONE_STORAGE_FAILED'; exit 1 }
Write-Host 'PHONE_STORAGE_OK'
