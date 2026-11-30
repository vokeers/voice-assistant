# 有长期记忆的本地语音助手

浏览器麦克风 → 本地中文语音识别 → mem0 长期记忆 → 大模型 → 中文语音合成 → 扬声器。

全部服务跑在 Docker 里，大模型复用本机 WorkBuddy2API 网关，语音识别用 RTX 2060 Super（CUDA），
向量记忆用本地 bge-small-zh-v1.5（512 维）+ Qdrant 本地文件模式，不依赖任何云数据库。

## 1. 架构

```mermaid
flowchart LR
    subgraph HOST["Windows 宿主"]
        MIC["浏览器 / 耳机麦克风"]
        SPK["扬声器"]
        GW["WorkBuddy2API :7863"]
    end
    subgraph DK["Docker network: voice-assistant"]
        UI["open-webui :3000<br/>界面 / 语音通话 / 人设"]
        SPE["speaches :8000<br/>faster-whisper large-v3 (GPU)"]
        TTS["tts-edge :8200<br/>edge-tts 中文音色"]
        MEM["memory :8100<br/>mem0 + bge-small-zh"]
        QD[("Qdrant<br/>/data/qdrant")]
    end
    MIC --> UI
    UI -->|STT| SPE
    UI -->|TTS| TTS
    UI -->|Filter: search/add| MEM --> QD
    UI -->|chat completions| GW
    TTS --> SPK
```

组件与端口：

| 服务 | 容器 | 端口 | 作用 |
|---|---|---|---|
| Open WebUI | va-open-webui | 3000 | 交互界面、语音通话、人设/模型管理 |
| speaches | va-speaches | 8000 | OpenAI 兼容 STT，faster-whisper-large-v3（GPU） |
| tts-edge | va-tts-edge | 8200 | OpenAI 兼容 TTS，edge-tts 中文音色 |
| memory | va-memory | 8100 | mem0 长期记忆（抽取 / 检索 / 增删） |

数据卷：`open-webui-data`（账号、模型预设、函数、对话）、`memory-data`（向量库 + 历史）。

## 2. 快速开始

```powershell
cd D:\workspace\voice-assistant

# 首次或迁移时：下载两个模型（约 3.1GB，魔搭源，约 2~3 分钟）
powershell -ExecutionPolicy Bypass -File scripts\download-model.ps1
powershell -ExecutionPolicy Bypass -File scripts\download-whisper.ps1

# 启动
docker compose up -d
docker compose ps
```

打开 <http://127.0.0.1:3000>：

- 账号：`admin@local.com`
- 密码：`VoiceAdmin#2026`（首次登录后请修改）

进入后选择模型 **小柯** → 点击输入框旁的语音按钮开始说话（或进入语音通话模式）。

## 3. 配置说明

### 3.1 基础设施：`.env`

| 变量 | 说明 |
|---|---|
| `LLM_BASE_URL` / `LLM_API_KEY` / `LLM_MODEL` | 复用 WorkBuddy2API 网关 |
| `STT_MODEL` | faster-whisper 模型名，必须与预置目录一致 |
| `TTS_VOICE` | 音色，如 `zh-CN-XiaoxiaoNeural` / `zh-CN-YunxiNeural` |
| `EMBEDDER_MODEL` | `/models/bge-small-zh-v1.5`（挂载进记忆容器的本地路径） |

### 3.2 助手属性：`assistant.config.yaml`

人设、音色、识别语言、LLM 参数、记忆策略都集中在这一个文件里。
其中「人设」已同步到 Open WebUI 的模型预设 **小柯**（工作空间 → 模型 → 小柯 → 系统提示词）。

### 3.3 记忆 Filter

`openwebui/functions/mem0_memory.py` 已注册进 Open WebUI 并开启全局：

- `inlet`：每轮请求前调用 `POST http://memory:8100/search`，把 top-k 记忆拼进 system
- `outlet`：回复完成后用 `asyncio.create_task` 异步 `POST /add`，不阻塞播报

可在 管理面板 → 函数 → 长期记忆 (mem0) → Valves 中调整 `top_k`、`user_id`、开关。

## 4. 实测结果（RTX 2060 Super）

| 环节 | 耗时 | 备注 |
|---|---|---|
| STT（中文，1.5s 语音） | 1.2 ~ 1.6 s | large-v3，GPU 显存占用约 4.9 GB |
| 记忆检索 | 20 ~ 65 ms | 本地 bge-small-zh + Qdrant |
| LLM 首字 / 整句 | 0.9 ~ 1.7 s | `thinking: disabled` |
| TTS 合成 | 1.3 ~ 1.6 s | 单句，edge-tts |
| 记忆写入 | 2 ~ 3 s | **异步**，不阻塞回复 |
| 一轮完整对话（除播报） | 约 4 ~ 5 s | 首轮含冷启动约 8 s |

已真实跑通的链路（`scripts/e2e-test.ps1`，会通过宿主扬声器播报）：

1. 语音输入「我最喜欢的运动是游泳，周末常去西湖边跑步」
2. 识别 → 记忆检索 → LLM → TTS → **播报**
3. 跨轮提问「我最喜欢什么运动？」→ 检索到「游泳 / 西湖边跑步」→ 正确回答并**播报**
4. Open WebUI 内验证：`小柯` 回复「你最喜欢的运动是游泳。」（记忆注入生效，回复后 `POST /add` 已异步落库）

## 5. 重建 / 迁移时的初始化清单

镜像与模型准备好之后，下列初始化已经在本机做过；换机器时按顺序执行：

```powershell
# 1) 创建管理员（首个用户自动成为 admin）
POST http://127.0.0.1:3000/api/v1/auths/signup
{ "name": "Admin", "email": "admin@local.com", "password": "..." }

# 2) 注册记忆 Filter（用 /api/v1/auths/signin 拿 token）
POST http://127.0.0.1:3000/api/v1/functions/create
{ "id": "mem0_memory", "name": "长期记忆 (mem0)", "type": "filter",
  "meta": { "description": "..." }, "content": "<openwebui/functions/mem0_memory.py 的内容>" }

POST http://127.0.0.1:3000/api/v1/functions/id/mem0_memory/toggle
POST http://127.0.0.1:3000/api/v1/functions/id/mem0_memory/toggle/global

# 3) 创建人设模型
POST http://127.0.0.1:3000/api/v1/models/create
{ "id": "xiaoke", "name": "小柯", "base_model_id": "cn:deepseek-v4-flash",
  "params": { "system": "...", "temperature": 0.6 } }
```

## 6. 踩坑记录（都已修复）

1. **Docker Hub 拉取超时**：`python:3.11-slim` 改用 `docker.m.daocloud.io/library/python:3.11-slim` 后本地打 tag。
2. **容器直连 HuggingFace 被 TLS 重置**：宿主机可访问，改为「宿主机下载 → 挂载进容器」。
3. **transformers 5.x 报 `NameError: name 'nn' is not defined`**：钉死 `transformers==4.49.0` + `sentence-transformers==3.4.1`。
4. **mem0 2.x 接口变化**：`search`/`get_all` 必须用 `filters={"user_id": ...}`，`user_id=` 顶层参数会报错。
5. **speaches 0.8+ 要求模型卡片**：缓存目录里必须包含 `README.md`（含 `library_name: ctranslate2` 元数据）。
6. **speaches 无法在线安装模型**：预置 HF 缓存目录 + `HF_HUB_OFFLINE=1`，直接按模型 ID 调用即可。
7. **PowerShell 5.1 中文脚本乱码**：脚本必须保存为 **UTF-8 with BOM**；调用网关 JSON 要按 UTF-8 手动解码（响应不带 charset）。
8. **Open WebUI 调 TTS 返回 422**：它的请求里 `speed` 可能为 `null`，TTS 服务已改为宽松解析（`input`/`text` 都接受）。

## 7. 已知限制与下一步

- **浏览器交互**：目前是网页语音通话，需要打开页面；想要“喊一声就应”需要 ESP32 语音盒子（小智）或刷 Open-XiaoAI。
- **延迟**：一轮约 4~5 秒（STT+LLM+TTS）。下一步可做 TTS 流式播放（按句合成边播）、STT 换 medium/turbo 模型。
- **唤醒词**：网页端没有唤醒词；`assistant.config.yaml` 里的 `wake_word` 是为第二阶段预留。
- **安全**：服务只绑定 `127.0.0.1`；`.env` 含密钥，已被 `.gitignore` 排除。
