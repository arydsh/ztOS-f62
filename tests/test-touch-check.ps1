<#
Try touch-on-phone.ps1 without a phone: a small script answers in the rescue
shell's place, with what ztouch and zpower say in the emulated phone.

  powershell -NoProfile -ExecutionPolicy Bypass -File f62-port\tests\test-touch-check.ps1 -Work <new folder>

The folder must not exist yet; it is removed at the end. The cases run at the
same time, each in a folder of its own.
#>
param([Parameter(Mandatory = $true)][string]$Work)
$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Work) { Write-Host "STOP: $Work exists already"; exit 1 }
$port = Split-Path -Parent $PSScriptRoot
$null = New-Item -ItemType Directory -Path $Work
$Work = (Resolve-Path -LiteralPath $Work).ProviderPath

$fake = @'
param([Parameter(Position = 0)][string]$Command, [string]$Script, [int]$Seconds = 30)
$w = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
$fault = [IO.File]::ReadAllText("$w\fault.txt")
$asked = if (Test-Path -LiteralPath "$w\asked.txt") { @(Get-Content -LiteralPath "$w\asked.txt") } else { @() }
if ($fault -eq 'hang' -and $asked -contains 'ztouch look') { Write-Host 'STOP: no answer from 172.16.42.1'; exit 1 }
Add-Content -LiteralPath "$w\asked.txt" -Value $Command
$powered = $fault -in 'powered', 'incomplete', 'storm', 'log', 'late'
switch -Exact ($Command) {
	'uname -r; ls /bin/ztouch' { '7.3.7-ztos-f62'; if ($fault -eq 'rescue') { 'ls: /bin/ztouch: No such file or directory'; exit 1 }; '/bin/ztouch' }
	'ztouch look' {
		'ztouch: cmu_top.gate.peric0_bus [0x1a2420bc] = 0x00000000'
		if ($fault -eq 'clock') { 'ztouch: STOP: that is not the 200 MHz the device tree gives'; exit 1 }
		if ($fault -eq 'attached') { "ztouch: no answer from the chip: i2ctransfer: can't set address to 0x48: Device or resource busy"; exit 1 }
		'ztouch: its bus is i2c-1'
		if (-not $powered) { 'ztouch: no answer from the chip: i2ctransfer: I2C_RDWR: Connection timed out'; exit 1 }
		'ztouch: the chip answers: state 0x20, id 0xac 0x77 0x10 0x01 0x00, firmware 0x80, panel 0x0f 0xff'
	}
	'zpower table' { 'zpower: 9 channels at 0x07400, number 2 is entry 3: 16 messages of 16 bytes' }
	'zpower read' { if ($fault -eq 'apm') { 'zpower: register 0x58: no answer from the APM'; exit 1 }; 'zpower: LDO19M, tsp_io 1.8 V: 0x58 = 0x2c: off (mode 0)' }
	'ztouch on' { if ($fault -eq 'silent') { 'ztouch: STOP: it does not answer, although its supplies are on'; exit 1 }; 'ztouch: the touchscreen is on' }
	'grep s6sy761 /proc/interrupts' {
		$n = @($asked | Where-Object { $_ -eq $Command }).Count * $(if ($fault -eq 'storm') { 90000 } else { 3 })
		"386:       $n          4          0          0          0          0          0          0  exynos7_wkup_irq_chip   8 Level     s6sy761_irq"
	}
	'ztouch test 7' {
		'reading /dev/input/event1'
		'screen 1080x2400, touch 0..4095 x 0..4095'
		'7 touches, 7 lifted, up to 2 fingers together, 412 reports, 0 lost'
		if ($fault -eq 'incomplete') { 'squares: top-left; 6 touches beside the white one'; 'TOUCH_INCOMPLETE'; exit 1 }
		'squares: top-left top-right bottom-left bottom-right middle; 0 touches beside the white one'; 'TOUCH_OK'
	}
	'ztouch off' { 'ztouch: the driver is detached' }
	'dmesg' {
		'[    0.021873] ramoops: using 0x8000@0xeb308000, ecc: 0'
		if (-not $powered) { '[    9.261664] exynos5-hsi2c 104b0000.i2c: tx timeout' }	# asked without power
		'[   59.000000] zboot| ztouch: the chip answers: state 0x20'
		'[   60.000000] input: s6sy761 as /devices/platform/soc@0/104b0000.i2c/i2c-1/1-0048/input/input4'
		if ($fault -eq 'late') { '[   62.000000] exynos5-hsi2c 104b0000.i2c: tx timeout' }
		if ($fault -eq 'log') { '[   61.000000] s6sy761 1-0048: failed to read events' }
	}
	default { "not expected: $Command"; exit 99 }
}
exit 0
'@

# name, fault, end, the one FAIL or STOP line there has to be, commands in their order
$dm = 'dmesg'
$look = 'uname -r; ls /bin/ztouch', 'ztouch look', $dm
$count = 'grep s6sy761 /proc/interrupts'
$draw = 'ztouch on', $dm, $count, $count, 'ztouch test 7', $dm, $count
$off = 'ztouch off', $dm
$power = 'zpower table', $dm, 'zpower read', $dm
$cases = @(
	@('a chip that has power: the power chip is left alone', 'powered', 0, '', ($look + $draw + $off)),
	@('a chip without power: the power chip is asked, then all works', 'none', 0, '', ($look + $power + $draw + $off)),
	@('a chip that is on already', 'attached', 0, '', ($look + $draw + $off)),
	@('the rescue image is not taken for the touch one', 'rescue', 1, 'STOP: the touch test image is not running', $look[0..0]),
	@('a bus that cannot be set up: nothing is switched on', 'clock', 1, 'FAIL   the bus could not be set up', ($look + $off)),
	@('a phone that hangs is noticed', 'hang', 1, "STOP: the phone stopped answering after 'ztouch look'", $look[0..1]),
	@('a power chip that does not answer: nothing is switched on', 'apm', 1, 'FAIL   the power chip could not be asked', ($look + $power + $off)),
	@('a chip that stays silent: no drawing, switched off', 'silent', 1, 'FAIL   ztouch on ended with 1', ($look + $power + 'ztouch on', $dm + $off)),
	@('an interrupt that never stops', 'storm', 1, 'FAIL   it asks without end: 90000 interrupts', ($look + $draw + $off)),
	@('squares that were not reached', 'incomplete', 1, 'FAIL   the touch test is not complete', ($look + $draw + $off)),
	@('a bus that stops answering later on', 'late', 1, 'FAIL   [   62.000000] exynos5-hsi2c 104b0000.i2c: tx timeout', ($look + $draw + $off)),
	@('a fault in the log', 'log', 1, 'FAIL   [   61.000000] s6sy761 1-0048: failed to read events', ($look + $draw + $off))
)
$running = foreach ($c in $cases) {
	$d = Join-Path $Work $c[1]
	$null = New-Item -ItemType Directory -Path "$d\port\scripts", "$d\port\out"
	Copy-Item -LiteralPath "$port\scripts\touch-on-phone.ps1" -Destination "$d\port\scripts"
	[IO.File]::WriteAllText("$d\port\scripts\rescue-shell.ps1", $fake)
	[IO.File]::WriteAllText("$d\fault.txt", $c[1])
	$p = Start-Process powershell -PassThru -WindowStyle Hidden -RedirectStandardOutput "$d\said.txt" -RedirectStandardError "$d\errors.txt" `
		-ArgumentList '-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$d\port\scripts\touch-on-phone.ps1`"", '-Seconds', '7'
	$null = $p.Handle	# without this the exit code is lost
	$p
}
$failed = 0
for ($i = 0; $i -lt $cases.Count; $i++) {
	$what, $fault, $end, $line, $asks = $cases[$i]
	$d = Join-Path $Work $fault
	if (-not $running[$i].WaitForExit(120000)) { $running[$i].Kill() }
	$out = @(Get-Content -LiteralPath "$d\said.txt")
	$wrong = @($out | Where-Object { $_ -match '^(FAIL|STOP)' })
	$asked = @(Get-Content -LiteralPath "$d\asked.txt")
	$is = $running[$i].ExitCode -eq $end -and ($asked -join '|') -eq ($asks -join '|') -and (Get-Item -LiteralPath "$d\errors.txt").Length -eq 0
	$is = $is -and $(if ($line) { $wrong.Count -eq 1 -and $wrong[0].StartsWith($line) } else { $wrong.Count -eq 0 -and $out[-1] -eq 'PHONE_TOUCH_OK' })
	if ($is -and $end -eq 0) { $is = Test-Path -LiteralPath "$d\port\out\touch-boot-dmesg.txt" }
	if ($is) { Write-Host "ok     $what" }
	else {
		Write-Host "FAIL   ${what}: exit $($running[$i].ExitCode), asked: $($asked -join ' | '), said:"
		$out + @(Get-Content -LiteralPath "$d\errors.txt") | ForEach-Object { Write-Host "         $_" }
		$failed++
	}
}
Remove-Item -LiteralPath $Work -Recurse -Force -Confirm:$false
if ($failed) { Write-Host 'TOUCH_CHECK_FAILED'; exit 1 }
Write-Host 'TOUCH_CHECK_OK'
