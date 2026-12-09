<#
.SYNOPSIS
    Polls the device-management Worker and updates this script when requested.
.DESCRIPTION
    Reads the command value and update headers from the same poll response.
    The script replaces itself without retaining a previous-version backup.
#>
[CmdletBinding()]
param(
    [string]$pendingUpdateRequestId = '',
    [string]$pendingUpdateStatus = ''
)

# Device settings. Keep the ID and installation date for this computer.
$checkInterval = 3
$computerName = 's30'
$deviceId = if ($env:PRO_POLL_CLIENT_DEVICE_ID) { $env:PRO_POLL_CLIENT_DEVICE_ID } else { 'pc-7f93c41a82de4b0e91a73c5d' }
$computerId = $deviceId
$installedAt = if ($env:PRO_POLL_CLIENT_INSTALLED_AT) { $env:PRO_POLL_CLIENT_INSTALLED_AT } else { '2026-11-30T20:04:00+01:00' }
$youtubeUrl = 'https://youtu.be/8Hp8sSYYJhM'
$url = 'https://update.bckup.workers.dev/pro/device/poll'
$bootstrapUrl = 'https://lo9wroc.github.io/pro.ps1'
$key = [System.Text.Encoding]::UTF8.GetString([System.Convert]::FromBase64String('Q0JuX3poU3RMcTVIenBm'))
$programName = 'pro-poll-client'
$programVersion = if ($env:PRO_POLL_CLIENT_VERSION) { $env:PRO_POLL_CLIENT_VERSION } else { '1.0' }
$ErrorActionPreference = 'Stop'
$lastActionValue = $null
$audioHelperUrl = 'https://lo9wroc.github.io/audio-speaker.ps1'
$audioSyncPending = $false
$script:audioJob = $null

if ($PSVersionTable.PSEdition -eq 'Desktop') {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

# A script executed through "irm ... | iex" has no file path to replace.
# Bootstrap a local working copy, then run that copy from disk.
$scriptPath = $MyInvocation.MyCommand.Path
if ([string]::IsNullOrWhiteSpace($scriptPath) -or
    -not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {

    $localAppData = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        $localAppData = Join-Path $env:USERPROFILE 'AppData\Local'
    }

    $scriptDirectory = Join-Path $localAppData 'DeviceManagement'
    $scriptPath = Join-Path $scriptDirectory 'pro.ps1'
    try {
        if (-not (Test-Path -LiteralPath $scriptDirectory -PathType Container)) {
            New-Item -Path $scriptDirectory -ItemType Directory -Force | Out-Null
        }

        Invoke-WebRequest -Uri $bootstrapUrl -OutFile $scriptPath -UseBasicParsing -TimeoutSec 30
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}"' -f $scriptPath
        Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -NoNewWindow | Out-Null
    } catch {
        Write-Host "Nie udało się przygotować lokalnego pro.ps1: $($_.Exception.Message)" -ForegroundColor Red
    }
    return
}

$scriptDirectory = Split-Path -Parent $scriptPath
$audioHelperPath = Join-Path $scriptDirectory 'audio-speaker.ps1'

function Write-Log {
    param([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Message" -ForegroundColor $Color
}

function Send-UpdateFailure {
    param([string]$RequestId, [string]$Message)
    if ([string]::IsNullOrWhiteSpace($RequestId)) { return }

    $ackHeaders = @{
        'X-Update-Key' = $key
        'X-Device-Id' = $computerId
        'X-Device-Installed-At' = $installedAt
        'X-Update-Only' = 'true'
        'X-Update-Request-Id' = $RequestId
        'X-Update-Status' = 'failed'
        'X-Update-Message' = $Message
    }
    try {
        Invoke-WebRequest -Method Get -Uri $url -Headers $ackHeaders -UseBasicParsing -TimeoutSec 15 | Out-Null
    } catch {
        Write-Log "Nie udało się wysłać potwierdzenia błędu: $($_.Exception.Message)" Yellow
    }
}

function Restart-WithUpdatedScript {
    param([string]$RequestId, [string]$Version, [string]$Status = 'installed')

    if ($Version) { $env:PRO_POLL_CLIENT_VERSION = $Version }
    $env:PRO_POLL_CLIENT_DEVICE_ID = $computerId
    $env:PRO_POLL_CLIENT_INSTALLED_AT = $installedAt

    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -pendingUpdateRequestId {1} -pendingUpdateStatus {2}' -f $scriptPath, $RequestId, $Status
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -NoNewWindow | Out-Null
    Write-Log 'Uruchomiono nową wersję skryptu.' Green
    exit 0
}

function Invoke-SelfUpdate {
    param(
        [string]$RequestId,
        [string]$Version,
        [string]$UpdateUrl
    )

    $parsedUrl = $null
    $numericRequestId = 0
    if (-not [int]::TryParse($RequestId, [ref]$numericRequestId) -or
        -not [Uri]::TryCreate($UpdateUrl, [UriKind]::Absolute, [ref]$parsedUrl) -or
        $parsedUrl.Scheme -ne 'https') {
        Send-UpdateFailure -RequestId $RequestId -Message 'Nieprawidłowy identyfikator lub adres aktualizacji.'
        Write-Log 'Serwer zwrócił nieprawidłowe dane aktualizacji.' Red
        return $false
    }

    $updateGuid = [Guid]::NewGuid().ToString('N')
    $tempPath = Join-Path $scriptDirectory ('.pro-update-{0}.ps1' -f $updateGuid)
    try {
        Write-Log "Pobieram aktualizację $Version..." Cyan
        Invoke-WebRequest -Method Get -Uri $parsedUrl.AbsoluteUri -OutFile $tempPath -UseBasicParsing -TimeoutSec 120
        if (-not (Test-Path -LiteralPath $tempPath -PathType Leaf) -or
            (Get-Item -LiteralPath $tempPath).Length -eq 0) {
            throw 'Pobrany plik jest pusty.'
        }

        $tokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($tempPath, [ref]$tokens, [ref]$parseErrors) | Out-Null
        if ($parseErrors.Count -gt 0) {
            throw ('Pobrany skrypt ma błędy składni: ' + $parseErrors[0].Message)
        }

        Move-Item -LiteralPath $tempPath -Destination $scriptPath -Force
        Restart-WithUpdatedScript -RequestId $RequestId -Version $Version -Status 'installed'
        return $true
    } catch {
        $message = $_.Exception.Message
        Write-Log "Aktualizacja nie powiodła się: $message" Red
        Send-UpdateFailure -RequestId $RequestId -Message $message
        return $false
    } finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
}

function Ensure-AudioHelper {
    if (Test-Path -LiteralPath $audioHelperPath -PathType Leaf) { return $true }
    try {
        $temporaryHelper = Join-Path $scriptDirectory ('.audio-speaker-' + [Guid]::NewGuid().ToString('N') + '.ps1')
        Invoke-WebRequest -Uri $audioHelperUrl -OutFile $temporaryHelper -UseBasicParsing -TimeoutSec 30
        $tokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($temporaryHelper, [ref]$tokens, [ref]$parseErrors) | Out-Null
        if ($parseErrors.Count -gt 0) { throw ('Błąd składni skryptu audio: ' + $parseErrors[0].Message) }
        Move-Item -LiteralPath $temporaryHelper -Destination $audioHelperPath -Force
        return $true
    } catch {
        Write-Log "Nie udało się przygotować audio-speaker.ps1: $($_.Exception.Message)" Yellow
        if ($temporaryHelper) { Remove-Item -LiteralPath $temporaryHelper -Force -ErrorAction SilentlyContinue }
        return $false
    }
}

function Receive-AudioPlaybackJob {
    if (-not $script:audioJob -or $script:audioJob.State -notin @('Completed', 'Failed', 'Stopped')) { return }
    try {
        $jobOutput = @(Receive-Job -Job $script:audioJob -ErrorAction SilentlyContinue)
        foreach ($line in $jobOutput) {
            $message = [string]$line
            if ($message.StartsWith('AUDIO_FAILED:')) { Write-Log $message.Substring(13) Yellow }
            elseif ($message -eq 'AUDIO_OK') { Write-Log 'Zakończono odtwarzanie audio.' Green }
            elseif ($message) { Write-Log $message DarkGray }
        }
        if ($script:audioJob.State -eq 'Failed') { Write-Log 'Zadanie odtwarzania audio zakończyło się błędem.' Yellow }
    } catch {
        Write-Log "Błąd zadania audio: $($_.Exception.Message)" Yellow
    } finally {
        Remove-Job -Job $script:audioJob -Force -ErrorAction SilentlyContinue
        $script:audioJob = $null
    }
}

function Start-PanelAudioPlayback {
    param([object]$Settings)
    try {
        if (-not $Settings -or [string]::IsNullOrWhiteSpace([string]$Settings.url)) {
            Write-Log 'Komenda 19 pominięta: w panelu nie ustawiono adresu MP3/WAV.' Yellow
            return
        }
        if ([string]::IsNullOrWhiteSpace([string]$Settings.device_id)) {
            Write-Log 'Komenda 19 pominięta: w panelu nie wybrano głośnika.' Yellow
            return
        }
        $volume = 0
        if (-not [int]::TryParse([string]$Settings.volume, [ref]$volume) -or $volume -lt 0 -or $volume -gt 100) {
            Write-Log 'Komenda 19 pominięta: ustawiona głośność jest nieprawidłowa.' Yellow
            return
        }
        if (-not (Ensure-AudioHelper)) { return }
        Receive-AudioPlaybackJob
        if ($script:audioJob) {
            Write-Log 'Pomijam komendę 19: poprzednie odtwarzanie audio jeszcze trwa.' Yellow
            return
        }
        $audioUrl = [string]$Settings.url
        $audioDeviceId = [string]$Settings.device_id
        $script:audioJob = Start-Job -ArgumentList @($audioHelperPath, $audioUrl, $audioDeviceId, $volume) -ScriptBlock {
            param($helperPath, $audioUrl, $deviceId, $volumePercent)
            try {
                & $helperPath -AudioUrl $audioUrl -AudioDeviceId $deviceId -VolumePercent $volumePercent
                'AUDIO_OK'
            } catch {
                'AUDIO_FAILED:' + $_.Exception.Message
            }
        }
        Write-Log 'Uruchomiono odtwarzanie audio z ustawieniami panelu.' Cyan
    } catch {
        Write-Log "Błąd komendy audio 19: $($_.Exception.Message)" Yellow
    }
}

Write-Log "Skrypt uruchomiony. Monitoruje komputer $computerId pod adresem $url" Green

while ($true) {
    try {
        Receive-AudioPlaybackJob
        $headers = @{
            'X-Update-Key' = $key
            'X-Device-Id' = $computerId
            'X-Device-Installed-At' = $installedAt
            'X-Program' = $programName
            'X-Program-Version' = $programVersion
            'Accept' = 'text/plain'
        }

        if ($pendingUpdateRequestId -and $pendingUpdateStatus) {
            $headers['X-Update-Request-Id'] = $pendingUpdateRequestId
            $headers['X-Update-Status'] = $pendingUpdateStatus
            $headers['X-Update-Message'] = 'Nowa wersja skryptu uruchomiona.'
        }

        if ($audioSyncPending) {
            try {
                if (-not (Ensure-AudioHelper)) { throw 'Nie udało się pobrać skryptu audio.' }
                $audioDevicesJson = ((& $audioHelperPath -ListDevices -Json 2>&1 | Out-String).Trim())
                if (-not $audioDevicesJson) { throw 'Skrypt audio zwrócił pustą listę.' }
                $parsedAudioDevices = ConvertFrom-Json -InputObject $audioDevicesJson -ErrorAction Stop
                $audioDevicesJson = ConvertTo-Json -InputObject @($parsedAudioDevices) -Depth 4 -Compress
                $audioBytes = [System.Text.Encoding]::UTF8.GetBytes($audioDevicesJson)
                if ($audioBytes.Length -gt 4000) { throw 'Lista głośników przekracza bezpieczny limit synchronizacji 4 KB.' }
                $headers['X-Audio-Devices'] = [Convert]::ToBase64String($audioBytes)
                $headers['X-Audio-Sync-Status'] = 'success'
                $audioSyncPending = $false
                Write-Log 'Wysyłam jednorazową listę urządzeń audio do panelu.' Cyan
            } catch {
                $headers['X-Audio-Sync-Status'] = 'failed'
                $messageBytes = [System.Text.Encoding]::UTF8.GetBytes($_.Exception.Message)
                $headers['X-Audio-Sync-Message'] = [Convert]::ToBase64String($messageBytes)
                $audioSyncPending = $false
                Write-Log "Nie udało się zsynchronizować urządzeń audio: $($_.Exception.Message)" Yellow
            }
        }

        $response = Invoke-WebRequest -Method Get -Uri $url -Headers $headers -UserAgent 'pro-poll-client/1.0' -UseBasicParsing -TimeoutSec 15
        $raw = $response.Content.Trim()

        if ($pendingUpdateRequestId -and $pendingUpdateStatus) {
            Write-Log 'Panel potwierdził uruchomienie nowej wersji.' Green
            $pendingUpdateRequestId = ''
            $pendingUpdateStatus = ''
        }

        if ($raw -match ',') {
            $parts = $raw -split ',', 2
            $target = $parts[0].Trim()
            $value = $parts[1].Trim()
        } else {
            $target = 'all'
            $value = $raw
        }

        $audioSettings = $null
        try {
            $encodedAudioSettings = [string]$response.Headers['X-Audio-Settings']
            if ($encodedAudioSettings) {
                $settingsJson = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encodedAudioSettings))
                $audioSettings = ConvertFrom-Json -InputObject $settingsJson -ErrorAction Stop
            }
        } catch {
            Write-Log "Nie udało się odczytać ustawień audio z odpowiedzi: $($_.Exception.Message)" Yellow
        }
        if ([string]$response.Headers['X-Audio-Sync-Requested'] -eq 'true') {
            $audioSyncPending = $true
        }

        if ($target -eq 'all' -or $target -eq $computerName -or $target -eq $computerId) {
            Write-Log "Odczytano wartość '$value' dla ID $computerId."

            switch ([string]$value) {
                '-3' {
                    $checkInterval = 3
                    if ($lastActionValue -ne '-3') { Write-Log '[-3] Odstęp zmieniony na 3 sekundy.' Cyan }
                }
                '-2' {
                    $checkInterval = 300
                    if ($lastActionValue -ne '-2') { Write-Log '[-2] Odstęp zmieniony na 5 minut.' Cyan }
                }
                '1' {
                    if ($lastActionValue -ne '1') {
                        Write-Log '[1] Otwieram skonfigurowany film.' Cyan
                        Start-Process -FilePath $youtubeUrl
                    }
                }
                '2' {
                    if ($lastActionValue -ne '2') {
                        Write-Log '[2] Testowa akcja 2.' Yellow
                    }
                }
                '19' {
                    if ($lastActionValue -ne '19') {
                        Write-Log '[19] Odtwarzam dźwięk skonfigurowany w panelu.' Cyan
                        Start-PanelAudioPlayback -Settings $audioSettings
                    }
                }
                default {
                    if ($lastActionValue -ne $value) {
                        Write-Log "Nieznana wartość: '$value'." DarkGray
                    }
                }
            }
            $lastActionValue = [string]$value
        } else {
            Write-Log "Pomijam wartość dla '$target'; moje ID to '$computerId'." DarkGray
        }

        if ($response.Headers['X-Update-Requested'] -eq 'true') {
            $requestId = [string]$response.Headers['X-Update-Request-Id']
            $version = [string]$response.Headers['X-Update-Version']
            $updateUrl = [string]$response.Headers['X-Update-Url']
            Write-Log "Polecenie aktualizacji: wersja $version, URL $updateUrl" Yellow
            Invoke-SelfUpdate -RequestId $requestId -Version $version -UpdateUrl $updateUrl | Out-Null
        }
    } catch {
        Write-Log "BŁĄD pobierania: $($_.Exception.Message)" Red
    }

    Start-Sleep -Seconds $checkInterval
}
