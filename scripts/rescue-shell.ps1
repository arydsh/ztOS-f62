<#
Run commands in the F62's rescue shell over USB and print what they say.

  rescue-shell.ps1 "uname -a; dmesg | tail"
  rescue-shell.ps1 -Script commands.sh

The phone has to be running the test image: it is then 172.16.42.1 on the USB
network, with a telnet shell on port 23. The PC gets its address from the phone.
Use -Script for anything long, or with quotes or tabs in it: PowerShell spoils the
first on the way, and the phone's shell takes a tab as a wish to complete a word. A
script goes past both, into /run/cmd.sh, and runs only if it arrived unchanged.
#>
param(
	[Parameter(Position = 0)][string]$Command,
	[string]$Script,
	[int]$Seconds = 30,
	[string]$Phone = '172.16.42.1',
	[int]$Port = 23
)
$ErrorActionPreference = 'Stop'
if ($Script) {
	$text = [IO.File]::ReadAllText((Resolve-Path -LiteralPath $Script).ProviderPath) -replace "`r", ''
	$send = [Text.Encoding]::UTF8.GetBytes($text)
	$sha = [BitConverter]::ToString([Security.Cryptography.SHA256]::Create().ComputeHash($send)).Replace('-', '').ToLower()
}
if (-not $Command -and -not $send) { Write-Host 'STOP: give a command, or -Script and a file'; exit 1 }
$c = New-Object Net.Sockets.TcpClient
if (-not $c.ConnectAsync($Phone, $Port).Wait(5000)) { Write-Host "STOP: no answer from $Phone"; exit 1 }
$s = $c.GetStream()
$end = 'END' + (Get-Random)
# the markers are split here so that the echoed command line cannot look like them
$say = "echo $($end.Substring(0, 3))''$($end.Substring(3))"
$line = "stty -echo; PS1=; echo START; $Command`n${say}:`$?`n"
if ($send) {	# all in one line: whatever follows it is the script
	$line = "stty -echo raw; ${say}-READY; dd bs=1 count=$($send.Length) of=/run/cmd.sh 2>/dev/null; stty sane -echo; PS1=; echo START; " +
		"case `$(sha256sum < /run/cmd.sh) in $sha*) sh /run/cmd.sh ;; *) echo 'STOP: the script arrived damaged; not run'; false ;; esac; ${say}:`$?`n"
}
$b = [Text.Encoding]::UTF8.GetBytes($line)
$s.Write($b, 0, $b.Length)
$buf = New-Object byte[] 65536
$all = New-Object IO.MemoryStream
$stop = (Get-Date).AddSeconds($Seconds)
$done = $false
while (-not $done -and (Get-Date) -lt $stop) {
	if (-not $s.DataAvailable) { Start-Sleep -Milliseconds 30; continue }
	$n = $s.Read($buf, 0, $buf.Length)
	if ($n -le 0) { break }
	$all.Write($buf, 0, $n)
	$text = [Text.Encoding]::UTF8.GetString($all.ToArray())
	if ($send -and $text.Contains("$end-READY")) {
		$s.Write($send, 0, $send.Length)
		$send = $null
	}
	$done = $text -match "$end`:(\d+)"
}
$c.Close()
$rc = if ($done) { [int]$Matches[1] } else { 1 }
$text = $text -replace "`r", ''
$at = $text.LastIndexOf("START`n")
if ($at -ge 0) { $text = $text.Substring($at + 6) }
$text = $text -replace "(?s)$end`:.*", ''
Write-Output $text.TrimEnd()
if (-not $done) { Write-Host "STOP: no end after $Seconds s" }
exit $rc
