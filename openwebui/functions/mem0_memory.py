"""
title: 长期记忆 (mem0)
id: mem0_memory
description: 每轮对话前检索相关记忆注入上下文，回答后异步把新内容写入 mem0。
version: 1.0.0
license: MIT
"""

from __future__ import annotations

import asyncio
import json
import logging
from typing import Any, Optional

import aiohttp
from pydantic import BaseModel, Field

log = logging.getLogger("mem0_filter")


class Filter:
    """Open WebUI 的 Filter：inlet 注入记忆，outlet 异步写记忆。"""

    class Valves(BaseModel):
        enabled: bool = Field(default=True, description="是否启用长期记忆")
        memory_url: str = Field(
            default="http://memory:8100", description="记忆服务地址（compose 内部网络）"
        )
        user_id: str = Field(default="owner", description="记忆归属的用户 ID")
        top_k: int = Field(default=5, description="每轮检索的记忆条数")
        min_score: float = Field(default=0.0, description="最低相关度（0~1，0 表示不过滤）")
        max_chars: int = Field(default=1200, description="注入记忆的最大字符数")
        inject_header: str = Field(
            default="以下是关于用户的长期记忆，仅在相关时使用，不要逐条复述：",
            description="注入到 system 里的说明文字",
        )

    def __init__(self):
        self.valves = self.Valves()

    # ---------- 工具方法 ----------
    @staticmethod
    def _last_user_message(messages: list[dict]) -> Optional[str]:
        for msg in reversed(messages or []):
            if msg.get("role") == "user":
                content = msg.get("content")
                if isinstance(content, str):
                    return content
                if isinstance(content, list):  # 多模态
                    parts = [p.get("text", "") for p in content if isinstance(p, dict)]
                    return "".join(parts).strip() or None
        return None

    @staticmethod
    def _last_assistant_message(messages: list[dict]) -> Optional[str]:
        for msg in reversed(messages or []):
            if msg.get("role") == "assistant":
                content = msg.get("content")
                if isinstance(content, str):
                    return content
        return None

    async def _post(self, path: str, payload: dict, timeout: int = 20) -> Optional[dict]:
        url = self.valves.memory_url.rstrip("/") + path
        try:
            async with aiohttp.ClientSession(
                timeout=aiohttp.ClientTimeout(total=timeout)
            ) as session:
                async with session.post(url, json=payload) as resp:
                    if resp.status != 200:
                        log.warning("memory %s -> HTTP %s", path, resp.status)
                        return None
                    return await resp.json()
        except Exception as exc:
            log.warning("memory %s 调用失败: %s", path, exc)
            return None

    # ---------- 主流程 ----------
    async def inlet(self, body: dict, user: Any = None) -> dict:
        if not self.valves.enabled:
            return body

        messages = body.get("messages") or []
        query = self._last_user_message(messages)
        if not query:
            return body

        res = await self._post(
            "/search",
            {
                "query": query,
                "user_id": self.valves.user_id,
                "top_k": self.valves.top_k,
                "threshold": self.valves.min_score or None,
            },
        )
        if not res or not res.get("ok"):
            return body

        items = res.get("data") or []
        lines: list[str] = []
        used = 0
        for item in items:
            text = (item.get("memory") or "").strip()
            if not text:
                continue
            if used + len(text) > self.valves.max_chars:
                break
            lines.append(f"- {text}")
            used += len(text)

        if not lines:
            return body

        block = self.valves.inject_header + "\n" + "\n".join(lines)

        # 有 system 就追加，没有就插到最前面
        if messages and messages[0].get("role") == "system":
            messages[0]["content"] = (messages[0].get("content") or "") + "\n\n" + block
        else:
            messages.insert(0, {"role": "system", "content": block})

        body["messages"] = messages
        return body

    async def outlet(self, body: dict, user: Any = None) -> dict:
        if not self.valves.enabled:
            return body

        messages = body.get("messages") or []
        user_msg = self._last_user_message(messages)
        assistant_msg = self._last_assistant_message(messages)
        if not user_msg or not assistant_msg:
            return body

        payload = {
            "user_id": self.valves.user_id,
            "messages": [
                {"role": "user", "content": user_msg},
                {"role": "assistant", "content": assistant_msg},
            ],
        }
        # 记忆抽取要调用一次 LLM，必须放到后台，不能阻塞回复
        asyncio.create_task(self._post("/add", payload, timeout=120))
        return body
