# HeavyLock

**macOS 全機共用的重指令佇列，附選單列監控與 Claude Code 整合。**

[English](README.md)

多個終端機或 AI coding agent 同時跑 build、test、typecheck 時，整台機器會被拖慢，嚴重時甚至整台 Mac 卡死。HeavyLock 讓這些指令統一經過一道閘門：有空間就立刻執行，沒有就排隊等，輪到時原封不動地執行。

```bash
heavy pnpm test          # 現在執行，或等機器有空間時執行
heavy npx tsc --noEmit
heavy bash -c 'cd apps/web && pnpm build'
```

<p align="center"><img src="docs/images/panel.zh-Hant.png" width="440" alt="選單列面板"> <img src="docs/images/detail.png" width="460" alt="單一工作的 CPU 與記憶體"></p>

- **`heavy`**：閘門本身，是一支沒有任何相依的 bash 腳本，可以單獨使用。
- **HeavyLock.app**：選單列監控。顯示執行中和排隊中的工作、每個工作的 CPU 與記憶體曲線、各專案的用量，設定視窗也在這裡。
- **Claude Code 整合**：五個等級，從「告訴 Claude 有這個工具」到「拒絕沒經過閘門的重指令」，由你選擇，見[下方說明](#claude-code-整合)。

需要 macOS 13 以上，採 MIT 授權。

## 放行規則

`heavy` 先來先跑，每秒只檢查排在第一位的工作。以下條件全部成立時放行：

| 條件 | 預設 |
|---|---|
| 執行中的工作少於 `MAX` 個 | 核心數的一半，最多 8 |
| 忙碌核數＋暖機預留 ≤ 核心數 − `RESERVE_CORES` | 保留 20% 的核心 |
| 可用記憶體 ≥ `MIN_FREE_PCT`，且沒有記憶體壓力 | 25% |

- **暖機預留**：放行不到 `WARM_SECS`（10 秒）的工作，負載還沒有反映在 CPU 上，所以每個先當作占用 `WARM_CORES`（2 核）。有空間時，一批工作會一個接一個馬上放行，但不會在同一秒全部放行而把機器拖垮。
- **保底放行**：執行中的工作少於 `MIN`（1）個時，下一個一定放行。
- **巢狀呼叫**：`heavy` 裡面再呼叫 `heavy` 會直接執行，不重複排隊。
- **結束碼、訊號與 stdin**：都會原樣傳遞，所以 Ctrl-C 和 CI 的結束碼行為都跟平常一樣。

每次放行、結束和 hook 的判斷，都記錄在 `~/.local/state/heavylock/heavy.log`。

## 安裝

### Homebrew（已簽章並通過 Apple 公證）

```bash
brew tap fantasywind/heavylock https://github.com/fantasywind/heavylock
brew install --cask heavylock
```

這會安裝 HeavyLock.app，並把 `heavy` 連結到 Homebrew 的 `bin`。打開 HeavyLock 一次，在設定引導視窗裡選擇 Claude Code 整合等級，並開啟「登入時開啟」。App 會透過 Sparkle 自動更新，也可以用 `brew upgrade` 更新。

### 直接下載

從 [Releases](https://github.com/fantasywind/heavylock/releases) 下載 `HeavyLock-<版本>.zip`，把 HeavyLock.app 拖進「應用程式」，再到「設定 → 命令列 → 安裝」把 `heavy` 連結到 `~/.local/bin`。只需要指令的話，下載 `heavy-<版本>.tar.gz` 即可。

### 從原始碼安裝

```bash
git clone https://github.com/fantasywind/heavylock && cd heavylock
./install.sh                      # 安裝 heavy 與 HeavyLock.app（需要 Xcode Command Line Tools）
./install.sh --cli-only           # 只安裝 heavy
./install.sh --mode nudge --plugin --claude-md   # 一次設定好整合方式
```

`install.sh` 會把 `heavy` 放在 `~/.local/bin`、App 放在 `~/Applications`，重複執行即可升級。從原始碼建置的版本是 ad-hoc 簽章，更新方式是 `git pull && ./install.sh`。

### 移除

`./uninstall.sh` 會移除以下項目：
- App 與登入項目
- `heavy`
- 全機轉接（如果有裝）
- CLAUDE.md 區塊
- Claude Code plugin

設定檔和歷史紀錄會保留，加上 `--purge` 才一併刪除。用 Homebrew 安裝的，執行 `brew uninstall --cask heavylock`，加上 `--zap` 會連設定檔和歷史紀錄一起刪除。

## Claude Code 整合

同時跑重指令的主要來源是 agent，最常忘記包 `heavy` 的也是 agent。HeavyLock 提供五個等級讓你自己選，預設是 **L1 指引**。

| 等級 | `AGENT_MODE` | 做法 | 沒包的重指令 | 權限 | 每次指令的成本 |
|---|---|---|---|---|---|
| **L0 關閉** | `off` | 什麼都不做，需要時自己用 `heavy` | 不處理 | 不變 | 無 |
| **L1 指引** | `guide` | 提供指引：plugin 的 skill，以及／或 `~/.claude/CLAUDE.md` 裡一段有起訖標記的區塊 | 通常會包，偶爾會忘 | 不變 | 無（hook 不動作） |
| **L2 事後提醒** | `nudge` | 沒包的重指令執行完後，提醒 Claude 下一次要包 | 會在閘門外跑一次，之後修正 | 不變 | 約 15 ms 的 hook，只有疑似重指令才觸發 |
| **L3 自動包裝** | `wrap` | 執行前自動把指令改寫成 `heavy …` | 一定經過閘門 | 見下方說明 | 約 15 ms 的 hook |
| **L4 強制** | `enforce` | 拒絕執行，並在理由裡附上應該改跑的完整指令 | 一定經過閘門 | 不變 | 約 15 ms 的 hook，加一次 agent 來回 |
| 全機轉接 | （`heavy shim`） | `pnpm`、`jest`、`tsc` 等指令先經過轉接檔，重指令改走閘門 | 一定經過閘門，所有呼叫者都適用 | 不變 | 每次多一層轉接 |

怎麼選：

- **L1** 適合大部分人：完全沒有成本，但 agent 偶爾會忘記包。
- **L2** 是最溫和的自動修正：不會擋任何指令，也不會改變 Claude 能執行什麼；代價是那個重指令會先在閘門外跑一次。
- **L3** 適合用 `--dangerously-skip-permissions`（bypass permissions）跑 session 的人，最無感。Claude Code 只允許 hook 在「同時核准」的情況下改寫指令，而核准會跳過原本該出現的權限確認。所以 HeavyLock 只在本來就不會詢問權限的 session 裡改寫；其他 session 一律改用 L4 的做法，絕不替你多給任何權限。
- **L4** 保證重指令一定經過閘門，而且完全不影響權限；代價是多一次「被拒絕、再重跑」的來回。
- **全機轉接**：人、腳本和其他 agent（Codex、Cursor 等）都會被攔到，不只 Claude Code。影響範圍最大，誤判的可能也最大，開啟前請先看過分類規則。

### 設定方式

- **plugin**：內容包括：
  - `heavylock` skill：說明什麼要包、什麼不要包。
  - L2–L4 需要的 hook。
  - `/heavylock:mode`、`/heavylock:status`、`/heavylock:setup` 三個指令。

  在 Claude Code 裡安裝：

  ```
  /plugin marketplace add fantasywind/heavylock
  /plugin install heavylock@heavylock
  ```

  在 L0 和 L1 時 hook 會立即結束，所以試用不同等級時可以一直裝著 plugin。
- **CLAUDE.md 區塊**：寫在 `~/.claude/CLAUDE.md` 裡的一小段，有起訖標記，每個 session 都會載入，是 L1 最可靠的做法。可以在設定視窗加入或移除，也可以用 `install.sh --claude-md` 加入，`uninstall.sh` 會移除。
- **切換等級**：以下任一方式都可以，下一個指令就生效，不需要重新啟動：
  - `heavy mode nudge`
  - `/heavylock:mode nudge`
  - 設定視窗
- **其他 agent**：把 [`share/claude-md-block.md`](share/claude-md-block.md) 的內容加進它們的指示檔（例如 `AGENTS.md`），或改用全機轉接。

<p align="center"><img src="docs/images/settings.zh-Hant.png" width="520" alt="設定"></p>

### 什麼算重指令

hook 和全機轉接都依整行指令判斷：
- **算重指令**：test、build、typecheck／`tsc`、lint、e2e、vitest、jest、playwright、cypress、pytest、`cargo build/test`、`go build/test`、`xcodebuild`、gradle、mvn、make、bazel，以及 `npm/pnpm/yarn/bun install`。
- **一律不算**：dev server、watcher、`storybook`、已經加上 `heavy` 的指令，以及 Claude 在背景啟動的指令。

用 `heavy classify "<指令>"` 可以查看某個指令會被怎麼判斷。規則可以在 `~/.config/heavylock/rules` 擴充：

```
include (^|[[:space:]])python3[[:space:]]+-m[[:space:]]+pytest
exclude pnpm[[:space:]]+test:smoke
```

（以上是延伸正規表示式，比對整行指令；`exclude` 優先於 `include`。）

### 全機轉接

```bash
heavy shim install                    # npm npx pnpm yarn bun jest vitest tsc eslint playwright make cargo go gradle mvn xcodebuild
heavy shim install pnpm vitest        # 也可以只選部分工具
export PATH="$HOME/.local/share/heavylock/shims:$PATH"   # 加進 ~/.zshrc，放在其他 PATH 設定之前
heavy shim uninstall
```

一般指令（例如 `pnpm dev`）會直接執行原本的工具；重指令（例如 `pnpm test`）則經過閘門。

## 設定

`~/.config/heavylock/config` 每行一個 `KEY=VALUE`，環境變數 `HEAVY_<KEY>` 會蓋過檔案裡的值。用 `heavy config` 可以看到實際生效的設定。

| Key | 預設 | 說明 |
|---|---|---|
| `MAX` | 核心數的一半，2–8 | 最多同時執行幾個 |
| `MIN` | 1 | 即使負載高也一定放行的數量 |
| `RESERVE_CORES` | 核心數的 20% | 保留給其他程式的核心數 |
| `MIN_FREE_PCT` | 25 | 可用記憶體下限（%） |
| `WARM_SECS` / `WARM_CORES` | 10 / 2 | 新工作的暖機預留 |
| `POLL` | 1 | 等待時每隔幾秒檢查一次 |
| `AGENT_MODE` | guide | Claude Code 整合等級 |
| `HOME` | `~/.local/state/heavylock` | 狀態目錄（佇列、執行中、紀錄、歷史） |
| `RULES` | `~/.config/heavylock/rules` | 額外的分類規則 |
| `SHIM_DIR` | `~/.local/share/heavylock/shims` | `heavy shim` 放轉接檔的位置 |

其他指令：`heavy status [--json]`、`heavy classify "<指令>"`、`heavy version`。

## 選單列 App

- **圖示**：每一格代表一個可同時執行的名額。
  - 實心：執行中。
  - 空心：排隊中。
  - 圓點：空著，現在有新工作會立刻放行。
  - 短橫線：空著，但 CPU 或記憶體不足，暫時不放行。

  有工作等超過 1 分鐘時圖示變橘色，超過 10 分鐘變紅色。
- **面板**：
  - 狀態列：說明現在為什麼要等。
  - 整機的 30 分鐘曲線和最近 1 小時的統計。
  - 所有執行中和排隊中的工作。
  - 各專案的 24 小時用量：CPU 核時、次數、平均等待，以及「漏包」，也就是 agent 沒經過閘門就跑的重指令次數，由 L2／L4 的 hook 記錄。

  面板開著時，畫面不會自己跳動：每一列都留在原位，只有數字會更新。
- **詳細面板**：滑到某個工作上，可以看到它從開始到現在的 CPU 與記憶體曲線。
- **資源成本**：每秒透過系統 API 取樣一次，不會另外啟動 `ps`，約占一顆核心的 1.5%，換算 16 核的機器約 0.1%。
- **歷史紀錄**：存在 SQLite，各工作的取樣保留 3 天，整機取樣 7 天，工作與事件 90 天。

## 隱私

所有資料都留在你的 Mac 上。紀錄和歷史裡包含工作目錄與指令內容，不做任何遙測。只有兩種情況會連網：Sparkle 檢查更新（僅正式版，可在設定裡關閉），以及你選擇安裝 plugin 時執行的 `claude plugin` 指令。

## 開發

```bash
tests/run.sh                        # 閘門、分類、hook、全機轉接的測試（純 bash，無相依）
scripts/build-app.sh                # 產生 dist/HeavyLock.app（ad-hoc 簽章）
dist/HeavyLock.app/Contents/MacOS/HeavyLock --snapshot /tmp/shots --demo   # 把面板畫成 PNG
```

- **目錄結構**：
  - `bin/heavy`：閘門、hook 和全機轉接。
  - `app/`：SwiftPM 專案，使用 AppKit、SwiftUI 和 Sparkle。
  - `plugin/`：Claude Code plugin；`.claude-plugin/marketplace.json` 讓這個 repo 本身就是它的 marketplace。
  - `share/claude-md-block.md`：CLAUDE.md 區塊的內容。
  - `Casks/`：Homebrew cask。
- **發佈**：推送一個與 `bin/heavy` 中 `HEAVY_VERSION` 相同的 `vX.Y.Z` tag，就會自動：
  - 建置 universal 版本的 App，用 Developer ID 簽章、送 Apple 公證並 staple。
  - 發佈 zip、CLI 壓縮檔、Sparkle appcast 和 checksum。
  - 更新 cask 的版本。

  需要的 secrets 列在 [`.github/workflows/release.yml`](.github/workflows/release.yml) 開頭。

## 授權

MIT，見 [LICENSE](LICENSE)。
