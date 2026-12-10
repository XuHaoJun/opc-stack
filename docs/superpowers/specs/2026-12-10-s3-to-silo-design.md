# S3 物件儲存換成 Silo (Buzz + devenv) — Design

日期：2026-12-10 · branch：`fix/s3-to-silo` · 已經過一次乾淨 context 的 spec review（併入下文；review 的 checkout 在 scratchpad，不入 repo）

## 為什麼

- `minio/minio` 與 `minio/mc` 兩個 Docker Hub repo 已刪除，`dl.min.io` 回 410，quay.io 要登入（2026-12-10 實測）。現役機器靠本機快取活著：`minio/minio:latest` = `RELEASE.2025-09-07T16-13-09Z` (`sha256:14cea493…`)，`minio/mc:latest` = paperclip pin 的同一個 build (`a7fe349e`)。乾淨機器、或一次 `docker image prune -a`，`buzz-minio`、`buzz-minio-init` 與 paperclip 的 `minio-client` stage (`patches/paperclip/Dockerfile:39`) 全部拉不到 → 違反「新機器開箱即用」。
- Buzz 上游已換成 `pgsty/silo` + `pgsty/mc`（block/buzz PR #8023，2026-10-07；pin 出現在上游 4 處且一致：`docker-compose.yml`、`docker-compose.harness.yml`、`deploy/compose/compose.yml`、`deploy/charts/buzz/values.yaml`）。上游換之前釘的正是我們現役這顆 `RELEASE.2025-09-07T16-13-09Z`，所以我們走的是上游走過的同一條路。
- 使用者決定 devenv 也一起換（原為 RustFS `1.0.0-rc.3`）：一種物件儲存、一個 `mc` 版本、`mc admin` 原生相容、脫離 pre-1.0。

## 目標

1. 兩處 S3 都改用 Silo，`mc` 統一用 `pgsty/mc`；pin 與 Buzz 上游一致（政策見「Pin 政策」）。
2. 乾淨機器不依賴任何 `minio/*` image —— 由**離線結構檢查 + 匿名 pull 檢查**證明；`tests/fresh-install.sh` 只負責功能證明（它共用同一個 docker daemon 與 image cache，證明不了「拉不到」）。
3. 現役機器：Buzz 媒體資料不遺失、bucket 維持 private；devenv 現有 S3 租約為 0，換後新租約照常可用。
4. 既有 devenv S3 合約不變：`devenv provision --with s3` 產出同樣的 `.env` 欄位、per-lease bucket/user/policy 隔離、presigned、multipart、durability、release 冪等、S3 壞掉不擋非 S3 路徑（不變量 9、10 的行為；三條 dead-S3 gate 不動）。

## 非目標 / 反目標

- **不合併成一台**：`buzz-minio` 與 `devenv-s3` 仍是兩個 container、兩顆 volume、兩組 root 帳密（durable owner 不同；合併會讓 devenv 管理權碰到 Buzz 資料）。
- 不從原始碼自 build；不改 Buzz relay 的 S3 用法與 env；不改 devenv CLI 介面。
- 不做 RustFS → Silo 資料搬遷（現役 0 個 S3 租約）。
- 不照抄上游 CI 的 `ghcr.io/block/buzz-minio:latest`（amd64-only、浮動 tag，上游自己也列為待清理）。

## 方案比較（已與使用者討論定案）

| 方案 | 取捨 | 結論 |
|---|---|---|
| A. 兩邊都 Silo + `pgsty/mc` | 一套軟體、一個 client 版本、對齊上游、`mc admin` 原生相容；代價：兩邊都依賴同一個 fork、devenv gate/文件要改、devenv 授權由 Apache-2.0 變 AGPL-3.0 | **採用** |
| B. Buzz Silo、devenv 留 RustFS | Buzz 最小改動；devenv 仍 rc | 使用者否決（要一起換） |
| C. 兩邊都 RustFS | Apache-2.0；Buzz 要搬資料、偏離上游、pre-1.0（上游另有 RustFS PR #7875 仍 open） | 否決 |

**依賴風險（記錄、接受）**：pgsty/silo 與 pgsty/mc 由 PGSTY (Pigsty) 發佈，AGPL-3.0，multi-arch；release 約每月 1–3 次；但 bus factor ≈ 1（近 100 個 commit 九成以上出自同一人），repo 曾改名一次（`pgsty/minio` → `pgsty/silo`，不 redirect），沒有 GHCR 鏡像。對單人 stack 可接受，緩解：digest pin + 現役切換前把舊 image 與新 image 都 `docker save` 進備份目錄；最壞情況 Silo 有附 checksum/SBOM 的 GitHub release binary 與可 build 的原始碼。

**授權取捨（刻意反轉）**：2026-08-22 選 RustFS 的理由之一是 Apache-2.0；本次接受 devenv server 改為 AGPL-3.0。只在本機跑未修改的 image、不散佈，沒有額外義務。

## 設計

### Pin（單一來源與政策）

- server：`pgsty/silo:RELEASE.2026-09-16T00-00-00Z@sha256:635197cb9f36d01bee221d34d1c7d7960f6a95c48b0b6c01d99cd13bdae51a46`
- client：`pgsty/mc:RELEASE.2026-09-16T00-00-00Z@sha256:cfc83108c3abb371f8fb84d99c1fdc88f8c237e022409b0081fb7c0a3be634dd`
- 兩者皆 linux/amd64 + linux/arm64，可匿名 pull（空 `DOCKER_CONFIG` 實測）。
- **Pin 政策**：opc 的 Silo/mc pin 必須**等於或新於** Buzz 上游 canonical 檔 `deploy/compose/compose.yml` 的 pin；新於時要在 compose 旁的註解寫明理由（例：上游尚未採用的安全修正）。初版取等於（與上游逐字相同）。devenv 與 Buzz 共用同一組 opc pin；若 Buzz 上游將來離開 Silo，preflight 報 finding，由人決定 devenv 是否跟隨——預設 devenv 留在 Silo、用 opc 自己的 pin。
- **檢查放哪裡**：
  - `tests/` 結構檢查（離線）：比對 compose 與 paperclip Dockerfile 的 pin 與「已 checkout 的」`upstream/buzz/deploy/compose/compose.yml`（等於或新於）；上游 4 處彼此不一致時也報。**不放 `scripts/prepare.sh`**：`scripts/upgrade.sh` 在 `git checkout $TAG` 與 `git add` 之後才跑 prepare（`set -e`），硬擋會留下已移動的 submodule 與未 rebuild 的 stack。
  - `scripts/upgrade-preflight.sh buzz <tag>`：在 checkout 前以 `git show "$TAG":deploy/compose/compose.yml` 讀**目標 tag** 的 pin，漂移時報 finding，並列出 pin bump 的必要步驟（下一節）。
- **Pin bump 是跨元件改動**：mc pin 在 paperclip Dockerfile，Silo pin 在兩個 service。bump 時要：備份 `buzz-miniodata` → recreate `buzz-minio`、`buzz-minio-init`、`devenv-s3` → rebuild paperclip → 跑 `tests/devenv-s3.sh` 與 Buzz 上傳檢查。`scripts/upgrade.sh` 的 `SERVICES[buzz]` 目前不含 `buzz-minio`，preflight finding 必須點名這些步驟（是否把 bump 自動化進 upgrade.sh 由 plan 判斷，最小要求是 finding 列清單）。mc 20261112 起嚴格解析 policy JSON——我們的 policy 是純 Version/Statement，現在沒事，但寫進 bump 注意事項。

### Buzz

- `buzz-minio`：image 換 Silo pin；`command`（`server /data --console-address :9001`）、`MINIO_ROOT_*`、healthcheck `curl -f …/minio/health/live`（與上游相同；image 內有靜態 curl）不變。加 `MINIO_BROWSER: "off"`（console 現在是完整 admin UI，同網路任何容器都連得到；預設關，見「需要使用者決定」）。**volume 名 `buzz-miniodata` 不變**。
- `buzz-minio-init`：image 換 `pgsty/mc` pin；照上游在 `mc mb` 後以 `&&` 串 `mc anonymous set none`（對既有 bucket 安全：只移除 canned anonymous statement；現役 `buzz-media` 已實測為 `private`，所以行為不變）。
- **資料格式證據**：現役 `.minio.sys/format.json` 為 `xl-single`（已實測）；Silo 宣告 object layout、`.minio.sys`、xl/xl-single 格式不變；Silo migration 文件有一份「MinIO 2025-10 → Silo RELEASE.2026-09-16、Compose 單節點單碟 `server /data`」的實地報告，與 buzz-minio 幾乎相同。旁路仍以現役 volume 備份還原實測（見驗證）。

### devenv

- `devenv-s3`：image 換 Silo pin；**必須加 `command: ["server", "/data"]`**（image 的 CMD 是不帶參數的 `silo`，RustFS 靠 `RUSTFS_VOLUMES` 不需要 command）。env 由 `RUSTFS_*` 改為 `MINIO_ROOT_USER/PASSWORD`（值仍取 `DEVENV_S3_ROOT_USER/PASSWORD`）+ **`MINIO_BROWSER: "off"`**（不只是不發佈 port：未關時 console 會聽一個隨機 port，且 9000 上的匿名瀏覽器 GET 會被 redirect 到 console）。port `127.0.0.1:${DEVENV_S3_PORT:-9002}:9000` 不變。
- **healthcheck 用 cluster 範圍**：`["CMD", "silo", "healthcheck", "cluster"]`（或 `curl -f …/minio/health/cluster`）。理由：Silo 的 `live`/`ready` 在 object layer 與 IAM 初始化完成前就回 200（IAM 在背景 goroutine 啟動），只有 `/minio/health/cluster` 在 object layer + bucket metadata + IAM 都就緒前回 503；`providers/s3.sh` 的 `mc ready` 用的就是它，所以 provider 端本來就對。**RustFS 那條「health 早於真正就緒」的坑在 Silo 一樣存在**，`tests/devenv-s3.sh` 的 recreate 後等待改 poll `/minio/health/cluster`，並保留帶認證的 API-ready 迴圈；leases.md 的坑改寫成「Silo 的 live/ready 也早於 IAM 就緒」，不是刪掉。
- **volume 改新名 `devenv-s3-silo-data`**（使用者選擇：名字標明實作，一眼看出是 Silo）。理由：RustFS 的 on-disk 格式 Silo 不認得。舊 `devenv-s3-data` 不自動刪；SETUP.md 給「確認 → 備份 → 手動移除」指令。前提條件（plan 與 SETUP 都要寫）：`SELECT count(*) FROM devenv_tenant WHERE s3_bucket IS NOT NULL` 必須為 0，否則 operator 明確接受那些租約 reprovision 後是空 bucket。
- paperclip image：`minio-client` stage 改 `FROM` mc pin（binary 仍在 `/usr/bin/mc`、`CGO_ENABLED=0`，`COPY --from=minio-client /usr/bin/mc` 不變）；`providers/s3.sh` 用到的 `mb`、`admin user add/list/remove`、`admin policy create/attach/list/remove`、`rb --force`、`ls`、`ready`、`MC_HOST_*` 在此 pin 都存在且 JSON 欄位相同（`accessKey`、`policy`），policy 重複 attach 容忍 already-applied → reprovision 仍冪等。gate 重驗。
- `patches/paperclip/devenv/shared.sh` 的 podenv 導流表加 `silo=s3`（與 `minio=s3`、`rustfs=s3` 並列）。

### 備份與退版（GATE B）

- 切換前：
  1. `docker save` 舊 image `minio/minio@sha256:14cea493…`、`minio/mc@sha256:a7fe349e…`、`rustfs/rustfs@sha256:800cf3f3…` 進備份目錄（舊 image 已不可再 pull，快取是唯一一份）。
  2. 以 upgrade skill 的 buzz 組備份（含 `buzz-miniodata`；注意它會停整個 buzz 元件）。
  3. `buzz-media` 的 `mc mirror` 邏輯備份到 host 目錄（與格式無關，7.4 MB），並記錄代表性物件的 key/size/checksum 供切換後比對；記錄 `mc anonymous get`。
  4. `devenv-s3-data` 手動 tar（devenv 不在任何 backup-skill 組，這是刻意的：devenv 是 scratch；本次因為要換 volume 才額外備份）。
- GATE B（經使用者同意才執行）：停 → 還原 `buzz-miniodata` tar → `docker load` 舊 image 並退回舊 compose。只換回 image 不夠：Silo 啟動、背景工作與後續寫入可能更新 `.minio.sys`，舊 binary 不保證讀得懂（Silo migration 文件的 rollback 節）。devenv 退版 = 切回舊 volume 名 + 舊 image。

### 文件與其他觸點

AGENTS.md（架構 devenv 段 :90、:103、不變量 9/10 的 volume 名與 RustFS 字樣、檔案地圖）、`docs/agents/leases.md`（含 `mc admin info` 那條改寫）、`docs/agents/build-and-upgrades.md`（pin 政策與 bump 步驟）、SETUP.md（:1202、:1219、:1269 與現役手動步驟）、`.env.example:226-232`（RustFS 字樣與「帳密烘進儲存」說法以 Silo 重新確認）、`patches/paperclip/Dockerfile:38` 註解、`scripts/outdated.sh` 註解、`tests/audit-bootstrap.sh:149,153`（寫死 `devenv-s3-data:/data` 與舊 mc pin）；`docs/superpowers/specs/2026-08-22-devenv-s3-rustfs-design.md` 頂端加「已被本 spec 取代」。

## 驗證

- 離線：
  - 結構：`docker compose config --images` 與 `patches/**/Dockerfile` 的所有 `FROM` 不含 `minio/`、`quay.io/minio/`。
  - 匿名 pull：`DOCKER_CONFIG=$(mktemp -d) docker buildx imagetools inspect <pin>` 對兩個 Silo/mc pin（可擴及所有外部 image）。
  - pin 一致性（見 Pin 政策）；`tests/devenv-s3.sh` 結構段改 Silo（pin、named volume `devenv-s3-silo-data`、`MINIO_BROWSER == "off"`、paperclip 不被 S3 health-gate）。
- 旁路：`tests/fresh-install.sh --keep` → setup + 全部 gate（含 `tests/devenv-s3.sh` live 全套與三條 dead-S3）+ Buzz 媒體上傳/下載。另以現役 `buzz-miniodata` 備份還原進旁路 volume，驗 Silo 讀得到既有 bucket/物件且 checksum 一致、bucket 仍 private。
- 現役：備份（上一節）→ 換 image → `tests/connectivity.sh`、`tests/devenv-s3.sh`、Buzz 上傳實測、物件 checksum 比對；失敗走 GATE B。

## 使用者決定（2026-12-10）

1. Pin 政策：等於或新於 Buzz 上游 canonical pin（新於需寫理由）；初版等於。
2. Buzz 上游若離開 Silo：devenv 留在 Silo、用 opc 自己的 pin（preflight 報 finding 供人決定是否跟隨）。
3. buzz-minio 與 devenv-s3 都 `MINIO_BROWSER=off`。
4. buzz-media 已實測為 `private`，`mc anonymous set none` 不改變行為。
5. devenv 新 volume 名：`devenv-s3-silo-data`。
