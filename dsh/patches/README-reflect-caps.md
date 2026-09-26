# reflect 令牌硬顶补丁（先生 2026-09-26 批准）

作用对象：`uv tool` 安装的 hindsight-api 包（升级会被覆盖，升级后重跑下面两步即可复原）
- `$SITE/hindsight_api/engine/reflect/tools.py`  → 单个工具结果 ≤20000 令牌；source_facts ≤2000 令牌（env 可覆盖：`HINDSIGHT_API_REFLECT_TOOL_MAX_TOKENS`、`HINDSIGHT_API_REFLECT_SOURCE_FACTS_MAX_TOKENS`）
- `$SITE/hindsight_api/engine/reflect/agent.py`  → 单轮历史 ≤60000 令牌硬顶（env 可覆盖：`HINDSIGHT_API_REFLECT_MAX_HISTORY_TOKENS`），并把超限告警写进日志

SITE=~/.local/share/uv/tools/hindsight-api/lib/python3.12/site-packages/hindsight_api/engine/reflect

重新应用：
```
cd "$SITE"
patch -p0 < ~/.files/dsh/patches/hindsight-reflect-tools-caps.patch
patch -p0 < ~/.files/dsh/patches/hindsight-reflect-agent-cap.patch
~/.local/share/uv/tools/hindsight-api/bin/python -m py_compile tools.py agent.py
launchctl kickstart -k gui/$(id -u)/com.user.hindsight.daemon
```

验证：`~/.local/share/uv/tools/hindsight-api/bin/python -c "import sys;sys.path.insert(0,'<site-packages>');from hindsight_api.engine.reflect.tools import _REFLECT_TOOL_MAX_TOKENS_HARD_CAP as C,_REFLECT_SOURCE_FACTS_HARD_CAP as S;print(C,S)"` → `20000 2000`
