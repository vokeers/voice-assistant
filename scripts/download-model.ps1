# 从魔搭（ModelScope）下载 bge-small-zh-v1.5 到本地，供记忆服务挂载使用
# 用法：powershell -ExecutionPolicy Bypass -File scripts\download-model.ps1

$ErrorActionPreference = 'Stop'
$root = Split-Path -Parent $PSScriptRoot
$dest = Join-Path $root 'models\bge-small-zh-v1.5'
New-Item -ItemType Directory -Force -Path $dest | Out-Null
New-Item -ItemType Directory -Force -Path (Join-Path $dest '1_Pooling') | Out-Null

$files = @(
  'config.json',
  'config_sentence_transformers.json',
  'model.safetensors',
  'modules.json',
  'sentence_bert_config.json',
  'special_tokens_map.json',
  'tokenizer.json',
  'tokenizer_config.json',
  'vocab.txt',
  '1_Pooling/config.json'
)

foreach ($f in $files) {
  $out = Join-Path $dest $f
  if ((Test-Path $out) -and ((Get-Item $out).Length -gt 0)) {
    Write-Host "skip  $f"
    continue
  }
  $url = "https://www.modelscope.cn/api/v1/models/BAAI/bge-small-zh-v1.5/repo?Revision=master&FilePath=$([uri]::EscapeDataString($f))"
  Write-Host "fetch $f"
  Invoke-WebRequest -Uri $url -OutFile $out -UseBasicParsing -TimeoutSec 300
}

Write-Host "done -> $dest"
Get-ChildItem $dest -Recurse -File | Select-Object FullName, Length
