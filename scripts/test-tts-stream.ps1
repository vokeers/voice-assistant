<#
.SYNOPSIS
    TTS 流式播放验证：测量首包 vs 收完的差距，并真实播放流式 URL（边下边播）。

.DESCRIPTION
    edge-tts 的服务端启动开销约 1.1s（固定），之后音频才成块下发。
    - 短文本：音频几乎一次性到齐，流式收益接近 0
    - 长文本：首块先到、后续块陆续到达，流式可提前 0.5~1s 出声
    脚本对「流式 GET」与「整段 POST」各跑多次取中位数，避免服务端抖动干扰结论；
    -Play 时用 MediaPlayer 直接打开流式 URL，记录首次出声时间。

.EXAMPLE
    powershell -ExecutionPolicy Bypass -File scripts\test-tts-stream.ps1 -Play
#>
param(
    [string]$Voice = 'zh-CN-XiaoxiaoNeural',
    [double]$Speed = 1.0,
    [string]$BaseUrl = 'http://127.0.0.1:8200',
    [int]$Runs = 3,
    [switch]$Play
)

$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

Add-Type -AssemblyName System.Net.Http

$client = New-Object System.Net.Http.HttpClient
$client.Timeout = [TimeSpan]::FromSeconds(180)

$ShortText = '你好，我是小柯。这是一段用来测试流式播放的文字。'
$LongText = '你好，我是小柯。今天杭州的天气不错，白天最高气温二十六度，傍晚会有一点小雨，出门记得带伞。你上次说每周三晚上打羽毛球，如果今天不下雨，可以照常去体育馆。另外，你收藏的那家咖啡店最近换了新的浅烘焙豆子，味道偏果酸，有空可以去试试。'

function New-StreamUrl([string]$text) {
    $q = 'text=' + [Uri]::EscapeDataString($text) + '&voice=' + $Voice +
        '&speed=' + $Speed.ToString([Globalization.CultureInfo]::InvariantCulture)
    return "$BaseUrl/v1/audio/speech/stream?$q"
}

function Measure-Stream([string]$url) {
    $req = New-Object System.Net.Http.HttpRequestMessage([System.Net.Http.HttpMethod]::Get, $url)
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = $client.SendAsync($req, [System.Net.Http.HttpCompletionOption]::ResponseHeadersRead).GetAwaiter().GetResult()
    if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode)" }
    $headersMs = $sw.ElapsedMilliseconds
    $stream = $resp.Content.ReadAsStreamAsync().GetAwaiter().GetResult()
    $buf = New-Object byte[] 8192
    $firstMs = -1
    $total = 0
    while (($n = $stream.Read($buf, 0, $buf.Length)) -gt 0) {
        if ($firstMs -lt 0) { $firstMs = $sw.ElapsedMilliseconds }
        $total += $n
    }
    $doneMs = $sw.ElapsedMilliseconds
    $stream.Dispose(); $resp.Dispose(); $req.Dispose()
    return [pscustomobject]@{ HeadersMs = $headersMs; FirstMs = $firstMs; DoneMs = $doneMs; Bytes = $total }
}

function Measure-Buffered([string]$text) {
    $json = @{ input = $text; voice = $Voice; speed = $Speed; stream = $false } | ConvertTo-Json -Compress
    $content = New-Object System.Net.Http.StringContent($json, [Text.Encoding]::UTF8, 'application/json')
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $resp = $client.PostAsync("$BaseUrl/v1/audio/speech", $content).GetAwaiter().GetResult()
    if (-not $resp.IsSuccessStatusCode) { throw "HTTP $([int]$resp.StatusCode)" }
    $headersMs = $sw.ElapsedMilliseconds
    $bytes = $resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult()
    $doneMs = $sw.ElapsedMilliseconds
    $resp.Dispose(); $content.Dispose()
    return [pscustomobject]@{ HeadersMs = $headersMs; FirstMs = $headersMs; DoneMs = $doneMs; Bytes = $bytes.Length }
}

function Median([double[]]$values) {
    $s = @($values | Sort-Object)
    $n = $s.Count
    if ($n -eq 0) { return 0 }
    if ($n % 2 -eq 1) { return [double]$s[[int](($n - 1) / 2)] }
    return ([double]$s[[int]($n / 2 - 1)] + [double]$s[[int]($n / 2)]) / 2
}

function New-TicketUrl([string]$text) {
    # 纯 ASCII 短地址：WPF MediaPlayer / 老版 WMP 处理不了含中文百分号编码的 URL
    $json = @{ input = $text; voice = $Voice; speed = $Speed } | ConvertTo-Json -Compress
    $content = New-Object System.Net.Http.ByteArrayContent(, [Text.Encoding]::UTF8.GetBytes($json))
    $content.Headers.ContentType = [System.Net.Http.Headers.MediaTypeHeaderValue]::Parse('application/json')
    $resp = $client.PostAsync("$BaseUrl/v1/audio/speech/ticket", $content).GetAwaiter().GetResult()
    $resp.EnsureSuccessStatusCode() | Out-Null
    $raw = [Text.Encoding]::UTF8.GetString($resp.Content.ReadAsByteArrayAsync().GetAwaiter().GetResult())
    $resp.Dispose(); $content.Dispose()
    return "$BaseUrl" + ($raw | ConvertFrom-Json).url
}

function Play-Stream([string]$url) {
    Add-Type -AssemblyName PresentationCore, WindowsBase
    $mp = New-Object System.Windows.Media.MediaPlayer
    $mp.Volume = 1.0
    $sw = [Diagnostics.Stopwatch]::StartNew()
    $mp.Open([Uri]$url)
    # 网络源 Open 后立刻 Play 会被忽略，等一小会再播
    Start-Sleep -Milliseconds 400
    $mp.Play()

    $firstSoundMs = -1
    $lastPos = 0.0
    $stalledFor = 0
    while ($sw.Elapsed.TotalSeconds -lt 60) {
        Start-Sleep -Milliseconds 50
        $pos = $mp.Position.TotalMilliseconds
        if ($firstSoundMs -lt 0 -and $pos -gt 30) {
            $firstSoundMs = $sw.Elapsed.TotalMilliseconds
            Write-Host ("  ▶ 首次出声：{0:N0} ms" -f $firstSoundMs) -ForegroundColor Green
        }
        if ($firstSoundMs -ge 0) {
            if ($pos -le $lastPos) {
                $stalledFor += 50
                if ($stalledFor -gt 1200) { break }
            } else { $stalledFor = 0 }
            $lastPos = $pos
        } elseif ($sw.Elapsed.TotalSeconds -gt 25) { break }
    }
    $totalMs = $sw.Elapsed.TotalMilliseconds
    $mp.Close()
    return [pscustomobject]@{ FirstSoundMs = $firstSoundMs; TotalMs = $totalMs }
}

function Test-OneText([string]$label, [string]$text) {
    Write-Host ("========== {0} ==========" -f $label) -ForegroundColor Cyan
    Write-Host ("  文本长度：{0} 字" -f $text.Length)

    $streamRuns = @()
    for ($i = 1; $i -le $Runs; $i++) {
        $r = Measure-Stream (New-StreamUrl $text)
        $streamRuns += $r
        Write-Host ("  流式#{0}  首包 {1,5} ms | 收完 {2,5} ms | {3,6:N1} KB" -f $i, $r.FirstMs, $r.DoneMs, ($r.Bytes / 1KB))
    }
    $bufRuns = @()
    for ($i = 1; $i -le $Runs; $i++) {
        $r = Measure-Buffered $text
        $bufRuns += $r
        Write-Host ("  整段#{0}  可播 {1,5} ms | 收完 {2,5} ms | {3,6:N1} KB" -f $i, $r.HeadersMs, $r.DoneMs, ($r.Bytes / 1KB))
    }

    $f = Median ($streamRuns | ForEach-Object { $_.FirstMs })
    $d = Median ($streamRuns | ForEach-Object { $_.DoneMs })
    $b = Median ($bufRuns | ForEach-Object { $_.HeadersMs })
    $gap = $d - $f
    $adv = $b - $f

    Write-Host ("  中位数：流式首包 {0:N0} ms，收完 {1:N0} ms；整段可播 {2:N0} ms" -f $f, $d, $b)
    Write-Host ("  → 流式内部提前量（首包→收完）：{0:N0} ms" -f $gap) -ForegroundColor Green
    if ($adv -gt 50) {
        Write-Host ("  → 相比整段端点可提前出声：{0:N0} ms" -f $adv) -ForegroundColor Green
    } else {
        Write-Host '  → 相比整段端点未提前（服务端把音频一次性突发下发，短文本属正常）' -ForegroundColor Yellow
    }
    Write-Host ''

    return [pscustomobject]@{ Text = $text; First = $f; Done = $d; Buffered = $b }
}

Write-Host '服务端启动开销提示：edge-tts 每次请求要等微软服务端约 1.1s 才开始回音频，这是下限。' -ForegroundColor DarkGray
Write-Host ''

$short = Test-OneText '短文本' $ShortText
$long = Test-OneText '长文本' $LongText

if ($Play) {
    Write-Host '========== 真实播放（MediaPlayer 直接打开流式 URL）==========' -ForegroundColor Cyan
    Write-Host '  请留意扬声器是否出声……'
    $ticketUrl = New-TicketUrl $LongText
    Write-Host ("  票据地址：{0}" -f $ticketUrl) -ForegroundColor DarkGray
    $p = Play-Stream $ticketUrl
    if ($p.FirstSoundMs -lt 0) {
        Write-Host '  ✗ 未检测到播放：请检查扬声器设备，或用浏览器打开 /player/ 验证' -ForegroundColor Red
    } else {
        Write-Host ("  ▶ 首次出声：{0:N0} ms（整段端点需 {1:N0} ms 才能开始播）" -f $p.FirstSoundMs, $long.Buffered) -ForegroundColor Green
        Write-Host ("  ▶ 播放总时长：{0:N1} s" -f ($p.TotalMs / 1000))
        if ($p.FirstSoundMs -lt $long.Done) {
            Write-Host '  ✓ 出声早于音频完全到达 —— 边下边播成立。' -ForegroundColor Green
        } else {
            Write-Host '  ! 出声不早于收完，播放器可能先缓冲整段。' -ForegroundColor Yellow
        }
    }
}

Write-Host ''
Write-Host ("浏览器演示页（渐进 / MSE / 整段三种模式对比）：{0}/player/" -f $BaseUrl)
