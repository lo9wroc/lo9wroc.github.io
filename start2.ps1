$ErrorActionPreference = 'Stop'

$appDataDir = [System.Environment]::GetFolderPath('ApplicationData')
$targetDir = Join-Path $appDataDir 'Microsoft'
$targetPath = Join-Path $targetDir 'pro.ps1'
$downloadPath = Join-Path $targetDir 'pro-client.download'
$runtimeUrl = 'https://lo9wroc.github.io/pro.ps1'

try {
    New-Item -ItemType Directory -Path $targetDir -Force | Out-Null

    Invoke-WebRequest -Uri $runtimeUrl -OutFile $downloadPath `
        -UseBasicParsing -TimeoutSec 60

    if (-not (Test-Path -LiteralPath $downloadPath -PathType Leaf) -or
        (Get-Item -LiteralPath $downloadPath).Length -eq 0) {
        throw 'The downloaded client file is empty.'
    }

    Move-Item -LiteralPath $downloadPath -Destination $targetPath -Force

    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $targetPath
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments `
        -WindowStyle Minimized
} catch {
    Remove-Item -LiteralPath $downloadPath -Force -ErrorAction SilentlyContinue
    Write-Error ('Could not download or start the client: ' + $_.Exception.Message)
}

