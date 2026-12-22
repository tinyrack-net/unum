# Run from Windows PowerShell with -ServerDirectory <trusted packaged server directory>.
[CmdletBinding()]
param([Parameter(Mandatory)][string]$ServerDirectory)
$ErrorActionPreference = 'Stop'

$browser = Join-Path (Get-Item -LiteralPath $ServerDirectory).FullName 'browser'
$bootstrap = Join-Path $browser 'bootstrap.exe'
foreach ($file in @($bootstrap, (Join-Path $browser 'unum_browser.dll'))) {
    if (!(Test-Path -LiteralPath $file -PathType Leaf)) { throw "Missing $file" }
}

# Never resolve Chrome via PATH, a user-supplied CDP URL or a running session.
$chrome = $null
foreach ($root in @($env:ProgramW6432, ${env:ProgramFiles(x86)}, $env:LOCALAPPDATA)) {
    if (!$root) { continue }
    $exe = Join-Path $root 'Google\Chrome\Application\chrome.exe'
    if (!(Test-Path -LiteralPath $exe -PathType Leaf)) { continue }
    $sig = Get-AuthenticodeSignature -LiteralPath $exe
    if ($sig.Status -eq 'Valid' -and $sig.SignerCertificate.Subject -match '^CN=Google LLC,' -and
        (Get-Item -LiteralPath $exe).VersionInfo.ProductName -eq 'Google Chrome') {
        $chrome = $exe
        break
    }
}
if (!$chrome) { throw 'A signed Google Chrome installation is required.' }

$oldHostPath = $env:UNUM_TEST_BROWSER_HOST
$oldCdp = $env:TEST_CDP
$process = $null
$socket = [Net.WebSockets.ClientWebSocket]::new()
$socket.Options.Proxy = $null
$profileDir = $null
Push-Location "$PSScriptRoot\..\.."
try {
    $profileDir = New-Item -ItemType Directory -Path "target\chrome-$([guid]::NewGuid())"
    $acl = Get-Acl -LiteralPath $profileDir.FullName
    $acl.SetAccessRuleProtection($true, $false)
    $acl.AddAccessRule([Security.AccessControl.FileSystemAccessRule]::new(
        [Security.Principal.WindowsIdentity]::GetCurrent().User, 'FullControl',
        'ContainerInherit, ObjectInherit', 'None', 'Allow'))
    Set-Acl -LiteralPath $profileDir.FullName -AclObject $acl

    $process = Start-Process -FilePath $chrome -PassThru -ArgumentList @(
        '--headless=new', '--no-first-run', '--no-default-browser-check',
        '--disable-background-networking', '--disable-sync', '--disable-extensions',
        '--no-proxy-server', '--remote-debugging-address=127.0.0.1', '--remote-debugging-port=0',
        "--user-data-dir=`"$($profileDir.FullName)`"", 'about:blank'
    )
    $portFile = Join-Path $profileDir.FullName 'DevToolsActivePort'
    $timer = [Diagnostics.Stopwatch]::StartNew()
    do {
        if ($process.HasExited) { throw 'Test Chrome exited during startup.' }
        if ($timer.Elapsed.TotalSeconds -gt 30) { throw 'Test Chrome did not publish its endpoint.' }
        Start-Sleep -Milliseconds 100
        $lines = @(Get-Content -LiteralPath $portFile -ErrorAction SilentlyContinue)
    } until ($lines.Count -eq 2 -and $lines[0] -match '^\d{1,5}$' -and
             $lines[1] -match '^/devtools/browser/[0-9a-f-]{36}$')

    $listener = Get-NetTCPConnection -State Listen -LocalPort $lines[0] -LocalAddress '127.0.0.1'
    if ($process.HasExited -or $listener.OwningProcess -ne $process.Id) { throw 'Unexpected CDP listener.' }

    # Keep this connection for shutdown; never rediscover a potentially reused port.
    $endpoint = "127.0.0.1:$($lines[0])"
    $timeout = [Threading.CancellationTokenSource]::new(5000)
    try {
        $socket.ConnectAsync([uri]"ws://$endpoint$($lines[1])", $timeout.Token).GetAwaiter().GetResult() | Out-Null
    } finally { $timeout.Dispose() }
    $env:UNUM_TEST_BROWSER_HOST = $bootstrap
    $env:TEST_CDP = "http://$endpoint"
    cargo test --locked -p browser-hub --test backend_switch -- --ignored --test-threads=1
    $switchResult = $LASTEXITCODE
    cargo test --locked -p browser-hub --lib packaged_host -- --ignored --test-threads=1
    if ($switchResult -or $LASTEXITCODE) { throw "backend_switch: $switchResult; packaged_host: $LASTEXITCODE" }
} finally {
    $env:UNUM_TEST_BROWSER_HOST = $oldHostPath
    $env:TEST_CDP = $oldCdp
    Pop-Location
    if ($process -and !$process.HasExited -and $socket.State -eq 'Open') {
        $timeout = [Threading.CancellationTokenSource]::new(5000)
        try {
            $close = [Text.Encoding]::UTF8.GetBytes('{"id":1,"method":"Browser.close"}')
            $socket.SendAsync([ArraySegment[byte]]::new($close), 'Text', $true, $timeout.Token).GetAwaiter().GetResult() | Out-Null
        } catch { Write-Warning "Chrome shutdown: $_" }
        finally { $timeout.Dispose() }
    }
    $socket.Dispose()
    if ($process -and !$process.WaitForExit(10000)) {
        Write-Warning "Chrome PID $($process.Id) still running; retained $($profileDir.FullName)"
    } elseif ($profileDir) {
        Remove-Item -LiteralPath $profileDir.FullName -Recurse -Force
    }
    if ($process) { $process.Dispose() }
}
