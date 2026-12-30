<#
Try write-system.ps1 without a phone: a small script answers in adb's place, with a
file as the USERDATA partition and three small pieces as the system.

  powershell -NoProfile -ExecutionPolicy Bypass -File f62-port\tests\test-system-tool.ps1 -Work <new folder>

The folder must not exist yet; it is removed at the end.
#>
param([Parameter(Mandatory = $true)][string]$Work)
$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Work) { Write-Host "STOP: $Work exists already"; exit 1 }
$port = Split-Path -Parent $PSScriptRoot
$MB = 1048576
$null = New-Item -ItemType Directory -Path "$Work\port\scripts", "$Work\port\out\system", "$Work\good", "$Work\phone"
$Work = (Resolve-Path -LiteralPath $Work).ProviderPath
Copy-Item -LiteralPath "$port\scripts\write-system.ps1" -Destination "$Work\port\scripts"

function Get-Sum([byte[]]$bytes) {
	$h = [Security.Cryptography.SHA256]::Create()
	return (($h.ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join '')
}
$random = New-Object Random 62
$system = New-Object byte[] (3 * $MB)
$random.NextBytes($system)
$before = New-Object byte[] (4 * $MB)	# LineageOS's data; the last MB is behind ztOS
$random.NextBytes($before)
$after = [byte[]]$before.Clone()
[Array]::Copy($system, $after, $system.Length)
$list = @("size $($system.Length)", "piece $MB")
foreach ($i in 0..2) {
	$part = New-Object byte[] $MB
	[Array]::Copy($system, $i * $MB, $part, 0, $MB)
	$f = [IO.File]::Create("$Work\good\f62-system.0$i.gz")
	$z = New-Object IO.Compression.GZipStream($f, [IO.Compression.CompressionMode]::Compress)
	$z.Write($part, 0, $MB); $z.Close(); $f.Close()
	$list += "$i $(Get-Sum $part) $((Get-FileHash -Algorithm SHA256 -LiteralPath "$Work\good\f62-system.0$i.gz").Hash.ToLower())"
}
[IO.File]::WriteAllText("$Work\good\f62-system.txt", ($list -join "`n") + "`n")
$sumBefore = Get-Sum $before; $sumAfter = Get-Sum $after

# --- the stand-in for adb -------------------------------------------------------------
[IO.File]::WriteAllText("$Work\adb.ps1", @'
$p = Join-Path $PSScriptRoot 'phone'
$MB = 1048576
$is = @{ state = 'recovery'; name = 'f62'; node = '/dev/block/sda33'; label = 'PARTNAME=userdata'; size = '116563902464'
	mounts = '0'; holders = '0'; room = '900000'; fault = '' }
foreach ($w in (Get-Content -LiteralPath "$p\is.txt") -split ' ') { if ($w) { $k, $v = $w -split ':'; $is[$k] = $v } }
Add-Content -LiteralPath "$p\asked.txt" -Value ($args -join ' ')
function Edit-Byte($f, $at) { $s = [IO.File]::Open($f, 'Open'); $s.Position = $at; $b = $s.ReadByte(); $s.Position = $at; $s.WriteByte($b -bxor 1); $s.Close() }
$cmd = $args -join ' '
$tmp = "$p\tmp.gz"
switch -Regex -CaseSensitive ($cmd) {
	'^devices$' { 'List of devices attached'; foreach ($s in $is.state -split ',') { "FAKE`t$s" }; ''; break }
	'^shell getprop ro\.product\.device$' { $is.name; break }
	'^shell id -u$' { '0'; break }
	'^shell readlink -f /dev/block/by-name/userdata$' { $is.node; break }
	'^shell grep PARTNAME /sys/class/block/sda33/uevent$' { $is.label; break }
	'^shell blockdev --getsize64 /dev/block/sda33$' { $is.size; break }
	'^shell grep -c sda33 /proc/mounts \|\| true$' { $is.mounts; break }
	'^shell ls /sys/class/block/sda33/holders \| wc -l$' { $is.holders; break }
	'^shell command -v (gzip|dd|sha256sum)$' { "/system/bin/$($Matches[1])"; break }
	'^shell stat -f -c %a /tmp$' { $is.room; break }
	'^shell stat -f -c %S /tmp$' { '4096'; break }
	'^shell sha256sum /tmp/f62-system\.gz$' { "$((Get-FileHash -Algorithm SHA256 -LiteralPath $tmp).Hash.ToLower())  /tmp/f62-system.gz"; break }
	'^shell rm -f /tmp/f62-system\.gz$' { Remove-Item -LiteralPath $tmp -ErrorAction SilentlyContinue; break }
	'^shell dd if=/dev/block/sda33 bs=1048576 skip=(\d+) count=1 2>/dev/null \| sha256sum$' {
		$s = [IO.File]::OpenRead("$p\userdata"); $s.Position = [int]$Matches[1] * $MB
		$b = New-Object byte[] $MB; $null = $s.Read($b, 0, $MB); $s.Close()
		$h = [Security.Cryptography.SHA256]::Create()
		"$(($h.ComputeHash($b) | ForEach-Object { $_.ToString('x2') }) -join '')  -"; break
	}
	'^shell gzip -dc /tmp/f62-system\.gz \| dd of=/dev/block/sda33 bs=1048576 seek=(\d+) conv=notrunc 2>/dev/null && sync && echo 3 > /proc/sys/vm/drop_caches$' {
		$at = [int]$Matches[1] * $MB
		$z = New-Object IO.Compression.GZipStream([IO.File]::OpenRead($tmp), [IO.Compression.CompressionMode]::Decompress)
		$s = [IO.File]::Open("$p\userdata", 'Open'); $s.Position = $at; $z.CopyTo($s); $s.Close(); $z.Close()
		if ($is.fault -eq 'write') { Edit-Byte "$p\userdata" ($at + 5000) }
		if ($is.fault -eq 'dd') { exit 1 }
		break
	}
	'^push .* /tmp/f62-system\.gz$' {
		Copy-Item -LiteralPath $args[1] -Destination $tmp -Force
		if ($is.fault -eq 'push') { Edit-Byte $tmp 5000 }
		if ($is.fault -eq 'cable') { exit 1 }
		break
	}
	default { "not expected: $cmd"; exit 99 }
}
exit 0
'@)

# --- the cases --------------------------------------------------------------------------
$failed = 0
function Test-Case($what, $phone, $holds, $call, $code, $says, $want, $spoil) {
	Remove-Item -Path "$Work\port\out\system\*", "$Work\phone\*" -Force
	Copy-Item -Path "$Work\good\*" -Destination "$Work\port\out\system"
	if ($spoil) { & $spoil "$Work\port\out\system" }
	[IO.File]::WriteAllBytes("$Work\phone\userdata", $holds)
	[IO.File]::WriteAllText("$Work\phone\is.txt", $phone)
	[IO.File]::WriteAllText("$Work\phone\asked.txt", '')
	$out = (& powershell -NoProfile -ExecutionPolicy Bypass -File "$Work\port\scripts\write-system.ps1" @call -Adb "$Work\adb.ps1") -join ' '
	$rc = $LASTEXITCODE
	$now = [IO.File]::ReadAllBytes("$Work\phone\userdata")
	$sum = Get-Sum $now
	$ok = if ($want -is [string]) { $sum -eq $want } else { & $want $now }
	if ($rc -eq $code -and $out -like "*$says*" -and $ok) { Write-Host "ok     $what" }
	else { Write-Host "FAIL   ${what}: exit $rc, USERDATA as expected: $ok, said: $out"; $script:failed++ }
}
$write = 'write', '-EraseUserdata'
$same = $sumBefore
Test-Case 'check says what is there' '' $before @('check') 0 'USERDATA holds something else' $same
Test-Case 'check knows ztOS' '' $after @('check') 0 'USERDATA begins with this ztOS system' $sumAfter
Test-Case 'write refuses without the word for it' '' $before @('write') 1 'Say so with -EraseUserdata' $same
Test-Case 'write, and nothing behind it changes' '' $before $write 0 'read back and compared (3 of 3 pieces were new)' $sumAfter
Test-Case 'a second time there is nothing to do' '' $after $write 0 '(0 of 3 pieces were new)' $sumAfter
$half = [byte[]]$after.Clone(); [Array]::Copy($before, $MB, $half, $MB, $MB)
Test-Case 'after an interruption only the rest is written' '' $half $write 0 '(1 of 3 pieces were new)' $sumAfter
Test-Case 'a piece damaged on its way is not written' 'fault:push' $before $write 1 'piece 0 arrived damaged and was not written' $same
Test-Case 'the cable is pulled' 'fault:cable' $before $write 1 'copying piece 0 to the phone failed' $same
Test-Case 'a write that goes wrong is noticed' 'fault:write' $before $write 1 'piece 0 does not read back as written' { param($now) (Get-Sum $now[$MB..(4 * $MB - 1)]) -eq (Get-Sum $before[$MB..(4 * $MB - 1)]) }
Test-Case 'so is one that ends early' 'fault:dd' $before $write 1 "failed" { $true }
Test-Case 'another phone' 'name:beyond1lte' $before $write 1 "not a Galaxy F62 but 'beyond1lte'" $same
Test-Case 'LineageOS is running' 'state:device' $before $write 1 "in state 'device'" $same
Test-Case 'two phones' 'state:recovery,recovery' $before $write 1 '2 phones are connected' $same
Test-Case 'the name leads elsewhere' 'node:/dev/block/sda32' $before $write 1 'USERDATA is /dev/block/sda32' $same
Test-Case 'the partition has another name' 'label:PARTNAME=cache' $before $write 1 "not USERDATA but 'PARTNAME=cache'" $same
Test-Case 'the partition has another size' 'size:51200000' $before $write 1 'USERDATA has 51200000 bytes' $same
Test-Case 'it is mounted' 'mounts:1' $before $write 1 'USERDATA is in use' $same
Test-Case 'something else holds it' 'holders:1' $before $write 1 'USERDATA is in use' $same
Test-Case 'no room in memory' 'room:100' $before $write 1 'has room for 409600 bytes' $same
Test-Case 'a damaged piece on this computer' '' $before $write 1 'f62-system.01.gz does not match its checksum' $same { param($d) $b = [IO.File]::ReadAllBytes("$d\f62-system.01.gz"); $b[900] = $b[900] -bxor 1; [IO.File]::WriteAllBytes("$d\f62-system.01.gz", $b) }
Test-Case 'a missing piece' '' $before $write 1 'f62-system.02.gz is missing' $same { param($d) Remove-Item -LiteralPath "$d\f62-system.02.gz" }
Test-Case 'a list with a piece too few' '' $before $write 1 'do not make 3145728 bytes' $same { param($d) $l = Get-Content -LiteralPath "$d\f62-system.txt"; Set-Content -LiteralPath "$d\f62-system.txt" -Value $l[0..3] -Encoding ASCII }
Test-Case 'a list out of order' '' $before $write 1 'piece 1 is missing' $same { param($d) $l = Get-Content -LiteralPath "$d\f62-system.txt"; Set-Content -LiteralPath "$d\f62-system.txt" -Value $l[0, 1, 2, 4, 3] -Encoding ASCII }
Test-Case 'nothing packed yet' '' $before $write 1 'pack-system.sh makes it' $same { param($d) Remove-Item -Path "$d\*" }

Remove-Item -LiteralPath $Work -Recurse -Force
if ($failed) { Write-Host "$failed failed"; exit 1 }
Write-Host 'SYSTEM_TOOL_OK'
