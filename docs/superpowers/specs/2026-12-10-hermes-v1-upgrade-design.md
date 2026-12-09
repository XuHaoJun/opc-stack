# Hermes v0.23.0 → v1.0.0 升版設計

日期: 2026-12-10 · branch: `chore/hermes-v1.0.0`

## 意圖

把 Hermes 從 `v0.23.0` 升到 `v1.0.0`，範圍包含 gateway (`hermes`)、`hermes-dashboard`，以及 frontdoor 內 bake 的 Hermes。

使用者的工作方式決定了這次怎麼做：

- **平常幾乎都在 Buzz 上和參謀長 (Chief of Staff，frontdoor 的 Hermes) 交代事情**；Hermes dashboard 只偶爾拿來改 skill 或 config。
- **Buzz 不能用時，需要用手機直接對參謀長交代事情**。典型情況是 App／客戶端出問題、手機不在內網，但 stack 本身正常。

v1.0 有兩項改變和這兩點直接相關：

1. dashboard 的聊天改成「跑在該 profile 的 gateway 裡」(`dashboard.sessions` 預設 `gateway`)。dashboard 找不到 gateway 時會**自己啟動一個**，這在 OPC 的多容器拓撲裡會把參謀長的 gateway 搶到錯的容器。
2. gateway 可以自己提供 **Webapp** (`webapp.enabled`，改版後的 Desktop 介面) 在固定 port 上，並以 dashboard 的登入機制把關。

因此這次設計是：**手機備援通道 = 參謀長 gateway 自帶的 Webapp；dashboard 改成觀察者 (只看、可改檔案，不執行 turn)。** 舊的跨容器 native transport patch 不再需要。

## 實驗結果 (2026-12-10, 已清除)

用官方 image `nousresearch/hermes-agent@sha256:0e964bd7…` (與 v1.0.0 tag annotation 的 `dockerManifestDigest` 相同)，在獨立容器與獨立 volume 上開啟 `webapp: {enabled: true, host: 0.0.0.0, port: 9120}`，並設定 `HERMES_DASHBOARD_BASIC_AUTH_*`：

- 未登入：`/` 302 → `/login`；`/api/sessions`、`/api/config`、`/api/skills`、`/api/files` 回 401；`/api/ws` 回 403。公開的 `/api/status` 只露版本與健康狀態。
- 帳密登入：錯密碼 401，對密碼 200，cookie 在 tailnet IP 的 http 上正常運作 (`Secure` 只在 https 才加)。
- 第二個 process 執行 `ensure_gateway_runtime("/opt/data", idle_exit=True)` (`hermes acp` 用的就是這條) 接上既有的 gateway，沒有另起新的。
- **使用者用手機實測**：版面可用，送訊息有回覆，沒有發現不能當備援通道的問題。

## 目標

1. Buzz → frontdoor (`hermes acp`) → 參謀長 gateway 的對話路徑在 v1.0 照常運作，記憶 ingress 也包含在內 (`hermes-acp-memory-ingress.patch` 的能力完整保留)。
2. 手機以瀏覽器開參謀長 gateway 的 Webapp，登入後能直接交代事情。這和 Buzz 是**同一個 gateway、同一份 session store**，而且 Webapp 交代的事情和 Buzz 一樣會寫進 TencentDB 記憶 (§5b)。記憶寫入的設計要讓未來新增管道時不必改 policy。
3. 專家 lane (`agt-scientist`，Paperclip 經 `hermes:8642` `/v1`) 照常運作。
4. dashboard (`:9119`) 可以列出 session、看 Logs 與 thinking log、編輯 Config／Skills／Files，frontdoor home 與 `profiles/*` 都看得到 (保留「一次登入看到全部 agent」)。
5. 除了 frontdoor 與 `hermes` 兩個容器，**任何容器都不得啟動 gateway**。dashboard 不在自己的 process 裡執行 turn。
6. 升版完成後，`tests/migrations.sh hermes` 以及各 Hermes gate 全綠。

## 非目標

- dashboard 上的 Chat、session 改名／刪除／結束、cron「Run now」：在觀察者模式下以具名原因拒絕。聊天改走 Webapp 或 Buzz。
- 專家 (`agt-scientist`) 的 Webapp。手機備援只針對參謀長。
- 從 tailnet／LAN 以外的地方連 Webapp (公網、reverse proxy、`webapp.public_url`)。
- v1.0 的其他新產品面：Desktop App、Hermes Cloud、Machines、Inbox。
- Paperclip `v2026.1207.0` 升版另案處理。

## 反目標 (技術上能動，但算失敗)

- **參謀長的 gateway 跑在 frontdoor 以外的容器** (例如 dashboard 容器)。那裡沒有 buzz CLI、`.agent.nsec`、Buzz 的 netns；Buzz 和 Webapp 會接不上，或讓參謀長在錯的環境裡做事。
- 同一個 home 同時有兩個 gateway，或常駐 gateway 和 `hermes acp` 臨時啟動的 gateway 互相 replace，打斷進行中的 Buzz turn。
- Webapp 在任何情況下不經登入就能使用：缺帳密時要 fail closed，不能退回不登入。參謀長有 Buzz key、Paperclip board key 與 shell。
- Kanban 被重新打開 (不變量 2)。
- 升版「容器是綠的」，但 state.db／config 沒有真正前進。

## 限制

- 客製一律放 `patches/`，不碰 `upstream/` (不變量 7)；hermes patch 以 `patch -p1 --fuzz=0` 疊加。
- `patches/buzz/patches/*.patch` 同時被 `patches/buzz/Dockerfile` (frontdoor) 與 `patches/hermes/Dockerfile` (gateway/dashboard) 使用；frontdoor 的 Hermes tag 由 `scripts/upgrade.sh hermes` 對齊。
- frontdoor 以 `network_mode: service:buzz` 共用 buzz 的 netns，所以 **Webapp 的 port 要在 `buzz` service 上發佈**。這也代表 buzz 容器掛掉時參謀長同時失去網路，Webapp 救不了這個情況 (已向使用者說明並接受)。
- state.db schema 從 32 升到 35 (`persistence/sqlite/_schema_ddl.py`)，是**單向** migration。`hermes-data`、`hermes-profiles`、`frontdoor-hermes` 的備份是無條件的 (upgrade skill 步驟 4)。
- 不變量 8：`hermes` 容器不得掛 `frontdoor-hermes`。本設計不改動任何 volume 掛載。

## 考慮過的做法

| 做法 | 內容 | 取捨 |
|---|---|---|
| A. dashboard Chat + 跨容器 transport | 把約 680 行的 `hermes-native-shared-home.patch` + `hermes-native-tui.patch` 移植到 v1.0，並延伸到 dashboard 的 relay | dashboard 的 Chat 是 xterm 終端機，手機難用；patch 每次升版都要重寫 |
| B. dashboard 觀察者，無備援通道 | 刪掉 native patch，dashboard 只看不動；Buzz 掛時從 SSH 執行 `docker compose exec frontdoor hermes chat` | 最省；但使用者需要**手機**能操作，SSH 不符合 |
| C. `dashboard.sessions: legacy` | 維持 v0.23 的 in-process Chat | 使用者不要；上游標 deprecated；終端機介面在手機上難用 |
| **A2. 參謀長 gateway 自帶 Webapp + dashboard 觀察者 (已選)** | frontdoor 常駐參謀長的 gateway 並開 Webapp；dashboard 照 B 的規則只看不動 | 用上游原生功能，不需要跨容器 patch；手機介面已實測可用；代價是 frontdoor 要多管一個常駐 process，image 要多 build Webapp 的網頁 |

## 已決定的做法

### 1. frontdoor 常駐參謀長 gateway

- 現況：frontdoor 沒有常駐 gateway。`hermes acp` 每次以 `connect_gateway()` → `ensure_gateway_runtime(idle_exit=True)` 臨時啟動，閒置後就退出。Webapp 掛在 gateway 的 listener 上，所以 gateway 必須**常駐**。
- frontdoor 在 buzz-acp 之外，再監督一個 `hermes gateway run` (前景、不經 s6；frontdoor 是 buzz image，沒有 s6)。它以 uid 10000 與 nixagents 群組執行，走和 `hermes acp` **同一個** `/usr/local/libexec/hermes` wrapper (`patches/buzz/opc-hermes-acp.sh`)，讓兩條路徑的身分、`HOME`、gh 憑證環境一致。
- 監督條件：crash 後自動重啟；在 buzz-acp 開始接訊息前，常駐 gateway 應已在跑或正在啟動，讓 `hermes acp` 的 ensure 接上它，而不是自己另起一個 idle_exit gateway。如果仍發生競爭，必須由 v1.0 的 ensure／replace 機制收斂成一個，而且不打斷進行中的 Buzz turn (見驗證)。
- 這個 gateway 不跑任何 messaging platform：frontdoor home 沒有 platform token；`api_server` 維持關閉，以免和 `hermes` 容器的 8642 角色混淆。cron ticker 會跑，但參謀長 home 沒有排程工作，可以接受。

**turn 的環境不得取決於誰啟動了 gateway** (builder check 發現)。v1.0 的 `hermes acp` 不在自己的 process 裡跑 turn，工具、terminal、git 看到的是 **gateway process 的環境**，而 gateway 的環境繼承自啟動它的那個 process (`spawn_unmanaged_gateway` → `gateway_child_env(home, base=os.environ)`)。今天的 gateway 由 buzz-acp spawn 的 `hermes acp` 啟動，所以帶著 buzz-acp 給 agent 的環境：

- `default_agent_env` (`upstream/buzz/crates/buzz-acp/src/config.rs`)：`BUZZ_OUTPUT_FORMAT=agent`、`HERMES_ACP_SKIP_CONFIGURED_MCP=1`；
- git runtime (`crates/buzz-acp/src/git.rs`)：`GIT_CONFIG_COUNT/KEY_n/VALUE_n` 裝上 agent 身分 (agent 模式的 author/committer + nostr 簽章 + relay 驗證 helper，keyfile 放在私有暫存目錄)、PATH 前綴、`GIT_TERMINAL_PROMPT=0`、`BUZZ_PRIVATE_KEY`、`BUZZ_RELAY_URL`、`BUZZ_GIT_IDENTITY=agent`；
- 並拿掉 `GIT_CONFIG_PARAMETERS`、`NOSTR_PRIVATE_KEY`。

改成常駐之後，**我的決定**：

1. **只有監督者能啟動參謀長的 gateway。** frontdoor 的 `hermes acp` 改為只 discover、不 ensure，作法是共用 §3 切點 1 的機制 (`ensure_gateway_runtime` 降級成 discover)。旗標名要通用化 (例如 `OPC_HERMES_GATEWAY_ATTACH_ONLY=1`)：dashboard 與 frontdoor 的 acp wrapper 都設，常駐 gateway 的監督者不設。gateway 重啟的那幾秒，Buzz turn 會等 discover 的 timeout，或明確失敗，不會另起一個環境不同的 gateway。
2. **監督者以 buzz-acp 的方式重建同一組 agent 環境**再啟動 gateway：上面的靜態變數照抄；git agent 身分從 frontdoor 已有的 `$HERMES_HOME/.agent.nsec` 推導，keyfile 放在監督者擁有的 0700 私有目錄 (不能沿用 buzz-acp 的暫存目錄，它跟著 buzz-acp 的生命週期走)。兩者的 source of truth 是 buzz-acp 的 `git.rs`／`config.rs`，所以要有 gate 在 turn 內實測 `git config user.name`、簽章設定、`BUZZ_OUTPUT_FORMAT`，上游一改就會被抓到 (見驗證)。
3. 理由：不需要先弄清楚參謀長會不會 commit／push，只要保證「升版前後，同一個 turn 看到的環境等效」，就不會悄悄改變它的身分。

### 2. Webapp 設定與發佈

- frontdoor entrypoint 在參謀長的 `config.yaml` reconcile 出 `webapp: {enabled: true, host: 0.0.0.0, port: 9120}`。這是 OPC 擁有的設定，和現有 `kanban` 區塊同一種做法 (要注意 hermes-runtime.md 記錄的「逐行精確比對」坑：dashboard 會寫回這個檔，reconcile 必須認得註解或空白的寫法變體，否則會在檔尾 append 第二個 `webapp:`)。
- `buzz` service 發佈 `${HERMES_WEBAPP_PORT:-9120}:9120`，bind 方式和 dashboard 的 9119 一樣。
- **我的決定**：登入沿用 dashboard 的同一組帳密 (`.env` 的 `HERMES_DASHBOARD_USERNAME`／`PASSWORD`)，以 `HERMES_DASHBOARD_BASIC_AUTH_*` 傳給 frontdoor。理由：同一個 operator，沒必要多記一組。compose 以 `:?` 強制必填，所以缺帳密時 frontdoor 起不來，不會出現不登入就能用的 Webapp。
- Webapp 的網頁 (`apps/desktop/dist-webapp`) 要進 frontdoor image。上游 Dockerfile 用 `webapp_build` stage (`apps/desktop/scripts/build-webapp.mjs`)；要在 frontdoor Dockerfile 自己 build，或從 hermes image 的 build stage 取用，交給 builder 決定。

### 3. dashboard 觀察者 patch (新增)

新增 `patches/buzz/patches/hermes-dashboard-observer.patch`，只受 env 控制，不放 image 層級的 ENV：切點 1 讀 §1 的通用 attach-only 旗標 (dashboard 與 frontdoor 的 acp wrapper 都設)；切點 2 讀 `OPC_HERMES_DASHBOARD_OBSERVER=1`，只在 `hermes-dashboard` service 設。`hermes` 容器兩個都不設。

行為定義：**一律拒絕**。不論目標 home 的 gateway 活著或閒置，dashboard 都不連、不啟動、不在本地執行，並回具名原因 (例如「OPC: dashboard is observer-only; chat via Buzz or the Webapp on :9120」)。在 OPC 拓撲裡「接得到就接」沒有意義：gateway 的 `api_origin` 是對方容器的 loopback，從 dashboard 永遠連不到。

兩個切點 (builder check 發現 `attach_only_reason()` 單點不夠：Chat 頁的 `/api/pty` 開 `hermes --tui`，選了 profile 時會走 `ui-tui/scripts/gateway_bootstrap.py` → `gateway_runtime_attach.attach_gateway(start=True)` → `ensure_gateway_runtime`，完全不經 `attach_only_reason`，而且起的是帶 platform 與 cron 的完整 gateway)：

1. **`gateway_runtime.ensure_gateway_runtime()`**：旗標開時降級成只 discover，不啟動。這是全 process 的保險，PTY 子程序繼承 compose env，所以 TUI、cron run-now、`connect_gateway()` 的預設 ensure 都蓋得到。
2. **`web_server_session_relay` 的 dial 入口** (`_resolve_gateway` 或 `dial_gateway`)：旗標開時，在 discover **之前**就以 OPC reason 拋 `GatewayUnavailable(local=False)`，而且 `SessionRelay` 的 keeper 不啟動。這樣參謀長的常駐 gateway 雖然一直活著，dashboard 也不會 mint ticket、不會出現 `dial_failed`、不會每 30 秒重試寫 log。

**不要**改 `attach_only_reason()`：它非 None 時 `hosted_rooms_on_gateway()` 會回 False，dashboard process 就會自己啟動 `HostedRoomService`，變成 frontdoor home 的 hosted room owner。

`/api/pty` 保留：它開的 TUI 會因為切點 1 接不上、顯示錯誤，但不啟動任何東西。session 改名／刪除 (`_mutate_via_gateway_owner`) 只做 discover，會以連線失敗告終；這屬於非目標，接受這個結果。

### 4. 刪除跨容器 native transport

- 刪除 `hermes-native-shared-home.patch`、`hermes-native-tui.patch`，以及兩個 Dockerfile 裡 COPY、`patch` 它們的步驟和 `OPC_HERMES_SHARED_NATIVE=1`。
- 刪除 `tests/fixtures/hermes-native-shared-home.py`、`tests/fixtures/hermes-native-relay.py`；`tests/scientist.sh` 第 402–405 行兩條 native check 改成觀察者檢查 (見驗證)。
- `scripts/upgrade-preflight.sh` 拿掉兩個 native probe，改加觀察者 patch 的 apply probe；`tests/upgrade-preflight.sh` 同步調整。
- SETUP.md 第 154–168 行一帶的 native transport 說明，改寫成觀察者模式 + Webapp。

### 5. 移植 `hermes-acp-memory-ingress.patch`

上游把 `hermes_state_*` 約 60 個模組重構進 `persistence/` package，`hermes_state_runtime` 已經不存在：

- `RuntimeStoreError` 在 v1.0 的對應是 `persistence.core.errors.AuthorityRefusal` (上游 `gateway/session_teammate_waits.py` 就這樣 alias)，它仍是 `ValueError` 子類，原本 `except ValueError` 的語意不變。
- `list_session_admissions` 移到 `persistence/sqlite/authority/_admission_store.py`，第一個參數從 `db` 改成 `holder` (StoreHolder)。

patch 的**行為**不變 (記憶 ingress 的結構化 provenance，見 `2026-09-11-memory-ingress-structural-provenance.md`)，只重新對位到 v1.0。`tests/fixtures/hermes-gateway-memory-ingress.py` 一起改。

### 5b. 多管道記憶寫入 (Webapp 是第二個管道)

**使用者的決定**：Webapp 交代的事情**要**寫進 TencentDB 記憶，而且未來會有更多管道。因此這次不幫 Webapp 開特例，而是把記憶 ingress 從「只認 Buzz」通用化成「認任何**已驗證身分**的管道」。信任模型完全沿用 `2026-09-11-memory-ingress-structural-provenance.md`：文字永遠不是證據、沒有結構就不寫、只寫可信寫入者的 trigger。

**現況與缺口**：plugin (`patches/hermes/memory_tencentdb/ingress.py`) 只讀 `_meta.buzz.memoryEvents`，以 `authorPubkey ∈ MEMORY_TRUSTED_WRITERS` (64-hex) 判斷是否寫入。Webapp 的 turn 沒有這個結構，會以 `no-memory-events` 被丟掉。v1.0 gateway 的 `turn_author` 只在 bot relay 轉送時才會蓋 (`tui_gateway/methods_prompt.py`：「turn author is stamped by the gateway, never by a client」)，一般 Webapp turn 是 None。不過 Webapp 連線在 `/api/ws` 接受時已經過 dashboard 登入，gateway 知道登入的 principal (`web_server_session_relay.ticket_subject` 的同一套規則)。

**通用契約** (擴充原 §3 wire 契約；Buzz 的現有欄位不變，向後相容)：

- 每個 memory event 多兩個欄位：`channel` (`"buzz"`、`"webapp"`、未來的 `"telegram"`…) 與 `principal` (該管道內穩定、已驗證的身分：Buzz 是 author pubkey hex；Webapp 是登入的 username)。沒有 `channel` 的舊 Buzz event 一律視為 `buzz`，principal = `authorPubkey`。
- **蓋章只能發生在驗證身分的那一端**，而且只能由伺服器端程式蓋，絕不取自 client 送來的參數 (與上游 `_turn_author` 同一原則)。Buzz 由 buzz-acp 從 relay event 蓋 (既有)。Webapp 由 gateway 在 `/api/ws` 已驗證的連線上，於 prompt 收件時蓋：`content` = 使用者送出的原始 prompt 文字 (不含附件、不含 Hermes 附加的 context)，`role` = `trigger`。client 在 `prompt.submit` 裡自帶任何看起來像 provenance 的欄位，都要被拒或忽略。
- **信任名單變成「管道:身分」**：`MEMORY_TRUSTED_WRITERS` 的項目寫成 `<channel>:<principal>`；裸的 64-hex 仍代表 `buzz:<hex>` (向後相容，既有 `.env` 不用改)。
- **我的決定**：Webapp 的可信身分預設是 dashboard 的登入 username (`.env` 的 `HERMES_DASHBOARD_USERNAME`)，由 compose 自動加進 frontdoor 的名單 (`webapp:<username>`)。理由：能通過那組帳密登入的就是 operator 本人，和 Buzz 上 owner 的 pubkey 是同一個人。
- **policy 不變**，只是比對的 key 換成 `channel:principal`：沒有結構不寫 (`no-memory-events`)；`role != trigger` 不寫；principal 不在名單不寫 (`untrusted-writer`)；內容空不寫。cron、heartbeat、subagent、bot relay、未打 patch 的路徑都沒有結構，一律不寫。
- **歸屬**：L0 仍然沒有 author／channel 欄位 (原 spec §6 的上游限制)，所以各管道的記憶進同一個池，`channel` 只進 ingress log。這和今天相同，也符合「同一個人、不同窗口」。
- **加新管道的成本** = 一個在驗證邊界蓋章的 adapter + 名單裡一個 `<channel>:<principal>` + golden fixture 一個案例；policy 程式不用改。

**落點**：Webapp 的蓋章是 hermes 端的改動，併入 §5 移植後的 memory ingress patch (要不要改名成不只代表 ACP 的名字，由 builder 決定)；plugin 的解析與名單格式在 `patches/hermes/memory_tencentdb/` (frontdoor 與 hermes 兩份要同步，見 AGENTS.md 檔案地圖)。

### 6. Dockerfile 對齊上游

- **`patches/hermes/Dockerfile`**：上游前端從 npm 改成 pnpm (`package-lock.json` 不存在了；改成 `pnpm-lock.yaml`、`pnpm-workspace.yaml`、`.npmrc`，以 `pm.ensure("pnpm")` 安裝，用 `node-deps*.mjs`、`pnpm-lock.mjs`)，另外多了 `setup.py`、`--extra matrix-e2ee`、`/etc/hermes/build-uid`、typescript 走 `/opt/products`。照 `git diff v0.23.0..v1.0.0 -- Dockerfile` 同步，保留 OPC 自己的段落。`docker/stage2-hook.sh` 的新 UID remap／re-own 邏輯與我們 entrypoint 的互動要比對一次 (`profiles` 仍由 stage2 第 353 行的迴圈 chown)。
- **`patches/buzz/Dockerfile`** (frontdoor)：`pm.build_env` 與 `write_install_stamp.py` 在 v1.0 都還在，需要重新驗證能 build。此外要加上 Webapp 的網頁 (§2)。同一段的 `write_install_stamp` 參數 (`--base-version`、`--display-version 0.23.0`) 與 `image-provenance.json` 的 `"version":"0.23.0"` 是寫死的，`scripts/upgrade.sh` 只改 `git clone --branch`，不會更新它們，要手動改成 1.0.0。也值得順手讓 upgrade.sh 一起對齊，由 builder 決定。

### 7. config 版本與 seed

- 兩個 entrypoint 的 `OPC_CONFIG_VERSION` 52 → 57。53–57 這五步都讀過，對 OPC 都無害 (`clarify_timeout` 3600→90、`cache_ttl` auto、Labs 平台移出核心、MoA Codex 模型更換、`delegation.max_iterations` 250→不限)。
- **我的決定**：不在 seed 寫 `delegation.max_iterations`，跟上游預設 (不限)。理由是參謀長的工作會派到 Paperclip，很少用 delegate；若之後發現成本失控，再以 seed 加上限。
- Kanban 的 seed key (`agent.disabled_toolsets: [kanban]`、`kanban.dispatch_in_gateway/review_dispatch/auto_decompose: false`) 在 v1.0 仍然有效，不用改。

### 8. container_boot 鏡像同步

上游 `_strip_container_argv_prefix` 多了 `_strip_python_launcher`。`patches/hermes/hermes-entrypoint.sh` 的 `opc_is_dashboard_container` 要對照一次。我們的 dashboard command 是 `["dashboard", ...]`，預期不受影響，但要以 `tests/scientist.sh` 的 dashboard-role 那一列實測。

### 9. 文件

- `AGENTS.md`：pin 那一行、服務 port 清單 (加 Webapp 9120)、架構段落中 frontdoor 的描述 (改成常駐 gateway + Webapp)。
- `docs/agents/hermes-runtime.md`：「dashboard 的例外」段落要更新。dashboard 不再執行 agent，所以「dashboard Chat 讀得到參謀長 key」的前提變了；但 dashboard 仍以 uid 10000 掛著兩顆 volume，Files 頁面還是能讀 `.agent.nsec`，結論不變，只更新原因。另外新增 Webapp 的段落：它就是參謀長本人，信任邊界等同 dashboard 帳密。
- SETUP.md：手機備援的用法 (tailnet 網址、帳密)。
- `.claude/skills/upgrade-opc-stack/references/risk-checklist.md`：同步 native patch 的描述；Hermes 的驗證項目加上 Webapp。

## 驗證

升版走 `upgrade-opc-stack` skill：先備份三顆 volume，再執行 `OPC_UPGRADE_ACK_FINDINGS=1 scripts/upgrade.sh hermes v1.0.0` (內含 `tests/migrations.sh hermes`)。接著：

- **既有 gate**：`tests/connectivity.sh`、`tests/scientist.sh`、`tests/memory-ingress.sh`、`tests/memory-scope.sh`、`tests/model-seed.sh`、`tests/hermes-default-env.py`、`tests/hermes-model-startup.py`、`tests/upgrade-preflight.sh`。
- **Buzz 實測**：在 Buzz 傳一則訊息，收到回覆，記憶寫入 TencentDB。
- **單一 gateway**：Buzz 對話之後，frontdoor 容器內只有**一個** `gateway run` process，而且它是監督者啟動的。殺掉它之後，監督者會把它重啟，接著 Buzz 與 Webapp 都恢復；重啟期間到達的 Buzz turn 不會讓 `hermes acp` 另起 gateway。
- **turn 環境等效** (§1)：在 Buzz 發起的 turn 與 Webapp 發起的 turn 內，各跑一次 `git config user.name`／`user.email`／簽章相關 key、`echo $BUZZ_OUTPUT_FORMAT $HERMES_ACP_SKIP_CONFIGURED_MCP $GIT_TERMINAL_PROMPT`，結果與升版前 (buzz-acp 啟動的 gateway) 相同，而且 `NOSTR_PRIVATE_KEY`、`GIT_CONFIG_PARAMETERS` 不存在。升版前的值在備份前先記錄下來。
- **Webapp gate (新)**，可以自動化：
  1. 未登入時，`/` 302、`/api/sessions` 401、`/api/ws` 403；
  2. 錯誤密碼 401，正確帳密能登入；
  3. 登入後透過 `/api/ws` 送出一個 turn 並收到回覆，而且這個 session 出現在 dashboard 的 session 列表 (同一份 store)；
  4. 拿掉 `HERMES_DASHBOARD_*` 帳密時 compose 拒絕啟動 (fail closed)。
- **多管道記憶 (§5b)**：
  1. 離線 (`tests/memory-ingress.sh`)：golden fixture 加 Webapp 案例；裸 hex 名單仍能讓 Buzz event 寫入 (向後相容)；`webapp:<username>` 在名單才寫；不同 channel、相同 principal 字串不得互相冒用 (`buzz:alice` ≠ `webapp:alice`)。
  2. 對抗：client 在 `prompt.submit` 自帶 provenance 欄位，不得產生 capture。
  3. live (`tests/memory-scope.sh`)：透過已登入的 `/api/ws` 送一個 turn，它出現在 TencentDB L0；同時間 cron／heartbeat 類的 turn 不寫入。
- **觀察者檢查** (取代 scientist.sh 的兩條 native check)：參謀長的常駐 gateway 活著時，
  1. dashboard 對 frontdoor home 與 `agt-scientist` 的 `/api/ws` 都以 OPC reason 拒絕，不是 `dial_failed`；
  2. 在 dashboard 容器以 env 執行 `gateway_runtime_attach.attach_gateway(<scientist home>, start=True)` (模擬 Chat 頁 TUI 的路徑)，不會啟動 gateway；
  3. 上述動作後，`hermes-dashboard` 容器內沒有任何 gateway process，dashboard log 沒有週期性的 relay keeper warning。
- **dashboard 手動檢查**：session 列表看得到 Buzz 與 Webapp 的對話；改一個 skill／config 欄位能存檔，而且 Kanban 仍是關的，`webapp:` 區塊也沒被重複 append。
- **手機實測**：以 tailnet 網址開 Webapp，登入後交代一件事給參謀長 (例如開一張 Paperclip 票)，確認它用的是參謀長的工具與身分。
- 每個 profile 的 `config.yaml`，`grep -c '^platforms:'` 都是 1；frontdoor 的 `grep -c '^webapp:'` 是 1；state.db `schema_version` = 35。

## 退版

照 skill 的 GATE B：先停服務，一起還原三顆 volume，checkout 升版前的 commit (`patches/` + compose)，然後 `scripts/upgrade.sh hermes v0.23.0`。

## 留給 builder 決定

- frontdoor 常駐 gateway 的監督機制 (entrypoint 內的 restart loop、小型 supervisor，或其他)，只要符合 §1 的條件 (含 agent 環境重建與 attach-only)。
- 通用 attach-only 旗標的確切名字。
- Webapp 網頁要在 frontdoor Dockerfile 自己 build，或從 hermes image 的 build stage 取用。
- 觀察者 patch 的確切程式形狀 (要 patch 哪幾行、reason 字串)，條件是：兩個切點、不動 `attach_only_reason()`、不 local fallback、只受 compose env 控制。不要用上游的 `profiles_run_elsewhere` 機制實作，它會讓 config／file 請求回 409，違反目標 4。
- `hermes-acp-memory-ingress.patch` 的對位細節。
- 觀察者檢查與 Webapp gate 放進 `tests/scientist.sh`，或另開新的 gate script。
