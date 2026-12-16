#!/usr/bin/env bash
#
# skills/herdr-agent-team/scripts/shutdown-worker.sh
#
# 用法：
#   shutdown-worker.sh --to <worker> --reason <done|abandon|superseded> \
#     [--evidence <外部可查證的事實> |
#      [--verify-issue <issue URL>]
#      [--verify-pr <PR URL> [--verify-pr-base <分支>]]] \
#     [--handoff-file <路徑>]
#
#   `--verify-*` 只能搭配 `--reason done`，與 `--evidence` 互斥；`done`
#   時 `--evidence` 與 `--verify-issue`／`--verify-pr` 至少要有其一。每
#   個旗標只能給一次、值不得為空；`--verify-pr-base` 只能搭配
#   `--verify-pr`。URL 只收完整形式：
#   `https://github.com/<owner>/<repo>/issues/<數字>`（issue）、
#   `https://github.com/<owner>/<repo>/pull/<數字>`（PR）。
#   以上任一違反都以 2 結束。
#
# 職責（規格 §11、§12 的 `shutdown` 動作）：關閉一個 worker——不可逆，
# 不支援 resume。
#
# ---- 為什麼證據是必填的，不是選填的品質建議 ----
# 這個設計刻意放棄 resume：關掉一個 worker 就是丟掉它整個 session，回
# 不去。全部重量因此壓在關閉前這一次確認上，而上層看不到 worker 實際
# 做了什麼，「完成」不能靠自我宣告，證據必須是外部查得到的事實
#（`--reason done` 帶 `--evidence`，或由 `--verify-*` 產生）。放棄或被
# 取代的情形則反過來：交接檔（`--handoff-file`）往往比完成證明更有價
# 值——工作隔離區裡已經做好的部分，接手的人拿得到，那些東西本來會隨
# session 一起消失。兩者都缺席以 2 結束（呼叫端用錯，不是守衛不通
# 過），因為這是純粹的參數完整性問題，不需要碰 registry 就能判斷。證
# 據也可由本腳本用 gh 查證後產生（見下一節）。
#
# ---- done 的外部權威核對閘門：`--verify-*` ----
# 背景：orchestrator 原本每收到一則 done 就派一個 subagent 查 PR／issue
# 的狀態，成本很高；查詢欄位固定、輸出量有上限，改由本腳本在關閉前自己
# 用 gh 查，查不到已完成就拒絕關閉。
#   - issue 的 state 必須是 `CLOSED`；PR 的 state 必須是 `MERGED`，給了
#     `--verify-pr-base` 時 PR 的 `baseRefName` 還必須等於它。理由：完成
#     判準是「PR 已合併進主線」，只驗 MERGED 會放行合併到別的分支的
#     PR。兩個 URL 同時給時兩者都要通過。
#   - 旗標「出現過」就算給過（空字串也算）：否則 `--verify-issue ""
#     --verify-issue <URL>` 或 `--evidence "" --verify-issue <URL>` 會繞
#     過「只能給一次」與互斥；被後者蓋掉的 URL 沒被查證，呼叫端卻以為
#     兩個都核對過了。
#   - 種類由本腳本依 URL 格式判斷，不交給 gh：實測 `gh issue view <PR
#     URL>` 結束碼 0 並回傳那個 PR 的狀態，gh 不會因種類放錯而失敗。
#   - 核對在參數檢查與 `hat_assert_agent_name` 之後、取得檔案鎖之前：
#     網路查詢可能很慢，不能佔住 watchdog.sh 也要用的那把鎖。代價是查證
#     與關閉之間隔著一段時間，issue 被重開／PR 被還原不是這道閘門能擋
#     的，它要擋的是「根本還沒完成就關」。
#   - 狀態或 base 不符以 4 結束（呼叫端沒用錯，是現況不允許關閉），訊
#     息印出查到的實際值。
#   - gh 失敗以 1 結束，不屬 5（registry 缺漏或 team home 找不到）也不
#     屬 6（herdr 拒絕），是本腳本自己產生的失敗：gh 結束碼非 0（訊息附
#     gh 的 stderr 原文）、輸出無法解析或結構不符、缺欄位都算。結束 4
#     與 1 都發生在 `tab close` 之前，不關 tab、不動 registry。
#   - 全部通過時，本腳本產生證據字串，當作 `--evidence` 的值走原本的歸
#     檔流程（寫進 `handoff/<name>.json` 的 `.evidence`）：
#       只給 issue：`issue=<url> state=CLOSED`
#       只給 PR：`pr=<url> state=MERGED base=<baseRefName>
#                 sha=<mergeCommit.oid> at=<mergedAt>`
#       兩者都給：以一個空白串接，issue 在前。
#     並在 stdout 多印一行 `verified <證據字串>`，固定印在最後那行
#     `to=... closed` 之前（關閉與歸檔都完成後才印，守衛或 tab close
#     失敗時不會留下 verified 卻沒關閉的輸出）。
#
# ---- 交付點不等於終點：`delivered` 關卡不得走本腳本 ----
# 產物可以給人用了，不代表不會再有工作——review 回來要改就回到執行
# 中。生命週期是 `running → delivered →（可回到 running）→ closing →
# closed`，本腳本只負責最後一段（closing → closed），`delivered` 這個
# 中繼站必須先被別的動作（不在本任務範圍）撥回 `running` 才能走到這
# 裡。以 4 結束（守衛不通過），不是 2：呼叫端沒有用錯任何參數，是這個
# worker 現在的狀態不允許關閉。
#
# ---- 「有人正在等它就拒絕」：兩個條件都要是查得到的形式 ----
# 兩個條件都只看磁碟上已經有的紀錄，不用問任何人：
#   一、它自己有未回覆的 need-you——inbox/ 裡屬於它、token 是
#      need-you、且 processed_at 仍是 JSON null 的紀錄。掃過去比對
#      `.worker` 欄位，不解析檔名裡的 worker 名稱：worker 名稱本身可能
#      含連字號，從檔名 `<seq>-<worker>.json` 反推容易切錯。
#   二、別的 worker 的 `.grants` 清單還指向它。**`.grants` 欄位不存在
#      一律視為空陣列（`// []`），不得因缺欄位而失敗**——registry 是逐
#      步長出來的，這支腳本（Task 10）會在 grant 功能（Task 11）存在
#      之前就先完成，Task 11 之前建立的每一個 worker 記錄都沒有這個欄
#      位，若因此判定失敗，等於這支腳本在自己的功能上線前完全無法使
#      用。兩者任一成立以 4 結束。
#
# ---- 參與檔案鎖協定：整段關閉序列全程持有該 worker 記錄的檔案鎖
#      （修正迴圈第一輪裁決）----
# `watchdog.sh`（後續任務）會透過 `hat_json_set` 對同一個 `workers/
# <name>.json` 做讀-改-寫，而 `hat_json_set` 走的是「每個檔案一把鎖」
# 的序列化模型（鎖檔路徑 `<file>.lock`，見 common.sh 該函式檔頭）。本
# 腳本若不參與同一個協定，會出現這個具體的競態：`watchdog.sh` 已經讀出
# 舊內容、正要把新內容置換回去的空檔裡，若本腳本這段關閉序列（讀取記
# 錄、`tab close`、歸檔、移除記錄）整段插進來完成，`watchdog.sh` 隨後
# 那次遲到的置換會把一筆已經永久關閉的記錄原地復活——一個 session 已
# 經被丟掉的 worker 又出現在清單上，且看起來是正常在途的。這與本腳本
# 「不可逆、不支援 resume」的核心前提直接牴觸：一個能被復活的「不可
# 逆」動作等於沒有不可逆。
#
# 修法是從讀取記錄開始，一路持有 `${worker_file}.lock` 這把鎖到最後移
# 除記錄為止，寫法沿用 `hat_json_set` 自己的既有慣用手法（`exec
# {fd}>"$lock_file"; flock -x "$fd"`）、鎖檔路徑也用同一條，這樣兩邊搶
# 的才是同一把鎖，不是各自序列化、彼此不排隊（那等於沒鎖，跟
# `instruct.sh` 檔頭「`.pending_resend` 有兩個寫入端」一節點出的教訓同
# 一個成因）。移除記錄時（見下方成功路徑）連同它的鎖檔一併移除，不留
# 下指不到任何現存記錄的孤兒鎖檔。
#
# 這只解決「讀出舊內容之後才被插入」這一半；另一半（鎖內置換前重查目
# 標檔是否還存在，不存在就大聲失敗而不是照樣置換）由 `watchdog.sh` 那
# 個任務在 `hat_json_set` 自己那一側補上，兩道一起擋住同一個競態的兩
# 端，不在本腳本的職責範圍內。
#
# ---- 三道守衛全過才 `tab close`；close 失敗要留著記錄 ----
# 三道守衛依序是：入口的 workspace 邊界（見下方「入口守衛」一節）、
# 「有人正在等它」（上一節）、`delivered` 關卡（上上節）。全部通過之後
# 才呼叫 `herdr tab close`，而且這個呼叫刻意用裸陳述句（不接指令替
# 換）：`hat_herdr` 對失敗的映射（herdr 拒絕→6，語法錯誤→2 原樣保留）
# 會透過本檔開頭 `set -euo pipefail` 的 errexit 直接終止整支腳本，此時
# 一行 registry 寫入都還沒發生——`workers/<name>.json` 完全沒被動到，
# 下一次呼叫還找得到同一個 tab_id。這不是巧合，是刻意的順序：所有會改
# 變 registry 的動作（歸檔）都排在 `tab close` 之後，讓「關閉失敗」與
# 「記錄消失」在結構上不可能同時發生，不需要額外的復原程式碼。這段期
# 間鎖全程持有著，`errexit` 觸發的行程結束會自動關閉鎖用的檔案描述
# 符、釋放鎖，不需要額外的 trap 或明確的解鎖呼叫。
#
# `tab close` 成功之後，把 `workers/<name>.json` 的內容外加
# `reason`／`evidence`／`handoff_file`／`closed_at` 四個欄位一起寫進
# `handoff/<name>.json` 歸檔（這四個欄位是本次實作的判斷：`--evidence`
# 存在的唯一理由是留下可查證的關閉依據，若歸檔時把它丟掉，這個必填欄
# 位就只在呼叫的當下有意義、事後審查者手上什麼都拿不到，判斷與理由見
# 任務報告），再移除 `workers/<name>.json` 本體。這兩步之間有一個未涵
# 蓋的窗口（annotate 後的內容已經寫進 handoff/、但原始 workers/ 檔案還
# 沒刪除，若腳本這時被中止會同時存在兩份），窗口很窄且後果是重複而非
# 遺失，此腳本重跑一次會在 `tab close` 這一步被 herdr 拒絕（tab 已經
# 關過）而以 6 結束、不會再往下動任何檔案；記錄見任務報告。
#
# 若 `--handoff-file` 有給，同一時間把它的內容複製進
# `handoff/<name>.md`（`--reason abandon`／`superseded` 必填，`done`
# 選填但若給了照樣複製，不特別限制）——跟 `report.sh` 複製
# `--detail-file` 進 `details/` 是同一個理由：呼叫端給的路徑可能是暫存
# 檔，也可能事後被改掉或刪掉，registry 只留副本才能保證事後還查得到。
#
# ---- 入口守衛：名稱格式驗證早於組路徑，workspace 邊界早於任何 herdr
#      呼叫 ----
# `--to` 會被直接用來組 `workers/<--to>.json` 這條 registry 路徑；含斜
# 線或上層目錄記號的值可以組出跳脫 registry 根目錄的路徑，因此先過
# `hat_assert_agent_name`（不合格式以 2 結束），再讀出這個 worker 的
# `pane_id` 對它斷言屬於本 workspace（不屬於以 4 結束）——跟
# `press-approval.sh`／`instruct.sh` 對「既有 target」的既有手法一致，
# 且早於本腳本會呼叫的任何 herdr 子指令（`tab close`）。
#
# ---- 不加 --dry-run ----
# 本腳本執行的是整個 skill 裡最不可逆的動作，理當是最需要 dry-run 的
# 候選；但沒有加，理由跟 `press-approval.sh` 拒絕加 dry-run 是同一個：
# 三道守衛（workspace 邊界、有人在等就拒絕、delivered 關卡）已經是
# 比通用 dry-run 更貼題的安全機制——它們強迫呼叫端在呼叫當下就把「憑什
# 麼現在關」講清楚並通過查證，而不是先乾跑一次看看會不會被擋、再决定
# 要不要真的關。旗標以檔頭用法一節為準，不添加其他選項。
set -euo pipefail
IFS=$'\n\t'

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=/dev/null
source "$SCRIPT_DIR/lib/common.sh"

hat_require_herdr_env

# hat_json_string <text>
# 把任意文字安全地轉成一個 JSON 字串字面並印出來。用法與理由同
# report.sh／instruct.sh／set-goal.sh／launch-worker.sh 的同名局部函
# 式：各腳本各自獨立定義，不共用。
hat_json_string() {
  jq -Rn --arg v "$1" '$v'
}

# hat_need_you_pending <registry_root> <to>
# <to> 在 inbox/ 裡有沒有屬於自己、token 是 need-you、且 processed_at
# 仍是 JSON null 的紀錄（見檔頭「有人正在等它就拒絕」一節條件一）。找
# 到就印 "1"，否則印 "0"；印出值而非結束碼，因為呼叫端只需要一個布林
# 判斷，不需要額外的失敗語意。
hat_need_you_pending() {
  local registry_root="$1" to="$2" f token who processed

  while IFS= read -r -d '' f; do
    token="$(jq -r '.token // empty' "$f")"
    who="$(jq -r '.worker // empty' "$f")"
    processed="$(jq -r '.processed_at' "$f")"
    if [ "$token" = "need-you" ] && [ "$who" = "$to" ] && [ "$processed" = "null" ]; then
      printf '1\n'
      return 0
    fi
  done < <(find "$registry_root/inbox" -maxdepth 1 -type f -name '*.json' -print0 2>/dev/null)

  printf '0\n'
}

# hat_grant_points_to <registry_root> <to>
# 掃過 workers/ 底下每一筆記錄的 .grants 清單，是否有任何一筆指向
# <to>（見檔頭「有人正在等它就拒絕」一節條件二）。欄位不存在一律視為
# 空陣列（`// []`），不得因缺欄位而失敗。找到就印 "1"，否則印 "0"。
hat_grant_points_to() {
  local registry_root="$1" to="$2" f hit

  while IFS= read -r -d '' f; do
    hit="$(jq -r --arg t "$to" '(.grants // []) | any(. == $t)' "$f")"
    if [ "$hit" = "true" ]; then
      printf '1\n'
      return 0
    fi
  done < <(find "$registry_root/workers" -maxdepth 1 -type f -name '*.json' -print0 2>/dev/null)

  printf '0\n'
}

to="" reason="" evidence="" handoff_file=""
verify_issue="" verify_pr="" verify_pr_base=""
# 旗標「出現過」的記號（見檔頭閘門一節）：不能用值是否為空判斷。
have_evidence=0 have_verify_issue=0 have_verify_pr=0 have_verify_pr_base=0

while [ "$#" -gt 0 ]; do
  case "$1" in
    --to)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --to 缺值"
      to="$2"; shift 2 ;;
    --reason)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --reason 缺值"
      reason="$2"; shift 2 ;;
    --evidence)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --evidence 缺值"
      have_evidence=1
      evidence="$2"; shift 2 ;;
    --verify-issue)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --verify-issue 缺值"
      [ "$have_verify_issue" -eq 0 ] || hat_die 2 "shutdown-worker.sh: --verify-issue 只能給一次"
      [ -n "$2" ] || hat_die 2 "shutdown-worker.sh: --verify-issue 的值不得為空"
      have_verify_issue=1
      verify_issue="$2"; shift 2 ;;
    --verify-pr)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --verify-pr 缺值"
      [ "$have_verify_pr" -eq 0 ] || hat_die 2 "shutdown-worker.sh: --verify-pr 只能給一次"
      [ -n "$2" ] || hat_die 2 "shutdown-worker.sh: --verify-pr 的值不得為空"
      have_verify_pr=1
      verify_pr="$2"; shift 2 ;;
    --verify-pr-base)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --verify-pr-base 缺值"
      [ "$have_verify_pr_base" -eq 0 ] || hat_die 2 "shutdown-worker.sh: --verify-pr-base 只能給一次"
      [ -n "$2" ] || hat_die 2 "shutdown-worker.sh: --verify-pr-base 的值不得為空"
      have_verify_pr_base=1
      verify_pr_base="$2"; shift 2 ;;
    --handoff-file)
      [ "$#" -ge 2 ] || hat_die 2 "shutdown-worker.sh: --handoff-file 缺值"
      handoff_file="$2"; shift 2 ;;
    *)
      hat_die 2 "shutdown-worker.sh: 未知參數 '$1'" ;;
  esac
done

if [ -z "$to" ]; then
  hat_die 2 "shutdown-worker.sh: --to 為必填"
fi
if [ -z "$reason" ]; then
  hat_die 2 "shutdown-worker.sh: --reason 為必填"
fi

# ---- --reason 白名單 ----
case "$reason" in
  done | abandon | superseded) : ;;
  *)
    hat_die 2 "shutdown-worker.sh: 不支援的 --reason '$reason'：只接受 done、abandon、superseded 三個" ;;
esac

# ---- 必填證據／交接檔：純參數完整性檢查，不需要碰 registry（見檔頭
#      「為什麼證據是必填的」一節）----
have_any_verify=$((have_verify_issue + have_verify_pr + have_verify_pr_base))

if [ "$have_evidence" -eq 1 ] && [ "$have_any_verify" -gt 0 ]; then
  hat_die 2 "shutdown-worker.sh: --evidence 與 --verify-* 互斥：證據要嘛由呼叫端自己給，要嘛由本腳本查證後產生，不能兩者並用"
fi

if [ "$reason" != "done" ] && [ "$have_any_verify" -gt 0 ]; then
  hat_die 2 "shutdown-worker.sh: --verify-* 只能搭配 --reason done，--reason $reason 不適用"
fi

if [ "$have_verify_pr_base" -eq 1 ] && [ "$have_verify_pr" -eq 0 ]; then
  hat_die 2 "shutdown-worker.sh: --verify-pr-base 只能搭配 --verify-pr"
fi

if [ "$reason" = "done" ] && [ -z "$evidence" ] && [ "$have_verify_issue" -eq 0 ] && [ "$have_verify_pr" -eq 0 ]; then
  hat_die 2 "shutdown-worker.sh: --reason done 必須帶 --evidence（外部可查證的事實），或帶 --verify-issue／--verify-pr（由本腳本用 gh 查證），兩種都缺席拒絕：關閉前的這一次確認是唯一的把關點"
fi

# ---- --verify-* 只收完整 URL，種類由本腳本依格式判斷（見檔頭「done 的
#      外部權威核對閘門」一節）----
hat_url_owner_repo='[A-Za-z0-9._-]+/[A-Za-z0-9._-]+'
if [ "$have_verify_issue" -eq 1 ] && ! [[ "$verify_issue" =~ ^https://github\.com/${hat_url_owner_repo}/issues/[0-9]+$ ]]; then
  hat_die 2 "shutdown-worker.sh: --verify-issue 只收完整 issue URL（https://github.com/<owner>/<repo>/issues/<數字>），收到：$verify_issue"
fi
if [ "$have_verify_pr" -eq 1 ] && ! [[ "$verify_pr" =~ ^https://github\.com/${hat_url_owner_repo}/pull/[0-9]+$ ]]; then
  hat_die 2 "shutdown-worker.sh: --verify-pr 只收完整 PR URL（https://github.com/<owner>/<repo>/pull/<數字>），收到：$verify_pr"
fi

if { [ "$reason" = "abandon" ] || [ "$reason" = "superseded" ]; } && [ -z "$handoff_file" ]; then
  hat_die 2 "shutdown-worker.sh: --reason $reason 必須帶 --handoff-file（含殘留隔離區的處置），缺席拒絕：交接檔的價值往往比完成證明更高，讓接手的人拿得到已經做過的部分"
fi

if [ -n "$handoff_file" ] && [ ! -f "$handoff_file" ]; then
  hat_die 2 "shutdown-worker.sh: --handoff-file 指向的檔案不存在：$handoff_file"
fi

# ---- 名稱格式驗證早於組 registry 路徑（見檔頭「入口守衛」一節）----
hat_assert_agent_name "$to"

# ---- done 的外部權威核對：在取得檔案鎖之前（見檔頭「done 的外部權威
#      核對閘門」一節）----
# hat_gh_json <gh 子指令> <URL> <--json 欄位>
# 執行 `gh <子指令> view <URL> --json <欄位>`，成功時把 stdout（JSON）
# 印出來；gh 失敗以 1 結束並附 gh 的 stderr 原文。stderr 先寫進暫存
# 檔而不是併進 stdout，避免警告文字污染要被 jq 解析的 JSON。
hat_gh_json() {
  local sub="$1" url="$2" fields="$3" errfile out err rc=0
  errfile="$(mktemp)" || hat_die 1 "shutdown-worker.sh: 無法建立暫存檔，無法執行 gh 查證"
  out="$(gh "$sub" view "$url" --json "$fields" 2>"$errfile")" || rc=$?
  err="$(cat "$errfile")"
  rm -f "$errfile"
  if [ "$rc" -ne 0 ]; then
    hat_die 1 "shutdown-worker.sh: gh $sub view 失敗（結束碼 $rc），不關閉：$url
$err"
  fi
  printf '%s\n' "$out"
}

# hat_verify_field <json> <jq 路徑> <URL> <gh 子指令>
# 取出字串欄位；輸出無法解析或結構不符、或欄位缺失／不是非空字串，以 1
# 結束（gh 輸出不符預期也歸 gh 失敗）。
hat_verify_field() {
  local json="$1" path="$2" url="$3" sub="$4" value
  value="$(jq -r "$path | if type == \"string\" and length > 0 then . else empty end" <<< "$json" 2>/dev/null)" \
    || hat_die 1 "shutdown-worker.sh: gh $sub view 的輸出無法解析或結構不符，不關閉：$url"
  [ -n "$value" ] || hat_die 1 "shutdown-worker.sh: gh $sub view 的輸出缺少欄位 $path，不關閉：$url"
  printf '%s\n' "$value"
}

verified_evidence=""
if [ "$have_verify_issue" -eq 1 ]; then
  issue_json="$(hat_gh_json issue "$verify_issue" state)"
  issue_state="$(hat_verify_field "$issue_json" '.state' "$verify_issue" issue)"
  if [ "$issue_state" != "CLOSED" ]; then
    hat_die 4 "shutdown-worker.sh: issue 尚未完成，拒絕關閉：$verify_issue 的 state 是 $issue_state（需要 CLOSED）"
  fi
  verified_evidence="issue=$verify_issue state=$issue_state"
fi
if [ "$have_verify_pr" -eq 1 ]; then
  pr_json="$(hat_gh_json pr "$verify_pr" state,mergedAt,mergeCommit,baseRefName)"
  pr_state="$(hat_verify_field "$pr_json" '.state' "$verify_pr" pr)"
  if [ "$pr_state" != "MERGED" ]; then
    hat_die 4 "shutdown-worker.sh: PR 尚未合併，拒絕關閉：$verify_pr 的 state 是 $pr_state（需要 MERGED）"
  fi
  pr_base="$(hat_verify_field "$pr_json" '.baseRefName' "$verify_pr" pr)"
  if [ "$have_verify_pr_base" -eq 1 ] && [ "$pr_base" != "$verify_pr_base" ]; then
    hat_die 4 "shutdown-worker.sh: PR 沒有合併進指定的分支，拒絕關閉：$verify_pr 的 base 是 $pr_base（需要 $verify_pr_base）"
  fi
  pr_sha="$(hat_verify_field "$pr_json" '.mergeCommit.oid' "$verify_pr" pr)"
  pr_at="$(hat_verify_field "$pr_json" '.mergedAt' "$verify_pr" pr)"
  pr_evidence="pr=$verify_pr state=$pr_state base=$pr_base sha=$pr_sha at=$pr_at"
  verified_evidence="${verified_evidence:+$verified_evidence }$pr_evidence"
fi
# 查證通過：產生的證據字串當作 --evidence 的值，走原本的歸檔流程。
if [ -n "$verified_evidence" ]; then
  evidence="$verified_evidence"
fi

registry_root="$(hat_registry_root)"
worker_file="$registry_root/workers/$to.json"
lock_file="${worker_file}.lock"

# ---- 整段關閉序列參與 hat_json_set 既有的「每個檔案一把鎖」協定（見
#      檔頭「參與檔案鎖協定」一節）：從這裡讀取記錄開始，一路持有到最
#      後關閉 tab、歸檔、移除記錄為止，鎖檔路徑跟 hat_json_set 用的同
#      一條（`<file>.lock`），寫法也沿用同一個慣用手法（`exec
#      {fd}>"$lock_file"; flock -x "$fd"`），才會跟 watchdog.sh 未來對
#      同一個檔案的 hat_json_set 呼叫排隊，不是各自序列化、彼此不排隊
#      （那等於沒鎖）----
lock_fd=""
exec {lock_fd}>"$lock_file"
# ---- 線上故障修正：等鎖要有逾時上限，做法與 hat_json_set 一致 ----
# 見 lib/common.sh 的 hat_lock_timeout_seconds；同樣要接住它在指令替
# 換子殼裡的結束碼，否則驗證失敗只會讓 lock_timeout 變空字串，被
# flock 誤判成別的錯誤。
lock_timeout="$(hat_lock_timeout_seconds)" || exit "$?"
if ! flock -x -w "$lock_timeout" "$lock_fd"; then
  hat_die 5 "shutdown-worker.sh: 等鎖逾時（${lock_timeout}s）：$lock_file"
fi

# ---- 入口守衛：workspace 邊界，早於任何 herdr 呼叫 ----
pane_id="$(hat_json_get "$worker_file" '.pane_id')"
hat_assert_workspace "$pane_id"

# ---- 自我續租（線上故障修正新增）----
# 放在這裡而不是緊接 hat_require_herdr_env：本函式一定會呼叫
# `hat_herdr agent get`（必要時還會 rename），若放在上面所有純本地判
# 斷（參數解析、--to 名稱格式、必填證據、workspace 邊界）之前，會讓
# 「這幾類用錯或守衛擋下時完全不呼叫任何 herdr」這個既有保證失真。正
# 當性、絕對不可以被 watchdog.sh 呼叫的理由、失敗時的行為，全部見
# lib/common.sh hat_renew_orchestrator_name 的檔頭。
hat_renew_orchestrator_name

# ---- 守衛一：有人正在等它就拒絕（兩個條件，見檔頭同名一節）----
if [ "$(hat_need_you_pending "$registry_root" "$to")" = "1" ]; then
  hat_die 4 "shutdown-worker.sh: worker '$to' 自己還有未回覆的 need-you，有人正在等它決議，拒絕關閉"
fi

if [ "$(hat_grant_points_to "$registry_root" "$to")" = "1" ]; then
  hat_die 4 "shutdown-worker.sh: 還有其他 worker 的 .grants 清單指向 '$to'，有人正在等它，拒絕關閉"
fi

# ---- 守衛二：delivered 關卡不得走本腳本（見檔頭同名一節）----
stage="$(jq -r '.stage // empty' "$worker_file")"
if [ "$stage" = "delivered" ]; then
  hat_die 4 "shutdown-worker.sh: worker '$to' 目前處於 delivered 關卡——交付點不等於終點，review 回來要改就回到執行中，拒絕在這裡關閉"
fi

# ---- 三道守衛全過，關閉 tab；失敗直接透過 errexit 終止，此時
#      workers/$to.json 完全沒被動到（見檔頭「三道守衛全過才 tab
#      close」一節）----
tab_id="$(hat_json_get "$worker_file" '.tab_id')"
hat_herdr tab close "$tab_id" >/dev/null

# ---- close 成功後才做的兩件事：交接檔複製、記錄歸檔（見檔頭同名一
#      節）----
if [ -n "$handoff_file" ]; then
  if ! cp "$handoff_file" "$registry_root/handoff/$to.md"; then
    hat_die 5 "shutdown-worker.sh: tab 已關閉，但交接檔複製失敗：$handoff_file -> $registry_root/handoff/$to.md"
  fi
fi

closed_at="$(date -u +%Y-%m-%dT%H:%M:%SZ)"
evidence_json='null'
if [ -n "$evidence" ]; then
  evidence_json="$(hat_json_string "$evidence")"
fi
handoff_file_json='null'
if [ -n "$handoff_file" ]; then
  handoff_file_json="$(hat_json_string "$handoff_file")"
fi

tmp_handoff="$(mktemp "$registry_root/handoff/$to.json.XXXXXX")" || hat_die 5 "shutdown-worker.sh: tab 已關閉，但無法建立暫存檔，記錄未歸檔：$worker_file"
if ! jq --arg reason "$reason" --argjson evidence "$evidence_json" \
    --argjson handoff_file "$handoff_file_json" --arg closed_at "$closed_at" \
    '. + {reason: $reason, evidence: $evidence, handoff_file: $handoff_file, closed_at: $closed_at}' \
    "$worker_file" > "$tmp_handoff"; then
  rm -f "$tmp_handoff"
  hat_die 5 "shutdown-worker.sh: tab 已關閉，但記錄歸檔失敗（jq 轉換），workers/$to.json 保留原地：$worker_file"
fi
if ! mv "$tmp_handoff" "$registry_root/handoff/$to.json"; then
  rm -f "$tmp_handoff"
  hat_die 5 "shutdown-worker.sh: tab 已關閉，但記錄歸檔失敗（置換），workers/$to.json 保留原地：$worker_file"
fi

# ---- 移除記錄時連同它的鎖檔一併移除（見檔頭「參與檔案鎖協定」一
#      節）：這個 fd 已經持有的 flock 只綁在這個開啟的檔案描述上，跟檔
#      名本身脫鉤，unlink 掉 lock_file 不會讓目前這個行程失去它，也不
#      影響下面即將發生的行程結束——真正釋放要等到 fd 關閉或行程結
#      束；但 workers/ 目錄不會留下一個指不到任何現存記錄的孤兒鎖檔----
rm -f "$worker_file" "$lock_file"

if [ -n "$verified_evidence" ]; then
  printf 'verified %s\n' "$verified_evidence"
fi
printf 'to=%s reason=%s tab=%s closed\n' "$to" "$reason" "$tab_id"
exit 0
