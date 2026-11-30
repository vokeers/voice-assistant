"""
edge-tts 的 OpenAI 兼容包装（支持流式）
--------------------------------------------------
Open WebUI / 任何 OpenAI SDK 都可以把 base_url 指向这里，调用：
    POST /v1/audio/speech  {model, input, voice, speed, response_format, stream}
    GET  /v1/audio/speech/stream?text=...&voice=...&speed=1.0   <- 浏览器可直接当音频地址用
    GET  /v1/models
即可得到 mp3。

流式：
  - POST 带 "stream": true  -> 逐块下发（Transfer-Encoding: chunked）
  - GET  /v1/audio/speech/stream -> 同上，适合 <audio src> 渐进播放
  - POST /v1/audio/speech/ticket + GET /v1/audio/speech/stream/{ticket}
      -> 纯 ASCII 短地址，规避部分播放器（如 WPF MediaPlayer / 老版 WMP）
         无法正确处理含中文百分号编码的 URL
  - 播放演示页：GET /player/
"""

from __future__ import annotations

import logging
import os
import time
import uuid
from pathlib import Path
from typing import AsyncIterator, Optional

import edge_tts
from fastapi import FastAPI, HTTPException, Query
from fastapi.responses import Response, StreamingResponse
from fastapi.staticfiles import StaticFiles
from pydantic import BaseModel

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("tts-edge")

DEFAULT_VOICE = os.getenv("DEFAULT_VOICE", "zh-CN-XiaoxiaoNeural")
STATIC_DIR = Path(__file__).resolve().parent / "static"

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

app = FastAPI(title="edge-tts OpenAI compatible", version="1.1.0")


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


async def _audio_chunks(text: str, voice: str, rate: str) -> AsyncIterator[bytes]:
    """把 edge-tts 的输出拆成一块块原始 mp3 数据（可安全拼接）。"""
    communicate = edge_tts.Communicate(text=text, voice=voice, rate=rate)
    async for chunk in communicate.stream():
        if chunk.get("type") == "audio" and chunk.get("data"):
            yield chunk["data"]


def _stream_response(text: str, voice: str, rate: str) -> StreamingResponse:
    """边合成边下发；首个音频块到达即写出，客户端可立刻开始播放。"""

    async def gen() -> AsyncIterator[bytes]:
        total = 0
        pieces = 0
        try:
            async for data in _audio_chunks(text, voice, rate):
                total += len(data)
                pieces += 1
                yield data
        except Exception:
            log.exception("edge-tts 流式中断 voice=%s chars=%s 已发送=%s", voice, len(text), total)
            return
        log.info("tts stream ok voice=%s chars=%s chunks=%s bytes=%s", voice, len(text), pieces, total)

    return StreamingResponse(
        gen(),
        media_type="audio/mpeg",
        headers={
            "Cache-Control": "no-store",
            "X-Accel-Buffering": "no",
        },
    )


@app.get("/health")
async def health():
    return {
        "ok": True,
        "default_voice": DEFAULT_VOICE,
        "streaming": True,
        "stream_endpoints": ["POST /v1/audio/speech (stream=true)", "GET /v1/audio/speech/stream"],
        "player": "/player/",
    }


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

    if body.stream:
        log.info("tts stream start voice=%s chars=%s", voice, len(text))
        return _stream_response(text, voice, rate)

    chunks: list[bytes] = []
    try:
        async for data in _audio_chunks(text, voice, rate):
            chunks.append(data)
    except Exception as exc:  # 网络/音色错误
        log.exception("edge-tts 合成失败")
        raise HTTPException(status_code=502, detail=f"tts failed: {exc}")

    if not chunks:
        raise HTTPException(status_code=502, detail="tts returned no audio")

    audio = b"".join(chunks)
    log.info("tts ok voice=%s chars=%s bytes=%s", voice, len(text), len(audio))
    return Response(content=audio, media_type="audio/mpeg")


@app.get("/v1/audio/speech/stream")
async def speech_stream(
    text: Optional[str] = Query(None, description="要合成的文本"),
    input: Optional[str] = Query(None, description="与 text 等价，兼容 OpenAI 参数名"),
    voice: Optional[str] = Query(None),
    speed: Optional[float] = Query(1.0),
):
    """GET 版本，方便直接塞进 <audio src> 做渐进播放。"""
    body_text = (text or input or "").strip()
    if not body_text:
        raise HTTPException(status_code=400, detail="text 不能为空")
    voice = voice or DEFAULT_VOICE
    rate = _rate_of(speed or 1.0)
    log.info("tts stream start(GET) voice=%s chars=%s", voice, len(body_text))
    return _stream_response(body_text, voice, rate)


# ---- 票据式流式：把长文本换成纯 ASCII 短地址，兼容 WPF MediaPlayer / 老播放器 ----
_TICKETS: dict[str, dict] = {}
_TICKET_TTL = 600  # 秒


def _gc_tickets() -> None:
    now = time.time()
    for key in [k for k, v in _TICKETS.items() if now - v["ts"] > _TICKET_TTL]:
        _TICKETS.pop(key, None)


@app.post("/v1/audio/speech/ticket")
async def create_ticket(body: SpeechBody):
    text = (body.input or body.text or "").strip()
    if not text:
        raise HTTPException(status_code=400, detail="input/text 不能为空")
    _gc_tickets()
    ticket = uuid.uuid4().hex
    _TICKETS[ticket] = {
        "text": text,
        "voice": body.voice or DEFAULT_VOICE,
        "speed": body.speed or 1.0,
        "ts": time.time(),
    }
    return {"id": ticket, "url": f"/v1/audio/speech/stream/{ticket}", "ttl": _TICKET_TTL}


@app.get("/v1/audio/speech/stream/{ticket}")
async def speech_stream_ticket(ticket: str):
    item = _TICKETS.get(ticket)
    if not item:
        raise HTTPException(status_code=404, detail="ticket 不存在或已过期")
    log.info("tts stream start(ticket) voice=%s chars=%s", item["voice"], len(item["text"]))
    return _stream_response(item["text"], item["voice"], _rate_of(item["speed"]))


# 播放演示页：http://127.0.0.1:8200/player/
if STATIC_DIR.is_dir():
    app.mount("/player", StaticFiles(directory=str(STATIC_DIR), html=True), name="player")
else:  # pragma: no cover
    log.warning("未找到静态目录 %s，/player 不可用", STATIC_DIR)
