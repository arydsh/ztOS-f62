<#
Start the phone's touchscreen from the touch test image, one step at a time, let
someone draw on it, and switch it off again.

  powershell -ExecutionPolicy Bypass -File f62-port\scripts\touch-on-phone.ps1 [-Seconds 180]

The phone has to be running that image (flash-boot.ps1 test -Image touch). When
five squares appear on it, touch the white one: it turns green and the next one
turns white. After the fifth, draw with two fingers at once. The picture goes
away by itself.

Writes nothing to the phone's storage. If the touch chip has no power, its two
supplies are switched on in the power chip and off again at the end.

If the phone hangs, it goes back to recovery by itself within a minute. The last
lines before that are then in /sys/fs/pstore/pmsg-ramoops-0.
#>
param([int]$Seconds = 180, [string]$Log)
$ErrorActionPreference = 'Stop'
$port = Split-Path -Parent $PSScriptRoot
if (-not $Log) { $Log = Join-Path $port 'out\touch-boot-dmesg.txt' }
$shell = Join-Path $PSScriptRoot 'rescue-shell.ps1'
$bad = 0

function Invoke-Rescue($cmd, $wait = 30) {
	$out = & powershell -NoProfile -ExecutionPolicy Bypass -File $shell $cmd -Seconds $wait
	$script:code = $LASTEXITCODE
	return @($out)
}

function Show-Check($ok, $good, $wrong) {
	if ($ok) { Write-Host "ok     $good" } else { Write-Host "FAIL   $wrong"; $script:bad++ }
}

# One step: what it says, and the kernel's log up to then, in case the next one hangs.
function Invoke-Step($cmd, $wait) {
	Write-Host "--- $cmd"
	$out = Invoke-Rescue $cmd $wait
	$rc = $code
	$out | ForEach-Object { Write-Host $_ }
	$k = Invoke-Rescue 'dmesg'
	if ($code -ne 0) { Write-Host "STOP: the phone stopped answering after '$cmd'"; exit 1 }
	[IO.File]::WriteAllText($Log, (($k -join "`n") + "`n"))
	$script:code = $rc
	return $out
}

function Get-Interrupts {	# how often the chip has asked to be read
	$sum = 0
	Invoke-Rescue 'grep s6sy761 /proc/interrupts' | Where-Object { $_ -match '^\s*\d+:((\s+\d+)+)\s' } |
		ForEach-Object { $Matches[1].Trim() -split '\s+' | ForEach-Object { $sum += [long]$_ } }
	return $sum
}

$r = Invoke-Rescue 'uname -r; ls /bin/ztouch'
if ($code -ne 0 -or $r -notcontains '/bin/ztouch') { Write-Host 'STOP: the touch test image is not running on the phone'; exit 1 }

# From the harmless to the less so. "look" ends with 1 if the chip has no power,
# which is no fault; "zpower read" asks the power chip two questions. A chip whose
# driver is attached already is "busy", and has power.
$look = (Invoke-Step 'ztouch look' 45) -join "`n"
$go = $look -notmatch 'STOP'
Show-Check $go 'the chip''s bus works' 'the bus could not be set up'
if ($go -and $look -match 'no answer from the chip' -and $look -notmatch 'resource busy') {
	foreach ($step in 'zpower table', 'zpower read') {
		if ($go) { $null = Invoke-Step $step 45; $go = $code -eq 0 }
	}
	Show-Check $go 'the power chip can be asked' 'the power chip could not be asked; nothing was switched'
}

$on = $false
if ($go) {
	$null = Invoke-Step 'ztouch on' 60
	$on = $code -eq 0
	Show-Check $on 'the touchscreen started' "ztouch on ended with $code"
}
if ($on) {
	Start-Sleep -Seconds 1
	$before = Get-Interrupts
	Start-Sleep -Seconds 2
	$idle = (Get-Interrupts) - $before
	Show-Check ($idle -lt 200) "it is quiet while nobody touches it ($idle interrupts in 2 s)" "it asks without end: $idle interrupts in 2 s"
	Write-Host ">>> on the phone: touch the white square, five times in all, then draw with two fingers at once ($Seconds s at most)"
	$r = (Invoke-Step "ztouch test $Seconds" ($Seconds + 30)) -join "`n"
	Show-Check ($code -eq 0 -and $r -match '(?m)^TOUCH_OK') 'all five squares and two fingers at once' 'the touch test is not complete'
	Show-Check ($r -match ' 0 lost') 'no touches were lost on the way' 'the kernel lost touches'
	Write-Host "       $((Get-Interrupts) - $before) interrupts in all"
}
$null = Invoke-Step 'ztouch off' 45
Show-Check ($code -eq 0) 'switched off again' "ztouch off ended with $code"

# In this exact case: ramoops is no Oops. A chip without power leaves its bus
# waiting, so a timeout there is a fault only once the chip has answered.
$answered = $false
$wrong = @([IO.File]::ReadAllLines($Log) | Where-Object {
	if ($_ -match 'ztouch: the chip answers') { $answered = $true }
	$_ -cmatch 'Unable to handle|Internal error|BUG:|WARNING:|Oops|nobody cared|s6sy761.*failed' -or ($answered -and $_ -cmatch 'hsi2c.*(timeout|error)')
})
Show-Check ($wrong.Count -eq 0) 'no touch or kernel fault in the log' ($wrong | Select-Object -First 5 | Out-String)
Write-Host "       (the kernel's log is in $Log)"
if ($bad) { Write-Host 'PHONE_TOUCH_FAILED'; exit 1 }
Write-Host 'PHONE_TOUCH_OK'
