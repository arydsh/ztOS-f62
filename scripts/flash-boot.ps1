<#
Put an image into the Galaxy F62's BOOT partition, and nowhere else.

  flash-boot.ps1 check                  say what is in BOOT now; writes nothing
  flash-boot.ps1 restore                put LineageOS's own boot image back
  flash-boot.ps1 test                   put the rescue test image in
  flash-boot.ps1 test -Image storage    put the one in that can read the storage
  flash-boot.ps1 test -Image touch      put the one in with the touchscreen
  flash-boot.ps1 test -Image ztos       put the one in that starts ztOS

restore and test want the phone in LineageOS recovery, with ADB turned on there
(Advanced, Enable ADB). The image is checked on the phone before it is written,
and BOOT is read back afterwards. What is left of BOOT is filled with zeros.

test also refuses to overwrite an image there is no copy of: after a LineageOS
update, phone-files\boot-lineageos.img has to be copied again first.

  powershell -ExecutionPolicy Bypass -File f62-port\scripts\flash-boot.ps1 check
#>
param(
	[Parameter(Mandatory = $true)][ValidateSet('check', 'restore', 'test')][string]$Do,
	[ValidateSet('rescue', 'storage', 'touch', 'ztos')][string]$Image = 'rescue',
	[string]$Adb = 'C:\Program Files\ASUS\GlideX\adb.exe'
)
$ErrorActionPreference = 'Stop'
$port = Split-Path -Parent $PSScriptRoot
$files = Join-Path (Split-Path -Parent $port) 'phone-files'
$lineage = Join-Path $files 'boot-lineageos.img'
$written = Join-Path $files 'test-images-written.txt'	# what this script has put into BOOT
$size = 61865984	# bytes in BOOT
$boot = '/dev/block/by-name/boot'

function Stop-Here($text) {
	Write-Host "STOP: $text"
	exit 1
}

function Invoke-Phone($cmd) {
	$out = & $Adb shell $cmd
	if ($LASTEXITCODE -ne 0) { Stop-Here "on the phone, '$cmd' failed: $out" }
	return ($out -join "`n").Trim()
}

function Get-Sha($path) {
	return (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLower()
}

# A copy of an image with zeros up to the size of BOOT, and its checksum: what
# BOOT has to hold once it is written.
function New-Padded($image, $copy) {
	if (-not (Test-Path -LiteralPath $image)) { Stop-Here "$image is missing" }
	$want = ((Get-Content -LiteralPath "$image.sha256" -TotalCount 1) -split ' ')[0]
	if ((Get-Sha $image) -ne $want) { Stop-Here "$image does not match its checksum file" }
	if ((Get-Item -LiteralPath $image).Length -gt $size) { Stop-Here "$image is larger than BOOT" }
	Copy-Item -LiteralPath $image -Destination $copy -Force
	$f = [IO.File]::Open($copy, 'Open', 'ReadWrite')
	try { $f.SetLength($size) } finally { $f.Close() }
	return Get-Sha $copy
}

if (-not (Test-Path -LiteralPath $Adb)) { Stop-Here "no adb at $Adb (give its place with -Adb)" }
$found = @(& $Adb devices | Where-Object { $_ -match "`t" })
if ($found.Count -ne 1) { Stop-Here "$($found.Count) phones are connected with ADB on; it has to be exactly one" }
$state = ($found[0] -split "`t")[1].Trim()
if ($Do -ne 'check' -and $state -ne 'recovery') { Stop-Here "the phone is in state '$state'; restart it into recovery first" }
if ($state -notin 'device', 'recovery') { Stop-Here "the phone is in state '$state'" }

$name = Invoke-Phone 'getprop ro.product.device'
if ($name -ne 'f62') { Stop-Here "this is not a Galaxy F62 but '$name'" }
if ((Invoke-Phone 'id -u') -ne '0') {
	& $Adb root | Out-Null
	Start-Sleep -Seconds 3
	if ($state -eq 'recovery') { & $Adb wait-for-recovery } else { & $Adb wait-for-device }
	if ((Invoke-Phone 'id -u') -ne '0') { Stop-Here 'no root over ADB' }
}
$bytes = Invoke-Phone "blockdev --getsize64 $boot"
if ($bytes -ne "$size") { Stop-Here "BOOT has $bytes bytes, not $size" }

$tmp = Join-Path $env:TEMP 'f62-boot-lineage.img'
$tmpTest = Join-Path $env:TEMP 'f62-boot-test.img'
try {
	$shaLineage = New-Padded $lineage $tmp
	$shaTest = @{}
	foreach ($n in 'rescue', 'storage', 'touch', 'ztos') {
		$f = Join-Path $port "out\f62-$n.img"
		if (Test-Path -LiteralPath $f) { $shaTest[$n] = New-Padded $f "$tmpTest.$n" }
	}
	$now = (Invoke-Phone "sha256sum $boot").Split(' ')[0]
	$old = if (Test-Path -LiteralPath $written) { @(Get-Content -LiteralPath $written) } else { @() }
	$known = @($shaTest.Keys | Where-Object { $shaTest[$_] -eq $now })
	$what = if ($now -eq $shaLineage) { "LineageOS's own image, the same as the saved copy" }
		elseif ($known) { "the current $($known[0]) test image" }
		elseif ($old -contains $now) { 'an earlier test image' }
		else { 'an image there is no copy of' }
	Write-Host "BOOT holds $what."
	if ($Do -eq 'check') { exit 0 }

	if ($Do -eq 'restore') { $from = $tmp; $sha = $shaLineage }
	else {
		if (-not $shaTest[$Image]) { Stop-Here "out\f62-$Image.img is missing" }
		if ($what -eq 'an image there is no copy of') { Stop-Here 'copy it first; it would be lost' }
		$from = "$tmpTest.$Image"; $sha = $shaTest[$Image]
	}

	& $Adb push $from /tmp/f62-boot.img | Out-Null
	if ($LASTEXITCODE -ne 0) { Stop-Here 'copying to the phone failed; BOOT is unchanged' }
	if ((Invoke-Phone 'sha256sum /tmp/f62-boot.img').Split(' ')[0] -ne $sha) { Stop-Here 'the copy on the phone is damaged; BOOT is unchanged' }
	if ($Do -eq 'test') { Add-Content -LiteralPath $written -Value $sha -Encoding ASCII }

	Invoke-Phone "dd if=/tmp/f62-boot.img of=$boot bs=1048576 conv=fsync 2>/dev/null && sync && echo 3 > /proc/sys/vm/drop_caches" | Out-Null
	$now = (Invoke-Phone "sha256sum $boot").Split(' ')[0]
	Invoke-Phone 'rm /tmp/f62-boot.img' | Out-Null
	if ($now -ne $sha) { Stop-Here 'BOOT does not read back as written. Leave the phone in recovery and run this again.' }
	Write-Host "WRITTEN: BOOT now holds $(if ($Do -eq 'restore') { "LineageOS's own image" } else { "the $Image test image" }), read back and compared."
} finally {
	Remove-Item -LiteralPath $tmp, "$tmpTest.rescue", "$tmpTest.storage", "$tmpTest.touch", "$tmpTest.ztos" -ErrorAction SilentlyContinue
}
