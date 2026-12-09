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
        Write-Host "Nie udalo sie przygotowac lokalnego pro.ps1: $($_.Exception.Message)" -ForegroundColor Red
    }
    return
}

$scriptDirectory = Split-Path -Parent $scriptPath

$coreAudioSource = @'
using System;
using System.Collections.Generic;
using System.Runtime.InteropServices;

namespace AudioSpeakerScript
{
    [ComImport]
    [Guid("BCDE0395-E52F-467C-8E3D-C4579291692E")]
    internal class MMDeviceEnumeratorComObject { }

    [ComImport]
    [Guid("A95664D2-9614-4F35-A746-DE8DB63617E6")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceEnumerator
    {
        [PreserveSig] int EnumAudioEndpoints(int dataFlow, uint stateMask, out IMMDeviceCollection devices);
        [PreserveSig] int GetDefaultAudioEndpoint(int dataFlow, int role, out IMMDevice endpoint);
        [PreserveSig] int GetDevice([MarshalAs(UnmanagedType.LPWStr)] string id, out IMMDevice device);
    }

    [ComImport]
    [Guid("0BD7A1BE-7A1A-44DB-8397-CC5392387B5E")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDeviceCollection
    {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int Item(uint index, out IMMDevice device);
    }

    [ComImport]
    [Guid("D666063F-1587-4E43-81F1-B948E807363F")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IMMDevice
    {
        [PreserveSig] int Activate(ref Guid iid, uint classContext, IntPtr activationParams,
            [MarshalAs(UnmanagedType.IUnknown)] out object instance);
        [PreserveSig] int OpenPropertyStore(uint accessMode, out IPropertyStore properties);
        [PreserveSig] int GetId([MarshalAs(UnmanagedType.LPWStr)] out string id);
        [PreserveSig] int GetState(out uint state);
    }

    [ComImport]
    [Guid("886D8EEB-8CF2-4446-8D02-CDBA1DBDCF99")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPropertyStore
    {
        [PreserveSig] int GetCount(out uint count);
        [PreserveSig] int GetAt(uint index, out PropertyKey key);
        [PreserveSig] int GetValue(ref PropertyKey key, out PropVariant value);
        [PreserveSig] int SetValue(ref PropertyKey key, ref PropVariant value);
        [PreserveSig] int Commit();
    }

    [StructLayout(LayoutKind.Sequential)]
    internal struct PropertyKey
    {
        public Guid FormatId;
        public uint PropertyId;
    }

    [StructLayout(LayoutKind.Explicit, Size = 16)]
    internal struct PropVariant
    {
        [FieldOffset(0)] public ushort VariantType;
        [FieldOffset(8)] public IntPtr PointerValue;
    }

    [ComImport]
    [Guid("5CDF2C82-841E-4546-9722-0CF74078229A")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IAudioEndpointVolume
    {
        [PreserveSig] int RegisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int UnregisterControlChangeNotify(IntPtr notify);
        [PreserveSig] int GetChannelCount(out uint channelCount);
        [PreserveSig] int SetMasterVolumeLevel(float level, ref Guid eventContext);
        [PreserveSig] int SetMasterVolumeLevelScalar(float level, ref Guid eventContext);
        [PreserveSig] int GetMasterVolumeLevel(out float level);
        [PreserveSig] int GetMasterVolumeLevelScalar(out float level);
        [PreserveSig] int SetChannelVolumeLevel(uint channel, float level, ref Guid eventContext);
        [PreserveSig] int SetChannelVolumeLevelScalar(uint channel, float level, ref Guid eventContext);
        [PreserveSig] int GetChannelVolumeLevel(uint channel, out float level);
        [PreserveSig] int GetChannelVolumeLevelScalar(uint channel, out float level);
        [PreserveSig] int SetMute([MarshalAs(UnmanagedType.Bool)] bool mute, ref Guid eventContext);
        [PreserveSig] int GetMute([MarshalAs(UnmanagedType.Bool)] out bool mute);
        [PreserveSig] int GetVolumeStepInfo(out uint step, out uint stepCount);
        [PreserveSig] int VolumeStepUp(ref Guid eventContext);
        [PreserveSig] int VolumeStepDown(ref Guid eventContext);
        [PreserveSig] int QueryHardwareSupport(out uint hardwareSupportMask);
        [PreserveSig] int GetVolumeRange(out float volumeMin, out float volumeMax, out float volumeIncrement);
    }

    [ComImport]
    [Guid("870AF99C-171D-4F9E-AF0D-E63DF40C2BC9")]
    [ClassInterface(ClassInterfaceType.None)]
    internal class PolicyConfigClientComObject { }

    [ComImport]
    [Guid("F8679F50-850A-41CF-9C72-430F290290C8")]
    [InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    internal interface IPolicyConfig
    {
        [PreserveSig] int GetMixFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceId, IntPtr format);
        [PreserveSig] int GetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceId, [MarshalAs(UnmanagedType.Bool)] bool defaultFormat, IntPtr format);
        [PreserveSig] int ResetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceId);
        [PreserveSig] int SetDeviceFormat([MarshalAs(UnmanagedType.LPWStr)] string deviceId, IntPtr endpointFormat, IntPtr mixFormat);
        [PreserveSig] int GetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string deviceId, [MarshalAs(UnmanagedType.Bool)] bool defaultPeriod, IntPtr defaultValue, IntPtr minimumValue);
        [PreserveSig] int SetProcessingPeriod([MarshalAs(UnmanagedType.LPWStr)] string deviceId, IntPtr period);
        [PreserveSig] int GetShareMode([MarshalAs(UnmanagedType.LPWStr)] string deviceId, IntPtr mode);
        [PreserveSig] int SetShareMode([MarshalAs(UnmanagedType.LPWStr)] string deviceId, IntPtr mode);
        [PreserveSig] int GetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string deviceId, [MarshalAs(UnmanagedType.Bool)] bool effectsStore, IntPtr key, IntPtr value);
        [PreserveSig] int SetPropertyValue([MarshalAs(UnmanagedType.LPWStr)] string deviceId, [MarshalAs(UnmanagedType.Bool)] bool effectsStore, IntPtr key, IntPtr value);
        [PreserveSig] int SetDefaultEndpoint([MarshalAs(UnmanagedType.LPWStr)] string deviceId, int role);
        [PreserveSig] int SetEndpointVisibility([MarshalAs(UnmanagedType.LPWStr)] string deviceId, [MarshalAs(UnmanagedType.Bool)] bool visible);
    }

    public sealed class AudioEndpointInfo
    {
        public int Index { get; internal set; }
        public string Id { get; internal set; }
        public string Name { get; internal set; }
    }

    public static class AudioEndpointControl
    {
        private static void Check(int result, string operation)
        {
            if (result < 0) Marshal.ThrowExceptionForHR(result);
        }

        public static AudioEndpointInfo[] GetActiveRenderDevices()
        {
            var result = new List<AudioEndpointInfo>();
            IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
            IMMDeviceCollection collection = null;
            try
            {
                Check(enumerator.EnumAudioEndpoints(0, 1, out collection), "EnumAudioEndpoints");
                uint count;
                Check(collection.GetCount(out count), "GetCount");

                for (uint i = 0; i < count; i++)
                {
                    IMMDevice device = null;
                    IPropertyStore properties = null;
                    try
                    {
                        Check(collection.Item(i, out device), "Item");
                        string id;
                        Check(device.GetId(out id), "GetId");

                        string name = id;
                        try
                        {
                            Check(device.OpenPropertyStore(0, out properties), "OpenPropertyStore");
                            var key = new PropertyKey {
                                FormatId = new Guid("A45C254E-DF1C-4EFD-8020-67D146A850E0"),
                                PropertyId = 14
                            };
                            PropVariant value;
                            Check(properties.GetValue(ref key, out value), "GetValue");
                            try
                            {
                                if (value.VariantType == 31 && value.PointerValue != IntPtr.Zero)
                                {
                                    string friendlyName = Marshal.PtrToStringUni(value.PointerValue);
                                    if (!String.IsNullOrWhiteSpace(friendlyName)) name = friendlyName;
                                }
                            }
                            finally { PropVariantClear(ref value); }
                        }
                        catch { }

                        result.Add(new AudioEndpointInfo { Index = result.Count, Id = id, Name = name });
                    }
                    finally
                    {
                        if (properties != null && Marshal.IsComObject(properties)) Marshal.ReleaseComObject(properties);
                        if (device != null && Marshal.IsComObject(device)) Marshal.ReleaseComObject(device);
                    }
                }
            }
            finally
            {
                if (collection != null && Marshal.IsComObject(collection)) Marshal.ReleaseComObject(collection);
                if (enumerator != null && Marshal.IsComObject(enumerator)) Marshal.ReleaseComObject(enumerator);
            }
            return result.ToArray();
        }

        public static void SetVolume(string deviceId, int percent)
        {
            if (percent < 0 || percent > 100) throw new ArgumentOutOfRangeException("percent");
            IMMDeviceEnumerator enumerator = (IMMDeviceEnumerator)new MMDeviceEnumeratorComObject();
            IMMDevice device = null;
            IAudioEndpointVolume volume = null;
            try
            {
                Check(enumerator.GetDevice(deviceId, out device), "GetDevice");
                Guid iid = new Guid("5CDF2C82-841E-4546-9722-0CF74078229A");
                object instance;
                Check(device.Activate(ref iid, 23, IntPtr.Zero, out instance), "Activate");
                volume = (IAudioEndpointVolume)instance;
                Guid eventContext = Guid.Empty;
                Check(volume.SetMasterVolumeLevelScalar(percent / 100.0f, ref eventContext), "SetMasterVolumeLevelScalar");
            }
            finally
            {
                if (volume != null && Marshal.IsComObject(volume)) Marshal.ReleaseComObject(volume);
                if (device != null && Marshal.IsComObject(device)) Marshal.ReleaseComObject(device);
                if (enumerator != null && Marshal.IsComObject(enumerator)) Marshal.ReleaseComObject(enumerator);
            }
        }

        public static void SetDefaultRenderDevice(string deviceId)
        {
            IPolicyConfig policy = (IPolicyConfig)new PolicyConfigClientComObject();
            try
            {
                // Roles: console, multimedia and communications.
                for (int role = 0; role <= 2; role++)
                    Check(policy.SetDefaultEndpoint(deviceId, role), "SetDefaultEndpoint");
            }
            finally
            {
                if (policy != null && Marshal.IsComObject(policy)) Marshal.ReleaseComObject(policy);
            }
        }

        [DllImport("ole32.dll")]
        private static extern int PropVariantClear(ref PropVariant value);
    }
}
'@

$mediaPlayerSource = @'
using System;
using System.IO;
using System.Runtime.InteropServices;
using System.Threading;
using System.Text;
using System.Windows.Media;
using System.Windows.Threading;

namespace AudioSpeakerScript
{
    public static class WindowsMediaPlayback
    {
        public static void Play(string filePath)
        {
            if (String.IsNullOrWhiteSpace(filePath))
                throw new ArgumentException("Audio file path is empty.", "filePath");

            Exception playbackFailure = null;
            var finished = new ManualResetEvent(false);
            var thread = new Thread(delegate()
            {
                MediaPlayer player = null;
                bool opened = false;
                bool ended = false;
                try
                {
                    player = new MediaPlayer();
                    player.MediaOpened += delegate(object sender, EventArgs args) { opened = true; };
                    player.MediaEnded += delegate(object sender, EventArgs args) { ended = true; };
                    player.MediaFailed += delegate(object sender, ExceptionEventArgs args)
                    {
                        playbackFailure = args.ErrorException ?? new InvalidOperationException("Windows media playback failed.");
                        ended = true;
                    };

                    Dispatcher dispatcher = Dispatcher.CurrentDispatcher;
                    player.Open(new Uri(Path.GetFullPath(filePath), UriKind.Absolute));
                    DateTime openDeadline = DateTime.UtcNow.AddSeconds(30);
                    while (!opened && playbackFailure == null && DateTime.UtcNow < openDeadline)
                    {
                        dispatcher.Invoke(DispatcherPriority.Background, new Action(delegate { }));
                        Thread.Sleep(10);
                    }
                    if (playbackFailure != null) throw playbackFailure;
                    if (!opened) throw new TimeoutException("Timed out while opening the audio file.");

                    player.Volume = 1.0;
                    player.Play();
                    DateTime playDeadline = DateTime.UtcNow.AddHours(4);
                    while (!ended && playbackFailure == null && DateTime.UtcNow < playDeadline)
                    {
                        dispatcher.Invoke(DispatcherPriority.Background, new Action(delegate { }));
                        Thread.Sleep(20);
                    }
                    if (playbackFailure != null) throw playbackFailure;
                    if (!ended) throw new TimeoutException("Audio playback exceeded four hours.");
                }
                catch (Exception error)
                {
                    playbackFailure = error;
                }
                finally
                {
                    if (player != null)
                    {
                        try { player.Stop(); player.Close(); } catch { }
                    }
                    finished.Set();
                }
            });

            thread.IsBackground = true;
            thread.SetApartmentState(ApartmentState.STA);
            thread.Start();
            if (!finished.WaitOne(TimeSpan.FromHours(4)))
                throw new TimeoutException("Audio playback thread did not finish.");
            if (playbackFailure != null)
                throw new InvalidOperationException(playbackFailure.Message, playbackFailure);
        }
    }
}
'@
function Get-PanelAudioDevicesJson {
    try {
        if (-not ('AudioSpeakerScript.AudioEndpointControl' -as [type])) {
            Add-Type -TypeDefinition $coreAudioSource -Language CSharp
        }
        $devices = [AudioSpeakerScript.AudioEndpointControl]::GetActiveRenderDevices()
        $deviceList = @($devices | ForEach-Object {
            [ordered]@{
                id = [string]$_.Id
                name = [string]$_.Name
            }
        })
        return (ConvertTo-Json -InputObject $deviceList -Depth 4 -Compress)
    } catch {
        throw "Could not enumerate audio devices: $($_.Exception.Message)"
    }
}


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
        Write-Log "Nie udalo sie wyslac potwierdzenia bledu: $($_.Exception.Message)" Yellow
    }
}

function Restart-WithUpdatedScript {
    param([string]$RequestId, [string]$Version, [string]$Status = 'installed')

    if ($Version) { $env:PRO_POLL_CLIENT_VERSION = $Version }
    $env:PRO_POLL_CLIENT_DEVICE_ID = $computerId
    $env:PRO_POLL_CLIENT_INSTALLED_AT = $installedAt

    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -pendingUpdateRequestId {1} -pendingUpdateStatus {2}' -f $scriptPath, $RequestId, $Status
    Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -NoNewWindow | Out-Null
    Write-Log 'Uruchomiono nowa wersje skryptu.' Green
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
        Send-UpdateFailure -RequestId $RequestId -Message 'Nieprawidlowy identyfikator lub adres aktualizacji.'
        Write-Log 'Serwer zwrocil nieprawidlowe dane aktualizacji.' Red
        return $false
    }

    $updateGuid = [Guid]::NewGuid().ToString('N')
    $tempPath = Join-Path $scriptDirectory ('.pro-update-{0}.ps1' -f $updateGuid)
    try {
        Write-Log "Pobieram aktualizacje $Version..." Cyan
        Invoke-WebRequest -Method Get -Uri $parsedUrl.AbsoluteUri -OutFile $tempPath -UseBasicParsing -TimeoutSec 120
        if (-not (Test-Path -LiteralPath $tempPath -PathType Leaf) -or
            (Get-Item -LiteralPath $tempPath).Length -eq 0) {
            throw 'Pobrany plik jest pusty.'
        }

        $tokens = $null
        $parseErrors = $null
        [System.Management.Automation.Language.Parser]::ParseFile($tempPath, [ref]$tokens, [ref]$parseErrors) | Out-Null
        if ($parseErrors.Count -gt 0) {
            throw ('Pobrany skrypt ma bledy skladni: ' + $parseErrors[0].Message)
        }

        Move-Item -LiteralPath $tempPath -Destination $scriptPath -Force
        Restart-WithUpdatedScript -RequestId $RequestId -Version $Version -Status 'installed'
        return $true
    } catch {
        $message = $_.Exception.Message
        Write-Log "Aktualizacja nie powiodla sie: $message" Red
        Send-UpdateFailure -RequestId $RequestId -Message $message
        return $false
    } finally {
        Remove-Item -LiteralPath $tempPath -Force -ErrorAction SilentlyContinue
    }
}

function Receive-AudioPlaybackJob {
    if (-not $script:audioJob -or $script:audioJob.State -notin @('Completed', 'Failed', 'Stopped')) { return }
    try {
        $jobOutput = @(Receive-Job -Job $script:audioJob -ErrorAction SilentlyContinue 2>&1)
        foreach ($line in $jobOutput) {
            if ($line -is [System.Management.Automation.ErrorRecord]) {
                Write-Log "Audio job failed: $($line.Exception.Message)" Yellow
                continue
            }
            $message = [string]$line
            if ($message.StartsWith('AUDIO_FAILED:')) { Write-Log $message.Substring(13) Yellow }
            elseif ($message -eq 'AUDIO_OK') { Write-Log 'Zakonczono odtwarzanie audio.' Green }
            elseif ($message) { Write-Log $message DarkGray }
        }
        if ($script:audioJob.State -eq 'Failed') { Write-Log 'Zadanie odtwarzania audio zakonczylo sie bledem.' Yellow }
    } catch {
        Write-Log "Blad zadania audio: $($_.Exception.Message)" Yellow
    } finally {
        Remove-Job -Job $script:audioJob -Force -ErrorAction SilentlyContinue
        $script:audioJob = $null
    }
}

function Start-PanelAudioPlayback {
    param([object]$Settings)
    try {
        if (-not $Settings -or [string]::IsNullOrWhiteSpace([string]$Settings.url)) {
            Write-Log 'Komenda 19 pominieta: w panelu nie ustawiono adresu MP3/WAV.' Yellow
            return
        }
        if ([string]::IsNullOrWhiteSpace([string]$Settings.device_id)) {
            Write-Log 'Komenda 19 pominieta: w panelu nie wybrano glosnika.' Yellow
            return
        }
        $volume = 0
        if (-not [int]::TryParse([string]$Settings.volume, [ref]$volume) -or $volume -lt 0 -or $volume -gt 100) {
            Write-Log 'Komenda 19 pominieta: ustawiona glosnosc jest nieprawidlowa.' Yellow
            return
        }
        Receive-AudioPlaybackJob
        if ($script:audioJob) {
            Write-Log 'Pomijam komende 19: poprzednie odtwarzanie audio jeszcze trwa.' Yellow
            return
        }
        $audioUrl = [string]$Settings.url
        $audioDeviceId = [string]$Settings.device_id
        $script:audioJob = Start-Job -ArgumentList @($coreAudioSource, $mediaPlayerSource, $audioUrl, $audioDeviceId, $volume) -ScriptBlock {
            param($endpointSource, $playerSource, $audioUrl, $deviceId, $volumePercent)
            $ErrorActionPreference = 'Stop'
            $temporaryAudioPath = $null
            try {
                if ($PSVersionTable.PSEdition -eq 'Desktop') {
                    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
                }
                if (-not ('AudioSpeakerScript.AudioEndpointControl' -as [type])) {
                    Add-Type -TypeDefinition $endpointSource -Language CSharp
                }
                if (-not ('AudioSpeakerScript.WindowsMediaPlayback' -as [type])) {
                    Add-Type -AssemblyName PresentationCore, WindowsBase
                    $mediaReferences = @(
                        [System.Windows.Media.MediaPlayer].Assembly.Location,
                        [System.Windows.Threading.Dispatcher].Assembly.Location
                    )
                    Add-Type -TypeDefinition $playerSource -Language CSharp -ReferencedAssemblies $mediaReferences
                }
                $selectedDevice = [AudioSpeakerScript.AudioEndpointControl]::GetActiveRenderDevices() |
                    Where-Object { $_.Id -eq $deviceId } | Select-Object -First 1
                if (-not $selectedDevice) { throw 'The selected audio output is unavailable.' }
                $parsedAudioUrl = $null
                if (-not [Uri]::TryCreate($audioUrl, [UriKind]::Absolute, [ref]$parsedAudioUrl) -or
                    $parsedAudioUrl.Scheme -notin @('http', 'https')) {
                    throw 'The audio URL is invalid.'
                }
                $extension = [IO.Path]::GetExtension($parsedAudioUrl.AbsolutePath).ToLowerInvariant()
                if ($extension -notin @('.mp3', '.wav')) { throw 'The URL must point directly to an MP3 or WAV file.' }
                if ($volumePercent -lt 0 -or $volumePercent -gt 100) { throw 'The volume must be between 0 and 100.' }
                $temporaryAudioPath = Join-Path $env:TEMP ('audio-' + [Guid]::NewGuid().ToString('N') + $extension)
                Invoke-WebRequest -Uri $parsedAudioUrl.AbsoluteUri -OutFile $temporaryAudioPath -UseBasicParsing -TimeoutSec 90
                if (-not (Test-Path -LiteralPath $temporaryAudioPath -PathType Leaf) -or
                    (Get-Item -LiteralPath $temporaryAudioPath).Length -eq 0) {
                    throw 'The downloaded audio file is empty.'
                }
                [AudioSpeakerScript.AudioEndpointControl]::SetDefaultRenderDevice($selectedDevice.Id)
                [AudioSpeakerScript.AudioEndpointControl]::SetVolume($selectedDevice.Id, $volumePercent)
                [AudioSpeakerScript.WindowsMediaPlayback]::Play($temporaryAudioPath)
                'AUDIO_OK'
            } catch {
                'AUDIO_FAILED:' + $_.Exception.Message
            } finally {
                if ($temporaryAudioPath -and (Test-Path -LiteralPath $temporaryAudioPath -PathType Leaf)) {
                    Remove-Item -LiteralPath $temporaryAudioPath -Force -ErrorAction SilentlyContinue
                }
            }
        }
        Write-Log 'Uruchomiono odtwarzanie audio z ustawieniami panelu.' Cyan
    } catch {
        Write-Log "Blad komendy audio 19: $($_.Exception.Message)" Yellow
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
                $audioDevicesJson = Get-PanelAudioDevicesJson
                if (-not $audioDevicesJson) { throw 'Audio device scan returned no data.' }
                $parsedAudioDevices = ConvertFrom-Json -InputObject $audioDevicesJson -ErrorAction Stop
                $audioDevicesJson = ConvertTo-Json -InputObject @($parsedAudioDevices) -Depth 4 -Compress
                $audioBytes = [System.Text.Encoding]::UTF8.GetBytes($audioDevicesJson)
                if ($audioBytes.Length -gt 4000) { throw 'Lista glosnikow przekracza bezpieczny limit synchronizacji 4 KB.' }
                $headers['X-Audio-Devices'] = [Convert]::ToBase64String($audioBytes)
                $headers['X-Audio-Sync-Status'] = 'success'
                $audioSyncPending = $false
                Write-Log 'Wysylam jednorazowa liste urzadzen audio do panelu.' Cyan
            } catch {
                $headers['X-Audio-Sync-Status'] = 'failed'
                $messageBytes = [System.Text.Encoding]::UTF8.GetBytes($_.Exception.Message)
                $headers['X-Audio-Sync-Message'] = [Convert]::ToBase64String($messageBytes)
                $audioSyncPending = $false
                Write-Log "Nie udalo sie zsynchronizowac urzadzen audio: $($_.Exception.Message)" Yellow
            }
        }

        $response = Invoke-WebRequest -Method Get -Uri $url -Headers $headers -UserAgent 'pro-poll-client/1.0' -UseBasicParsing -TimeoutSec 15
        $raw = $response.Content.Trim()

        if ($pendingUpdateRequestId -and $pendingUpdateStatus) {
            Write-Log 'Panel potwierdzil uruchomienie nowej wersji.' Green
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
            Write-Log "Nie udalo sie odczytac ustawien audio z odpowiedzi: $($_.Exception.Message)" Yellow
        }
        if ([string]$response.Headers['X-Audio-Sync-Requested'] -eq 'true') {
            $audioSyncPending = $true
        }

        if ($target -eq 'all' -or $target -eq $computerName -or $target -eq $computerId) {
            Write-Log "Odczytano wartosc '$value' dla ID $computerId."

            switch ([string]$value) {
                '-3' {
                    $checkInterval = 3
                    if ($lastActionValue -ne '-3') { Write-Log '[-3] Odstep zmieniony na 3 sekundy.' Cyan }
                }
                '-2' {
                    $checkInterval = 300
                    if ($lastActionValue -ne '-2') { Write-Log '[-2] Odstep zmieniony na 5 minut.' Cyan }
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
                        Write-Log '[19] Odtwarzam dzwiek skonfigurowany w panelu.' Cyan
                        Start-PanelAudioPlayback -Settings $audioSettings
                    }
                }
                default {
                    if ($lastActionValue -ne $value) {
                        Write-Log "Nieznana wartosc: '$value'." DarkGray
                    }
                }
            }
            $lastActionValue = [string]$value
        } else {
            Write-Log "Pomijam wartosc dla '$target'; moje ID to '$computerId'." DarkGray
        }

        if ($response.Headers['X-Update-Requested'] -eq 'true') {
            $requestId = [string]$response.Headers['X-Update-Request-Id']
            $version = [string]$response.Headers['X-Update-Version']
            $updateUrl = [string]$response.Headers['X-Update-Url']
            Write-Log "Polecenie aktualizacji: wersja $version, URL $updateUrl" Yellow
            Invoke-SelfUpdate -RequestId $requestId -Version $version -UpdateUrl $updateUrl | Out-Null
        }
    } catch {
        Write-Log "BLAD pobierania: $($_.Exception.Message)" Red
    }

    Start-Sleep -Seconds $checkInterval
}
