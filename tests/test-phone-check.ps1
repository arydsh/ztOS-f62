<#
Try storage-on-phone.ps1 without a phone: a small script answers in the rescue
shell's place, with the partitions LineageOS listed.

  powershell -NoProfile -ExecutionPolicy Bypass -File f62-port\tests\test-phone-check.ps1 -Work <new folder>

The folder must not exist yet; it is removed at the end.
#>
param([Parameter(Mandatory = $true)][string]$Work)
$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Work) { Write-Host "STOP: $Work exists already"; exit 1 }
$port = Split-Path -Parent $PSScriptRoot
$null = New-Item -ItemType Directory -Path "$Work\port\scripts", "$Work\port\out", "$Work\phone-files"
$Work = (Resolve-Path -LiteralPath $Work).ProviderPath
Copy-Item -LiteralPath "$port\scripts\storage-on-phone.ps1" -Destination "$Work\port\scripts"
foreach ($f in 'partitions.txt', 'by-name.txt') { Copy-Item -LiteralPath (Join-Path (Split-Path -Parent $port) "phone-files\$f") -Destination "$Work\phone-files" }
[IO.File]::WriteAllText("$Work\phone-files\test-images-written.txt", ('1' * 64) + "`r`n" + ('2' * 64) + "`r`n")

[IO.File]::WriteAllText("$Work\port\scripts\rescue-shell.ps1", @'
param([Parameter(Position = 0)][string]$Command, [string]$Script, [int]$Seconds = 30)
$w = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$fault = [IO.File]::ReadAllText("$w\fault.txt")
$parts = @(Get-Content -LiteralPath "$w\phone-files\partitions.txt" | Where-Object { $_ -match '\ssd\w+\s*$' })
switch -Exact ($Command) {
	'uname -r; ls /bin/zufs' { '7.3.7-ztos-f62'; if ($fault -eq 'rescue') { 'ls: /bin/zufs: No such file or directory'; exit 1 }; '/bin/zufs' }
	'zufs' { if ($fault -eq 'start') { 'zufs: STOP: a clock gate of the storage controller is off'; exit 1 }; 'zufs: 39 disks and partitions, all read-only' }
	'dmesg' {
		'[    0.000000] printk: debug: skip boot console de-registration.'
		'[    0.021873] ramoops: using 0x8000@0xeb308000, ecc: 0'
		'[   31.000000] scsi 0:0:0:0: Direct-Access     SAMSUNG  KLUDG4UHDB-B2D1  0090 PQ: 0 ANSI: 6'
		'[   31.000000] exynos9820-ufs 13d60000.ufs: read-only: refused setting (type 0x16, opcode 0x4, idn 0x03)'
		if ($fault -eq 'log') { '[   31.000000] exynos9820-ufs 13d60000.ufs: event: fatal 0x00020000' }
	}
	'cat /proc/partitions' { 'major minor  #blocks  name'; ''; $parts | ForEach-Object { if ($fault -eq 'size') { $_ -replace '60416 sda12', '60412 sda12' } else { $_ } } }
	'zufs list' {
		$name = @{}
		Get-Content -LiteralPath "$w\phone-files\by-name.txt" | Where-Object { $_ -match '(\S+) -> /dev/block/(sd[a-z]\d+)' } | ForEach-Object { $name[$Matches[2]] = $Matches[1] }
		if ($fault -eq 'name') { $name['sda1'], $name['sda2'] = $name['sda2'], $name['sda1'] }
		foreach ($l in $parts) {
			$null = $l -match '(\d+)\s+(sd\w+)\s*$'
			$d = $Matches[2]
			$n = if ($name[$d]) { $name[$d] } else { '-' }
			"$d $n $([Math]::Floor([long]$Matches[1] / 1024)) MB ro=$([int]($fault -ne 'writable' -or $d -ne 'sda33'))"
		}
	}
	'zufs sum boot' { "$($(if ($fault -eq 'sum') { '1' } else { '2' }) * 64) boot all" }
	'read a x < /proc/uptime; for i in 1 2 3 4 5; do echo 3 > /proc/sys/vm/drop_caches; dd if=/dev/sda12 of=/dev/null bs=1048576 2> /dev/null; done; read b x < /proc/uptime; echo $a $b' { '80.25 80.68' }
	default { "not expected: $Command"; exit 99 }
}
exit 0
'@)

$failed = 0
function Test-Case($what, $fault, $code, $says) {
	[IO.File]::WriteAllText("$Work\fault.txt", $fault)
	$out = @(& powershell -NoProfile -ExecutionPolicy Bypass -File "$Work\port\scripts\storage-on-phone.ps1")
	$rc = $LASTEXITCODE
	$wrong = @($out | Where-Object { $_ -match '^FAIL|^STOP' })
	$is = if ($says) { $wrong.Count -eq 1 -and $wrong[0] -like "*$says*" }
		else { $wrong.Count -eq 0 -and $out[-1] -eq 'PHONE_STORAGE_OK' -and $out -like 'speed  719 MB/s*' }
	if ($rc -eq $code -and $is) { Write-Host "ok     $what" }
	else { Write-Host "FAIL   ${what}: exit $rc, said:"; $out | ForEach-Object { Write-Host "         $_" }; $script:failed++ }
}
Test-Case 'a phone that is as LineageOS described it passes' 'none' 0 ''
Test-Case 'the rescue image is not taken for the storage one' 'rescue' 1 'the storage test image is not running'
Test-Case 'a storage that does not start is noticed' 'start' 1 'zufs ended with 1'
Test-Case 'so is a partition of another size' 'size' 1 'different from LineageOS: sda12'
Test-Case 'two names the wrong way round' 'name' 1 'other names than in LineageOS: sda1 sda2'
Test-Case 'a disk that can be written' 'writable' 1 'writable: sda33'
Test-Case 'a wrong checksum' 'sum' 1 'BOOT reads as 1111'
Test-Case 'a fault in the log' 'log' 1 'event: fatal'
if (-not (Test-Path -LiteralPath "$Work\port\out\storage-boot-dmesg.txt")) { Write-Host 'FAIL   the log was not kept'; $failed++ }
Remove-Item -LiteralPath $Work -Recurse -Force -Confirm:$false
if ($failed) { Write-Host 'PHONE_CHECK_FAILED'; exit 1 }
Write-Host 'PHONE_CHECK_OK'
