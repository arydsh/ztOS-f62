<#
Put ztOS's system into the Galaxy F62's USERDATA partition, and nowhere else.

  write-system.ps1 check                      look at the phone and the files; writes nothing
  write-system.ps1 write -EraseUserdata       write it

This erases what LineageOS keeps there: all apps, settings, pictures and files. The
way back is "Factory reset" in LineageOS recovery, once flash-boot.ps1 restore has put
its boot image back; it starts with an empty phone then.

Wants the phone in LineageOS recovery, with ADB turned on there (Advanced, Enable ADB),
and the pieces pack-system.sh made. Each is checked on the phone before it is written,
and read back afterwards. A piece that is already there is not written again, so after
an interruption it can simply be started once more.

  powershell -ExecutionPolicy Bypass -File f62-port\scripts\write-system.ps1 check
#>
param(
	[Parameter(Mandatory = $true)][ValidateSet('check', 'write')][string]$Do,
	[switch]$EraseUserdata,
	[string]$Adb = 'C:\Program Files\ASUS\GlideX\adb.exe'
)
$ErrorActionPreference = 'Stop'
$from = Join-Path (Split-Path -Parent $PSScriptRoot) 'out\system'
$part = '/dev/block/by-name/userdata'
$node = 'sda33'	# what that is on an SM-E625F with 128 GB, and its bytes
$size = 116563902464
$copy = '/tmp/f62-system.gz'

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

# --- the files --------------------------------------------------------------------------
$list = Join-Path $from 'f62-system.txt'
if (-not (Test-Path -LiteralPath $list)) { Stop-Here "$list is missing (pack-system.sh makes it)" }
$lines = @(Get-Content -LiteralPath $list)
if ($lines[0] -notmatch '^size (\d+)$') { Stop-Here "$list cannot be read" }
$whole = [int64]$Matches[1]
if ($lines[1] -notmatch '^piece (\d+)$') { Stop-Here "$list cannot be read" }
$piece = [int64]$Matches[1]
$blocks = $piece / 1048576
$pieces = @($lines | Select-Object -Skip 2 | ForEach-Object {
	if ($_ -notmatch '^(\d+) ([0-9a-f]{64}) ([0-9a-f]{64})$') { Stop-Here "$list cannot be read: $_" }
	[pscustomobject]@{ Number = [int]$Matches[1]; Content = $Matches[2]; Packed = $Matches[3]
		File = Join-Path $from ('f62-system.{0:00}.gz' -f [int]$Matches[1]) }
})
if ($pieces.Count * $piece -ne $whole -or $whole -gt $size) { Stop-Here "$($pieces.Count) pieces of $piece bytes do not make $whole bytes" }
for ($i = 0; $i -lt $pieces.Count; $i++) {
	$p = $pieces[$i]
	if ($p.Number -ne $i) { Stop-Here "piece $i is missing in $list" }
	if (-not (Test-Path -LiteralPath $p.File)) { Stop-Here "$($p.File) is missing" }
	if ((Get-Sha $p.File) -ne $p.Packed) { Stop-Here "$($p.File) does not match its checksum" }
}
Write-Host "ztOS's system: $($pieces.Count) pieces, all as they were packed."

# --- the phone --------------------------------------------------------------------------
if (-not (Test-Path -LiteralPath $Adb)) { Stop-Here "no adb at $Adb (give its place with -Adb)" }
$found = @(& $Adb devices | Where-Object { $_ -match "`t" })
if ($found.Count -ne 1) { Stop-Here "$($found.Count) phones are connected with ADB on; it has to be exactly one" }
$state = ($found[0] -split "`t")[1].Trim()
if ($state -ne 'recovery') { Stop-Here "the phone is in state '$state'; restart it into recovery first" }
$name = Invoke-Phone 'getprop ro.product.device'
if ($name -ne 'f62') { Stop-Here "this is not a Galaxy F62 but '$name'" }
if ((Invoke-Phone 'id -u') -ne '0') {
	& $Adb root | Out-Null
	Start-Sleep -Seconds 3
	& $Adb wait-for-recovery
	if ((Invoke-Phone 'id -u') -ne '0') { Stop-Here 'no root over ADB' }
}
$is = Invoke-Phone "readlink -f $part"
if ($is -ne "/dev/block/$node") { Stop-Here "USERDATA is $is, not $node" }
$label = Invoke-Phone "grep PARTNAME /sys/class/block/$node/uevent"
if ($label -ne 'PARTNAME=userdata') { Stop-Here "$node is not USERDATA but '$label'" }
$bytes = Invoke-Phone "blockdev --getsize64 /dev/block/$node"
if ($bytes -ne "$size") { Stop-Here "USERDATA has $bytes bytes, not $size" }
$used = Invoke-Phone "grep -c $node /proc/mounts || true"
$held = Invoke-Phone "ls /sys/class/block/$node/holders | wc -l"
if ($used -ne '0' -or $held -ne '0') { Stop-Here 'USERDATA is in use; restart recovery and do not open anything there' }
foreach ($t in 'gzip', 'dd', 'sha256sum') { $null = Invoke-Phone "command -v $t" }
$room = [int64](Invoke-Phone 'stat -f -c %a /tmp') * [int64](Invoke-Phone 'stat -f -c %S /tmp')
$most = ($pieces | ForEach-Object { (Get-Item -LiteralPath $_.File).Length } | Measure-Object -Maximum).Maximum
if ($room -lt $most) { Stop-Here "recovery's memory has room for $room bytes; the largest piece has $most" }

function Get-There($p) {	# the checksum of what the phone has in this piece's place
	return (Invoke-Phone "dd if=/dev/block/$node bs=1048576 skip=$($p.Number * $blocks) count=$blocks 2>/dev/null | sha256sum").Split(' ')[0]
}

if ($Do -eq 'check') {
	$first = Get-There $pieces[0]
	Write-Host "USERDATA $(if ($first -eq $pieces[0].Content) { "begins with this ztOS system" } else { "holds something else (LineageOS's data, or a ztOS in use)" }). Nothing was written."
	exit 0
}
if (-not $EraseUserdata) { Stop-Here 'this erases USERDATA: all apps, settings and files on the phone. Say so with -EraseUserdata' }

# --- writing ---------------------------------------------------------------------------
$sent = 0
foreach ($p in $pieces) {
	if ((Get-There $p) -eq $p.Content) { continue }
	& $Adb push $p.File $copy | Out-Null
	if ($LASTEXITCODE -ne 0) { Stop-Here "copying piece $($p.Number) to the phone failed; run this again" }
	if ((Invoke-Phone "sha256sum $copy").Split(' ')[0] -ne $p.Packed) { Stop-Here "piece $($p.Number) arrived damaged and was not written; run this again" }
	Invoke-Phone "gzip -dc $copy | dd of=/dev/block/$node bs=1048576 seek=$($p.Number * $blocks) conv=notrunc 2>/dev/null && sync && echo 3 > /proc/sys/vm/drop_caches" | Out-Null
	if ((Get-There $p) -ne $p.Content) { Stop-Here "piece $($p.Number) does not read back as written; run this again" }
	$sent++
	if ($p.Number % 8 -eq 7) { Write-Host "$($p.Number + 1) of $($pieces.Count) pieces" }
}
Invoke-Phone "rm -f $copy" | Out-Null
Write-Host "WRITTEN: USERDATA now holds ztOS's system, read back and compared ($sent of $($pieces.Count) pieces were new)."
