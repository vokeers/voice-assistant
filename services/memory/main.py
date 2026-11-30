"""
长期记忆服务（mem0）
--------------------------------------------------
- 事实抽取：走 OpenAI 兼容网关（本机 WorkBuddy2API）
- 向量化：本地 sentence-transformers（BAAI/bge-small-zh-v1.5，512 维）
- 向量库：qdrant 本地文件模式（挂在 /data，无需额外数据库）

对外 REST：
  GET  /health
  POST /search        {query, user_id?, top_k?, threshold?}
  POST /add           {messages: [{role, content}], user_id?, metadata?}
  GET  /list?user_id=
  DELETE /delete/{memory_id}
  DELETE /reset?user_id=
  GET  /stats
"""

from __future__ import annotations

import asyncio
import logging
import os
import threading
from typing import Any, Dict, List, Optional

from fastapi import FastAPI, HTTPException
from pydantic import BaseModel, Field

logging.basicConfig(level=logging.INFO, format="%(asctime)s %(levelname)s %(message)s")
log = logging.getLogger("memory")

LLM_BASE_URL = os.getenv("MEM0_LLM_BASE_URL", "http://host.docker.internal:7863/v1")
LLM_API_KEY = os.getenv("MEM0_LLM_API_KEY", "")
LLM_MODEL = os.getenv("MEM0_LLM_MODEL", "cn:deepseek-v4-flash")
EMBEDDER_MODEL = os.getenv("MEM0_EMBEDDER_MODEL", "BAAI/bge-small-zh-v1.5")
EMBEDDING_DIMS = int(os.getenv("MEM0_EMBEDDING_DIMS", "512"))
QDRANT_PATH = os.getenv("MEM0_QDRANT_PATH", "/data/qdrant")
COLLECTION = os.getenv("MEM0_COLLECTION", "assistant_memories")
DEFAULT_USER = os.getenv("MEM0_DEFAULT_USER", "owner")
DEFAULT_TOP_K = int(os.getenv("MEM0_DEFAULT_TOP_K", "5"))

_lock = threading.Lock()
_memory = None
_load_error: Optional[str] = None


def _build_config() -> Dict[str, Any]:
    return {
        "llm": {
            "provider": "openai",
            "config": {
                "model": LLM_MODEL,
                "openai_base_url": LLM_BASE_URL,
                "api_key": LLM_API_KEY,
                "temperature": 0.2,
                "max_tokens": 800,
            },
        },
        "embedder": {
            "provider": "huggingface",
            "config": {
                "model": EMBEDDER_MODEL,
                "embedding_dims": EMBEDDING_DIMS,
            },
        },
        "vector_store": {
            "provider": "qdrant",
            "config": {
                "path": QDRANT_PATH,
                "collection_name": COLLECTION,
                "embedding_model_dims": EMBEDDING_DIMS,
            },
        },
    }


def _init_memory():
    global _memory, _load_error
    if _memory is not None:
        return _memory
    from mem0 import Memory  # 延迟导入，避免启动时依赖缺失直接崩

    config = _build_config()
    try:
        _memory = Memory.from_config(config)
    except Exception as exc:  # history_store 等字段在不同版本间有差异，降级重试
        log.warning("Memory.from_config 首次失败：%s，尝试精简配置", exc)
        config.pop("history_store", None)
        _memory = Memory.from_config(config)
    log.info("mem0 就绪：embedder=%s dims=%s qdrant=%s", EMBEDDER_MODEL, EMBEDDING_DIMS, QDRANT_PATH)
    _load_error = None
    return _memory


async def _init_memory_async():
    global _load_error
    try:
        await asyncio.to_thread(_init_memory)
    except Exception as exc:  # 保持服务可探活，错误在 /health 中暴露
        _load_error = f"{type(exc).__name__}: {exc}"
        log.exception("mem0 初始化失败")


def _run(fn, *args, **kwargs):
    """mem0 的本地 qdrant 客户端不是线程安全的，统一串行化。"""
    with _lock:
        return fn(*args, **kwargs)


app = FastAPI(title="Long-term Memory (mem0)", version="1.0.0")


@app.on_event("startup")
async def _startup():
    await _init_memory_async()


class SearchBody(BaseModel):
    query: str
    user_id: str = Field(default=DEFAULT_USER)
    top_k: int = Field(default=DEFAULT_TOP_K, ge=1, le=20)
    threshold: Optional[float] = None


class AddBody(BaseModel):
    messages: List[Dict[str, str]]
    user_id: str = Field(default=DEFAULT_USER)
    metadata: Optional[Dict[str, Any]] = None


def _ok(data: Any) -> Dict[str, Any]:
    return {"ok": True, "data": data}


def _need_memory():
    if _memory is None:
        detail = _load_error or "记忆服务仍在初始化"
        raise HTTPException(status_code=503, detail=detail)
    return _memory


@app.get("/health")
async def health():
    count = None
    if _memory is not None:
        try:
            count = len(
                _run(_memory.get_all, filters={"user_id": DEFAULT_USER}, top_k=1000).get(
                    "results", []
                )
            )
        except Exception:
            count = None
    return {
        "ok": _memory is not None,
        "error": _load_error,
        "embedder": EMBEDDER_MODEL,
        "llm": LLM_MODEL,
        "memories_for_default_user": count,
    }


@app.post("/search")
async def search(body: SearchBody):
    memory = _need_memory()
    kwargs: Dict[str, Any] = {
        "top_k": body.top_k,
        "filters": {"user_id": body.user_id},
    }
    if body.threshold is not None:
        kwargs["threshold"] = body.threshold
    try:
        res = await asyncio.to_thread(lambda: _run(memory.search, body.query, **kwargs))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"search failed: {exc}")
    results = res.get("results", res) if isinstance(res, dict) else res
    return _ok(results)


@app.post("/add")
async def add(body: AddBody):
    memory = _need_memory()
    try:
        res = await asyncio.to_thread(
            lambda: _run(
                memory.add, body.messages, user_id=body.user_id, metadata=body.metadata
            )
        )
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"add failed: {exc}")
    return _ok(res)


@app.get("/list")
async def list_memories(user_id: str = DEFAULT_USER):
    memory = _need_memory()
    try:
        res = await asyncio.to_thread(
            lambda: _run(memory.get_all, filters={"user_id": user_id}, top_k=1000)
        )
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"list failed: {exc}")
    results = res.get("results", res) if isinstance(res, dict) else res
    return _ok(results)


@app.delete("/delete/{memory_id}")
async def delete(memory_id: str):
    memory = _need_memory()
    try:
        await asyncio.to_thread(lambda: _run(memory.delete, memory_id))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"delete failed: {exc}")
    return _ok({"deleted": memory_id})


@app.delete("/reset")
async def reset(user_id: str = DEFAULT_USER):
    memory = _need_memory()
    try:
        await asyncio.to_thread(lambda: _run(memory.delete_all, user_id=user_id))
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"reset failed: {exc}")
    return _ok({"reset": user_id})


@app.get("/stats")
async def stats():
    memory = _need_memory()
    try:
        res = await asyncio.to_thread(
            lambda: _run(memory.get_all, filters={"user_id": DEFAULT_USER}, top_k=1000)
        )
    except Exception as exc:
        raise HTTPException(status_code=500, detail=f"stats failed: {exc}")
    results = res.get("results", res) if isinstance(res, dict) else res
    return _ok({"count": len(results)})
