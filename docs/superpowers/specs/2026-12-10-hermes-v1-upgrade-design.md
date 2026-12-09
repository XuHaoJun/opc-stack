# Hermes v0.23.0 → v1.0.0 升版設計

日期: 2026-12-10 · branch: `chore/hermes-v1.0.0`

## 意圖

把 Hermes 從 `v0.23.0` 升到 `v1.0.0`，範圍包含 gateway (`hermes`)、`hermes-dashboard`，以及 frontdoor 內 bake 的 Hermes。使用者的工作方式決定了這次怎麼做：**聊天幾乎全在 Buzz**；Hermes dashboard 只偶爾拿來改 skill 或 config，不在上面聊天、也不管理 session。

v1.0 把 dashboard 的聊天改成「跑在該 profile 的 gateway 裡」(`dashboard.sessions` 預設 `gateway`)。使用者選擇**照新模型走，不設 `legacy`**。因為 dashboard 上的聊天不在使用範圍內，dashboard 改成**觀察者**：可以看、可以改檔案，但不執行 turn。

## 目標

1. Buzz → frontdoor (`hermes acp`) → gateway 的對話路徑在 v1.0 上照常運作，記憶 ingress 也包含在內 (`hermes-acp-memory-ingress.patch` 的能力完整保留)。
2. 專家 lane (`agt-scientist`，Paperclip 經 `hermes:8642` `/v1`) 照常運作。
3. dashboard 可以列出 session、看 Logs 與 thinking log、編輯 Config、Skills、Files。frontdoor home 與 `profiles/*` 都要看得到 (保留「一次登入看到全部 agent」)。
4. dashboard 容器**永遠不啟動 gateway、不在自己的 process 裡執行 turn**。
5. 升版完成後，`tests/migrations.sh hermes` 以及各 Hermes gate 全綠。

## 非目標

- dashboard 的 Chat、session 改名／刪除／結束、cron「Run now」。這些在 v1.0 都要連到 gateway，觀察者模式下會以具名原因拒絕。
- v1.0 的新產品面：Desktop、Hermes Cloud、Inbox、Machines。
- Paperclip `v2026.1207.0` 升版另案處理。

## 反目標 (技術上能動，但算失敗)

- **任何 gateway 跑在 `hermes-dashboard` 容器裡。** 在 v1.0 中，dashboard 發現某個 home 沒有 gateway 時會 `ensure_gateway_runtime(..., sessions_only=True)` 自己啟動一個 (`hermes_cli/web_server_session_relay.py::_resolve_gateway`)。如果 frontdoor home 的 gateway 因此住進 dashboard 容器，下一則 Buzz 訊息會在 frontdoor 容器裡遇到「gateway 在別處、loopback 連不到」，Buzz 對話就斷了；就算連得到，參謀長的 turn 也會跑在沒有 buzz CLI 和 `.agent.nsec` 的環境。專家 home 同理 (會和 `hermes` 容器搶 lock)。
- Buzz 的 turn 跑在 frontdoor 以外的容器。
- Kanban 被重新打開 (不變量 2)。
- 升版「容器是綠的」，但 state.db／config 沒有真正前進。

## 限制

- 客製一律放 `patches/`，不碰 `upstream/` (不變量 7)；hermes patch 以 `patch -p1 --fuzz=0` 疊加，一個 hunk 對不上就讓 build 失敗。
- `patches/buzz/patches/*.patch` 同時被 `patches/buzz/Dockerfile` (frontdoor) 與 `patches/hermes/Dockerfile` (gateway/dashboard) 使用；frontdoor 的 Hermes tag 由 `scripts/upgrade.sh hermes` 對齊。
- state.db schema 會從 32 升到 35 (`persistence/sqlite/_schema_ddl.py`)，這是**單向** migration，退版只能還原 volume。因此 `hermes-data`、`hermes-profiles`、`frontdoor-hermes` 的備份是無條件的 (upgrade skill 步驟 4)。
- 不變量 8：`hermes` 容器不得掛 `frontdoor-hermes`。這次設計不改動任何掛載。

## 考慮過的做法

| 做法 | 內容 | 取捨 |
|---|---|---|
| A. 保留 dashboard Chat | 把約 680 行的 shared-home unix-socket transport (`hermes-native-shared-home.patch` + `hermes-native-tui.patch`) 移植到 v1.0，並延伸到 `dial_gateway` 的 relay | 功能完整，專家 Chat 改跑在 `hermes` 容器反而更安全；但這兩個 patch 每次升版都要重寫，這次也是最大的工作量 |
| **B. dashboard 當觀察者 (已選)** | 刪掉兩個 native patch，新增一個小 patch，讓 dashboard 只接既有 gateway、絕不啟動，也不在本地執行 turn | 失去 Chat 與 session 管理 (使用者不用)；維護負擔大幅下降 |
| C. `dashboard.sessions: legacy` | 維持 v0.23 的 in-process Chat | 使用者明確不要；上游已標 deprecated |

選 B 的理由：使用者在 dashboard 上只改 skill／config，而這兩者在 v1.0 仍是直接讀寫檔案，不經 gateway (已確認 dashboard 只有 session relay、session mutation 與 cron run-now 會連 gateway)。

## 已決定的做法

### 1. dashboard 觀察者 patch (新增)

- 新增 `patches/buzz/patches/hermes-dashboard-observer.patch`，只在 `hermes-dashboard` service 的 compose environment 設 `OPC_HERMES_DASHBOARD_OBSERVER=1` 時生效 (不放 image 層級的 ENV，gateway 容器與 frontdoor 不受影響)。
行為定義：**一律拒絕**。不論目標 home 的 gateway 活著或閒置，dashboard 都不連、不啟動、不在本地執行，並回具名原因 (例如「OPC: dashboard is observer-only; chat via Buzz」)。「接得到就接」在 OPC 拓撲裡沒有意義：刪掉 native transport 之後，gateway 的 `api_origin` 是對方容器的 loopback，從 dashboard 永遠連不到。

兩個切點 (builder check 發現 `attach_only_reason()` 單點不夠：Chat 頁的 `/api/pty` 開 `hermes --tui`，選了 profile 時走 `ui-tui/scripts/gateway_bootstrap.py` → `gateway_runtime_attach.attach_gateway(start=True)` → `ensure_gateway_runtime`，完全不經 `attach_only_reason`，而且起的是帶 platform 和 cron 的完整 gateway)：

1. **`gateway_runtime.ensure_gateway_runtime()`**：旗標開時降級成只 discover，不啟動。這是全 process 的保險；PTY 子程序繼承 compose env，所以 TUI、cron run-now、`connect_gateway()` 的預設 ensure 都蓋得到。
2. **`web_server_session_relay` 的 dial 入口** (`_resolve_gateway` 或 `dial_gateway`)：旗標開時在 discover **之前**就以 OPC reason 拋 `GatewayUnavailable(local=False)`，而且 `SessionRelay` 的 keeper 不啟動。這樣 frontdoor gateway 活著時也不會 mint ticket、不會出現 `dial_failed`、也沒有每 30 秒的重試 log。

**不要**改 `attach_only_reason()`：它非 None 時 `hosted_rooms_on_gateway()` 會回 False，dashboard process 就會自己啟動 `HostedRoomService`，成為 frontdoor home 的 hosted room owner。保持它為 None，hosted rooms 會留給 gateway，而 dashboard 不會啟動任何 room service。

`/api/pty` 保留：它開的 TUI 會因為切點 1 而接不上，顯示錯誤，但不會啟動任何東西。不為此關掉 PTY 端點，以免擴大改動面。session 改名／刪除 (`_mutate_via_gateway_owner`) 只做 discover，會以連線失敗告終；這屬非目標，接受這個結果，訊息不另外處理。

### 2. 刪除跨容器 native transport

- 刪除 `hermes-native-shared-home.patch`、`hermes-native-tui.patch`，以及兩個 Dockerfile 裡 COPY、`patch` 它們的步驟和 `OPC_HERMES_SHARED_NATIVE=1`。
- 刪除 `tests/fixtures/hermes-native-shared-home.py`、`tests/fixtures/hermes-native-relay.py`；把 `tests/scientist.sh` 第 402–405 行兩條 native check 改成觀察者檢查 (見驗證)。
- `scripts/upgrade-preflight.sh` 拿掉兩個 native probe，改加觀察者 patch 的 apply probe；`tests/upgrade-preflight.sh` 同步調整。
- SETUP.md 第 154–168 行一帶的 native transport 說明改寫為觀察者模式。

### 3. 移植 `hermes-acp-memory-ingress.patch`

上游把 `hermes_state_*` 約 60 個模組重構進 `persistence/` package。`hermes_state_runtime` 已經不存在；`RuntimeStoreError` 在 v1.0 的對應是 `persistence.core.errors.AuthorityRefusal` (上游 `gateway/session_teammate_waits.py` 就這樣 alias)，`list_session_admissions` 移到 `persistence/sqlite/authority/_admission_store.py`，第一個參數從 `db` 改成 `holder` (StoreHolder)。`AuthorityRefusal` 仍是 `ValueError` 子類，原本 `except ValueError` 的語意不變。patch 的**行為**不變 (記憶 ingress 的結構化 provenance，見 `2026-09-11-memory-ingress-structural-provenance.md`)，只重新對位到 v1.0。`tests/fixtures/hermes-gateway-memory-ingress.py` 一起改。

### 4. `patches/hermes/Dockerfile` 對齊上游

上游 Dockerfile 前端從 npm 改成 pnpm (`package-lock.json` 不存在了；改成 `pnpm-lock.yaml`、`pnpm-workspace.yaml`、`.npmrc`，用 `pm.ensure("pnpm")` 裝 pnpm，`node-deps*.mjs`、`pnpm-lock.mjs`)，另外多了 `setup.py`、`--extra matrix-e2ee`、`/etc/hermes/build-uid`、typescript 走 `/opt/products`。我們的 Dockerfile 要照 `git diff v0.23.0..v1.0.0 -- Dockerfile` 同步，保留 OPC 自己的段落。`docker/stage2-hook.sh` 的新 UID remap／re-own 邏輯與我們 entrypoint 的互動要比對一次 (`profiles` 仍由 stage2 的 353 行迴圈 chown)。

frontdoor (`patches/buzz/Dockerfile`) 的 Hermes 段用的是 `pm.build_env` + `write_install_stamp.py`，這兩者在 v1.0 都還在；只需重新驗證它能 build。注意：同一段的 `write_install_stamp` 參數 (`--base-version`、`--display-version 0.23.0`) 與 `image-provenance.json` 的 `"version":"0.23.0"` 是寫死的，`scripts/upgrade.sh` 只改 `git clone --branch`，不會更新它們，要手動改成 1.0.0。也值得順手讓 upgrade.sh 一起對齊，由 builder 決定。

### 5. config 版本與 seed

- 兩個 entrypoint 的 `OPC_CONFIG_VERSION` 52 → 57。53–57 這五步都讀過，對 OPC 都無害 (`clarify_timeout` 3600→90、`cache_ttl` auto、Labs 平台移出核心、MoA Codex 模型更換、`delegation.max_iterations` 250→不限)。
- **我的決定：** 不在 seed 寫 `delegation.max_iterations`，跟上游預設 (不限)。理由是 frontdoor 的工作會派到 Paperclip，很少用 delegate；若之後發現成本失控，再以 seed 加上限。
- Kanban 的 seed key (`agent.disabled_toolsets: [kanban]`、`kanban.dispatch_in_gateway/review_dispatch/auto_decompose: false`) 在 v1.0 仍然有效，不用改。

### 6. container_boot 鏡像同步

上游 `_strip_container_argv_prefix` 多了 `_strip_python_launcher` (剝除 `python -m hermes_cli.main` 前綴)。`patches/hermes/hermes-entrypoint.sh` 的 `opc_is_dashboard_container` 要對照一次。我們的 dashboard command 是 `["dashboard", ...]`，預期不受影響，但要實測 `tests/scientist.sh` 的 dashboard-role 那一列。

### 7. 文件

`AGENTS.md` 的 pin 那一行、`docs/agents/hermes-runtime.md` 的「dashboard 的例外」段落都要更新：dashboard 不再執行 agent，所以原本「dashboard Chat 讀得到參謀長 key」這個取捨的前提變了。但 dashboard 仍以 uid 10000 掛著兩顆 volume，Files 頁面還是能讀 `.agent.nsec`，取捨的結論不變，只要更新原因。`.claude/skills/upgrade-opc-stack/references/risk-checklist.md` 裡關於 native patch 的描述也要同步。

## 驗證

升版走 `upgrade-opc-stack` skill：先備份三顆 volume，再執行 `OPC_UPGRADE_ACK_FINDINGS=1 scripts/upgrade.sh hermes v1.0.0` (內含 `tests/migrations.sh hermes`)。接著：

- `tests/connectivity.sh`、`tests/scientist.sh`、`tests/memory-ingress.sh`、`tests/memory-scope.sh`、`tests/model-seed.sh`、`tests/hermes-default-env.py`、`tests/hermes-model-startup.py`、`tests/upgrade-preflight.sh`。
- **Buzz 實測：** 在 Buzz 傳一則訊息，收到回覆，記憶寫入 TencentDB。
- **觀察者檢查 (取代 scientist.sh 的兩條 native check)**。前提是 frontdoor gateway **活著** (先以 `ensure_gateway_runtime("/opt/data")` 在 frontdoor 容器確保它在跑，與現行 scientist.sh:403 相同)；只在 gateway 閒置退出時測會得到假綠。
  1. dashboard 對 frontdoor home 與 `agt-scientist` 的 `/api/ws` 都以 OPC reason 拒絕，不是 `dial_failed`；
  2. 在 dashboard 容器以 env 執行 `gateway_runtime_attach.attach_gateway(<scientist home>, start=True)` (模擬 Chat 頁 TUI 的路徑)，不會啟動 gateway；
  3. 上述動作後，`hermes-dashboard` 容器內沒有任何 gateway process (`ps`)，dashboard log 沒有週期性的 relay keeper warning；
  4. frontdoor home 的 gateway 仍由 frontdoor 容器持有。
- dashboard 手動檢查：session 列表看得到既有 Buzz 對話；改一個 skill／config 欄位能存檔，而且 Kanban 仍是關的。
- `grep -c '^platforms:'` 每個 profile 的 `config.yaml` 都是 1；state.db `schema_version` = 35。

## 退版

照 skill 的 GATE B：先停服務，再一起還原三顆 volume，checkout 升版前的 commit (`patches/` + compose)，然後 `scripts/upgrade.sh hermes v0.23.0`。

## 留給 builder 決定

- 觀察者 patch 的確切程式形狀 (要 patch 哪幾行、reason 字串)，只要符合上面的條件：兩個切點、不動 `attach_only_reason()`、不 local fallback、只受 compose env 控制。
- 不要用上游的 `profiles_run_elsewhere` 機制實作觀察者：它會讓 config／file 請求回 409，違反目標 3。
- `hermes-acp-memory-ingress.patch` 的對位細節。
- 觀察者檢查放進 `tests/scientist.sh`，或另開 `tests/hermes-dashboard-observer.sh`。
