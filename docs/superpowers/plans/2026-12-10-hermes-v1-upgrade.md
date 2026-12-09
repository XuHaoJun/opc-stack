# Hermes v1.0.0 Upgrade Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** 把 OPC stack 的 Hermes 從 v0.23.0 升到 v1.0.0：參謀長改成常駐 gateway 並以 Webapp 當手機備援通道，記憶 ingress 通用化成多管道，dashboard 降為觀察者。

**Architecture:** 能用上游原生機制就不寫 patch：Managed Scope、`--external-supervisor`、`HERMES_WEBAPP_DIST`、`_DASHBOARD_EMBEDDED_CHAT_ENABLED`。必須保留的 Hermes patch 把邏輯放進 **OPC 自己的新檔**，上游檔案裡只留一行 hook，讓 `--fuzz=0` 的 hunk 數降到最少。所有 Hermes patch 都先經過新的離線 harness，對著官方 v1.0.0 image 驗證，再進 image build；live 功能先在 `tests/fresh-install.sh` 的旁路 stack 驗過，最後才動現役 stack。

**Tech Stack:** docker compose、POSIX sh、Python 3.14 (Hermes)、Hermes v1.0.0、buzz-acp (Rust)、TencentDB Agent Memory、Tailscale serve。

**Spec:** `docs/superpowers/specs/2026-12-10-hermes-v1-upgrade-design.md` (每個 task 都以它為準；本計畫只寫 spec 沒決定的「怎麼做」)

## Global Constraints

- 客製只放 `patches/`；`upstream/` 只透過 `git checkout <tag>` 改變，永不手改 (AGENTS.md 不變量 7)。
- Hermes patch 一律 `patch -p1 --fuzz=0 --no-backup-if-mismatch`；新邏輯寫在 OPC 新檔 (`opc_*.py`)，上游檔只加 import + 一次呼叫。
- `patches/{buzz,hermes}/memory_tencentdb/` 兩份必須逐字相同 (`scripts/prepare.sh` 的 `check_identical_tree` 會擋)。
- Pin：上游 tag `v1.0.0`；官方參考 image `nousresearch/hermes-agent@sha256:0e964bd756f03328d591d12e5457259fdc494f014defc800dfe36798f9d392a8`。
- `OPC_CONFIG_VERSION=57` (兩個 entrypoint)；`OPC_CONFIG_VERSION_LEGACY=34` 不動。
- Webapp：容器內 `0.0.0.0:9120`；host 只發佈 `127.0.0.1:${HERMES_WEBAPP_PORT:-9120}`；`public_url` = `${HERMES_WEBAPP_PUBLIC_URL}`。
- env 旗標名 (全部只在 compose／wrapper 設，不進 image ENV)：`OPC_HERMES_GATEWAY_ATTACH_ONLY=1`、`OPC_HERMES_DASHBOARD_OBSERVER=1`。
- 記憶通用 namespace：`_meta.opc.memoryEvents`，event 欄位 `channel`／`principal`／`role`／`content`；Webapp 固定 `channel="webapp"`、`principal="owner"`；信任名單格式 `<channel>:<principal>`，裸 64-hex = `buzz:<hex>`。
- 不設 `HERMES_DASHBOARD_BASIC_AUTH_SECRET`；明文 dashboard 密碼不得進 gateway process env。
- frontdoor 的帳密**不**用 compose `:?`。
- 現役 stack 在 Task 11 之前**只讀**；所有 build 用 `IMAGE_PREFIX=opcv1`，live 驗證走 `tests/fresh-install.sh`。
- branch：`chore/hermes-v1.0.0`，不用 git worktree (AGENTS.md)。commit 訊息結尾加 `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>`。

## Review Focus

1. **冷開機競態**：frontdoor 剛起、gateway 還在 `starting` 時就到的 Buzz turn，必須等到 gateway 就緒並完成，不能失敗也不能另起 gateway → Task 5 (attach-only 等待) 與 Task 9 (`restart frontdoor` 後立刻送 turn)。
2. **Webapp client 偽造 provenance**：已登入的 Webapp client 在 `prompt.submit` 自帶 `memory_ingress` 或 `turn_author`，宣稱自己是 Buzz owner → 必須 `permission_denied`／不 capture → Task 4。
3. **session-token 登入冒充 owner**：agent 讀得到 `webapp/session-token`；用它登入送的 turn 不得寫進記憶 → Task 4 的單元測試與 Task 9 的 live 測試。
4. **既有 volume 的舊 config**：舊 `config.yaml` 裡已有 `kanban:`／`platforms:` 區塊，managed scope 必須在其上生效，而且 reconcile 不能再 append 第二塊 → Task 6 與 Task 9。
5. **監督者的 exit code**：gateway 因為已有 owner 而 exit 0，或因 `/restart` 而 exit 75 時，監督者不得空轉或停掉；exit 78 必須停住並告警 → Task 7。

---

## File Structure

| 檔案 | 動作 | 責任 |
|---|---|---|
| `tests/hermes-patches.sh` | 新 | 離線 harness：把 OPC 的 Hermes patch 疊到官方 v1.0.0 image 的原始碼上，跑 `tests/fixtures/hermes-unit/*.py` |
| `tests/fixtures/hermes-unit/` | 新 | harness 執行的單元測試 (每個 OPC 模組一檔) |
| `tests/fixtures/frontdoor-agent-git-golden.json` | 新 | 升版前 buzz-acp 給 agent 的 git 身分 (路徑正規化、去密鑰) |
| `patches/buzz/patches/hermes-acp-memory-ingress.patch` | 改 | 移植到 v1.0；加上 Webapp 蓋章 hook |
| `patches/buzz/patches/hermes-opc-gateway-guards.patch` | 新 | observer seam + attach-only hook |
| `patches/buzz/patches/hermes-native-{shared-home,tui}.patch` | 刪 | |
| `gateway/opc_memory_stamp.py`、`hermes_cli/opc_guards.py` | 新 (patch 內的新檔) | OPC 邏輯本體 |
| `patches/{buzz,hermes}/memory_tencentdb/ingress.py`、`__init__.py` | 改 | 多管道 projection 與名單解析 |
| `patches/hermes/managed-config.yaml`、`patches/buzz/managed-config.yaml` | 新 | 兩個 image 的 `/etc/hermes/config.yaml` |
| `patches/hermes/Dockerfile` | 改 | 對齊上游 v1.0.0 (pnpm 等)、managed scope、移除 native |
| `patches/buzz/Dockerfile` | 改 | v1.0.0 clone、webapp stage、managed scope、helper symlink、移除 native |
| `patches/buzz/opc-agent-gitconfig.sh` | 新 | 由 `.agent.nsec` 產生 agent git config 檔 |
| `patches/buzz/opc-gateway-supervisor.sh` | 新 | 常駐 gateway 的監督者 |
| `patches/buzz/frontdoor-entrypoint.sh`、`patches/buzz/opc-hermes-acp.sh`、`patches/hermes/hermes-entrypoint.sh` | 改 | 版本、seed 精簡、啟動監督者、attach-only |
| `docker-compose.yml`、`.env.example` | 改 | port、env |
| `tests/webapp.sh` | 新 | live gate：Webapp／監督／單一 gateway／env golden／無平台 |
| `tests/scientist.sh`、`tests/memory-ingress.sh`、`tests/memory-scope.sh`、`tests/upgrade-preflight.sh`、`scripts/upgrade-preflight.sh`、`scripts/upgrade.sh` | 改 | |
| `tests/fixtures/hermes-native-*.py` | 刪 | |
| `AGENTS.md`、`SETUP.md`、`docs/agents/hermes-runtime.md`、`.claude/skills/upgrade-opc-stack/references/risk-checklist.md` | 改 | 文件 |

### Hermes patch 工作流程 (Task 2、4、5 共用)

```sh
W=$(mktemp -d); git -C upstream/hermes archive v1.0.0 | tar -x -C "$W"
git -C "$W" init -q && git -C "$W" add -A && git -C "$W" commit -qm base
# 套用現有 patch（失敗的 hunk 手動移植）→ 編輯 → 重新產生：
git -C "$W" add -A && git -C "$W" diff --cached base -- . > patches/buzz/patches/<name>.patch
```

產生的 patch 必須能在乾淨的 v1.0.0 樹上以 `--fuzz=0` 套用。harness 會驗證這件事。

---

### Task 1: 記錄升版前的 agent git 身分 (golden)

**Files:**
- Create: `tests/fixtures/frontdoor-agent-git-golden.json`

**Interfaces:**
- Produces: JSON `{"env": {"BUZZ_OUTPUT_FORMAT": "agent", "HERMES_ACP_SKIP_CONFIGURED_MCP": "1", "GIT_TERMINAL_PROMPT": "0", "BUZZ_GIT_IDENTITY": "agent"}, "git_config": [[key, value], ...]}`。key 依 `GIT_CONFIG_KEY_n` 的順序排列；value 中的暫存目錄路徑換成 `<KEYDIR>`，hex pubkey 保留 (它是公開身分)。Task 7 與 Task 9 讀這份檔。

- [ ] **Step 1：從現役 frontdoor 的 `hermes acp` process 讀環境 (只讀，root exec)**

Run:
```sh
docker compose exec -T frontdoor sh -c 'pid=$(pgrep -f "hermes acp" | head -1); tr "\0" "\n" < /proc/$pid/environ' \
 | grep -E '^(GIT_CONFIG_(COUNT|KEY_[0-9]+|VALUE_[0-9]+)|BUZZ_OUTPUT_FORMAT|HERMES_ACP_SKIP_CONFIGURED_MCP|GIT_TERMINAL_PROMPT|BUZZ_GIT_IDENTITY)='
```
Expected：`GIT_CONFIG_COUNT` ≥ 9，key 包含 `user.name`、`user.email`、`gpg.format`、`gpg.x509.program`、`commit.gpgSign`、`tag.gpgSign`、`user.signingkey`、`nostr.keyfile`、`credential.<relay>/git.helper`。**這條 grep 不會印出 `BUZZ_PRIVATE_KEY`。**

- [ ] **Step 2：寫成 golden**：把 `/tmp/buzz-acp-git-*` 換成 `<KEYDIR>`，存成上面的 JSON 格式；`git diff` 確認檔案裡沒有任何 64-hex 以外的祕密 (`grep -E 'nsec|PRIVATE' tests/fixtures/frontdoor-agent-git-golden.json` 沒有輸出)。

- [ ] **Step 3：Commit**
```bash
git add tests/fixtures/frontdoor-agent-git-golden.json
git commit -m "test(frontdoor): record pre-v1 agent git identity golden"
```

---

### Task 2: 離線 patch harness + 移植 memory ingress patch

**Files:**
- Create: `tests/hermes-patches.sh`、`tests/fixtures/hermes-unit/test_memory_ingress_port.py`
- Modify: `patches/buzz/patches/hermes-acp-memory-ingress.patch`、`tests/fixtures/hermes-gateway-memory-ingress.py`

**Interfaces:**
- Produces: `tests/hermes-patches.sh [--patch <file>]... [--unit <glob>]`。預設套用 `patches/buzz/patches/hermes-*.patch` (依檔名排序)，跑 `tests/fixtures/hermes-unit/test_*.py`。exit 0 = 全部 apply 成功且單元測試通過，exit 1 = 任何失敗。image 由 `OPC_HERMES_REF_IMAGE` 指定，預設是 Global Constraints 的 digest。
- 實作：`docker run --rm --network none --entrypoint sh -v <repo>:/repo:ro $IMG -c 'cp -a /opt/hermes /tmp/h && cd /tmp/h && for p in …; do patch -p1 --fuzz=0 --no-backup-if-mismatch < $p || exit 1; done && for t in …; do HERMES_HOME=$(mktemp -d) .venv/bin/python -I $t || exit 1; done'`。

- [ ] **Step 1：寫 harness 與第一個單元測試** `test_memory_ingress_port.py`，斷言以下幾點：
  - `from gateway.session_cli_turn import _SUBMIT_FIELDS` 包含 `'memory_ingress'`；
  - `admit_cli_turn({'memory_ingress': [{'buzz': {}}]})` 回傳 `{'cli_turn_v1': {'memory_ingress': [{'buzz': {}}]}}`；
  - `admit_cli_turn({'memory_ingress': 'x'})` 拋出 `persistence.core.errors.AuthorityRefusal`，`.reason == 'invalid_params'`；
  - `inspect.signature(agent.memory_manager.MemoryManager.sync_all)` 含 `memory_ingress` 參數。

- [ ] **Step 2：在未移植的 patch 上跑**
Run: `tests/hermes-patches.sh --patch patches/buzz/patches/hermes-acp-memory-ingress.patch`
Expected: FAIL，訊息是 hunk 失敗 (`session_cli_turn.py`／`session_controls.py` 等 6 個 hunk)。

- [ ] **Step 3：照「Hermes patch 工作流程」移植**：`hermes_state_runtime.RuntimeStoreError` → `persistence.core.errors.AuthorityRefusal`；`list_session_admissions(db, …)` → `persistence.sqlite.authority._admission_store.list_session_admissions(holder, …)`；`session_controls.submission()` 的 forbidden 集合加 `'memory_ingress'`，並保留「`not self.native_owner` → `AuthorityRefusal('permission_denied')`」。行為與 v0.23 版相同。

- [ ] **Step 4：跑 harness**
Run: `tests/hermes-patches.sh --patch patches/buzz/patches/hermes-acp-memory-ingress.patch`
Expected: PASS。

- [ ] **Step 5：同步 `tests/fixtures/hermes-gateway-memory-ingress.py` 的 import** (`from persistence.sqlite.authority._admission_store import list_session_admissions`)。它是 live fixture，在 Task 9 執行。

- [ ] **Step 6：Commit**
```bash
git add tests/hermes-patches.sh tests/fixtures/hermes-unit patches/buzz/patches/hermes-acp-memory-ingress.patch tests/fixtures/hermes-gateway-memory-ingress.py
git commit -m "build(hermes): port memory ingress patch to v1.0.0 with offline harness"
```

---

### Task 3: 記憶 plugin 的多管道 projection

**Files:**
- Modify: `patches/hermes/memory_tencentdb/ingress.py`、`patches/hermes/memory_tencentdb/__init__.py` (改完複製到 `patches/buzz/memory_tencentdb/`)
- Test: `tests/memory-ingress.sh` (在既有的 `python3 - <<'PY' || fail "ingress projector failed a case"` 區塊旁新增一段)

**Interfaces:**
- Produces:
  - `parse_trusted_writers(raw: str) -> Set[str]`：逗號分隔、去空白、小寫。裸 64-hex → `"buzz:<hex>"`；`<channel>:<principal>` 原樣保留 (channel 必須是 `[a-z][a-z0-9_-]*`)；其他格式丟掉並由呼叫端記 warning。
  - `project(metas: List[Any], trusted_writers: Set[str]) -> Projection`：簽名不變；同時讀 `_meta.buzz.memoryEvents` (channel=`buzz`、principal=`authorPubkey` 正規化後的 hex) 與 `_meta.opc.memoryEvents` (欄位 `channel`、`principal`、`role`、`content`)。比對 key = `f"{channel}:{principal}"`。drop reason 沿用既有值，新增 `"no-principal"` (opc event 缺 channel 或 principal)。
  - `Drop` 新增 `channel: Optional[str] = None`。
- `__init__.py` 的 `self._trusted_writers` 改用 `parse_trusted_writers`。名單為空時的 warning 文字補上 `webapp:owner` 的寫法。

- [ ] **Step 1：寫失敗的測試** (新增在 `tests/memory-ingress.sh`)：
```python
from ingress import parse_trusted_writers, project
H = "a" * 64
assert parse_trusted_writers(f"{H.upper()}, webapp:owner,bad entry") == {f"buzz:{H}", "webapp:owner"}
buzz = [{"buzz": {"memoryEvents": [{"authorPubkey": H, "role": "trigger", "content": "b1"}]}}]
web = [{"opc": {"memoryEvents": [{"channel": "webapp", "principal": "owner", "role": "trigger", "content": "w1"}]}}]
assert project(buzz, {f"buzz:{H}"}).capture == "b1"            # 向後相容
assert project(web, {"webapp:owner"}).capture == "w1"
assert project(web, {f"buzz:{H}"}).capture is None              # 沒有授權 webapp
assert project(web, {"buzz:owner"}).capture is None             # 跨 channel 不冒用
spoof = [{"opc": {"memoryEvents": [{"channel": "buzz", "principal": H, "role": "trigger", "content": "x"}]}}]
assert project(spoof, {f"buzz:{H}"}).capture == "x"             # opc namespace 宣稱 buzz：由 Task 4 的閘擋在 gateway 入口，plugin 這層不另外判斷
assert project([{"opc": {"memoryEvents": [{"role": "trigger", "content": "y"}]}}], {"webapp:owner"}).drops[0].reason == "no-principal"
```
- [ ] **Step 2：Run** `tests/memory-ingress.sh`；Expected：FAIL (`parse_trusted_writers` 不存在)。
- [ ] **Step 3：實作** 上述兩個函式，並同步 `__init__.py`。
- [ ] **Step 4：複製到 buzz**：`cp patches/hermes/memory_tencentdb/{ingress,__init__}.py patches/buzz/memory_tencentdb/`；Run `tests/memory-ingress.sh && scripts/prepare.sh`；Expected：全部 `ok`，prepare 沒有 drift 錯誤。
- [ ] **Step 5：Commit** `feat(memory): channel-qualified trusted writers and opc memoryEvents namespace`

---

### Task 4: Webapp turn 的記憶蓋章 (gateway 端)

**Files:**
- Modify: `patches/buzz/patches/hermes-acp-memory-ingress.patch` (新增檔 `gateway/opc_memory_stamp.py`；在 `session_controls.AuthorityConnection.submission()` 加一次呼叫)
- Test: `tests/fixtures/hermes-unit/test_opc_memory_stamp.py`

**Interfaces:**
- Consumes: Task 3 的 `_meta.opc.memoryEvents` 格式。
- Produces: `gateway/opc_memory_stamp.py::stamp(identity: dict, native_owner: bool, params: dict) -> Optional[list[dict]]`。只有當 `native_owner is False`、`identity.get("provider") == "basic"`、`params` 裡沒有 `memory_ingress`、`params["text"]` 是非空 str 時，才回傳 `[{"opc": {"memoryEvents": [{"channel": "webapp", "principal": "owner", "role": "trigger", "content": params["text"]}]}}]`；其他情況回 `None`。
- `submission()` 的 hook：在既有的 `native_owner` 閘**之後**執行 `if (s := stamp(self._identity, self.native_owner, params)) is not None: payload['memory_ingress'] = s` (`payload` 經 `submit_cli_turn_fields` 組好之後)。client 自帶的 `memory_ingress` 仍由既有閘以 `permission_denied` 拒絕；client 自帶的 `turn_author` 不影響蓋章。

- [ ] **Step 1：寫失敗的測試** `test_opc_memory_stamp.py`：
  - provider `"basic"` + `native_owner=False` + `{"text": "hi"}` → 回傳 Interfaces 的那個結構，content 為 `"hi"`；
  - provider `"session-token"`、`"server-internal"`、`"local"`、缺 provider → `None`；
  - `native_owner=True` → `None`；
  - `{"text": ""}`、`{"text": None}` → `None`；
  - `{"text": "hi", "memory_ingress": []}` → `None`；
  - `{"text": "hi", "turn_author": {"id": "x"}}` 搭配 basic → 照常蓋章，principal 仍是 `"owner"`。
- [ ] **Step 2：Run** `tests/hermes-patches.sh --unit 'test_opc_memory_stamp*'`；Expected：FAIL (`ModuleNotFoundError: gateway.opc_memory_stamp`)。
- [ ] **Step 3：實作** 並重新產生 patch (工作流程同上)。在 live 驗證 (Task 9) 確認瀏覽器 Webapp 連線的 `identity["provider"]` 確實是 `"basic"`；若不是，修正 `stamp` 的判斷條件並更新本測試。
- [ ] **Step 4：Run** `tests/hermes-patches.sh`；Expected：PASS (包含 Task 2 的測試)。
- [ ] **Step 5：Commit** `feat(hermes): stamp webapp basic-login turns with opc memory provenance`

---

### Task 5: observer 與 attach-only guards patch

**Files:**
- Create: `patches/buzz/patches/hermes-opc-gateway-guards.patch` (新檔 `hermes_cli/opc_guards.py`；hook 放在 `hermes_cli/web_server.py`、`hermes_cli/web_server_session_relay.py::start_session_relay`、`hermes_cli/gateway_runtime.py::ensure_gateway_runtime`)
- Test: `tests/fixtures/hermes-unit/test_opc_guards.py`

**Interfaces:**
- Produces (`hermes_cli/opc_guards.py`)：
  - `observer() -> bool` = `os.environ.get("OPC_HERMES_DASHBOARD_OBSERVER") == "1"`
  - `attach_only() -> bool` = `os.environ.get("OPC_HERMES_GATEWAY_ATTACH_ONLY") == "1"`
  - `attach_wait(profile_home, timeout: float | None) -> GatewayDiscovery`：輪詢 `discover_gateway_endpoint(profile_home, …)`，直到狀態 attachable，或不在 `{"starting", "draining"}`，或超時 (預設 60s，每 0.5s 一次)；永遠不 spawn，也不呼叫 `_observe_replacing_stale`／`_upgrade_sessions_only`。
- Hooks：
  - `web_server.py`：`_DASHBOARD_EMBEDDED_CHAT_ENABLED = not opc_guards.observer()`；
  - `start_session_relay()` 開頭：`if opc_guards.observer(): return None`；
  - `ensure_gateway_runtime()` 函式第一行：`if opc_guards.attach_only(): return opc_guards.attach_wait(profile_home, timeout)`。

- [ ] **Step 1：寫失敗的測試** `test_opc_guards.py` (在 harness 的空 `HERMES_HOME` 下跑)：
  - 沒設 env 時：`observer()` 與 `attach_only()` 都是 False，`web_server._DASHBOARD_EMBEDDED_CHAT_ENABLED is True`；
  - 設 `OPC_HERMES_GATEWAY_ATTACH_ONLY=1` 後，`ensure_gateway_runtime(home, timeout=1.0)` 在 ≤3 秒內回傳，`attachable(result) is False`，結束後 `home` 下沒有 gateway lock 或 pid 檔，`pgrep -f "gateway run"` 為空；
  - 以 monkeypatch 讓 `discover_gateway_endpoint` 依序回 `starting`、`starting`、`ready`：`attach_wait` 回傳 `ready`，呼叫次數為 3；
  - 以子程序重新 import 並設 `OPC_HERMES_DASHBOARD_OBSERVER=1`：`_DASHBOARD_EMBEDDED_CHAT_ENABLED is False`，`start_session_relay(app_stub)` 回 `None`。
- [ ] **Step 2：Run** `tests/hermes-patches.sh --unit 'test_opc_guards*'`；Expected：FAIL。
- [ ] **Step 3：實作** 並產生 patch。
- [ ] **Step 4：Run** `tests/hermes-patches.sh`；Expected：PASS。
- [ ] **Step 5：Commit** `feat(hermes): observer dashboard and attach-only gateway guards`

---

### Task 6: hermes image 對齊 v1.0.0

**Files:**
- Modify: `upstream/hermes` (checkout `v1.0.0`)、`patches/hermes/Dockerfile`、`patches/hermes/hermes-entrypoint.sh`、`scripts/upgrade-preflight.sh`、`tests/upgrade-preflight.sh`、`tests/scientist.sh:402-405`
- Create: `patches/hermes/managed-config.yaml`
- Delete: `patches/buzz/patches/hermes-native-shared-home.patch`、`patches/buzz/patches/hermes-native-tui.patch`、`tests/fixtures/hermes-native-shared-home.py`、`tests/fixtures/hermes-native-relay.py`

**Interfaces:**
- Produces: `opcv1/hermes:local` image，含 `/etc/hermes/config.yaml`。內容如下 (若 list merge 實測不是覆寫語意，`agent.disabled_toolsets` 留在 entrypoint seed，其餘照放)：
```yaml
security: {allow_lazy_installs: false}
agent: {disabled_toolsets: [kanban]}
kanban: {dispatch_in_gateway: false, review_dispatch: false, auto_decompose: false}
platforms: {buzz: {enabled: false}}
```
- 注意：hermes image 經 `FROM ${BUZZ_IMAGE} AS buzz-cli` 從 frontdoor image 的 `/tmp/` 取 patch，所以 build 順序是 frontdoor → hermes (Task 7 要把 guards patch 也 COPY 進 frontdoor 的 `/tmp/`)。

- [ ] **Step 1：checkout 並看出差異**：`git -C upstream/hermes checkout -q v1.0.0 && git -C upstream/hermes diff v0.23.0 v1.0.0 -- Dockerfile docker/`。照這份 diff 同步 `patches/hermes/Dockerfile`：
  - `frontend_build`／`webapp_build` 改成 pnpm (`pnpm-lock.yaml pnpm-workspace.yaml .npmrc`，用上游的 `pm.ensure("pnpm")` 那一行，`node-deps*.mjs`、`pnpm-lock.mjs`)；
  - `python_deps` 補 `setup.py` 與 `--extra matrix-e2ee`；
  - `useradd` 後寫 `/etc/hermes/build-uid`；
  - typescript 改走 `/opt/products/typescript`；
  - 刪除第 319–320 行 (native-tui) 與第 390–393 行裡的兩個 native patch，改套 `hermes-opc-gateway-guards.patch`；
  - 刪除 `ENV OPC_HERMES_SHARED_NATIVE=1`；
  - `image-provenance.json` 的版本改成 `"1.0.0"`、`HERMES_GIT_SHA` 改成 v1.0.0 commit `2e0157dd930767521e3f9ed1a7f61a7b59a0576d`；
  - `COPY opc/managed-config.yaml /etc/hermes/config.yaml` (0444, root)。
- [ ] **Step 2：entrypoint**：`OPC_CONFIG_VERSION=57`。從第 190–200 行與第 476–486 行的 seed 拿掉已移進 managed scope 的 key (`security`、`kanban`，以及視 list 實測結果決定 `agent.disabled_toolsets`)。對照上游 `hermes_cli/container_boot.py::_strip_container_argv_prefix` 檢查 `opc_is_dashboard_container`：我們的 argv 不含 python launcher，若邏輯等價就只在註解記下已比對的上游版本。
- [ ] **Step 3：preflight**：`scripts/upgrade-preflight.sh` 第 306–331 行兩個 native probe，改成對 `hermes-opc-gateway-guards.patch` 的 apply probe (finding 文字：`gateway guards patch does NOT apply at $TAG — dashboard observer/attach-only would break`)；`tests/upgrade-preflight.sh` 第 192 行一帶的 fixture 同步。`tests/scientist.sh` 第 402–405 行刪掉，改成一列 `check "dashboard is observer-only" sh -c 'docker compose exec -T hermes-dashboard sh -c "[ \"\$OPC_HERMES_DASHBOARD_OBSERVER\" = 1 ]" && ! docker compose exec -T hermes-dashboard pgrep -f "gateway run"'`。
- [ ] **Step 4：Run**
  - `tests/hermes-patches.sh` → PASS；
  - `tests/upgrade-preflight.sh` → PASS；
  - `scripts/upgrade-preflight.sh hermes v1.0.0` → 只剩 `_config_version`、`container_boot` 這類已處理過的提示，沒有 patch apply 失敗。
- [ ] **Step 5：Commit** (含 submodule pointer) `build(hermes): align image with v1.0.0, managed scope, drop native transport`

---

### Task 7: frontdoor image：v1.0.0、Webapp、監督者、agent git 身分

**Files:**
- Modify: `patches/buzz/Dockerfile:302-360`、`patches/buzz/frontdoor-entrypoint.sh`、`patches/buzz/opc-hermes-acp.sh`、`scripts/upgrade.sh:115-135`
- Create: `patches/buzz/managed-config.yaml`、`patches/buzz/opc-agent-gitconfig.sh`、`patches/buzz/opc-gateway-supervisor.sh`
- Test: `tests/frontdoor-units.sh` (新，離線，在 `opcv1/frontdoor:local` 內跑)

**Interfaces:**
- Consumes: Task 1 的 golden；Task 5 的 `OPC_HERMES_GATEWAY_ATTACH_ONLY`。
- Produces:
  - **`managed-config.yaml`**：Task 6 的四個區塊，加上
    ```yaml
    webapp: {enabled: true, host: 0.0.0.0, port: 9120, public_url: "${HERMES_WEBAPP_PUBLIC_URL}"}
    dashboard: {basic_auth: {username: "${HERMES_DASHBOARD_BASIC_AUTH_USERNAME}", password_hash: "${HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH}"}}
    ```
  - **`opc-agent-gitconfig.sh <home> <relay_url>`**：在 `<home>/.opc/git/` (0700) 寫 `nostr.key` (0600，內容是 `.agent.nsec` 解出的 hex secret，比照 buzz-acp `write_keyfile_atomic`) 與 `config` (0600)。`config` 的 key／value 等於 golden 的 `git_config`，只是 `<KEYDIR>` 換成 `<home>/.opc/git`。印出應 export 的 `GIT_CONFIG_GLOBAL=<home>/.opc/git/config`。冪等。
  - **image**：`/usr/local/libexec/opc-git/{git-credential-nostr,git-sign-nostr}` 兩個 symlink 指向 `/usr/local/bin/buzz-acp`，並把這個目錄加進 gateway 的 PATH 前綴。
  - **`opc-gateway-supervisor.sh`**：先清掉 `BUZZ_PRIVATE_KEY BUZZ_RELAY_URL NOSTR_PRIVATE_KEY GIT_CONFIG_PARAMETERS HERMES_DASHBOARD_BASIC_AUTH_PASSWORD OPC_HERMES_GATEWAY_ATTACH_ONLY` 與所有 `GIT_CONFIG_*`；再 export `BUZZ_OUTPUT_FORMAT=agent HERMES_ACP_SKIP_CONFIGURED_MCP=1 GIT_TERMINAL_PROMPT=0 BUZZ_GIT_IDENTITY=agent HERMES_DISABLE_LAZY_INSTALLS=1` 與 `GIT_CONFIG_GLOBAL`。迴圈執行 `/usr/local/libexec/hermes gateway run --external-supervisor`。退出碼處理：75 → 立即重跑；78 → 印 `[gateway-supervisor] FATAL exit 78` 並停止迴圈 (不讓容器跟著退出)；0 與其他 → 退避 1、2、4…最多 30s 後重跑。同一時間只會有一個子程序。
  - **`frontdoor-entrypoint.sh`**：在 `exec buzz-acp` 之前：
    - 若 `HERMES_DASHBOARD_PASSWORD` 非空，以 `/opt/hermes-src/.venv/bin/python -c 'import os; from plugins.dashboard_auth.basic import hash_password; print(hash_password(os.environ["HERMES_DASHBOARD_PASSWORD"]))'` 算出 hash (這是上游公開函式；每次開機 salt 不同，等於每次重啟都登出，與「不設 secret」的取捨一致)，export 成 `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH`，再 `unset` 明文；
    - 執行 `opc-agent-gitconfig.sh`；
    - 以 `setsid` 在背景啟動監督者。
  - **`opc-hermes-acp.sh`**：`export OPC_HERMES_GATEWAY_ATTACH_ONLY=1`。
- 拿掉 frontdoor seed 中已移進 managed scope 的 key (與 Task 6 Step 2 同一套規則)，`OPC_CONFIG_VERSION=57`。

- [ ] **Step 1：寫失敗的離線測試** `tests/frontdoor-units.sh`：
  1. 在臨時 home 放一把測試 nsec，執行 `opc-agent-gitconfig.sh`，然後跑 `git config --file <home>/.opc/git/config --list`。結果 (`nostr.keyfile` 正規化成 `<KEYDIR>`，pubkey 換成測試 key 的 hex) 的 key 序列等於 golden，權限為 0600／0700；
  2. 用假的 `hermes` 腳本依序 `exit 0`、`exit 75`、`exit 78`：監督者共執行 3 次後停止，log 出現 `FATAL exit 78`；
  3. 監督者啟動的子程序 env 不含 `BUZZ_PRIVATE_KEY`、`HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`、`OPC_HERMES_GATEWAY_ATTACH_ONLY`，並含 `BUZZ_OUTPUT_FORMAT=agent`。
- [ ] **Step 2：Run** `tests/frontdoor-units.sh`；Expected：FAIL (腳本不存在)。
- [ ] **Step 3：Dockerfile**：
  - clone 改成 `--branch v1.0.0`，`--base-version`／`--display-version`／`image-provenance` 改成 `1.0.0`；
  - `scripts/upgrade.sh` 第 132 行的 sed 一起改這三處 (版本號取自 `TAG` 去掉 `v`)；
  - 拆出 stage `hermes-src` (clone + patch)。新增 stage `hermes-webapp`：FROM `hermes-src`，用 pm 裝 node 與 pnpm 後執行 `node apps/desktop/scripts/build-webapp.mjs --deps-only && node apps/desktop/scripts/build-webapp.mjs`；
  - frontdoor stage `COPY --from=hermes-webapp /opt/hermes-src/apps/desktop/dist-webapp /opt/hermes-webapp`，並設 `ENV HERMES_WEBAPP_DIST=/opt/hermes-webapp`；
  - 套用 patch 改成 `hermes-acp-memory-ingress.patch` + `hermes-opc-gateway-guards.patch`，兩者都 COPY 到 `/tmp/` 給 hermes image 用；
  - 刪除 `OPC_HERMES_SHARED_NATIVE=1`；
  - COPY managed scope 檔、兩個新腳本、helper symlink。
- [ ] **Step 4：實作** 兩個腳本與 entrypoint 的改動。
- [ ] **Step 5：Build 並跑測試**
Run: `scripts/prepare.sh && IMAGE_PREFIX=opcv1 docker compose build frontdoor hermes && OPC_IMAGE=opcv1/frontdoor:local tests/frontdoor-units.sh`
Expected：兩個 image build 成功，測試全部 `ok`。
- [ ] **Step 6：Commit** `feat(frontdoor): resident chief gateway with webapp, supervisor and agent git identity`

---

### Task 8: compose 與 `.env`

**Files:**
- Modify: `docker-compose.yml` (`buzz` ports、`frontdoor` env、`hermes-dashboard` env)、`.env.example`

**Interfaces:**
- `buzz.ports` 加 `"127.0.0.1:${HERMES_WEBAPP_PORT:-9120}:9120"`，並在註解說明為什麼是 loopback (引用 compose 第 846 行一帶的開機競態)。
- `frontdoor.environment` 加：
  - `HERMES_DASHBOARD_BASIC_AUTH_USERNAME: ${HERMES_DASHBOARD_USERNAME:-}`
  - `HERMES_DASHBOARD_PASSWORD: ${HERMES_DASHBOARD_PASSWORD:-}` (只給 entrypoint 算 hash 用)
  - `HERMES_WEBAPP_PUBLIC_URL: ${HERMES_WEBAPP_PUBLIC_URL:-}`
  - `MEMORY_TRUSTED_WRITERS` 的值改成 `${MEMORY_TRUSTED_WRITERS:-${BUZZ_ACP_AGENT_OWNER:-}},webapp:owner` (保留既有的 owner 預設)。
- `hermes-dashboard.environment` 加 `OPC_HERMES_DASHBOARD_OBSERVER: "1"` 與 `OPC_HERMES_GATEWAY_ATTACH_ONLY: "1"`。
- `.env.example` 新增 `HERMES_WEBAPP_PORT`、`HERMES_WEBAPP_PUBLIC_URL`，註解寫明 `tailscale serve` 的用法 (指令見 Task 10 的 SETUP)。

- [ ] **Step 1：** 改 compose 與 `.env.example`。
- [ ] **Step 2：** Run `docker compose config -q && docker compose config | grep -A2 '9120'`；Expected：沒有錯誤，發佈的是 `host_ip: 127.0.0.1`。
- [ ] **Step 3：** Run `HERMES_DASHBOARD_USERNAME= HERMES_DASHBOARD_PASSWORD= docker compose config -q frontdoor`；Expected：成功 (frontdoor 不因缺帳密而擋)。
- [ ] **Step 4：Commit** `feat(compose): publish chief webapp on loopback, observer dashboard env`

---

### Task 9: live gates (旁路 stack)

**Files:**
- Create: `tests/webapp.sh`
- Modify: `tests/memory-scope.sh`

**Interfaces:**
- `tests/webapp.sh` 沿用 `tests/memory-scope.sh` 的 `pass`／`fail`／`skip` 與 `opc_load_env` 慣例；Webapp 的 base URL 取 `http://127.0.0.1:${HERMES_WEBAPP_PORT:-9120}`。

- [ ] **Step 1：寫 `tests/webapp.sh`，每一列一個 check**：
  1. 未登入：`/` 302、`/api/sessions` 401、`/api/ws` 403；
  2. 錯密碼 `/auth/password-login` 401，對密碼 200 並拿到 cookie；
  3. 帶 cookie 經 `/api/ws` 建 session、`prompt.submit` 一則 `"opc webapp gate <uuid>"`，收到 assistant 回覆，而且這個 session id 出現在 dashboard `/api/sessions` (用 dashboard 帳密登入 9119)；
  4. frontdoor 內 `pgrep -fc "gateway run"` 等於 1，而且它的 parent 是 `opc-gateway-supervisor.sh`；
  5. `kill` 那個 gateway 後，10 秒內新的 gateway 出現，check 1 再次通過；
  6. `docker compose restart frontdoor` 後立刻送一則 Buzz 測試訊息 (重用 `tests/memory-scope.sh` 的送訊方法)，收到回覆，而且 `pgrep -fc "gateway run"` 仍是 1；
  7. 讀 gateway 的 `/proc/<pid>/environ`：不含 `BUZZ_PRIVATE_KEY`、`HERMES_DASHBOARD_BASIC_AUTH_PASSWORD`、`NOSTR_PRIVATE_KEY`、`GIT_CONFIG_PARAMETERS`；`GIT_CONFIG_GLOBAL` 指向的檔案經正規化後等於 golden；
  8. frontdoor gateway log 沒有 `platforms__buzz`，而且 `/api/status` 的 `components.platforms.connected == 0`；
  9. `ss -ltn` 在 host 上 9120 只出現 `127.0.0.1`；
  10. 在 dashboard 容器：`/api/ws` 回 403 或 404，`pgrep -f "gateway run"` 為空；
  11. `curl` 一個帶 `memory_ingress` 的 `prompt.submit` 到 Webapp `/api/ws`：回應 `permission_denied`；
  12. 帶 session-token (從 frontdoor 讀 `webapp/session-token`) 登入，送出的 turn 不出現在 TencentDB L0 (查法同 Step 2)。
  13. fail closed：以 `HERMES_DASHBOARD_USERNAME= HERMES_DASHBOARD_PASSWORD= docker compose up -d frontdoor` 重建後，`/api/status` 顯示 Webapp 不可用 (或 9120 沒有 listener)，Buzz 測試訊息照常收到回覆；結束後以原 `.env` 重建還原。
  14. managed scope 生效：在 frontdoor home 的 `config.yaml` 手動寫入 `kanban: {dispatch_in_gateway: true}` 與 `platforms: {buzz: {enabled: true}}`，重啟 gateway 後 `hermes config show` (uid 10000) 的有效值仍是 `false`；每個 profile 的 `grep -c '^platforms:' config.yaml` 都 ≤ 1；結束後還原該檔。
- [ ] **Step 2：擴充 `tests/memory-scope.sh`**：check 3 那個 basic 登入 turn 的內容出現在 TencentDB L0 (查詢方式比照該檔既有的 L0 斷言)；同一個 session 中由 `/loop`／cron 類觸發的 turn 不出現。
- [ ] **Step 3：在旁路 stack 跑**
Run: `tests/fresh-install.sh` (它會用 +1000 的 port 與獨立 compose project 跑 setup 與 gates)，接著對該 project 跑 `tests/webapp.sh tests/memory-scope.sh tests/memory-ingress.sh tests/scientist.sh tests/connectivity.sh tests/migrations.sh hermes`。
Expected：全部 `ok`。check 3 確認 `identity["provider"] == "basic"` (Task 4 的假設)；若不成立，回 Task 4 修正後重跑。
- [ ] **Step 4：Commit** `test: live gates for chief webapp, supervisor and multi-channel memory`

---

### Task 10: 文件

**Files:**
- Modify: `AGENTS.md`、`SETUP.md`、`docs/agents/hermes-runtime.md`、`.claude/skills/upgrade-opc-stack/references/risk-checklist.md`

- [ ] **Step 1：** 依 spec §11 更新內容。SETUP.md 的手機備援一節固定寫：
```sh
# host，一次性；Buzz relay 已用同一套 tailscale serve
tailscale serve --bg --https=8443 http://127.0.0.1:9120
# .env
HERMES_WEBAPP_PUBLIC_URL=https://<machine>.<tailnet>.ts.net:8443
docker compose up -d frontdoor
```
hermes-runtime.md 要寫入以下段落：
- Webapp 威脅模型 (防不了參謀長本身)；
- cron ticker 會觸發；
- managed scope 的 list merge 實測結論 (Task 6)；
- 2026-10-26 至 12-05 的潛伏 Buzz adapter 事件；
- dashboard 待淘汰與 #160209 D3；
- 維護成本標記：memory patch 高、guards patch 中。

risk-checklist 的 Hermes 一節加上：`tests/hermes-patches.sh`、`tests/webapp.sh`、「連線平台數 = 0」、每次升版檢查 #160209。
- [ ] **Step 2：** Run `tests/memory-ingress.sh && tests/upgrade-preflight.sh` (兩者會 grep 部分文件)；Expected：PASS。
- [ ] **Step 3：Commit** `docs: Hermes v1 runtime model, webapp backup channel, maintenance notes`

---

### Task 11: 現役 stack 升版 (upgrade-opc-stack skill)

這是唯一動到現役 stack 的 task。**每一步之前都要先徵得使用者同意。**

- [ ] **Step 1：** 照 skill 第 1 步記錄現況：`git rev-parse HEAD`、`docker compose images`；確認參謀長 home 沒有 cron 工作：
```sh
docker compose exec -T -u 10000 frontdoor sh -c 'cat /opt/data/cron/jobs.json 2>/dev/null || echo none'
```
Expected：`none` 或空清單。
- [ ] **Step 2：** 備份：`bash .claude/skills/upgrade-opc-stack/scripts/backup-volumes.sh hermes "backups/hermes-v0.23.0-v1.0.0-$(date +%Y%m%dT%H%M%S)" v0.23.0 v1.0.0`
- [ ] **Step 3：** `OPC_UPGRADE_ACK_FINDINGS=1 scripts/upgrade.sh hermes v1.0.0`；Expected：成功結束 (內含 `tests/migrations.sh hermes`)。
- [ ] **Step 4：** Run `tests/connectivity.sh tests/scientist.sh tests/webapp.sh tests/memory-scope.sh`；Expected：全部 `ok`。再確認 state.db `schema_version` 為 35 (以唯讀 sqlite 查詢 `/opt/data/state.db`)。
- [ ] **Step 5：** 請使用者在 host 執行 SETUP 的 `tailscale serve` 指令並填好 `HERMES_WEBAPP_PUBLIC_URL`，再 `docker compose up -d frontdoor`。然後用手機開 HTTPS 網址，交代一件事 (例如開一張 Paperclip 票)，並確認 TencentDB 裡找得到這段記憶。
- [ ] **Step 6：** 失敗時走 skill 的 GATE B：先提出退版選項，經使用者同意才執行。
