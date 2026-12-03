# Paperclip `v2026.1202.0` 升版演練

**結果：隔離演練通過，未部署。** 以正式部署正在使用的 `v2026.1106.0` image 建立獨立 Compose project，用舊版寫入測試票、留言和 OPC skills，再在同一組演練 volumes 上切換到候選 image。未複製正式資料庫，未切換 OPC 的 legacy `omp acp` 或 `hermes_gateway`。

| 檢查 | 結果 |
| --- | --- |
| Patch 與 image | 7 個 overlays 零模糊套用；ACPX profile 生成器 `--check`、Docker build、候選 image 的 `1ffe1fec` source stamp 通過。Preflight 剩 Dockerfile 漂移與會 drop 欄位的遷移兩項。 |
| 舊資料遷移 | `373 → 498` 條已套用；測試票、留言與 5 個 OPC skills 原文保留，bootstrap 可重新 reconcile。 |
| `tests/paperclip-acp-terminal.sh` | 兩個真實 ACP run 都通過：server 與 provider pack 都能用 run JWT 驗證 `/api/agents/me`，請求可覆蓋 env，後續 callback 不受影響，server signer 未進入 terminal。 |
| `tests/scientist.sh` | 45 通過，涵蓋 profile、gateway、board 與租約；不代表測過 LLM 回答。 |
| `tests/engineering-preview.sh` | 28 通過，涵蓋 worktree、owner 交接、主機讀取頁面、Done 後停止與釋放 port。 |
| `tests/event-loop.sh` | 完成通知有正確身分與 thread；bridge 停機期間的完成事件在重啟後只送一次。 |
| `tests/paperclip-workspace-routing.sh --fixture` | 192 通過。 |

**正式升版前：** 先停寫入者並備份正式 DB／volumes；不能只換回舊 image 當作回滾。新版 Assistant MCP endpoint 沒有全域關閉開關；不打算使用時，先在正式入口限制 `/mcp/paperclip`。這次沒有演練正式資料量、遠端 Runner 或 Assistant MCP 的對外曝露策略。

**清理：** 已刪除演練容器、networks、volumes、image tags、測試 DB 快照與工作目錄。清理後正式部署 18 個服務的容器 ID 不變，原 Paperclip image 仍 healthy。未清除共用 Docker build cache。
