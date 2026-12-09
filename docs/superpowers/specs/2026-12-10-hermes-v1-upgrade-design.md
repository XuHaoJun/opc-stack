# Hermes v0.23.0 → v1.0.0 升版設計

日期: 2026-12-10 · branch: `chore/hermes-v1.0.0`

## 意圖

把 Hermes 從 `v0.23.0` 升到 `v1.0.0`，範圍包含 gateway (`hermes`)、`hermes-dashboard`，以及 frontdoor 內 bake 的 Hermes。

使用者的工作方式決定了這次怎麼做：

- **平常幾乎都在 Buzz 上和參謀長 (Chief of Staff，frontdoor 的 Hermes) 交代事情**；Hermes dashboard 只偶爾拿來改 skill 或 config。
- **Buzz 不能用時，需要用手機直接對參謀長交代事情**。典型情況是 App／客戶端出問題、手機不在內網，但 stack 本身正常。
- **交代的事情不論來自哪個管道，都要進 TencentDB 記憶，而且未來會有更多管道。**

v1.0 有三項改變與此直接相關：

1. gateway 可以自己提供 **Webapp** (`webapp.enabled`，改版後的 Desktop 介面) 在固定 port 上，並以 dashboard 的登入機制把關。
2. **`hermes dashboard` 已被上游宣告棄用**，由 Webapp 與 Desktop 取代 (`hermes_cli/subcommands/dashboard.py` 的 `DASHBOARD_DEPRECATION`；release note #163897)。dashboard 的聊天改成跑在 profile 的 gateway 裡，而且找不到 gateway 時會**自己啟動一個**。在 OPC 的多容器拓撲裡，這會把參謀長的 gateway 搶到錯的容器。
3. turn 在 gateway process 裡執行，所以 turn 看到的環境就是 gateway 的環境，而 gateway 的環境繼承自啟動它的 process。

因此這次的設計：

- **手機備援通道** = 參謀長常駐 gateway 自帶的 Webapp。只開在主機的 loopback，由 `tailscale serve` 以 HTTPS 提供給 tailnet。
- **dashboard 降為觀察者**：只看、可改檔案，Chat 關閉，並標記為待淘汰元件。
- **記憶 ingress 通用化成多管道。**
- **能用上游原生機制的地方一律不寫 patch**：Managed Scope、`--external-supervisor`、`HERMES_WEBAPP_DIST`、`_DASHBOARD_EMBEDDED_CHAT_ENABLED`。
- 舊的跨容器 native transport patch (約 680 行) 刪除。

## 背景發現

### 實驗 (2026-12-10，環境已清除)

用官方 image `nousresearch/hermes-agent@sha256:0e964bd7…` (與 v1.0.0 tag annotation 的 `dockerManifestDigest` 相同)，在獨立容器與 volume 上開啟 Webapp，並設定 `HERMES_DASHBOARD_BASIC_AUTH_*`：

- 未登入：`/` 302 → `/login`；`/api/sessions|config|skills|files` 回 401；`/api/ws` 回 403；公開的 `/api/status` 只露版本與健康狀態。
- 錯密碼 401，對密碼 200。
- 第二個 process 的 `ensure_gateway_runtime(idle_exit=True)` 接上既有 gateway，沒有另起新的。
- **使用者手機實測**：版面可用，送訊息有回覆，可以當備援通道。

### 現役 stack 的潛伏問題 (本次一併修正)

上游內建 Buzz 平台 plugin (`plugins/platforms/buzz/`，v0.23.0 就有)。只要 env 裡有 `BUZZ_RELAY_URL` 和私鑰就會自動啟用 (`adapter.py::_env_enablement` → `gateway/config_env.py::_enable_plugin_platform`)，除非 YAML 明寫 `enabled: false`。frontdoor 的 gateway 由 `hermes acp` 啟動，繼承了 buzz-acp 給的環境。所以從 2026-10-26 起，frontdoor gateway 的 log 有 `platforms__buzz.adapter: Buzz: connected … as hermes, watching 4 channel(s)`，最後一次是 12-05。state.db 裡 `source='buzz'` 的 session 是 0 筆，所以還沒有造成重複回覆，但它繞過了 OPC 的 event-gate 與記憶 meta。常駐 gateway 會讓這個問題常態化，所以**本設計必須明確停用它**。使用者決定在升版完成前先暫停使用，不另外 hotfix。

### 審查紀錄

這份設計經過三輪 review：兩次 builder check，以及一次乾淨 context 的維護性審查。審查以上游原始碼與 PR 為證據；採納與否寫在各節。唯一未採納的建議是「Webapp 只 bind 到 tailnet IP」：它違反 repo 已記錄的教訓 (compose 第 846 行一帶的註解：開機時 tailnet 位址還沒出現，bind 會失敗，而 dockerd 不會重試)，改採使用者選的 loopback + `tailscale serve`。

## 目標

1. Buzz → frontdoor (`hermes acp`) → 參謀長 gateway 的對話路徑在 v1.0 照常運作，記憶 ingress 也包含在內。
2. 手機在 tailnet 上以 HTTPS 開參謀長 gateway 的 Webapp，登入後能直接交代事情。這和 Buzz 是**同一個 gateway、同一份 session store**，交代的事一樣會寫進 TencentDB 記憶。
3. 記憶 ingress 的設計讓未來新增管道時不必改 policy。
4. 專家 lane (`agt-scientist`，Paperclip 經 `hermes:8642` `/v1`) 照常運作。
5. dashboard (`:9119`) 可以列出 session、看 Logs 與 thinking log、編輯 Config／Skills／Files，frontdoor home 與 `profiles/*` 都看得到。
6. 除了 frontdoor 的監督者與 `hermes` 容器的 s6，**沒有任何東西啟動 gateway**；gateway 不連任何 messaging platform。
7. 升版完成後，`tests/migrations.sh hermes` 以及各 Hermes gate 全綠。

## 非目標

- dashboard 的 Chat、session 改名／刪除、cron「Run now」：dashboard 上不再提供，聊天改走 Webapp 或 Buzz。
- 專家 (`agt-scientist`) 的 Webapp。
- 從 tailnet 以外連 Webapp，或在 LAN 上以明文 HTTP 連 Webapp。
- 向上游提 issue (使用者決定先以本地 patch 處理)。
- frontdoor 的 Hermes 改從 submodule build (審查建議，另案處理)。
- v1.0 的其他新產品面：Desktop App、Hermes Cloud、Machines、Inbox。
- Paperclip `v2026.1207.0` 升版另案處理。

## 反目標 (技術上能動，但算失敗)

- 參謀長的 gateway 跑在 frontdoor 以外的容器，或同一個 home 同時有兩個 gateway。
- gateway 以參謀長的 key 自己連上 Buzz relay (上述潛伏問題)。
- turn 的環境 (git 身分、簽章、buzz CLI 格式) 取決於「誰先啟動了 gateway」。
- Webapp 不經登入就能使用，或在 LAN 上以明文 HTTP 開放。
- Buzz 主通道因為 Webapp 的設定缺漏而起不來。
- Kanban 被重新打開 (不變量 2)。
- 升版「容器是綠的」，但 state.db／config 沒有真正前進。

## 限制

- 客製一律放 `patches/`，不碰 `upstream/` (不變量 7)；hermes patch 以 `patch -p1 --fuzz=0` 疊加。
- `patches/buzz/patches/*.patch` 同時被 `patches/buzz/Dockerfile` (frontdoor) 與 `patches/hermes/Dockerfile` (gateway/dashboard) 使用；frontdoor 的 Hermes tag 由 `scripts/upgrade.sh hermes` 對齊。
- frontdoor 以 `network_mode: service:buzz` 共用 buzz 的 netns，所以 Webapp 的 port 要在 `buzz` service 上發佈。buzz 容器掛掉時參謀長同時失去網路，Webapp 救不了這個情況 (使用者已知並接受)。
- state.db schema 從 32 升到 35，是**單向** migration。`hermes-data`、`hermes-profiles`、`frontdoor-hermes` 的備份是無條件的。
- 不變量 8：`hermes` 容器不得掛 `frontdoor-hermes`。本設計不改動任何 volume 掛載。
- 上游變動極快 (v0.23.0 → v1.0.0 一個月約 22k commits、18k 檔)。**每一個必須保留的 patch，都要切在上游刻意留下的 seam 或 public plugin API 上；做不到的就明確標記為高維護成本。**

## 考慮過的做法

| 做法 | 內容 | 取捨 |
|---|---|---|
| A. dashboard Chat + 跨容器 transport | 把約 680 行的 native patch 移植到 v1.0，並延伸到 dashboard relay | 對著已棄用的元件加碼；dashboard Chat 是 xterm，手機難用；patch 每版重寫 |
| B. dashboard 觀察者，無備援通道 | 刪 native patch；Buzz 掛時用 SSH 執行 `hermes chat` | 最省，但使用者需要**手機**能操作 |
| C. `dashboard.sessions: legacy` | 維持 v0.23 的 in-process Chat | 上游標 deprecated；終端機介面在手機上難用 |
| **A2. 常駐 gateway 自帶 Webapp + dashboard 觀察者 (已選)** | frontdoor 常駐參謀長 gateway 並開 Webapp；dashboard 只看不動 | 與上游方向一致 (Webapp 是 dashboard 的繼任者)；不需要跨容器 patch；手機已實測可用 |

## 已決定的做法

### 1. 上游原生機制優先：Managed Scope

OPC 擁有、不允許被 dashboard／agent／人改掉的設定，改放上游的 **Managed Scope** (`/etc/hermes/config.yaml`，`hermes_cli/managed_scope.py`，v0.23.0 起就有)。它以 leaf 為單位 deep-merge 到每個 home 之上，而且支援 `${VAR}` 展開。這取代「逐行比對的 config.yaml reconcile」：不會再有 hermes-runtime.md 記錄的「重複 append 一整塊」問題，不變量 2 也從「seed 一次」變成「改不掉」。

- **兩個 image 都放**：`platforms.buzz.enabled: false`、`security.allow_lazy_installs: false`、Kanban 的 key。
- **只有 frontdoor 放**：`webapp.*` (見 §3)、`dashboard.basic_auth.password_hash`。
- 檔案在 build 時放進 image；需要 `.env` 值的欄位用 `${VAR}`，由上游展開。檔案 root 擁有、uid 10000 只能讀。
- **我的決定**：Kanban 的 key 從 entrypoint seed 移到 managed scope。若 `agent.disabled_toolsets` 這種 list 的 merge 語意不是「覆寫」，就保留 seed，只把 `kanban.*` 搬過去；由 builder 實測後決定，結論寫進 hermes-runtime.md。
- 既有 volume 的 `config.yaml` 裡由舊 seed 寫入的同名 key 可以留著；managed scope 在其上覆蓋。

### 2. frontdoor 常駐參謀長 gateway

- **現況**：frontdoor 沒有常駐 gateway。`hermes acp` 每次以 `connect_gateway()` → `ensure_gateway_runtime(idle_exit=True)` 臨時啟動，閒置後退出。Webapp 掛在 gateway 的 listener 上，所以 gateway 必須常駐。
- **監督者**：frontdoor entrypoint 在 buzz-acp 之外，再監督 `hermes gateway run --external-supervisor`。走上游的外部監督契約 (`hermes_cli/gateway.py`、`gateway/restart.py`)：exit 75 立即重啟；exit 78 停住並告警；其他退出以退避重試；**永遠不用 `--replace`**。它以 uid 10000 與 nixagents 群組執行，經由和 `hermes acp` 相同的 `/usr/local/libexec/hermes` wrapper。image 的 `HERMES_DISABLE_LAZY_INSTALLS=1` 等 env 也要帶進 gateway，避免 v1.0 的 default plugin 在執行期從 GitHub clone (`hermes_cli/default_plugins.py`)。
- **只有監督者能啟動參謀長的 gateway。** frontdoor 的 `hermes acp` 改為 attach-only (§4)：它會等 `starting`／`draining` 狀態，但永遠不 spawn，也不走任何會停掉其他 owner 的路徑。冷開機或 gateway 重啟時，先到的 Buzz turn 會等到 gateway 就緒，不會另起一個。
- **turn 的環境要固定、而且與升版前等效**：
  - **不放** `BUZZ_PRIVATE_KEY`／`BUZZ_RELAY_URL` (§1 的潛伏問題)。參謀長的 buzz CLI 本來就改讀 `$HERMES_HOME/.agent.nsec`；而且上游 terminal 只在 `BUZZ_MANAGED_AGENT` 存在或 session platform 是 `buzz` 時才保留 `BUZZ_*` (`terminal_backends/local_env_policy.py`)，所以升版前 turn 內本來就看不到這把 key。
  - 靜態變數照 buzz-acp 的 `default_agent_env` 放：`BUZZ_OUTPUT_FORMAT=agent`、`HERMES_ACP_SKIP_CONFIGURED_MCP=1`、`GIT_TERMINAL_PROMPT=0`；拿掉 `GIT_CONFIG_PARAMETERS`、`NOSTR_PRIVATE_KEY`。
  - **git agent 身分改成存在 home 裡的 git config 檔** (例如 `GIT_CONFIG_GLOBAL` 指向 `$HERMES_HOME` 下一份 0600 檔案)，由 entrypoint 依 `.agent.nsec` 產生，內容對齊 buzz-acp `git.rs` 的 agent 模式 (author／committer、nostr 簽章、relay 驗證 helper；helper 用 image 內的 buzz-acp 執行檔)。從此身分不依賴「誰啟動了 gateway」。等效性以 golden 自動比對 (見驗證)，buzz 升版若改了 `git.rs`，gate 會抓到。
- **不跑 messaging platform**：`platforms.buzz.enabled: false` (managed scope)；`api_server` 維持關閉。
- **cron ticker 會跑**：參謀長用 cronjob tool 建的工作，從此會真的觸發。上游沒有關閉 ticker 的 key；在 hermes-runtime.md 寫明，並在驗證時確認升版當下沒有任何排程工作。

### 3. Webapp：loopback + `tailscale serve`

- Managed scope (frontdoor) 設 `webapp: {enabled: true, host: 0.0.0.0, port: 9120, public_url: ${HERMES_WEBAPP_PUBLIC_URL}}`。容器內 bind `0.0.0.0` 是 docker port forwarding 的需要；對外範圍由 host 端的發佈決定。
- `buzz` service 發佈 **`127.0.0.1:${HERMES_WEBAPP_PORT:-9120}:9120`**，只開在 host loopback。這個位址不會有開機競態。
- host 用 `tailscale serve` 把 loopback 9120 以 HTTPS 提供給 tailnet，與 Buzz relay 既有的 `wss://…ts.net` 同一種做法。`.env` 的 `HERMES_WEBAPP_PUBLIC_URL` 填那個 HTTPS 網址，讓上游在 loopback bind 時仍然套用登入 (`webapp_listener.py`：「`webapp.public_url` … engages the same sign-in on a loopback bind」)。SETUP.md 寫明一次性的 `tailscale serve` 指令，以及手機的網址。新機器若沒設定 `tailscale serve`，Webapp 只能從 host 本機使用，Buzz 不受影響。
- **登入**：沿用 dashboard 的同一組帳密，**以 hash 提供** (`dashboard.basic_auth.password_hash`／`HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH`)。明文密碼不得出現在 gateway process 的 env：agent 與 gateway 同 uid，讀得到 `/proc/<gateway>/environ`。hash 由 entrypoint 在啟動監督者之前算出；監督者交給 gateway 的 env 不含明文。
- **我的決定**：不設 `HERMES_DASHBOARD_BASIC_AUTH_SECRET`。代價是 gateway 重啟後手機要重新登入；設了的話 agent 讀得到 secret，就能偽造 session。重啟只在部署或 crash 時發生，可以接受。
- **fail closed 但不綁 Buzz**：frontdoor 的帳密**不用** compose 的 `:?`。缺帳密或缺 `public_url` 時，上游會退回私有 listener 並記錄 `webapp_status` (`gateway/run_runtime_listener.py`)：Webapp 不開，Buzz 照常。
- **威脅模型** (寫進 hermes-runtime.md)：Webapp 的登入防的是 tailnet 上的其他人，**防不了參謀長本身**。同 uid 的 agent 讀得到 `webapp/session-token` 與 gateway 的 env；被 prompt injection 的參謀長若想冒用登入，它本來就擁有比 Webapp 更大的權限。
- Webapp 網頁 bundle：OPC 的 hermes Dockerfile 已有 `webapp_build` stage。frontdoor 比照 nix-seed 的先例，以 `additional_contexts` 從 hermes image 的 build stage `COPY --from`，並設 `HERMES_WEBAPP_DIST` (上游的 packaged-bundle 介面：原樣提供，執行期不重建也不標記 stale)。

### 4. dashboard 觀察者 + attach-only (縮到穩定的 seam)

新增 `patches/buzz/patches/hermes-opc-gateway-guards.patch` (名字由 builder 定)，全部只受 env 控制，不放 image 層級的 ENV。

1. **關掉 dashboard 的 Chat**：讓 `hermes_cli/web_server.py` 的 `_DASHBOARD_EMBEDDED_CHAT_ENABLED` 由 `OPC_HERMES_DASHBOARD_OBSERVER=1` 決定。這是上游刻意留下的「one testable seam」，v0.23.0 起寫法不變。關掉後 `/chat`、`/api/pty`、`/api/ws`、`/api/events` 全部停用，SPA 的 Chat 分頁也會隱藏。同一個旗標讓 `start_session_relay()` 回 `None`，不建立 keeper。
2. **attach-only**：`ensure_gateway_runtime()` 在 `OPC_HERMES_GATEWAY_ATTACH_ONLY=1` 時只 discover，會等 `starting`／`draining`，但永遠不 spawn，也不走 `_observe_replacing_stale`／`_upgrade_sessions_only` 這類會停掉別的 owner 的分支。設在 dashboard 與 frontdoor 的 acp wrapper；監督者與 `hermes` 容器都不設。dashboard 上剩下的 ensure 路徑 (cron Run now、session mutation) 因此只會 discover，失敗時回錯誤。
3. `attach_only_reason()` **不動**：改它會讓 dashboard 自己啟動 `HostedRoomService`。

**維護成本標記**：切點 1 是穩定 seam (低)。切點 2 切在一個月 11 個 commit 的 `ensure_gateway_runtime` 上 (中)，所以只在函式開頭加一個早退分支，不改內部邏輯。

**dashboard 是待淘汰元件**：它保留的理由只剩「一次看全部 profile」與編輯 Config／Skills／Files。上游正在把管理頁移進 Webapp (#160209 的決策 D3 仍開著)。一旦有著落，就評估在 `hermes` gateway 也開 Webapp、拿掉 standalone dashboard，連帶拿掉不變量 8 的 dashboard 例外。這寫進 hermes-runtime.md 與 upgrade skill 的 checklist，每次升版時檢查。

### 5. 刪除跨容器 native transport

- 刪除 `hermes-native-shared-home.patch`、`hermes-native-tui.patch`，以及兩個 Dockerfile 裡 COPY、`patch` 它們的步驟和 `OPC_HERMES_SHARED_NATIVE=1`。
- 刪除 `tests/fixtures/hermes-native-shared-home.py`、`tests/fixtures/hermes-native-relay.py`；`tests/scientist.sh` 第 402–405 行兩條 native check 改成觀察者檢查。
- `scripts/upgrade-preflight.sh` 拿掉兩個 native probe，改加新 patch 的 apply probe；`tests/upgrade-preflight.sh` 同步調整。
- SETUP.md 第 154–168 行一帶的說明，改寫成觀察者 + Webapp。

### 6. 移植 memory ingress patch

上游把 `hermes_state_*` 重構進 `persistence/` package：

- `RuntimeStoreError` → `persistence.core.errors.AuthorityRefusal`，仍是 `ValueError` 子類。
- `list_session_admissions` → `persistence/sqlite/authority/_admission_store.py`，第一個參數從 `db` 改成 `holder`。

patch 的行為不變，只重新對位。`tests/fixtures/hermes-gateway-memory-ingress.py` 一起改。

**維護成本標記 (高)**：這個 patch 動 13 個檔，全部不在上游的 public plugin API (`hermes_cli/data/plugin_api.json` 只列 `agent.memory_provider`／`agent.memory_manager`)，而且碰的檔一個月內 churn 最多 53 個 commit。這次升版有 6／20 個 hunk 失敗，下次很可能也會。使用者決定先在本地處理，不提上游 issue。實作時盡量把邏輯集中到少數幾個檔，減少 hunk 數。

### 7. 多管道記憶寫入

**使用者的決定**：Webapp 交代的事情要寫進記憶，未來會有更多管道。信任模型沿用 `2026-09-11-memory-ingress-structural-provenance.md`：文字永遠不是證據；沒有結構就不寫；只寫可信寫入者的 trigger。

- **缺口**：plugin 只讀 `_meta.buzz.memoryEvents`；Webapp 的 turn 沒有這個結構，會被丟掉。v1.0 的 `turn_author` 只在 bot relay 時才蓋。另外，canonical submit 允許 client 自帶 `turn_author` (`gateway/session_controls.py`、`session_cli_turn.py`)，所以**不能拿它當證據**。
- **上游的身分模型**：`principal_subject()` (`gateway/owner_identity.py`) 把**所有**登入都收斂成同一個 host owner，包括 basic 帳密、loopback session-token、server-internal、Webapp。上游沒有「username」這種身分。
- **通用契約** (擴充 wire 契約，Buzz 的欄位不變，向後相容)：每個 memory event 多 `channel` 與 `principal` 兩個欄位。舊的 Buzz event 沒有 `channel`，一律視為 `channel=buzz`、`principal=authorPubkey`。
- **Webapp 的蓋章**：只在 gateway 端、已驗證的 `/api/ws` 連線上，於 prompt 收件時由伺服器端程式蓋，**而且只認 `provider == "basic"` 的登入** (排除 session-token 與 server-internal：agent 讀得到 session-token)。內容：`channel=webapp`、`principal=owner`、`content` = 使用者送出的原始 prompt 文字 (不含附件與 Hermes 附加的 context)、`role=trigger`。client 自帶的任何 provenance 類欄位一律不採信。
- **信任名單**：`MEMORY_TRUSTED_WRITERS` 的項目寫成 `<channel>:<principal>`；裸的 64-hex 仍代表 `buzz:<hex>`。frontdoor 預設加上 `webapp:owner` (單一 owner，不從 username 推導)。
- **policy 不變**，只是比對的 key 換成 `channel:principal`。cron、heartbeat、subagent、bot relay、steer、Inbox 回覆都不經 `prompt.submit` 蓋章，一律不寫，要在文件寫明。
- **歸屬**：L0 沒有 author／channel 欄位，各管道的記憶進同一個池，`channel` 只進 ingress log。
- **加新管道的成本** = 一個在驗證邊界蓋章的 adapter + 名單一筆 + golden fixture 一個案例；policy 程式不用改。
- **落點**：Webapp 的蓋章併入 §6 的 hermes patch；plugin 的解析與名單格式在 `patches/{buzz,hermes}/memory_tencentdb/` (兩份同步)。

### 8. Dockerfile 對齊上游

- **`patches/hermes/Dockerfile`**：
  - 前端從 npm 改成 pnpm：`package-lock.json` 已不存在，改用 `pnpm-lock.yaml`／`pnpm-workspace.yaml`／`.npmrc`，以 `pm.ensure("pnpm")` 安裝，加上 `node-deps*.mjs`、`pnpm-lock.mjs`。
  - 另外多了 `setup.py`、`--extra matrix-e2ee`、`/etc/hermes/build-uid`，typescript 走 `/opt/products`。
  - 照 `git diff v0.23.0..v1.0.0 -- Dockerfile` 同步；比對 `docker/stage2-hook.sh` 的新 UID remap 邏輯與我們 entrypoint 的互動；加入 managed scope 檔。
- **`patches/buzz/Dockerfile`** (frontdoor)：
  - 重新驗證 `pm.build_env`／`write_install_stamp.py` 能 build。
  - 加入 Webapp bundle (§3) 與 managed scope 檔。
  - 寫死的 `--display-version 0.23.0`、`image-provenance.json` 的 `"version":"0.23.0"` 改成 1.0.0，順手讓 `scripts/upgrade.sh` 一起對齊。

### 9. config 版本

- 兩個 entrypoint 的 `OPC_CONFIG_VERSION` 52 → 57。53–57 都讀過，對 OPC 無害 (`clarify_timeout` 3600→90、`cache_ttl` auto、Labs 平台移出核心、MoA Codex 模型更換、`delegation.max_iterations` 250→不限)。
- **我的決定**：`delegation.max_iterations` 跟上游預設 (不限)。理由：參謀長的工作會派到 Paperclip，很少用 delegate；若成本失控，再以 managed scope 加上限。

### 10. container_boot 鏡像同步

上游 `_strip_container_argv_prefix` 多了 `_strip_python_launcher`。對照一次 `opc_is_dashboard_container`，並以 `tests/scientist.sh` 的 dashboard-role 那一列實測。

### 11. 文件

- **`AGENTS.md`**：pin 那一行；服務 port 清單 (Webapp 9120，loopback)；frontdoor 的描述 (常駐 gateway + Webapp)；不變量 2 的落點 (managed scope)。
- **`docs/agents/hermes-runtime.md`**：
  - dashboard 段落：觀察者、待淘汰、#160209 D3。
  - Webapp 的威脅模型。
  - cron ticker 會觸發。
  - managed scope 的用法與 list merge 的結論。
  - 潛伏 Buzz adapter 的事件紀錄。
- **SETUP.md**：`tailscale serve` 指令、`HERMES_WEBAPP_PUBLIC_URL`、手機網址；既有機器升版後的注意事項。
- **`.claude/skills/upgrade-opc-stack/references/risk-checklist.md`**：
  - 同步 patch 清單與維護成本標記。
  - Hermes 的驗證項目加上 Webapp 與「連線平台數 = 0」。
  - 每次升版檢查 #160209 是否有著落。

## 驗證

升版走 `upgrade-opc-stack` skill。**備份前**，先在現役 stack 記錄升版前的 git 身分值 (§2 golden 的來源)。備份三顆 volume 後，執行 `OPC_UPGRADE_ACK_FINDINGS=1 scripts/upgrade.sh hermes v1.0.0` (內含 `tests/migrations.sh hermes`)。接著：

- **既有 gate**：`tests/connectivity.sh`、`tests/scientist.sh`、`tests/memory-ingress.sh`、`tests/memory-scope.sh`、`tests/model-seed.sh`、`tests/hermes-default-env.py`、`tests/hermes-model-startup.py`、`tests/upgrade-preflight.sh`。
- **Buzz 實測**：傳一則訊息，收到回覆，記憶寫入 TencentDB。
- **無 messaging platform**：frontdoor 與 `hermes` 的 gateway status 都顯示 0 個已連線平台；frontdoor 的 gateway log 沒有 `platforms__buzz`。
- **單一 gateway 與監督**：
  1. frontdoor 內只有**一個** `gateway run`，由監督者啟動；
  2. 殺掉它之後監督者會重啟，Buzz 與 Webapp 都恢復；
  3. `docker compose restart frontdoor` 之後**立刻**發 Buzz 訊息：turn 等 gateway 就緒後完成，沒有另起 gateway。
- **turn 環境等效**：Buzz 與 Webapp 發起的 turn 內，`git config` 的身分／簽章 key 與 `BUZZ_OUTPUT_FORMAT`、`HERMES_ACP_SKIP_CONFIGURED_MCP`、`GIT_TERMINAL_PROMPT` 都等於 golden；`NOSTR_PRIVATE_KEY`、`GIT_CONFIG_PARAMETERS`、`BUZZ_PRIVATE_KEY`、明文 dashboard 密碼都不在 gateway env 裡。
- **Webapp gate (自動化)**：
  1. 未登入時 `/` 302、`/api/sessions` 401、`/api/ws` 403；
  2. 錯密碼 401，對密碼能登入；
  3. 登入後透過 `/api/ws` 送出一個 turn 並收到回覆，而且這個 session 出現在 dashboard 的 session 列表；
  4. 缺帳密時 `webapp_status` 為 unavailable、9120 沒有在 listen，**而 Buzz 照常**；
  5. host 上 9120 只 bind 在 127.0.0.1；
  6. 經 `tailscale serve` 的 HTTPS 網址 (MagicDNS 名稱) 通過 Host／Origin 檢查，可以登入並送出 turn。
- **多管道記憶**：
  1. 離線 (`tests/memory-ingress.sh`)：golden 加 Webapp 案例；裸 hex 名單仍能讓 Buzz 寫入；不同 channel 的相同 principal 字串不得互相冒用；
  2. 對抗：client 在 `prompt.submit` 自帶 provenance 或 `turn_author`，不得產生 capture；session-token 登入的 turn 不得寫入；
  3. live (`tests/memory-scope.sh`)：basic 登入的 Webapp turn 出現在 L0；同時間 cron 類的 turn 不寫入。
- **觀察者**：
  1. dashboard 的 `/api/ws`、`/api/pty` 已停用，SPA 沒有 Chat 分頁；
  2. 在 dashboard 容器以 env 執行 `attach_gateway(<scientist home>, start=True)`，不會啟動 gateway；
  3. dashboard 容器內沒有任何 gateway process。
- **managed scope**：在 dashboard 改 Kanban 或 `webapp` 相關 key，有效值仍是 OPC 的值。
- **手機實測**：以 tailnet HTTPS 網址開 Webapp，交代一件事給參謀長 (例如開一張 Paperclip 票)，確認它用的是參謀長的工具與身分，事後在 TencentDB 找得到這段記憶。
- 每個 profile 的 `config.yaml` 都只有一個 `platforms:`；state.db `schema_version` = 35；參謀長 home 沒有 cron 工作。

## 退版

照 skill 的 GATE B：先停服務，一起還原三顆 volume，checkout 升版前的 commit (`patches/` + compose)，然後 `scripts/upgrade.sh hermes v0.23.0`。

## 留給 builder 決定

- 監督者的實作形式，只要符合 §2 的 exit code 契約與環境條件。
- 新 patch 的名字、確切的程式形狀與 reason 字串。
- Kanban 的 list key 能不能放進 managed scope (§1)。
- git config 檔的確切路徑與 golden 的格式。
- memory ingress patch 的對位細節；觀察者、Webapp、記憶的 gate 放進既有 script 或另開新 script。
