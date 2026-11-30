param(
    [int]$Seconds = 6,
    [int]$MaxSeconds = 60,
    [string]$StopFile = '',
    [string]$OutFile = '',
    [switch]$SkipStt
)
$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$ROOT = Split-Path -Parent $PSScriptRoot
if (-not $OutFile) { $OutFile = Join-Path $ROOT 'tmp\mic-test.wav' }
New-Item -ItemType Directory -Force -Path (Split-Path $OutFile) | Out-Null

Add-Type -TypeDefinition @'
using System;
using System.Runtime.InteropServices;
using System.Threading;

public static class MicRecorder
{
    [StructLayout(LayoutKind.Sequential)]
    public struct WAVEFORMATEX
    {
        public ushort wFormatTag;
        public ushort nChannels;
        public uint nSamplesPerSec;
        public uint nAvgBytesPerSec;
        public ushort nBlockAlign;
        public ushort wBitsPerSample;
        public ushort cbSize;
    }

    [StructLayout(LayoutKind.Sequential)]
    public struct WAVEHDR
    {
        public IntPtr lpData;
        public uint dwBufferLength;
        public uint dwBytesRecorded;
        public IntPtr dwUser;
        public uint dwFlags;
        public uint dwLoops;
        public IntPtr lpNext;
        public IntPtr reserved;
    }

    [DllImport("winmm.dll")] static extern int waveInGetNumDevs();
    [DllImport("winmm.dll")] static extern int waveInOpen(out IntPtr hwi, uint uDeviceID, ref WAVEFORMATEX lpFormat, IntPtr dwCallback, IntPtr dwInstance, uint dwFlags);
    [DllImport("winmm.dll")] static extern int waveInPrepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);
    [DllImport("winmm.dll")] static extern int waveInUnprepareHeader(IntPtr hwi, IntPtr pwh, uint cbwh);
    [DllImport("winmm.dll")] static extern int waveInAddBuffer(IntPtr hwi, IntPtr pwh, uint cbwh);
    [DllImport("winmm.dll")] static extern int waveInStart(IntPtr hwi);
    [DllImport("winmm.dll")] static extern int waveInStop(IntPtr hwi);
    [DllImport("winmm.dll")] static extern int waveInReset(IntPtr hwi);
    [DllImport("winmm.dll")] static extern int waveInClose(IntPtr hwi);

    public static int DeviceCount()
    {
        return waveInGetNumDevs();
    }

    public static byte[] Record(uint deviceId, int sampleRate, int seconds)
    {
        var fmt = new WAVEFORMATEX();
        fmt.wFormatTag = 1;
        fmt.nChannels = 1;
        fmt.nSamplesPerSec = (uint)sampleRate;
        fmt.wBitsPerSample = 16;
        fmt.nBlockAlign = 2;
        fmt.nAvgBytesPerSec = (uint)(sampleRate * 2);
        fmt.cbSize = 0;

        IntPtr hwi;
        int rc = waveInOpen(out hwi, deviceId, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
        if (rc != 0) throw new Exception("waveInOpen failed: " + rc);

        int total = sampleRate * seconds * 2;
        IntPtr buf = Marshal.AllocHGlobal(total);
        var hdr = new WAVEHDR();
        hdr.lpData = buf;
        hdr.dwBufferLength = (uint)total;
        hdr.dwBytesRecorded = 0;

        int sz = Marshal.SizeOf(typeof(WAVEHDR));
        IntPtr hdrPtr = Marshal.AllocHGlobal(sz);
        Marshal.StructureToPtr(hdr, hdrPtr, false);

        waveInPrepareHeader(hwi, hdrPtr, (uint)sz);
        waveInAddBuffer(hwi, hdrPtr, (uint)sz);
        waveInStart(hwi);

        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < seconds * 1000 + 3000)
        {
            var h = (WAVEHDR)Marshal.PtrToStructure(hdrPtr, typeof(WAVEHDR));
            if (h.dwBytesRecorded >= (uint)total) break;
            Thread.Sleep(50);
        }

        waveInStop(hwi);
        waveInReset(hwi);
        waveInUnprepareHeader(hwi, hdrPtr, (uint)sz);

        var final = (WAVEHDR)Marshal.PtrToStructure(hdrPtr, typeof(WAVEHDR));
        int recorded = (int)final.dwBytesRecorded;
        byte[] data = new byte[recorded];
        if (recorded > 0) Marshal.Copy(buf, data, 0, recorded);

        waveInClose(hwi);
        Marshal.FreeHGlobal(hdrPtr);
        Marshal.FreeHGlobal(buf);
        return data;
    }

    public static byte[] RecordUntil(uint deviceId, int sampleRate, int maxSeconds, string stopFile)
    {
        var fmt = new WAVEFORMATEX();
        fmt.wFormatTag = 1;
        fmt.nChannels = 1;
        fmt.nSamplesPerSec = (uint)sampleRate;
        fmt.wBitsPerSample = 16;
        fmt.nBlockAlign = 2;
        fmt.nAvgBytesPerSec = (uint)(sampleRate * 2);
        fmt.cbSize = 0;

        IntPtr hwi;
        int rc = waveInOpen(out hwi, deviceId, ref fmt, IntPtr.Zero, IntPtr.Zero, 0);
        if (rc != 0) throw new Exception("waveInOpen failed: " + rc);

        int total = sampleRate * maxSeconds * 2;
        IntPtr buf = Marshal.AllocHGlobal(total);
        var hdr = new WAVEHDR();
        hdr.lpData = buf;
        hdr.dwBufferLength = (uint)total;
        hdr.dwBytesRecorded = 0;

        int sz = Marshal.SizeOf(typeof(WAVEHDR));
        IntPtr hdrPtr = Marshal.AllocHGlobal(sz);
        Marshal.StructureToPtr(hdr, hdrPtr, false);

        waveInPrepareHeader(hwi, hdrPtr, (uint)sz);
        waveInAddBuffer(hwi, hdrPtr, (uint)sz);
        waveInStart(hwi);

        var sw = System.Diagnostics.Stopwatch.StartNew();
        while (sw.ElapsedMilliseconds < maxSeconds * 1000)
        {
            if (!string.IsNullOrEmpty(stopFile) && System.IO.File.Exists(stopFile)) break;
            var h = (WAVEHDR)Marshal.PtrToStructure(hdrPtr, typeof(WAVEHDR));
            if (h.dwBytesRecorded >= (uint)total) break;
            Thread.Sleep(100);
        }

        waveInStop(hwi);
        waveInReset(hwi);
        waveInUnprepareHeader(hwi, hdrPtr, (uint)sz);

        var final = (WAVEHDR)Marshal.PtrToStructure(hdrPtr, typeof(WAVEHDR));
        int recorded = (int)final.dwBytesRecorded;
        byte[] data = new byte[recorded];
        if (recorded > 0) Marshal.Copy(buf, data, 0, recorded);

        waveInClose(hwi);
        Marshal.FreeHGlobal(hdrPtr);
        Marshal.FreeHGlobal(buf);
        return data;
    }
}
'@

function Write-Wav([string]$path, [byte[]]$data, [int]$sampleRate) {
    $fs = [IO.File]::Create($path)
    $bw = New-Object IO.BinaryWriter($fs)
    try {
        $bw.Write([Text.Encoding]::ASCII.GetBytes('RIFF'))
        $bw.Write([int](36 + $data.Length))
        $bw.Write([Text.Encoding]::ASCII.GetBytes('WAVE'))
        $bw.Write([Text.Encoding]::ASCII.GetBytes('fmt '))
        $bw.Write([int]16)
        $bw.Write([int16]1)
        $bw.Write([int16]1)
        $bw.Write([int]$sampleRate)
        $bw.Write([int]($sampleRate * 2))
        $bw.Write([int16]2)
        $bw.Write([int16]16)
        $bw.Write([Text.Encoding]::ASCII.GetBytes('data'))
        $bw.Write([int]$data.Length)
        $bw.Write($data)
    }
    finally { $bw.Close() }
}

$devCount = [MicRecorder]::DeviceCount()
Write-Host ("系统录音设备数：{0}" -f $devCount)

if ($StopFile) {
    # 交互模式：持续录音，直到停止文件出现或达到 MaxSeconds
    $StopFile = [IO.Path]::GetFullPath((Join-Path (Get-Location) $StopFile))
    if (Test-Path $StopFile) { Remove-Item $StopFile -Force }
    Write-Host ("开始录音（最长 {0} 秒，说完后创建停止文件即可结束）..." -f $MaxSeconds) -ForegroundColor Cyan
    Write-Host ("停止文件：{0}" -f $StopFile) -ForegroundColor DarkGray
    $data = [MicRecorder]::RecordUntil([uint32]::MaxValue, 16000, $MaxSeconds, $StopFile)
    if (Test-Path $StopFile) { Remove-Item $StopFile -Force -ErrorAction SilentlyContinue }
} else {
    Write-Host "开始录音（$Seconds 秒）..." -ForegroundColor Cyan
    $data = [MicRecorder]::Record([uint32]::MaxValue, 16000, $Seconds)
}
if (-not $data -or $data.Length -eq 0) { throw '录音失败：没有采集到数据' }

Write-Wav $OutFile $data 16000
Write-Host ("录音完成：{0}（{1:N1} KB）" -f $OutFile, ((Get-Item $OutFile).Length / 1KB))

# 电平分析（16bit 单声道）
$peak = 0
$sum = 0.0
$count = $data.Length / 2
for ($i = 0; $i -lt $data.Length - 1; $i += 2) {
    $s = [BitConverter]::ToInt16($data, $i)
    $a = [Math]::Abs([int]$s)
    if ($a -gt $peak) { $peak = $a }
    $sum += [double]$s * [double]$s
}
$rms = [Math]::Sqrt($sum / [Math]::Max(1, $count))
$peakPct = [Math]::Round($peak / 32768 * 100, 1)
$rmsPct = [Math]::Round($rms / 32768 * 100, 2)

Write-Host ("格式：16000 Hz / 1 声道 / 16 bit")
Write-Host ("电平：峰值 {0}（{1}%），RMS {2:N0}（{3}%）" -f $peak, $peakPct, $rms, $rmsPct)

if ($peak -lt 200) {
    Write-Host '判断：几乎无声 —— 请检查麦克风是否静音、是否选错输入设备、或 Windows 隐私权限。' -ForegroundColor Yellow
} elseif ($peak -lt 2000) {
    Write-Host '判断：有声音但偏小 —— 距离麦克风较远或增益较低。' -ForegroundColor Yellow
} else {
    Write-Host '判断：电平正常，麦克风工作良好。' -ForegroundColor Green
}

if (-not $SkipStt) {
    $envFile = Join-Path $ROOT '.env'
    $sttModel = (Get-Content $envFile | Where-Object { $_ -match '^STT_MODEL=' }) -replace '^STT_MODEL=', ''
    Write-Host '送到本地 Whisper 识别...' -ForegroundColor Cyan
    $jsonOut = Join-Path (Split-Path $OutFile) 'mic-stt.json'
    if (Test-Path $jsonOut) { Remove-Item $jsonOut -Force }
    & curl.exe -s -m 120 -o $jsonOut -X POST 'http://127.0.0.1:8000/v1/audio/transcriptions' `
        -F "file=@$OutFile;type=audio/wav" -F "model=$sttModel" -F 'language=zh' -F 'response_format=json' | Out-Null
    if (-not (Test-Path $jsonOut)) { Write-Host '识别失败：STT 无响应' -ForegroundColor Red; exit 1 }
    $raw = [IO.File]::ReadAllText($jsonOut, [Text.Encoding]::UTF8)
    if (-not $raw) { Write-Host '识别失败：STT 无响应' -ForegroundColor Red; exit 1 }
    $text = ($raw | ConvertFrom-Json).text
    if ([string]::IsNullOrWhiteSpace($text)) {
        Write-Host '识别结果：（空）—— 录音里没有可识别的人声' -ForegroundColor Yellow
    } else {
        Write-Host ("识别结果：{0}" -f $text) -ForegroundColor Green
    }
}

Write-Host ("音频文件：{0}" -f $OutFile)
