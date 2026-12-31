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
<p align="center"><img src="docs/images/usage.zh-Hant.png" width="460" alt="將滑鼠移到近 24 小時用量的專案上，查看時間軸與常用指令"></p>

- **`heavy`**：閘門本身，是一支沒有任何相依的 bash 腳本，可以單獨使用。
- **HeavyLock.app**：選單列監控。顯示執行中和排隊中的工作、每個工作的 CPU 與記憶體曲線、各專案的用量，設定視窗也在這裡。
- **Claude Code 整合**：五個等級，從「告訴 Claude 有這個工具」到「拒絕沒經過閘門的重指令」，由你選擇，見[下方說明](#claude-code-整合)。另有不限於 Claude Code 的[全機轉接](#全機轉接)。

需要 macOS 13 以上，採 MIT 授權。

## 放行規則

`heavy` 先來先跑，每秒只檢查排在第一位的工作。以下條件全部成立時放行：

| 條件 | 預設 |
|---|---|
| 執行中的工作少於 `MAX` 個 | 核心數的一半，最多 8 |
| 忙碌核數＋暖機預留 ≤ 核心數 − `RESERVE_CORES` | 保留 20% 的核心 |
| 可用記憶體 ≥ `MIN_FREE_PCT`，且沒有記憶體壓力 | 25% |

- **暖機預留**：放行不到 `WARM_SECS`（10 秒）的工作，負載還沒有反映在 CPU 上，所以每個先當作占用 `WARM_CORES`（2 核）。有空間時，一批工作會一個接一個馬上放行，但不會在同一秒全部放行而把機器拖垮。
- **保底放行**：執行中的工作少於 `MIN`（1）個時，下一個一定放行。執行超過 `STUCK_SECS`（2 小時，不含電腦睡眠時間）的工作視為卡住，不再計入 `MIN`，避免卡死的工作佔住保底名額、讓整個佇列停擺；它仍計入 `MAX` 與 CPU。
- **卡住通知**：工作超過 `STUCK_SECS` 時只通知一次（macOS 通知，標題 HeavyLock，並在 `heavy.log` 寫一行 `stuck`），內容有 pid、指令、目錄、已執行時間與可直接執行的 `kill -TERM <pid>`。heavy 不會自行終止任何工作，要不要中斷由你決定。
- **巢狀呼叫**：`heavy` 裡面再呼叫 `heavy` 會直接執行，不重複排隊。
- **結束碼、訊號與 stdin**：都會原樣傳遞，所以 Ctrl-C 和 CI 的結束碼行為都跟平常一樣。

每次放行、結束和 hook 的判斷，都記錄在 `~/.local/state/heavylock/heavy.log`。

## 安裝

以下三種方式擇一，都會裝好 `heavy` 指令和選單列 App。

### Homebrew（建議；已簽章並通過 Apple 公證）

```bash
brew tap fantasywind/heavylock https://github.com/fantasywind/heavylock
brew trust fantasywind/heavylock     # 較新版的 Homebrew 要求先信任第三方 tap
brew install --cask heavylock
```

`heavy` 和 `heavyd` 會連結到 Homebrew 的 `bin`；`heavyd` 本體在 `HeavyLock.app/Contents/MacOS`。執行 `heavy daemon install` 可讓它以 launchd agent 常駐（`io.github.fantasywind.heavylock.heavyd`，socket 在 `~/.local/state/heavylock/heavyd.sock`）；常駐期間 App 只顯示它的狀態。App 透過 Sparkle 自動更新，也可以用 `brew upgrade`。

### 直接下載

從 [Releases](https://github.com/fantasywind/heavylock/releases) 下載 `HeavyLock-<版本>.zip`，把 HeavyLock.app 拖進「應用程式」，打開後到「設定 → 命令列 → 安裝」把 `heavy` 連結到 `~/.local/bin`。只要指令的話，下載 `heavy-<版本>.tar.gz`。

### 從原始碼

```bash
git clone https://github.com/fantasywind/heavylock && cd heavylock
./install.sh              # heavy 與 HeavyLock.app（需要 Xcode Command Line Tools）
./install.sh --cli-only   # 只裝 heavy
```

`heavy` 放在 `~/.local/bin`，App 放在 `~/Applications`。更新方式是 `git pull && ./install.sh`。

### 裝完之後

打開 HeavyLock，第一次會出現設定引導：選擇 Claude Code 整合等級（見[下一節](#claude-code-整合)），並開啟「登入時開啟」。沒在用 Claude Code 的話選 L0。

### 移除

- **Homebrew**：`brew uninstall --cask heavylock`，加 `--zap` 連設定檔與歷史紀錄一起刪除。
- **其他方式**：在 repo 裡執行 `./uninstall.sh`，會移除 App、登入項目、`heavy`、全機轉接、CLAUDE.md 區塊與 plugin。設定檔與歷史紀錄會保留，加 `--purge` 才刪除。

## Claude Code 整合

最常同時跑重指令、也最常忘記包 `heavy` 的是 agent。整合分成五個等級，預設是 L1。

### 1. 選等級

| 等級            | Claude 沒包 `heavy` 時                            | 代價                             |
|-----------------|---------------------------------------------------|----------------------------------|
| **L0 關閉**     | 不處理                                            | 無                               |
| **L1 指引**     | 事先告訴 Claude 要包；通常會照做，偶爾會忘        | 無                               |
| **L2 事後提醒** | 指令照常執行，跑完後提醒 Claude 下次要包          | 漏包的那次沒經過閘門             |
| **L3 自動包裝** | 執行前自動改寫成 `heavy …`                        | 只在 bypass permissions 下生效   |
| **L4 強制**     | 拒絕執行並附上正確寫法，Claude 會自己重跑         | 多一次來回                       |

- 不確定就用 **L1**。
- 想在漏包時被提醒、但不想擋任何指令：**L2**。
- 要保證每個重指令都排隊：用 **L4**；如果平常都用 `--dangerously-skip-permissions` 跑 session，改用 **L3** 更順。
- L2–L4 會在每個 Bash 指令前後多一次約 15 ms 的檢查，L0、L1 沒有。

> **為什麼 L3 只在 bypass permissions 下生效**：Claude Code 只允許 hook 在「同時核准這個指令」時改寫它，而核准會跳過原本的權限確認。HeavyLock 不替你多給權限，所以只在本來就不會詢問權限的 session 裡改寫；其他 session 改用 L4 的做法。

### 2. 依等級設定

| 等級  | CLAUDE.md 區塊 | Claude Code plugin |
|-------|----------------|--------------------|
| L0    | 不需要         | 不需要             |
| L1    | 需要           | 可選               |
| L2–L4 | 建議           | **必要**           |

- **CLAUDE.md 區塊**：寫進 `~/.claude/CLAUDE.md` 的一小段說明（有起訖標記，可完整移除），告訴 Claude 什麼要包、什麼不要包。每個 session 都會讀到。
- **plugin**：提供 L2–L4 需要的 hook，另外附同樣內容的 skill，以及 `/heavylock:mode`、`/heavylock:status`、`/heavylock:setup` 指令。L0、L1 時 hook 會直接結束，一直裝著也沒影響。

**方法 A：設定視窗**（任何安裝方式都適用）

1. 點選單列的 HeavyLock →「設定…」。
2. 選等級。下方會列出這個等級需要的元件，並標示「必要／建議／可選／不需要」。
3. 照標示按「加入」或「安裝」；缺少必要元件時按鈕會反白強調。最下面一行顯示是否已就緒。

<p align="center"><img src="docs/images/settings.zh-Hant.png" width="520" alt="設定"></p>

**方法 B：終端機**

```bash
heavy mode nudge     # 等級：off | guide | nudge | wrap | enforce

# plugin（L2–L4 必要），也可以在 Claude Code 裡輸入 /plugin 安裝
claude plugin marketplace add fantasywind/heavylock
claude plugin install heavylock@heavylock
```

CLAUDE.md 區塊在終端機只能用原始碼安裝的 `./install.sh --claude-md` 加入；其他安裝方式請用設定視窗。從原始碼安裝也可以一次設定完：`./install.sh --mode nudge --plugin --claude-md`。

之後換等級用 `heavy mode <等級>`、`/heavylock:mode <等級>` 或設定視窗都可以，下一個指令就生效，不用重開 session。

**其他 agent**（Codex、Cursor 等）：把 [`share/claude-md-block.md`](share/claude-md-block.md) 的內容貼進它們的指示檔（例如 `AGENTS.md`），或改用下面的全機轉接。

## 全機轉接

和上面的等級無關、可以同時使用的另一種做法：不靠 Claude Code，直接在 `PATH` 上攔截 `pnpm`、`jest`、`tsc` 等工具。人、腳本和任何 agent 都會被攔到。一般指令（`pnpm dev`）直接執行原本的工具，重指令（`pnpm test`）改走閘門。

```bash
heavy shim install                    # npm npx pnpm yarn bun jest vitest tsc eslint playwright make cargo go gradle mvn xcodebuild
heavy shim install pnpm vitest        # 也可以只選部分工具
export PATH="$HOME/.local/share/heavylock/shims:$PATH"   # 加進 ~/.zshrc，放在其他 PATH 設定之前
heavy shim uninstall
```

影響範圍最大，誤判的可能也最大，開啟前先用 `heavy classify` 確認常用指令的判斷結果。

## 什麼算重指令

hook 和全機轉接都依整行指令判斷：
- **算重指令**：test、build、typecheck／`tsc`、lint、e2e、vitest、jest、playwright、cypress、pytest、`cargo build/test`、`go build/test`、`xcodebuild`、gradle、mvn、make、bazel，以及 `npm/pnpm/yarn/bun install`。
- **一律不算**：dev server、watcher、`storybook`、已經加上 `heavy` 的指令，以及 Claude 在背景啟動的指令。

用 `heavy classify "<指令>"` 可以查看某個指令會被怎麼判斷。規則可以在 `~/.config/heavylock/rules` 擴充：

```
include (^|[[:space:]])python3[[:space:]]+-m[[:space:]]+pytest
exclude pnpm[[:space:]]+test:smoke
```

（以上是延伸正規表示式，比對整行指令；`exclude` 優先於 `include`。）

## 設定

`~/.config/heavylock/config` 每行一個 `KEY=VALUE`，環境變數 `HEAVY_<KEY>` 會蓋過檔案裡的值。用 `heavy config` 可以看到實際生效的設定。

排隊中的工作會在 `POLL` 秒內套用改過的設定（`MIN`、`MAX`、`RESERVE_CORES`、`MIN_FREE_PCT`、`WARM_SECS`、`WARM_CORES`、`POLL`、`STUCK_SECS`、`NOTIFY`）：

- 調高 `MAX` 後，佇列最前面的工作即可放行（其他放行條件照舊）。調低不會影響執行中的工作；排隊者等執行數低於新的 `MAX` 才放行。
- 設定檔不存在、是空的、讀不到或沒有任何 `KEY=VALUE` 行時，什麼都不改。值無法使用的設定（`MAX=0`、`MAX=abc`）沿用上一次可用的值；此時才啟動的工作用預設值。只刪掉某一行，該設定回到預設值。
- 各工作自己的 `HEAVY_<KEY>` 環境變數仍然優先。
- 佇列先到先服務，只有最前面的工作依它自己的設定決定能否放行。以 heavy 0.7.0 以前版本排隊中的工作沿用啟動時的值：調低 `MAX` 後，它仍可能放行到舊上限；調高後，它會讓整個佇列等到舊上限有空位。用 `heavy cancel <pid>` 取消後重新執行指令即套用新設定。

| Key | 預設 | 說明 |
|---|---|---|
| `MAX` | 核心數的一半，2–8 | 最多同時執行幾個 |
| `MIN` | 1 | 即使負載高也一定放行的數量 |
| `RESERVE_CORES` | 核心數的 20% | 保留給其他程式的核心數 |
| `MIN_FREE_PCT` | 25 | 可用記憶體下限（%） |
| `WARM_SECS` / `WARM_CORES` | 10 / 2 | 新工作的暖機預留 |
| `POLL` | 1 | 等待時每隔幾秒檢查一次 |
| `STUCK_SECS` | 7200 | 執行超過此秒數的工作會通知一次並不再計入 `MIN`；0 表示關閉 |
| `AGENT_MODE` | guide | Claude Code 整合等級 |
| `HOME` | `~/.local/state/heavylock` | 狀態目錄（佇列、執行中、紀錄、歷史） |
| `RULES` | `~/.config/heavylock/rules` | 額外的分類規則 |
| `SHIM_DIR` | `~/.local/share/heavylock/shims` | `heavy shim` 放轉接檔的位置 |

`heavy status` 列出執行中與排隊中的工作；有工作在排隊時會多一行等待原因，例如 `waiting: memory pressure (level 2), swap 8.5/9.2 GB`。加上 `--json` 時，`blocked_by` 以固定代號列出原因：`max-jobs`、`cpu`、`low-memory`、`memory-pressure`（沒有被擋住時為空陣列）。執行超過 `STUCK_SECS` 的工作會標示 `stuck: over 2h00m, not counted towards MIN; stop it with: kill -TERM <pid>`；加上 `--json` 時每個執行中的工作有 `"stuck":true|false`，最上層有 `stuck_secs`。

`heavy status --json` 還會回報每個執行中工作的 `cwd`、`cpu`（百分比）與 `rss`（KB，整棵程序樹）。其他給程式讀與控制用的指令：

- `heavy usage --json [--pid <pid>]`：每個執行中工作（或指定 pid）的 `cpu` 與 `rss`。
- `heavy events --json [--limit <n>]`：最後 n 筆紀錄（預設 100），輸出成 JSON 陣列。
- `heavy stats --json --range now|1h|24h|7d|30d`、`heavy history --json [options]`、`heavy show --json <key>`：跑了什麼、為誰跑、等了多久、用了多少資源。需要 `heavyd` 0.4.0 以上，錯誤也以 JSON 回應；每種回應的範例在 `app/Tests/Fixtures/cli/`。`--bucket <秒>` 讓單一範圍的序列與 lanes 使用較窄的格寬：`1h` 為 `5`、`24h` 為 `60`、`7d` 為 `600`；其他值一律不接受，不帶此參數時回應與原本相同。取樣間隔約 5 秒，因此 5 秒格在取樣進行中也可能出現 `null`。要執行本身就叫 `stats`、`history`、`show` 的程式，請寫 `heavy -- stats`。`30d` 以每小時一格回應；除負載、記憶體與排隊外，序列另含 `swap_used`、`disk_free`（位元組）與 `thermal_max`（0–3）；`heavyd` 取樣期間，`machine.cores_busy` 列出各核心的忙碌比例與效能分級。
  - `history` 的篩選：`--from`／`--to`（與時段重疊的工作）、`--started-from`／`--started-to`（在時段內開始的工作，不含結束點）、`--search`、`--project`、`--session`、`--result ok|failed|interrupted|stopped|unknown|running`、`--min-run <秒>` 與 `--min-wait <秒>`，以及 `--kind`（見「工作分類」，可用逗號指定多個）。
  - `heavy history --json --summary --range 24h|7d|30d` 只回統計、不列清單：`buckets` 依結果記每小時（`24h`）或每日的工作數，另有 `totals`、等待時間中位數、核心小時與該範圍內的專案。上面的篩選同樣適用；工作算在開始的那一格。
- `heavy config --json`、`heavy config set <KEY> <value>`：讀寫上面的設定。JSON 的 `env_overrides` 列出值來自呼叫端 `HEAVY_<KEY>` 環境變數的 key。
- `heavy bump <pid>`：把排隊中的工作移到佇列最前面。`heavy cancel <pid>`：移除排隊中的工作並結束等待它的 `heavy`。

其他指令：`heavy status [--json]`、`heavy classify "<指令>"`、`heavy version`。

### 工作分類

每個工作物件都有 `kind`：`test`、`e2e`、`typecheck`、`lint`、`build`、`install`、`script` 或 `other`。依下列順序決定：

1. 規則檔（`~/.config/heavylock/rules`）的 `kind` 行；
2. 指令本身寫明的（`pnpm test`、`cargo clippy`、`node_modules/.bin/tsc`）；
3. 指令看不出來的腳本等：取樣時在該工作底下看到的程式，依 CPU 時間決定（啟動 `jest` 的腳本算測試）。只記分類，不記那些程式的參數；
4. 依檔名推測（`run-tests.sh`）；
5. `script` 或 `other`。

```
kind e2e (^|[[:space:]/])smoke\.sh
kind lint ^check-style
```

舊版記錄的工作在讀取時用指令文字分類，不改寫歷史。

`heavy stats` 指定範圍時另外回傳：

- `kinds` 與 `projects_kinds`：各分類的件數、執行秒數、core-hours 與失敗數，整體與依專案（最忙的 20 個，其餘併在 `name` 為 `null` 的一筆）。
- `lanes` 與 `lanes_other` 的 `segments`：依時間排序、彼此不重疊的工作時段，各有占 CPU 最多的 `kind`、件數 `jobs`、失敗數 `failed`、組成 `kinds`，以及最多兩個工作 `keys`。同時執行的工作併在同一段。每格長度是 `segment_seconds`（`1h` 30 秒、`24h` 10 分鐘、`7d` 1 小時、`30d` 4 小時），不受 `--bucket` 影響。
- `segment_jobs`：上述 `keys` 所指工作的停留卡片資料。

### 停止、暫停提醒與重啟

`<key>` 是 `heavy status --json` 裡工作的 `key`（`<pid>-<啟動秒數>`，排隊中的是 `queue-<pid>-<秒數>`）。只能處理自己帳號的工作。

- `heavy stop <key> [--force] [--json]`：對工作送 SIGTERM，最多等 10 秒。加 `--force` 才會對剩下的程序送 SIGKILL，否則一律不強制結束。被停止的工作只要還有任何程序活著，它的 `heavy` 就留著，工作繼續佔名額，`--force` 仍找得到。送出訊號前會確認該 pid 仍是 `heavy` 程序、且不比工作晚啟動，pid 被重用時不會誤停。`heavy` 是程序群組的首領時（在 shell 直接輸入指令），整個群組都會收到訊號；否則只送給 `heavy` 與它底下的所有程序，呼叫它的腳本或代理不受影響。呼叫端拿到非零離開碼（143；若 `heavy` 本身也被強制結束則是 137），工作在 `heavy history`（`--result stopped`）與 `heavy show` 顯示為 `stopped`。排隊中的工作會直接取消，等同 `heavy cancel`。
- `heavy snooze <key> [--for 1h] [--json]`：這個執行中的工作在期限內（`s`、`m`、`h`、`d`，預設 `1h`，最長 `30d`）或結束前不再發卡住通知；期滿仍卡住會再通知一次。`heavy status --json` 的每個執行中工作有 `snoozedUntil`（epoch 秒或 `null`）；`stuck` 與閘門的計算不變。
- `heavy daemon restart [--json]`：重啟已安裝的 `heavyd`，不改寫 LaunchAgent，也不影響執行中的工作。

加 `--json` 時，成功為下列之一：

```json
{"schema":1,"key":"4101-1797999000","result":"stopped","pid":4101,"queued":false,"forced":false}
{"schema":1,"key":"4101-1797999000","result":"snoozed","pid":4101,"snoozedUntil":1798002600}
{"schema":1,"result":"restarted","label":"io.github.fantasywind.heavylock.heavyd"}
```

失敗時帶 `result` 與固定的錯誤碼：

```json
{"schema":1,"key":"4101-1797999000","result":"still-running","pid":4101,"queued":false,"forced":false,"remaining":[4101,4102],"error":{"code":"STILL_RUNNING","message":"…"}}
```

| 錯誤碼 | `result` | 離開碼 | 意義 |
|---|---|---|---|
| `NOT_FOUND` | `not-found` | 1 | 沒有這個 key 的執行中或排隊中工作 |
| `NOT_A_HEAVY_JOB` | `not-a-heavy-job` | 1 | 該 pid 不是（或已不是）這個 `heavy` 工作；沒有送出任何訊號 |
| `STILL_RUNNING` | `still-running` | 1 | `remaining` 列出的程序沒有結束 |
| `NOT_RUNNING` | `not-running` | 1 | 對排隊中的工作做 `snooze` |
| `USAGE` | `usage` | 2 | `stop` 或 `snooze` 的參數錯誤 |
| `TEST_GUARD` | `refused`／`failed` | 2 | 設了 `HEAVY_TEST` 卻會用到真實的狀態目錄或 `launchctl` |
| `DAEMON_NOT_INSTALLED` | `failed` | 1 | 未安裝 LaunchAgent 就做 `daemon restart` |
| `DAEMON_RESTART_FAILED` | `failed` | 1 | `launchctl bootstrap` 持續失敗 |
| `LAUNCHCTL_UNAVAILABLE` | `failed` | 2 | `HEAVY_LAUNCHCTL` 不是可執行檔 |

## 選單列 App

- **圖示**：每一格代表一個可同時執行的名額。
  - 實心：執行中。
  - 空心：排隊中。
  - 圓點：空著，現在有新工作會立刻放行。
  - 短橫線：空著，但 CPU 或記憶體不足，暫時不放行。

  有工作等超過 1 分鐘時圖示變橘色，超過 10 分鐘變紅色。
- **面板**：
  - 狀態列：說明現在為什麼要等（原因是記憶體時，會一併標出用量最大的程序，例如 `記憶體壓力偏高 · fseventsd 11.6 GB`）。
  - 整機的 30 分鐘曲線和最近 1 小時的統計。
  - 所有執行中和排隊中的工作。
  - 各專案的 24 小時用量：CPU 核時、次數、平均等待，以及「漏包」，也就是 agent 沒經過閘門就跑的重指令次數，由 L2／L4 的 hook 記錄。滑鼠移到專案上會顯示 24 小時時間軸：工作段（等待、失敗）疊在此專案每 15 分鐘平均核數的淡色柱狀圖上；下方列出最常用的指令。

  面板開著時，畫面不會自己跳動：每一列都留在原位，只有數字會更新。
- **詳細面板**：滑到某個工作上，可以看到它從開始到現在的 CPU 與記憶體曲線。
- **資源成本**：每秒透過系統 API 取樣一次，不會另外啟動 `ps`，約占一顆核心的 1.5%，換算 16 核的機器約 0.1%。
- **歷史紀錄**：存在 SQLite，各工作與整機的取樣保留 7 天，工作與事件 90 天。

## 隱私

所有資料都留在你的 Mac 上。紀錄和歷史裡包含工作目錄與指令內容；由 Claude Code 啟動的工作還包含 session 的 id 與名稱。工作紀錄與事件保留 90 天、取樣保留 7 天，狀態目錄的權限是 700（屬於你而權限較寬時會收緊），紀錄檔與資料庫只有你的帳號讀得到。不做任何遙測，也不上傳任何東西。

指令在寫入前會把疑似機密換成 `•••`，顯示時再處理一次；實際執行的指令完全不會被改動。辨識得到的範圍：

- **依名稱**：名稱表明是 token、密碼、secret、key、cookie 或授權資訊的選項（`--token`、`--api-key`、`--signing-key`、`--pass`、`-password`、`-storepass`）、變數（`TOKEN=`、`KEY=`、`PASS=`）、標頭（`Authorization:`、`Cookie:`、`X-Auth-Key:`、`apikey:`）、`password: …`、URL 參數與 JSON 字串欄位。`PWD=/路徑`、`--pwd ./路徑` 保留原樣；`--cache-key`、`--sort-key`、`--public-key`、`--two-pass` 這類選項與 JSON 欄位也保留原樣，但變數沒有這類例外。
- **依工具**：`curl -u`／`--user`／`--proxy-user`／`-b name=value`、`mysql -p…`、`sshpass -p`、`redis-cli -a`、`-passin pass:…`、`aws configure set` 與 `npm config set` 設定機密時、`vault login`（因為旗標的值看起來跟位置參數一樣，之後的位置參數全部遮掉）。
- **依格式**：URL 裡的帳號密碼、Slack webhook 網址、私鑰區塊，以及開頭是 `ghp_`、`github_pat_`、`sk-`、`sk_live_`、`sk_test_`、`whsec_`、`xox…-`、`AKIA`、`AIza`、`ya29.`、`SG.`、`npm_`、`glpat-`、`dop_v1_`、`hf_`、`hvs.`、`hvb.`、`hvr.`、`eyJ` 的 token。

**遮蔽是盡力而為：常見格式會遮，不保證涵蓋所有寫法；不要把密碼直接寫在指令上。**沒有可辨識名稱、也不是已知格式的機密會照原樣留下，例如位置參數，或上面沒列到的工具的短選項。指令的引號資訊已經遺失時（舊版寫下的紀錄、hook 紀錄、`bash -c` 的腳本），含空白的值可能只遮到一部分，或遮得比值本身多；不是機密的內容也可能被遮掉。執行中程序的參數用 `ps` 仍然看得到；舊版寫下的內容在過期前仍以原文留在紀錄與資料庫裡。機密請用環境變數或檔案傳入，不要寫在指令列上。

只有兩種情況會連網：Sparkle 檢查更新（僅正式版，可在設定裡關閉），以及你選擇安裝 plugin 時執行的 `claude plugin` 指令。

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
