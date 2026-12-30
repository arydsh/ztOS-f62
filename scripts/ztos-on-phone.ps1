<#
Log in to ztOS on the Galaxy F62 over the USB cable, as root.

  ztos-on-phone.ps1                       is everything all right there? (ztos-look.sh)
  ztos-on-phone.ps1 "journalctl -b | tail"
  ztos-on-phone.ps1 -Script file.sh

It uses the key ztOS was built with (ZTOS_KEY in build-system-f62.sh), which is in
phone-files\login-key: whoever has that file can do anything on the phone. The phone's own
key is remembered there at the first login; after a new installation delete known_hosts.
#>
param(
	[Parameter(Position = 0)][string]$Command,
	[string]$Script,
	[string]$Phone = '172.16.42.1',
	[string]$Ssh = 'ssh.exe'
)
$ErrorActionPreference = 'Stop'
$folder = Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) 'phone-files\login-key'
$key = Join-Path $folder 'ztos-f62'
if (-not (Test-Path -LiteralPath $key)) { Write-Host "STOP: no key at $key"; exit 1 }
if (-not $Command -and -not $Script) { $Script = Join-Path $PSScriptRoot 'ztos-look.sh' }
$text = if ($Script) { [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Script).ProviderPath) } else { $Command }
# It goes as base64, so that nothing on the way has quotes or line ends to spoil, and through the pipe:
# ssh.exe cuts a command off after 8 KB without a word. The phone runs it only if all of it arrived.
$bytes = [Text.Encoding]::UTF8.GetBytes(($text -replace "`r", ''))
$sum = ([Security.Cryptography.SHA256]::Create().ComputeHash($bytes) | ForEach-Object { $_.ToString('x2') }) -join ''
$run = 'f=$(mktemp /run/from-pc.XXXXXX) && base64 -di > $f; if [ $(sha256sum < $f | cut -c1-64) = ' + $sum +
	' ]; then bash $f < /dev/null; else echo STOP: it arrived damaged and was not run; false; fi; r=$?; rm -f $f; exit $r'
$ErrorActionPreference = 'Continue'
Push-Location -LiteralPath $folder	# file names without a path: ssh would cut one at a space
try {
	[Convert]::ToBase64String($bytes) | & $Ssh -i ztos-f62 -o IdentitiesOnly=yes -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR `
		-o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=known_hosts `
		"root@$Phone" $run
} finally { Pop-Location }
exit $LASTEXITCODE
