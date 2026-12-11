# Hermes：派工、專家與憑證

[返回 AGENTS.md](../../AGENTS.md)；以下路徑均相對於 repo 根目錄。

## 前門身分與派工規則

- **「hermes 不自己實作」這條規則住在 `SOUL.md`, 不是 skill 也不是 `config.yaml`**。三個位置都試過, 只有一個成立:
  - **skill 不行** — skill 只能影響「已經決定載入它」的 model, 而「不要自己做」必須在那個決定**之前**就成立。實測反例: 請 frontdoor prototype 一個小工具, 它把整個 app 寫進自己的 home、上傳到 Buzz media, **一張 ticket 都沒開**。
  - **`config.yaml` 的 `agent.system_prompt` 也不行** — 那個 key 由 `cli.py` 的 `class HermesCLI` 解析 (`resolve_ephemeral_system_prompt`), 只對 `hermes chat` 生效。**ACP lane 完全不讀** (`acp_adapter/session.py` 建 `AIAgent(**kwargs)` 時沒傳 `system_prompt`), 而 frontdoor 跑的正是 `hermes acp`。與 `completion_queue` 只被 cli.py / gateway 消耗是同一類的 lane 落差。
  - **`SOUL.md` 才對** — `AIAgent` 自己組 prompt 時會讀 (`agent/system_prompt.py` → `load_soul_md`, 且 scope 在 agent 自己的 `HERMES_HOME`), 所以**每個 lane 都吃得到**。兩個 image 各 bake 一份 `/opt/hermes/SOUL.md`, entrypoint 每次開機覆蓋進 home (與 skill 同一套機制)。兩份必須逐字相同, `scripts/prepare.sh` 會擋。
  lane 表繼續留在 skill (那是會變的細節), 「你不是實作者」是常駐約束。
- **runtime 自寫的 skill 要退役就刪掉, 不要原地改名**: hermes 找 skill 是遞迴掃描且認 frontmatter `name:` (`tools/skills_tool.py` `_collect_skill_candidates`), 唯一被跳過的是 `agent/skill_utils.py` `EXCLUDED_SKILL_DIRS` (含上游 curator 的 `.archive`)。曾經有一段 entrypoint 把命中某個 marker 的 skill 改名成 `*.retired.<ts>` 當隔離, 結果兩頭壞: (1) 被「隔離」的 `opc-ticket-ops` 照樣能用原名載入, 還被 agent 持續改寫, 前門照它的舊 preview 流程派工, 一個 preview 拆成 OPC-256..259 四張票; (2) 它連 image 自己帶的 `paperclip-api` 也改了名, 下次開機重新同步一份, 兩份同名 → hermes gateway 的 `skill_view("paperclip-api")` 回 `Ambiguous skill name`, 專家 lane 讀不到現行派工規則。該段已移除、殘骸已刪。**規則衝突的處理在 SOUL.md**「Shipped skills are the current rules」, 不靠檔案系統戲法。
- **`config.yaml` 不是放「必須成立的規則」的地方**: seed 是「不存在才寫」, 而且 **hermes 會自己遷移它** — frontdoor 的 volume 被遷到 `_config_version 37` 的過程中 **`system_prompt` 整個不見了**, 於是它有很長一段時間在**沒有 system prompt** 的狀態下跑, 而沒有任何地方會顯示這件事。config.yaml 現在只放對話語氣與 Buzz 發文機制, 且每次開機 reconcile。
- **派工路由住在 `paperclip-api` skill, 不在 system_prompt**: hermes 是決定 assignee 的那一層 (Paperclip 在本 stack 沒有自動路由 — agents 的 `reportsTo=null`、org 扁平, 未指派的 ticket 沒人會醒)。lane 表 (`engineering`→`Fullstack Engineer` / `prototype`→`Prototyper` / `research`→`Scientist`) 放 skill 的理由: skill 由 image 在每次開機同步進 **兩個** hermes home (frontdoor 與 gateway), 而 `config.yaml` 的 system_prompt 是 per-home 且 dashboard 可編輯 — 規則放 prompt 會分歧。**改 skill 要同時改 `patches/buzz/skills/` 與 `patches/hermes/skills/` 兩份** (內容必須相同)。channel 層的 `platforms.<name>.channel_overrides[channel_id]` 可覆寫 system_prompt/model, 但那是 per-platform × per-channel-id, 只適合當加速器, 不要拿來當路由機制。

## 專家隔離、租約降級與 dashboard 的例外

**專家 agent 住在 `hermes-profiles` volume, 而 `hermes` 容器不得掛 `frontdoor-hermes`。**
兩顆 volume 分開不是整理癖: `frontdoor-hermes` 根目錄有參謀長的 `.agent.nsec`
(600 uid 10000), 而專家跑在**同一個 uid**, hermes 的 cross-profile guard 又不涵蓋
terminal tool (`agent/file_safety.py:427`, 上游原話「Soft guard, NOT a security boundary: the agent runs as the same OS user」)。
整顆掛進去 = 一行 `cat` 就拿到參謀長的 Buzz 身分, 之後它發的文都掛在參謀長名下。
dashboard 兩顆都掛是刻意的 —— 那是「一次登入看到全部 agent」的來源
(`list_profiles()` 列舉 `$HERMES_HOME/profiles`)。

**但 dashboard 不是「只讀不跑」——它會跑 agent, 而且那條路徑拿得到參謀長的 key。**
`/chat` 頁面在 xterm.js PTY 裡跑一個真的 hermes
(`upstream/hermes/hermes_cli/web_server.py:2508`), 並且支援 per-request 的
`HERMES_HOME` override (`:17438` 一帶的 profile scoping)。那個容器同時掛
`frontdoor-hermes`(根目錄有參謀長的 `.agent.nsec`) 與 `hermes-profiles`, 又以
uid 10000 跑 —— 所以**人**在 dashboard 上選 `agt-scientist` 然後開 Chat, 拿到的
shell 讀得到那把 key。buzz wrapper 的 profile guard 擋不住這條: wrapper 尊重
已經設好的 `BUZZ_PRIVATE_KEY`, 而 shell 裡本來就能 `cat`。

**(v1.0.0 更新: `OPC_HERMES_DASHBOARD_OBSERVER=1` 只關掉上面這條 `/chat` shell 路徑 (`/api/console`、`/api/pty`、`/api/host-terminal`、`/api/ws`、`/api/pub`、`/api/events` 這些 WebSocket 端點), 但暴露**沒有消失**: HTTP Files API 不受該旗標管。dashboard 容器的 `HERMES_HOME=/opt/data` 就是前門 home, `_managed_files_policy` 把 Files 的根鎖在那裡; `/api/files/read` (`hermes_cli/web_routers/files.py`) 與 `/api/fs/read-text` 只拒絕上游 `_is_sensitive_filename` denylist 上的檔名 (`.env`、`auth.json`、`.netrc` 等), 而 OPC 鏡像進前門 home 的四個 key 檔 —— `.agent.nsec` (參謀長的 Buzz key)、`.paperclip-api.key` (board key)、`.opc-control.key` (event-bridge 讀取 API key) 與 `.opc/git/.nostr-key` (agent git 簽章 key) —— 都不在清單上; 它們是 600、uid 10000, dashboard 也是 uid 10000, 所以經驗證的 operator 在 Files 頁仍讀得到。結論與下面兩個限定條件不變: operator 主動發起的已接受代價, 自主專家碰不到。見「dashboard：觀察者」。)**

**這是已知且接受的代價, 不是漏洞回報。** 兩個限定條件是它可以被接受的原因:
(1) 這條路徑**由人發起**, 不是 agent 自主 —— 專家 agent 自己跑在 `hermes` 容器,
那裡**沒有** `frontdoor-hermes`(本不變量的第一句), 所以自主執行永遠碰不到;
(2) 能開 dashboard 的人已經有 `HERMES_DASHBOARD_BASIC_AUTH_*`, 也就是已經是
operator。**不要為此拿掉 dashboard 的 `frontdoor-hermes` 掛載** —— 那會毀掉
「一次登入看到全部 agent(含參謀長)」這個使用者明確選擇的性質; 要換掉這個取捨
是使用者的決定。真正被機器守住的是 `hermes` 容器那半邊, 由
`tests/scientist.sh` 的兩條結構檢查釘住 (不掛 `frontdoor-hermes`、
uid 10000 讀不到 `/keys/agent.nsec`)。

**專家之間不隔離** (同容器同 uid), 這是換 8 倍記憶體的顯式取捨: 每專家一容器是
~118MB × N (Python heap 是 RssAnon, 行程間不共享), multiplex 是 ~148MB + ~9MB × N
(量測見 `docs/superpowers/specs/2026-08-20-scientist-expert-profile-design.md` §4.6)。
要對某個專家硬隔離, 用上游 `container_boot.py` 的 per-profile s6 slot, 資料不用搬。

**專家的 devenv 租約壞掉時只降級專家, 不擋 gateway。** `hermes` 用
`service_completed_successfully` 等 `devenv-expert-leases` 是為了排序 (乾淨
`setup.sh` 必須先有租約檔才輪到 profile seeding), 但那條邊同時意味著 one-shot 任何
非零 exit 都會讓整個 agent runtime 起不來 —— valkey 槽位用罄 (`devenv` exit 3)、salt
輪替、admin 密碼錯, 全都算。所以 one-shot **一律 exit 0**, 失敗時印
`[devenv-expert-leases] WARNING`(並把 provisioner 輸出裡的密碼遮掉再印), 讓專家退化成
「沒有 `DATABASE_URL`/`VALKEY_URL`」而不是全棧起不來。與
`patches/paperclip/opc-devenv-seed.sh` 同一個立場: devenv 的問題要在**用到資源時**炸,
不是在開機時。偵測器是 `tests/scientist.sh` 的 `── devenv lease ──` 三條
(含一條真的用租約 `psql` 連上去), 修完重跑
`docker compose up devenv-expert-leases` 即可 —— 它是冪等的。

**dashboard 容器的 `command` argv[0] 必須是 `dashboard`** —— upstream 用
`/proc/1/cmdline` 判斷要不要跳過 profile reconcile, 判錯就是兩個容器搶
`logs/gateways/<profile>/lock` 的 s6-log restart storm。

**dashboard 必須等 frontdoor 先 seed 它的 `config.yaml`。** upstream stage2 hook 會把
`cli-config.yaml.example` 複製進沒有 `config.yaml` 的 home; 乾淨安裝時 frontdoor 還在首次
mise install, dashboard 先到就把模板寫進 frontdoor home, frontdoor 於是跳過自己的 seed ——
參謀長沒有 memory provider、模型是模板的 `anthropic/claude-opus-4.6`, 每個 Buzz turn 都
`Internal error`。`hermes-entrypoint.sh` 的 dashboard 分支因此在 dispatch 前等待
(`OPC_DASHBOARD_HOME_WAIT_S`, 預設 900s, 逾時 exit 交給 restart policy, 絕不自己 seed)。
dashboard 一看到檔案就跑 stage2 config migration, 所以 frontdoor 的 seed **必須寫到暫存檔再 rename** —— 直接 `cat >` 會先出現一個空檔, dashboard 讀到 schema 0 就把它「migrate」成只剩 `_config_version` 的檔 (實際在 rehearsal 發生過)。`tests/hermes-model-startup.py` 與 `tests/frontdoor-units.sh` 第 7 項釘住。已中招的 home: 把 `config.yaml` 移開後重啟 frontdoor。

## Hermes v1.0.0：常駐參謀長 gateway、Webapp 與 managed scope

設計與審查紀錄: `docs/superpowers/specs/2026-12-10-hermes-v1-upgrade-design.md`。

### Managed scope：OPC 擁有、改不掉的設定

OPC 必須成立的設定放上游的 managed scope: build 時 `COPY` 進 image 的 `/etc/hermes/config.yaml` (root 擁有、0444; 來源 `patches/{hermes,buzz}/managed-config.yaml`)。Hermes 每次載入都把它 deep-merge 在 home 的 `config.yaml` 之上, `save_config` 也會把這些 leaf 從使用者寫入剝掉, 所以 dashboard、migration、agent、人都無法讓別的值留下來。這取代了舊的「逐行比對 reconcile」(上面記錄過它會重複 append 整塊) 與不變量 2 的「seed 一次」。**model/provider/memory 不在這裡**, 它們跟著 `.env`, 仍由 entrypoint seed (`opc-model-seed.sh`)。

- **list 是覆寫, 不是合併** (Task 6 對 v1.0.0 實測): 使用者寫 `agent.disabled_toolsets: [foo]`, 解析結果是 `[kanban]`。所以 operator **不能**在某個 home 另外加 `disabled_toolsets`; 要多關一個 toolset 就改 managed-config (兩份, 見下)。mapping 則是 per-leaf, managed 沒碰的兄弟 key 仍歸使用者。
- **`${VAR}` 只展開 process env, 不讀 home 的 `.env`**, 而**沒定義的變數會原樣留下 `${…}` 字面值** (例如字面的 `public_url` 會直接讓 Webapp 關掉)。所以 `frontdoor-entrypoint.sh` 與 `opc-gateway-supervisor.sh` 一律把 `HERMES_WEBAPP_PUBLIC_URL`、`HERMES_DASHBOARD_BASIC_AUTH_USERNAME`、`HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH` 設成「已定義但可為空」; 空字串才是上游的「未設定」。新增 `${VAR}` 欄位時照辦。
- **buzz 那份必須是 hermes 那份的超集 (同值)** (R10): `hermes-dashboard` 跑 hermes image, 卻編輯**frontdoor 的** home, 它的 `save_config` 會剝掉「hermes image 的 managed-config 管的 leaf」; 若 buzz 那份沒有同一個 leaf, 這個 leaf 就從 frontdoor 的檔案被剝掉, 之後再也沒人強制它 (Kanban 會被靜靜開回來)。`scripts/prepare.sh` 的 `check_managed_superset` (`scripts/check-managed-superset.py`) 在兩者漂移時擋 build; 它比的是 leaf 不是行, host 沒有 PyYAML 時用內建的 flow-style 解析器 (兩份檔都只能是「一個頂層 key 一行 `key: {…}`」), 讀不懂的形狀 exit 2 並提示安裝 `python3-yaml`, 兩條路徑由 `tests/managed-superset.sh` 釘住。frontdoor 專屬的 key (`webapp.*`、`dashboard.basic_auth`、`platforms.api_server`) 只在 buzz 那份。
- 既有 volume 裡舊 seed 寫入的同名 key 可以留著, managed scope 在其上覆蓋。
- 內容: 兩份共有 `platforms.buzz.enabled: false`、`security.allow_lazy_installs: false`、Kanban (`agent.disabled_toolsets: [kanban]` 與 `kanban.dispatch_in_gateway|review_dispatch|auto_decompose: false`)。frontdoor 另有 `platforms.api_server.enabled: false` (見下)、`webapp.*`、`dashboard.basic_auth.{username,password_hash}`。`dashboard.basic_auth` 的 pin 是故意的: 沒有它, home 的 `config.yaml` 自己寫一組 basic_auth 就能在 `.env` 帳密為空時打開 Webapp (`tests/frontdoor-units.sh` 第 6 項釘住)。

### frontdoor 的常駐 gateway

- `frontdoor-entrypoint.sh` 以 `setsid` 起 `opc-gateway-supervisor.sh`, 它跑 `hermes gateway run --external-supervisor` (經與 `hermes acp` 同一支 `/usr/local/libexec/hermes` wrapper, uid 10000 + nixagents 群組), 永遠不用 `--replace`。上游的外部監督契約: exit **75** 立即重啟; exit **78** (config 致命錯誤) 停住並印 FATAL, 容器不退; 其他退出以 1, 2, 4 … 30 秒退避。log: `$HERMES_HOME/logs/gateway-supervisor.log` (frontdoor home; 超過 5 MiB 只在兩次 child 之間輪替), 狀態行同時進 `docker compose logs frontdoor`。**容器停止時沒有 graceful drain, 監督者也收不到 TERM**: compose 的 `init: true` 讓 tini 當 PID 1, 而 tini 只把訊號轉給它的直接子行程 (entrypoint exec 出來的 buzz-acp pipeline); 監督者以 `setsid` 另開 session, 它與 gateway 是在容器的 PID namespace 拆掉時直接被 SIGKILL, 監督者的 TERM trap 不會執行。state.db 是 SQLite WAL, 對這種中斷是 crash-safe 的, 下次開機照常開啟。
- **只有監督者能起這個 gateway。** `hermes acp` 由 `opc-hermes-acp.sh` 僅在 `$1 = acp` 時設 `OPC_HERMES_GATEWAY_ATTACH_ONLY=1` (R5; 監督者走同一支 wrapper, 所以不能無條件 export); `patches/buzz/patches/hermes-opc-gateway-guards.patch` 讓 `ensure_gateway_runtime()` 在該旗標下只 discover。它會等 `absent` / `starting` / `draining` (R9: 含 `absent`, 否則冷開機時先到的 Buzz turn 會在監督者的 gateway 還沒拿到 lock 之前就失敗), 最多 `DEFAULT_ENSURE_TIMEOUT` (約 60 秒), 其他 verdict 立即回傳, 不 spawn、不停別的 owner。
- **gateway 的環境就是每個 turn 的環境**, 所以監督者清掉: `BUZZ_PRIVATE_KEY`/`BUZZ_RELAY_URL`/`NOSTR_PRIVATE_KEY` (它們會喚醒上游內建 Buzz adapter, 見下方事件; 參謀長的 buzz CLI 本來就讀 `$HERMES_HOME/.agent.nsec`)、明文 dashboard 密碼、attach-only 旗標、所有 `GIT_CONFIG_*`; 補上 buzz-acp 原本給 harness 的靜態 env (`BUZZ_OUTPUT_FORMAT=agent`、`HERMES_ACP_SKIP_CONFIGURED_MCP=1`、`GIT_TERMINAL_PROMPT=0`、`BUZZ_GIT_IDENTITY=agent`) 與 `HERMES_DISABLE_LAZY_INSTALLS=1` (v1.0 的 default plugin 否則會在執行期從 GitHub clone)。
- **agent git 身分是檔案, 不是 env**: 以前 `hermes acp` 內的 turn 由 buzz-acp 注入 `GIT_CONFIG_*`; 現在 turn 跑在監督者起的 gateway 裡, buzz-acp 碰不到, 所以 `opc-agent-gitconfig.sh` 每次開機依 `.agent.nsec` 原子重寫 `$HERMES_HOME/.opc/git/config` (0600) 與 `.opc/git/.nostr-key` (0600, hex 無換行), `GIT_CONFIG_GLOBAL` 指向前者。檔案以 `[include]` **先**引入既有 global (gh 憑證、GitHub URL rewrite; R7), 再寫 agent 的 author/committer、nostr 簽章與 relay 驗證 helper (後者勝, 與以前 env 蓋過 global 的優先序相同)。entries 對齊 buzz-acp `git.rs`, `tests/frontdoor-units.sh` 以 `tests/fixtures/frontdoor-agent-git-golden.json` 比對 —— buzz 升版若改了 `git.rs`, 這個 gate 會紅。
- **root 不替 agent 的 home 跟隨 symlink。** frontdoor home 整棵屬 uid 10000, 也就是屬 agent; root 對它寫檔或 `chown` 時跟著 agent 留下的 symlink (`.opc/git -> /etc/hermes`、`.agent.nsec -> /etc/hermes/config.yaml`), 等於把 managed scope 或 `/usr/local/bin` 交給 uid 10000。所以: `opc-agent-gitconfig.sh` 與 `opc-gateway-supervisor.sh` 被 root 叫起時先以 `setpriv` 降成 uid 10000 再動手 (writer 把 symlink 的 `.opc`/`.opc/git` 換成真目錄並印出; 監督者帶 gid 3000, wrapper 在已是 uid 10000 時直接 exec hermes), `agent.log` 的 `tee` 也以 uid 10000 跑; entrypoint 其餘仍以 root 寫入的路徑 (key 鏡像、`buzz-relay-url`、`config.yaml`、ledger、gh/omp 設定、logs) 在第一次寫入前由 `opc_scrub_home_links` 移除指出 home 的 symlink (這時容器裡還沒有任何 uid 10000 行程)。`tests/frontdoor-units.sh` 的 symlink、監督者 uid/log 與第 8 項釘住。**已知殘留**: buzz-acp (root) 在執行期寫 `$HERMES_HOME/.buzz-acp/opc-events.seen` (append, 以及壓縮時的 temp+rename), 開機清得掉、執行期中途換的 symlink 擋不住; 修法是把它移出 agent home 或在 `opc-event-gate.patch` 以 `O_NOFOLLOW`/`create_new` 開檔。
- **參謀長的 gateway 不跑 `api_server`** (managed scope 釘 `platforms.api_server.enabled: false`; 專家的 api_server 在 `hermes` 服務上)。原因不明顯: frontdoor home 的 `.env` 仍帶 `API_SERVER_KEY`, 因為 hermes-dashboard 在同一個 home 上跑 hermes image, 上游 `docker/stage2-hook.sh` 會替每個開機的 home 生一把; 「有可用 key」本身就會啟用 listener, 只有 config 明寫 `enabled: false` 才擋得住。
- **cron ticker 會觸發。** 常駐 gateway 跑 Hermes 的 cron ticker, 上游沒有關閉它的 key。參謀長用 cronjob tool 建的工作, 從 v1.0.0 起會**真的觸發** (升版前 gateway 是 `hermes acp` 臨時拉起、閒置即退, 不是常駐)。升版當下要確認沒有不該跑的排程 (`hermes cron` 子命令); cron turn 不經 Webapp 蓋章, 不寫記憶。
- Webapp 網頁 bundle 在 frontdoor Dockerfile 內建好 (`HERMES_WEBAPP_DIST=/opt/hermes-webapp`, 上游的 packaged-bundle 介面: 原樣提供, 執行期不重建也不標記 stale)。spec §3 原寫「`additional_contexts` 從 hermes image 的 `webapp_build` stage COPY」, 但 hermes image 本身 `FROM` frontdoor 的 buzz-cli, 反向 COPY 會形成 build cycle (R11), 所以 frontdoor 自己重建一份。

### Webapp (手機備援通道) 與威脅模型

- managed scope: `webapp: {enabled: true, host: 0.0.0.0, port: 9120, public_url: "${HERMES_WEBAPP_PUBLIC_URL}"}`。容器內 bind `0.0.0.0` 是 docker port forwarding 需要; 對外範圍由 compose 的發佈決定: `buzz` service (frontdoor 共用它的 netns) 只發佈 `127.0.0.1:${HERMES_WEBAPP_PORT:-9120}:9120`, 再由 host 的 `tailscale serve` 提供 tailnet HTTPS (指令見 SETUP.md「Phone backup channel」)。**不用 tailnet IP bind**: 開機時 tailnet 位址還沒出現, bind 失敗而 dockerd 不重試 (compose 已有同一條教訓的註解)。
- 登入沿用 dashboard 的同一組帳密, 但以 **hash** 交給 gateway: `HERMES_DASHBOARD_PASSWORD` 在 `frontdoor-entrypoint.sh` 很前面就用上游 `hash_password` 算成 `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD_HASH`, 隨後 `unset` 明文。**只支援 `HERMES_DASHBOARD_PASSWORD`**: 上游的 `HERMES_DASHBOARD_BASIC_AUTH_PASSWORD` 在那裡只會被 unset、不會被 hash。**刻意不設 `HERMES_DASHBOARD_BASIC_AUTH_SECRET`**: 與 gateway 同 uid 的 agent 讀得到 secret 就能偽造 session; 代價是 gateway 每次重啟後手機要重新登入。
- **fail closed 但不綁 Buzz**: frontdoor 的帳密在 compose 裡**沒有** `:?`。缺帳密時 hash 與 username 為空, 上游的 basic provider 不註冊, Webapp listener 因沒有登入方式而不起, gateway 退回私有 loopback listener (`webapp_status` unavailable), Buzz 照常。(`hermes-dashboard` 自己仍有 `:?`, 與升版前行為相同, 所以 compose 整體設定仍要求 `.env` 有帳密。) 帳密齊全但 `HERMES_WEBAPP_PUBLIC_URL` 為空時 (R12): Webapp 仍帶登入、只在 loopback 發佈的 port 上服務, 即「沒有 `tailscale serve` 就只有 host 本機能用」。
- **威脅模型: 登入防的是 tailnet 上的其他人, 防不了參謀長本身。** 參謀長 (agent) 與 gateway 同為 uid 10000, 讀得到 `webapp/session-token` 與 gateway 的 env; 被 prompt injection 的參謀長若想冒用登入, 它本來就擁有比 Webapp 更大的權限 (terminal、git、Paperclip key)。兩個已知殘留: (1) 明文密碼仍在 frontdoor 容器的 `Config.Env` (compose 傳進來的), `docker compose exec -u 10000 frontdoor` 的 process tree 看得到; gateway 本身的 environ 是乾淨的, `tests/webapp.sh` 第 7 項以**值**而非變數名檢查; (2) 同機 root 本來就能讀一切。不要把 Webapp 登入當成對 agent 的隔離。
- **記憶**: Webapp 的 turn 由 gateway 在已驗證的 `/api/ws` 連線上蓋 `_meta.opc.memoryEvents` (只認 `provider == "basic"`; 契約與信任名單見 `docs/agents/buzz-and-memory.md`)。session-token 的 turn 照常回答但**不會**進 L0 (`tests/webapp.sh` 第 12 項)。

### 潛伏的 Buzz adapter (2026-10-26 → 12-05)

上游內建 Buzz 平台 plugin (`plugins/platforms/buzz/`, v0.23.0 就有): 只要環境裡有 `BUZZ_RELAY_URL` 與私鑰, `adapter.py::_env_enablement` → `gateway/config_env.py::_enable_plugin_platform` 就自動啟用, 除非 YAML 明寫 `enabled: false`。frontdoor 的 gateway 由 `hermes acp` 啟動, 繼承了 buzz-acp 給的環境, 所以**從 2026-10-26 起** frontdoor gateway 的 log 就有 `platforms__buzz.adapter: Buzz: connected … as hermes, watching 4 channel(s)`, 最後一次是 12-05。`state.db` 中 `source='buzz'` 的 session 是 0 筆, 所以沒有造成重複回覆, 但它繞過了 OPC 的 event gate 與記憶 meta。常駐 gateway 會讓它常態化, 因此 v1.0.0 同時做三道: managed scope `platforms.buzz.enabled: false`、gateway 環境不帶 Buzz key/relay、`tests/webapp.sh` 第 8 項 (log 沒有 `platforms__buzz`, `/api/status` 的 connected platforms == 0)。使用者的決定是升版完成前先暫停使用, 不另外 hotfix。

### dashboard：觀察者, 待淘汰

- `hermes-dashboard` 是**觀察者**: `OPC_HERMES_DASHBOARD_OBSERVER=1` 讓 `web_server.py` 的 `_DASHBOARD_EMBEDDED_CHAT_ENABLED` 為 False (上游刻意留的 one testable seam; 嵌入式 Chat 與其 WebSocket 端點 `/api/console`、`/api/pty`、`/api/host-terminal`、`/api/ws`、`/api/pub`、`/api/events` 全停, SPA 的 Chat 分頁隱藏, `start_session_relay()` 回 `None`)。**這不關 HTTP Files API**: operator 仍可從 Files 頁讀前門 home 的 `.agent.nsec`、`.paperclip-api.key`、`.opc-control.key` 與 `.opc/git/.nostr-key` (上游 denylist 不認得 OPC 的檔名), 取捨理由見上方專家隔離一節; `OPC_HERMES_GATEWAY_ATTACH_ONLY=1` 讓它只 discover 參謀長的 gateway (cron Run now、session mutation 失敗時回錯誤, 不啟動也不取代); 同一個旗標也讓 `hermes gateway` 除 `status`/`list` 以外的子命令直接 exit 1 (`opc_guards.refuse_gateway_command`), 因為 dashboard 的 Restart (`POST /api/gateway/restart`) 與 onboarding 存檔後的自動重啟都會 spawn `hermes gateway restart`, 不擋就會在 dashboard 容器裡、帶著 dashboard 的 env (含明文密碼) 起參謀長的 gateway, 只剩跨容器的 `gateway.lock` 在擋。兩個旗標只受 env 控制 (compose), 不放 image 層級的 ENV; 只有 `=1` 才生效。我們**不動** `attach_only_reason()`, 改它會讓 dashboard 自己啟動 `HostedRoomService`。
- 它保留的理由只剩「一次看全部 profile」與編輯 Config / Skills / Files; 上游正把管理頁移進 Webapp (決策 D3)。公開追蹤 #160209 已於 2026-12-10 關閉, D3 移進上游私有的 Linear, 所以**不能再靠看 issue**。唯一公開的痕跡是 `hermes_cli/web_routers/status.py::_hosted_webapp_move`: 它只把 **Hermes Cloud** 的 dashboard 導向 Webapp (v1.0.0 起出現 "your dashboard is moving" modal), 其他部署一律回 `None`。`scripts/upgrade-preflight.sh hermes <tag>` 每次都比對這個函式: 內容變了或消失就是 finding。若它開始涵蓋自架部署, 就評估在 `hermes` gateway 也開 Webapp、拿掉 standalone dashboard, 連帶拿掉不變量 8 的 dashboard 例外。
- dashboard 要等 frontdoor 先 seed `config.yaml`、而且從不自己 seed: 見上一節 (`OPC_DASHBOARD_HOME_WAIT_S`, 以及 frontdoor seed 必須 write-aside + rename)。

### OPC 對 Hermes source 的 patch 與維護成本

| patch (`patches/buzz/patches/`) | 內容 | 維護成本 |
|---|---|---|
| `hermes-acp-memory-ingress.patch` | 記憶入境: ACP `_meta` 搬運 (並丟掉 client 的 `opc`)、gateway 的 admission/驗證、Webapp 蓋章 | **高**: 動 13 個檔, 全不在上游 public plugin API (`hermes_cli/data/plugin_api.json` 只列 `agent.memory_provider`/`agent.memory_manager`), 碰的檔一個月內 churn 最多; v1.0.0 這次 6/20 個 hunk 失敗, 下次很可能也會。決定是先在本地處理、不提上游 issue |
| `hermes-opc-gateway-guards.patch` | 觀察者 dashboard + attach-only | **中**: 切點 1 (`_DASHBOARD_EMBEDDED_CHAT_ENABLED`) 是穩定 seam; 切點 2 在 churn 很高的 `ensure_gateway_runtime` 開頭只加一個早退分支, 不改內部邏輯 |

兩者以 `patch -p1 --fuzz=0` 套進**兩個** image, 離線 gate 是 `tests/hermes-patches.sh` (在參考 image 上套 patch 並跑 `tests/fixtures/hermes-unit/`); `scripts/upgrade-preflight.sh` 也有對應的 apply probe。

## Multiplex provider 與 profile reconcile

- **hermes multiplex 的 provider key 隔離是 per-variable-name, 不是 per-profile
  (實測); 背後機制一度判為未證實, 2026-09-17 在 source 裡找到了 (見下方修正), 但結論
  仍需在新版重測**: 量到的三件事都是真的 —— 只存在於某 profile 自己
  `.env` 的變數, 在該 profile 的 `config.yaml` `${VAR}` 引用裡解析正常; default 與
  `agt-scientist` 用**同名變數**(`OPENAI_API_KEY`)但**不同值**時, 重啟後**先接到請求
  的那個 profile 決定了兩條路由都拿到的值**(另一邊直接 401); 換成**不同的變數名**則
  兩邊乾淨。當時 (v2026.9.11) 判「per-profile `.env` 解析」這個因果**沒有證實**的依據
  有三條, 全部在 2026-09-17 升 v2026.9.14 時重讀 source 修正:
  `gateway/run.py:1564-1573` (`_reload_runtime_env_preserving_config_authority`) 在
  multiplex 下確實拒絕把 profile 的 `.env` load 進 `os.environ`; `_profile_runtime_scope`
  (`gateway/run.py:1732-1761`) 建的也確實是**不動 `os.environ`** 的隔離 dict —— 兩者都真,
  但都**不蘊含**「沒有 per-profile 解析路徑」, 因為解析走的是第三條路: per-turn
  `set_secret_scope`, 而 `config.py::_env_ref_lookup` (`config.py:1533-1549`) 在 scope
  生效時就是改讀它 —— 讀到的正是**該 profile 自己的 `.env`**;
  `current_secret_scope()` 為 None 才退回 `os.environ` (default profile 的舊行為)。
  這條路徑在 v2026.9.11 就已存在 (`config.py:1519`), 所以「某個共用的 credential pool」
  這個猜測可以刪掉。**但這仍然只是 source 的說法**: 下面第一段「先接到請求的 profile
  決定兩條路由」是 v2026.9.11 量到的行為, 尚未在新版重測 —— 要拿掉操作規則之前先量一次。
  **操作規則本身不變**: 別讓兩個 profile 的 `config.yaml`
  用同一個變數名裝不同值; 專家要自己的 provider key 就換一個變數名; 這裡的憑證行為
  要靠量測驗證, 不要只靠讀 source 判斷。另外 profile 的 `config.yaml` **不可省略
  `model.api_key`**(這件事是獨立且已證實的): 省掉會 401, 因為
  `runtime_provider.py:1325-1335` 把 `OPENAI_API_KEY` 這個候選 host-gate 到
  openai.com, 而我們的 base_url 是 opencode.ai, 最後落到 `"no-key-required"`
  (與 `1881e40` 修的同一件事, 每個 profile 各要一份)。
- **profile `config.yaml` 的 reconcile 是「逐行精確比對」, 所以 dashboard 寫回的一個尾註就會多出一整塊**: `hermes-entrypoint.sh` 收斂 `platforms.api_server.enabled: false` 的方式是找那一行 `platforms:`(以及其下的 `api_server:`)。dashboard 可編輯這個檔, 而 YAML dumper / 人手都可能把它寫成 `platforms:  # managed` —— 精確比對就對不上, reconcile 於是**在檔尾再 append 一整個 `platforms:` block**。YAML 後者覆蓋前者, 所以「看起來」還在, 但症狀出現在別的地方: 那個 profile **啟動 0 個 secondary adapter**(`gateway/run.py` 的 secondary-profile loader 在 per-profile adapter 迴圈**之前**就丟 `SecondaryPortBindingConfigError`), 而 warning 只提 api_server, 完全不提「你有兩個 platforms key」。檢查方式: `grep -c '^platforms:' /opt/data/profiles/<p>/config.yaml` 必須是 1。真正的修法是讓 reconcile 認得註解/空白變體, 目前只有這條紀錄。
- **omp 的 `opencode-go` provider 憑證是 `OPENCODE_API_KEY`, 不是 `OPENAI_API_KEY`** —— 所以跑 omp 的每個 service (buzz/frontdoor/hermes/hermes-dashboard/paperclip) 都把它從那唯一一把 stack key 派生 (`OPENCODE_API_KEY: ${OPENAI_API_KEY:-}`)。這是**唯一**為 omp 保留的 `OPENCODE_*` 名字, 不是可清理的 legacy alias: 2026-08-20 的 env rename 移除它時假設「provider slug 不需要 env var」, 2026-09-11 實測推翻 —— 缺它時 `omp -p --model opencode-go/<任何模型>` 一律死在 `No API key found for opencode-go` (deepseek-v4-flash 與 deepseek-v4.1-flash 行為相同, 所以與模型無關), 補上它 `deepseek-v4.1-flash` 立刻正常。受影響的是 paperclip 的 agent run (`omp acp --yolo` 的第一次模型呼叫) 與任何 agent 從 terminal 叫 omp 的地方; 沒有任何 entrypoint 或 adapterConfig 會提供它。
- **換 endpoint 後 buzz 只回 `Model "<id>" is not supported on this endpoint`, 而 `.env` 看起來全對 —— 舊值藏在 volume 的 `config.yaml` 裡。** 舊做法是把「曾經出貨過的預設 model」寫成清單逐一 sed(`deepseek-v4-pro`/`deepseek-v4-flash`), 於是 `deepseek-v4.1-flash`(換到 commandcode 之前的預設)不在清單上而沒被改寫; 但 `base_url` 的 sed 命中了, 所以請求帶著舊 model id 打到新 endpoint。omp 那邊同一個病更硬: seed 的是 `opencode-go/${OPENAI_MODEL}`(內建 provider slug)且 key 走 `OPENCODE_API_KEY`, 等於 omp 永遠只會去 opencode.ai, 換 endpoint 對它完全無效。現在兩邊都 follow `.env`: `patches/*/opc-model-seed.sh`(三份必須逐字相同, `scripts/prepare.sh` 會擋)用 provenance ledger —— 只改「上次是自己寫的值」, dashboard / `/model` / 手改 `models.yml` 都保留; omp 改成 seed 自訂 provider `opc`(`baseUrl` = `OPENAI_BASE_URL`、`apiKey` 讀 `OPENAI_API_KEY`、model id 原樣透傳), `modelRoles.default: opc/$OPENAI_MODEL`。歷史預設清單只當「沒有 ledger 的舊 volume」一次性 bootstrap, 不再是換版的機制 —— 換模型只改 `.env`。實測: `omp -p --model opc/deepseek/deepseek-v4.1-flash` 對 commandcode 正常回應。

## Runtime UID、CLI 與憑證鏡像

- **Claude cred 只鏡像 `.credentials.json` 一個檔** (`host-sync-claude` one-shot → `opc-prototyper-home` volume, 掛 paperclip `/agent-homes/prototyper`)。**這個 home 尚未驗證接上 Claude CLI**; 原設計拿 prototyper 的 `adapterConfig.env.HOME` 指過去, 舊版的 plain binding bug 曾讓它失效。新版不能再用「`env.*` 一律送不到」解釋, 也不能因 typed binding 可用了就宣稱 OAuth 路徑已接好。正常 omp 路徑另有 provider key; 要切 Claude CLI, 先以真正 agent invocation 驗 HOME 與登入, 不要全域換 compose HOME 影響其他 agent。host 的 `settings.json`(含 hook)、`plugins/`、`skills/`、`projects/`、`history.jsonl` 一律不進容器。**OAuth refresh token 是單次使用**: 容器端刷新會讓 host 那份失效 (反之亦然), 壞了跑 `scripts/sync-claude-creds.sh` 重同步。`.env` 的 `ANTHROPIC_API_KEY` 若有值會蓋掉 OAuth (改用 API 計費), 想吃訂閱就留空。
- PyPI 的 hermes-agent 停在 0.19.0 → 0.20.1 用 editable install from git tag (`pip install -e "…[acp]"`)。
- **frontdoor 的 hermes acp 必須以 uid 10000 跑** (buzz-acp 以 root spawn, 靠 `patches/buzz/opc-hermes-acp.sh` setpriv wrapper drop): 共享 home (frontdoor-hermes volume) 同時被 hermes-dashboard (uid 10000) 服務, root 寫的 `state.db` 對 10000 是 read-only → 大量 `TUI session store unavailable` warning。`/keys` 是 ro mount, agent 子進程的 buzz wrapper 改讀 `$HERMES_HOME/.agent.nsec` (entrypoint 開機複製)。**agent 的 `HOME` 只在 wrapper 內設成 `/opt/data`, 不要在全域 export** — entrypoint seed 若寫進共享 home (e.g. nix 的 `.nix-profile` symlink 指向 `/nix/...`) 會讓 dashboard Files page 對整個目錄 403 (`Path outside managed files root`, symlink resolve 出 root)。agent 的 omp config 由 entrypoint seed 到 `$HERMES_HOME/.omp/`。
- **`/keys` 的檔案是 `600 root`, 而 agent 與它的子行程是 uid 10000 —— 讀不到**。entrypoint 因此把兩把鑰匙鏡像進 `$HERMES_HOME`(`.agent.nsec` / `.paperclip-api.key`, 改 owner 為 runtime uid)。任何以 agent 身分跑的東西**都要讀鏡像那份**。症狀不會是「權限不足」: 讀到空字串之後, buzz 變成「no buzz identity」靜靜不送、paperclip 變成無限「GET failed (paperclip down?)」—— **watcher 會怪伺服器,而不是怪自己少了憑證**。而且這個 bug 躲在重啟後面: 由開機 sweep 啟動的 watcher 繼承 entrypoint 的 env 所以正常, 只有**由 agent 啟動**的那些會壞(tool 子行程被刻意剝掉 `BUZZ_PRIVATE_KEY`, GHSA-rhgp-j443)。
- **`docker exec` 互動 session 不繼承 entrypoint runtime export 的 env** (GH_CONFIG_DIR / GIT_SSH_COMMAND / GIT_CONFIG_GLOBAL): 需手動 `. /usr/local/bin/opc-gh-seed.sh` 補上。mise shims (`/opt/mise/shims`) 已 bake 進 image ENV PATH 尾, 所以 exec 也吃得到 omp/rustc/cargo (volume seed 後)。
