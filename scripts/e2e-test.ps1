$ErrorActionPreference = 'Stop'
$OutputEncoding = [Console]::OutputEncoding = [Text.Encoding]::UTF8

$ROOT = Split-Path -Parent $PSScriptRoot
$TMP  = Join-Path $ROOT 'tmp'
New-Item -ItemType Directory -Force -Path $TMP | Out-Null

$STT_URL   = 'http://127.0.0.1:8000/v1/audio/transcriptions'
$TTS_URL   = 'http://127.0.0.1:8200/v1/audio/speech'
$MEM_URL   = 'http://127.0.0.1:8100'
$LLM_URL   = 'http://127.0.0.1:7863/v1/chat/completions'
$LLM_KEY   = (Get-Content (Join-Path $ROOT '.env') | Where-Object { $_ -match '^LLM_API_KEY=' }) -replace '^LLM_API_KEY=', ''
$LLM_MODEL = (Get-Content (Join-Path $ROOT '.env') | Where-Object { $_ -match '^LLM_MODEL=' }) -replace '^LLM_MODEL=', ''
$STT_MODEL = (Get-Content (Join-Path $ROOT '.env') | Where-Object { $_ -match '^STT_MODEL=' }) -replace '^STT_MODEL=', ''

function Write-Step($msg) { Write-Host "`n=== $msg ===" -ForegroundColor Cyan }

function Invoke-JsonUtf8 {
    param([string]$Uri, [string]$Method = 'Get', $Body = $null, [hashtable]$Headers = @{})
    $p = @{ Uri = $Uri; Method = $Method; UseBasicParsing = $true; TimeoutSec = 180 }
    if ($Headers.Count -gt 0) { $p.Headers = $Headers }
    if ($null -ne $Body) {
        $p.ContentType = 'application/json; charset=utf-8'
        $p.Body = [Text.Encoding]::UTF8.GetBytes(($Body | ConvertTo-Json -Depth 8))
    }
    $resp = Invoke-WebRequest @p
    $text = [Text.Encoding]::UTF8.GetString($resp.RawContentStream.ToArray())
    return ($text | ConvertFrom-Json)
}

function New-Speech([string]$text, [string]$voice, [string]$outFile) {
    $body = @{ model = 'tts-1'; input = $text; voice = $voice; response_format = 'mp3' } | ConvertTo-Json
    Invoke-WebRequest -Uri $TTS_URL -Method Post -ContentType 'application/json; charset=utf-8' `
        -Body ([Text.Encoding]::UTF8.GetBytes($body)) -OutFile $outFile -TimeoutSec 120 | Out-Null
    return (Get-Item $outFile).Length
}

function Get-Transcript([string]$audioFile) {
    $raw = & curl.exe -s -m 300 -X POST $STT_URL -F "file=@$audioFile" -F "model=$STT_MODEL" -F "language=zh" -F "response_format=json"
    if (-not $raw) { throw 'STT 返回为空' }
    return ($raw | ConvertFrom-Json).text
}

function Get-Memories([string]$query) {
    $r = Invoke-JsonUtf8 -Uri "$MEM_URL/search" -Method Post -Body @{ query = $query; user_id = 'owner'; top_k = 5 }
    return @($r.data)
}

function Add-Memory([string]$user, [string]$assistant) {
    return Invoke-JsonUtf8 -Uri "$MEM_URL/add" -Method Post -Body @{
        user_id = 'owner'
        messages = @(
            @{ role = 'user'; content = $user },
            @{ role = 'assistant'; content = $assistant }
        )
    }
}

function Invoke-LLM([string]$userText, $memories) {
    $memBlock = ($memories | ForEach-Object { "- $($_.memory)" }) -join "`n"
    if (-not $memBlock) { $memBlock = '（暂无）' }
    $system = "你是「小柯」，一个简洁、可靠的私人语音助手。回答控制在两句话以内，口语化，不要使用列表、代码块和 Markdown。`n以下是关于用户的长期记忆，仅在相关时使用，不要逐条复述：`n$memBlock"
    $r = Invoke-JsonUtf8 -Uri $LLM_URL -Method Post -Headers @{ Authorization = "Bearer $LLM_KEY" } -Body @{
        model = $LLM_MODEL
        stream = $false
        thinking = @{ type = 'disabled' }
        messages = @(
            @{ role = 'system'; content = $system },
            @{ role = 'user'; content = $userText }
        )
    }
    return $r.choices[0].message.content
}

function Play-Audio([string]$file) {
    Add-Type -AssemblyName PresentationCore
    $player = New-Object System.Windows.Media.MediaPlayer
    $player.Open([uri]((Get-Item $file).FullName))
    $player.Volume = 1.0
    Start-Sleep -Milliseconds 900
    $player.Play()
    Start-Sleep -Seconds 12
    $player.Close()
    Write-Host '语音播报完成' -ForegroundColor Green
}

Write-Step '第 1 轮：用户说「你好，我最喜欢的运动是游泳，周末常去西湖边跑步」'
$turn = [Diagnostics.Stopwatch]::StartNew()

$userAudio = Join-Path $TMP 'user-1.mp3'
$null = New-Speech '你好，我最喜欢的运动是游泳，周末常去西湖边跑步。' 'zh-CN-YunxiNeural' $userAudio
Write-Host ("[模拟说话] {0} ms, {1} bytes" -f $turn.ElapsedMilliseconds, (Get-Item $userAudio).Length)

$t = [Diagnostics.Stopwatch]::StartNew()
$userText = Get-Transcript $userAudio
Write-Host ("[STT] {0} ms -> {1}" -f $t.ElapsedMilliseconds, $userText)

$t = [Diagnostics.Stopwatch]::StartNew()
$memories = Get-Memories $userText
Write-Host ("[记忆检索] {0} ms, 命中 {1} 条" -f $t.ElapsedMilliseconds, $memories.Count)

$t = [Diagnostics.Stopwatch]::StartNew()
$reply = Invoke-LLM $userText $memories
Write-Host ("[LLM] {0} ms -> {1}" -f $t.ElapsedMilliseconds, $reply)

$t = [Diagnostics.Stopwatch]::StartNew()
$replyAudio = Join-Path $TMP 'reply-1.mp3'
$null = New-Speech $reply 'zh-CN-XiaoxiaoNeural' $replyAudio
Write-Host ("[TTS 合成] {0} ms, {1} bytes" -f $t.ElapsedMilliseconds, (Get-Item $replyAudio).Length)

$t = [Diagnostics.Stopwatch]::StartNew()
$r = Add-Memory $userText $reply
Write-Host ("[写入记忆] {0} ms, 新增 {1} 条" -f $t.ElapsedMilliseconds, @($r.data.results).Count)

Write-Host ("[第 1 轮总耗时] {0} ms" -f $turn.ElapsedMilliseconds)
Write-Step '第 1 轮语音播报（请留意扬声器）'
Play-Audio $replyAudio

Write-Step '第 2 轮：用户问「我最喜欢什么运动？周末一般去哪儿？」'
$turn = [Diagnostics.Stopwatch]::StartNew()

$userAudio2 = Join-Path $TMP 'user-2.mp3'
$null = New-Speech '我最喜欢什么运动？周末一般去哪儿？' 'zh-CN-YunxiNeural' $userAudio2

$t = [Diagnostics.Stopwatch]::StartNew()
$userText2 = Get-Transcript $userAudio2
Write-Host ("[STT] {0} ms -> {1}" -f $t.ElapsedMilliseconds, $userText2)

$t = [Diagnostics.Stopwatch]::StartNew()
$memories2 = Get-Memories $userText2
Write-Host ("[记忆检索] {0} ms, 命中 {1} 条:" -f $t.ElapsedMilliseconds, $memories2.Count)
$memories2 | ForEach-Object { Write-Host ("   - {0} (score={1:N3})" -f $_.memory, $_.score) }

if (($memories2 | Out-String) -notmatch '游泳') { throw '跨轮记忆未命中「游泳」，链路异常' }

$t = [Diagnostics.Stopwatch]::StartNew()
$reply2 = Invoke-LLM $userText2 $memories2
Write-Host ("[LLM] {0} ms -> {1}" -f $t.ElapsedMilliseconds, $reply2)

$t = [Diagnostics.Stopwatch]::StartNew()
$replyAudio2 = Join-Path $TMP 'reply-2.mp3'
$null = New-Speech $reply2 'zh-CN-XiaoxiaoNeural' $replyAudio2
Write-Host ("[TTS 合成] {0} ms, {1} bytes" -f $t.ElapsedMilliseconds, (Get-Item $replyAudio2).Length)

Write-Host ("[第 2 轮总耗时] {0} ms" -f $turn.ElapsedMilliseconds)
Write-Step '第 2 轮语音播报（跨轮记忆回答，请留意扬声器）'
Play-Audio $replyAudio2

Write-Step '全链路测试通过'
Write-Host "音频文件：$TMP"
