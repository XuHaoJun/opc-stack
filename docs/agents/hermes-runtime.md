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
