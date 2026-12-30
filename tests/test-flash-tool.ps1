<#
Try flash-boot.ps1 without a phone: a small script answers in adb's place, with a
file as the BOOT partition.

  powershell -NoProfile -ExecutionPolicy Bypass -File f62-port\tests\test-flash-tool.ps1 -Work <new folder>

Uses the four images in f62-port\out and a made-up image as LineageOS's. The
folder must not exist yet; it is removed at the end.
#>
param([Parameter(Mandatory = $true)][string]$Work)
$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Work) { Write-Host "STOP: $Work exists already"; exit 1 }
$port = Split-Path -Parent $PSScriptRoot
$size = 61865984
$null = New-Item -ItemType Directory -Path "$Work\port\scripts", "$Work\port\out", "$Work\phone-files", "$Work\phone"
$Work = (Resolve-Path -LiteralPath $Work).ProviderPath
Copy-Item -LiteralPath "$port\scripts\flash-boot.ps1" -Destination "$Work\port\scripts"
Copy-Item -Path "$port\out\f62-*.img", "$port\out\f62-*.img.sha256" -Destination "$Work\port\out"

function Get-Sha($path) { (Get-FileHash -Algorithm SHA256 -LiteralPath $path).Hash.ToLower() }
function New-Boot($from, $to) {	# what BOOT holds once an image is written
	Copy-Item -LiteralPath $from -Destination $to -Force
	$f = [IO.File]::Open($to, 'Open'); $f.SetLength($size); $f.Close()
}
$some = New-Object byte[] 3000000
(New-Object Random 62).NextBytes($some)
$lineage = "$Work\phone-files\boot-lineageos.img"
[IO.File]::WriteAllBytes($lineage, $some)
[IO.File]::WriteAllText("$lineage.sha256", "$(Get-Sha $lineage)  boot-lineageos.img`n")
$sha = @{}
foreach ($n in 'lineage', 'rescue', 'storage', 'touch', 'ztos') {
	New-Boot $(if ($n -eq 'lineage') { $lineage } else { "$Work\port\out\f62-$n.img" }) "$Work\$n.boot"
	$sha[$n] = Get-Sha "$Work\$n.boot"
}

# --- the stand-in for adb -------------------------------------------------------------
[IO.File]::WriteAllText("$Work\adb.ps1", @'
$p = Join-Path $PSScriptRoot 'phone'
$boot = "$p\boot"; $tmp = "$p\tmp.img"
$state, $name, $fault = (Get-Content -LiteralPath "$p\is.txt") -split ' '
function Edit-Byte($f) { $s = [IO.File]::Open($f, 'Open'); $s.Position = 5000; $b = $s.ReadByte(); $s.Position = 5000; $s.WriteByte($b -bxor 1); $s.Close() }
function Get-Sum($f, $as) { "$((Get-FileHash -Algorithm SHA256 -LiteralPath $f).Hash.ToLower())  $as" }
Add-Content -LiteralPath "$p\asked.txt" -Value ($args -join ' ')
$node = '/dev/block/by-name/boot'
switch -Exact ($args -join ' ') {
	'devices' { 'List of devices attached'; "FAKE`t$state"; '' }
	'shell getprop ro.product.device' { $name }
	'shell id -u' { '0' }
	"shell blockdev --getsize64 $node" { "$((Get-Item -LiteralPath $boot).Length)" }
	"shell sha256sum $node" { Get-Sum $boot $node }
	'shell sha256sum /tmp/f62-boot.img' { Get-Sum $tmp '/tmp/f62-boot.img' }
	'shell rm /tmp/f62-boot.img' { Remove-Item -LiteralPath $tmp }
	"shell dd if=/tmp/f62-boot.img of=$node bs=1048576 conv=fsync 2>/dev/null && sync && echo 3 > /proc/sys/vm/drop_caches" {
		Copy-Item -LiteralPath $tmp -Destination $boot -Force
		if ($fault -eq 'write') { Edit-Byte $boot }
	}
	default {
		if ($args[0] -eq 'push' -and $args[2] -eq '/tmp/f62-boot.img') {
			Copy-Item -LiteralPath $args[1] -Destination $tmp -Force
			if ($fault -eq 'push') { Edit-Byte $tmp }
		} else { "not expected: $args"; exit 99 }
	}
}
exit 0
'@)

# --- the cases --------------------------------------------------------------------------
$failed = 0
function Test-Case($what, $phone, $before, $call, $code, $says, $after) {
	if ($before) { Copy-Item -LiteralPath "$Work\$before.boot" -Destination "$Work\phone\boot" -Force }
	[IO.File]::WriteAllText("$Work\phone\is.txt", $phone)
	Remove-Item -LiteralPath "$Work\phone\asked.txt" -ErrorAction SilentlyContinue
	$out = (& powershell -NoProfile -ExecutionPolicy Bypass -File "$Work\port\scripts\flash-boot.ps1" @call -Adb "$Work\adb.ps1") -join ' '
	$rc = $LASTEXITCODE
	$holds = Get-Sha "$Work\phone\boot"
	$is = if ($after -eq 'damaged') { $holds -notin $sha.Values } else { $holds -eq $sha[$after] }
	$odd = @(Get-Content -LiteralPath "$Work\phone\asked.txt" | Where-Object { $_ -match 'dd |push' -and $_ -notmatch 'of=/dev/block/by-name/boot |/tmp/f62-boot\.img$' })
	if ($rc -eq $code -and $out -like "*$says*" -and $is -and -not $odd) { Write-Host "ok     $what" }
	else { Write-Host "FAIL   ${what}: exit $rc, BOOT as expected: $is, $odd said: $out"; $script:failed++ }
}
$fine = 'recovery f62 none'
Test-Case 'check tells LineageOS from the rest' $fine lineage @('check') 0 "LineageOS's own image" lineage
Test-Case 'test -Image storage writes the storage image' $fine '' @('test', '-Image', 'storage') 0 'WRITTEN: BOOT now holds the storage test image' storage
Test-Case 'check knows the storage image' $fine '' @('check') 0 'the current storage test image' storage
Test-Case 'test -Image touch writes the touch image' $fine '' @('test', '-Image', 'touch') 0 'WRITTEN: BOOT now holds the touch test image' touch
Test-Case 'check knows the touch image' $fine '' @('check') 0 'the current touch test image' touch
Test-Case 'test -Image ztos writes the one that starts ztOS' $fine '' @('test', '-Image', 'ztos') 0 'WRITTEN: BOOT now holds the ztos test image' ztos
Test-Case 'check knows it' $fine '' @('check') 0 'the current ztos test image' ztos
Test-Case 'test alone still writes the rescue image' $fine '' @('test') 0 'WRITTEN: BOOT now holds the rescue test image' rescue
Test-Case 'restore puts LineageOS back' $fine '' @('restore') 0 "WRITTEN: BOOT now holds LineageOS's own image" lineage
Test-Case 'nothing is written outside recovery' 'device f62 none' '' @('test', '-Image', 'storage') 1 "in state 'device'" lineage
Test-Case 'nor to another phone' 'recovery beyond1lte none' '' @('test', '-Image', 'storage') 1 'not a Galaxy F62' lineage
Test-Case 'nor from a damaged copy' 'recovery f62 push' '' @('test', '-Image', 'storage') 1 'BOOT is unchanged' lineage
Test-Case 'a bad write is noticed' 'recovery f62 write' '' @('test', '-Image', 'storage') 1 'does not read back as written' damaged
Test-Case 'an image without a copy is not overwritten' $fine '' @('test', '-Image', 'storage') 1 'an image there is no copy of' damaged
Test-Case 'and restore repairs it' $fine '' @('restore') 0 "WRITTEN: BOOT now holds LineageOS's own image" lineage
$list = @(Get-Content -LiteralPath "$Work\phone-files\test-images-written.txt")
if (($list -join ' ') -eq "$($sha.storage) $($sha.touch) $($sha.ztos) $($sha.rescue) $($sha.storage)") { Write-Host 'ok     the list of written images is right' }
else { Write-Host "FAIL   the list of written images: $list"; $failed++ }
Remove-Item -LiteralPath $Work -Recurse -Force -Confirm:$false
if ($failed) { Write-Host 'FLASH_TOOL_FAILED'; exit 1 }
Write-Host 'FLASH_TOOL_OK'
