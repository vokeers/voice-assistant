"""
edge-tts 的 OpenAI 兼容包装
--------------------------------------------------
Open WebUI / 任何 OpenAI SDK 都可以把 base_url 指向这里，调用：
    POST /v1/audio/speech  {model, input, voice, speed, response_format}
    GET  /v1/models
即可得到 mp3。
"""

from __future__ import annotations

import logging
import os
from typing import Optional

import edge_tts
from fastapi import FastAPI, HTTPException
from fastapi.responses import Response
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("tts-edge")

DEFAULT_VOICE = os.getenv("DEFAULT_VOICE", "zh-CN-XiaoxiaoNeural")

ZH_VOICES = [
    "zh-CN-XiaoxiaoNeural",
    "zh-CN-XiaoyiNeural",
    "zh-CN-YunxiNeural",
    "zh-CN-YunjianNeural",
    "zh-CN-YunyangNeural",
    "zh-CN-YunxiaNeural",
    "zh-CN-liaoning-XiaobeiNeural",
    "zh-CN-shaanxi-XiaoniNeural",
    "zh-HK-HiuGaaiNeural",
    "zh-TW-HsiaoChenNeural",
]

app = FastAPI(title="edge-tts OpenAI compatible", version="1.0.0")


class SpeechBody(BaseModel):
    model: Optional[str] = "tts-1"
    input: Optional[str] = None
    text: Optional[str] = None
    voice: Optional[str] = None
    response_format: Optional[str] = "mp3"
    speed: Optional[float] = 1.0
    stream: Optional[bool] = False

    class Config:
        populate_by_name = True
        extra = "allow"


def _rate_of(speed: float) -> str:
    pct = int(round((speed - 1.0) * 100))
    pct = max(-50, min(100, pct))
    return f"{pct:+d}%"


@app.get("/health")
async def health():
    return {"ok": True, "default_voice": DEFAULT_VOICE}


@app.get("/v1/models")
async def models():
    return {
        "object": "list",
        "data": [{"id": "tts-1", "object": "model", "owned_by": "edge-tts"}],
    }


@app.get("/v1/audio/voices")
async def voices():
    return {"object": "list", "data": [{"id": v, "name": v} for v in ZH_VOICES]}


@app.post("/v1/audio/speech")
async def speech(body: SpeechBody):
    text = (body.input or body.text or "").strip()
    if not text:
        raise HTTPException(status_code=400, detail="input/text 不能为空")

    voice = body.voice or DEFAULT_VOICE
    rate = _rate_of(body.speed or 1.0)

    chunks: list[bytes] = []
    try:
        communicate = edge_tts.Communicate(text=text, voice=voice, rate=rate)
        async for chunk in communicate.stream():
            if chunk.get("type") == "audio" and chunk.get("data"):
                chunks.append(chunk["data"])
    except Exception as exc:  # 网络/音色错误
        log.exception("edge-tts 合成失败")
        raise HTTPException(status_code=502, detail=f"tts failed: {exc}")

    if not chunks:
        raise HTTPException(status_code=502, detail="tts returned no audio")

    audio = b"".join(chunks)
    log.info("tts ok voice=%s chars=%s bytes=%s", voice, len(text), len(audio))
    return Response(content=audio, media_type="audio/mpeg")
