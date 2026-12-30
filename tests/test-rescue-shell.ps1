<#
Try rescue-shell.ps1 without a phone: the phone's own busybox answers instead, started
in WSL with its telnet server and its shell, both in ARM code. It sees a /run of its
own, and only this PC can reach it.

  powershell -NoProfile -ExecutionPolicy Bypass -File f62-port\tests\test-rescue-shell.ps1 -Work <new folder>

The folder must not exist yet; it is removed at the end.
#>
param(
	[Parameter(Mandatory = $true)][string]$Work,
	[string]$Distro = 'Ubuntu',
	[int]$Port = 2323
)
$ErrorActionPreference = 'Stop'
$port62 = Split-Path -Parent $PSScriptRoot
$tool = Join-Path $port62 'scripts\rescue-shell.ps1'
$check = Join-Path $port62 'scripts\ztos-check.sh'
if (Test-Path -LiteralPath $Work) { Write-Host "STOP: $Work is there already"; exit 1 }
$null = New-Item -ItemType Directory -Path $Work
$Work = (Resolve-Path -LiteralPath $Work).ProviderPath
$utf8 = New-Object Text.UTF8Encoding $false
$script:failed = 0
$script:cases = 0

function Save-Text($name, $text) {
	$path = Join-Path $Work $name
	[IO.File]::WriteAllText($path, ($text -replace "`r", ''), $utf8)
	return $path
}

function Get-Sha($path) {	# as the phone gets it: without carriage returns
	$b = $utf8.GetBytes(([IO.File]::ReadAllText($path) -replace "`r", ''))
	return [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($b)).Replace('-', '').ToLower()
}

function Invoke-Tool {
	$ErrorActionPreference = 'Continue'
	$out = & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $tool @args -Phone 127.0.0.1 -Port $Port
	return @{ code = $LASTEXITCODE; text = ($out -join "`n").Trim() }
}

function Test-Case($what, $r, $code, $text) {
	$script:cases++
	if ($r.code -eq $code -and $r.text -ceq $text) { Write-Host "ok     $what"; return }
	$script:failed++
	Write-Host "FAIL   $what`n       wanted $code '$text'`n       got    $($r.code) '$($r.text)'"
}

$server = Save-Text 'server.sh' @'
# a private /run and process list, root over nothing but its own files
exec unshare -Urmp --fork --kill-child sh -c '
	mount -t tmpfs tmpfs /run
	mkdir /run/bin
	cp "$HOME/ztos-f62/build/busybox-arm64" /run/bin/busybox
	ln -s busybox /run/bin/sh
	cd /
	ENV=/run/env.sh /run/bin/busybox telnetd -F -b 127.0.0.1:PORT -l /run/bin/sh &
	n=0
	while [ ! -e /run/stop ] && [ $n -lt 900 ]; do sleep 0.1; n=$((n + 1)); done
	kill $!'
'@.Replace('PORT', "$Port")
$there = '/mnt/' + $server.Substring(0, 1).ToLower() + $server.Substring(2).Replace('\', '/')
$start = New-Object Diagnostics.ProcessStartInfo 'wsl.exe', "-d $Distro -- bash `"$there`""
$start.UseShellExecute = $false
$start.CreateNoWindow = $true
$start.RedirectStandardInput = $true
$phone = [Diagnostics.Process]::Start($start)
try {
	$up = $false
	for ($i = 0; $i -lt 40 -and -not $up; $i++) {
		$c = New-Object Net.Sockets.TcpClient
		try { $c.Connect('127.0.0.1', $Port); $up = $c.GetStream().ReadByte() -ge 0 } catch { Start-Sleep -Milliseconds 200 }
		$c.Close()
	}
	if (-not $up) { Write-Host "FAIL   nothing answers on port $Port"; exit 1 }

	Test-Case 'a command and what it says' (Invoke-Tool 'echo one; echo two') 0 "one`ntwo"
	Test-Case 'a command that fails' (Invoke-Tool 'echo no; false') 1 'no'
	Test-Case "another command's exit code" (Invoke-Tool 'sh -c ''exit 7''') 7 ''

	# what an interactive shell would spoil: tabs, a long line, more than its 4096 bytes
	$long = 'x' * 9000
	$lines = (1..400 | ForEach-Object { "`t[ $_ -gt 0 ] &&`tn=`$((n + 1))`t# `"line`" '$_' \ `$HOME ``" }) -join "`n"
	$big = Save-Text 'big.sh' "n=0`n$lines`nlong=$long`necho `"`$n `${#long}`"`t# caf$([char]0xe9)`ncat <<'E'`n`ttab, `"quotes`", 'more', `$HOME, a\\b`nE`nsha256sum < /run/cmd.sh`nexit 3"
	Test-Case "a script of $((Get-Item $big).Length) bytes with tabs, quotes and a line of 9000" (Invoke-Tool -Script $big) 3 `
		"400 9000`n`ttab, `"quotes`", 'more', `$HOME, a\\b`n$(Get-Sha $big)  -"
	$small = Save-Text 'small.sh' 'echo small'
	Test-Case 'a script of one line, with no end of line' (Invoke-Tool -Script $small) 0 'small'
	Test-Case 'after a longer one nothing is left of that' (Invoke-Tool 'cat /run/cmd.sh') 0 'echo small'
	$crlf = Join-Path $Work 'crlf.sh'
	[IO.File]::WriteAllText($crlf, "if true; then`r`n`techo Windows`r`nfi`r`n", $utf8)
	Test-Case 'a script with Windows line ends' (Invoke-Tool -Script $crlf) 0 'Windows'

	$r = Invoke-Tool -Script $check
	Test-Case 'ztos-check.sh, which sees that this is no phone' @{ code = $r.code; text = ($r.text -split "`n")[-1] } 1 `
		'STOP: the image that starts ztOS is not running here'
	Test-Case 'it arrived unchanged' (Invoke-Tool 'sha256sum < /run/cmd.sh') 0 "$(Get-Sha $check)  -"

	# a transfer that spoils one byte
	$null = Invoke-Tool -Script (Save-Text 'spoil.sh' @'
cat > /run/env.sh <<'E'
dd() { busybox dd "$@"; printf X | busybox dd of=/run/cmd.sh bs=1 seek=3 conv=notrunc; }
E
'@)
	Test-Case 'a script that arrived damaged does not run' (Invoke-Tool -Script $small) 1 'STOP: the script arrived damaged; not run'
} finally {
	$null = Invoke-Tool 'touch /run/stop'
	if (-not $phone.WaitForExit(5000)) { $phone.Kill() }
	Remove-Item -Recurse -Force -LiteralPath $Work
}
if ($script:failed) { Write-Host "RESCUE_SHELL_FAILED ($($script:failed) of $($script:cases))"; exit 1 }
Write-Host "RESCUE_SHELL_OK ($($script:cases) cases)"
