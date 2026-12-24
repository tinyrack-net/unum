# Compatibility entry point. Only the runner may allocate the isolated stack.
$ErrorActionPreference = 'Stop'
if ($args.Count -ne 0) { throw 'Use python scripts/verify.py test android; external server arguments are not supported.' }
& python (Join-Path $PSScriptRoot 'verify.py') test android
exit $LASTEXITCODE
