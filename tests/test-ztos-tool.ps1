<#
Try ztos-on-phone.ps1 without a phone: a small script takes ssh's place, and what it is given
runs in WSL, as the phone would run it.

  powershell -NoProfile -ExecutionPolicy Bypass -File f62-port\tests\test-ztos-tool.ps1 -Work <new folder>

The folder must not exist yet; it is removed at the end.
#>
param([Parameter(Mandatory = $true)][string]$Work)
$ErrorActionPreference = 'Stop'
if (Test-Path -LiteralPath $Work) { Write-Host "STOP: $Work exists already"; exit 1 }
$port = Split-Path -Parent $PSScriptRoot
$null = New-Item -ItemType Directory -Path "$Work\port\scripts", "$Work\phone-files\login-key"
$Work = (Resolve-Path -LiteralPath $Work).ProviderPath
Copy-Item -LiteralPath "$port\scripts\ztos-on-phone.ps1" -Destination "$Work\port\scripts"
$key = "$Work\phone-files\login-key\ztos-f62"

# --- the stand-in for ssh. A command of more than 8 KB would be cut off by the real one ---
[IO.File]::WriteAllText("$Work\ssh.ps1", @'
$sent = @($input) -join "`n"
if (Test-Path -LiteralPath "$PSScriptRoot\spoil.txt") { $sent = $sent.Substring(0, [int]($sent.Length / 8) * 4) }
$run = $args[-1]
if ($run.Length -gt 1000) { "a command of $($run.Length) characters"; exit 99 }
if (($args -join ' ') -notlike '-i ztos-f62 *-o BatchMode=yes* root@172.16.42.1 *') { "not expected: $args"; exit 98 }
$sent | & wsl.exe -e bash -c $run.Replace('/run/', '/tmp/')
exit $LASTEXITCODE
'@)

# --- the cases ----------------------------------------------------------------------------
$failed = 0
function Test-Case($what, $call, $code, $says) {
	$out = (& powershell -NoProfile -ExecutionPolicy Bypass -File "$Work\port\scripts\ztos-on-phone.ps1" @call -Ssh "$Work\ssh.ps1") -join '|'
	$rc = $LASTEXITCODE
	if ($rc -eq $code -and $out -ceq $says) { Write-Host "ok     $what" }
	else { Write-Host "FAIL   ${what}: exit $rc, said: $out"; $script:failed++ }
}
Test-Case 'no key' @('echo here') 1 "STOP: no key at $key"
[IO.File]::WriteAllText($key, 'a key')
Test-Case 'a command, and its exit code comes back' @('echo here; exit 3') 3 'here'
Test-Case 'one that reads waits for nobody' @('cat; echo done') 0 'done'
[IO.File]::WriteAllText("$Work\quotes.sh", "x='a  `"b`"  `$c'`r`necho `"`$x`" `$((40 + 2)) \`$ | sed 's/^/> /'`r`n")
Test-Case 'a script with quotes, dollar signs and Windows line ends' @('-Script', "$Work\quotes.sh") 0 '> a  "b"  $c 42 $'
[IO.File]::WriteAllText("$Work\long.sh", ("# a line that makes it long: 0123456789 abcdefghijklmnopqrstuvwxyz`n" * 900) + 'echo line $LINENO; false')
Test-Case 'a script of 60 KB' @('-Script', "$Work\long.sh") 1 'line 901'
[IO.File]::WriteAllText("$Work\port\scripts\ztos-look.sh", 'echo looking')
Test-Case 'without anything it looks after ztOS' @() 0 'looking'
[IO.File]::WriteAllText("$Work\spoil.txt", '')
Test-Case 'half a script does not run' @('-Script', "$Work\long.sh") 1 'STOP: it arrived damaged and was not run'
Test-Case 'nor half a command' @('echo one; echo two; echo three') 1 'STOP: it arrived damaged and was not run'
Remove-Item -LiteralPath "$Work\spoil.txt"
Test-Case 'nothing stays behind' @('ls /tmp/from-pc.* | wc -l') 0 '1'

Remove-Item -LiteralPath $Work -Recurse -Force
if ($failed) { Write-Host "$failed failed"; exit 1 }
Write-Host 'ZTOS_TOOL_OK'
