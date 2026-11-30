# 从魔搭下载 faster-whisper-large-v3（CT2 格式），并按 HuggingFace 缓存目录结构预置
# 供 speaches 在离线模式下直接使用
# 用法：powershell -ExecutionPolicy Bypass -File scripts\download-whisper.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$commit = 'edaa852ec7e145841d8ffdb056a99866b5f0a478'
$repoDir = Join-Path $root "models\hf-cache\models--Systran--faster-whisper-large-v3"
$snapDir = Join-Path $repoDir "snapshots\$commit"
$refsDir = Join-Path $repoDir 'refs'

New-Item -ItemType Directory -Force -Path $snapDir, $refsDir | Out-Null
Set-Content -Path (Join-Path $refsDir 'main') -Value $commit -NoNewline -Encoding ascii

$files = @(
  'config.json',
  'model.bin',
  'preprocessor_config.json',
  'tokenizer.json',
  'vocabulary.json'
)

foreach ($f in $files) {
  $out = Join-Path $snapDir $f
  if ((Test-Path $out) -and ((Get-Item $out).Length -gt 0)) {
    Write-Host "skip  $f"
    continue
  }
  $url = "https://www.modelscope.cn/api/v1/models/Systran/faster-whisper-large-v3/repo?Revision=master&FilePath=$([uri]::EscapeDataString($f))"
  Write-Host "fetch $f ..."
  & curl.exe -L --fail --retry 3 --retry-delay 2 -o $out $url
  if ($LASTEXITCODE -ne 0) { throw "download failed: $f" }
}

Write-Host "done -> $snapDir"
Get-ChildItem $snapDir -File | Select-Object Name, Length
