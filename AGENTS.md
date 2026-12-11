# AGENTS.md — OPC Stack

Buzz (對話) + Hermes (agent runtime) + Paperclip (work 控制面) + TencentDB-Agent-Memory (agent memory) 的 docker compose 部署。**本 repo 不實作 Nodalis**(架構決策: `docs/nodalis-prd-v10.1.md`)。

## 架構

- **`upstream/`** = 4 個 git submodule, pin 在 upstream tag commit (乾淨 checkout, 永不直接編輯): buzz `desktop-v0.5.30` / hermes `v1.0.1` / paperclip `v2026.1207.0` / tencentdb `v2.0.4` —— **這行會過期**, 真正的 pin 與「有沒有更新的 stable tag」一律跑 `scripts/outdated.sh` 問。上游會在 release commit 上保留 prerelease alias (Hermes `v1.0.1` 旁有 `rc.3-v1.0.1`; Paperclip `v2026.1207.0` 旁有 `beta/`、`canary/`、`nightly/` 三個), 報告必須優先採 stable tag, 不能把 alias 當成 frontdoor pin 漂移 —— 這條規則只住在 `scripts/tag-family.sh`, `outdated.sh`、`upgrade-preflight.sh`、`upgrade.sh` 三者共用。submodule 是 shallow clone, preflight 會先補抓「舊 tag 到不了的目標 tag commit」再算 commit 數, 抓不到就印 `?`, 不印錯的數字。
- **`patches/`** = 全部本地客製 (opc/Dockerfile、entrypoints、one-shot scripts)。build 前 `scripts/prepare.sh` 把 `patches/<proj>/` rsync 進 `upstream/<proj>/opc/` (冪等)。**改 image 一律改 `patches/`, 不改 upstream 主 Dockerfile。**
- **`patches/nix-seed/`** 是獨立 build context。nix 2.35.2 + nixpkgs `8be7bd0c83f1` 建出 `/nix-seed`；13 個工具含診斷用 `ps`/`ss`/`lsof` 與租戶用的 PostgreSQL、Valkey client。每個消費端 image 都會複製 seed。改工具須同步 Dockerfile 與 daemon 的 `SEED_TOOLS`（不變量 3）。
  **`depends_on` 只排啟動，不排 build。** 每個 `FROM ${NIX_SEED_IMAGE} AS nix-seed` 的 service 都必須宣告 `additional_contexts: nix-seed: "service:nix-seed"`，再 `COPY --from=nix-seed`。不用在 `setup.sh` 先 build seed；本機快取會掩蓋缺邊，乾淨安裝才會出現 `pull access denied`。見[建置與升版](docs/agents/build-and-upgrades.md)。
- **prototype lane** (`prototype` CLI, paperclip image): 一個 prototype = 一個 Paperclip project + `/prototypes/<name>` (自己的 git) + 一個 devenv 租約 + 一個掛在 **project workspace** 上的 runtime service。服務掛 project 層而非 execution workspace,所以沒有 issue 在跑時宣告仍在,**preview URL 跨 session 不變**。`prototype create` 冪等,同時是「建立」與「用名字接續」的路徑。設計見 `docs/superpowers/specs/2026-08-18-devenv-http-preview-design.md`。**服務與 ticket preview 同一套機制**: 名為 `preview`、指令固定是 `opc-preview-run`, 怎麼跑由 prototype 自己的 `.paperclip/preview` 決定 (`nextjs` template 附一份 dev server 版), port 是 prototype 的 devenv 租約 `DEV_PORT`。註冊與啟停由 `prototype expose <name> [--start|--stop|--restart]` 以 **board key** 寫入 (agent key 被 Paperclip 擋, 見 ticket preview 坑第 1 項 —— 它對 project workspace 一樣成立), Prototyper 交付時 `--restart`; owner 在 Buzz 說「開/關 X」由前門跑 `opc-paperclip preview up|down --prototype <name>`, 不叫醒 agent。**沒有自動停**: 跑到有人關為止, 跨重開機; 關掉只停 process, port/URL/資料都留著。
- **engineering ticket preview** (`opc-paperclip preview up|down|status --issue OPC-N`, frontdoor/hermes image, board key): 一張 code ticket 的 preview = 一個名為 `preview` 的 Paperclip runtime service, 掛在**該 ticket 自己的 execution workspace** (它的 git worktree) 上; 擁有者是 workspace 的 `sourceIssueId`。Paperclip 執行固定指令 `opc-preview-run` (paperclip image), 它只做一件事: `exec` repo 根目錄可執行的 **`.paperclip/preview`** (帶 `PORT`、`HOST=0.0.0.0`, cwd = worktree) —— 怎麼 build/serve 是 repo 的事, 由工程師隨 PR commit。port 是發佈區間的獨立切片 **21012-21015** (`OPC_PREVIEW_PORT_BASE/END`; devenv/prototype 的 HTTP pool 縮成 21000-21011), 登記處就是 Paperclip 自己的 runtime-service 紀錄, OPC 不另存 port 表。開/關只由前門以 board key 執行 (agent key 寫不了 runtime 指令, 見已知坑); 帶 `preview` label 的票由工程師以 `in_review` + 指派給 owner (`createdByUserId`) 交接。**自動關**: event-bridge 在 source issue 變 `done`/`cancelled`、或 `in_review` 退回 `todo`/`in_progress` 時停掉它 (stop + `serviceStates` 記 stopped)。`done`/`cancelled` 票或 workspace 已關 (`archived`/`cleanup_failed`) 時 `preview up` exit 3 拒絕, 補 preview 走 `buzz-feedback continue` (叫醒工程師一次, 它從 remote 還原 branch 後以 `in_review` 交接, 再由 in_review 事件 `preview up`) —— 不可不經 run 直接重開 (見已知坑第 6 項)。gate: `tests/engineering-preview.sh` (process adapter, 無 LLM)。設計見 `docs/superpowers/specs/2026-11-20-engineering-preview-lifecycle-design.md`。
- **devenv** (`docker-compose.yml` 的 `devenv-pg` / `devenv-valkey` / `devenv-s3`): agent 的開發資源租約, **三類後端**: postgres (pgvector) + valkey + S3 (Silo `pgsty/silo`, 與 `buzz-minio` 同一個 pin —— 確切值只看 `docker-compose.yml`, 由 `tests/s3-pins.sh` 比對, named volume `devenv-s3-silo-data:/data`, `127.0.0.1:${DEVENV_S3_PORT:-9002}:9000`, `MINIO_BROWSER=off`)。**兩類租戶**。(1) paperclip agent 自己跑 `devenv provision <key> --with postgres,valkey` (default) 或 `devenv provision <key> --with s3` / `--with postgres,s3`, 每個租約得到獨立的 bucket/IAM user/policy (`devenv-<key>` 三者同名, `pgsty/mc` 與 `buzz-minio-init` 同 pin) 寫進 workspace `.env` 的 `AWS_*`/`S3_BUCKET`/`S3_FORCE_PATH_STYLE`。(2) **hermes 專家 agent 有常駐租約**: one-shot `devenv-expert-leases` (跑 paperclip image, 因為 devenv CLI 只住在那裡) provision `scientist` 到 `/keys/devenv-scientist.env`, hermes entrypoint 的 `opc_seed_expert_profile()` 把它 merge 進 profile 的 `.env`。**租約壞掉只會降級專家, 不會擋 gateway 起來** —— one-shot 一律 exit 0, 失敗時印 WARNING (詳見不變量 8)。S3 是 opt-in, Silo 不健康不擋 paperclip 與非 S3 租約 (paperclip 沒有 `depends_on: devenv-s3: healthy`); **Silo/mc pin 等於或新於 Buzz 上游 canonical `upstream/buzz/deploy/compose/compose.yml`** (新於要寫理由: compose 在同一行 `#`; Dockerfile 的行尾 `#` 不是註解會弄壞 build, 改寫在 `FROM` 正上方一行 `# newer than upstream: <理由>`), 四個消費端 (`buzz-minio`、`buzz-minio-init`、`devenv-s3`、paperclip `minio-client` stage) 由 `tests/s3-pins.sh` 擋; Buzz 上游若離開 Silo, devenv 預設留在 Silo 用 opc 自己的 pin。設計見 `docs/superpowers/specs/2026-08-18-devenv-resource-provisioning-design.md` 與 `2026-12-10-s3-to-silo-design.md` (取代 `2026-08-22-devenv-s3-rustfs-design.md` 的 server 選擇)。
- **devenv 第四類後端 RabbitMQ** (`devenv-rabbitmq`): shared RabbitMQ `4.3.5-management-alpine`，每個 opt-in lease (`--with rabbitmq`) 建一個 `devenv_<key>` vhost + 同名、無 management tag 的 user，寫出 `AMQP_URL`。隔離是 logical，不是 CPU/RAM/disk/failure-domain 隔離；每個 vhost 固定套 `max-connections` / `max-queues`。management API 只在 compose network 內供 provider reconcile，host 只把 AMQP 發佈到 `127.0.0.1:${DEVENV_RABBITMQ_PORT:-5673}`。**`hostname: devenv-rabbitmq` 不可拿掉**：RabbitMQ 的 on-disk DB 以 node name 分目錄，docker 預設 container-id hostname 會讓 `--force-recreate` 對同一 volume 開出一顆看似全空的新 node。`tests/devenv-rabbitmq.sh` 釘住 vhost/user 隔離、limits、AMQP publish/get、recreate durability 與 release。
- **podenv** (`docker-compose.yml` 的 `podenv` service): devenv 服務不了的兩類 daemon 的租約 —— 拒絕 multi-tenant 的 daemon、與只以 image 存在的超舊版本 (MySQL 5.7、Postgres 9.6…)。機制是 rootless podman 巢狀跑在 `podenv` 容器裡 (不是 docker-in-docker), paperclip 用 apt 裝的 `podman-remote` client 連過去。**先試 devenv** —— CLI 對 postgres/pgvector/valkey/redis/rabbitmq/S3 家族的 image 一律拒絕並印出對應的 devenv 指令。不變量 6 (無 host mount、無 privileged) 兩條都完好, 但多授予兩項 (`security_opt: seccomp=unconfined` 讓 rootless podman clone 得動、`/dev/net/tun` 讓 pasta 網路能跑), 由 `tests/podenv.sh` 的結構檢查釘住。設計見 `docs/superpowers/specs/2026-08-22-podenv-nested-container-lease-design.md`。
- 服務 (port): buzz relay 3000 (+pg/redis/Silo `buzz-minio`) · frontdoor (buzz-acp→`hermes acp` attach-only, 與 buzz 共用 netns; **常駐參謀長 gateway** 由 `opc-gateway-supervisor.sh` 監督, 並提供 Webapp 9120 = 手機備援通道, 只發佈在 host `127.0.0.1:${HERMES_WEBAPP_PORT:-9120}`) · hermes gateway 8642 (API server; dashboard 關閉; **專家 agent 的宿主** — multiplex 服務 `hermes-profiles` volume 上的每個 profile, 目前有 `agt-scientist`) · hermes-dashboard 9119 (**觀察者**, attach-only, 無 Chat; 掛 frontdoor 的 hermes home, 看 buzz 對話 session/thinking log; 待淘汰) · paperclip 3100 (+ 21000-21011 devenv/prototype preview、21012-21015 ticket preview, 全部 `DEVENV_HTTP_BIND`) · tencentdb core 8420 / panel 8125 / knowledge 8424 / proxy 8096 · devenv-s3 9002 · devenv-rabbitmq 5673 · devenv-pg 5433 · devenv-valkey 6380 (devenv host ports 全部 127.0.0.1 only；RabbitMQ management 15672 不發佈)。
- LLM: **任何 OpenAI-compatible endpoint**;`.env` 的 `OPENAI_API_KEY` / `OPENAI_BASE_URL` / `OPENAI_MODEL` 是全棧唯一 source of truth(預設 OpenCode Go + deepseek-v4.1-flash)。`OPENAI_MODEL` 就是 endpoint 對該模型的稱呼,原樣透傳,所以換 provider/模型 = 改這三個值 + `docker compose up -d`,不需要改 image、不需要查 provider 名、也沒有清單要補。`BUZZ_AGENT_MODEL`(frontdoor)留空就繼承 `OPENAI_MODEL`。hermes 的 `config.yaml` 與 omp 的 `models.yml`/`config.yml` 都由 `patches/*/opc-model-seed.sh` 依 `.env` reconcile(omp 用自訂 provider `opc` 指向 `OPENAI_BASE_URL`);dashboard 或 `/model` 選的模型會保留,直到 `.env` 再次指名它。

## 運作模型 (為什麼派工長這樣)

PRD (`docs/nodalis-prd-v10.1.md`) 的核心規則: **一個概念只能有一個 durable writer authority。**

| Truth | Owner |
|---|---|
| 對話 | Buzz |
| 意圖判斷 / triage | Front-door Hermes |
| durable work (issue / assignment / status) | **Paperclip** |
| 執行 | Hermes / omp / 其他 runtime |
| 學到的知識 | TencentDB Agent Memory |
| 事實來源 (code / docs) | Git repo |

日常實際流向:

```text
Human
  │ 定義價值 / 做重要判斷
  ▼
Buzz  (或 frontdoor 的 Webapp 備援通道 / 未來 Telegram — 同一個 agent, 不同 platform adapter)
  │
  ├─ 沒價值 ────────→ 消失
  ├─ 值得記住 ──────→ TencentDB chat memory        (已接: memory_tencentdb)
  ├─ 成為公司共識 ──→ TencentDB Wiki / CodeGraph   (服務在跑, 尚未接)
  └─ 承諾要完成 ────→ Paperclip issue
                          │ hermes 在此決定 lane (見「已知坑」的路由條目)
                          ├─ engineering → Fullstack Engineer
                          ├─ prototype   → Prototyper
                          └─ research    → Scientist
```

這張圖是好幾條規則的由來:

- **Hermes Kanban 關掉** (不變量 2) — Paperclip 才是 work truth, 不能有第二套。同理禁止任何 runtime 的
  internal todo/plan 跨 invocation 存活: 要被別人接手或被人追蹤, 就得 materialize 成 Paperclip issue。
- **派工路由放 skill 而非 system_prompt** — hermes 是上圖的 triage 層, 而三個入口是同一個 agent。
- **三條 lane 的交付邊界不可混用** — Fullstack Engineer 負責可長期維護的端到端
  production implementation；Prototyper 只交付最小、可檢視且具名的 preview artifact；
  Scientist 只用可丟棄的實驗產生證據與 backlog 建議，不直接交付 production code。
- **memory 只影響 reasoning** — recall 到「上次說 production 可以自動 deploy」只是 context, **不得**
  當成 capability / credential / production / 付款 / 對外授權的依據。PRD 硬邊界, 破壞它算 architecture
  regression 不算 integration 便利。
- **知識不會自動升格** — capture 可以隨意, 升成 team 資產要顯式 review。「跑成功一次」≠ OPC SOP。

Lean Mode (拿掉 Paperclip、Hermes Kanban 轉正) 是 PRD 允許的另一種模式, 但**不可與現況混用** —
兩個 canonical work plane 同時存在是明確禁止的。

## 部署假設 (誰會跑這個 stack)

**現況: 一個使用者、一台在跑的 stack、專案尚未對外開放。**

- **既有機器手動調整。** 我們自己產生的狀態不寫 migration；把可整段貼上的指令放在 `SETUP.md`。`scripts/upgrade.sh` 只負責 upstream tag 升版。
- **新機器要開箱即用。** `git clone` → `scripts/setup.sh` 後不用手動補金鑰、membership、board agent、meta registry、profile 或租約。每份狀態都要有冪等的 compose one-shot 或 entrypoint 負責建立。
- **不要在現役 stack 跑 `docker compose down -v`**：會毀掉 community、board、memory、prototype 與租約。用 `tests/fresh-install.sh` 在旁邊的 clone、獨立 compose project、image prefix、relay 與 ports (+1000) 從零跑 setup 和 gates。既有成功的 one-shot 不會自行重跑；手動 `--force-recreate`、靜態 `audit-bootstrap` 都不是乾淨安裝的證明。

## 常用指令

```bash
scripts/setup.sh              # 新機器一鍵: .env → submodule init → prepare → build → up
scripts/prepare.sh            # patches/ → upstream/ 同步 (改 patch 後、build 前必跑)
scripts/outdated.sh           # upstream/ 四個 pin 有沒有更新的 stable tag (exit 0 全新 / 1 有更新 / 2 報告不完整)
scripts/upgrade-preflight.sh <proj> <tag>  # 升版前唯讀檢查 (exit 0 乾淨 / 1 有事要人判斷 / 2 報告不出來)
scripts/upgrade.sh <proj> <tag>  # 升版: preflight → checkout → prepare → rebuild → force-recreate → 跑 migration gate
tests/migrations.sh [proj|all]   # 第七條 gate: migration 有沒有真的前進 (連通性綠不代表這條綠)
tests/connectivity.sh  # 連通性測試 (不碰 LLM)
tests/fresh-install.sh # 開箱排練: clone 到別的 compose project 走一次 setup.sh (慢, 偶爾跑)
docker compose up -d --build  # 啟動/重建 (改過 patches/ 後); host config (gh creds) 由 host-sync one-shot 自動同步
docker compose logs -f <svc>
docker compose down           # 停 (volume 保留); down -v 全清
scripts/sync-gh-creds.sh      # host GitHub cred 變更後手動重同步 (自動同步已涵蓋 down -v 場景)
scripts/sync-claude-creds.sh  # host Claude OAuth cred 重同步 (token 輪替後容器端失效時跑)
docker compose exec paperclip devenv list   # agent 開發資源用量 (或 SQL client 連 127.0.0.1:5433); s3 bucket shown without S3 probe
docker compose exec -u node paperclip devenv provision demo --with s3             # opt-in S3 lease
docker compose exec -u node paperclip devenv provision demo --with postgres,s3    # add S3 to existing lease
docker compose exec -u node paperclip devenv provision demo --with rabbitmq       # opt-in RabbitMQ vhost/user lease
tests/devenv-rabbitmq.sh # RabbitMQ provider 結構 + live gate (AMQP, vhost isolation, limits, durability, release)
docker compose exec -T -u 10000 frontdoor opc-paperclip preview status            # ticket preview (21012-21015) 誰開著
docker compose exec -T -u 10000 frontdoor opc-paperclip preview down --issue OPC-N  # 手動關; 票狀態不變
tests/engineering-preview.sh  # live: ticket preview 端到端 (agent 交接 → up → marker → done → bridge 停 → port 空); --keep 保留紀錄做手動檢查
# Host S3 inspection (loopback; presigned URLs same scope):
# . /tmp/demo.env && AWS_ENDPOINT_URL="http://127.0.0.1:${DEVENV_S3_PORT:-9002}" mc ls "demo/$S3_BUCKET"
docker compose exec paperclip podenv list             # 巢狀容器租約 (image / port / 變數 / idle / 磁碟用量)
docker compose exec paperclip podenv release <key>    # 唯一的回收路徑 (刪容器連資料) —— 手動, 無 gc
tests/podenv.sh        # podenv lane 的結構 + live gate
tests/devenv-s3.sh     # S3 provider 的結構 + live gate (Silo, bucket/IAM isolation, presigned, durability)
tests/s3-pins.sh [--pull]  # 離線: 無 minio/* image、Silo/mc pin ≥ Buzz 上游; --pull 以空 DOCKER_CONFIG 匿名解析 opc 實際用的每個 S3 image
docker compose exec paperclip prototype restore       # 手動把該跑的 preview 叫回來 (開機時會自動跑)
docker compose exec -T -u 10000 frontdoor opc-paperclip preview up --prototype <name>    # 開 prototype preview (down/status 同形)
docker compose exec paperclip prototype templates     # 可用的 scaffold
tests/prototype-template.sh nextjs [ui]        # template/layer smoke test (建→裝→migrate→serve→驗兩個後端→刪)
docker compose exec -it paperclip prototype destroy <name>   # 唯一的刪除路徑, 會先列出再要你打名字
docker compose exec event-bridge python3 -m opc_bridge.cli policy --track lab   # 目前生效政策 (含 provenance)
docker compose exec event-bridge python3 -m opc_bridge.cli state               # core/lab 控制狀態 + 配比
docker compose exec event-bridge python3 -m opc_bridge.cli events --limit 20   # 事件與投遞結果
docker compose exec event-bridge python3 -m opc_bridge.cli backfill --since <ISO> --command '...' --auth-event <id>
docker compose exec frontdoor opc-paperclip labels ensure                      # track/style 標籤 (冪等)
tests/event-bridge.sh        # 離線單元 gate (在 image 內跑)
tests/event-loop.sh          # live: Paperclip → bridge → Buzz → gate 端到端
tests/autonomy.sh            # live: mandate/政策/重啟/鎖定拒絕
tests/admission.sh           # live: Lab 0% 硬鎖、重啟、adaptive 不覆寫
tests/buzz-event-gate.sh     # buzz patch 是否真的進了 artefact
```

- 改 `patches/<proj>/` 後: `scripts/prepare.sh` → `docker compose up -d --build <svc>`。
- 手動 build 單一 image: `docker build --target opc-relay -t ${IMAGE_PREFIX:-opc}/buzz:local -f upstream/buzz/opc/Dockerfile upstream/buzz` (其餘服務同理, 見 compose 的 build 區段)。
- image prefix 由 `.env` `IMAGE_PREFIX` 控制 (預設 `opc`); compose project name 由 `COMPOSE_PROJECT_NAME` 控制 (預設 `opc`)。

## Superpowers 開發分支規則

- **不要使用 git worktree。** 使用 Superpowers 執行規劃或開發流程時, 一律在目前 checkout 以 `git switch -c <branch>` 建立一般 branch 後再工作。
- **branch 名稱必須描述實際交付意圖。** 使用 `feat/<feature>`、`fix/<bug>`、`chore/<maintenance>` 等語意前綴; 例如開發 `x` 功能就用 `feat/x`。不要因為先寫 spec 或 plan, 就把功能分支命名成 `docs/...`、`spec/...` 或 `plan/...`；`docs/...` 只留給純文件變更。
- 規劃階段產生的 spec / design / plan **盡量直接 commit 在同一條 new branch**, 再於該 branch 繼續實作, 不要先 commit 到 `main`。

## 不變量 (改動前必讀)

1. **Buzz 一個 canonical host = 一個 community** (schema UNIQUE + NIP-42/98 以連線 host 驗簽名)。改 host → 改 `.env` `BUZZ_RELAY_URL` → 重啟 buzz + frontdoor → **重跑 add-member** (community 是新的)。Host 不要用 proxy 改寫 (會弄壞簽名驗證)。
2. **Hermes Kanban 關閉** (Paperclip 是唯一 work plane): 由 managed scope (`/etc/hermes/config.yaml`, 來源 `patches/{hermes,buzz}/managed-config.yaml`) 強制 `agent.disabled_toolsets: [kanban]` + dispatcher off, dashboard/agent/人改不掉 (list 是覆寫語意; buzz 那份必須是 hermes 那份的超集, `scripts/prepare.sh` 擋)。別把它們開回來。細節見 [hermes-runtime.md](docs/agents/hermes-runtime.md)。
3b. **兩條入口、兩個身分**: entrypoint 以 root 起再降權到 runtime user, 但 `docker compose exec` **永遠**落在 root — 兩者共用同一批可寫的樹, 而**誰先建立誰擁有**。paperclip entrypoint 的 `opc_own_runtime_trees` 每次開機用 first-mismatch `find` 探測 `/prototypes` 與 runtime user 的 cache, 不符才 `chown -R`(乾淨時只花一次 metadata walk)。之所以值得主張這個不變量, 是因為**症狀都不像權限問題**: git 說 `dubious ownership` 然後 commit 靜靜失敗、Next 的 `EACCES: mkdir .next/dev` 只以 API 500 呈現、pnpm 說 `attempt to write a readonly database`。這與 `/keys` 是**不同**問題 — 那邊是刻意的 600 root 機密, 解法是鏡像一份給 runtime uid, 不是 chown。
3. **nix: 一個 store、一個 daemon、兩層 profile**。`/nix` 是**單一共用 volume `opc-nix`** (buzz/frontdoor/hermes/hermes-dashboard/paperclip 全掛同一個), 由 compose service **`nix-daemon`** 獨佔擁有 (`patches/nix-seed/opc-nix-daemon.sh`, 與 nix-seed 同 image 的長駐角色)。之所以能一個 daemon 服務全部容器: **unix socket 放在共用 volume 上跨容器連得到** (實測: daemon 在 hermes、client 在 hermes-dashboard 以 uid 10000 連上)。daemon 獨佔的原因是這些事只能有一個 writer: volume seeding、系統 profile 自癒、共用 agent profile、wrapper 發佈 —— 四個容器同時對同一個 store 自癒就是 race。
   - **兩層 profile**: 系統層 `per-user/root/profile` (12 工具, **只有 root 能改**) 在 PATH **最前**; 共用 agent 層 `profiles/opc-agents/profile` 在其後。所以 agent 裝的東西全棧可見, 但**蓋不掉**系統工具, 自癒也騙不了 (偵測讀 profile 路徑, 不是 `command -v`)。**加新 seed 工具時必須同時加進偵測條件** (`patches/nix-seed/opc-nix-daemon.sh` 的 `SEED_TOOLS` 清單 — 偵測與自癒的安裝清單都從它派生, 只有一個地方要改; 與 Dockerfile 的清單是兩個必改的地方), 否則既有 volume 永遠收不到它 —— image 的 `/nix-seed` 只在 volume 空的時候被複製, 既有 volume 的唯一入口是自癒。自癒與 Dockerfile 用**同一個 pin** (`$NIXPKGS`), 否則既有機器拿到的版本會與乾淨機器不同。
   - **agent 自主安裝**: nix 從 single-user 改為 **multi-user**, 非 root 的 agent 自動偵測 socket 即可安裝。權限靠群組 **`nixagents` gid 3000** (跨 image 必須同數字 —— 共用 volume 上比對的是數字); hermes 的 s6-setuidgid 與 paperclip 的 gosu 都會帶 supplementary groups, 但 frontdoor 的 `opc-hermes-acp.sh` 用 `setpriv --groups 3000` (該 image 沒有 uid 10000 的 passwd entry, `--init-groups` 不能用, 而原本的 `--clear-groups` 會把群組全丟掉)。
   - **agent 一律走 `nix-add` / `nix-rm` / `nix-list`** (daemon 發佈到 `/nix/var/nix/opc-bin`), **不要裸 `nix profile add`**。兩個理由: 裸 add 進的是呼叫者自己的 profile, 不在別人 PATH 上 (「裝一次大家都有」無聲失效); 而且它會在 `$HOME` 留下 resolve 得進 `/nix/store` 的 symlink 鏈, 而 hermes-dashboard 的 Files page 用無 per-entry 保護的 list comprehension 建清單 (`web_server.py:2562-2567`), 對逃出 managed root 的 entry 直接 403 (`:2425`) —— **一條 symlink 就讓整個目錄列不出來**。帶 `--profile` 時 symlink 指向 HOME 內尚未存在的路徑, 不會逃逸 (兩種都實測過)。frontdoor entrypoint 另有開機清除當保險。
   - root 經 `docker exec` 的 `nix profile add` 仍然是**系統層**安裝 (SETUP.md 的既有語意不變)。加 tool 用 `add` (deprecated `install` 會蓋掉 profile)。
   - **agent 不准 `apt-get`**: apt 寫進 container layer, rebuild/recreate 就消失; nix 寫進 volume。規則寫在 `patches/{buzz,hermes}/SOUL.md` (hermes 全 lane) 與 `patches/paperclip/skills/container-tools/` (omp agent)。
4. **mise toolchain 持久化**: buzz/frontdoor/hermes/paperclip 各有 `*-mise:/opt/mise` volume; 空狀態首次開機 `opc-mise-seed.sh` 自動裝 node@lts + rust@stable + omp prebuilt (`github:can1357/oh-my-pi@19.4.1`, ~250MB)。PATH 尾掛 mise shims (baked node 優先, mise 補缺口)。日常加 toolchain = `docker exec <c> mise install <tool>`; 升 omp = `mise use -g github:can1357/oh-my-pi@<ver>` **每個容器各一次** (零 rebuild; entrypoint 的檢查是 install-if-missing 不是 reconcile, 所以 bump pin 只影響空 volume)。
5. `docker compose down -v` 後: relay/agent keys、community、tencentdb admin、paperclip bootstrap 全部重建 (bootstrap 皆 one-shot 自動化, 應一次到位); `opc-gh-creds` 由 `host-sync` one-shot 在每次 `up` 從 host `~/.ssh`/`~/.config/gh`/`~/.gitconfig` 自動鏡像, 不會再空 volume; `opc-prototyper-home` 同理由 `host-sync-claude` 從 host `~/.claude/.credentials.json` 重建 (無 host login 只是 claude_local 不可用, 不擋 `up`)。
6. 容器內 root 隨便折騰, 但**沒有 host mount / privileged** — 隔離不可破壞。
6b. **prototype 與正式 project 同級, 只有人明確要求才刪。** 沒有任何自動回收
   prototype 目錄或 Paperclip project。唯一的刪除路徑是
   `prototype destroy <name>`, 它會先列出將刪的東西並要求打名字確認, 且**刻意不提供
   `--yes`** — 那個旗標會讓這條規則變成一行 script 就能繞過。preview 不會自動停
   (曾經的「閒置 7 天」已拿掉, 理由見已知坑); 關掉也只停 process, 不動資料。手動回收面共兩條: prototype 走 `prototype destroy <name>`; **hermes 專家
   的常駐 devenv 租約走 `devenv release scientist`** (在 paperclip 容器內跑) —— 專家退役
   時要記得, 否則那顆 DB 與 valkey 槽位會一直佔著, 而 `devenv-expert-leases` one-shot
   每次 `up` 又會把它 provision 回來 (要真的退, 連 one-shot 一起從 compose 拿掉)。
   **Paperclip v2026.1106.0 起,「沒有自動回收」的範圍要講清楚**: terminal-workspace
   reaper 會處理 **execution workspace**(`sourceIssueId IS NOT NULL` 的 task worktree),
   不是 project workspace。它的三道閘都讀程式碼確認過: (1) 整個 issue tree 都是
   terminal 狀態; (2) 沒有 live heartbeat run、也沒有 runtime service 從該 worktree
   跑著; (3) **archive** 另外要求已交付 (merged / PR) 且 working tree 乾淨。compaction
   只搬走 `.gitignore` 忽略、且不含 tracked file 的 regenerable 目錄 (`node_modules`
   `dist` `.next` `target` …), worktree/branch/commit/來源檔全留, 重開票就是重跑一次
   install/build — 這是刻意的取捨 (上游預設 1 小時後 compaction、1 天後 archive)。
   `/prototypes` 是 project workspace, 不在這條路徑上; devenv/podenv 租約也不在。
   (「已確認 5 個週期性 timer 沒有一個碰 workspace/project」這句在 v2026.1023.0 之前是
   真的, 新版的 reaper 就是那第 6 個 — 但它只碰 execution workspace。)
7. **`upstream/` 是 submodule** — 直接改它 = 改壞版控。改動一律放 `patches/`。升版後 (新 tag checkout) patches 可能不兼容, 升版前 review upstream changelog。
8. **專家住在 `hermes-profiles`，`hermes` 不得掛 `frontdoor-hermes`。** 專家與參謀長同為 uid 10000；profile guard 不是 OS 隔離，掛載即暴露參謀長的 Buzz key。專家彼此共用容器與 uid 是 multiplex 的記憶體取捨；需要硬隔離才用 per-profile s6 slot。
   - **dashboard 是刻意的例外**：保留兩顆 volume，讓 operator 一次登入看到全部 agent。v1.0.0 起它是觀察者 (`OPC_HERMES_DASHBOARD_OBSERVER=1`)，只關掉 Chat／PTY 等 WebSocket shell 路徑；**HTTP Files API 沒被關**：dashboard 的 HERMES_HOME 是前門 home，經驗證的 operator 仍可從 Files (`/api/files/read`) 讀到前門 home 的四個 key 檔 `.agent.nsec`、`.paperclip-api.key`、`.opc-control.key`、`.opc/git/.nostr-key` (600、uid 10000，而上游 sensitive-filename denylist 不認得 OPC 的檔名)。這是 operator 主動發起的已接受代價，自主專家碰不到。不要以移除 dashboard 掛載改變這項取捨。dashboard 的 `command` 第一個參數必須是 `dashboard`，否則會與 gateway 搶 profile log lock。
   - `hermes` 等 `devenv-expert-leases` 完成才 seed profile，但**租約失敗只降級專家，不擋 gateway**。one-shot 一律 exit 0，失敗印遮蔽密碼的 WARNING。以 `tests/scientist.sh` 驗隔離與實際 `psql` 連線；修復後重跑 `docker compose up devenv-expert-leases`。見[專家隔離、dashboard 與憑證](docs/agents/hermes-runtime.md)。
9. **devenv S3 是按需, 不進 default, 不擋非 S3 路徑。** `devenv provision <key>` 預設仍是 `postgres,valkey`; S3 只有 `--with s3` 或 `--with postgres,s3` 才會建立。`devenv-s3` 不健康時 `devenv provision --with postgres`、`devenv list`、`devenv release <non-s3-key>` 必須照常成功, `paperclip` service 沒有 `depends_on: devenv-s3: condition: service_healthy`。Silo 壞掉只讓本次選到 `s3` 的 provision/release 以 exit 4 失敗, 不留半成品 (不寫 `.env`, 不留空 registry row)。偵測器是 `tests/devenv-s3.sh` 的 `Postgres-only provision ignores dead S3` / `devenv list ignores dead S3` / `dead S3 provision exits 4 without state` 三條。
10. **devenv S3 的 lifecycle 是 named volume + 手動回收。** `devenv-s3-silo-data:/data` 是唯一的 durable store; object 與 IAM 經 `devenv-s3` 重建/force-recreate 保留, 只有 `devenv release <key>` 會 force-empty bucket 再刪 user/policy (冪等, 失敗時 registry 保留 truth 供重試)。沒有 GC、沒有 idle expiry、沒有 quota。Salt 變更會使所有已發 S3 租約的 derived secret 失效, 與 postgres/valkey 相同。

11. **事件只能有一個投遞者: `event-bridge`, 而且它有自己的身分。** Paperclip 的工作事件 (issue 進入 done/blocked/cancelled、run 失敗) 由 sidecar `event-bridge` 輪詢後, 以 `/keys/paperclip.nsec` (kind:0 `paperclip`) 發佈到原始 Buzz thread; 舊的 `opc-issue-watcher.sh` 已刪除, 因為它用參謀長的身分發文, 而且每個 ticket 一個 process 無法持有 durable cursor。身分隔離是硬邊界: bridge 只讀 `paperclip.*` / `paperclip-api.key` / `opc-control.key`, 不讀 `agent.nsec`; Paperclip Notifier 除了自己建立的控制頻道 (建立者會自動成為成員) 之外不加入任何頻道 (沒有 membership 就不會被 buzz-acp 當成可驅動的 agent), 也不發 kind:10100。`paperclip` 在 open 頻道直接發文即可 (任何已驗證的 key 都能), private 頻道才需要 membership 或 fallback。事件契約的 `event_id` 是去重鍵: issue 事件用 `(issue,status,terminal_ts)`、run 事件用 `(run,status)` — **不能只用 issue id**, 同一張票重開再完成必須是兩個事件。可靠度是 at-least-once + 消費端冪等: bridge 崩在「relay 已接受、本地還沒記錄」之間會用同一個 tag 重送, 由 buzz-acp 的 gate 丟掉重複。事件來源必須可驗證: `opc-event` tag 只在作者是 `paperclip.pub` 時被承認, 其他作者的 tag 一律丟棄並記 log。
12. **自主權是持久授權, 不是推論; 控制由程式執行, 不是靠 prompt。** 優先序固定為 hard safety (10) > operator override (20) > Execution Mandate (30) > adaptive (40) > default (50), 同級時 project > track > company, 再比新, 最後取**較嚴格**的值。Mandate 只能由 owner 在控制頻道 (`opc-control`) 發出的簽名指令建立/撤銷, Hermes 可以提議但不能自授。**Track 綁 agent 群**: Core = `role:engineer`, Lab = `Prototyper` + `Scientist`; 因此 `Core 100% / Lab 0%` 用 Paperclip 原生的 `PATCH /api/agents/:id {status:"paused"}` 精確實現 (新 wake/claim 被擋、在跑的 run 繼續、重啟後仍有效), 已排隊但未開始的 run 會被 Paperclip 取消並回報 — 不是靜默。解鎖永遠是 operator 的明確指令, 不會自動恢復。配比的自適應調整 (`patches/event-bridge/opc_bridge/adaptive.py`) 只用最近 60 分鐘的 run 時數算 core/lab 實測比例; 樣本不足不動, 差距 >15 點且持續 30 分鐘才往實測方向移一格, **永遠不會把任何一軌調到 0** (只有 operator 能暫停), 且只要存在 operator 設定的 allocation 就完全不動作。狀態在 `GET /v1/control/state` 的 `adaptive`。Force stop 只終止指名的那一個 run, 需要 owner 簽名 (作者、新鮮度、指令原文、一次性使用都驗), 不刪 workspace。健康監控只告警: 沒有進展 >30 分鐘且健康訊號異常才通知, 每 30 分鐘提醒一次, **任何情況都不會自動終止**; 沒有足夠資訊時 (`hermes_gateway` run 沒有 pid) 回報「無法確認」而不是判定卡死。政策與控制狀態存在 `opc-event-state` volume 的 sqlite, 明確是 Policy Configuration, 不是第二個工作權威。

## 已知坑：依改動範圍查閱

改相關元件前先讀對應頁。各頁保留版本限定、故障症狀、已驗證的做法與仍未驗證的假設。

| 改動範圍 | 適用文件 |
|---|---|
| Nix seed、mise、prepare、upstream 升版 | [建置與升版](docs/agents/build-and-upgrades.md)：build 順序、工具成本、版本漂移與 gates |
| Hermes / frontdoor / dashboard | [派工、專家與憑證](docs/agents/hermes-runtime.md)：`SOUL.md` 與 skill 分工、profile 隔離、model seed、UID 與 HOME |
| Prototype 或工程票 preview | [Preview 生命週期](docs/agents/preview.md)：兩種 workspace、board key、port、`serviceStates`、交接與重開限制 |
| Paperclip agent、adapter、bootstrap | [Agent 與 runtime](docs/agents/paperclip-runtime.md)：legacy runner、ACPX terminal、喚醒、清理與 skill reconcile |
| PostgreSQL、Valkey、S3 或 Podman 租約 | [Devenv 與 podenv](docs/agents/leases.md)：schema、salt、探測、網路、資源限制與回收；RabbitMQ 見上方架構與 `tests/devenv-rabbitmq.sh` |
| Buzz relay、事件或記憶 | [Buzz 與 TencentDB](docs/agents/buzz-and-memory.md)：netns、通知與刪文、meta registry、`_meta.buzz.memoryEvents` (Buzz) 與 `_meta.opc.memoryEvents` (gateway 蓋章的多管道) 的契約 |

## 檔案地圖

- `docker-compose.yml` / `.env.example` / `SETUP.md` — 部署核心
- `patches/<proj>/` — 改寫的 Dockerfiles + entrypoints (唯一客製來源; 內容 = 各 repo 的 opc/ 目錄)
- `patches/nix-seed/` — 獨立的 seed image 與共用 daemon；工具清單與 build 依賴見「架構」。
- `patches/{buzz,hermes}/SOUL.md` — agent 身分 + 「不自己實作」規則 (兩份必須相同; 唯一對所有 lane 都生效的位置)
- `patches/<proj>/opc-mise-seed.sh` — 每 project 一份, entrypoint source 的 mise bootstrap (空 volume 自動裝 node/rust/omp)
- `patches/<proj>/opc-model-seed.sh` — `buzz`/`hermes`/`paperclip` 三份必須逐字相同 (`scripts/prepare.sh` 擋)。它把 `.env` 的 `OPENAI_BASE_URL`/`OPENAI_MODEL` 落實到兩個消費端: hermes 的 `config.yaml`(`model.default`/`base_url`), 以及 omp 的 `models.yml`(自訂 provider `opc`) + `config.yml`(`modelRoles.default: opc/<model>`)。寫入用 provenance ledger: 只改「上次是自己寫的值」, 人在 dashboard / `/model` / 手改 `models.yml` 的一律保留; 歷史預設值清單只服務「沒有 ledger 的舊 volume」的一次性 bootstrap。`tests/model-seed.sh` 是它的離線 gate。
- `patches/{hermes,buzz}/managed-config.yaml` — Hermes managed scope (build 時放進 image 的 `/etc/hermes/config.yaml`): 不變量 2 的 Kanban、`platforms.buzz.enabled: false`、lazy install 關閉; frontdoor 那份另含 `webapp.*`、`dashboard.basic_auth`、`api_server` 關閉。用法與坑見 hermes-runtime.md。
- `patches/buzz/{opc-gateway-supervisor.sh,opc-agent-gitconfig.sh}` — frontdoor 常駐 gateway 的監督者, 與參謀長 agent git 身分檔 (`$HERMES_HOME/.opc/git/`)。`patches/buzz/patches/hermes-opc-gateway-guards.patch` (dashboard 觀察者 + attach-only, 維護成本中) 與 `hermes-acp-memory-ingress.patch` (記憶入境, 維護成本高) 是 Hermes source 的 OPC patch。
- `tests/{webapp,hermes-patches,frontdoor-units}.sh` — Webapp/supervisor live gate、Hermes patch 離線 gate、frontdoor image 單元 gate。
- `patches/hermes/opc-env-value.sh` — 專家 lease `.env` 的共用讀取器。entrypoint `source` 它拿 `opc_env_value` 函式, `tests/scientist.sh` 在容器裡把**同一個檔**當 CLI 執行 (`opc-env-value.sh <file> <name>`)。寫的人與驗的人用同一份 parser, 否則 gate 會對著跟 gateway 不同的值變綠; default-profile seed 另用上游 secret-scope parser, 見下一項。
- `patches/hermes/opc-default-env.py` — gateway default 與 expert profile 的 scoped `.env` reconcile。default 的 `API_SERVER_KEY` 以 compose 為準並處理輪替／撤銷；expert 用 `--provider-only`，不碰自己的 listener key。provider 變數以 `.opc-provider-seed.json` 的 hash provenance 追蹤，只輪替自己寫的值，保留 operator 值／刻意空白；無 ledger 但與 Compose 相同的非空值可接管。若 scoped key/base URL 與 Compose 不同，該 profile 的 model/endpoint 也不移動，避免把舊 key 送往新 endpoint。舊機器明確接回 stack provider 的指令見 SETUP.md。dashboard 不執行它，也不 seed/reconcile frontdoor home 的 model。`tests/hermes-default-env.py` 驗 credential，`tests/hermes-model-startup.py` 在無網路、無持久 volume 的臨時容器跑真的 entrypoint，驗 dashboard ownership 與 default/expert 輪替。
- `patches/paperclip/patches/{omp-acpx-runtime-env,task-bound-runtime-mcp,acpx-terminal-env,acpx-terminal-projection,custom-acp-command-probe,harness-health-verification}.patch` — OPC 的 runtime 環境、task-bound MCP 與 harness 驗證。image build 先依 `acpx@0.22.0.patch` 的新內容重算 pnpm lock，再 frozen install。`tests/paperclip-acp-terminal.sh` 在 server 和 provider pack 各走真正的 terminal callback + HTTP run JWT，兩邊都是 ACPX 0.22.0；這不是遠端部署 gate。
- `patches/tencentdb-agent-memory/MemoryCore/` — core Dockerfile、`opc-tencentdb-provision.sh` 與 `patches/v3-meta-schemas.patch`。team/agent create 的顯式 ID 用 `patch -p1 --fuzz=0` 疊加；**不可整檔 COPY**，否則會靜默抹掉上游 schema，健康檢查仍可能綠。
- `patches/paperclip/skills/<slug>/` — vendor 的第三方 skill (SKILL.md + sibling 檔 + `SOURCE` 記 repo/SHA); image 內落在 `/opt/opc-skills/`, bootstrap 裝進 company library
- `patches/paperclip/templates/_layers/<name>/apply.sh` — 選配的 layer (`prototype layer add`)。**layer 之間必須獨立** — 需要知道另一個 layer 存在的 layer 是設計失敗, 它會讓測試從線性變成組合爆炸。用 script 而非複製檔案, 是因為 tailwind/shadcn 有自己的 installer, 複製快照等於凍結我們控制不了的版本
- `patches/paperclip/templates/<name>/` — `prototype create --template` 的 scaffold。**是程式碼不是文件**: env 覆蓋順序、`NODE_ENV`、`allowedDevOrigins`、valkey ready check 每一條都是一次除錯換來的, 讓 agent 照文件重打必然出錯 (已發生過)。改了跑 `tests/prototype-template.sh`
- `patches/paperclip/prototype/` — `prototype` CLI (paperclip-aware 的工作流層: project + git + 租約)。**刻意不放進 devenv** — devenv 是通用資源租約, 不該認識 paperclip; 它只多一個 `mark-exposed` 供 `devenv list` 標記
- `patches/paperclip/skills/{devenv,prototype-workspace}/` — first-party skill (租約用法 / prototype 工作流 + 覆寫 vendored `prototype` skill 的第 1、3、6 條規則)
- `patches/paperclip/devenv/` — `devenv` CLI + `providers/{postgres,valkey,rabbitmq,s3}.sh` + `bootstrap.sql`;
  image 內落在 `/usr/local/lib/devenv/`, symlink 到 `/usr/local/bin/devenv`。schema 由 `opc-devenv-seed.sh` 每次開機套用 (冪等, 後端不通只警告不擋 `up`)。`providers/s3.sh` 用 pinned `mc` reconcile bucket/IAM/policy；`providers/rabbitmq.sh` 用 internal management API reconcile vhost/user/permissions/limits，Paperclip image 內的 `amqp-tools` 是 live/client surface。
- `patches/event-bridge/` — OPC Event Bridge (Python stdlib + sqlite, image 以 frontdoor image 為 base, 重用其中的 `buzz` CLI 與 python3)。模組: `poller` (issue/run → 事件), `deliver` (outbox), `policy`/`control` (優先序與控制), `health` (分類與提醒), `routes`/`api`/`cli` (內部 API 與 `opc-control`)。狀態在 `opc-event-state` volume, 只放投遞/政策/稽核, 不是工作權威
- `patches/podenv/` — podenv 巢狀容器 lane 的獨立 build context (`Dockerfile` + `containers.conf` override + entrypoint + restore script), 與 `patches/nix-seed/` 同一類 (compose service, 不是 submodule 的 `opc/` overlay); 消費者是跑著的 `podenv` service 本身, **paperclip 完全不 `FROM` 它** —— client 是 apt 裝的 `podman-remote`, 見 `patches/paperclip/Dockerfile` 裡的說明
- `patches/paperclip/podenv/` — `podenv` CLI + `bootstrap.sql` (與 devenv 共用 control database, 只多自己的 table); image 內落在 `/usr/local/lib/podenv/`, symlink 到 `/usr/local/bin/podenv`。schema 由 `opc-podenv-seed.sh` 每次開機套用
- `patches/paperclip/skills/podenv/` — first-party skill: 何時用 podenv 而非 devenv (機制強制, 不只是建議)、`provision`/`release`/`list` 用法、MySQL 5.7 完整範例
- `scripts/prepare.sh` — 同步 patches 並檢查副本一致。兩個 Hermes entrypoint 的 `OPC_CONFIG_VERSION` 必須等於上游 `_config_version`；先讀中間每個 `_migrate_to_N` 才 bump。`OPC_CONFIG_VERSION_LEGACY=34` 只供既有無版本欄的檔重新入梯，凍結不動。
- `scripts/` 放操作工具：`outdated.sh` 依目前 pin 判 stable tag，`upgrade-preflight.sh` 做唯讀檢查 (patch 探測從 patch 自己的 `--- a/` 標頭取檔、依 Dockerfile 順序疊加套用)，`tag-family.sh` 是三支升版工具共用的「HEAD 上哪個 tag 是 pin」規則，`upgrade.sh` 未獲 `OPC_UPGRADE_ACK_FINDINGS=1` 不會帶 findings 繼續。`load-env` 供 setup、upgrade 與 tests 共用；`host-sync` worker 與 hooks 負責同步，GitHub / Claude 腳本是薄 wrapper。
- `tests/` 放驗證工具。`audit-bootstrap.sh` 查每份狀態有無產生者；`connectivity.sh` 驗連通，**不證明 migration 前進**；`migrations.sh` 比對資料庫與 pin、Hermes config，以及 TencentDB meta routes。功能改動跑對應 gate；乾淨安裝走 `fresh-install.sh`。`s3-pins.sh` 是 S3 image 的離線 pin gate (見架構 devenv 段); 它證明「拉得到」只能靠 `--pull`, `fresh-install.sh` 共用 image cache 證明不了。各 gate 的涵蓋範圍與離線 fixture 見[建置與升版](docs/agents/build-and-upgrades.md)。
- `upstream/<proj>/opc/` — prepare.sh 產物, 勿手改
- `tests/acp-smoke-test.mjs` — omp ACP handshake 驗證 script (在 paperclip 容器內跑)
- `patches/hermes/profiles/<name>/SOUL.md` — 專家 agent 的身分。**不是** `patches/hermes/SOUL.md` 的副本: 那份帶著「你不是實作者」, 而專家的工作就是自己動手, 套上去會切斷探索迴圈
- `tests/scientist.sh` — 專家 lane 的端到端 gate (volume → gateway → 身分 → 記憶 → board)
