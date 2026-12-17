#!/usr/bin/env bash
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO="$(cd "$SCRIPT_DIR/.." && pwd)"
LIB="$REPO/skills/herdr-agent-team/scripts/lib/common.sh"
SCRIPTS="$REPO/skills/herdr-agent-team/scripts"
fail=0
# 跑過的斷言數，供檔尾的下限檢查用（見那裡的說明）。
assert_count=0
pass() { assert_count=$((assert_count + 1)); printf 'PASS %s\n' "$1"; }
bad()  { assert_count=$((assert_count + 1)); printf 'FAIL %s\n' "$1"; fail=1; }

T="$(mktemp -d)"
STUB_BIN="$T/bin"

# ---- 「回報 0 FAIL 但其實只跑了一部分」要自己看得出來 ----
# 這份套件裡的 hat_die／hat_assert_workspace 呼叫失敗時是真正的 exit，
# 會直接把套件行程帶走；被帶走時已經跑過的斷言全是 PASS，只看 FAIL 數
# 的判讀會把它當成全綠。兩道防線一起做：這個 EXIT trap
# 負責「沒走到結尾」（不論被什麼帶走），檔尾的斷言數下限檢查負責「走
# 到結尾但少跑了」。訊息刻意用 `FAIL ` 前綴印在 stdout：任何以 FAIL
# 行數判讀成敗的讀法（人或腳本）都會看到它。
HAT_SUITE_REACHED_END=0
# shellcheck disable=SC2329 # 由下面的 EXIT trap 呼叫，靜態檢查看不到那個呼叫點
_hat_suite_on_exit() {
  local rc=$?
  if [ "$HAT_SUITE_REACHED_END" -ne 1 ]; then
    printf 'FAIL 套件提早終止：只跑了 %s 條斷言就以結束碼 %s 離開，後面的斷言一條都沒跑（不要把「0 FAIL」讀成全綠）\n' \
      "$assert_count" "$rc"
  fi
  # 看門狗相關測試啟動的背景行程（多半是 session leader）：先試整個
  # process group，不是 group leader 的再退回單一 PID，不讓套件提早終止
  # 時留下孤兒行程。
  if [ -f "$T/bg-pgids" ]; then
    while IFS= read -r _bg; do
      [ -n "$_bg" ] || continue
      kill -TERM -- "-$_bg" 2>/dev/null || kill -TERM "$_bg" 2>/dev/null || true
    done < "$T/bg-pgids"
  fi
  rm -rf "$T"
}
trap '_hat_suite_on_exit' EXIT

mkdir -p "$STUB_BIN"

# ---- 樁遮蔽的結構性修法：這份套件全程不讓真實 herdr 出現在 PATH 上 ----
# herdr 是本檔最主要需要遮蔽的外部二進位（會啟動或附接終端介面、可能連
# 到真實 socket），「跑真的會有副作用」；另一個需要遮蔽的是 gh（只在
# shutdown-worker.sh 的核對閘門那一節用到，跑真的會對 GitHub 發網路請
# 求），那一節自己建樁並用 hat_assert_gh_stubbed 守衛，見該節說明。
# 其餘用到的工具（jq／mktemp／mkdir／rm／cat／chmod／grep／tr／
# dirname／sha256sum／basename／cut／ln／mv／flock／find／wc／sort／date／awk）都
# 是唯讀或副作用侷限在測試自己的暫存目錄內、零成本，已查證全部位於
# /usr/bin，跑真的完全安全（Task 2 新增 mv／flock／find／wc／sort 五
# 項，用於 hat_json_set 的加鎖讀改寫與 hat_worker_list／測試斷言本身，
# 已在本任務底下用受限 PATH（僅 /usr/bin:/bin，不含任何樁目錄）重新查
# 證過五者皆解析到 /usr/bin，不會落到別處；Task 4 新增 date 一項，用於
# set-goal.sh 替 goal_history 每筆紀錄蓋時間戳，同樣以受限 PATH 查證過
# 解析到 /usr/bin；Task 11 新增 awk 一項，用於 wait-peer.sh 從
# hat_whitelist_agents 的 TSV 輸出篩出目標 agent 那一行，同樣以受限
# PATH（`env -i PATH=/usr/bin:/bin`）查證過解析到 /usr/bin/awk；鎖 fd
# 不變量測試新增 realpath／seq／readlink 三項，同法查證過皆解析到
# /usr/bin；set-team-field.sh 的 zsh 呼叫回歸新增 zsh 一項，同法以
# `env -i PATH=/usr/bin:/bin` 查證過解析到 /usr/bin/zsh）。整份
# 套件的 PATH 一律是「樁目錄＋
# /usr/bin:/bin」，真實 herdr 所在的 ~/.local/bin 從頭到尾不在 PATH
# 上，忘了建樁的段落只會得到 command-not-found 而失敗，不會靜默地改打
# 真實 herdr session。
HAT_TEST_PATH="$STUB_BIN:/usr/bin:/bin"
export PATH="$HAT_TEST_PATH"

# ---- 守衛：確認 herdr 這個名字真的解析到樁 ----
# 用法：呼叫端建好 $STUB_BIN/herdr 之後，帶著本節名稱呼叫一次。
hat_assert_herdr_stubbed() {
  local stub_dir="$1" section="${2:-}" resolved
  [ -n "$section" ] || { bad "PATH guard: 沒有給本節名稱"; return; }
  resolved="$(command -v herdr || true)"
  [ "$resolved" = "$stub_dir/herdr" ] \
    || bad "PATH guard[$section]: herdr 解析到 '$resolved'，不是樁"
}

export HERDR_ENV=1 HERDR_WORKSPACE_ID=w3N
# shellcheck source=/dev/null
source "$LIB"

# ===== HAT_AUTO_PUSH_TEXT 前置檢查 =====
# 後面所有「有沒有送出推進訊息」的斷言都以固定字串比對這個常數。它若意外
# 變成空值（source 路徑錯、常數被改名或刪除），pattern 會退化成
# "agent prompt w3n-backend "，正向斷言可能被別的 prompt 蒙混而誤判通過，
# 所以先確認它非空且只有一行。
case "$HAT_AUTO_PUSH_TEXT" in
  "" | *$'\n'*) bad "HAT_AUTO_PUSH_TEXT 是空值或不只一行，後面的推進訊息斷言不可信" ;;
  *) pass "HAT_AUTO_PUSH_TEXT 非空且只有一行" ;;
esac
# 競態節（搜尋 wd-race-victim）的 herdr 測試樁用未加引號的 heredoc 把它展開進雙引號，
# 含雙引號、$、反引號、反斜線時展開結果會壞掉，把 common.sh 註解裡的這
# 項約束變成會失敗的檢查。
case "$HAT_AUTO_PUSH_TEXT" in
  *'"'* | *'$'* | *'`'* | *\\*) bad "HAT_AUTO_PUSH_TEXT 含雙引號、\$、反引號或反斜線，heredoc 測試樁無法安全展開" ;;
  *) pass "HAT_AUTO_PUSH_TEXT 不含雙引號、\$、反引號、反斜線" ;;
esac

# ===== 命名正規化 =====
# 這幾條斷言改寫成 if/then/else/fi，不是任務簡報原始給的
# `[ cond ] && pass ... || bad ...`：pass 一定回 0，這裡的 `&&/||` 鏈
# 不會真的短路錯位，但 shellcheck（SC2015）看不出 pass 一定成功，會對
# 每一條都發出「C 可能在 A 為真時也執行」的提醒。改用 if/then/else/fi
# 讓警告在結構上就不存在，訊息與判斷式本身完全不變。
n="$(hat_normalize_name w3N backend)"
if [ "$n" = "w3n-backend" ]; then pass "命名：workspace id 小寫化"; else bad "命名：得到 '$n'"; fi

n="$(hat_normalize_name w3N 'UX Designer')"
if [ "$n" = "w3n-ux-designer" ]; then pass "命名：role 轉小寫且空白換連字號"; else bad "命名：得到 '$n'"; fi

n="$(hat_normalize_name w3N "$(printf 'a%.0s' {1..60})")"
if [ "${#n}" -le 32 ]; then pass "命名：截斷到 32 字元以內"; else bad "命名：長度 ${#n}"; fi
if printf '%s' "$n" | grep -Eq '^[a-z][a-z0-9_-]{0,31}$'; then
  pass "命名：符合 herdr 正規表示式"
else
  bad "命名：'$n' 不符合正規表示式"
fi

# ===== workspace 守衛 =====
# hat_assert_workspace 的介面在任務簡報的 Produces 有列，但簡報 Step
# 1-11 沒有替它安排測試步驟，也沒有像 hat_project_tmp／
# hat_registry_root 那樣被註明「驗證延後到後續任務」。這兩個斷言是本
# 次實作自行補上的最小覆蓋，理由：它直接控制結束碼 4（workspace 邊界
# 守衛），若完全不驗證就出貨，等於一個會真的呼叫 exit 4 的函式從頭到
# 尾沒被跑過一次。判定依據（pane_id／tab_id 為 `<workspace_id>:<local>`
# 格式）已用當前這個終端機的真實 HERDR_PANE_ID／HERDR_TAB_ID 實測過
# （見任務報告）。
# hat_die 呼叫的是真正的 exit，必須包在子殼裡才不會把整個套件行程帶
# 走；`&& rc=0 || rc=$?` 是這份套件安全擷取結束碼的慣用寫法，理由見下
# 面「herdr 封裝」小節開頭的說明，此處不重複。
( hat_assert_workspace "w3N:p2" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then pass "workspace 守衛：屬於本 workspace 的 pane_id 放行"; else bad "workspace 守衛：得到 rc=$rc"; fi

( hat_assert_workspace "other:p2" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 4 ]; then pass "workspace 守衛：不屬於本 workspace 時以 4 結束"; else bad "workspace 守衛：得到 rc=$rc"; fi

# ===== herdr 封裝：stderr 不外洩 =====
# 這節是安全性測試，不是格式測試：hat_herdr 的 stderr 直接就是
# orchestrator 的 context。
#
# 任務簡報給的原始寫法是 `out="$(hat_herdr ...)"; rc=$?`（bare 賦值，
# 賦值本身另起一行才讀 $?）。已實測：在這份套件開頭的 `set -euo
# pipefail` 之下，只要 hat_herdr 依規格回傳非 0（它本來就該回傳 6 或
# 2），這一行賦值當場觸發 errexit，套件行程在讀到 `rc=$?` 之前就先被
# 帶走——跟任務簡報描述 hat_herdr 內部呼叫 herdr 時要求包在 if 裡是
# 同一個成因，只是這裡是套件呼叫 hat_herdr 這一層再中一次。改寫成
# `... && rc=0 || rc=$?`：把整句賦值放進 `&&/||` 鏈的非最後位置，
# errexit 對它豁免；已用 `bash -c` 各自對 exit 與 return 兩種寫法各驗
# 證一次，行為相同，兩者都需要這個修法（實測記錄見任務報告）。
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s' '{"error":{"code":"agent_blocked","message":"blocked"},"agent":{"terminal_title":"洩漏標記_SHOULD_NOT_APPEAR"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" herdr-wrapper

out="$(hat_herdr agent get x 2>&1)" && rc=0 || rc=$?
if [ "$rc" -eq 6 ]; then pass "herdr 封裝：結束碼 1 映射成 6"; else bad "herdr 封裝：得到 rc=$rc"; fi
case "$out" in
  *洩漏標記_SHOULD_NOT_APPEAR*) bad "herdr 封裝：terminal_title 外洩到輸出" ;;
  *agent_blocked*) pass "herdr 封裝：只轉發 error.code" ;;
  *) bad "herdr 封裝：error.code 沒有出現在輸出：$out" ;;
esac

# ===== herdr 封裝：語法錯誤映射與非 JSON stderr =====
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf 'Usage: herdr agent get <TARGET>\n洩漏標記_USAGE_LEAK\n' >&2
exit 2
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" herdr-wrapper-usage

out="$(hat_herdr agent get 2>&1)" && rc=0 || rc=$?
if [ "$rc" -eq 2 ]; then pass "herdr 封裝：結束碼 2 原樣保留"; else bad "herdr 封裝：得到 rc=$rc"; fi
case "$out" in
  *洩漏標記_USAGE_LEAK*) bad "herdr 封裝：非 JSON 用法說明外洩" ;;
  *) pass "herdr 封裝：非 JSON stderr 也不外洩" ;;
esac

# ===== herdr 封裝：呼叫端能讀到 error.code（線上故障修正新增，見設計
#      項目四）=====
# stderr 那一行字串是印給人看的，呼叫端沒辦法安全地從裡面切出 code 本
# 身分歧處理（例如區分 agent_not_found 與 agent_blocked）；
# AGENT_TEAM_HERDR_ERROR_CODE 讓呼叫端直接讀值，不必解析文字。
#
# ---- 這裡刻意不用 `out="$(hat_herdr ...)"` 這種指令替換寫法 ----
# 指令替換一定會另開一個子殼執行 hat_herdr，子殼裡對
# AGENT_TEAM_HERDR_ERROR_CODE 的賦值在子殼結束後就消失，外層讀到的永
# 遠是舊值（甚至在 `set -u` 之下直接是未綁定變數錯誤——這正是本節新
# 增斷言第一次跑時，在真實 bash 5.3 上實測到的失敗，因為上面「stderr
# 不外洩」那幾節全部都是 `out="$(hat_herdr ...)"` 這種寫法）。改用
# report.sh（第二批的真正呼叫端）已經在用的裸陳述句＋`|| rc=$?`
# （lib/common.sh hat_herdr 檔頭同一節也是這樣描述），hat_herdr 就在
# 呼叫端自己的殼裡執行，賦值才留得住。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s' '{"error":{"code":"agent_blocked","message":"blocked"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" herdr-error-code-blocked

rc=0
hat_herdr agent get x >/dev/null 2>/dev/null || rc=$?
if [ "$rc" -eq 6 ]; then pass "herdr 封裝：agent_blocked 映射成 6"; else bad "herdr 封裝：得到 rc=$rc"; fi
if [ "$AGENT_TEAM_HERDR_ERROR_CODE" = "agent_blocked" ]; then
  pass "herdr 封裝：呼叫端能讀到 error.code=agent_blocked"
else
  bad "herdr 封裝：AGENT_TEAM_HERDR_ERROR_CODE='$AGENT_TEAM_HERDR_ERROR_CODE'，不是 agent_blocked"
fi

# ---- 換一個 code：agent_not_found，確認不是寫死同一個字串 ----
# 這正是線上故障的核心缺口：改機重開後 orchestrator 名稱消失，
# worker 上行投遞得到的是 agent_not_found，跟一般的 agent_blocked 是
# 完全不同的處置（見規格「設計項目三」），呼叫端必須真的分辨得出來，
# 不是兩者都印同一個值。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '%s' '{"error":{"code":"agent_not_found","message":"gone"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" herdr-error-code-not-found

rc=0
hat_herdr agent get y >/dev/null 2>/dev/null || rc=$?
if [ "$rc" -eq 6 ]; then pass "herdr 封裝：agent_not_found 一樣映射成 6"; else bad "herdr 封裝：得到 rc=$rc"; fi
if [ "$AGENT_TEAM_HERDR_ERROR_CODE" = "agent_not_found" ]; then
  pass "herdr 封裝：呼叫端能分辨 agent_not_found 與 agent_blocked（不是寫死同一個值）"
else
  bad "herdr 封裝：AGENT_TEAM_HERDR_ERROR_CODE='$AGENT_TEAM_HERDR_ERROR_CODE'，不是 agent_not_found"
fi

# ---- 成功呼叫之後不得殘留上一次的值 ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" herdr-error-code-reset-on-success

hat_herdr agent get z >/dev/null
if [ -z "$AGENT_TEAM_HERDR_ERROR_CODE" ]; then
  pass "herdr 封裝：成功呼叫之後 AGENT_TEAM_HERDR_ERROR_CODE 清空，不殘留上一次的值"
else
  bad "herdr 封裝：AGENT_TEAM_HERDR_ERROR_CODE 殘留上一次的值：'$AGENT_TEAM_HERDR_ERROR_CODE'"
fi

# ===== 白名單投影 =====
sample='{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"done","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2","terminal_title":"洩漏標記_TITLE","terminal_title_stripped":"洩漏標記_STRIPPED","cwd":"/x"}]}}'
out="$(hat_whitelist_agents "$sample")"
case "$out" in
  *洩漏標記*) bad "白名單：標題欄位外洩" ;;
  *w3n-backend*done*1007*) pass "白名單：六個欄位齊全且無外洩" ;;
  *) bad "白名單：輸出不如預期：$out" ;;
esac

# ===== 上行前綴：hat_build_uplink_message／hat_strip_uplink_prefix
#      （缺口二，report.sh 轉發訊息與 launch-worker.sh 第 8 步對帳共用
#      的格式，見 lib/common.sh「上行前綴」一節）=====
built="$(hat_build_uplink_message 5 fyi w3n-backend '一段摘要內容')"
if [ "$built" = "[[HAT seq=5 token=fyi worker=w3n-backend]] 一段摘要內容" ]; then
  pass "上行前綴：hat_build_uplink_message 組出預期格式"
else
  bad "上行前綴：組出來的是 '$built'"
fi

stripped="$(hat_strip_uplink_prefix "$built")"
if [ "$stripped" = "一段摘要內容" ]; then
  pass "上行前綴：hat_strip_uplink_prefix 正確去掉前綴，剩下原文"
else
  bad "上行前綴：去掉前綴後剩下 '$stripped'"
fi

# 不是這個格式的輸入（例如根本沒有前綴的 ACK 摘要）要原樣印出，不動
# 它——launch-worker.sh 第 8 步對舊格式（沒有前綴）的 ack_summary 一樣
# 要能正確解析。
no_prefix="worker_id=w3n-backend cwd=/tmp model=claude-3-test"
passthrough="$(hat_strip_uplink_prefix "$no_prefix")"
if [ "$passthrough" = "$no_prefix" ]; then
  pass "上行前綴：不是這個格式的輸入原樣印出，不動它"
else
  bad "上行前綴：不該被動到的輸入變成了 '$passthrough'"
fi

# ===== registry 讀寫 =====
# 這裡是本檔第一次用到 registry。先把 AGENT_TEAM_HOME／HOME 都收斂進
# $T：下面的 hat_registry_init 會呼叫 hat_project_tmp，而 hat_project_tmp
# 未被 HOME 收斂時會去動開發機真實的 $HOME/.tmp（hat_project_tmp 本身
# 的行為驗證延後到 Task 3，這裡只是借它的路徑推導，不能因此把真實
# $HOME 弄髒，寫法沿用 Task 3 簡報既有的 `HOME="$T/fakehome"` 慣例；
# hat_registry_root 本身是純路徑計算、不會建 .tmp，但 team home 解析在
# AGENT_TEAM_HOME 缺席時會讀 $HOME 底下的指標檔，同樣要收斂）。
export AGENT_TEAM_HOME="$T/teamhome" HOME="$T/fakehome"
mkdir -p "$AGENT_TEAM_HOME"
hat_registry_init
REG="$(hat_registry_root)"

# ---- hat_registry_init：七個子目錄與空 team.json（本任務自行補的覆
#      蓋率缺口，見任務報告）----
# 任務簡報 Produces 有列 hat_registry_init，但 Step 1-6 沒有安排任何測
# 試步驟驗證它本身；hat_json_get／hat_worker_list 也是同樣情形。已用
# 關鍵字搜過全部 15 份 task brief，這三者從頭到尾沒有被排定由任何地方
# 驗證。比照 Task 1 對 hat_project_tmp／hat_assert_workspace 同類缺口
# 的處理方式：不是排定由後續任務驗證的，就在本任務自行補最小斷言。
for d in workers inbox details replies briefings peer-log handoff; do
  if [ -d "$REG/$d" ]; then
    pass "registry：hat_registry_init 建立子目錄 $d"
  else
    bad "registry：子目錄 $d 沒有被建立"
  fi
done

content="$(cat "$REG/team.json" 2>/dev/null || true)"
if [ "$content" = '{}' ]; then
  pass "registry：team.json 初始為空物件"
else
  bad "registry：team.json 初始內容不是 {}：$content"
fi

# 幂等：team.json 已存在時重跑不得清空既有內容。用跟七個子目錄／欄位
# 白名單都無關的自訂標記內容，確認這條檢查測的是「保留既有檔案」本
# 身，不是碰巧跟其他斷言用同一份資料。
printf '{"marker":"kept"}' > "$REG/team.json"
hat_registry_init
content="$(cat "$REG/team.json")"
if [ "$content" = '{"marker":"kept"}' ]; then
  pass "registry：hat_registry_init 重跑不清空既有 team.json"
else
  bad "registry：重跑後 team.json 內容變成：$content"
fi
printf '{}' > "$REG/team.json"

# ---- Step 1（任務簡報逐字）：mktemp 失敗必須讓 hat_json_set 以 5 結束 ----
# 這是整個 lib 最重要的一條測試：先前實際踩過的後果是 mktemp 被樁成失敗之後，函式照樣回 0、自動推進的累計上限永不觸
# 發、同一則標記每輪都被判成新的，全程沒有訊息也沒有非 0 結束碼。
cat > "$STUB_BIN/mktemp" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$STUB_BIN/mktemp"
rc=0; ( hat_json_set "$REG/team.json" '.goal_version' '2' ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "registry：mktemp 失敗以 5 結束"
else
  bad "registry：得到 rc=$rc（靜默成功是最危險的結果）"
fi
rm -f "$STUB_BIN/mktemp"

# ---- Step 2: 函式結束碼不得被關檔案描述符遮住；mv 不得無條件執行 ----
cat > "$STUB_BIN/jq" <<'STUB'
#!/usr/bin/env bash
exit 1
STUB
chmod +x "$STUB_BIN/jq"
rc=0; ( hat_json_set "$REG/team.json" '.goal_version' '3' ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  pass "registry：jq 失敗不被遮成成功"
else
  bad "registry：jq 失敗卻回 0"
fi
rm -f "$STUB_BIN/jq"
size="$(wc -c < "$REG/team.json")"
if [ "$size" -gt 0 ]; then
  pass "registry：jq 失敗時原檔未被截斷"
else
  bad "registry：team.json 變成 0 bytes"
fi

# ---- Step 5: 欄位白名單拒絕清單外的欄位 ----
rc=0; ( hat_json_set "$REG/team.json" '.arbitrary_field' '"x"' ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "registry：白名單外的欄位被拒絕"
else
  bad "registry：白名單沒有生效（rc=$rc）"
fi

# ---- 額外覆蓋（本任務自行補上，理由見上方 hat_registry_init 小節）----
# hat_json_get 的成功路徑與缺漏路徑、hat_json_set 對巢狀路徑與
# workers／inbox 兩類檔案的白名單路由、hat_worker_list，任務簡報都只
# 列在 Produces、Step 1-5 完全沒有測到。
hat_json_set "$REG/team.json" '.goal_version' '5'
v="$(hat_json_get "$REG/team.json" '.goal_version')"
if [ "$v" = "5" ]; then
  pass "registry：hat_json_set 寫入後 hat_json_get 讀得回來"
else
  bad "registry：讀回 '$v'，預期 5"
fi

rc=0; ( hat_json_get "$REG/team.json" '.not_a_real_field' ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "registry：hat_json_get 對缺漏欄位以 5 結束"
else
  bad "registry：得到 rc=$rc"
fi

# ---- Important 修復（審查回合 1）：合法的 false／空字串不得被誤判成
#      缺漏 ----
# 根因是舊寫法用 `jq -r "$jq_path // empty"` 取值、再看輸出是否為空字
# 串來判斷缺漏，而 `// empty` 把 JSON false 也當假值換成空字串。
# team.json 的 .goal_confirmed、workers/<name>.json 的 .held 兩個白名
# 單欄位初值就是合法的 false，被誤判成缺漏會在完全正常的狀態下觸發
# hat_die 5（真正的 exit，把整個呼叫端帶走），而不是讓呼叫端能分支處
# 理的結束碼。同一根因也會把合法的空字串值一併誤判成缺漏。
#
# 這兩條刻意不用裸陳述句 `v="$(hat_json_get ...)"` 擷取：套件開頭有
# errexit，如果修法又壞掉、hat_json_get 對合法值誤判缺漏而 die 5，裸
# 陳述句會在讀到 rc 之前就把整個套件行程帶走（跟本檔其餘擷取可能失敗
# 之呼叫的既有慣例同一個理由），因此改用「先把 rc 設成 0，再用 or 接
# 上讀取」的安全寫法。
hat_json_set "$REG/team.json" '.goal_confirmed' 'false'
rc=0; v="$(hat_json_get "$REG/team.json" '.goal_confirmed')" || rc=$?
if [ "$rc" -eq 0 ] && [ "$v" = "false" ]; then
  pass "registry：hat_json_get 對合法的 false 值不誤判成缺漏"
else
  bad "registry：得到 rc=$rc v='$v'（false 被誤判成缺漏是本輪審查要修的 Important 缺陷）"
fi

hat_json_set "$REG/team.json" '.thin_command_source' '""'
rc=0; v="$(hat_json_get "$REG/team.json" '.thin_command_source')" || rc=$?
if [ "$rc" -eq 0 ] && [ "$v" = "" ]; then
  pass "registry：hat_json_get 對合法的空字串值不誤判成缺漏"
else
  bad "registry：得到 rc=$rc v='$v'"
fi

# 修法沒有連帶改壞「路徑真的缺漏」的行為：換一個從未被任何測試寫過的
# 巢狀路徑（跟上面兩條分屬不同欄位、不同層級），確認它仍以 5 結束。
rc=0; ( hat_json_get "$REG/team.json" '.goal.success' ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "registry：hat_json_get 對真的缺漏的巢狀路徑仍以 5 結束（沒有被 false／空字串的修法連帶改壞）"
else
  bad "registry：得到 rc=$rc"
fi

hat_json_set "$REG/team.json" '.goal.achieve' '"做出 PRD"'
v="$(hat_json_get "$REG/team.json" '.goal.achieve')"
if [ "$v" = "做出 PRD" ]; then
  pass "registry：hat_json_set 對巢狀路徑（.goal.achieve）也能寫入"
else
  bad "registry：讀回 '$v'"
fi

mkdir -p "$REG/workers" "$REG/inbox"
printf '{}' > "$REG/workers/w3n-backend.json"
hat_json_set "$REG/workers/w3n-backend.json" '.role' '"backend"'
v="$(jq -r '.role' "$REG/workers/w3n-backend.json")"
if [ "$v" = "backend" ]; then
  pass "registry：hat_json_set 認得 workers/*.json 白名單"
else
  bad "registry：workers 白名單路由失敗，讀回 '$v'"
fi

printf '{}' > "$REG/inbox/1-w3n-backend.json"
hat_json_set "$REG/inbox/1-w3n-backend.json" '.token' '"ack"'
v="$(jq -r '.token' "$REG/inbox/1-w3n-backend.json")"
if [ "$v" = "ack" ]; then
  pass "registry：hat_json_set 認得 inbox/*.json 白名單"
else
  bad "registry：inbox 白名單路由失敗，讀回 '$v'"
fi

printf '{}' > "$REG/workers/w3n-ux.json"
out="$(hat_worker_list | sort | tr '\n' ' ')"
case "$out" in
  *w3n-backend*w3n-ux*) pass "registry：hat_worker_list 列出所有 worker" ;;
  *) bad "registry：hat_worker_list 輸出不如預期：$out" ;;
esac

# ---- 移開前面小節留下的 worker 記錄（下面放回）：team-init.sh 不帶旗標
#      時會偵測既有 team，registry 裡有任何 worker 記錄就判為 running、
#      以 4 結束；以下幾個小節驗證的是沒有進行中 team 時的初始化行為 ----
mkdir -p "$T/workers-aside-1"
find "$REG/workers" -maxdepth 1 -type f -name '*.json' -exec mv {} "$T/workers-aside-1/" \;

# ===== team-init.sh：.tmp 建立規則（本任務同時是 hat_project_tmp 經
#       hat_registry_init 呼叫的行為驗證，Task 1 只實作、未測）=====
# 沿用上面「registry 讀寫」小節已匯出的 AGENT_TEAM_HOME=$T/teamhome、
# HOME=$T/fakehome。team-init.sh 的自我命名步驟需要 HERDR_PANE_ID／能
# 回應的 herdr 樁，這裡先用一個通用成功樁與固定 pane id 頂著，讓這兩條
# 只關心 .tmp 行為的斷言不被自我命名這一步連累；記錄 rename 引數的專用
# 樁留到下面「自我命名」小節才需要。
TEAM_HOME="$T/teamhome"
export AGENT_TEAM_HOME="$TEAM_HOME" HOME="$T/fakehome" HERDR_PANE_ID=w3N:p1
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-tmp

rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init：首次執行以 0 結束"; else bad "team-init：得到 rc=$rc"; fi

if [ -L "$TEAM_HOME/.tmp" ]; then
  pass ".tmp 是 symlink"
else
  bad ".tmp 不是 symlink"
fi
tgt="$(readlink "$TEAM_HOME/.tmp")"
case "$tgt" in
  /*) pass ".tmp symlink 目標是絕對路徑" ;;
  *)  bad ".tmp symlink 目標不是絕對路徑：$tgt" ;;
esac
hash8="$(printf '%s' "$TEAM_HOME" | sha256sum | cut -c1-8)"
case "$tgt" in
  *"teamhome-$hash8") pass ".tmp 目標命名符合 basename-hash8 規則" ;;
  *) bad ".tmp 目標命名不符：$tgt（期望結尾 teamhome-$hash8）" ;;
esac

# ---- Step 8（任務簡報）：連跑兩次都必須以 0 結束 ----
# 這裡緊接著、不動任何狀態地再跑一次，直接驗證「已經命名過／registry
# 已經存在」時的幂等性；跟下面「dangling symlink 重建」那一次刻意先破
# 壞狀態再重跑是兩件不同的事，分開測。
rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init：緊接著重跑（幂等）仍以 0 結束"; else bad "team-init：得到 rc=$rc"; fi

# ---- dangling symlink 的重建 ----
# 刪的是 $HOME/.tmp（team home 底下 .tmp symlink 指向的目標所在的家目
# 錄），不是 $TEAM_HOME/.tmp 本身：這樣才會讓既有 symlink 變成目標不存
# 在的 dangling symlink，而不是直接把 symlink 本身砍掉重練。
rm -rf "$T/fakehome/.tmp"
rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init：dangling symlink 重建後仍以 0 結束"; else bad "team-init：得到 rc=$rc"; fi
if [ -d "$TEAM_HOME/.tmp/" ]; then
  pass "dangling symlink 被重建"
else
  bad "dangling symlink 沒有被重建"
fi

# ===== team-init.sh：自我命名 =====
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
if [ "\$1" = "agent" ] && [ "\$2" = "rename" ]; then
  printf '%s %s\n' "\$3" "\$4" > "$T/rename-args"
  printf '{"result":{}}'; exit 0
fi
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-naming
export HERDR_PANE_ID=w3N:p1 HERDR_WORKSPACE_ID=w3N

rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init：自我命名執行以 0 結束"; else bad "team-init：得到 rc=$rc"; fi

read -r tgt nm < "$T/rename-args"
if [ "$tgt" = "w3N:p1" ]; then pass "rename 目標用 pane id"; else bad "rename 目標是 '$tgt'"; fi
if [ "$nm" = "w3n-orchestrator" ]; then pass "orchestrator 名稱已正規化"; else bad "名稱是 '$nm'"; fi

# ===== team-init.sh：worker 環境守衛（拒絕竊取 orchestrator 名稱與
#      registry 座標，見 team-init.sh 檔頭「worker 環境守衛」一節）=====
# AGENT_TEAM_SELF／AGENT_TEAM_ROLE 只由 launch-worker.sh 建 worker tab
# 時注入，orchestrator 自己的 session 不會有；上面「自我命名」那段已經
# 驗證過不帶這兩個變數時 orchestrator 正常呼叫會成功，--recover 那幾
# 段稍後也一樣不帶它們——兩者合起來就是「既有正常呼叫沒被新守衛誤
# 傷」的覆蓋，這裡不重複驗證，只驗證新守衛真的擋下 worker 呼叫。
# 用行內賦值（`VAR=x bash ...`）而不是 export：只讓這一次呼叫的子行程
# 拿到這個變數，不會殘留汙染後面任何一段測試的環境。
team_json_before_guard="$(cat "$REG/team.json")"
HERDR_CALL_LOG="$T/herdr-call-log-worker-guard"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-worker-guard

rc=0; AGENT_TEAM_SELF=w3n-sneaky bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 9 ]; then
  pass "team-init：AGENT_TEAM_SELF 已設定時判定為 worker 環境，以 9 結束"
else
  bad "team-init：AGENT_TEAM_SELF 已設定時得到 rc=$rc（預期 9）"
fi
if [ "$(cat "$REG/team.json")" = "$team_json_before_guard" ]; then
  pass "team-init：AGENT_TEAM_SELF 觸發守衛時，team.json 完全沒有被寫入或修改"
else
  bad "team-init：AGENT_TEAM_SELF 觸發守衛、team.json 卻被改動了"
fi
if grep -Fq 'agent get' "$HERDR_CALL_LOG" || grep -Fq 'agent rename' "$HERDR_CALL_LOG"; then
  bad "team-init：AGENT_TEAM_SELF 觸發守衛、卻仍呼叫了 agent get／agent rename：$(cat "$HERDR_CALL_LOG")"
else
  pass "team-init：AGENT_TEAM_SELF 觸發守衛時，沒有任何 agent get／agent rename 呼叫出現在樁的呼叫紀錄裡"
fi

: > "$HERDR_CALL_LOG"
rc=0; AGENT_TEAM_ROLE=backend bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 9 ]; then
  pass "team-init：AGENT_TEAM_ROLE 已設定時判定為 worker 環境，以 9 結束"
else
  bad "team-init：AGENT_TEAM_ROLE 已設定時得到 rc=$rc（預期 9）"
fi
if [ "$(cat "$REG/team.json")" = "$team_json_before_guard" ]; then
  pass "team-init：AGENT_TEAM_ROLE 觸發守衛時，team.json 同樣完全沒有被寫入或修改"
else
  bad "team-init：AGENT_TEAM_ROLE 觸發守衛、team.json 卻被改動了"
fi
if grep -Fq 'agent get' "$HERDR_CALL_LOG" || grep -Fq 'agent rename' "$HERDR_CALL_LOG"; then
  bad "team-init：AGENT_TEAM_ROLE 觸發守衛、卻仍呼叫了 agent get／agent rename：$(cat "$HERDR_CALL_LOG")"
else
  pass "team-init：AGENT_TEAM_ROLE 觸發守衛時，沒有任何 agent get／agent rename 呼叫出現在樁的呼叫紀錄裡"
fi

# ---- 放回上面移開的 worker 記錄 ----
find "$T/workers-aside-1" -maxdepth 1 -type f -name '*.json' -exec mv {} "$REG/workers/" \;

# ===== team-init.sh --recover：收回殘留持有旗標＋回報待補送清單 =====
mkdir -p "$REG/workers"
printf '{"held":true,"pending_resend":[{"text":"x"}]}' > "$REG/workers/w3n-backend.json"
printf '{"held":true,"pending_resend":[]}'             > "$REG/workers/w3n-ux.json"

HERDR_CALL_LOG="$T/herdr-call-log"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-recover

rc=0; out="$(bash "$SCRIPTS/team-init.sh" --recover 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init --recover：執行以 0 結束"; else bad "team-init --recover：得到 rc=$rc"; fi

if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "false" ]; then
  pass "recover：收回殘留持有旗標"
else
  bad "recover：旗標仍卡在 true（watchdog 會永久跳過它）"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-ux.json")" = "false" ]; then
  pass "recover：所有 worker 的旗標都收回"
else
  bad "recover：只收回了一部分"
fi
case "$out" in
  *"pending-resend worker=w3n-backend count=1"*) pass "recover：印出待補送清單" ;;
  *) bad "recover：沒有印出待補送清單：$out" ;;
esac
case "$out" in
  *"pending-resend worker=w3n-ux"*) bad "recover：把沒有待補送的 worker 也列出來了" ;;
  *) pass "recover：只列出真的有待補送的 worker" ;;
esac

# ===== team-init.sh --recover：絕對不自行補送 =====
# instruct.sh 對 .pending_resend 只會追加、從不移除；移除的唯一呼叫端
# 是 watchdog.sh 的補投。若 --recover 自己先補送，看門狗掛上後還會再
# 補投同一筆，收件方會收到重複下行；收件方若還卡在 blocked，這次手動
# 補送反而會再追加一筆重複進佇列。排空完全交給看門狗自己做，本腳本只
# 讀清單告知積壓量。
: > "$HERDR_CALL_LOG"
printf '{"held":true,"pending_resend":[{"text":"goal 更新"}]}' > "$REG/workers/w3n-backend.json"
rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init --recover（第二輪）：執行以 0 結束"; else bad "team-init --recover：得到 rc=$rc"; fi

if grep -q 'agent prompt' "$HERDR_CALL_LOG"; then
  bad "recover：自行補送了（instruct.sh 對 pending_resend 只會追加不會移除，看門狗掛上後會重複補投同一筆）"
else
  pass "recover：不自行補送，只回報清單"
fi
if [ "$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")" = "1" ]; then
  pass "recover：待補送清單保持原樣"
else
  bad "recover：清單被清掉了"
fi

# ===== team-init.sh --recover：升級閂鎖跨重啟不得殘留 =====
# 見 team-init.sh 檔頭「升級閂鎖收回」一節：閂鎖保護的是 orchestrator
# 的 context，而重啟正好是 context 被清空的那一刻，閂鎖記的東西已經沒
# 有保護對象——不收回的話，一個重啟前就卡著、條件仍然成立的 worker，最
# 長要再等一個 AGENT_TEAM_ESCALATION_REPEAT_SECONDS（預設 1800 秒）才
# 會被重新提醒。
printf '{"held":false,"escalation_active":"stall","escalation_last_at":%s}' "$(date +%s)" \
  > "$REG/workers/w3n-escalationtest.json"

rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "team-init --recover：執行以 0 結束（升級閂鎖收回場景）"
else
  bad "team-init --recover：得到 rc=$rc"
fi

if [ "$(jq -r '.escalation_active' "$REG/workers/w3n-escalationtest.json")" = "null" ]; then
  pass "recover：升級閂鎖 .escalation_active 收回成 null"
else
  bad "recover：升級閂鎖仍卡著，重新啟動看門狗後條件仍成立的 worker 最長要再等一個重提間隔才會被提醒"
fi

# ---- 邊界：沒有升級閂鎖的 worker 不受影響（無動作即安全）----
printf '{"held":false}' > "$REG/workers/w3n-noescalation.json"
rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "recover：沒有升級閂鎖的 worker 也能正常跑完（無動作即安全）"
else
  bad "recover：得到 rc=$rc"
fi

# ---- 移開前面小節留下的 worker 記錄（下面放回）：team-init.sh 不帶旗標
#      時會偵測既有 team，registry 裡有任何 worker 記錄就判為 running、
#      以 4 結束；以下幾個小節驗證的是沒有進行中 team 時的初始化行為 ----
mkdir -p "$T/workers-aside-2"
find "$REG/workers" -maxdepth 1 -type f -name '*.json' -exec mv {} "$T/workers-aside-2/" \;

# ===== team-init.sh：記錄 orchestrator 的 tab 與原始 label（線上故障
#      修正新增，規格「設計項目三」的前置資料）=====
# $REG/team.json 走到這裡為止，前面所有 team-init.sh 呼叫用的樁對
# `agent get` 一律回 `{"result":{}}`，從未帶過 tab_id，所以
# .orchestrator_tab／.orchestrator_tab_label 兩個欄位到現在都還沒被寫
# 過——這裡正好是驗證「第一次記錄」的乾淨起點。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"result":{"tab":{"label":"[1] Orchestrator","tab_id":"w3N:t1"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-tab-label

rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init：記錄 tab／label 時仍以 0 結束"; else bad "team-init：得到 rc=$rc"; fi

tab_recorded="$(jq -r '.orchestrator_tab' "$REG/team.json")"
if [ "$tab_recorded" = "w3N:t1" ]; then
  pass "team-init：把 tab id 寫進 .orchestrator_tab（取自 agent get 回應）"
else
  bad "team-init：.orchestrator_tab='$tab_recorded'"
fi
label_recorded="$(jq -r '.orchestrator_tab_label' "$REG/team.json")"
if [ "$label_recorded" = "[1] Orchestrator" ]; then
  pass "team-init：把 label 寫進 .orchestrator_tab_label（另外查 tab get）"
else
  bad "team-init：.orchestrator_tab_label='$label_recorded'"
fi

# ---- 只在第一次記錄，之後不再覆寫，避免蓋掉 report.sh（第二批）已經
#      拉起、還沒被 --recover 處理掉的警示字樣（見 team-init.sh 檔頭
#      「只在 .orchestrator_tab 還沒記錄過時才寫」一節）----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"result":{"tab":{"label":"🚨 ORCHESTRATOR LOST","tab_id":"w3N:t1"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-tab-label-no-overwrite

rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init：tab 已記錄過時重跑仍以 0 結束"; else bad "team-init：得到 rc=$rc"; fi
label_after_rerun="$(jq -r '.orchestrator_tab_label' "$REG/team.json")"
if [ "$label_after_rerun" = "[1] Orchestrator" ]; then
  pass "team-init：.orchestrator_tab_label 已記錄過就不再覆寫（不會被目前的警示字樣蓋掉）"
else
  bad "team-init：.orchestrator_tab_label 被覆寫成 '$label_after_rerun'"
fi

# ===== team-init.sh：tab get 失敗時仍以 0 結束，不被 errexit 帶走（獨立
#      審查修正：三處裸 herdr 呼叫在 set -e 下會讓整支腳本被 errexit
#      帶走）=====
# 重置成尚未記錄過 tab 的狀態，讓「記錄 tab id 與原始 label」那段真的
# 執行到 `hat_herdr tab get`（這一步失敗才有東西可驗）。
jq 'del(.orchestrator_tab, .orchestrator_tab_label)' "$REG/team.json" > "$T/team-tabgetfail.json" && mv "$T/team-tabgetfail.json" "$REG/team.json"
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"error":{"code":"internal","message":"boom"}}' >&2; exit 1 ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-tab-get-fails

rc=0; out="$(bash "$SCRIPTS/team-init.sh" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "team-init：tab get 失敗時仍以 0 結束（不被 errexit 帶走）"
else
  bad "team-init：tab get 失敗讓整支腳本以 rc=$rc 結束"
fi
case "$out" in
  *"orchestrator=w3n-orchestrator registry="*) pass "team-init：tab get 失敗時仍印出成功訊息（自我命名其實已經成功）" ;;
  *) bad "team-init：沒有印出成功訊息：$out" ;;
esac
if [ "$(jq -r '.orchestrator_tab' "$REG/team.json")" = "w3N:t1" ]; then
  pass "team-init：tab get 失敗時仍記錄 .orchestrator_tab（來自 agent get 回應，不需要這次呼叫）"
else
  bad "team-init：.orchestrator_tab 沒有被寫入"
fi
if [ "$(jq -r '.orchestrator_tab_label // empty' "$REG/team.json")" = "" ]; then
  pass "team-init：tab get 失敗時 .orchestrator_tab_label 保持缺席（沒有 label 可記）"
else
  bad "team-init：.orchestrator_tab_label 不應該被寫入，卻是 '$(jq -r '.orchestrator_tab_label' "$REG/team.json")'"
fi

# 這一節刻意讓 tab get 失敗，.orchestrator_tab_label 因此保持缺席；補
# 回下面幾節既有測試預期的值，不讓這裡的失敗情境對後續測試留下副作用。
jq '.orchestrator_tab_label = "[1] Orchestrator"' "$REG/team.json" > "$T/team-tabgetfail-restore.json" && mv "$T/team-tabgetfail-restore.json" "$REG/team.json"

# ===== team-init.sh：.orchestrator_tab 已寫過但 .orchestrator_tab_label
#      缺席時，之後任一次執行都要有機會補上（獨立審查 Critical：舊版
#      重入守衛只看 .orchestrator_tab 是否存在，兩者綁在同一個判斷式
#      下，只要 .orchestrator_tab 已經寫過，.orchestrator_tab_label 永
#      遠沒有機會被補——上面「tab get 失敗」那個情境就會落入這個狀態，
#      只是那裡沒有驗證「之後重跑會不會補上」）=====
jq 'del(.orchestrator_tab_label)' "$REG/team.json" > "$T/team-tab-label-missing.json" && mv "$T/team-tab-label-missing.json" "$REG/team.json"
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"result":{"tab":{"label":"[2] Orchestrator (backfilled)","tab_id":"w3N:t1"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-tab-label-backfill

rc=0; bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "team-init：.orchestrator_tab 已寫過但 .orchestrator_tab_label 缺席時仍以 0 結束"
else
  bad "team-init：得到 rc=$rc"
fi
if [ "$(jq -r '.orchestrator_tab' "$REG/team.json")" = "w3N:t1" ]; then
  pass "team-init：補 label 的同時 .orchestrator_tab 維持原值不變"
else
  bad "team-init：.orchestrator_tab 被改成 '$(jq -r '.orchestrator_tab' "$REG/team.json")'"
fi
if [ "$(jq -r '.orchestrator_tab_label' "$REG/team.json")" = "[2] Orchestrator (backfilled)" ]; then
  pass "team-init：.orchestrator_tab_label 缺席時，重跑真的查了 tab get 並補上"
else
  bad "team-init：.orchestrator_tab_label 沒有被補上，仍是 '$(jq -r '.orchestrator_tab_label // empty' "$REG/team.json")'"
fi

# 補回下面「--recover 把 tab label 還原成記錄值」等既有測試預期的值，
# 不讓這裡驗證補值用的臨時 label 對後續測試留下副作用。
jq '.orchestrator_tab_label = "[1] Orchestrator"' "$REG/team.json" > "$T/team-tab-label-backfill-restore.json" && mv "$T/team-tab-label-backfill-restore.json" "$REG/team.json"

# ---- 放回上面移開的 worker 記錄 ----
find "$T/workers-aside-2" -maxdepth 1 -type f -name '*.json' -exec mv {} "$REG/workers/" \;

# ===== team-init.sh --recover：把 tab label 還原成記錄值（規格「設計
#      項目三」指定的還原時機——警報由 report.sh 寫上去、不自動還原，
#      還原時機是人真的回來跑 --recover 這一刻）=====
HERDR_CALL_LOG="$T/herdr-call-log-tab-restore"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"result":{"tab":{"label":"🚨 ORCHESTRATOR LOST","tab_id":"w3N:t1"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-recover-restore-label

rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init --recover：label 不同時仍以 0 結束"; else bad "team-init --recover：得到 rc=$rc"; fi
if grep -qF 'tab rename w3N:t1 [1] Orchestrator' "$HERDR_CALL_LOG"; then
  pass "team-init --recover：目前 label 與記錄值不同時，呼叫 tab rename 改回原始值"
else
  bad "team-init --recover：沒有把 label 還原，log=$(cat "$HERDR_CALL_LOG")"
fi

# ---- 目前 label 已經等於記錄值：不呼叫 tab rename（沒有警報要清時的
#      常態，避免每次 --recover 都多打一次寫入型呼叫）----
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"result":{"tab":{"label":"[1] Orchestrator","tab_id":"w3N:t1"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-recover-label-unchanged

rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init --recover：label 相同時仍以 0 結束"; else bad "team-init --recover：得到 rc=$rc"; fi
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "team-init --recover：label 明明沒變卻還是呼叫了 tab rename"
else
  pass "team-init --recover：目前 label 已經等於記錄值時不呼叫 tab rename"
fi

# ---- 欄位缺席時（舊 registry）跳過，不算失敗 ----
# 先清掉兩個欄位模擬舊 registry；這次的樁對 agent get 不回 tab_id（模
# 擬較舊的 herdr 版本），讓上面「記錄 tab id 與原始 label」那段本地也
# 保持無動作，才不會在同一次呼叫裡把欄位重新補回來，蓋掉這裡要驗證的
# 「缺席時跳過」情境。
jq 'del(.orchestrator_tab, .orchestrator_tab_label)' "$REG/team.json" > "$T/team-old.json" && mv "$T/team-old.json" "$REG/team.json"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-recover-missing-fields

rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "team-init --recover：兩個欄位缺席（舊 registry）時仍以 0 結束"
else
  bad "team-init --recover：得到 rc=$rc"
fi
if grep -q 'tab get\|tab rename' "$HERDR_CALL_LOG"; then
  bad "team-init --recover：欄位缺席卻還是查／改了 tab"
else
  pass "team-init --recover：兩個欄位缺席時整段跳過，不查也不改 tab"
fi

# ===== team-init.sh --recover：tab get／tab rename 失敗時，警報還原失
#      敗，但收回持有旗標與升級閂鎖的邏輯仍必須繼續執行（獨立審查修
#      正：三處裸 herdr 呼叫在 set -e 下會讓整支腳本被 errexit 帶走）=====
# 補回 .orchestrator_tab／.orchestrator_tab_label，讓 --recover 的警報
# 還原那段真的執行到（上一節刻意把它們刪掉，模擬舊 registry）。
jq '.orchestrator_tab = "w3N:t1" | .orchestrator_tab_label = "[1] Orchestrator"' "$REG/team.json" > "$T/team-recover-tabfail.json" && mv "$T/team-recover-tabfail.json" "$REG/team.json"
printf '{"held":true,"escalation_active":"stall","pending_resend":[]}' > "$REG/workers/w3n-recoverfail1.json"

cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"error":{"code":"internal","message":"boom"}}' >&2; exit 1 ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-recover-tab-get-fails

rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "team-init --recover：警報還原的 tab get 失敗時仍以 0 結束（不被 errexit 帶走）"
else
  bad "team-init --recover：tab get 失敗讓整支腳本以 rc=$rc 結束"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-recoverfail1.json")" = "false" ]; then
  pass "team-init --recover：tab 還原的 tab get 失敗不影響後面收回持有旗標"
else
  bad "team-init --recover：持有旗標沒有被收回（被 tab get 失敗的 errexit 中斷了）"
fi
if [ "$(jq -r '.escalation_active' "$REG/workers/w3n-recoverfail1.json")" = "null" ]; then
  pass "team-init --recover：tab 還原的 tab get 失敗不影響後面收回升級閂鎖"
else
  bad "team-init --recover：升級閂鎖沒有被收回（被 tab get 失敗的 errexit 中斷了）"
fi

# ---- 同一段的另一個呼叫點：tab get 成功、但 tab rename 失敗 ----
jq '.orchestrator_tab = "w3N:t1" | .orchestrator_tab_label = "[1] Orchestrator"' "$REG/team.json" > "$T/team-recover-renamefail.json" && mv "$T/team-recover-renamefail.json" "$REG/team.json"
printf '{"held":true,"escalation_active":"blocked","pending_resend":[]}' > "$REG/workers/w3n-recoverfail2.json"

cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator","tab_id":"w3N:t1"}}}' ;;
  "tab get") printf '{"result":{"tab":{"label":"🚨 ORCHESTRATOR LOST","tab_id":"w3N:t1"}}}' ;;
  "tab rename") printf '{"error":{"code":"internal","message":"boom"}}' >&2; exit 1 ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-recover-tab-rename-fails

rc=0; bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "team-init --recover：警報還原的 tab rename 失敗時仍以 0 結束（不被 errexit 帶走）"
else
  bad "team-init --recover：tab rename 失敗讓整支腳本以 rc=$rc 結束"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-recoverfail2.json")" = "false" ]; then
  pass "team-init --recover：tab rename 失敗不影響後面收回持有旗標"
else
  bad "team-init --recover：持有旗標沒有被收回（被 tab rename 失敗的 errexit 中斷了）"
fi
if [ "$(jq -r '.escalation_active' "$REG/workers/w3n-recoverfail2.json")" = "null" ]; then
  pass "team-init --recover：tab rename 失敗不影響後面收回升級閂鎖"
else
  bad "team-init --recover：升級閂鎖沒有被收回（被 tab rename 失敗的 errexit 中斷了）"
fi

# 補回下面既有測試預期的值，不讓這裡的失敗情境對後續測試留下副作用。
jq '.orchestrator_tab_label = "[1] Orchestrator"' "$REG/team.json" > "$T/team-recover-fail-restore.json" && mv "$T/team-recover-fail-restore.json" "$REG/team.json"
# 這兩筆是本節專用的 worker 記錄，清掉不留給後續章節（例如 watchdog.sh
# 逐一掃過 workers/ 目錄的測試）當成一筆沒有 pane_id 的雜訊記錄。
rm -f "$REG/workers/w3n-recoverfail1.json" "$REG/workers/w3n-recoverfail2.json"

# ===== hat_renew_orchestrator_name（自我續租，線上故障修正新增，規格
#      「設計項目二」）=====
# 沿用 team-init.sh 節已經確立的環境：$REG/team.json 的
# .orchestrator_name=w3n-orchestrator、HERDR_PANE_ID=w3N:p1、
# AGENT_TEAM_HOME/HOME/HERDR_WORKSPACE_ID 皆不變。本函式是 lib/common.sh
# 的函式，已隨 $LIB 一起被本檔 source 進來，可以直接呼叫。

# ---- 名稱已經正確時不呼叫 rename ----
HERDR_CALL_LOG="$T/herdr-call-log-renew"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" renew-name-already-correct

rc=0; ( hat_renew_orchestrator_name ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "自我續租：名稱已經正確時以 0 結束"
else
  bad "自我續租：得到 rc=$rc"
fi
if grep -q 'agent rename' "$HERDR_CALL_LOG"; then
  bad "自我續租：名稱明明沒變卻還是呼叫了 rename"
else
  pass "自我續租：名稱已經正確時不呼叫 rename（避免每次執行都多打一次寫入型呼叫）"
fi

# ---- 名稱不同時呼叫 rename，目標是 HERDR_PANE_ID，名稱是 team.json
#      記的那個 ----
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":""}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" renew-name-missing

hat_renew_orchestrator_name
rename_line="$(grep -m1 'agent rename' "$HERDR_CALL_LOG")" || true
case "$rename_line" in
  *'w3N:p1'*'w3n-orchestrator'*)
    pass "自我續租：名稱消失時呼叫 rename，目標是 HERDR_PANE_ID、名稱是 team.json 記的值"
    ;;
  *)
    bad "自我續租：沒有呼叫預期的 rename，log='$rename_line'"
    ;;
esac

# ---- HERDR_PANE_ID 未設時無動作且不失敗 ----
: > "$HERDR_CALL_LOG"
rc=0
( unset HERDR_PANE_ID; hat_renew_orchestrator_name ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "自我續租：HERDR_PANE_ID 未設時以 0 結束（無動作，不是錯誤）"
else
  bad "自我續租：得到 rc=$rc"
fi
if [ -s "$HERDR_CALL_LOG" ]; then
  bad "自我續租：HERDR_PANE_ID 未設卻仍呼叫了 herdr"
else
  pass "自我續租：HERDR_PANE_ID 未設時完全不呼叫 herdr"
fi

# ---- team.json 整個讀不到（還沒 hat_registry_init 過）時無動作且不
#      失敗 ----
empty_team_home="$T/teamhome-empty"
mkdir -p "$empty_team_home"
: > "$HERDR_CALL_LOG"
rc=0
( AGENT_TEAM_HOME="$empty_team_home" hat_renew_orchestrator_name ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "自我續租：team.json 整個讀不到時以 0 結束（無動作，不是錯誤）"
else
  bad "自我續租：得到 rc=$rc"
fi
if [ -s "$HERDR_CALL_LOG" ]; then
  bad "自我續租：team.json 讀不到卻仍呼叫了 herdr"
else
  pass "自我續租：team.json 讀不到時完全不呼叫 herdr"
fi

# ---- team.json 存在但 .orchestrator_name 缺席時，同樣無動作且不失敗
#      ----
registry_root_empty="$(AGENT_TEAM_HOME="$empty_team_home" hat_registry_root)"
mkdir -p "$registry_root_empty"
printf '{}' > "$registry_root_empty/team.json"
: > "$HERDR_CALL_LOG"
rc=0
( AGENT_TEAM_HOME="$empty_team_home" hat_renew_orchestrator_name ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "自我續租：team.json 存在但缺 .orchestrator_name 時以 0 結束"
else
  bad "自我續租：得到 rc=$rc"
fi
if [ -s "$HERDR_CALL_LOG" ]; then
  bad "自我續租：.orchestrator_name 缺席卻仍呼叫了 herdr"
else
  pass "自我續租：.orchestrator_name 缺席時完全不呼叫 herdr（team 還沒初始化過）"
fi

# ---- 獨立審查修正：零測試覆蓋補回——.orchestrator_pane 與呼叫端
#      HERDR_PANE_ID 不同時，直接無動作返回，不呼叫任何 herdr（第一批
#      code review 加的安全邊界：防止 worker 誤觸 team-status.sh 之類
#      的腳本竊取 orchestrator 名稱，見 lib/common.sh 該函式檔頭「守
#      衛：只在自己確實是 orchestrator 的 pane 時才動作」一節；全文搜
#      尋 orchestrator_pane 原本在本檔零命中）----
saved_orchestrator_pane="$(jq -r '.orchestrator_pane' "$REG/team.json")"
hat_json_set "$REG/team.json" '.orchestrator_pane' '"w3N:p9"'
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":""}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" renew-pane-guard-mismatch

rc=0; ( hat_renew_orchestrator_name ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "自我續租：.orchestrator_pane 與呼叫端不同時以 0 結束"
else
  bad "自我續租：得到 rc=$rc"
fi
if [ -s "$HERDR_CALL_LOG" ]; then
  bad "自我續租：.orchestrator_pane 與呼叫端不同卻仍呼叫了 herdr（agent get／agent rename），身分守衛沒有擋下：$(cat "$HERDR_CALL_LOG")"
else
  pass "自我續租：.orchestrator_pane 與呼叫端不同時，完全不呼叫任何 herdr（守衛擋下，防止 worker 竊取 orchestrator 名稱）"
fi

# ---- 對照（非必須，補上讓覆蓋更完整）：.orchestrator_pane 欄位缺席時
#      （舊 registry）維持缺席前的既有行為，不因為新增這道守衛而多擋
#      一種情況 ----
jq 'del(.orchestrator_pane)' "$REG/team.json" > "$T/renew-pane-guard-absent.json" && mv "$T/renew-pane-guard-absent.json" "$REG/team.json"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":""}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" renew-pane-guard-absent

hat_renew_orchestrator_name
if grep -q 'agent rename' "$HERDR_CALL_LOG"; then
  pass "自我續租：.orchestrator_pane 欄位缺席（舊 registry）時仍照舊放行續租，不因新守衛多擋一種情況"
else
  bad "自我續租：.orchestrator_pane 缺席時應該照舊放行，卻沒有呼叫 rename：$(cat "$HERDR_CALL_LOG")"
fi

# 還原：後面每一節都假設 .orchestrator_pane 是 w3N:p1。
hat_json_set "$REG/team.json" '.orchestrator_pane' "\"$saved_orchestrator_pane\""

# ===== set-goal.sh：四項必填 =====
# ---- 順便驗證：自我續租的呼叫位置（獨立審查修正：8 支腳本裡有 4 支
#      續租位置排在本地守衛之前，見 lib/common.sh
#      hat_renew_orchestrator_name 呼叫端一致性）----
HERDR_FULL_ARGS="$T/herdr-full-args-set-goal-guard"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" set-goal-renew-position-guard

rc=0; bash "$SCRIPTS/set-goal.sh" --achieve a --success b --not-doing c >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "goal：缺 --assumption 以 2 結束"
else
  bad "goal：得到 rc=$rc"
fi
if grep -Eq 'agent (get|rename)' "$HERDR_FULL_ARGS"; then
  bad "set-goal：缺必填參數被本地守衛擋下時，仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
else
  pass "set-goal：缺必填參數被本地守衛擋下時，完全不呼叫任何 herdr（自我續租已移到守衛之後）"
fi

# ===== set-goal.sh：開工閘門 =====
# ---- 最終審查修正：首次設定不算「變更」，不印 GOAL-SUCCESS-CHANGED
#      ----
# 這是 team.json 全新建立後第一次呼叫 set-goal.sh，`.goal.success` 舊
# 值必然不存在；舊版拿「新舊成功定義不同」判斷要不要印這行顯眼通知，
# 首次呼叫時舊值是空字串必然跟新值不同，會偽陽性印出。
first_goal_out="$(bash "$SCRIPTS/set-goal.sh" --achieve a --success b --not-doing c --assumption d 2>&1)"
case "$first_goal_out" in
  *GOAL-SUCCESS-CHANGED*) bad "goal：首次設定成功定義卻印了 GOAL-SUCCESS-CHANGED（偽陽性）" ;;
  *) pass "goal：首次設定成功定義不印 GOAL-SUCCESS-CHANGED" ;;
esac
rc=0; ( hat_require_goal_confirmed ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "閘門：未確認時擋住"
else
  bad "閘門：未確認卻放行（rc=$rc）"
fi

bash "$SCRIPTS/set-goal.sh" --achieve a --success b --not-doing c --assumption d --confirmed >/dev/null 2>&1
rc=0; ( hat_require_goal_confirmed ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "閘門：確認後放行"
else
  bad "閘門：確認後仍擋（rc=$rc）"
fi

# ===== set-goal.sh：版本遞增與成功定義變動通知 =====
v1="$(jq -r '.goal_version' "$REG/team.json")"
out="$(bash "$SCRIPTS/set-goal.sh" --achieve a --success 'b2 改過的成功定義' --not-doing c --assumption d --changed-by worker-report --rationale '前提被推翻')"
v2="$(jq -r '.goal_version' "$REG/team.json")"
if [ "$v2" -gt "$v1" ]; then
  pass "goal：版本遞增"
else
  bad "goal：版本沒動（$v1 → $v2）"
fi
case "$out" in
  *GOAL-SUCCESS-CHANGED*) pass "goal：成功定義變動有顯著標記" ;;
  *) bad "goal：成功定義變了卻沒有標記" ;;
esac
n="$(jq -r '.goal_history | length' "$REG/team.json")"
if [ "$n" -ge 2 ]; then
  pass "goal：變更紀錄有累積"
else
  bad "goal：goal_history 只有 $n 筆"
fi

# ---- 本任務自行補上：--confirmed 不在時不得翻旗標（行為要求 3，簡報
#      Step 1-3 沒有安排任何測試步驟覆蓋它）----
# 上一步的呼叫沒有帶 --confirmed，若實作誤把 goal_confirmed 寫回
# false，會讓 orchestrator 自決階段的每一次目標調整都重新鎖上已經通過
# 的開工閘門，而且不會有任何錯誤訊息——這正是規格 §9 定案「第一版由人
# 類確認，之後每一次變更由 orchestrator 自決」要保護的狀態。
confirmed_after="$(jq -r '.goal_confirmed' "$REG/team.json")"
if [ "$confirmed_after" = "true" ]; then
  pass "goal：--confirmed 不在時不翻動 goal_confirmed（維持既有的 true）"
else
  bad "goal：goal_confirmed 被改成 '$confirmed_after'（--confirmed 不在時不該碰這個欄位）"
fi

# ---- 本任務自行補上：goal_history 單筆紀錄的實際內容（行為要求 2 明
#      訂要有新舊四項、changed_by、rationale、時間戳，簡報 Step 3 只驗
#      證了筆數成長，沒有驗證內容本身）----
last_entry="$(jq -c '.goal_history[-1]' "$REG/team.json")"
changed_by_recorded="$(printf '%s' "$last_entry" | jq -r '.changed_by')"
rationale_recorded="$(printf '%s' "$last_entry" | jq -r '.rationale')"
if [ "$changed_by_recorded" = "worker-report" ] && [ "$rationale_recorded" = "前提被推翻" ]; then
  pass "goal：goal_history 記錄 changed_by 與 rationale"
else
  bad "goal：changed_by='$changed_by_recorded' rationale='$rationale_recorded'"
fi

old_success_recorded="$(printf '%s' "$last_entry" | jq -r '.old.success')"
new_success_recorded="$(printf '%s' "$last_entry" | jq -r '.new.success')"
if [ "$old_success_recorded" = "b" ] && [ "$new_success_recorded" = "b2 改過的成功定義" ]; then
  pass "goal：goal_history 記錄變更前後的成功定義"
else
  bad "goal：old='$old_success_recorded' new='$new_success_recorded'"
fi

changed_at_recorded="$(printf '%s' "$last_entry" | jq -r '.changed_at // empty')"
if [ -n "$changed_at_recorded" ]; then
  pass "goal：goal_history 記錄時間戳"
else
  bad "goal：goal_history 缺時間戳"
fi

# ---- 正常情境仍然會觸發續租：不要因為移動位置讓續租整個失效（獨立審
#      查修正，同一節） ----
: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/set-goal.sh" --achieve a3 --success b3 --not-doing c3 --assumption d3 --confirmed >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "set-goal：正常呼叫（守衛全數放行）仍以 0 結束"
else
  bad "set-goal：得到 rc=$rc"
fi
if grep -q 'agent get w3N:p1' "$HERDR_FULL_ARGS"; then
  pass "set-goal：正常呼叫仍會觸發自我續租（agent get），移動位置沒有讓續租失效"
else
  bad "set-goal：正常呼叫沒有觸發自我續租：$(cat "$HERDR_FULL_ARGS")"
fi

# ===== provider 驅動表：kind 白名單 =====
# 這幾條斷言改寫成 if/then/else/fi，不是任務簡報原始給的
# `(...) && pass ... || bad ...` 串接：理由與上面「命名正規化」小節說
# 明的 SC2015 成因相同，判斷式與訊息完全不變。
for k in claude codex agy opencode; do
  if ( hat_assert_supported_kind "$k" ) >/dev/null 2>&1; then
    pass "kind 白名單：$k 放行"
  else
    bad "kind 白名單：$k 被誤拒"
  fi
done

for k in gemini cursor omp mastracode pi; do
  rc=0
  ( hat_assert_supported_kind "$k" ) >/dev/null 2>&1 || rc=$?
  if [ "$rc" -eq 4 ]; then
    pass "kind 白名單：$k 以 4 拒絕"
  else
    bad "kind 白名單：$k 沒被拒（rc=$rc）"
  fi
done

msg="$( ( hat_assert_supported_kind gemini ) 2>&1 || true )"
case "$msg" in
  *claude*codex*agy*opencode*) pass "kind 白名單：錯誤訊息點名支援清單" ;;
  *) bad "kind 白名單：錯誤訊息沒有點名清單：$msg" ;;
esac

# ===== provider 驅動表：保真度分級與啟動框允許清單 =====
if [ "$(hat_kind_fidelity agy)" = "low" ]; then
  pass "保真度：agy 低"
else
  bad "保真度：agy 判錯"
fi

if [ "$(hat_kind_fidelity claude)" = "high" ]; then
  pass "保真度：claude 高"
else
  bad "保真度：claude 判錯"
fi

k="$(hat_approval_allowlist startup_update)"
if [ "$k" = "2" ]; then
  pass "允許清單：startup_update 按 2"
else
  bad "允許清單：得到 '$k'"
fi

rc=0
( hat_approval_allowlist some_unknown_rule ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  pass "允許清單：未知規則名不放行"
else
  bad "允許清單：未知規則名被放行（這會按下沒見過的鍵）"
fi

# ===== launch-worker.sh：八步啟動序列 =====
# 沿用既有已匯出的 AGENT_TEAM_HOME=$T/teamhome、HOME=$T/fakehome、
# HERDR_WORKSPACE_ID=w3N；$REG 沿用「registry 讀寫」小節算出的值，路
# 徑推導不變。
BRIEF="$T/briefing.md"
printf '啟動包初始內容（測試用，實際內容在下面「啟動包複製」測試會被換掉）\n' > "$BRIEF"

# 清掉可能殘留自「registry 讀寫」小節的 inbox/1-w3n-backend.json（那筆
# 記錄只有 .token 沒有 .worker）。就算不清也不會被誤判成這個 worker
# 的 ack（下面 ACK 輪詢比對 .worker 時，缺席的 .worker 恆不等於任何真
# 實名稱），這裡純粹是讓本節的前置狀態一開始就乾淨、不必靠這層推理。
rm -f "$REG"/inbox/*-w3n-backend.json

# ---- 八步序列第 1 步：開工閘門（任務簡報 Step 1 逐字）----
jq '.goal_confirmed = false' "$REG/team.json" > "$T/t" && mv "$T/t" "$REG/team.json"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role backend --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "launch：goal 未確認時擋住"
else
  bad "launch：未確認卻放行（rc=$rc）"
fi
# 還原：後面每一步都假設 goal 已確認，否則全部會卡在這一關。
hat_json_set "$REG/team.json" '.goal_confirmed' 'true'

# ---- 本任務自行補上：team.json 沒有 orchestrator_name 時以 5 結束
#      （任務簡報第 1 步文字明訂「沒有以 5 結束」，但 Step 1-7 沒有排
#      定測試步驟覆蓋這一半）----
saved_team_json="$(cat "$REG/team.json")"
jq 'del(.orchestrator_name)' "$REG/team.json" > "$T/t" && mv "$T/t" "$REG/team.json"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role backend --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "launch：team.json 沒有 orchestrator_name 時以 5 結束"
else
  bad "launch：得到 rc=$rc"
fi
printf '%s' "$saved_team_json" > "$REG/team.json"

# ---- 本任務自行補上：呼叫端用錯的三個防呆（Produces 有列出完整介
#      面，Step 1-7 沒有排定測試步驟覆蓋）----
rc=0; bash "$SCRIPTS/launch-worker.sh" --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "launch：缺 --role 以 2 結束"
else
  bad "launch：得到 rc=$rc"
fi

rc=0; bash "$SCRIPTS/launch-worker.sh" --role argtest --kind gemini --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "launch：不支援的 kind 以 4 結束"
else
  bad "launch：得到 rc=$rc"
fi

rc=0; bash "$SCRIPTS/launch-worker.sh" --role argtest --kind claude --cwd . --briefing-file "$T/no-such-briefing.md" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "launch：--briefing-file 指向不存在的檔案以 2 結束"
else
  bad "launch：得到 rc=$rc"
fi

# ---- 獨立審查修正：自我續租的呼叫位置——本地判斷（含參數解析、
#      --kind／--briefing-file 格式、開工閘門、名稱正規化、原生引數序
#      列化）都做完才續租，用錯參數被擋下時完全不呼叫任何 herdr（見
#      lib/common.sh hat_renew_orchestrator_name 呼叫端一致性）----
HERDR_FULL_ARGS="$T/herdr-full-args-launch-guard"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-renew-position-guard

rc=0; bash "$SCRIPTS/launch-worker.sh" --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "launch：缺 --role 這個本地守衛仍以 2 結束"
else
  bad "launch：得到 rc=$rc"
fi
if grep -Eq 'agent (get|rename)' "$HERDR_FULL_ARGS"; then
  bad "launch：缺 --role 被本地守衛擋下時，仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
else
  pass "launch：缺 --role 被本地守衛擋下時，完全不呼叫任何 herdr（自我續租已移到所有本地判斷之後）"
fi

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role argtest --kind gemini --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "launch：不支援的 kind 這個本地守衛仍以 4 結束"
else
  bad "launch：得到 rc=$rc"
fi
if grep -Eq 'agent (get|rename)' "$HERDR_FULL_ARGS"; then
  bad "launch：不支援的 kind 被本地守衛擋下時，仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
else
  pass "launch：不支援的 kind 被本地守衛擋下時，完全不呼叫任何 herdr"
fi

# ---- Step 2（任務簡報逐字）：tab create 取不到識別碼就不寫 registry ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
[ "$1 $2" = "tab create" ] && { printf '{"result":{}}'; exit 0; }
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-bad-identifiers

before="$(find "$REG/workers" -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l)"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role backend --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
after="$(find "$REG/workers" -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l)"
if [ "$rc" -eq 6 ]; then
  pass "launch：識別碼取不到以 6 結束"
else
  bad "launch：得到 rc=$rc"
fi
if [ "$before" = "$after" ]; then
  pass "launch：識別碼取不到時沒有寫 registry"
else
  bad "launch：寫出了孤兒記錄"
fi

# ---- 本任務自行補上（審查回合 1 覆蓋度缺口）：字面字串 "null" 那個
#      分支要真的被觸發過，不能只靠「空結果物件」永遠只測到空字串那
#      一半 ----
# `jq -r '... // empty'` 對「路徑缺席」與「值真的是 JSON null」都會印
# 出空字串，上面那組斷言測的正是這一半；但若酬載裡的值本身是「字串型
# 別的 null」（值是 "null" 這四個字元組成的字串，不是 JSON null 型
# 別），`// empty` 不會攔下它——只有 JSON null／false 才會被換成
# empty，非空字串（即使內容剛好是 "null"）對 `//` 而言是真值，會原樣
# 印出 "null" 文字。這是另一半分支，任務簡報明講兩種情況各要測一次，
# 已用真實 jq 1.8.2 對三種資料形狀分別實測過此行為。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "tab create") printf '{"result":{"tab":{"tab_id":"null"},"root_pane":{"pane_id":"w3N:p9"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-string-null

before="$(find "$REG/workers" -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l)"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role nulltest --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
after="$(find "$REG/workers" -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l)"
if [ "$rc" -eq 6 ]; then
  pass "launch：識別碼是字面字串 null 時以 6 結束"
else
  bad "launch：得到 rc=$rc"
fi
if [ "$before" = "$after" ]; then
  pass "launch：字面字串 null 的識別碼也沒有寫 registry"
else
  bad "launch：寫出了孤兒記錄"
fi

# ---- 本任務自行補上（審查回合 1 Important）：重試迴圈疊加「識別碼
#      取不到」時，不得留下指向已死 tab 的孤兒記錄，rc=6 的訊息也必
#      須照實反映「這是重試路徑、上一筆記錄已清除」----
# 樁用計數器檔案分辨這是第幾次 tab create：第一次回合法識別碼（讓第 2
# 步通過、第 3 步真的把座標寫進 registry）；agent start 一律失敗（觸
# 發重試，見規格 §6 的重試規則）；第二次 tab create 回一個空的結果物
# 件（重演「重試之後又碰上識別碼取不到」這個組合情境）。
printf '0' > "$T/retry-orphan-count"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
case "\$1 \$2" in
  "tab create")
    n="\$(cat "$T/retry-orphan-count")"
    n=\$((n + 1))
    printf '%s' "\$n" > "$T/retry-orphan-count"
    if [ "\$n" -eq 1 ]; then
      printf '{"result":{"tab":{"tab_id":"w3N:t9"},"root_pane":{"pane_id":"w3N:p9"}}}'
    else
      printf '{"result":{}}'
    fi
    ;;
  "agent start") exit 1 ;;
  "tab close")   printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-retry-orphan

rc=0
msg="$(bash "$SCRIPTS/launch-worker.sh" --role retryorphan --kind claude --cwd . --briefing-file "$BRIEF" 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -eq 6 ]; then
  pass "launch：重試後第二次識別碼取不到仍以 6 結束"
else
  bad "launch：得到 rc=$rc"
fi
if [ ! -e "$REG/workers/w3n-retryorphan.json" ]; then
  pass "launch：重試疊加識別碼取不到時，上一次嘗試留下的孤兒記錄已被清除"
else
  bad "launch：registry 留下了一筆指向已死 tab 的孤兒記錄"
fi
case "$msg" in
  *"未寫入 registry"*)
    bad "launch：這是重試路徑卻仍宣稱「未寫入 registry」，訊息與實際狀態不符"
    ;;
  *"已一併移除"*)
    pass "launch：rc=6 的訊息照實反映「重試路徑、上一筆記錄已清除」"
    ;;
  *)
    bad "launch：訊息內容不如預期：$msg"
    ;;
esac

# ---- 本任務自行補上：入口守衛 hat_assert_workspace 真的接上（Task 15
#      要求接受 target 的八支腳本都必須呼叫它，這裡驗證的是「真的被
#      跑到且真的能擋下」，不是只有函式名出現在檔案裡）----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "tab create") printf '{"result":{"tab":{"tab_id":"other:t9"},"root_pane":{"pane_id":"other:p9"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-workspace-guard

before="$(find "$REG/workers" -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l)"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role wsguard --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
after="$(find "$REG/workers" -maxdepth 1 -type f -name '*.json' 2>/dev/null | wc -l)"
if [ "$rc" -eq 4 ]; then
  pass "launch：新建座標不屬於本 workspace 時以 4 結束（入口守衛真的接上）"
else
  bad "launch：得到 rc=$rc"
fi
if [ "$before" = "$after" ]; then
  pass "launch：workspace 守衛擋下時沒有寫 registry"
else
  bad "launch：workspace 守衛擋下卻仍寫了 registry"
fi

# ---- Step 3（任務簡報逐字，測的是規格 §2.3 那個致命發現）：agent
#      start 成功但 ACK 沒到＝啟動失敗 ----
# 樁把每次呼叫的子指令追加到 $T/herdr-calls（任務簡報 Step 4 就是讀這
#個檔案），這一行是任務簡報 Step 3 給的樁沒有的，是接上 Step 4 斷言
# 的必要補丁。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$T/herdr-calls"
case "\$1 \$2" in
  "tab create")  printf '{"result":{"tab":{"tab_id":"w3N:t9"},"root_pane":{"pane_id":"w3N:p9"}}}' ;;
  "agent start") printf '{"result":{}}' ;;
  "agent get")   printf '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "agent prompt") printf '{"result":{}}' ;;
  "tab close")   printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-ack-timeout

: > "$T/herdr-calls"
rc=0; bash "$SCRIPTS/launch-worker.sh" --role backend --kind claude --cwd . --briefing-file "$BRIEF" --ack-timeout 2 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 8 ]; then
  pass "launch：agent start 成功但無 ACK 仍判失敗"
else
  bad "launch：把假就緒當成功（rc=$rc）"
fi

# ---- Step 4（任務簡報逐字）：啟動失敗會關掉 tab 並重試一次 ----
# 讀的是上面 Step 3 那次呼叫留下的 $T/herdr-calls：一次呼叫內部重試兩
# 次，`tab close` 理應出現兩次。`grep -c` 在零命中時結束碼是 1，套件
# 開頭有 `set -euo pipefail`，裸賦值會觸發 errexit；用 `|| true` 讓賦
# 值本身不受命令本身結束碼影響（`-c` 不論命中與否都會印出數字），沿用
# 檔頭「安全寫法」的既有慣例。
n="$(grep -c 'tab close' "$T/herdr-calls")" || true
if [ "$n" -ge 2 ]; then
  pass "launch：失敗後關 tab 並重試一次"
else
  bad "launch：tab close 只出現 $n 次（應為 2，重試前後各一）"
fi

# ---- Step 5（任務簡報逐字）：blocked 檢查存在 ----
# 樁額外把完整引數追加到 $HERDR_FULL_ARGS（下面 Step 7 要讀），任務簡
# 報 Step 5 的樁沒有這一行，是接上 Step 7 斷言的必要補丁。
HERDR_FULL_ARGS="$T/herdr-full-args"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "tab create")  printf '{"result":{"tab":{"tab_id":"w3N:t9"},"root_pane":{"pane_id":"w3N:p9"}}}' ;;
  "agent get")   printf '{"result":{"agent":{"agent_status":"blocked"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-blocked

: > "$HERDR_CALL_LOG"
# 任務簡報這裡給的原始寫法是裸陳述句（沒有 `|| true`）：這次呼叫必然
# 以非 0 結束（blocked 重試一次仍 blocked，最終 8），套件開頭的
# `set -euo pipefail` 會讓裸陳述句觸發 errexit、整份套件行程被帶走。
# 補上 `|| true`，跟本檔「命令替換/指令之後不得裸讀結束碼」同一條強制
# 寫法背後的理由一致：不guard 過的非 0 結束碼底下藏著 errexit。
bash "$SCRIPTS/launch-worker.sh" --role backend --kind claude --cwd . --briefing-file "$BRIEF" --ack-timeout 2 >/dev/null 2>&1 || true
if grep -q 'agent get' "$HERDR_CALL_LOG"; then
  pass "launch：送啟動包前有查狀態"
else
  bad "launch：跳過了 blocked 檢查"
fi
if grep -q 'agent prompt' "$HERDR_CALL_LOG"; then
  bad "launch：blocked 狀態下仍送出啟動包（第一則會被框吃掉）"
else
  pass "launch：blocked 狀態下不送啟動包"
fi

# ---- Step 6（任務簡報逐字）：啟動包被複製進 registry ----
# 沿用上面 Step 5 裝好的 blocked 樁：這個情境下第 3 步（寫 registry＋
# 複製啟動包）本來就排在第 5 步（blocked 檢查）之前，所以同一個會走到
# blocked 失敗的樁，仍然足以驗證複製有沒有發生。
printf '這是啟動包全文_BRIEFING_MARKER\n' > "$BRIEF"
bash "$SCRIPTS/launch-worker.sh" --role backend --kind claude --cwd . --briefing-file "$BRIEF" --ack-timeout 2 >/dev/null 2>&1 || true
if [ -f "$REG/briefings/w3n-backend.md" ]; then
  pass "launch：啟動包複製進 registry"
else
  bad "launch：啟動包沒有落進 registry（中斷後無法重建派工脈絡）"
fi
if grep -q 'BRIEFING_MARKER' "$REG/briefings/w3n-backend.md" 2>/dev/null; then
  pass "launch：複製的是內容不是路徑"
else
  bad "launch：briefings 檔內容不是啟動包全文"
fi

# ---- Step 7（任務簡報逐字）：--env 五個變數都注入 ----
args="$(grep -m1 'tab create' "$HERDR_FULL_ARGS")" || true
for v in AGENT_TEAM_STATE_DIR AGENT_TEAM_ORCHESTRATOR AGENT_TEAM_SELF AGENT_TEAM_ROLE AGENT_TEAM_SCRIPTS; do
  case "$args" in
    *"$v="*) pass "launch：注入 $v" ;;
    *) bad "launch：沒有注入 $v" ;;
  esac
done

# ---- 本任務自行補上：完整成功路徑（八步全部走完，Step 1-7 完全沒有
#      測到這條唯一會走到 rc=0 的路徑）與 ack_reconciliation 對帳欄位
#      的內容，含 --arg 原生引數直通 ----
# ack 的摘要格式（`worker_id=<id> cwd=<路徑> model=<名稱>`）是本次實作
# 定義的介面，見 launch-worker.sh 檔頭「ACK 摘要格式」一節——規格只說
# ack 要帶這三項，沒有規定怎麼從 report.sh 唯一保證送達的 --summary
# 欄位搭載過來，回報這個落差、由編排端決定要不要回填進 Task 7／
# Task 13 的任務簡報，見任務報告。這裡驗證的是「照這個格式送，對帳邏
# 輯真的解析得出來」，不是驗證 report.sh 本身（那是 Task 7 的職責）。
HERDR_FULL_ARGS="$T/herdr-full-args-success"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "tab create")  printf '{"result":{"tab":{"tab_id":"w3N:t7"},"root_pane":{"pane_id":"w3N:p7"}}}' ;;
  "agent start") printf '{"result":{}}' ;;
  "agent get")   printf '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "agent prompt")
    printf '{"token":"ack","worker":"w3n-success","summary":"worker_id=w3n-success cwd=$REG model=claude-3-test"}' > "$REG/inbox/9-w3n-success.json"
    printf '{"result":{}}'
    ;;
  "tab close")   printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-success

rc=0
out="$(bash "$SCRIPTS/launch-worker.sh" --role success --kind claude --cwd "$REG" --briefing-file "$BRIEF" --ack-timeout 5 --arg --model --arg test-model 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "launch：八步全部走完以 0 結束"
else
  bad "launch：得到 rc=$rc"
fi

# ---- 獨立審查修正：正常情境仍然會觸發續租——不要因為把
#      hat_renew_orchestrator_name 移到所有本地判斷之後，就連正常路
#      徑也不再續租了。目標是 HERDR_PANE_ID（w3N:p1，orchestrator 自己
#      的 pane），跟 Step 5 查 blocked 狀態、目標是新 worker 名稱
#      （w3n-success）的那次 agent get 分得開 ----
if grep -q 'agent get w3N:p1' "$HERDR_FULL_ARGS"; then
  pass "launch：正常成功路徑仍會觸發自我續租（agent get w3N:p1），移動位置沒有讓續租失效"
else
  bad "launch：正常成功路徑沒有觸發自我續租：$(cat "$HERDR_FULL_ARGS")"
fi

expected_out="worker=w3n-success pane=w3N:p7 tab=w3N:t7 ack=ok"
if [ "$out" = "$expected_out" ]; then
  pass "launch：成功輸出格式正確"
else
  bad "launch：輸出格式不如預期：$out（預期：$expected_out）"
fi

held_after="$(jq -r '.held' "$REG/workers/w3n-success.json")"
if [ "$held_after" = "false" ]; then
  pass "launch：成功啟動後持有旗標初值為 false"
else
  bad "launch：held='$held_after'"
fi

wid_match="$(jq -r '.ack_reconciliation.worker_id_match' "$REG/workers/w3n-success.json")"
cwd_match="$(jq -r '.ack_reconciliation.cwd_match' "$REG/workers/w3n-success.json")"
model_reported="$(jq -r '.ack_reconciliation.model_reported' "$REG/workers/w3n-success.json")"
if [ "$wid_match" = "true" ] && [ "$cwd_match" = "true" ] && [ "$model_reported" = "claude-3-test" ]; then
  pass "launch：ack_reconciliation 正確對帳 worker-id／cwd／model"
else
  bad "launch：ack_reconciliation 內容不如預期（worker_id_match=$wid_match cwd_match=$cwd_match model_reported=$model_reported）"
fi

line="$(grep -m1 'agent start' "$HERDR_FULL_ARGS")" || true
case "$line" in
  *"-- --model test-model"*) pass "launch：--arg 原生引數直通到 agent start" ;;
  *) bad "launch：--arg 沒有正確直通：$line" ;;
esac

# ---- 本任務自行補上（缺口二連帶效應）：ACK 摘要帶著 report.sh 現在
#      會加的上行前綴時，第 8 步的對帳仍然正確——launch-worker.sh 解析
#      ack_summary 之前先呼叫 hat_strip_uplink_prefix 去掉前綴（見該檔
#      檔頭「解析前先去掉上行前綴」一節）。這裡的樁直接模擬 report.sh
#      加了前綴之後真正會落進 inbox 記錄的內容（`[[HAT seq=... token=
#      ack worker=...]] worker_id=... cwd=... model=...`），不是呼叫
#      hat_build_uplink_message 現算一份——保持這條斷言獨立於它自己要
#      驗證的那個實作 ----
HERDR_FULL_ARGS="$T/herdr-full-args-prefixed-ack"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "tab create")  printf '{"result":{"tab":{"tab_id":"w3N:t9"},"root_pane":{"pane_id":"w3N:p9"}}}' ;;
  "agent start") printf '{"result":{}}' ;;
  "agent get")   printf '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "agent prompt")
    printf '{"token":"ack","worker":"w3n-prefixedack","summary":"[[HAT seq=41 token=ack worker=w3n-prefixedack]] worker_id=w3n-prefixedack cwd=$REG model=claude-4-prefixed"}' > "$REG/inbox/41-w3n-prefixedack.json"
    printf '{"result":{}}'
    ;;
  "tab close")   printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-success-prefixed-ack

rc=0
bash "$SCRIPTS/launch-worker.sh" --role prefixedack --kind claude --cwd "$REG" --briefing-file "$BRIEF" --ack-timeout 5 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "launch：ACK 摘要帶上行前綴時，啟動仍以 0 結束"
else
  bad "launch：得到 rc=$rc"
fi

pfx_wid_match="$(jq -r '.ack_reconciliation.worker_id_match' "$REG/workers/w3n-prefixedack.json")"
pfx_cwd_match="$(jq -r '.ack_reconciliation.cwd_match' "$REG/workers/w3n-prefixedack.json")"
pfx_model_reported="$(jq -r '.ack_reconciliation.model_reported' "$REG/workers/w3n-prefixedack.json")"
if [ "$pfx_wid_match" = "true" ] && [ "$pfx_cwd_match" = "true" ] && [ "$pfx_model_reported" = "claude-4-prefixed" ]; then
  pass "launch：ACK 摘要帶上行前綴時，對帳仍然正確（前綴沒有干擾 worker_id／cwd／model 的解析）"
else
  bad "launch：對帳被前綴干擾（worker_id_match=$pfx_wid_match cwd_match=$pfx_cwd_match model_reported=$pfx_model_reported）"
fi

# ---- 結構性補強（實測發現上面那條斷言測不出的一個洞，見任務報告）：
#      目前選用的前綴欄位名稱（seq=／token=／worker=）剛好不會撞到
#      worker_id=／cwd=／model= 三個真正的欄位，這代表「拿掉
#      hat_strip_uplink_prefix 這通呼叫」對上面這條端對端斷言而言是零
#      行為差異的變更——已用真的拿掉那通呼叫實測過，上面那條斷言仍然
#      全線通過，抓不到這個回歸。手法沿用任務簡報 Step 3（task-15-
#      brief.md）對 hat_assert_workspace 用過的同一招：函式存在但沒人
#      呼叫，行為測試看不出來，改成結構性檢查——直接確認呼叫點還在原始
#      碼裡。
#
#      這裡不能只 grep 函式名稱本身：檔頭「解析前先去掉上行前綴」一節
#      的說明文字裡也提到這個函式名稱（在反引號裡，不是呼叫語法），若
#      只比對函式名稱，拿掉呼叫、只留下說明文字時這條檢查一樣會誤判通
#      過——這一點也已經實測過。改成比對實際呼叫語法（函式名稱後面緊
#      接空白、雙引號、`$`，即傳一個變數進去），檔頭那句說明文字裡函式
#      名稱後面接的是反引號，不會誤中 ----
if grep -q 'hat_strip_uplink_prefix "\$' "$SCRIPTS/launch-worker.sh"; then
  pass "launch：原始碼裡真的呼叫了 hat_strip_uplink_prefix（不是只有函式存在、沒人呼叫，也不是只在說明文字裡提過名字）"
else
  bad "launch：launch-worker.sh 沒有呼叫 hat_strip_uplink_prefix，上面那條對帳斷言測不出這個回歸"
fi

# ---- 本任務自行補上（審查回合 2 裁決）：兩次都失敗、終局以 8 結束
#      時，不得留下該 worker 的狀態記錄——與審查回合 1「重試疊加識別
#      碼取不到」那條路徑採一致的語意。三種失敗成因（啟動指令失敗、
#      查到被阻擋狀態、等不到 worker 回報而逾時）各測一次，每條都斷言
#      最終以 8 結束、且狀態目錄裡沒有留下該 worker 的記錄。訊息內容
#      （「狀態記錄已移除」與「該名稱仍可用於讀畫面與送按鍵、處理完之
#      後重跑本腳本」兩句話都要在）只在第一條（啟動指令失敗）驗證一
#      次：三種成因共用同一句 hat_die 8 訊息模板，驗證一次即可代表全
#      部三種成因的訊息內容，不必逐條重複驗證同一件事。

# 成因一：agent start 一律失敗（herdr 拒絕，結束碼 1）。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "tab create")  printf '{"result":{"tab":{"tab_id":"w3N:t5"},"root_pane":{"pane_id":"w3N:p5"}}}' ;;
  "agent start") exit 1 ;;
  "tab close")   printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-final-fail-agentstart

rc=0
msg="$(bash "$SCRIPTS/launch-worker.sh" --role startfail --kind claude --cwd . --briefing-file "$BRIEF" 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -eq 8 ]; then
  pass "launch：agent start 一律失敗、兩次都失敗後以 8 結束"
else
  bad "launch：得到 rc=$rc"
fi
if [ ! -e "$REG/workers/w3n-startfail.json" ]; then
  pass "launch：agent start 終局失敗後，狀態記錄已移除"
else
  bad "launch：終局失敗卻留下了指向已死 tab 的狀態記錄"
fi
case "$msg" in
  *"狀態記錄已移除"*) pass "launch：rc=8 訊息明講狀態記錄已移除" ;;
  *) bad "launch：rc=8 訊息沒有明講狀態記錄已移除：$msg" ;;
esac
case "$msg" in
  *"herdr agent read"*"herdr agent send-keys"*"重跑本腳本"*)
    pass "launch：rc=8 訊息仍保留名稱可用於讀畫面／送按鍵／重跑的指引"
    ;;
  *)
    bad "launch：rc=8 訊息漏了名稱可用於讀畫面／送按鍵／重跑的指引：$msg"
    ;;
esac

# 成因二：查到被阻擋狀態（agent_status=blocked）。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "tab create") printf '{"result":{"tab":{"tab_id":"w3N:t6"},"root_pane":{"pane_id":"w3N:p6"}}}' ;;
  "agent get")  printf '{"result":{"agent":{"agent_status":"blocked"}}}' ;;
  "tab close")  printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-final-fail-blocked

rc=0; bash "$SCRIPTS/launch-worker.sh" --role blockedfinal --kind claude --cwd . --briefing-file "$BRIEF" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 8 ]; then
  pass "launch：blocked 兩次都撞上後以 8 結束"
else
  bad "launch：得到 rc=$rc"
fi
if [ ! -e "$REG/workers/w3n-blockedfinal.json" ]; then
  pass "launch：blocked 終局失敗後，狀態記錄已移除"
else
  bad "launch：終局失敗卻留下了指向已死 tab 的狀態記錄"
fi

# 成因三：等不到 worker 回報而逾時（agent start／blocked 檢查都過，
# 送出啟動包後 inbox 裡永遠沒有出現這個 worker 的 ack）。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
case "$1 $2" in
  "tab create")   printf '{"result":{"tab":{"tab_id":"w3N:t8"},"root_pane":{"pane_id":"w3N:p8"}}}' ;;
  "agent start")  printf '{"result":{}}' ;;
  "agent get")    printf '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "agent prompt") printf '{"result":{}}' ;;
  "tab close")    printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-final-fail-acktimeout

rc=0; bash "$SCRIPTS/launch-worker.sh" --role acktimeoutfinal --kind claude --cwd . --briefing-file "$BRIEF" --ack-timeout 2 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 8 ]; then
  pass "launch：ACK 逾時兩次都發生後以 8 結束"
else
  bad "launch：得到 rc=$rc"
fi
if [ ! -e "$REG/workers/w3n-acktimeoutfinal.json" ]; then
  pass "launch：ACK 逾時終局失敗後，狀態記錄已移除"
else
  bad "launch：終局失敗卻留下了指向已死 tab 的狀態記錄"
fi

# ---- 獨立審查 Critical：同名重啟時 .identity_mismatch_since 沒有清
#      空，90 秒緩衝形同虛設 ----
# `hat_normalize_name` 只依 workspace id 與 role 計算名稱，重啟同一個
# role 算出的名字與 worker_file 都跟上一個死掉的 worker 完全相同。這裡
# 先模擬「上一個 worker 死亡時 watchdog.sh 已經寫過 .identity_mismatch_
# since」的殘留狀態（給一個很久以前的 epoch 秒數，代表『已經不符很久
# 了』），再跑一次成功的 launch-worker.sh 重啟同一個 role，斷言第 3 步
# 覆寫座標時把它一併重置成 null——不然新 pane 進 agent start 期間，
# watchdog.sh 第一輪輪詢讀到的仍是這個遠早於 90 秒前的舊時間戳，緩衝在
# 第一輪就被繞過。
printf '{}' > "$REG/workers/w3n-identityreset.json"
hat_json_set "$REG/workers/w3n-identityreset.json" '.identity_mismatch_since' "$(( $(date +%s) - 99999 ))"
HERDR_CALL_LOG="$T/herdr-call-log-launch-identity-reset"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "tab create")  printf '{"result":{"tab":{"tab_id":"w3N:t10"},"root_pane":{"pane_id":"w3N:p10"}}}' ;;
  "agent start") printf '{"result":{}}' ;;
  "agent get")   printf '{"result":{"agent":{"agent_status":"idle"}}}' ;;
  "agent prompt")
    printf '{"token":"ack","worker":"w3n-identityreset","summary":"worker_id=w3n-identityreset cwd=$REG model=claude-3-test"}' > "$REG/inbox/42-w3n-identityreset.json"
    printf '{"result":{}}'
    ;;
  "tab close")   printf '{"result":{}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" launch-identity-mismatch-reset

rc=0
bash "$SCRIPTS/launch-worker.sh" --role identityreset --kind claude --cwd "$REG" --briefing-file "$BRIEF" --ack-timeout 5 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "launch：同名重啟成功以 0 結束"
else
  bad "launch：同名重啟得到 rc=$rc"
fi
mismatch_after="$(jq -r '.identity_mismatch_since // empty' "$REG/workers/w3n-identityreset.json")"
if [ -z "$mismatch_after" ]; then
  pass "launch：重啟覆寫座標時把舊的 .identity_mismatch_since 重置成 null，90 秒緩衝不會被繞過"
else
  bad "launch：重啟後 .identity_mismatch_since 仍是舊值 '$mismatch_after'，90 秒緩衝形同虛設"
fi

# ===== report.sh：worker 上行 =====
# 沿用既有已匯出的 AGENT_TEAM_HOME=$T/teamhome、HOME=$T/fakehome、
# HERDR_WORKSPACE_ID=w3N；$REG 沿用「registry 讀寫」小節算出的值。額外
# 匯出 report.sh 專屬需要的三個環境變數：AGENT_TEAM_STATE_DIR 直接給
# $REG（report.sh 不呼叫 hat_registry_root，見腳本檔頭「序號配發」一
# 節的說明，因此不能靠 AGENT_TEAM_HOME／HERDR_WORKSPACE_ID 間接推導，
# 必須直接給同一個目錄）、AGENT_TEAM_SELF 是這個 worker 的名稱、
# AGENT_TEAM_ORCHESTRATOR 是收件人名稱（樁不檢查這個值，任意取一個）。
export AGENT_TEAM_STATE_DIR="$REG" AGENT_TEAM_SELF="w3n-reporter" AGENT_TEAM_ORCHESTRATOR="w3n-orchestrator"

# 清空 inbox／details／replies 三個目錄：讓本節從乾淨、可預期的狀態開
# 始，與其他小節（registry 讀寫、launch-worker 等）各自在自己開頭清場
# 的既有慣例一致，避免前面小節留下的檔案干擾本節的斷言。
rm -rf "$REG/inbox" "$REG/details" "$REG/replies"
mkdir -p "$REG/inbox" "$REG/details" "$REG/replies"

# hat_last_seq_for_worker <worker>
# 印出 $REG/inbox 底下屬於 <worker> 的所有記錄裡，seq 數值最大的那一
# 個。本節後面幾個「本任務自行補上」的斷言需要「找出我剛剛那次呼叫寫
# 出的是哪一筆」，用數值排序：若改用字典排序（例如 `ls | tail -1`），
# seq 跨過個位數（例如 9 之後到 10）就會失真，"10" 會排在 "2" 前面。本
# 節目前的真實寫入次數還在個位數以內，兩種排序法結果相同，但把「找我
# 自己那一筆」這件事寫成不依賴這個巧合，之後這裡再插入新的斷言也不會
# 悄悄壞掉。修正迴圈第一輪之後，Step 5 本身已經改用 team.json 的
# next_seq 直接預測序號（見下方），不再用 `ls | tail -1`；本函式只給
# 本節自行補上的其餘斷言使用。
hat_last_seq_for_worker() {
  local worker="$1" f base num best=""
  while IFS= read -r -d '' f; do
    base="$(basename "$f")"
    num="${base%%-*}"
    if [ -z "$best" ] || [ "$num" -gt "$best" ]; then
      best="$num"
    fi
  done < <(find "$REG/inbox" -maxdepth 1 -type f -name "*-$worker.json" -print0 2>/dev/null)
  printf '%s\n' "$best"
}

HERDR_CALL_LOG="$T/herdr-call-log-report"
HERDR_FULL_ARGS="$T/herdr-full-args-report"
: > "$HERDR_CALL_LOG"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-uplink

# ---- Step 1（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi）：token 白
#      名單與環境缺席 ----
rc=0; ( unset AGENT_TEAM_STATE_DIR; bash "$SCRIPTS/report.sh" --token fyi --summary x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then
  pass "report：狀態目錄缺席時失敗"
else
  bad "report：環境缺席卻成功"
fi

msg="$( ( unset AGENT_TEAM_STATE_DIR; bash "$SCRIPTS/report.sh" --token fyi --summary x ) 2>&1 || true )"
case "$msg" in
  *--state-dir*) pass "report：錯誤訊息提示備援參數" ;;
  *) bad "report：沒有提示 --state-dir" ;;
esac

rc=0; bash "$SCRIPTS/report.sh" --token 沒事 --summary x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "report：token 白名單外以 2 拒絕"
else
  bad "report：接受了不存在的 token"
fi

# ---- 本任務自行補上：AGENT_TEAM_SELF／AGENT_TEAM_ORCHESTRATOR 缺席
#      （任務簡報 Interfaces 明講從環境讀這兩個變數，Step 1-5 只排了
#      AGENT_TEAM_STATE_DIR 缺席的測試，沒有排這兩個）----
rc=0; ( unset AGENT_TEAM_SELF; bash "$SCRIPTS/report.sh" --token fyi --summary x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "report：AGENT_TEAM_SELF 缺席時以 4 結束"
else
  bad "report：得到 rc=$rc"
fi

rc=0; ( unset AGENT_TEAM_ORCHESTRATOR; bash "$SCRIPTS/report.sh" --token fyi --summary x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "report：AGENT_TEAM_ORCHESTRATOR 缺席時以 4 結束"
else
  bad "report：得到 rc=$rc"
fi

# ---- 本任務（Task 15 整合驗收）自行補上：AGENT_TEAM_SELF 名稱格式驗
#      證真的接上（不是只有 hat_assert_agent_name 這個函式存在——見上方
#      「名稱格式驗證」小節，以及 press-approval.sh 該節同型斷言的既有
#      做法）。這條全域約束是在 report.sh 完成之後才訂下的，本檔原本沒
#      有驗證，Step 4 掃描發現後在本任務補上。----
rc=0; ( AGENT_TEAM_SELF='../evil' bash "$SCRIPTS/report.sh" --token fyi --summary x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "report：AGENT_TEAM_SELF 名稱格式不符時以 2 拒絕"
else
  bad "report：格式不符的 AGENT_TEAM_SELF 被接受（rc=$rc）"
fi

# ---- 本任務自行補上：--state-dir 在環境變數缺席時仍可運作（Produces
#      有列這個參數，Step 1-5 只測了「兩者都沒給」失敗的那一半，沒有測
#      「有給 --state-dir 就能成功」這一半）----
rc=0; ( unset AGENT_TEAM_STATE_DIR; bash "$SCRIPTS/report.sh" --token fyi --summary x --state-dir "$REG" ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：--state-dir 覆寫在環境變數缺席時仍可運作"
else
  bad "report：得到 rc=$rc"
fi

# ---- 本任務自行補上，審查回合二 Critical 1 回歸測試：只給
#      launch-worker.sh 實際會注入的那五個變數（AGENT_TEAM_STATE_DIR／
#      AGENT_TEAM_ORCHESTRATOR／AGENT_TEAM_SELF／AGENT_TEAM_ROLE／
#      AGENT_TEAM_SCRIPTS），完全不設 AGENT_TEAM_HOME，且 cwd 換到跟
#      registry 根無關的目錄，完整跑一次回報流程 ----
# 這條斷言存在的理由，就是防止測試再度靠全域 export 意外對齊：本節開
# 頭到現在，AGENT_TEAM_HOME 一直是「registry 讀寫」小節匯出的
# $T/teamhome，而 $REG 本身也是拿同一個 AGENT_TEAM_HOME 算出來的，兩
# 邊自然對齊——這個對齊只在測試裡成立，真實 worker 環境從來不會有
# AGENT_TEAM_HOME。子殼裡刻意 unset 它、把 cwd 換成 $T 底下一個新目
# 錄，模擬真實 worker 執行時的環境形狀。
diff_cwd="$T/report-diff-cwd"
mkdir -p "$diff_cwd"
rc=0
(
  unset AGENT_TEAM_HOME
  cd "$diff_cwd" || exit 1
  # 改成前綴賦值只套用在這一個指令上（而不是先 export 再另起一行呼
  # 叫）：Task 11 後面的橫向小節重複使用同一批 AGENT_TEAM_* 變數名稱
  # 時，shellcheck 會把這裡的 `export` 誤判成「在子殼裡改了值，後面可
  # 能會被誤以為還留著」（SC2030／SC2031）——前綴賦值的作用範圍在語法
  # 上就是這一個指令，沒有這個疑慮，純粹是為了通過 shellcheck 零警告
  # 的寫法調整，不改變實際行為。
  AGENT_TEAM_ROLE="backend" AGENT_TEAM_SCRIPTS="$SCRIPTS" \
    bash "$SCRIPTS/report.sh" --token fyi --summary '只有五個變數也要能完整回報'
) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：只有五個注入變數、cwd 與 registry 根不同時仍成功回報"
else
  bad "report：得到 rc=$rc（Critical 1 回歸：共用寫入函式又重算了 registry 根）"
fi
five_var_seq="$(hat_last_seq_for_worker w3n-reporter)"
five_var_worker="$(jq -r '.worker' "$REG/inbox/${five_var_seq}-w3n-reporter.json" 2>/dev/null)" || five_var_worker=""
if [ "$five_var_worker" = "w3n-reporter" ]; then
  pass "report：五變數情境下，inbox 記錄六個欄位真的寫進去了（不是裸空物件）"
else
  bad "report：inbox 記錄沒有正確寫入（worker='$five_var_worker'），可能又是裸的 {}"
fi

# ===== Step 2（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi）：working
#      只落檔不投遞 =====
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/report.sh" --token working --summary '這回合沒事' >/dev/null 2>&1
# shellcheck disable=SC2012 # 任務簡報逐字；檔名全由本測試套件自己控制（十進位 seq 加正規化過的 worker 名），不含 ls 處理不了的特殊字元
if [ "$(ls "$REG/inbox" | wc -l)" -ge 1 ]; then
  pass "report：working 有落檔"
else
  bad "report：working 沒落檔"
fi
if grep -q 'agent prompt' "$HERDR_CALL_LOG"; then
  bad "report：working 被投遞上去了（這會淹掉 orchestrator）"
else
  pass "report：working 不投遞"
fi

# ===== Step 3（任務簡報逐字；grep -m1 補上 `|| true`，理由與
#      launch-worker 那節既有的同型寫法相同：找不到相符行時 grep 回非
#      0，裸賦值會被 errexit 帶走整個套件）：投遞不帶握手選項 =====
: > "$HERDR_FULL_ARGS"
bash "$SCRIPTS/report.sh" --token fyi --summary '一則說一聲' >/dev/null 2>&1
line="$(grep -m1 'agent prompt' "$HERDR_FULL_ARGS")" || true
case "$line" in
  *--wait*|*--until*|*--timeout*) bad "report：投遞帶了握手選項，會引入 agent_prompt_stalled 歧義" ;;
  *) pass "report：投遞不帶握手選項" ;;
esac

# ---- 本任務自行補上：正面驗證真的投遞成功（上面那條斷言只驗證「沒
#      有出現壞的選項」，若樁根本沒被叫到，$line 會是空字串，一樣落進
#      「沒有壞選項」那個分支而誤判成功——本節在證明 PATH guard 那段時
#      已經實測到這個弱點：樁真的缺席時，這條字面斷言仍然會判成通過。
#      補這一條，用 .delivery 欄位正面確認樁真的被呼叫且回報成功，讓
#      這個弱點不再是唯一的防線）----
fyi_seq="$(hat_last_seq_for_worker w3n-reporter)"
delivered_status="$(jq -r '.delivery' "$REG/inbox/${fyi_seq}-w3n-reporter.json")"
if [ "$delivered_status" = "delivered" ]; then
  pass "report：fyi 正常投遞成功時，delivery 標成 delivered"
else
  bad "report：delivery 欄位是 '$delivered_status'，投遞可能根本沒有真的執行"
fi

# ===== Step 4（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi；
#      prev_count 由本任務補上初值——任務簡報這裡引用了這個變數卻沒有
#      先賦值，見任務報告）：摘要超長拒絕 =====
# shellcheck disable=SC2012 # 理由同上一個 ls | wc -l：檔名全由本測試套件自己控制
prev_count="$(ls "$REG/inbox" | wc -l)"
long="$(printf 'x%.0s' {1..600})"
rc=0; out="$(bash "$SCRIPTS/report.sh" --token fyi --summary "$long" 2>&1)" || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "report：超長摘要以 2 拒絕"
else
  bad "report：超長摘要沒被拒（rc=$rc）"
fi
case "$out" in
  *--detail-file*) pass "report：錯誤訊息教人用 detail 欄位" ;;
  *) bad "report：錯誤訊息沒有教下一步" ;;
esac
# shellcheck disable=SC2012 # 理由同上：檔名全由本測試套件自己控制
if [ "$(ls "$REG/inbox" | wc -l)" = "$prev_count" ]; then
  pass "report：拒絕時不落檔"
else
  bad "report：拒絕了卻還是落了檔"
fi

# ---- 本任務自行補上，審查回合二 Critical 2 要求加強：ack 一律豁免摘
#      要長度上限，用一個真的超過 500 字元的合法格式字串驗證，不是只
#      測一個本來就在上限內、就算沒有豁免也會通過的短字串（審查者用
#      575 字元的真實案例撞到這個洞：worktree 慣例下的深路徑就會把固
#      定格式推過 500，被拒絕時完全不落檔，比截斷更嚴重）----
long_cwd="/$(printf 'x%.0s' {1..520})"
ack_summary="worker_id=w3n-reporter cwd=$long_cwd model=claude-3-test"
if [ "${#ack_summary}" -le 500 ]; then
  bad "report：測試前提不成立，ack_summary 只有 ${#ack_summary} 字元，沒有真的超過 500"
else
  pass "report：測試前提成立，ack_summary 有 ${#ack_summary} 字元，確實超過 500"
fi
rc=0; bash "$SCRIPTS/report.sh" --token ack --summary "$ack_summary" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：超過 500 字元的 ack 摘要仍被接受（一律豁免，不是提高上限）"
else
  bad "report：ack 摘要被擋下（rc=$rc），對帳會靜默失效"
fi
ack_seq="$(hat_last_seq_for_worker w3n-reporter)"
recorded_ack_summary="$(jq -r '.summary' "$REG/inbox/${ack_seq}-w3n-reporter.json")"
# 本任務加了上行前綴之後，.summary 存的是「前綴 + 原文」，不再是原文
# 本身（見「本任務自行補上（缺口二）」一節）；expected 值改成同樣帶前
# 綴，驗證的仍是同一件事——長內容完整落檔、沒有被截斷或寫壞。
expected_ack_summary="[[HAT seq=$ack_seq token=ack worker=w3n-reporter]] $ack_summary"
if [ "$recorded_ack_summary" = "$expected_ack_summary" ]; then
  pass "report：超長 ack 摘要正常落檔，內容完整未被截斷（含上行前綴）"
else
  bad "report：落檔的摘要與預期不符，可能被截斷或寫壞：$recorded_ack_summary"
fi

# ===== Step 5（修正迴圈第一輪重新產生的簡報逐字；&&/|| 鏈改寫成
#      if/then/else/fi；成功那次呼叫的 out 賦值補上 `|| true`，理由同
#      Step 3）：need-you 阻塞、逾時退場、只認自己這次的 seq =====
start=$(date +%s)
rc=0; bash "$SCRIPTS/report.sh" --token need-you --summary '要定案' --wait-timeout 3 >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [ "$rc" -eq 7 ]; then
  pass "report：need-you 逾時以 7 結束（非失敗）"
else
  bad "report：得到 rc=$rc"
fi
if [ "$elapsed" -ge 3 ]; then
  pass "report：need-you 真的有阻塞等待"
else
  bad "report：沒有等待就返回"
fi

# 回覆放在「本次呼叫配到的那個 seq」底下才算數。
# 先預測下一個序號（team.json 的 next_seq），把回覆先放好，再發問。
next="$(jq -r '.next_seq' "$REG/team.json")"
mkdir -p "$REG/replies/$AGENT_TEAM_SELF"
printf '{"decision":"照 A 案做"}' > "$REG/replies/$AGENT_TEAM_SELF/$next.json"
out="$(bash "$SCRIPTS/report.sh" --token need-you --summary '再問一次' --wait-timeout 5 2>/dev/null)" || true
case "$out" in
  *照\ A\ 案做*) pass "report：取回本次 seq 的定案內容並印出" ;;
  *) bad "report：沒有印出定案內容" ;;
esac

# 舊 seq 底下的回覆不得滿足新的一次發問——這條是防「第二個問題收到第一
# 個問題的答案」的回歸測試（修正迴圈第一輪的核心裁決）。
stale="$(jq -r '.next_seq' "$REG/team.json")"
printf '{"decision":"這是上一題的答案"}' > "$REG/replies/$AGENT_TEAM_SELF/$stale.json"
bash "$SCRIPTS/report.sh" --token need-you --summary '第一題' --wait-timeout 3 >/dev/null 2>&1 || true
rc=0; out2="$(bash "$SCRIPTS/report.sh" --token need-you --summary '第二題' --wait-timeout 3 2>/dev/null)" || rc=$?
if [ "$rc" -eq 7 ]; then
  pass "report：舊 seq 的回覆不會被新的一次發問取走"
else
  bad "report：第二題收到了上一題的答案（rc=$rc out='$out2'）"
fi

# ---- 本任務自行補上：--detail-file 落檔進 details/、inbox 記錄的
#      detail_path 指向該檔（任務簡報 Produces 明講「落檔到 inbox/ 與
#      details/」，Step 1-5 沒有排測試涵蓋 details/ 這一半）----
detail_src="$T/report-detail.txt"
printf '完整細節內容_DETAIL_MARKER\n' > "$detail_src"
bash "$SCRIPTS/report.sh" --token fyi --summary '含細節的一則' --detail-file "$detail_src" >/dev/null 2>&1
detail_seq="$(hat_last_seq_for_worker w3n-reporter)"
detail_dest="$REG/details/${detail_seq}-w3n-reporter.txt"
if grep -q 'DETAIL_MARKER' "$detail_dest" 2>/dev/null; then
  pass "report：--detail-file 落檔進 details/"
else
  bad "report：details/ 底下找不到細節內容"
fi
recorded_detail_path="$(jq -r '.detail_path' "$REG/inbox/${detail_seq}-w3n-reporter.json")"
if [ "$recorded_detail_path" = "$detail_dest" ]; then
  pass "report：inbox 記錄的 detail_path 指向該檔"
else
  bad "report：detail_path 記錄的是 '$recorded_detail_path'，預期 '$detail_dest'"
fi

# ---- 本任務自行補上：--locator 寫進 inbox 記錄（任務簡報 Produces 有
#      列這個參數，Step 1-5 沒有排測試涵蓋）----
bash "$SCRIPTS/report.sh" --token delivered --summary '產物可以拿去用了' --locator "https://example.invalid/pr/1" >/dev/null 2>&1
locator_seq="$(hat_last_seq_for_worker w3n-reporter)"
recorded_locator="$(jq -r '.locator' "$REG/inbox/${locator_seq}-w3n-reporter.json")"
if [ "$recorded_locator" = "https://example.invalid/pr/1" ]; then
  pass "report：--locator 寫進 inbox 記錄"
else
  bad "report：locator 記錄的是 '$recorded_locator'"
fi

# ---- 本任務自行補上：投遞被 agent_blocked 拒絕時不是本腳本的失敗
#      （這個判斷已由編排端在修正迴圈第一輪裁決採納，並加了一項要
#      求：必須在 stdout 印一行「已記錄、投遞延後」，見下方第三條斷
#      言。任務簡報的 5 個測試步驟沒有排這個分支，補上避免它完全沒有
#      自動化斷言盯著）----
# 這裡改成會記錄呼叫的樁（原本是不記錄的 'STUB' 單引號版本）：下面新
# 增的「agent_blocked 不呼叫 tab rename」斷言需要看得到有沒有多打一次
# tab rename。
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
printf '{"error":{"code":"agent_blocked","message":"blocked"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-blocked-delivery

rc=0; out="$(bash "$SCRIPTS/report.sh" --token fyi --summary '對方卡住時的一則' 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：投遞被 agent_blocked 拒絕時，仍以 0 結束（不是本腳本的失敗）"
else
  bad "report：得到 rc=$rc"
fi
blocked_seq="$(hat_last_seq_for_worker w3n-reporter)"
delivery_status="$(jq -r '.delivery' "$REG/inbox/${blocked_seq}-w3n-reporter.json")"
if [ "$delivery_status" = "blocked" ]; then
  pass "report：投遞被拒絕時，inbox 記錄的 delivery 標成 blocked"
else
  bad "report：delivery 欄位是 '$delivery_status'"
fi
case "$out" in
  *已記錄*投遞延後*) pass "report：投遞延後時 stdout 印出提示，不完全靜默" ;;
  *) bad "report：投遞延後卻沒有印出提示，worker 會誤以為已送達：'$out'" ;;
esac

# ---- 本任務自行補上：投遞延後提示明講看門狗自動重投的前提是 orchestrator
#      要先離開 blocked，且沒有任何機制會讓它自己離開，需要有人去處理
#      那個框（修正迴圈：舊訊息「看門狗會另行重試投遞」暗示不用做任何
#      事）----
case "$out" in
  *"沒有任何機制"*"自己離開"*) pass "report：投遞延後提示明講沒有機制會讓它自己離開 blocked，需要人去處理" ;;
  *) bad "report：投遞延後提示仍可能暗示不用做任何事：$out" ;;
esac
case "$out" in
  *"另行重試投遞"*) bad "report：投遞延後提示還在用舊的『另行重試投遞』說法：$out" ;;
  *) pass "report：投遞延後提示不再用舊的『另行重試投遞』說法" ;;
esac

# ---- 本任務自行補上：agent_blocked 這個既有分支只驗證過訊息內容，沒
#      有驗證「不觸發拉警報」——拉警報是新分類（agent_not_found）才做
#      的事，agent_blocked 沿用修正前就有的行為，不該連帶多打一次
#      tab rename ----
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "report：agent_blocked 時不該呼叫 tab rename，卻呼叫了：$(cat "$HERDR_CALL_LOG")"
else
  pass "report：agent_blocked 時不呼叫 tab rename（沿用既有核准框行為，不觸發拉警報）"
fi

# ---- 本任務自行補上：投遞失敗且 error.code=agent_not_found 時，走
#      「orchestrator 名稱已消失」這條新分類——delivery 標成
#      orchestrator_lost、印出的提示不再誤導成核准框、並呼叫
#      hat_alert_orchestrator_tab 拉警報（見 report.sh 檔頭「投遞失敗不
#      是本腳本的失敗」一節第二種分類、lib/common.sh
#      hat_alert_orchestrator_tab 檔頭；規格「設計項目三、四」）----
hat_json_set "$REG/team.json" '.orchestrator_tab' '"w3N:t1"'
hat_json_set "$REG/team.json" '.orchestrator_tab_label' '"[1] Orchestrator"'
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent prompt")
    printf '{"error":{"code":"agent_not_found","message":"agent 不存在"}}' >&2
    exit 1
    ;;
  "tab get")
    printf '{"result":{"tab":{"label":"[1] Orchestrator","tab_id":"w3N:t1"}}}'
    exit 0
    ;;
  *)
    printf '{"result":{}}'
    exit 0
    ;;
esac
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-agent-not-found

rc=0; out="$(bash "$SCRIPTS/report.sh" --token fyi --summary 'orchestrator 名稱消失時的一則' 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：投遞被 agent_not_found 拒絕時，仍以 0 結束"
else
  bad "report：得到 rc=$rc"
fi
not_found_seq="$(hat_last_seq_for_worker w3n-reporter)"
not_found_delivery="$(jq -r '.delivery' "$REG/inbox/${not_found_seq}-w3n-reporter.json")"
if [ "$not_found_delivery" = "orchestrator_lost" ]; then
  pass "report：agent_not_found 時，inbox 記錄的 delivery 標成 orchestrator_lost"
else
  bad "report：delivery 欄位是 '$not_found_delivery'"
fi
case "$out" in
  *核准框*) bad "report：agent_not_found 的提示不該提核准框，卻印了：$out" ;;
  *) pass "report：agent_not_found 的提示不含核准框字樣" ;;
esac
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  pass "report：agent_not_found 時呼叫 tab rename 拉警報"
else
  bad "report：agent_not_found 時沒有呼叫 tab rename，log=$(cat "$HERDR_CALL_LOG")"
fi

# ---- tab 目前的 label 已經帶警示前綴：冪等，不重複呼叫 tab rename
#      ----
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent prompt")
    printf '{"error":{"code":"agent_not_found","message":"agent 不存在"}}' >&2
    exit 1
    ;;
  "tab get")
    printf '{"result":{"tab":{"label":"🚨 ORCHESTRATOR NAME LOST: [1] Orchestrator","tab_id":"w3N:t1"}}}'
    exit 0
    ;;
  *)
    printf '{"result":{}}'
    exit 0
    ;;
esac
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-agent-not-found-already-alerted

bash "$SCRIPTS/report.sh" --token fyi --summary '已經警示過的一則' >/dev/null 2>&1
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "report：tab label 已經帶警示前綴，卻還是重複呼叫 tab rename：$(cat "$HERDR_CALL_LOG")"
else
  pass "report：tab label 已經帶警示前綴時不重複呼叫 tab rename"
fi

# ---- team.json 缺 .orchestrator_tab_label（舊 registry，尚未走過
#      team-init.sh 記錄那段）：不查也不改 tab，仍以 0 結束、delivery
#      仍標成 orchestrator_lost ----
jq 'del(.orchestrator_tab_label)' "$REG/team.json" > "$T/t" && mv "$T/t" "$REG/team.json"
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent prompt" ]; then
  printf '{"error":{"code":"agent_not_found","message":"agent 不存在"}}' >&2
  exit 1
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-agent-not-found-missing-tab-fields

rc=0; bash "$SCRIPTS/report.sh" --token fyi --summary '缺 tab 欄位時的一則' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：agent_not_found 且 team.json 缺 tab 欄位時，仍以 0 結束"
else
  bad "report：得到 rc=$rc"
fi
missing_seq="$(hat_last_seq_for_worker w3n-reporter)"
missing_delivery="$(jq -r '.delivery' "$REG/inbox/${missing_seq}-w3n-reporter.json")"
if [ "$missing_delivery" = "orchestrator_lost" ]; then
  pass "report：缺 tab 欄位時，delivery 仍標成 orchestrator_lost"
else
  bad "report：delivery 欄位是 '$missing_delivery'"
fi
if grep -q 'tab rename\|tab get' "$HERDR_CALL_LOG"; then
  bad "report：team.json 缺 .orchestrator_tab_label 卻還是查／改了 tab：$(cat "$HERDR_CALL_LOG")"
else
  pass "report：team.json 缺 .orchestrator_tab_label 時不呼叫 tab get／tab rename"
fi

# ---- 本任務自行補上：agent_not_found／agent_blocked 以外的其他 herdr
#      拒絕，跟 agent_blocked 共用同一個 blocked 桶，但訊息要帶出實際
#      的 error.code，不是核准框訊息（見 report.sh 檔頭「投遞失敗不是
#      本腳本的失敗」一節第三種分類）----
: > "$HERDR_CALL_LOG"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent prompt" ]; then
  printf '{"error":{"code":"agent_teapot","message":"未知錯誤"}}' >&2
  exit 1
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-unknown-error-code

rc=0; out="$(bash "$SCRIPTS/report.sh" --token fyi --summary '未知錯誤碼時的一則' 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "report：投遞被未知錯誤碼拒絕時，仍以 0 結束"
else
  bad "report：得到 rc=$rc"
fi
other_seq="$(hat_last_seq_for_worker w3n-reporter)"
other_delivery="$(jq -r '.delivery' "$REG/inbox/${other_seq}-w3n-reporter.json")"
if [ "$other_delivery" = "blocked" ]; then
  pass "report：未知錯誤碼時，delivery 仍標成 blocked（沿用既有分桶）"
else
  bad "report：delivery 欄位是 '$other_delivery'"
fi
case "$out" in
  *agent_teapot*) pass "report：未知錯誤碼的提示帶出實際的 error.code" ;;
  *) bad "report：提示沒有帶出實際錯誤碼：$out" ;;
esac
case "$out" in
  *核准框*) bad "report：未知錯誤碼卻印出核准框訊息：$out" ;;
  *) pass "report：未知錯誤碼的提示不是核准框訊息" ;;
esac
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "report：未知錯誤碼不該觸發拉警報，卻呼叫了 tab rename"
else
  pass "report：未知錯誤碼不觸發拉警報（不呼叫 tab rename）"
fi

# ---- 本任務自行補上（缺口二）：轉發給 orchestrator 的訊息帶機器可讀
#      前綴（序號／token／發訊 worker），上層不必再靠掃 inbox 目錄猜
#      序號。恢復成一個正常會投遞成功的樁（上一段用的是 agent_blocked
#      樁）----
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" report-uplink-prefix

# next_seq 先讀出來預測這次呼叫會配到的序號（手法同 Step 5 need-you
# 小節「先預測下一個序號」）。
predicted_seq="$(jq -r '.next_seq' "$REG/team.json")"
bash "$SCRIPTS/report.sh" --token fyi --summary '這是一則機器可讀前綴測試摘要' >/dev/null 2>&1
prefix_line="$(grep -m1 'agent prompt' "$HERDR_FULL_ARGS")" || true
case "$prefix_line" in
  *"[[HAT seq=$predicted_seq token=fyi worker=w3n-reporter]] 這是一則機器可讀前綴測試摘要")
    pass "report：轉發給 orchestrator 的訊息帶機器可讀前綴（序號／token／worker），且正文緊接在後、沒有混在一起"
    ;;
  *)
    bad "report：轉發訊息沒有帶預期的前綴：$prefix_line"
    ;;
esac

# 正面驗證「上層能從轉發訊息取出序號」：不是只驗證子字串存在，而是真
# 的用一段獨立於 hat_build_uplink_message 本身的擷取邏輯（sed）把序號
# 抓出來，證明這是一段可以被程式化解析的前綴，不是巧合對上的文字。
extracted_seq="$(printf '%s' "$prefix_line" | sed -n 's/.*\[\[HAT seq=\([0-9]\{1,\}\) .*/\1/p')"
if [ "$extracted_seq" = "$predicted_seq" ]; then
  pass "report：上層能從轉發訊息裡取出這一則的 inbox 序號"
else
  bad "report：從轉發訊息取出的序號是 '$extracted_seq'，預期 '$predicted_seq'"
fi

# .summary 存的必須是同一份含前綴的內容（不是另開欄位存前綴、.summary
# 保留原文）：watchdog.sh 補投 blocked 訊息時讀的正是這個欄位，兩者不
# 一致的話，補投出去的訊息就會漏掉前綴。用去掉已知的
# "agent prompt w3n-orchestrator " 前三個位置引數之後剩下的內容，跟
# .summary 逐字比對。
prefix_seq="$(hat_last_seq_for_worker w3n-reporter)"
recorded_prefixed_summary="$(jq -r '.summary' "$REG/inbox/${prefix_seq}-w3n-reporter.json")"
delivered_message="${prefix_line#agent prompt w3n-orchestrator }"
if [ "$recorded_prefixed_summary" = "$delivered_message" ]; then
  pass "report：inbox 記錄的 .summary 與實際轉發的內容一致（watchdog.sh 補投時讀到的也會帶著同一個前綴）"
else
  bad "report：.summary='$recorded_prefixed_summary' 與轉發內容='$delivered_message' 不一致"
fi

# working 從不投遞，orchestrator 永遠看不到這一則，加前綴沒有服務對
# 象：.summary 應該維持呼叫端給的原文，不带前綴。
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/report.sh" --token working --summary '純文字不該被加前綴' >/dev/null 2>&1
working_seq="$(hat_last_seq_for_worker w3n-reporter)"
recorded_working_summary="$(jq -r '.summary' "$REG/inbox/${working_seq}-w3n-reporter.json")"
if [ "$recorded_working_summary" = "純文字不該被加前綴" ]; then
  pass "report：working 這個 token 從不投遞，.summary 維持原文，不加前綴"
else
  bad "report：working 的 .summary 被改成了 '$recorded_working_summary'"
fi

# ===== instruct.sh：下行、持有旗標、待補送 =====
# 沿用既有已匯出的 AGENT_TEAM_HOME=$T/teamhome、HOME=$T/fakehome、
# HERDR_WORKSPACE_ID=w3N；$REG 沿用「registry 讀寫」小節算出的值，路徑
# 推導不變。report.sh 小節匯出的 AGENT_TEAM_STATE_DIR／AGENT_TEAM_SELF／
# AGENT_TEAM_ORCHESTRATOR 三個環境變數留著不影響本節：instruct.sh 是
# orchestrator 端腳本，只靠 AGENT_TEAM_HOME／HERDR_WORKSPACE_ID 推導路
# 徑，不讀那三個 worker 端專屬的變數。
#
# ---- 本任務自行補上的前置設定 ----
# $REG/workers/w3n-backend.json 在「launch-worker.sh：八步啟動序列」小
# 節最後一次呼叫（role=backend，兩次嘗試皆 blocked）已被該腳本自己移除
# （見 launch-worker.sh「兩次都失敗，終局升級給人：不留下這筆狀態記
# 錄」一節）。這裡重新建一份最小可用的 worker 記錄：pane_id 給一個屬於
# 本 workspace 的座標（w3N:p2，格式沿用「workspace 守衛」小節已驗證過
# 的真實格式），held 給初值 false，模擬 launch-worker.sh 正常啟動完成
# 後的狀態。
printf '{"pane_id":"w3N:p2","held":false}' > "$REG/workers/w3n-backend.json"

HERDR_FULL_ARGS="$T/herdr-full-args-instruct"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-hold-flag

# ---- Step 1（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi，理由同前
#      面各節「命名正規化」小節開頭的說明）：送完放掉持有旗標 ----
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '繼續' >/dev/null 2>&1
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "false" ]; then
  pass "instruct：送完放掉持有旗標"
else
  bad "instruct：持有旗標沒放掉"
fi

# ---- Step 2（任務簡報逐字；grep -m1 補上 `|| true`，理由同 report.sh
#      「投遞不帶握手選項」一節同型寫法）：不帶握手選項 ----
line="$(grep -m1 'agent prompt' "$HERDR_FULL_ARGS")" || true
case "$line" in
  *--wait* | *--until*) bad "instruct：帶了握手選項（對做事中的對象必然逾時誤判）" ;;
  *) pass "instruct：不帶握手選項" ;;
esac

# ---- 本任務自行補上：正面驗證真的投遞成功且內容正確（上面那條斷言只
#      驗證「沒有出現壞的選項」，若樁根本沒被叫到，$line 會是空字串，
#      一樣落進「沒有壞選項」那個分支而誤判成功——report.sh「投遞不帶握
#      手選項」旁已經記錄過這個弱點，這裡補同一種正面確認）----
case "$line" in
  *"w3n-backend"*"繼續"*) pass "instruct：投遞目標與文字內容正確" ;;
  *) bad "instruct：投遞內容不如預期：$line" ;;
esac

# ---- Step 3（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi）：blocked
#      時進待補送清單 ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"error":{"code":"agent_blocked","message":"blocked"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-blocked

rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text 'goal 更新' --kind goal-update >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 7 ]; then
  pass "instruct：blocked 以 7 結束（待補送，非失敗）"
else
  bad "instruct：得到 rc=$rc"
fi
n="$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")"
if [ "$n" -ge 1 ]; then
  pass "instruct：blocked 的訊息進了待補送清單"
else
  bad "instruct：待補送清單是空的（這則會永遠消失）"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "false" ]; then
  pass "instruct：blocked 時也放掉持有旗標"
else
  bad "instruct：持有旗標卡在 true"
fi

# ---- 本任務自行補上：待補送清單的內容真的可用（上面只驗證了筆數，
#      Task 12 的看門狗要靠這筆記錄的 .text／.kind 兩個欄位補投，筆數
#      對但內容是空物件一樣沒用）----
entry="$(jq -c '.pending_resend[-1]' "$REG/workers/w3n-backend.json")"
entry_text="$(printf '%s' "$entry" | jq -r '.text')"
entry_kind="$(printf '%s' "$entry" | jq -r '.kind')"
if [ "$entry_text" = "goal 更新" ] && [ "$entry_kind" = "goal-update" ]; then
  pass "instruct：待補送清單記錄 text 與 kind，供 Task 12 補投使用"
else
  bad "instruct：待補送記錄內容不對，text='$entry_text' kind='$entry_kind'"
fi

# ---- 本任務自行補上：--to／--text／--text-file／--kind 的基本用錯與白
#      名單（Produces 有列這幾個參數，Step 1-4 只涵蓋成功與 blocked 兩
#      條路徑，缺 --to、text/text-file 擇一、kind 白名單三類用錯完全沒
#      有測試涵蓋）----
rc=0; bash "$SCRIPTS/instruct.sh" --text x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "instruct：缺 --to 以 2 結束"
else
  bad "instruct：得到 rc=$rc"
fi

# ---- 本任務（Task 15 整合驗收）自行補上：--to 名稱格式驗證真的接上
#      （不是只有 hat_assert_agent_name 這個函式存在——見上方「名稱格式
#      驗證」小節，以及 press-approval.sh 該節同型斷言的既有做法）。這
#      條全域約束是在 instruct.sh 完成之後才訂下的，本檔原本沒有驗證，
#      Step 4 掃描發現後在本任務補上。----
rc=0; bash "$SCRIPTS/instruct.sh" --to '../evil' --text x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "instruct：--to 名稱格式不符時以 2 拒絕"
else
  bad "instruct：格式不符的 --to 被接受（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "instruct：--text／--text-file 都沒給以 2 結束"
else
  bad "instruct：得到 rc=$rc"
fi

text_file_src="$T/instruct-text-file.txt"
printf '照 B 案' > "$text_file_src"
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text x --text-file "$text_file_src" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "instruct：--text／--text-file 同時給以 2 結束"
else
  bad "instruct：得到 rc=$rc"
fi

rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text x --kind no-such-kind >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "instruct：--kind 白名單外以 2 拒絕"
else
  bad "instruct：接受了不存在的 kind（rc=$rc）"
fi

# ---- 本任務自行補上：--text-file 真的讀取檔案內容送出（成功路徑，
#      Step 1-4 只用過 --text，沒有排過 --text-file）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-text-file

: > "$HERDR_FULL_ARGS"
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text-file "$text_file_src" >/dev/null 2>&1
line="$(grep -m1 'agent prompt' "$HERDR_FULL_ARGS")" || true
case "$line" in
  *"照 B 案"*) pass "instruct：--text-file 讀取檔案內容送出" ;;
  *) bad "instruct：--text-file 內容沒有送出：$line" ;;
esac

# ---- 本任務自行補上：--kind 不給時有預設值，仍可正常運作（Produces
#      把 --kind 列成選填，預設值本身沒有任何步驟涵蓋）----
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '不給 kind 也要能送' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "instruct：--kind 不給時仍以預設值成功送出"
else
  bad "instruct：得到 rc=$rc"
fi

# ---- 本任務自行補上：入口守衛 hat_assert_workspace 真的接上（Task 15
#      要求本腳本是需要這道守衛的八支之一；比照 launch-worker.sh 該節
#      同型斷言的既有做法，驗證「真的被跑到且真的能擋下」，不是只有函
#      式名出現在檔案裡）----
printf '{"pane_id":"other:p9","held":false}' > "$REG/workers/w3n-otherws.json"
: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-otherws --text x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "instruct：workspace 守衛擋下不屬於本 workspace 的 worker"
else
  bad "instruct：得到 rc=$rc"
fi
if [ -s "$HERDR_FULL_ARGS" ]; then
  bad "instruct：workspace 守衛擋下時仍送出了訊息"
else
  pass "instruct：workspace 守衛擋下時確認沒有送出任何訊息"
fi

# ---- Step 4（任務簡報逐字）：--reply-to 同時寫回覆與標記已處理 ----
# 本任務自行補上的前置設定：--reply-to 指名的 inbox 記錄必須已存在（模
# 擬 w3n-backend 稍早用 report.sh --token need-you 送出過 seq=7 那一
# 則，處於尚未處理狀態），否則沒有東西可標記——任務簡報這一步沒有安排
# 建立這筆記錄，見任務報告。
mkdir -p "$REG/inbox"
printf '{"token":"need-you","worker":"w3n-backend","summary":"要不要照 A 案","processed_at":null}' \
  > "$REG/inbox/7-w3n-backend.json"

bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '照 A 案' --reply-to 7 >/dev/null 2>&1
if [ -f "$REG/replies/w3n-backend/7.json" ]; then
  pass "instruct：寫出定案回覆"
else
  bad "instruct：沒有寫回覆檔"
fi
p="$(jq -r '.processed_at' "$REG"/inbox/7-*.json)"
if [ "$p" != "null" ]; then
  pass "instruct：順手標記該則已處理"
else
  bad "instruct：inbox 那則沒被標記（中斷恢復會重複處理）"
fi

# ---- 本任務自行補上：回覆檔的內容真的是這次送出的文字，以及
#      --reply-to 指名不存在的 inbox 記錄時以 5 結束（registry 缺漏）----
recorded_decision="$(jq -r '.decision' "$REG/replies/w3n-backend/7.json")"
if [ "$recorded_decision" = "照 A 案" ]; then
  pass "instruct：回覆檔內容是這次送出的文字"
else
  bad "instruct：回覆檔內容是 '$recorded_decision'"
fi

rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text x --reply-to 999 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "instruct：--reply-to 指名不存在的 inbox 記錄以 5 結束"
else
  bad "instruct：得到 rc=$rc"
fi

# ---- 本任務自行補上：--reply-to 指名的記錄必須是一筆還沒被回覆的定
#      案請求，不是隨便一筆同名檔案（獨立審查抓到的問題：--reply-to
#      原本只檢查檔案存不存在，不驗證 token 或 processed_at；看門狗升
#      級落的 inbox 記錄檔名形狀完全一樣，拿升級的序號去回覆會通過檢
#      查、以 0 結束，被標成已處理的卻是升級記錄本身，真正該回覆的
#      need-you 永遠停在未處理，自動推進、停滯偵測與 shutdown-worker.sh
#      的關閉都會被同一筆卡住）----

# 模擬看門狗升級落的一筆 inbox 記錄：token=fyi，不是 need-you。
printf '{"token":"fyi","worker":"w3n-backend","summary":"worker=w3n-backend 有一則你還沒回的定案請求","processed_at":null}' \
  > "$REG/inbox/61-w3n-backend.json"
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '照 A 案' --reply-to 61 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "instruct：--reply-to 指名一筆 token 不是 need-you 的記錄（例如升級的 fyi）以 5 結束"
else
  bad "instruct：得到 rc=$rc——拿升級的序號去回覆不該通過"
fi
if [ -f "$REG/replies/w3n-backend/61.json" ]; then
  bad "instruct：驗證不過卻還是寫出了回覆檔"
else
  pass "instruct：驗證不過時沒有寫出回覆檔"
fi
if [ "$(jq -r '.processed_at' "$REG/inbox/61-w3n-backend.json")" = "null" ]; then
  pass "instruct：驗證不過時，那筆 fyi 記錄的 processed_at 沒被改動"
else
  bad "instruct：驗證不過卻把 fyi 記錄標成已處理，真正該回覆的 need-you 仍然永遠是未處理"
fi
rm -f "$REG/inbox/61-w3n-backend.json"

# 已經被回覆過的 need-you（processed_at 不是 null）也不該再被當成合法
# 目標，避免同一筆被回覆兩次、或序號打錯打到舊的那一筆。
printf '{"token":"need-you","worker":"w3n-backend","summary":"要不要照 A 案","processed_at":"2020-01-01T00:00:00Z"}' \
  > "$REG/inbox/62-w3n-backend.json"
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '照 A 案' --reply-to 62 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "instruct：--reply-to 指名一筆已經處理過的 need-you 記錄以 5 結束"
else
  bad "instruct：得到 rc=$rc——已回覆過的記錄不該再被當成合法目標"
fi
if [ -f "$REG/replies/w3n-backend/62.json" ]; then
  bad "instruct：對已處理過的記錄驗證不過卻還是寫出了回覆檔"
else
  pass "instruct：對已處理過的記錄驗證不過時沒有寫出回覆檔"
fi
rm -f "$REG/inbox/62-w3n-backend.json"

# ---- 本任務自行補上：agent_blocked 以外的其他 herdr 拒絕，也要放掉持
#      有旗標，但不得進待補送清單（見 instruct.sh 檔頭「blocked 是待補
#      送」一節：只有 agent_blocked 才是待補送，其餘拒絕是真正的失敗，
#      進待補送清單只會讓看門狗永遠補投一個根本送不到的目標）----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"error":{"code":"agent_not_found","message":"no such agent"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-other-rejection

prev_pending="$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")"
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 6 ]; then
  pass "instruct：agent_blocked 以外的 herdr 拒絕以 6 結束"
else
  bad "instruct：得到 rc=$rc"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "false" ]; then
  pass "instruct：非 blocked 拒絕時也放掉持有旗標"
else
  bad "instruct：持有旗標卡在 true"
fi
new_pending="$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")"
if [ "$new_pending" = "$prev_pending" ]; then
  pass "instruct：非 blocked 拒絕不進待補送清單（那個目標可能根本不存在，補投永遠不會成功）"
else
  bad "instruct：待補送清單被非 blocked 的拒絕污染了（$prev_pending → $new_pending）"
fi

# ---- 修正迴圈第一輪：.pending_resend 併發改動不得掉資料 ----
# .pending_resend 有兩個寫入端（本腳本在收件方 blocked 時加入、看門狗
# Task 12 補投成功後移除），若用「shell 端把陣列讀出來、改完再寫回」
# 實作，兩次獨立加鎖呼叫中間的空窗就是另一個寫入端插進來、悄悄掉一筆
# 待補送的地方（見 instruct.sh 檔頭「.pending_resend 有兩個寫入端」一
# 節與 progress.md Ruling T8-a）。Task 12 尚未實作，這裡用一個同樣走
# 「單一加鎖 jq 轉換」寫法的最小移除函式站台，模擬看門狗未來的移除
# 端，跟本腳本的加入端對同一個 worker 檔案相反方向併發改動，驗證併發
# 下不掉資料。
#
# 手法：先在陣列裡塞 K 筆「victim-<i>」種子記錄，K 個併發背景行程各自
# 移除一筆指定的 victim；同時 K 個併發背景行程各自呼叫 instruct.sh 加
# 入一筆「add-<i>」記錄（樁固定回 agent_blocked，保證進清單）。全部跑
# 完後斷言：(a) .pending_resend 仍是合法 JSON 陣列，(b) K 筆 victim 全
# 部被移除、一筆都不剩，(c) K 筆 add-<i> 全部都在、一筆都不少，(d) 陣
# 列總長度剛好等於 K。任一項不成立就是「shell 端讀出陣列改完寫回」那
# 種空窗漏洞重現：加入端用讀到的舊快照寫回，會蓋掉移除端剛做的移除
#（victim 復活）；反過來則是剛加入的那一則被移除端的舊快照寫回蓋掉
#（add 憑空消失）。K=20 是小規模但足以在跑輸的實作上顯出差異；固定寫
# 法（本腳本已改用 hat_append_pending_resend）理論上讓這裡沒有空窗，
# 所以這條斷言對修好之後的實作應該是確定性通過，不是機率性通過。
hat_test_remove_pending_resend_victim() {
  local file="$1" victim="$2"
  local lock_fd tmp
  lock_fd=""
  exec {lock_fd}>"${file}.lock"
  flock -x "$lock_fd"
  tmp="$(mktemp "${file}.XXXXXX")"
  jq --arg v "$victim" \
    '.pending_resend = ((.pending_resend // []) | map(select(.text != $v)))' \
    "$file" > "$tmp" && mv "$tmp" "$file"
  exec {lock_fd}>&-
}

HAT_CONCURRENCY_K=20
conc_worker="$REG/workers/w3n-concurrency.json"
seed_json='[]'
for i in $(seq 1 "$HAT_CONCURRENCY_K"); do
  seed_json="$(printf '%s' "$seed_json" | jq -c --arg v "victim-$i" '. + [{text: $v, kind: "instruct"}]')"
done
jq -cn --argjson seed "$seed_json" '{pane_id: "w3N:p2", held: false, pending_resend: $seed}' > "$conc_worker"

cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"error":{"code":"agent_blocked","message":"blocked"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-concurrency

for i in $(seq 1 "$HAT_CONCURRENCY_K"); do
  ( hat_test_remove_pending_resend_victim "$conc_worker" "victim-$i" ) &
done
for i in $(seq 1 "$HAT_CONCURRENCY_K"); do
  ( bash "$SCRIPTS/instruct.sh" --to w3n-concurrency --text "add-$i" >/dev/null 2>&1 ) &
done
wait

if jq -e '(.pending_resend | type) == "array"' "$conc_worker" >/dev/null 2>&1; then
  pass "instruct：併發改動後 pending_resend 仍是合法 JSON 陣列"
else
  bad "instruct：併發改動後 pending_resend 不是合法陣列（可能被寫壞）"
fi

remaining_victims="$(jq '[.pending_resend[] | select(.text | startswith("victim-"))] | length' "$conc_worker")"
if [ "$remaining_victims" -eq 0 ]; then
  pass "instruct：併發移除的種子記錄全部移除，沒有被加入端覆寫復活"
else
  bad "instruct：還剩 $remaining_victims 筆 victim 沒被移除掉（加入端用舊快照寫回，蓋掉了移除結果）"
fi

added_count="$(jq '[.pending_resend[] | select(.text | startswith("add-"))] | length' "$conc_worker")"
if [ "$added_count" -eq "$HAT_CONCURRENCY_K" ]; then
  pass "instruct：併發加入的 $HAT_CONCURRENCY_K 筆全部都在，沒有被移除端覆寫掉"
else
  bad "instruct：只剩 $added_count 筆 add-*（預期 $HAT_CONCURRENCY_K），有加入被覆寫遺失"
fi

final_length="$(jq '.pending_resend | length' "$conc_worker")"
if [ "$final_length" -eq "$HAT_CONCURRENCY_K" ]; then
  pass "instruct：pending_resend 最終長度剛好等於 $HAT_CONCURRENCY_K，併發下沒有掉資料"
else
  bad "instruct：pending_resend 最終長度是 $final_length，預期 $HAT_CONCURRENCY_K"
fi

# ===== instruct.sh：自我續租真的接上（線上故障修正新增，規格「設計項
#      目二」）=====
# 模擬 orchestrator 重開機後名稱被清空：$REG/team.json 已經記錄
# .orchestrator_name=w3n-orchestrator（team-init.sh 節建立），這裡的樁
# 對 `agent get w3N:p1`（HERDR_PANE_ID）回一個不同的名稱，驗證
# instruct.sh 真的會先把它修回去，而不是照樣往下送訊息、放任通道繼續
# 斷著——這正是線上故障的成因：orchestrator 自己這一側完全沒有失敗訊
# 號，所以沒人發現通道已經斷了。
printf '{"pane_id":"w3N:p2","held":false}' > "$REG/workers/w3n-backend.json"
HERDR_FULL_ARGS="$T/herdr-full-args-instruct-renew"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2 \$3" in
  "agent get w3N:p1") printf '{"result":{"agent":{"name":"w3n-orchestrator-STALE"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-self-renew

rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '自我續租測試' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "instruct：自我續租場景下仍成功送出（rc=0）"
else
  bad "instruct：得到 rc=$rc"
fi
rename_line="$(grep -m1 'agent rename' "$HERDR_FULL_ARGS")" || true
case "$rename_line" in
  *'w3N:p1'*'w3n-orchestrator'*)
    pass "instruct：偵測到 pane 上的名稱掉了，先把它修回 team.json 記的值"
    ;;
  *)
    bad "instruct：沒有先修好名稱，log 裡沒有預期的 rename：$rename_line"
    ;;
esac
# ---- rename 必須先於這次的下行投遞，是修好通道才做這次要做的事，不
#      是做完事之後才順手補救 ----
rename_pos="$(grep -n 'agent rename' "$HERDR_FULL_ARGS" | head -1 | cut -d: -f1)"
prompt_pos="$(grep -n 'agent prompt' "$HERDR_FULL_ARGS" | head -1 | cut -d: -f1)"
if [ -n "$rename_pos" ] && [ -n "$prompt_pos" ] && [ "$rename_pos" -lt "$prompt_pos" ]; then
  pass "instruct：自我續租的 rename 發生在真正投遞之前"
else
  bad "instruct：rename（第 $rename_pos 行）沒有早於投遞（第 $prompt_pos 行）"
fi

# ---- 自我續租的 rename 失敗時，不得讓呼叫端（instruct.sh）失敗 ----
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2 \$3" in
  "agent get w3N:p1") printf '{"result":{"agent":{"name":"w3n-orchestrator-STALE"}}}' ;;
  "agent rename w3N:p1")
    printf '{"error":{"code":"agent_not_found","message":"pane 已死"}}' >&2
    exit 1
    ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-self-renew-rename-fails

rc=0; err_out="$(bash "$SCRIPTS/instruct.sh" --to w3n-backend --text 'rename 失敗也要送出' 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "instruct：自我續租的 rename 失敗時，呼叫端腳本仍然成功結束"
else
  bad "instruct：得到 rc=$rc（自我續租失敗不該拖垮整支腳本）"
fi
case "$err_out" in
  *hat_renew_orchestrator_name*)
    pass "instruct：rename 失敗時 stderr 留下可辨識的說明"
    ;;
  *)
    bad "instruct：rename 失敗卻沒有留下任何說明：$err_out"
    ;;
esac

# ===== instruct.sh：交付關卡的復工（.stage 是 delivered 時撥回 running）=====
# 見 instruct.sh 檔頭「交付關卡的復工」一節：worker 因為 review 回饋被
# 叫回去做事時，唯一能把 .stage 撥回 running 的地方就是這裡——沒有其他
# 機制會做這件事，撥不回去的話 watchdog.sh 的三項照看（自動推進、停滯
# 偵測、達上限升級）會永遠對它關閉。判準是「發出」不是「送達」：成功
# 送達（rc=0）與進了待補送佇列（結束碼 7，見下方邊界測試）都撥回，只
# 有語法錯誤（rc=2）與其他真正的拒絕（rc=6）不撥——那兩者根本沒有一則
# 真的要送給這個 worker 的訊息在路上。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-stage-resume

printf '{"pane_id":"w3N:p2","held":false,"stage":"delivered"}' > "$REG/workers/w3n-stagetest.json"
bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '改一下這裡' >/dev/null 2>&1
if [ "$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")" = "running" ]; then
  pass "instruct：成功送出下行時，.stage 是 delivered 會撥回 running"
else
  bad "instruct：.stage 沒有撥回 running，worker 復工後 watchdog 三項照看永遠不會恢復"
fi

# ---- 邊界：closing／closed 不動，各自有自己的收尾流程 ----
printf '{"pane_id":"w3N:p2","held":false,"stage":"closing"}' > "$REG/workers/w3n-stagetest.json"
bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '再等一下' >/dev/null 2>&1
if [ "$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")" = "closing" ]; then
  pass "instruct：.stage 是 closing 時不撥回 running（有自己的收尾流程）"
else
  bad "instruct：.stage 被誤動了：$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")"
fi

# ---- 邊界：.stage 欄位原本不存在時，成功送出不會憑空新增它 ----
printf '{"pane_id":"w3N:p2","held":false}' > "$REG/workers/w3n-stagetest.json"
bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '第一次下指令' >/dev/null 2>&1
if jq -e 'has("stage") | not' "$REG/workers/w3n-stagetest.json" >/dev/null 2>&1; then
  pass "instruct：.stage 欄位原本不存在時，成功送出不會憑空新增它"
else
  bad "instruct：.stage 欄位被憑空建立成 $(jq -r '.stage' "$REG/workers/w3n-stagetest.json")"
fi

# ---- 邊界：blocked（結束碼 7，未送達）也撥回關卡——判準是「發出」不
#      是「送達」（協調者裁決；取代本檔先前版本「blocked 不撥回」的斷
#      言，見下方說明）----
# 先前版本的判準是「送達」：只有 rc=0 才撥回 .stage，理由是結束碼 7
# 只代表訊息進了待補送佇列，還沒有人真的收到。但漂移處置第 3 步（叫
# 停受影響的 worker）明文預期會走到這條路徑——收件方卡在核准框正是
# instruct.sh 結束碼 7 設計要處理的情境；若只在送達時撥回，一個只被
# 這種被擋下的訊息「叫回」、之後再也沒有下一次直接送達的 worker，會
# 在看門狗補投成功之後仍然被排除在三項照看之外，等於原地重建本節開
# 頭要修的那個洞。正確的判準是「發出」：orchestrator 決定要送一則下
# 行給這個 worker，就代表這個 worker 該重新開始做事了，這件事在訊息
# 進佇列的那一刻就已經成立，不因為還沒送到而不成立。
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"error":{"code":"agent_blocked","message":"blocked"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-stage-resume-blocked

printf '{"pane_id":"w3N:p2","held":false,"stage":"delivered"}' > "$REG/workers/w3n-stagetest.json"
rc=0; out="$(bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '改一下這裡' 2>/dev/null)" || rc=$?
if [ "$rc" -eq 7 ]; then
  pass "instruct：blocked 時以 7 結束（.stage 仍應撥回的前置條件確認）"
else
  bad "instruct：得到 rc=$rc（前置條件不成立，後面的關卡斷言沒有意義）"
fi
if [ "$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")" = "running" ]; then
  pass "instruct：blocked（待補送）時也撥回 .stage，判準是發出不是送達"
else
  bad "instruct：blocked 時 .stage 沒有撥回，得到 $(jq -r '.stage' "$REG/workers/w3n-stagetest.json")——漂移處置第 3 步叫停一個卡在核准框的 worker 之後，牠會永遠不被照看"
fi

# ---- 本任務自行補上：待補送提示明講看門狗自動補投的前提是對象要先離
#      開 blocked，且沒有任何機制會讓它自己離開，需要人去處理那個框
#      （修正迴圈：舊訊息「看門狗會在解除後補投」暗示不用做任何事）----
case "$out" in
  *"沒有任何機制"*"自己離開"*) pass "instruct：待補送提示明講沒有機制會讓它自己離開 blocked，需要人去處理" ;;
  *) bad "instruct：待補送提示仍可能暗示不用做任何事：$out" ;;
esac
case "$out" in
  *"在解除後補投"*) bad "instruct：待補送提示還在用舊的『解除後補投』說法：$out" ;;
  *) pass "instruct：待補送提示不再用舊的『解除後補投』說法" ;;
esac

# ===== instruct.sh：叫停（--kind halt）不是復工（獨立審查抓到的問
#      題）=====
# 上面「發出即撥回」的判準原本沒有排除 --kind halt：叫停一個 .stage
# 是 delivered 的 worker 一樣會被撥回 running，重新進入看門狗三項照
# 看的範圍。後果是漂移處置第 3 步逐一送出叫停之後，那個 worker 停手
# 回報、轉成閒置，看門狗會在閒置停留門檻（預設 6 分鐘起算）到了之後開
# 始送推進訊息——一邊叫它
# 停手、一邊叫它繼續，正是「發出即撥回」原本要消滅的失效形狀，換了個
# 觸發路徑重新出現。一個剛被叫停的 worker 停著不動是正確狀態，跟交付
# 後待命同一個性質：它欠的是 orchestrator 的下一個新指令，不是一句
# 推進訊息。
#
# 沿用上一段仍在生效的 agent_blocked 樁，驗證 --kind halt 進待補送佇
# 列（rc=7）時不撥回 .stage。
printf '{"pane_id":"w3N:p2","held":false,"stage":"delivered"}' > "$REG/workers/w3n-stagetest.json"
rc=0
bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '停手，先別交付任何東西' --kind halt >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 7 ]; then
  pass "instruct：--kind halt 進待補送佇列時仍以 7 結束（前置條件確認）"
else
  bad "instruct：得到 rc=$rc（前置條件不成立，後面的關卡斷言沒有意義）"
fi
if [ "$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")" = "delivered" ]; then
  pass "instruct：--kind halt 待補送時不撥回 .stage，叫停不是復工"
else
  bad "instruct：--kind halt 待補送時 .stage 被撥回成 $(jq -r '.stage' "$REG/workers/w3n-stagetest.json")——系統會反過來叫這個被叫停的 worker 繼續"
fi

# ---- 成功送達（rc=0）的 --kind halt 同樣不撥回 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-halt-resume-success

printf '{"pane_id":"w3N:p2","held":false,"stage":"delivered"}' > "$REG/workers/w3n-stagetest.json"
bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '停手，先別交付任何東西' --kind halt >/dev/null 2>&1
if [ "$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")" = "delivered" ]; then
  pass "instruct：成功送達的 --kind halt 也不撥回 .stage"
else
  bad "instruct：成功送達的 --kind halt 把 .stage 撥回成 $(jq -r '.stage' "$REG/workers/w3n-stagetest.json")"
fi

# ---- 邊界：--kind halt 以外的種類（例如 decision）不受影響，仍照舊撥
#      回，證明這個排除只針對 halt，不是連帶放寬了其他種類 ----
printf '{"pane_id":"w3N:p2","held":false,"stage":"delivered"}' > "$REG/workers/w3n-stagetest.json"
bash "$SCRIPTS/instruct.sh" --to w3n-stagetest --text '目標改了' --kind decision >/dev/null 2>&1
if [ "$(jq -r '.stage' "$REG/workers/w3n-stagetest.json")" = "running" ]; then
  pass "instruct：--kind decision 不受影響，仍照舊撥回 running"
else
  bad "instruct：--kind decision 也被誤擋，得到 $(jq -r '.stage' "$REG/workers/w3n-stagetest.json")"
fi

# ===== instruct.sh：叫停不是續杯——成功送達也不寫 .last_delivered_at
#      （本任務修正，獨立審查抓到的問題）=====
# 見 instruct.sh 檔頭「叫停不是續杯」一節：成功送達（rc=0）分支原本無
# 條件寫 .last_delivered_at，--kind halt 沒被排除。這個欄位是
# watchdog.sh 判斷「orchestrator 有沒有送出新下行、要不要因此把
# .auto_push_count 歸零」的唯一依據；叫停不是下發新任務，寫了它會被
# 下一輪看門狗誤判成「orchestrator 剛送出一則新下行」，把已經逼近上限
# 的推進預算重新續杯——疊上達上限升級之後，
# orchestrator 每叫停一次反而多送一輪推進訊息的資格，達上限升級永遠
# 觸發不了。構造一個已經推了 9 次、.last_delivered_at／.auto_push_
# reset_seen_at 固定在同一個舊時間戳（模擬看門狗已經看過這次「下
# 行」，不會再誤觸發一次歸零）的 worker，送一則成功送達的 --kind
# halt，斷言：(1) .last_delivered_at 完全不變；(2) 接著跑一輪看門狗
# （上限覆寫成 9），計數維持在 9、不被歸零，達上限升級如常觸發——證明
# 這個修正真的讓後果收斂成「推到上限、升級一次」，不是只有欄位沒被寫
# 這個表面現象。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-haltbudget","workspace_id":"w3N","agent_status":"idle","state_change_seq":50000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-halt-no-budget-refill

printf '{"pane_id":"w3N:p2","held":false,"stage":"running","auto_push_count":9,"last_delivered_at":"2020-01-01T00:00:00Z","auto_push_reset_seen_at":"2020-01-01T00:00:00Z"}' \
  > "$REG/workers/w3n-haltbudget.json"
last_delivered_before="$(jq -r '.last_delivered_at' "$REG/workers/w3n-haltbudget.json")"

bash "$SCRIPTS/instruct.sh" --to w3n-haltbudget --text '停手' --kind halt >/dev/null 2>&1

if [ "$(jq -r '.last_delivered_at' "$REG/workers/w3n-haltbudget.json")" = "$last_delivered_before" ]; then
  pass "instruct：成功送達的 --kind halt 不寫 .last_delivered_at，推進預算不會被續杯"
else
  bad "instruct：--kind halt 把 .last_delivered_at 改成了 $(jq -r '.last_delivered_at' "$REG/workers/w3n-haltbudget.json")——下一輪看門狗會誤判成新下行，把推進計數重新歸零續杯"
fi

AGENT_TEAM_AUTO_PUSH_LIMIT=9 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-haltbudget.json")" = "9" ]; then
  pass "instruct+watchdog：--kind halt 之後計數沒有被續杯歸零，仍是原本的 9"
else
  bad "instruct+watchdog：計數變成了 $(jq -r '.auto_push_count' "$REG/workers/w3n-haltbudget.json")，預期維持 9（若歸零，代表續杯的洞還在）"
fi
n_inbox_after_halt=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_halt" -ge 1 ]; then
  pass "instruct+watchdog：計數沒被續杯，達上限升級如常觸發，落了至少一筆 inbox 記錄"
else
  bad "instruct+watchdog：達上限升級沒有觸發，inbox 沒有新記錄"
fi
rm -f "$REG/workers/w3n-haltbudget.json"

# ===== instruct.sh：.held 不會卡在 true（本任務修正，獨立審查抓到的
#      問題）=====
# 見 instruct.sh 檔頭「獨立審查抓到的問題：上面那句宣稱曾經被這次任務
# 新增的兩次寫入打破，靠 EXIT trap 補回來」一節：成功送達分支在
# .held=true 之後、.held=false 之前新增了兩次獨立加鎖的 hat_json_set
# （寫 .last_delivered_at、撥回 .stage），任一步 hat_die 都是真正的
# exit，會跳過緊接在後面的放旗標。這裡不猜測失敗長什麼樣子：用一支 jq
# 樁只在被要求寫 .last_delivered_at 時失敗（其餘呼叫原樣轉給真正的
# jq），讓成功送達分支裡第一個 hat_json_set 真的失敗，藉此驗證 EXIT
# trap 保底真的會把旗標放掉——手法沿用 watchdog.sh「計數歸零的寫入順
# 序」測試已經在用的同一種 jq 樁（hash -r 見「前置整理」小節同名說
# 明）。
printf '{"pane_id":"w3N:p2","held":false,"stage":"running"}' > "$REG/workers/w3n-heldtrap.json"
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-held-not-stuck

cat > "$STUB_BIN/jq" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = '.last_delivered_at = $v' ]; then
    echo "stub jq: 模擬 .last_delivered_at 寫入失敗" >&2
    exit 1
  fi
done
exec /usr/bin/jq "$@"
STUB
chmod +x "$STUB_BIN/jq"
hash -r

rc=0
bash "$SCRIPTS/instruct.sh" --to w3n-heldtrap --text '測試 held 卡住' >/dev/null 2>&1 || rc=$?

rm -f "$STUB_BIN/jq"
hash -r

if [ "$rc" -eq 5 ]; then
  pass "instruct：送達分支中途（寫 .last_delivered_at）失敗時以 5 結束（前置條件確認）"
else
  bad "instruct：得到 rc=$rc（前置條件不成立，後面的 .held 斷言沒有意義）"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-heldtrap.json")" = "false" ]; then
  pass "instruct：送達與放掉旗標之間中途失敗，.held 仍被 EXIT trap 保底放掉，不卡在 true"
else
  bad "instruct：.held 卡在 $(jq -r '.held' "$REG/workers/w3n-heldtrap.json")——看門狗會對這個 worker 靜默關閉自動推進，直到下一次成功 instruct 或 --recover 收回"
fi
rm -f "$REG/workers/w3n-heldtrap.json"

# ===== instruct.sh：--reply-to 指名的 inbox 記錄若不是合法 JSON，明確
#      以 5 結束並帶診斷訊息（本任務修正）=====
# 見 instruct.sh 檔頭「這兩次 jq -r 明確接住失敗」一節：不依賴 jq 本身
# 的結束碼是不是剛好等於這個專案的某個約定值，改成自己判斷失敗並印出
# 指名檔案的訊息。
mkdir -p "$REG/workers"
printf '{"pane_id":"w3N:p2","held":false}' > "$REG/workers/w3n-replytobad.json"
mkdir -p "$REG/inbox"
printf 'not-valid-json{' > "$REG/inbox/900-w3n-replytobad.json"
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{}}'; exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-reply-to-malformed-json

rc=0
out="$(bash "$SCRIPTS/instruct.sh" --to w3n-replytobad --text '回覆' --reply-to 900 2>&1)" || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "instruct：--reply-to 指名的 inbox 記錄不是合法 JSON 時以 5 結束"
else
  bad "instruct：得到 rc=$rc（預期 5），輸出：$out"
fi
case "$out" in
  *"$REG/inbox/900-w3n-replytobad.json"*) pass "instruct：--reply-to 解析失敗的訊息指名了是哪個檔案" ;;
  *) bad "instruct：--reply-to 解析失敗的訊息沒有指名檔案：$out" ;;
esac
rm -f "$REG/workers/w3n-replytobad.json" "$REG/inbox/900-w3n-replytobad.json"

# ===== 名稱格式驗證：hat_assert_agent_name（全域約束，press-approval.sh
#      任務新增）=====
# 任何要拿去組 registry 路徑的名稱都必須先驗過格式，判準是 herdr agent
# 名稱正規表示式 `^[a-z][a-z0-9_-]{0,31}$`。用子殼呼叫的理由同「workspace
# 守衛」小節：hat_die 是真正的 exit，不包在子殼裡會把整個套件行程帶走。
( hat_assert_agent_name "w3n-backend" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "名稱格式：合法名稱放行"
else
  bad "名稱格式：得到 rc=$rc"
fi

( hat_assert_agent_name "W3n-backend" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "名稱格式：開頭大寫字母被拒絕"
else
  bad "名稱格式：得到 rc=$rc"
fi

( hat_assert_agent_name "3w-backend" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "名稱格式：開頭數字被拒絕"
else
  bad "名稱格式：得到 rc=$rc"
fi

( hat_assert_agent_name "../evil" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "名稱格式：含斜線與上層目錄記號被拒絕（組得出跳脫 registry 的路徑）"
else
  bad "名稱格式：得到 rc=$rc"
fi

n32="$(printf 'a%.0s' {1..32})"
( hat_assert_agent_name "$n32" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "名稱格式：剛好 32 字元的合法名稱放行"
else
  bad "名稱格式：得到 rc=$rc"
fi

n33="$(printf 'a%.0s' {1..33})"
( hat_assert_agent_name "$n33" ) 2>/dev/null && rc=0 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "名稱格式：超過 32 字元被拒絕"
else
  bad "名稱格式：得到 rc=$rc"
fi

# ===== press-approval.sh：四類核准框 =====
# 四類框逐條處置見 press-approval.sh 檔頭「四類框」一節：Task 5 的
# hat_approval_allowlist 允許清單命中時自決代按（第一類）；啟動框不在
# 清單上升級給人（第二類）；工作區信任框（第三類）與執行中途按鍵值取
# 自調查者指名、按鍵語意由呼叫端負責（第四類）都不在本腳本產生任何額
# 外程式碼路徑，見腳本檔頭說明，這裡不重複。
#
# 下面 Step 1-3 是任務簡報逐字給的測試，&&/|| 鏈改寫成 if/then/else/fi
# 的理由同「命名正規化」小節開頭的既有說明，不重複；穿插的「本任務自
# 行補上」段落是簡報 Step 1-3 沒有涵蓋、但 Produces／背景說明要求的行
# 為。
HERDR_CALL_LOG="$T/herdr-call-log-press-approval"
HERDR_FULL_ARGS="$T/herdr-full-args-press-approval"

# ---- Step 1（任務簡報逐字）：--allows 必填 ----
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 2 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "代按：--allows 必填"
else
  bad "代按：沒有 --allows 卻放行（rc=$rc）"
fi

# ---- 本任務自行補上：--to／--key 同樣必填（Produces 介面三者皆非選
#      填，簡報 Step 1 只涵蓋 --allows 一項）----
rc=0; bash "$SCRIPTS/press-approval.sh" --key 2 --allows x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "代按：--to 必填"
else
  bad "代按：沒有 --to 卻放行（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --allows x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "代按：--key 必填"
else
  bad "代按：沒有 --key 卻放行（rc=$rc）"
fi

# ---- 本任務自行補上：--to 名稱格式驗證真的接上（不是只有 hat_assert_
#      agent_name 這個函式存在，見上方「名稱格式驗證」小節）----
rc=0; bash "$SCRIPTS/press-approval.sh" --to '../evil' --key 2 --allows x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "代按：--to 名稱格式不符時以 2 拒絕"
else
  bad "代按：格式不符的名稱被接受（rc=$rc）"
fi

# ---- Step 2（任務簡報逐字；樁改寫成本檔既有的「非引號 heredoc、\$ 跳
#      脫執行期變數」寫法，不是逐字照抄任務簡報原文的 <<'STUB'——已實
#      測：簡報原文整段加引號會讓 $HERDR_CALL_LOG 在樁真正執行的子行
#      程裡維持字面上的 "$HERDR_CALL_LOG"（該變數從未 export，子行程
#      看不到殼層變數），對一個空字串檔名做 >> 重導向會靜默失敗，
#      $HERDR_CALL_LOG 這個檔案永遠讀不到任何內容；後果是下面「狀態已
#      變時沒有按下去」那條斷言不論實作有沒有真的呼叫 send-keys 都恆
#      為 PASS——這是一條测不出任何東西的斷言。這是計畫缺陷，不是實作
#      缺陷，回報見任務報告；改寫後的寫法與本檔其餘所有樁一致（例如
#      launch-worker.sh／instruct.sh 兩節既有的 $HERDR_CALL_LOG 用
#      法）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"agent_status":"working"}}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" press-approval-not-blocked

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 2 --allows '略過更新' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "代按：狀態非 blocked 時拒絕"
else
  bad "代按：得到 rc=$rc"
fi
if grep -q 'send-keys' "$HERDR_CALL_LOG"; then
  bad "代按：狀態已變仍按了下去"
else
  pass "代按：狀態已變時沒有按下去"
fi

# ---- 本任務自行補上：入口守衛 hat_assert_workspace 真的接上（沿用
#      instruct.sh 節既有的 w3n-otherws 記錄，pane_id 指向別的
#      workspace，驗證的是「真的被跑到且真的能擋下」，不是只有函式名
#      出現在檔案裡）----
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-otherws --key 2 --allows x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "代按：workspace 守衛擋下不屬於本 workspace 的 worker"
else
  bad "代按：得到 rc=$rc"
fi
if [ -s "$HERDR_CALL_LOG" ]; then
  bad "代按：workspace 守衛擋下時仍呼叫了 herdr"
else
  pass "代按：workspace 守衛擋下時沒有呼叫 herdr（含 send-keys）"
fi

# ---- Step 3（任務簡報逐字）：允許清單兩個方向；樁固定回 blocked，用
#      於本節所有「不會走到送出按鍵之後」的情境（清單外升級、缺
#      --rule、--key 與清單不一致），以及故意驗證「代按後仍是 blocked
#      該以 7 結束」的情境（見下方，此時 blocked 是刻意不變的） ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"agent_status":"blocked"}}}' ;;
  "agent wait")
    # 模擬 herdr agent wait 逾時（實測：結束碼 1、stderr 為下面這段 JSON）；
    # 不真的睡 60 秒
    printf '%s\n' '{"error":{"code":"timeout","message":"timed out waiting for agent status"},"id":"cli:agent:wait"}' >&2
    exit 1 ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" press-approval-blocked

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 1 --allows '未知' --startup --rule some_new_box >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "代按：清單外的啟動框升級給人"
else
  bad "代按：清單外的框被按了（rc=$rc）"
fi
if grep -q 'send-keys' "$HERDR_CALL_LOG"; then
  bad "代按：清單外的框仍送出按鍵——這正是允許清單要防的事"
else
  pass "代按：清單外的框沒有送出按鍵"
fi

# ---- 本任務自行補上：--startup 但沒給 --rule，同樣是「無法判斷」，
#      升級給人（四類框第二類三種情形之一：空字串一樣不會命中允許清
#      單的 case，走同一條逃逸路徑）----
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 2 --allows x --startup >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "代按：--startup 缺 --rule 時同樣升級給人"
else
  bad "代按：得到 rc=$rc"
fi

# ---- 修正迴圈第一輪裁決：允許清單命中時，--key 與清單載明的按鍵不一
#      致要以 2 拒絕，不是靜默覆蓋成清單值（見腳本檔頭「允許清單命中
#      時，--key 與清單不一致就拒絕」一節）。--key 刻意給成 9，與清單
#      載明的值 2 不同；本節重用上面的 blocked 樁，因為這個情境在重查
#      blocked 之前就該被擋下，理論上完全不會呼叫任何 herdr 子指令 ----
: > "$HERDR_FULL_ARGS"
rc=0; err_out="$(bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 9 --allows '略過更新' --startup --rule startup_update 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "代按：--key 與允許清單不一致時以 2 拒絕"
else
  bad "代按：得到 rc=$rc"
fi
case "$err_out" in
  *'9'*'2'*)
    pass "代按：不一致的訊息同時點出呼叫端給的值與清單載明的值"
    ;;
  *)
    bad "代按：訊息沒有同時點出兩個值：$err_out"
    ;;
esac
if [ -s "$HERDR_FULL_ARGS" ]; then
  bad "代按：--key 與清單不一致卻仍呼叫了 herdr（含代按前的重查）"
else
  pass "代按：--key 與清單不一致時完全沒有呼叫 herdr，沒有送出任何按鍵"
fi

# ---- 修正迴圈第一輪補上：代按後等 60 秒仍未離開 blocked（agent wait
#      逾時），以 7 結束、訊息指出框還在（見腳本檔頭「代按後等待狀態離
#      開 blocked」一節）。沿用上面的 blocked 樁：agent get 回 blocked、
#      agent wait 模擬逾時，正好模擬「按鍵送出了，但框沒有消失」----
: > "$HERDR_FULL_ARGS"
rc=0; err_out="$(bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 'y' --allows '不放行任何動作，僅解除阻塞' 2>&1 >/dev/null)" || rc=$?
if [ "$rc" -eq 7 ]; then
  pass "代按：代按後 60 秒內仍未離開 blocked（agent wait 逾時）時以 7 結束"
else
  bad "代按：得到 rc=$rc"
fi
case "$err_out" in
  *'框還在'*)
    pass "代按：仍是 blocked 的訊息指出框還在"
    ;;
  *)
    bad "代按：訊息沒有指出框還在：$err_out"
    ;;
esac
if grep -q 'send-keys' "$HERDR_FULL_ARGS"; then
  pass "代按：按鍵確實送出了，只是框還在（不是沒按，是按了沒用）"
else
  bad "代按：這個情境下應該要送出按鍵，卻沒有呼叫 send-keys"
fi
case "$err_out" in
  *'60 秒'*)
    pass "代按：逾時的訊息說明等了 60 秒"
    ;;
  *)
    bad "代按：逾時的訊息沒有說明等了 60 秒：$err_out"
    ;;
esac
rc=0; out="$(bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 'y' --allows '不放行任何動作，僅解除阻塞' 2>/dev/null)" || rc=$?
case "$out" in
  *'post_press_status=blocked'*)
    pass "代按：逾時時 stdout 印出 post_press_status=blocked"
    ;;
  *)
    bad "代按：逾時時 stdout 沒有印出 post_press_status=blocked，得到：$out"
    ;;
esac
if grep -q 'agent wait' "$HERDR_FULL_ARGS"; then
  pass "代按：代按後用 agent wait 等待狀態離開 blocked"
else
  bad "代按：代按後沒有呼叫 agent wait"
fi

# ---- Step 3（任務簡報逐字，rc=0 那一半）：允許清單上的啟動框自決代
#      按，且代按後真的成功（狀態離開 blocked）。改用 agent wait 會成功
#      返回的樁：agent get 對 w3n-backend 永遠回 blocked（通過代按前的重
#      查），agent wait 回 idle。這同時是線上故障（按鍵後框已關閉，但立
#      刻重查 agent get 仍讀到舊的 blocked，誤以 7 結束）的重現案例：舊
#      實作在按鍵後立刻再 agent get，會在這支樁上得到 blocked 而以 7 結
#      束；新實作改用 agent wait，等到狀態離開 blocked 才返回 ----

# ---- 本任務（線上故障修正）自行補上：樁只認 w3n-backend 這個目標 ----
# press-approval.sh 現在在共同守衛之後、代按前重查之前，會先呼叫
# hat_renew_orchestrator_name 自我續租，它自己也會打一次
# `agent get $HERDR_PANE_ID`（目標是 w3N:p1，orchestrator 自己的
# pane，不是這裡要代按的 w3n-backend）。其餘目標（自我續租查的 pane
# id）一律回一個通用成功回應，行為更貼近真實 herdr（不同 target 的狀態
# 互不相干）。agent wait 的回應刻意帶 terminal_title（真實 herdr 會在
# 這個欄位回顯 worker 畫面內容），用來斷言腳本只取 agent_status、不把
# 原始 JSON 印出去。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "agent get")
    if [ "\$3" != "w3n-backend" ]; then
      printf '{"result":{}}'
      exit 0
    fi
    printf '{"result":{"agent":{"agent_status":"blocked"}}}'
    ;;
  "agent wait")
    printf '{"result":{"agent":{"agent_status":"idle","terminal_title":"SCREEN-SECRET"}}}'
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" press-approval-success

: > "$HERDR_FULL_ARGS"
rc=0; out="$(bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 2 --allows '略過更新' --startup --rule startup_update 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "代按：允許清單上的啟動框自決代按"
else
  bad "代按：清單上的規則被擋（rc=$rc）"
fi
case "$out" in
  *'post_press_status=idle'*)
    pass "代按：成功時 stdout 印出 agent wait 等到的狀態"
    ;;
  *)
    bad "代按：stdout 沒有印出 agent wait 等到的狀態，得到：$out"
    ;;
esac
# 重現案例：按鍵後 agent get 仍讀到舊的 blocked，只有 agent wait 看得到
# 狀態已離開 blocked；agent wait 的參數必須是 60000 毫秒上限、四個明確
# 列出的 --until，且不含 blocked
wait_line="$(grep -m1 'agent wait' "$HERDR_FULL_ARGS")" || true
case "$wait_line" in
  *'--timeout 60000'*'--until idle'*'--until working'*'--until done'*'--until unknown'* | \
  *'--until idle'*'--until working'*'--until done'*'--until unknown'*'--timeout 60000'*)
    pass "代按：agent wait 帶 --timeout 60000 與 idle／working／done／unknown 四個 --until"
    ;;
  *)
    bad "代按：agent wait 的參數不符，得到：'$wait_line'"
    ;;
esac
case "$wait_line" in
  *'--until blocked'*)
    bad "代按：agent wait 的參數含 --until blocked：'$wait_line'"
    ;;
  *)
    pass "代按：agent wait 的參數不含 --until blocked"
    ;;
esac
case "$out" in
  *'SCREEN-SECRET'*)
    bad "代按：stdout 洩漏了 agent wait JSON 中回顯畫面內容的欄位：$out"
    ;;
  *)
    pass "代按：stdout 不含 agent wait JSON 的 terminal_title（只取 agent_status）"
    ;;
esac

# ---- 本任務自行補上：非啟動框（執行中途的核准框，不帶 --startup）在
#      狀態仍為 blocked 時代按成功，且送出的按鍵與呼叫端給的 --key 完
#      全相同（第四類：按鍵值一律取自調查者的指名，腳本原樣轉送不解
#      讀）。任務簡報 Step 1-3 只涵蓋 --allows 必填、狀態已變、允許清
#      單兩個方向，沒有一條走到「非啟動框、狀態真的是 blocked」這個最
#      常見的成功路徑；沿用上面「agent get 永遠 blocked、agent wait 回
#      idle」的樁 ----
: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 'y' --allows '不放行任何動作，僅解除阻塞' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "代按：非啟動框在狀態仍為 blocked 時代按成功"
else
  bad "代按：得到 rc=$rc"
fi
send_keys_line="$(grep -m1 'send-keys' "$HERDR_FULL_ARGS")" || true
case "$send_keys_line" in
  *' y')
    pass "代按：非啟動框送出的按鍵與呼叫端給的 --key 完全相同（原樣轉送、腳本不解讀）"
    ;;
  *)
    bad "代按：送出的是 '$send_keys_line'，不是呼叫端給的 --key"
    ;;
esac

# ---- 本任務（線上故障修正）自行補上：agent wait 的其他失敗（這裡是
#      agent_not_found，結束碼 1）沿用 hat_herdr 已映射的結束碼 6，不得
#      誤判成 7（逾時才是 7）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "agent get")
    if [ "\$3" != "w3n-backend" ]; then
      printf '{"result":{}}'
      exit 0
    fi
    printf '{"result":{"agent":{"agent_status":"blocked"}}}'
    ;;
  "agent wait")
    printf '%s\n' '{"error":{"code":"agent_not_found","message":"agent not found"},"id":"cli:agent:wait"}' >&2
    exit 1 ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" press-approval-wait-not-found

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/press-approval.sh" --to w3n-backend --key 'y' --allows '不放行任何動作，僅解除阻塞' >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ] && [ "$rc" -ne 7 ]; then
  pass "代按：agent wait 失敗（agent_not_found）時結束碼不是 7（rc=$rc）"
else
  bad "代按：agent wait 失敗（agent_not_found）時得到 rc=$rc，不該是 0 或 7"
fi

# ===== shutdown-worker.sh：關閉閘門 =====
# 起始準備：重置本節要用到的 worker 記錄，不依賴前面小節留下的狀態
# （同 instruct.sh 節開頭「起始準備」的既有作法）。w3n-backend／
# w3n-frontend／w3n-ux 三個是任務簡報逐字給的名稱；w3n-frontend 在此之
# 前的小節從未出現過，本節自己建立。三者皆給 tab_id，模擬
# launch-worker.sh 正常啟動完成後的狀態；stage 給 "running"，不是
# "delivered"，才不會讓 Step 3 以外的斷言意外撞上交付點守衛。
printf '{"pane_id":"w3N:p2","held":false,"tab_id":"w3N:t2","stage":"running"}' \
  > "$REG/workers/w3n-backend.json"
printf '{"pane_id":"w3N:p5","held":false,"tab_id":"w3N:t5","stage":"running"}' \
  > "$REG/workers/w3n-frontend.json"
printf '{"pane_id":"w3N:p6","held":false,"tab_id":"w3N:t6","stage":"running"}' \
  > "$REG/workers/w3n-ux.json"
rm -f "$REG"/inbox/*-w3n-backend.json "$REG"/inbox/*-w3n-frontend.json "$REG"/inbox/*-w3n-ux.json

HERDR_CALL_LOG="$T/herdr-call-log-shutdown"
HERDR_FULL_ARGS="$T/herdr-full-args-shutdown"

# ---- Step 1（任務簡報逐字）：必填證據／交接檔 ----
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason "done" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：done 缺 --evidence 以 2 拒絕"
else
  bad "關閉：無證據卻放行（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason abandon >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：abandon 缺 --handoff-file 以 2 拒絕"
else
  bad "關閉：無交接檔卻放行（rc=$rc）"
fi

# ---- 本任務自行補上：--to／--reason 必填、--reason 白名單、--to 名稱
#      格式、--handoff-file 存在性、superseded 與 abandon 同一條路
#      （Produces 介面四項參數，簡報 Step 1 只涵蓋 evidence／
#      handoff-file 兩項的必填性，其餘是本次實作為了不留下沒被跑過一
#      次的程式碼路徑而自行補上）----
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --reason "done" --evidence x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：--to 必填"
else
  bad "關閉：沒有 --to 卻放行（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：--reason 必填"
else
  bad "關閉：沒有 --reason 卻放行（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason no-such-reason >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：不支援的 --reason 以 2 拒絕"
else
  bad "關閉：不支援的 --reason 被接受（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to '../evil' --reason "done" --evidence x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：--to 名稱格式不符時以 2 拒絕"
else
  bad "關閉：格式不符的名稱被接受（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason abandon --handoff-file "$T/no-such-handoff-file" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：--handoff-file 指向不存在的檔案時以 2 拒絕"
else
  bad "關閉：不存在的交接檔被接受（rc=$rc）"
fi

rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason superseded >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "關閉：superseded 缺 --handoff-file 以 2 拒絕（與 abandon 同一條路）"
else
  bad "關閉：superseded 無交接檔卻放行（rc=$rc）"
fi

# ---- Step 2（任務簡報逐字）：「有人在等它就拒絕」的兩個條件 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-guard

# 條件一：自己有未回覆的 need-you
printf '{"token":"need-you","worker":"w3n-backend","processed_at":null}' > "$REG/inbox/9-w3n-backend.json"
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason "done" --evidence 'PR #1 已合併' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "關閉：有未回覆的 need-you 時拒絕"
else
  bad "關閉：得到 rc=$rc"
fi
if grep -q 'tab close' "$HERDR_CALL_LOG"; then
  bad "關閉：守衛沒過卻關了 tab"
else
  pass "關閉：守衛沒過就不關 tab"
fi
rm -f "$REG/inbox/9-w3n-backend.json"

# 條件二：別人的 grant 還指向它
jq '.grants = ["w3n-backend"]' "$REG/workers/w3n-frontend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-frontend.json"
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-backend --reason "done" --evidence 'PR #1 已合併' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "關閉：仍有 grant 指向它時拒絕"
else
  bad "關閉：得到 rc=$rc"
fi
if grep -q 'tab close' "$HERDR_CALL_LOG"; then
  bad "關閉：grant 守衛沒過卻關了 tab"
else
  pass "關閉：grant 守衛沒過就不關 tab"
fi

# ---- 本任務自行補上：入口守衛 hat_assert_workspace 真的接上（沿用
#      instruct.sh／press-approval.sh 節既有的 w3n-otherws 記錄，pane_id
#      指向別的 workspace）----
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-otherws --reason "done" --evidence x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "關閉：workspace 守衛擋下不屬於本 workspace 的 worker"
else
  bad "關閉：得到 rc=$rc"
fi
if [ -s "$HERDR_CALL_LOG" ]; then
  bad "關閉：workspace 守衛擋下時仍呼叫了 herdr"
else
  pass "關閉：workspace 守衛擋下時沒有呼叫 herdr（含 tab close）"
fi

# ---- Step 3（任務簡報逐字）：delivered 關卡不得走本腳本 ----
jq '.stage = "delivered"' "$REG/workers/w3n-ux.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-ux.json"
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-ux --reason "done" --evidence 'mockup.md 存在' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "關閉：交付點不等於終點，拒絕關閉"
else
  bad "關閉：在交付點就關掉了（rc=$rc）"
fi
if grep -q 'tab close' "$HERDR_CALL_LOG"; then
  bad "關閉：delivered 守衛沒過卻關了 tab"
else
  pass "關閉：delivered 守衛沒過就不關 tab"
fi

# ---- 本任務自行補上：三道守衛全過的成功路徑，以及 tab close 失敗時記
#      錄留在原地（簡報 Step 1-3 只涵蓋三道守衛各自的拒絕路徑，沒有一
#      條走到「全部通過、真的關閉並歸檔」，也沒有涵蓋「close 失敗要留
#      著記錄」這個背景說明特別強調的行為；見任務報告）----

# ---- reason=done 成功：關閉、歸檔、原始記錄消失 ----
printf '{"pane_id":"w3N:pD","held":false,"tab_id":"w3N:tD","stage":"running"}' \
  > "$REG/workers/w3n-shutdownok.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-success-done

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-shutdownok --reason "done" --evidence 'PR #9 已合併' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "關閉：三道守衛全過時成功關閉（rc=0）"
else
  bad "關閉：得到 rc=$rc"
fi
if [ -e "$REG/workers/w3n-shutdownok.json" ]; then
  bad "關閉：關閉成功後 workers/ 底下的記錄還在，沒有被移除"
else
  pass "關閉：關閉成功後原始記錄已從 workers/ 移除"
fi
if [ -f "$REG/handoff/w3n-shutdownok.json" ]; then
  pass "關閉：關閉成功後記錄已歸檔進 handoff/"
else
  bad "關閉：handoff/ 底下找不到歸檔的記錄"
fi
archived_reason="$(jq -r '.reason' "$REG/handoff/w3n-shutdownok.json")"
archived_evidence="$(jq -r '.evidence' "$REG/handoff/w3n-shutdownok.json")"
archived_closed_at="$(jq -r '.closed_at' "$REG/handoff/w3n-shutdownok.json")"
if [ "$archived_reason" = "done" ] && [ "$archived_evidence" = 'PR #9 已合併' ] && [ "$archived_closed_at" != "null" ]; then
  pass "關閉：歸檔的記錄留下 reason／evidence／closed_at 三項可查證的欄位"
else
  bad "關閉：歸檔內容不完整（reason=$archived_reason evidence=$archived_evidence closed_at=$archived_closed_at）"
fi
if grep -q 'tab close w3N:tD' "$HERDR_FULL_ARGS"; then
  pass "關閉：真的呼叫了 tab close，且用的是這個 worker 自己的 tab_id"
else
  bad "關閉：沒有呼叫 tab close，或用錯了 tab_id：$(cat "$HERDR_FULL_ARGS")"
fi

# ---- reason=abandon 成功：交接檔內容複製進 handoff/<name>.md ----
printf '{"pane_id":"w3N:pE","held":false,"tab_id":"w3N:tE","stage":"running"}' \
  > "$REG/workers/w3n-shutdownho.json"
handoff_src="$T/handoff-source.md"
printf '殘留隔離區已刪除_HANDOFF_MARKER\n' > "$handoff_src"

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-shutdownho --reason abandon --handoff-file "$handoff_src" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "關閉：abandon 附交接檔時成功關閉（rc=0）"
else
  bad "關閉：得到 rc=$rc"
fi
if grep -q 'HANDOFF_MARKER' "$REG/handoff/w3n-shutdownho.md" 2>/dev/null; then
  pass "關閉：交接檔內容已複製進 handoff/<name>.md"
else
  bad "關閉：handoff/w3n-shutdownho.md 找不到交接檔內容"
fi
if [ -f "$REG/handoff/w3n-shutdownho.json" ] && [ ! -e "$REG/workers/w3n-shutdownho.json" ]; then
  pass "關閉：abandon 同樣把記錄從 workers/ 移進 handoff/ 歸檔"
else
  bad "關閉：abandon 的記錄歸檔沒有正確完成"
fi

# ---- tab close 失敗：不歸檔，記錄留在 workers/ 原地（見腳本檔頭「三道
#      守衛全過才 tab close」一節，這是背景說明特別強調、簡報未安排測
#      試的行為）----
printf '{"pane_id":"w3N:pF","held":false,"tab_id":"w3N:tF","stage":"running"}' \
  > "$REG/workers/w3n-shutdownfail.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "tab close")
    printf '{"error":{"code":"tab_not_found","message":"樁刻意製造的關閉失敗"}}' >&2
    exit 1
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-tab-close-fail

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-shutdownfail --reason "done" --evidence x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 6 ]; then
  pass "關閉：tab close 失敗（herdr 拒絕）時以 6 結束"
else
  bad "關閉：得到 rc=$rc"
fi
if [ -e "$REG/workers/w3n-shutdownfail.json" ]; then
  pass "關閉：tab close 失敗時記錄留在 workers/ 原地，下次還找得到 tab id"
else
  bad "關閉：tab close 失敗卻把記錄移掉了"
fi
if [ -e "$REG/handoff/w3n-shutdownfail.json" ]; then
  bad "關閉：tab close 失敗卻仍歸了檔"
else
  pass "關閉：tab close 失敗時沒有歸檔"
fi

# ---- 修正迴圈第一輪裁決：整段關閉序列要持有該 worker 記錄的檔案鎖
#      （見腳本檔頭「參與檔案鎖協定」一節）。驗證手法採用審查者建議的
#      第二種：讓關閉動作持鎖期間，另一個行程對同一把鎖做非阻塞
#      （flock -n）嘗試，確認它取不到——用非阻塞嘗試而非背景行程加逾
#      時等待，結果立即分曉，不會讓套件變慢。探測的時機選在 `tab
#      close` 這一步：herdr 樁在這一步是本腳本唯一會真的 fork 出去的
#      外部子行程，正好可以在鎖被持有期間，從「這支腳本自己以外」的行
#      程角度重新 open 同一個鎖檔路徑（不是沿用繼承來的 fd，而是自己
#      重新 exec 開一個新的檔案描述，才會是真正獨立的鎖持有者，見任務
#      報告的機制驗證記錄）並嘗試搶鎖 ----
printf '{"pane_id":"w3N:pL","held":false,"tab_id":"w3N:tL","stage":"running"}' \
  > "$REG/workers/w3n-locktest.json"
lock_probe="$T/shutdown-lock-probe"
lock_target="$REG/workers/w3n-locktest.json.lock"
: > "$lock_probe"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "tab close" ]; then
  exec 8>"$lock_target"
  if flock -n -x 8; then
    printf 'child_got_lock\n' > "$lock_probe"
    flock -u 8
  else
    printf 'child_blocked\n' > "$lock_probe"
  fi
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-lock-held

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-locktest --reason "done" --evidence x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "關閉：加入檔案鎖協定後，正常關閉流程依然成功（rc=0）"
else
  bad "關閉：得到 rc=$rc"
fi
if [ -s "$lock_probe" ]; then
  pass "關閉：鎖持有探測樁真的執行並寫出了結果（不是空檔案，heredoc 展開正確）"
else
  bad "關閉：鎖持有探測樁沒有寫出任何內容，探測沒有真的執行，這條斷言測不出任何東西"
fi
lock_probe_result="$(cat "$lock_probe" 2>/dev/null || true)"
if [ "$lock_probe_result" = "child_blocked" ]; then
  pass "關閉：tab close 執行期間，另一個行程對同一把鎖的非阻塞嘗試確實取不到——鎖真的在整段關閉序列期間被持有"
else
  bad "關閉：探測結果是 '$lock_probe_result'，鎖沒有在關閉序列期間被持有"
fi
if [ -e "$lock_target" ]; then
  bad "關閉：成功關閉後鎖檔還留著，成了指不到任何現存記錄的孤兒檔：$lock_target"
else
  pass "關閉：成功關閉後連同鎖檔一併移除，不留孤兒鎖檔"
fi

# ===== shutdown-worker.sh：done 的核對閘門（--verify-issue／
#      --verify-pr）=====
# 這一節會走到 gh。真實 gh 位於 /usr/bin/gh，在本套件的 PATH
#（樁目錄＋/usr/bin:/bin）上會被找到；跑到真的 gh 就是對 GitHub 發網路
# 請求，所以和 herdr 一樣建樁、並且每次改樁都用 hat_assert_gh_stubbed
# 確認 gh 這個名字解析到樁。樁依第一個引數（issue／pr）讀
# $GH_RESP/<kind>.{rc,out,err} 決定回應，每次呼叫記到 $GH_CALL_LOG，供
# 「參數錯誤時 gh 完全沒被呼叫」的斷言使用。
GH_RESP="$T/gh-resp"
GH_CALL_LOG="$T/gh-call-log"
mkdir -p "$GH_RESP"

hat_assert_gh_stubbed() {
  local stub_dir="$1" section="${2:-}" resolved
  [ -n "$section" ] || { bad "PATH guard: gh 沒有給本節名稱"; return; }
  resolved="$(command -v gh || true)"
  if [ "$resolved" != "$stub_dir/gh" ]; then
    bad "PATH guard[$section]: gh 解析到 '$resolved'，不是樁"
    # 缺樁就停：繼續跑下去會讓後面的案例打到真的 gh（網路）。
    exit 1
  fi
}

cat > "$STUB_BIN/gh" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$GH_CALL_LOG"
if [ -f "$GH_RESP/lock-target" ]; then
  if [ -e "\$(cat "$GH_RESP/lock-target")" ]; then
    printf 'lock_file_exists\n' > "$GH_RESP/lock-probe"
  else
    printf 'no_lock_file\n' > "$GH_RESP/lock-probe"
  fi
fi
kind="\$1"
[ -f "$GH_RESP/\$kind.err" ] && cat "$GH_RESP/\$kind.err" >&2
[ -f "$GH_RESP/\$kind.out" ] && cat "$GH_RESP/\$kind.out"
exit "\$(cat "$GH_RESP/\$kind.rc" 2>/dev/null || echo 99)"
STUB
chmod +x "$STUB_BIN/gh"
hat_assert_gh_stubbed "$STUB_BIN" shutdown-verify-setup

# set_gh <issue|pr> <rc> <stdout> <stderr>：設定樁對這一種 gh 子指令的回應
set_gh() {
  printf '%s' "$2" > "$GH_RESP/$1.rc"
  printf '%s' "$3" > "$GH_RESP/$1.out"
  printf '%s' "$4" > "$GH_RESP/$1.err"
  hat_assert_gh_stubbed "$STUB_BIN" "shutdown-verify-$1"
}

# mk_vworker <name> <序號字母>：建立一個可被正常關閉的 worker 記錄
mk_vworker() {
  printf '{"pane_id":"w3N:pV%s","held":false,"tab_id":"w3N:tV%s","stage":"running"}' "$2" "$2" \
    > "$REG/workers/$1.json"
}

cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-verify

V_ISSUE='https://github.com/example-owner/example-repo/issues/42'
V_PR='https://github.com/example-owner/example-repo/pull/43'
V_SHA='0123456789abcdef0123456789abcdef01234567'
PR_MERGED_JSON="{\"baseRefName\":\"main\",\"mergeCommit\":{\"oid\":\"$V_SHA\"},\"mergedAt\":\"2026-12-14T04:26:25Z\",\"state\":\"MERGED\"}"
EV_ISSUE="issue=$V_ISSUE state=CLOSED"
EV_PR="pr=$V_PR state=MERGED base=main sha=$V_SHA at=2026-12-14T04:26:25Z"

# ---- issue CLOSED + PR MERGED：成功，證據由腳本產生並歸檔 ----
mk_vworker w3n-vboth A
set_gh issue 0 '{"state":"CLOSED"}' ''
set_gh pr 0 "$PR_MERGED_JSON" ''
: > "$HERDR_FULL_ARGS"; : > "$GH_CALL_LOG"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vboth --reason "done" --verify-issue "$V_ISSUE" --verify-pr "$V_PR" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "核對閘門：issue CLOSED 且 PR MERGED 時成功關閉（rc=0）"
else
  bad "核對閘門：兩者皆完成卻得到 rc=$rc"
fi
if [ "$(jq -r '.evidence' "$REG/handoff/w3n-vboth.json" 2>/dev/null)" = "$EV_ISSUE $EV_PR" ]; then
  pass "核對閘門：歸檔的 .evidence 是腳本產生的字串，issue 在前、以一個空白串接"
else
  bad "核對閘門：歸檔的 .evidence 不符預期：$(jq -r '.evidence' "$REG/handoff/w3n-vboth.json" 2>/dev/null)"
fi
if grep -qxF "verified $EV_ISSUE $EV_PR" <<< "$vout"; then
  pass "核對閘門：stdout 有 verified 行"
else
  bad "核對閘門：stdout 沒有預期的 verified 行：$vout"
fi
if [ "$(printf '%s\n' "$vout" | tail -n 1)" = "to=w3n-vboth reason=done tab=w3N:tVA closed" ] \
   && [ "$(printf '%s\n' "$vout" | head -n 1)" = "verified $EV_ISSUE $EV_PR" ]; then
  pass "核對閘門：verified 行固定在 to=... closed 之前"
else
  bad "核對閘門：stdout 行序不符預期：$vout"
fi
if grep -q 'tab close w3N:tVA' "$HERDR_FULL_ARGS"; then
  pass "核對閘門：成功路徑呼叫了 tab close"
else
  bad "核對閘門：成功卻沒有呼叫 tab close"
fi
if grep -qxF "issue view $V_ISSUE --json state" "$GH_CALL_LOG" \
   && grep -qxF "pr view $V_PR --json state,mergedAt,mergeCommit,baseRefName" "$GH_CALL_LOG"; then
  pass "核對閘門：gh 以約定的子指令與 --json 欄位查詢"
else
  bad "核對閘門：gh 呼叫形式不符：$(cat "$GH_CALL_LOG")"
fi
if [ ! -e "$REG/workers/w3n-vboth.json" ]; then
  pass "核對閘門：成功後原始記錄已從 workers/ 移除"
else
  bad "核對閘門：成功後 workers/ 記錄還在"
fi

# ---- 只給 issue ----
mk_vworker w3n-vissue B
set_gh issue 0 '{"state":"CLOSED"}' ''
: > "$HERDR_FULL_ARGS"; : > "$GH_CALL_LOG"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vissue --reason "done" --verify-issue "$V_ISSUE" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(jq -r '.evidence' "$REG/handoff/w3n-vissue.json" 2>/dev/null)" = "$EV_ISSUE" ] \
   && grep -qxF "verified $EV_ISSUE" <<< "$vout" && grep -q 'tab close w3N:tVB' "$HERDR_FULL_ARGS"; then
  pass "核對閘門：只給 --verify-issue 成功（證據字串、verified 行、tab close 皆符合）"
else
  bad "核對閘門：只給 issue 的成功路徑不符預期（rc=$rc evidence=$(jq -r '.evidence' "$REG/handoff/w3n-vissue.json" 2>/dev/null) out=$vout）"
fi
if [ "$(grep -c . "$GH_CALL_LOG")" -eq 1 ]; then
  pass "核對閘門：只給 issue 時只查 issue，沒有去查 PR"
else
  bad "核對閘門：只給 issue 卻呼叫了 gh $(grep -c . "$GH_CALL_LOG") 次"
fi

# ---- 只給 PR ----
mk_vworker w3n-vpr C
set_gh pr 0 "$PR_MERGED_JSON" ''
: > "$HERDR_FULL_ARGS"; : > "$GH_CALL_LOG"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vpr --reason "done" --verify-pr "$V_PR" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(jq -r '.evidence' "$REG/handoff/w3n-vpr.json" 2>/dev/null)" = "$EV_PR" ] \
   && grep -qxF "verified $EV_PR" <<< "$vout" && grep -q 'tab close w3N:tVC' "$HERDR_FULL_ARGS"; then
  pass "核對閘門：只給 --verify-pr 成功（證據字串含 base／sha／at）"
else
  bad "核對閘門：只給 PR 的成功路徑不符預期（rc=$rc evidence=$(jq -r '.evidence' "$REG/handoff/w3n-vpr.json" 2>/dev/null) out=$vout）"
fi

# ---- --verify-pr-base：base 相符時成功，證據含 base= ----
mk_vworker w3n-vbaseok D1
set_gh pr 0 "$PR_MERGED_JSON" ''
: > "$HERDR_FULL_ARGS"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vbaseok --reason "done" --verify-pr "$V_PR" --verify-pr-base main 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(jq -r '.evidence' "$REG/handoff/w3n-vbaseok.json" 2>/dev/null)" = "$EV_PR" ] \
   && grep -qxF "verified $EV_PR" <<< "$vout" && grep -q 'tab close w3N:tVD1' "$HERDR_FULL_ARGS"; then
  pass "核對閘門：--verify-pr-base 與 PR 的 base 相符時成功，證據含 base=main"
else
  bad "核對閘門：base 相符的成功路徑不符預期（rc=$rc evidence=$(jq -r '.evidence' "$REG/handoff/w3n-vbaseok.json" 2>/dev/null) out=$vout）"
fi

# ---- gh 結束碼 0、stderr 有警告文字、stdout 是合法 JSON：應成功，警告
#      不得混進 JSON 或證據字串（保護 `2>"$errfile"` 的分流）----
mk_vworker w3n-vwarn D2
set_gh issue 0 '{"state":"CLOSED"}' 'warning: a new release of gh is available'
: > "$HERDR_FULL_ARGS"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vwarn --reason "done" --verify-issue "$V_ISSUE" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$(jq -r '.evidence' "$REG/handoff/w3n-vwarn.json" 2>/dev/null)" = "$EV_ISSUE" ] \
   && grep -qxF "verified $EV_ISSUE" <<< "$vout"; then
  pass "核對閘門：gh 結束碼 0 而 stderr 有警告時仍成功，警告沒有混進證據字串"
else
  bad "核對閘門：gh 的 stderr 警告讓成功路徑壞掉（rc=$rc evidence=$(jq -r '.evidence' "$REG/handoff/w3n-vwarn.json" 2>/dev/null) out=$vout）"
fi

# ---- 核對通過後仍被 delivered 守衛擋下：以 4 結束，沒有 verified 行，
#      registry 不動 ----
mk_vworker w3n-vdeliv D3
jq '.stage = "delivered"' "$REG/workers/w3n-vdeliv.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-vdeliv.json"
set_gh issue 0 '{"state":"CLOSED"}' ''
: > "$HERDR_FULL_ARGS"; : > "$GH_CALL_LOG"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vdeliv --reason "done" --verify-issue "$V_ISSUE" 2>"$T/vdeliv-err")" || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "核對閘門：核對通過但 stage 是 delivered 時以 4 結束"
else
  bad "核對閘門：delivered 的 worker 得到 rc=$rc"
fi
if grep -q 'delivered' "$T/vdeliv-err"; then
  pass "核對閘門：被 delivered 守衛擋下時 stderr 說明是 delivered 關卡"
else
  bad "核對閘門：擋下的原因不是 delivered 守衛：$(cat "$T/vdeliv-err")"
fi
if [ "$(grep -c . "$GH_CALL_LOG")" -eq 1 ]; then
  pass "核對閘門：gh 恰被呼叫一次，代表核對確實通過之後才被 delivered 守衛擋下"
else
  bad "核對閘門：gh 呼叫次數不是 1：$(cat "$GH_CALL_LOG")"
fi
case "$vout" in
  *verified*) bad "核對閘門：被 delivered 守衛擋下卻印出 verified：$vout" ;;
  *) pass "核對閘門：被 delivered 守衛擋下時 stdout 沒有 verified 行" ;;
esac
if [ -e "$REG/workers/w3n-vdeliv.json" ] && [ ! -e "$REG/handoff/w3n-vdeliv.json" ] && ! grep -q 'tab close' "$HERDR_FULL_ARGS"; then
  pass "核對閘門：被 delivered 守衛擋下時記錄仍在 workers/、沒有歸檔、沒有關 tab"
else
  bad "核對閘門：delivered 守衛擋下時動到了 registry 或關了 tab"
fi

# vgate_refuses <名稱> <序號字母> <預期 rc> <預期 stderr 片段> <描述> -- <本腳本參數...>
# 共用的「被拒絕」斷言：rc 符合、stderr 含指定片段、沒有 tab close、
# workers/ 記錄還在、沒有歸檔。
vgate_refuses() {
  local name="$1" letter="$2" want_rc="$3" want_msg="$4" desc="$5" vrc=0 verr
  shift 6
  mk_vworker "$name" "$letter"
  : > "$HERDR_FULL_ARGS"
  bash "$SCRIPTS/shutdown-worker.sh" --to "$name" "$@" >/dev/null 2>"$T/vgate-err" || vrc=$?
  verr="$(cat "$T/vgate-err")"
  if [ "$vrc" -eq "$want_rc" ]; then
    pass "核對閘門：$desc 以 $want_rc 結束"
  else
    bad "核對閘門：$desc 得到 rc=$vrc（預期 $want_rc）：$verr"
  fi
  case "$verr" in
    *"$want_msg"*) pass "核對閘門：$desc 的訊息含「$want_msg」" ;;
    *) bad "核對閘門：$desc 的訊息不含「$want_msg」：$verr" ;;
  esac
  if grep -q 'tab close' "$HERDR_FULL_ARGS"; then
    bad "核對閘門：$desc 卻呼叫了 tab close"
  else
    pass "核對閘門：$desc 不關 tab"
  fi
  if [ -e "$REG/workers/$name.json" ] && [ ! -e "$REG/handoff/$name.json" ]; then
    pass "核對閘門：$desc 時記錄仍在 workers/、沒有歸檔"
  else
    bad "核對閘門：$desc 動到了 registry"
  fi
}

# ---- 狀態不符：以 4 結束，訊息印實際 state ----
set_gh issue 0 '{"state":"OPEN"}' ''
: > "$GH_CALL_LOG"
vgate_refuses w3n-vopen D 4 'OPEN' "issue 為 OPEN" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh pr 0 '{"baseRefName":"main","mergeCommit":null,"mergedAt":null,"state":"OPEN"}' ''
vgate_refuses w3n-vpropen E 4 'OPEN' "PR 為 OPEN" -- --reason "done" --verify-pr "$V_PR"

set_gh pr 0 '{"baseRefName":"main","mergeCommit":null,"mergedAt":null,"state":"CLOSED"}' ''
vgate_refuses w3n-vprclosed F 4 'CLOSED' "PR 未合併就 CLOSED" -- --reason "done" --verify-pr "$V_PR"

# 兩者都給、issue 未完成：不得因為 PR 已合併就放行
set_gh issue 0 '{"state":"OPEN"}' ''
set_gh pr 0 "$PR_MERGED_JSON" ''
vgate_refuses w3n-vmixed G 4 'OPEN' "issue 未完成但 PR 已合併" -- --reason "done" --verify-issue "$V_ISSUE" --verify-pr "$V_PR"

# ---- gh 本身失敗：以 1 結束，附 gh 的 stderr 原文 ----
set_gh issue 1 '' 'GraphQL: Could not resolve to an issue or pull request with the number of 999999. (repository.issue)'
vgate_refuses w3n-vghfail H 1 'Could not resolve to an issue or pull request with the number of 999999' "gh 查詢失敗（結束碼非 0）" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh issue 0 'not json at all' ''
vgate_refuses w3n-vbadjson I 1 '無法解析或結構不符' "gh 輸出不是 JSON" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh issue 0 '{}' ''
vgate_refuses w3n-vnostate J 1 '缺少欄位' "gh 輸出缺 state 欄位" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh pr 0 '{"baseRefName":"main","mergeCommit":null,"mergedAt":"2026-12-14T04:26:25Z","state":"MERGED"}' ''
vgate_refuses w3n-vnosha K 1 '缺少欄位' "PR 已 MERGED 但缺 mergeCommit" -- --reason "done" --verify-pr "$V_PR"

set_gh issue 0 'null' ''
vgate_refuses w3n-vnull a7 1 '無法解析或結構不符' "gh 輸出是 JSON null" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh issue 0 '' ''
vgate_refuses w3n-vempty a8 1 '無法解析或結構不符' "gh 結束碼 0 但輸出是空的" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh issue 0 '[]' ''
vgate_refuses w3n-varr a1 1 '無法解析或結構不符' "gh 輸出是 JSON 但不是物件（[]）" -- --reason "done" --verify-issue "$V_ISSUE"

set_gh pr 1 '' 'GraphQL: Could not resolve to a PullRequest with the number of 999999. (repository.pullRequest)'
vgate_refuses w3n-vprghfail a2 1 'Could not resolve to a PullRequest with the number of 999999' "PR 側 gh 查詢失敗（結束碼非 0）" -- --reason "done" --verify-pr "$V_PR"

set_gh pr 0 'not json at all' ''
vgate_refuses w3n-vprbadjson a3 1 '無法解析或結構不符' "PR 側 gh 輸出不是 JSON" -- --reason "done" --verify-pr "$V_PR"

set_gh pr 0 '{}' ''
vgate_refuses w3n-vprnostate a4 1 '缺少欄位' "PR 側 gh 輸出缺 state 欄位" -- --reason "done" --verify-pr "$V_PR"

set_gh pr 0 '{"baseRefName":"main","mergeCommit":"0123abcd","mergedAt":"2026-12-14T04:26:25Z","state":"MERGED"}' ''
vgate_refuses w3n-vprbadshape a5 1 '無法解析或結構不符' "PR 已 MERGED 但 mergeCommit 是字串而非物件" -- --reason "done" --verify-pr "$V_PR"

# PR 缺欄位：baseRefName 無條件讀取，不帶 --verify-pr-base 也一樣；
# mergedAt 是 null 視同缺欄位。訊息帶欄位路徑，確認擋下的是預期的欄位。
set_gh pr 0 "{\"mergeCommit\":{\"oid\":\"$V_SHA\"},\"mergedAt\":\"2026-12-14T04:26:25Z\",\"state\":\"MERGED\"}" ''
vgate_refuses w3n-vnobase d1 1 '缺少欄位 .baseRefName' "PR 已 MERGED 但缺 baseRefName（帶 --verify-pr-base）" -- --reason "done" --verify-pr "$V_PR" --verify-pr-base main
vgate_refuses w3n-vnobase2 d2 1 '缺少欄位 .baseRefName' "PR 已 MERGED 但缺 baseRefName（不帶 --verify-pr-base）" -- --reason "done" --verify-pr "$V_PR"

set_gh pr 0 "{\"baseRefName\":\"main\",\"mergeCommit\":{\"oid\":\"$V_SHA\"},\"mergedAt\":null,\"state\":\"MERGED\"}" ''
vgate_refuses w3n-vnomergedat d3 1 '缺少欄位 .mergedAt' "PR 已 MERGED 但 mergedAt 是 null" -- --reason "done" --verify-pr "$V_PR"

set_gh issue 0 '{"state":"CLOSED"}' ''
set_gh pr 0 '{"baseRefName":"main","mergeCommit":null,"mergedAt":null,"state":"OPEN"}' ''
vgate_refuses w3n-vmixed2 a6 4 'OPEN' "issue 已 CLOSED 但 PR 還是 OPEN" -- --reason "done" --verify-issue "$V_ISSUE" --verify-pr "$V_PR"

# ---- --verify-pr-base：base 不符以 4 結束，訊息印實際 base 與需要的 base ----
set_gh pr 0 "$PR_MERGED_JSON" ''
vgate_refuses w3n-vbasebad b1 4 'base 是 main（需要 develop）' "PR 已合併但 base 不是指定分支" -- --reason "done" --verify-pr "$V_PR" --verify-pr-base develop

# ---- 呼叫端用錯：以 2 結束，且 gh 完全沒被呼叫 ----
set_gh issue 0 '{"state":"CLOSED"}' ''
set_gh pr 0 "$PR_MERGED_JSON" ''
: > "$GH_CALL_LOG"
vhandoff="$T/verify-handoff.md"; printf 'x\n' > "$vhandoff"
vgate_refuses w3n-vbad1 L 2 '完整 issue URL' "--verify-issue 給了非 https 的 URL" -- --reason "done" --verify-issue 'http://github.com/example-owner/example-repo/issues/42'
vgate_refuses w3n-vbad2 M 2 '完整 issue URL' "--verify-issue 缺編號" -- --reason "done" --verify-issue 'https://github.com/example-owner/example-repo/issues/'
vgate_refuses w3n-vbad3 N 2 '完整 PR URL' "--verify-pr 的 URL 後面帶了多餘字元" -- --reason "done" --verify-pr "${V_PR}/files"
vgate_refuses w3n-vbad4 O 2 '完整 issue URL' "--verify-issue 給了 PR URL（種類放錯）" -- --reason "done" --verify-issue "$V_PR"
vgate_refuses w3n-vbad5 P 2 '完整 PR URL' "--verify-pr 給了 issue URL（種類放錯）" -- --reason "done" --verify-pr "$V_ISSUE"
vgate_refuses w3n-vbad6 Q 2 '互斥' "--evidence 與 --verify-issue 同時給" -- --reason "done" --evidence x --verify-issue "$V_ISSUE"
vgate_refuses w3n-vbad7 R 2 '互斥' "--evidence 與 --verify-pr 同時給" -- --reason "done" --evidence x --verify-pr "$V_PR"
vgate_refuses w3n-vbad8 S 2 '只能搭配 --reason done' "abandon 搭配 --verify-issue" -- --reason abandon --handoff-file "$vhandoff" --verify-issue "$V_ISSUE"
vgate_refuses w3n-vbad9 T 2 '只能搭配 --reason done' "superseded 搭配 --verify-pr" -- --reason superseded --handoff-file "$vhandoff" --verify-pr "$V_PR"
vgate_refuses w3n-vdup1 W 2 '只能給一次' "--verify-issue 重複給" -- --reason "done" --verify-issue "$V_ISSUE" --verify-issue "$V_ISSUE"
vgate_refuses w3n-vdup2 X 2 '只能給一次' "--verify-pr 重複給" -- --reason "done" --verify-pr "$V_PR" --verify-pr "$V_PR"
vgate_refuses w3n-vbadA U 2 '--verify-issue／--verify-pr' "done 的 --evidence 與 --verify-* 兩者皆缺" -- --reason "done"
vgate_refuses w3n-vbase1 b2 2 '只能搭配 --verify-pr' "--verify-pr-base 沒有 --verify-pr" -- --reason "done" --verify-issue "$V_ISSUE" --verify-pr-base main
vgate_refuses w3n-vbase2 b3 2 '只能給一次' "--verify-pr-base 重複給" -- --reason "done" --verify-pr "$V_PR" --verify-pr-base main --verify-pr-base main
vgate_refuses w3n-vbase3 b4 2 '值不得為空' "--verify-pr-base 給空值" -- --reason "done" --verify-pr "$V_PR" --verify-pr-base ""
vgate_refuses w3n-vbase5 b6 2 '互斥' "--evidence 搭配 --verify-pr-base、沒有 --verify-pr" -- --reason "done" --evidence x --verify-pr-base main
vgate_refuses w3n-vbase4 b5 2 '只能搭配 --reason done' "abandon 搭配 --verify-pr-base" -- --reason abandon --handoff-file "$vhandoff" --verify-pr "$V_PR" --verify-pr-base main
vgate_refuses w3n-vempty1 c1 2 '值不得為空' "--verify-issue 給空值再給一次正確的（想繞過只能給一次）" -- --reason "done" --verify-issue "" --verify-issue "$V_ISSUE"
vgate_refuses w3n-vempty2 c2 2 '值不得為空' "--verify-pr 給空值" -- --reason "done" --verify-pr ""
vgate_refuses w3n-vempty3 c3 2 '互斥' "--evidence 給空值再搭配 --verify-issue（想繞過互斥）" -- --reason "done" --evidence "" --verify-issue "$V_ISSUE"
vgate_refuses w3n-vempty4 c4 2 '互斥' "--verify-issue 在前、--evidence 給空值在後（想繞過互斥）" -- --reason "done" --verify-issue "$V_ISSUE" --evidence ""
if [ -s "$GH_CALL_LOG" ]; then
  bad "核對閘門：呼叫端用錯的案例卻呼叫了 gh：$(cat "$GH_CALL_LOG")"
else
  pass "核對閘門：所有以 2 結束的案例都沒有呼叫 gh"
fi

# 名稱格式驗證早於核對：不合格的 --to 不會讓 gh 被呼叫
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to '../evil' --reason "done" --verify-issue "$V_ISSUE" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && [ ! -s "$GH_CALL_LOG" ]; then
  pass "核對閘門：--to 名稱格式不符時以 2 結束，且沒有呼叫 gh"
else
  bad "核對閘門：不合格的 --to 得到 rc=$rc，或 gh 被呼叫了：$(cat "$GH_CALL_LOG")"
fi

# ---- 核對發生在取得檔案鎖之前：gh 被呼叫時，鎖檔還不存在 ----
mk_vworker w3n-vlock V
printf '%s' "$REG/workers/w3n-vlock.json.lock" > "$GH_RESP/lock-target"
: > "$GH_RESP/lock-probe"
set_gh issue 0 '{"state":"CLOSED"}' ''
rc=0; bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vlock --reason "done" --verify-issue "$V_ISSUE" >/dev/null 2>&1 || rc=$?
rm -f "$GH_RESP/lock-target"
if [ "$rc" -eq 0 ] && [ "$(cat "$GH_RESP/lock-probe")" = "no_lock_file" ]; then
  pass "核對閘門：gh 查詢時還沒取得檔案鎖（鎖檔尚未建立），網路查詢不佔住看門狗也要用的鎖"
else
  bad "核對閘門：鎖時機不符（rc=$rc probe=$(cat "$GH_RESP/lock-probe")）"
fi

# ---- 核對通過、但 tab close 失敗：不得印 verified ----
# verified 行排在關閉與歸檔之後，關閉失敗時它會謊稱已核對並關閉。腳本在
# tab close 失敗時經 errexit 以 hat_herdr 的映射碼（herdr 拒絕為 6）結束。
mk_vworker w3n-vclosefail F
set_gh issue 0 '{"state":"CLOSED"}' ''
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "tab close")
    printf '{"error":{"code":"tab_not_found","message":"樁刻意製造的關閉失敗"}}' >&2
    exit 1
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-verify-close-fail
: > "$HERDR_FULL_ARGS"
rc=0; vout="$(bash "$SCRIPTS/shutdown-worker.sh" --to w3n-vclosefail --reason "done" --verify-issue "$V_ISSUE" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 6 ]; then
  pass "核對閘門：核對通過但 tab close 失敗時以 6 結束"
else
  bad "核對閘門：核對通過但 tab close 失敗，得到 rc=$rc（預期 6）"
fi
case "$vout" in
  *verified*) bad "核對閘門：tab close 失敗卻印出 verified：$vout" ;;
  *) pass "核對閘門：tab close 失敗時 stdout 沒有 verified 行" ;;
esac
if grep -q 'tab close w3N:tVF' "$HERDR_FULL_ARGS"; then
  pass "核對閘門：tab close 失敗的案例確實走到了 tab close（核對已通過）"
else
  bad "核對閘門：沒有呼叫 tab close，這個案例沒有走到關閉：$(cat "$HERDR_FULL_ARGS")"
fi
if [ -e "$REG/workers/w3n-vclosefail.json" ] && [ ! -e "$REG/handoff/w3n-vclosefail.json" ]; then
  pass "核對閘門：tab close 失敗時記錄仍在 workers/、沒有歸檔"
else
  bad "核對閘門：tab close 失敗卻動到了 registry"
fi
# 還原成本節原本的成功樁，後面的節不受影響
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
hat_assert_herdr_stubbed "$STUB_BIN" shutdown-verify-restore

# ---- 收尾：gh 樁刻意保留，改成「任何呼叫都失敗」----
# 不移除：移除後 PATH 上的 gh 會重新解析到 /usr/bin/gh，後面不相關的節
# 若意外走到 gh，就會對 GitHub 發真實網路請求，而且不會有任何訊號。保留
# 一個以 99 結束並印出訊息的樁，這類意外會變成明確的失敗，而不是悄悄打
# 到網路。
cat > "$STUB_BIN/gh" <<'STUB'
#!/usr/bin/env bash
printf 'gh 樁：這個位置不該呼叫 gh（%s）\n' "$*" >&2
exit 99
STUB
chmod +x "$STUB_BIN/gh"
hat_assert_gh_stubbed "$STUB_BIN" shutdown-verify-teardown

# ===== set-worker-field.sh：帶守衛的欄位設定（缺口一）=====
# 起始準備：不依賴前面小節留下的狀態（同其餘小節「起始準備」的既有作
# 法）。w3n-fieldtest 是屬於本 workspace 的正常 worker；
# w3n-otherws-field 的 pane_id 屬於別的 workspace，專門給 workspace 邊
# 界那條斷言用。本腳本不呼叫任何 herdr 子指令，不需要另外裝 herdr
# 樁——PATH 全程只有樁目錄（見本檔開頭「樁遮蔽的結構性修法」一節），
# 若本腳本的某條路徑意外呼叫了 herdr，找不到對應樁只會直接失敗，不會
# 悄悄打到真正的 herdr。
printf '{"pane_id":"w3N:pFT","tab_id":"w3N:tFT","held":false}' \
  > "$REG/workers/w3n-fieldtest.json"
printf '{"pane_id":"otherws:p1","tab_id":"otherws:t1","held":false}' \
  > "$REG/workers/w3n-otherws-field.json"
rm -f "$REG/workers/w3n-nosuchworker.json"

# ---- 環境前提：HERDR_ENV 不是 "1" 時以 3 結束（守衛順序第一關）----
rc=0; ( unset HERDR_ENV; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage --value running ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 3 ]; then
  pass "set-worker-field：HERDR_ENV 不是 1 時以 3 結束"
else
  bad "set-worker-field：得到 rc=$rc"
fi

# ---- 三項全部必填 ----
rc=0; bash "$SCRIPTS/set-worker-field.sh" --field stage --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-worker-field：--to 必填"; else bad "set-worker-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-worker-field：--field 必填"; else bad "set-worker-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-worker-field：--value 必填"; else bad "set-worker-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage --value running --bogus x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-worker-field：未知參數以 2 拒絕"; else bad "set-worker-field：得到 rc=$rc"; fi

# ---- 本腳本自己的欄位白名單，比 hat_json_set 的白名單更窄：座標類欄
#      位（例如 .pane_id，由 launch-worker.sh 專責寫入）與完全不存在
#      的欄位都要被拒絕，不能透過本腳本繞道寫入 ----
rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field pane_id --value "w3N:hijack" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "set-worker-field：白名單外的座標類欄位（.pane_id）以 2 拒絕，不能繞過 launch-worker.sh 專責寫入"
else
  bad "set-worker-field：得到 rc=$rc（座標欄位被本腳本繞道寫入了）"
fi

rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field no_such_field --value x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "set-worker-field：完全不存在的欄位以 2 拒絕"
else
  bad "set-worker-field：得到 rc=$rc"
fi

# ---- .stage 的值只放行設計定義的生命週期關卡名稱 ----
rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage --value not-a-real-stage >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "set-worker-field：.stage 的值不在生命週期關卡清單內時以 2 拒絕"
else
  bad "set-worker-field：得到 rc=$rc（寫錯字的關卡名被接受了）"
fi

# ---- 名稱格式驗證早於組 registry 路徑 ----
rc=0; bash "$SCRIPTS/set-worker-field.sh" --to '../evil' --field stage --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "set-worker-field：--to 名稱格式不符時以 2 拒絕"
else
  bad "set-worker-field：格式不符的名稱被接受（rc=$rc）"
fi

# ---- registry 缺漏：--to 格式合法但沒有對應的 worker 記錄 ----
rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-nosuchworker --field stage --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "set-worker-field：目標 worker 沒有記錄時以 5 結束"
else
  bad "set-worker-field：得到 rc=$rc"
fi

# ---- workspace 邊界：座標屬於別的 workspace 時以 4 拒絕，早於任何寫
#      入 ----
rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-otherws-field --field stage --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "set-worker-field：目標不屬於本 workspace 時以 4 拒絕"
else
  bad "set-worker-field：得到 rc=$rc"
fi
if [ "$(jq -r '.stage // empty' "$REG/workers/w3n-otherws-field.json")" = "" ]; then
  pass "set-worker-field：workspace 守衛擋下之後，.stage 真的沒有被寫入"
else
  bad "set-worker-field：workspace 守衛沒擋住，.stage 被寫進了別的 workspace 的記錄"
fi

# ---- 獨立審查修正：自我續租的呼叫位置——本地守衛（含 workspace 邊
#      界，本腳本最後一道本地守衛）擋下時完全不呼叫任何 herdr；正常呼
#      叫時仍會觸發續租（見 lib/common.sh hat_renew_orchestrator_name
#      呼叫端一致性）----
HERDR_FULL_ARGS="$T/herdr-full-args-set-worker-field-guard"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" set-worker-field-renew-position-guard

rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-otherws-field --field stage --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then
  pass "set-worker-field：workspace 邊界（最後一道本地守衛）擋下時仍以 4 結束"
else
  bad "set-worker-field：得到 rc=$rc"
fi
if grep -Eq 'agent (get|rename)' "$HERDR_FULL_ARGS"; then
  bad "set-worker-field：workspace 邊界擋下時仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
else
  pass "set-worker-field：所有本地守衛（含 workspace 邊界）擋下時，完全不呼叫任何 herdr（自我續租已移到守衛之後）"
fi

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage --value running >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "set-worker-field：正常呼叫（守衛全數放行）仍以 0 結束"
else
  bad "set-worker-field：得到 rc=$rc"
fi
if grep -q 'agent get w3N:p1' "$HERDR_FULL_ARGS"; then
  pass "set-worker-field：正常呼叫仍會觸發自我續租（agent get），移動位置沒有讓續租失效"
else
  bad "set-worker-field：正常呼叫沒有觸發自我續租：$(cat "$HERDR_FULL_ARGS")"
fi

# ---- 成功路徑：四個欄位都寫得進去 ----
for stage_value in running delivered closing closed; do
  rc=0; out="$(bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage --value "$stage_value" 2>&1)" || rc=$?
  recorded="$(jq -r '.stage' "$REG/workers/w3n-fieldtest.json")"
  if [ "$rc" -eq 0 ] && [ "$recorded" = "$stage_value" ]; then
    pass "set-worker-field：.stage 接受生命週期關卡值 '$stage_value'"
  else
    bad "set-worker-field：.stage='$recorded'（預期 '$stage_value'），rc=$rc，out='$out'"
  fi
done

expected_stage_out="to=w3n-fieldtest field=stage set"
last_out="$(bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field stage --value running 2>&1)"
if [ "$last_out" = "$expected_stage_out" ]; then
  pass "set-worker-field：成功時 stdout 印出 to／field 的固定格式"
else
  bad "set-worker-field：輸出是 '$last_out'，預期 '$expected_stage_out'"
fi

bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field completion_criteria --value '一個 PR 已合併到 main' >/dev/null 2>&1
recorded_cc="$(jq -r '.completion_criteria' "$REG/workers/w3n-fieldtest.json")"
if [ "$recorded_cc" = "一個 PR 已合併到 main" ]; then
  pass "set-worker-field：.completion_criteria 正確寫入（自由文字，不驗內容）"
else
  bad "set-worker-field：.completion_criteria='$recorded_cc'"
fi

bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field delivery_point --value 'https://example.invalid/pr/42' >/dev/null 2>&1
recorded_dp="$(jq -r '.delivery_point' "$REG/workers/w3n-fieldtest.json")"
if [ "$recorded_dp" = "https://example.invalid/pr/42" ]; then
  pass "set-worker-field：.delivery_point 正確寫入"
else
  bad "set-worker-field：.delivery_point='$recorded_dp'"
fi

bash "$SCRIPTS/set-worker-field.sh" --to w3n-fieldtest --field end_point --value '整個 epic 收尾' >/dev/null 2>&1
recorded_ep="$(jq -r '.end_point' "$REG/workers/w3n-fieldtest.json")"
if [ "$recorded_ep" = "整個 epic 收尾" ]; then
  pass "set-worker-field：.end_point 正確寫入"
else
  bad "set-worker-field：.end_point='$recorded_ep'"
fi

# ===== set-team-field.sh：team.json 欄位的帶守衛包裝（zsh 下 source common.sh 會失敗）=====
# 起始準備：herdr 樁記錄全部參數並對 `agent get` 回 orchestrator 名稱
# （同上一節的續租位置測試），讓本地守衛「完全不呼叫 herdr」與成功路徑
# 「會觸發自我續租」兩個性質都能從記錄看出來。PATH 全程只有樁目錄
# ＋/usr/bin:/bin，herdr 沒建樁時只會得到 command-not-found。
HERDR_FULL_ARGS="$T/herdr-full-args-set-team-field"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" set-team-field

thin_src="$T/thin-command-source.md"
printf 'thin command\n' > "$thin_src"
jq 'del(.thin_command_source)' "$REG/team.json" > "$T/team-set-team-field.json" && mv "$T/team-set-team-field.json" "$REG/team.json"

rc=0; ( unset HERDR_ENV; bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value "$thin_src" ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 3 ]; then pass "set-team-field：HERDR_ENV 不是 1 時以 3 結束"; else bad "set-team-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-team-field.sh" --value "$thin_src" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-team-field：--field 必填"; else bad "set-team-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-team-field.sh" --field thin_command_source >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-team-field：--value 必填"; else bad "set-team-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value "$thin_src" --bogus x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-team-field：未知參數以 2 拒絕"; else bad "set-team-field：得到 rc=$rc"; fi

before="$(cat "$REG/team.json")"
# --value 給既有的絕對路徑，讓欄位白名單成為唯一能擋下這次呼叫的守衛
rc=0; bash "$SCRIPTS/set-team-field.sh" --field goal_confirmed --value "$thin_src" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ] && [ "$(cat "$REG/team.json")" = "$before" ]; then
  pass "set-team-field：白名單外的欄位（.goal_confirmed，由 set-goal.sh 專責）以 2 拒絕且 team.json 未變"
else
  bad "set-team-field：得到 rc=$rc 或 team.json 被改動"
fi

rc=0; bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value relative/path.md >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-team-field：相對路徑以 2 拒絕"; else bad "set-team-field：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value "$T/no-such-file.md" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "set-team-field：檔案不存在以 2 拒絕"; else bad "set-team-field：得到 rc=$rc"; fi

# ---- 所有本地守衛擋下時完全不呼叫 herdr，team.json 也沒有被寫入 ----
if [ ! -s "$HERDR_FULL_ARGS" ]; then
  pass "set-team-field：所有本地守衛擋下時，完全不呼叫任何 herdr（自我續租排在守衛之後）"
else
  bad "set-team-field：本地守衛擋下時仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
fi
if [ "$(jq -r '.thin_command_source // empty' "$REG/team.json")" = "" ]; then
  pass "set-team-field：守衛擋下之後，.thin_command_source 真的沒有被寫入"
else
  bad "set-team-field：守衛擋下卻寫入了 .thin_command_source"
fi

# ---- registry 缺漏：registry 目錄不存在、或目錄在但 team.json 不在，都要以
#      5 結束（不是 bash 的裸錯誤碼 1），不留下空的 team.json.lock，也不
#      呼叫 herdr（這是最後一道本地守衛，早於自我續租）----
: > "$HERDR_FULL_ARGS"
no_registry_home="$T/team-home-no-registry"
rc=0; AGENT_TEAM_HOME="$no_registry_home" bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value "$thin_src" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "set-team-field：registry 目錄不存在時以 5 結束"
else
  bad "set-team-field：registry 目錄不存在時得到 rc=$rc（預期 5）"
fi
if [ ! -e "$no_registry_home" ]; then
  pass "set-team-field：registry 目錄不存在時沒有建出任何檔案或目錄"
else
  bad "set-team-field：registry 目錄不存在時卻建出了：$(find "$no_registry_home")"
fi

no_team_home="$T/team-home-no-team-json"
no_team_reg="$no_team_home/.tmp/herdr-agent-team/w3N"
mkdir -p "$no_team_reg"
rc=0; AGENT_TEAM_HOME="$no_team_home" bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value "$thin_src" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "set-team-field：registry 在但 team.json 不存在時以 5 結束"
else
  bad "set-team-field：team.json 不存在時得到 rc=$rc（預期 5）"
fi
if [ -z "$(find "$no_team_reg" -mindepth 1)" ]; then
  pass "set-team-field：team.json 不存在時不留下 team.json.lock 等任何檔案"
else
  bad "set-team-field：team.json 不存在時留下了：$(find "$no_team_reg" -mindepth 1)"
fi
if [ ! -s "$HERDR_FULL_ARGS" ]; then
  pass "set-team-field：registry 缺漏擋下時完全不呼叫任何 herdr"
else
  bad "set-team-field：registry 缺漏擋下時仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
fi

# ---- 成功路徑（bash）----
: > "$HERDR_FULL_ARGS"
rc=0; out="$(bash "$SCRIPTS/set-team-field.sh" --field thin_command_source --value "$thin_src" 2>&1)" || rc=$?
recorded="$(jq -r '.thin_command_source // empty' "$REG/team.json")"
if [ "$rc" -eq 0 ] && [ "$out" = "field=thin_command_source set" ] && [ "$recorded" = "$thin_src" ]; then
  pass "set-team-field：bash 下成功寫入 .thin_command_source，stdout 為固定格式"
else
  bad "set-team-field：rc=$rc，out='$out'，.thin_command_source='$recorded'"
fi
if grep -q 'agent get' "$HERDR_FULL_ARGS"; then
  pass "set-team-field：守衛全數放行後會觸發自我續租（agent get）"
else
  bad "set-team-field：成功呼叫沒有觸發自我續租：$(cat "$HERDR_FULL_ARGS")"
fi

# ---- 成功路徑（從 zsh 呼叫）：本腳本存在的理由。zsh 把小寫 path 陣列
#      和 PATH 綁在一起，source common.sh 再呼叫 hat_json_set 會在 zsh
#      下弄壞 PATH 而失敗；直接執行腳本由 shebang 交給 bash，不受影響 ----
if command -v zsh >/dev/null 2>&1; then
  other_src="$T/thin-command-source-zsh.md"
  printf 'thin command zsh\n' > "$other_src"
  rc=0; zsh -c '"$1" --field thin_command_source --value "$2"' _ "$SCRIPTS/set-team-field.sh" "$other_src" >/dev/null 2>&1 || rc=$?
  recorded="$(jq -r '.thin_command_source // empty' "$REG/team.json")"
  if [ "$rc" -eq 0 ] && [ "$recorded" = "$other_src" ]; then
    pass "set-team-field：從 zsh 呼叫同樣以 0 結束並寫入欄位（zsh 下 source common.sh 會失敗的回歸）"
  else
    bad "set-team-field：從 zsh 呼叫 rc=$rc，.thin_command_source='$recorded'"
  fi
else
  # AGENTS.md 把 zsh 列為測試需求：缺了不能靜默略過，這個回歸就是為它而寫
  bad "set-team-field：找不到 zsh，從 zsh 呼叫的回歸測試無法執行（AGENTS.md 要求測試環境裝有 zsh）"
fi

# ===== 橫向：grant-peer.sh／send-peer.sh／wait-peer.sh =====
# 起始準備：重置本節要用到的 worker 記錄，不依賴前面小節留下的狀態（同
# instruct.sh／shutdown-worker.sh 節開頭「起始準備」的既有作法）。
# w3n-frontend／w3n-backend 是任務簡報逐字給的名稱；帶 role 欄位供
# grant-peer.sh 的下行通知取用。
printf '{"pane_id":"w3N:p5","held":false,"role":"frontend"}' > "$REG/workers/w3n-frontend.json"
printf '{"pane_id":"w3N:p2","held":false,"role":"backend"}'  > "$REG/workers/w3n-backend.json"
rm -rf "$REG/peer-log"
mkdir -p "$REG/peer-log"

HERDR_CALL_LOG="$T/herdr-call-log-peer"
HERDR_FULL_ARGS="$T/herdr-full-args-peer"
: > "$HERDR_CALL_LOG"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" peer-channel

# ---- 本任務自行補上：純參數檢查（Produces 有列三支腳本的介面，Step
#      1-3 只涵蓋業務邏輯，沒有排定必填參數與名稱格式的測試步驟）----
rc=0; bash "$SCRIPTS/grant-peer.sh" --to w3n-backend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "grant：--from 必填"; else bad "grant：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/grant-peer.sh" --from w3n-frontend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "grant：--to 必填"; else bad "grant：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/grant-peer.sh" --from '../evil' --to w3n-backend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "grant：--from 名稱格式不符時以 2 拒絕"; else bad "grant：格式不符的 --from 被接受（rc=$rc）"; fi

rc=0; bash "$SCRIPTS/grant-peer.sh" --from w3n-frontend --to '../evil' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "grant：--to 名稱格式不符時以 2 拒絕"; else bad "grant：格式不符的 --to 被接受（rc=$rc）"; fi

rc=0; bash "$SCRIPTS/send-peer.sh" --text x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "send-peer：--to 必填"; else bad "send-peer：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/send-peer.sh" --to w3n-backend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "send-peer：--text 必填"; else bad "send-peer：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/send-peer.sh" --to '../evil' --text x >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "send-peer：--to 名稱格式不符時以 2 拒絕"; else bad "send-peer：格式不符的 --to 被接受（rc=$rc）"; fi

rc=0; bash "$SCRIPTS/wait-peer.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "wait-peer：--peer 必填"; else bad "wait-peer：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout abc >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "wait-peer：--timeout 非數字時以 2 拒絕"; else bad "wait-peer：得到 rc=$rc"; fi

rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --poll abc >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "wait-peer：--poll 非數字時以 2 拒絕"; else bad "wait-peer：得到 rc=$rc"; fi

# ---- 本任務自行補上：AGENT_TEAM_STATE_DIR／AGENT_TEAM_SELF 缺席（worker
#      端環境約束，Global Constraints 明講缺席時接受 --state-dir 明
#      給）----
rc=0; ( unset AGENT_TEAM_STATE_DIR; AGENT_TEAM_SELF=w3n-frontend bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "send-peer：AGENT_TEAM_STATE_DIR 與 --state-dir 都缺席時以 4 結束"; else bad "send-peer：得到 rc=$rc"; fi

rc=0; ( unset AGENT_TEAM_SELF; bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "send-peer：AGENT_TEAM_SELF 缺席時以 4 結束"; else bad "send-peer：得到 rc=$rc"; fi

rc=0; ( unset AGENT_TEAM_STATE_DIR; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 1 --poll 1 ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "wait-peer：AGENT_TEAM_STATE_DIR 與 --state-dir 都缺席時以 4 結束"; else bad "wait-peer：得到 rc=$rc"; fi

# ---- 本任務自行補上：workspace 邊界守衛真的被接上（沿用 instruct.sh／
#      press-approval.sh／shutdown-worker.sh 節既有的 w3n-otherws 記
#      錄，pane_id 指向別的 workspace），且守衛擋下時完全不呼叫 herdr
#      ----
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/grant-peer.sh" --from w3n-otherws --to w3n-backend >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "grant：--from 不屬於本 workspace 時拒絕"; else bad "grant：得到 rc=$rc"; fi
if [ -s "$HERDR_CALL_LOG" ]; then bad "grant：--from workspace 守衛擋下時仍呼叫了 herdr"; else pass "grant：--from workspace 守衛擋下時沒有呼叫 herdr"; fi

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/grant-peer.sh" --from w3n-frontend --to w3n-otherws >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "grant：--to 不屬於本 workspace 時拒絕"; else bad "grant：得到 rc=$rc"; fi
if [ -s "$HERDR_CALL_LOG" ]; then bad "grant：--to workspace 守衛擋下時仍呼叫了 herdr"; else pass "grant：--to workspace 守衛擋下時沒有呼叫 herdr"; fi

: > "$HERDR_CALL_LOG"
rc=0; ( AGENT_TEAM_SELF=w3n-frontend bash "$SCRIPTS/send-peer.sh" --to w3n-otherws --text x ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "send-peer：--to 不屬於本 workspace 時拒絕"; else bad "send-peer：得到 rc=$rc"; fi
if [ -s "$HERDR_CALL_LOG" ]; then bad "send-peer：workspace 守衛擋下時仍呼叫了 herdr"; else pass "send-peer：workspace 守衛擋下時沒有呼叫 herdr"; fi

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-otherws --timeout 1 --poll 1 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "wait-peer：--peer 不屬於本 workspace 時拒絕"; else bad "wait-peer：得到 rc=$rc"; fi
if [ -s "$HERDR_CALL_LOG" ]; then bad "wait-peer：workspace 守衛擋下時仍呼叫了 herdr"; else pass "wait-peer：workspace 守衛擋下時沒有呼叫 herdr"; fi

# ---- Step 1（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi）：未 grant
#      不得送，grant 後放行，且落了紀錄檔 ----
export AGENT_TEAM_SELF=w3n-frontend
rc=0; bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text '欄位叫什麼' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "橫向：未 grant 時拒絕"; else bad "橫向：未 grant 卻送出（rc=$rc）"; fi

: > "$HERDR_FULL_ARGS"
bash "$SCRIPTS/grant-peer.sh" --from w3n-frontend --to w3n-backend >/dev/null 2>&1
rc=0; bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text '欄位叫什麼' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "橫向：grant 後放行"; else bad "橫向：grant 後仍被擋（rc=$rc）"; fi
# shellcheck disable=SC2012 # 檔名全由本測試套件自己控制（self-to-peer 加 mktemp 亂數），不含 ls 處理不了的特殊字元
if [ "$(ls "$REG/peer-log" | wc -l)" -ge 1 ]; then pass "橫向：落了紀錄檔"; else bad "橫向：沒有落檔"; fi

# ---- 本任務自行補上：grant 真的把對方寫進 .grants 清單，且下行通知真
#      的送出並揭露對方的名字與角色（見 grant-peer.sh 檔頭「授權就是揭
#      露位址」一節；簡報只用 send-peer 的放行結果間接驗證，這裡直接驗
#      證機制本身）----
grants_after="$(jq -c '.grants' "$REG/workers/w3n-frontend.json")"
case "$grants_after" in
  *w3n-backend*) pass "grant：.grants 清單真的寫進了 w3n-backend" ;;
  *) bad "grant：.grants 清單內容不對：$grants_after" ;;
esac
grant_notify_line="$(grep -m1 'agent prompt w3n-frontend' "$HERDR_FULL_ARGS")" || true
case "$grant_notify_line" in
  *w3n-backend*backend*) pass "grant：下行通知同時揭露了對方的名字與角色" ;;
  *) bad "grant：下行通知內容不對：$grant_notify_line" ;;
esac

# ---- 本任務自行補上：peer-log 紀錄檔的內容正確（from／to／text／
#      delivery 四個欄位），不是只驗證「有沒有落檔」----
peer_log_entry="$(find "$REG/peer-log" -maxdepth 1 -type f -name '*.json' | head -n1)"
if [ -n "$peer_log_entry" ] && [ -s "$peer_log_entry" ]; then
  pass "橫向：peer-log 紀錄檔真的非空"
else
  bad "橫向：peer-log 紀錄檔是空的或找不到，後面的內容比對測不出任何東西"
fi
log_from="$(jq -r '.from' "$peer_log_entry")"
log_to="$(jq -r '.to' "$peer_log_entry")"
log_text="$(jq -r '.text' "$peer_log_entry")"
log_delivery="$(jq -r '.delivery' "$peer_log_entry")"
if [ "$log_from" = "w3n-frontend" ] && [ "$log_to" = "w3n-backend" ] && [ "$log_text" = '欄位叫什麼' ] && [ "$log_delivery" = "delivered" ]; then
  pass "橫向：peer-log 紀錄檔的 from／to／text／delivery 四個欄位內容正確"
else
  bad "橫向：peer-log 內容不符（from=$log_from to=$log_to text=$log_text delivery=$log_delivery）"
fi

# ---- 本任務自行補上：worker 端環境約束的強制覆蓋——只給
#      launch-worker.sh 實際會注入的那五個變數，完全不設 AGENT_TEAM_HOME，
#      且 cwd 換到跟 registry 根無關的目錄，完整跑一次橫向送出流程（跟
#      report.sh 節同型的 Critical 1 回歸測試，Global Constraints 明訂
#      本任務兩支 worker 端腳本都要有這一條）----
diff_cwd_send="$T/send-peer-diff-cwd"
mkdir -p "$diff_cwd_send"
rc=0
(
  unset AGENT_TEAM_HOME
  cd "$diff_cwd_send" || exit 1
  # 前綴賦值只套用在這一個指令上，理由同 report.sh 節那一條同型測試的
  # 註解：避免 shellcheck 把「先 export 再另起一行呼叫」誤判成子殼裡的
  # 修改會外洩（SC2030／SC2031），純粹是寫法調整。
  AGENT_TEAM_STATE_DIR="$REG" AGENT_TEAM_SELF="w3n-frontend" \
    AGENT_TEAM_ORCHESTRATOR="w3n-orchestrator" AGENT_TEAM_ROLE="frontend" AGENT_TEAM_SCRIPTS="$SCRIPTS" \
    bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text '只有五個變數也要能完整送出'
) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "send-peer：只有五個注入變數、cwd 與 registry 根不同時仍成功送出"
else
  bad "send-peer：得到 rc=$rc（可能又是共用函式重算了 registry 根）"
fi

# ---- 本任務自行補上：投遞失敗（agent_blocked 或其他拒絕）不是本腳本
#      的失敗，仍以 0 結束、peer-log 記成 blocked、stdout 印出提示（見
#      send-peer.sh 檔頭「橫向是直接的」一節）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"error":{"code":"agent_blocked","message":"忙碌中"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" send-peer-blocked

out="$(bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text '再問一次' 2>&1)" && rc=0 || rc=$?
if [ "$rc" -eq 0 ]; then pass "send-peer：投遞被拒絕時仍以 0 結束（best-effort，不是失敗）"; else bad "send-peer：得到 rc=$rc"; fi
case "$out" in
  *投遞失敗*) pass "send-peer：投遞失敗時 stdout 印出提示，不完全靜默" ;;
  *) bad "send-peer：投遞失敗卻沒有任何提示：$out" ;;
esac
# 用 `-newer` 找「比 $peer_log_entry 新」的檔案不夠精確：這中間還有一
# 次 env-isolation 測試也落了一份 delivered 紀錄檔，若檔案系統的 mtime
# 解析度不夠細，`-newer` 可能同時比對出兩個檔案，`head -n1` 挑到哪一個
# 不保證（已實測踩到這個間歇性失敗）。改用 `-printf '%T@'` 取次秒精度
# 的修改時間、數值排序取最後一筆，精確鎖定「最新寫入」的那一份。
blocked_entry="$(find "$REG/peer-log" -maxdepth 1 -type f -name '*.json' -printf '%T@ %p\n' | sort -n | tail -n1 | cut -d' ' -f2-)"
# ---- 本任務自行補上：投遞失敗時紀錄仍然存在（先落檔、後更新狀態，見
#      send-peer.sh 檔頭「橫向是直接的」一節）且狀態正確，比照上面
#      「橫向：peer-log 紀錄檔真的非空」的既有寫法，拆成存在性與內容
#      兩條斷言 ----
if [ -n "$blocked_entry" ] && [ -s "$blocked_entry" ]; then
  pass "send-peer：投遞失敗時 peer-log 紀錄檔仍然存在"
else
  bad "send-peer：投遞失敗時找不到 peer-log 紀錄檔，或紀錄檔是空的"
fi
blocked_delivery="$(jq -r '.delivery' "$blocked_entry" 2>/dev/null)" || blocked_delivery=""
if [ "$blocked_delivery" = "blocked" ]; then
  pass "send-peer：投遞失敗時 peer-log 的 delivery 欄位記成 blocked"
else
  bad "send-peer：peer-log 的 delivery 欄位是 '$blocked_delivery'，不是 blocked"
fi

# 換回一般成功樁，供後面 Step 2 與 wait-peer 各節使用。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" peer-channel-restored

# ---- Step 2（任務簡報逐字）：撤銷後拒絕 ----
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/grant-peer.sh" --from w3n-frontend --to w3n-backend --revoke >/dev/null 2>&1
rc=0; bash "$SCRIPTS/send-peer.sh" --to w3n-backend --text '再問' >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ]; then pass "橫向：撤銷後拒絕"; else bad "橫向：撤銷後仍能送（rc=$rc）"; fi

# ---- 本任務自行補上：撤銷真的把對方從 .grants 清單移除，且撤銷不觸發
#      下行通知（見 grant-peer.sh 檔頭：撤銷沒有新位址要揭露）----
grants_after_revoke="$(jq -c '.grants' "$REG/workers/w3n-frontend.json")"
case "$grants_after_revoke" in
  *w3n-backend*) bad "grant：撤銷後 .grants 清單仍含 w3n-backend：$grants_after_revoke" ;;
  *) pass "grant：撤銷後 .grants 清單已移除 w3n-backend" ;;
esac
if grep -q 'agent prompt' "$HERDR_CALL_LOG"; then
  bad "grant：--revoke 不該送出下行通知，卻呼叫了 agent prompt"
else
  pass "grant：--revoke 沒有送出下行通知（沒有新位址要揭露）"
fi

# ===== wait-peer.sh：死鎖防護 =====
# ---- 本任務自行補上：對方從一開始就查無 agent 記錄，視為迴圈異常
#      （1），不是逾時（7），且立刻結束不會等到逾時 ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{"agents":[]}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" wait-peer-not-found

start=$(date +%s)
rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 5 --poll 1 >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [ "$rc" -eq 1 ]; then pass "wait-peer：對方一開始就查無 agent 記錄時以 1 結束"; else bad "wait-peer：得到 rc=$rc"; fi
if [ "$elapsed" -lt 5 ]; then pass "wait-peer：對方查無記錄時立刻結束，不等到逾時"; else bad "wait-peer：等了 ${elapsed}s"; fi

# ---- 本任務自行補上：對方在基準觀測之後、等待過程中才從 agent list 消
#      失，同樣以 1 結束（跟上面「一開始就查無」是腳本裡兩個不同的判斷
#      點，各自要有斷言）----
rm -f "$T/wait-peer-vanish-counter"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
n=0
if [ -f "$T/wait-peer-vanish-counter" ]; then
  n="\$(cat "$T/wait-peer-vanish-counter")"
fi
n=\$((n + 1))
printf '%s' "\$n" > "$T/wait-peer-vanish-counter"
if [ "\$n" -eq 1 ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"working","state_change_seq":1000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
else
  printf '{"result":{"agents":[]}}'
fi
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" wait-peer-vanish-midway

start=$(date +%s)
rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 5 --poll 1 >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [ "$rc" -eq 1 ]; then pass "wait-peer：對方在基準觀測之後才消失時以 1 結束"; else bad "wait-peer：得到 rc=$rc"; fi
if [ "$elapsed" -lt 5 ]; then pass "wait-peer：對方中途消失時立刻結束，不等到逾時"; else bad "wait-peer：等了 ${elapsed}s"; fi

# ---- 本任務自行補上：對方 stamp 真的改變時立刻成功結束（不是只驗證死
#      鎖防護那一半），同時疊上 worker 端環境約束的強制覆蓋（只給五個
#      注入變數、cwd 與 registry 根不同）----
rm -f "$T/wait-peer-progress-counter"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
n=0
if [ -f "$T/wait-peer-progress-counter" ]; then
  n="\$(cat "$T/wait-peer-progress-counter")"
fi
n=\$((n + 1))
printf '%s' "\$n" > "$T/wait-peer-progress-counter"
printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"working","state_change_seq":%s,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}' "\$((1000 + n))"
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" wait-peer-progress

diff_cwd_wait="$T/wait-peer-diff-cwd"
mkdir -p "$diff_cwd_wait"
start=$(date +%s)
rc=0
(
  unset AGENT_TEAM_HOME
  cd "$diff_cwd_wait" || exit 1
  # 前綴賦值只套用在這一個指令上，理由同上（send-peer 節同型測試的註
  # 解）：避免 shellcheck 誤判子殼裡的 export 會外洩。
  AGENT_TEAM_STATE_DIR="$REG" AGENT_TEAM_SELF="w3n-frontend" \
    AGENT_TEAM_ORCHESTRATOR="w3n-orchestrator" AGENT_TEAM_ROLE="frontend" AGENT_TEAM_SCRIPTS="$SCRIPTS" \
    bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 5 --poll 1
) >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [ "$rc" -eq 0 ]; then
  pass "wait-peer：只有五個注入變數、cwd 與 registry 根不同時，偵測到 stamp 改變即成功結束"
else
  bad "wait-peer：得到 rc=$rc（可能又是共用函式重算了 registry 根）"
fi
if [ "$elapsed" -lt 5 ]; then pass "wait-peer：偵測到變化後立刻結束，不等到逾時"; else bad "wait-peer：等了 ${elapsed}s"; fi

# ---- 本任務自行補上：--state-dir 在 AGENT_TEAM_STATE_DIR 缺席時仍可運
#      作（沿用上面同一個會不斷回傳遞增 stamp 的樁）----
rc=0; ( unset AGENT_TEAM_STATE_DIR; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 5 --poll 1 --state-dir "$REG" ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "wait-peer：--state-dir 覆寫在環境變數缺席時仍可運作"; else bad "wait-peer：得到 rc=$rc"; fi

# ---- Step 3（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi）：死鎖防
#      護——對方 stamp 不動時，逾時結束而不是永久等下去 ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"working","state_change_seq":1000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" wait-peer-deadlock

start=$(date +%s)
rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 4 --poll 1 >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [ "$rc" -ne 0 ]; then pass "wait-peer：對方 stamp 不動時逾時結束"; else bad "wait-peer：stamp 不動卻回成功（死鎖防護失效）"; fi
if [ "$elapsed" -lt 10 ]; then pass "wait-peer：沒有永久等下去"; else bad "wait-peer：等了 ${elapsed}s"; fi

# ---- 本任務自行補上：逾時的結束碼精確是 7（未取得憑據、呼叫端需要決
#      定下一步），不是隨便一個非 0 值 ----
if [ "$rc" -eq 7 ]; then
  pass "wait-peer：死鎖逾時精確以 7 結束（呼叫端決定下一步，不是硬性失敗）"
else
  bad "wait-peer：逾時結束碼是 $rc，不是 7"
fi

# ---- 修正迴圈第一輪 High：死鎖防護樁補強成多 agent 情境，讓「依名稱
#      篩選」與「不論名字、只看清單裡最後一筆有沒有變動」這兩種讀法給
#      出不同結果 ----
# 審查者實測：上面 Step 3 與本節其餘幾組樁，`agent list` 回應裡從頭到
# 尾只有一個 agent；把 wait-peer.sh 的篩選邏輯改壞成「不管名字、只看清
# 單最後一筆是否變動」（正是簡報明講要避免的錯誤理解），重跑整份測試
# 檔，271 條斷言零失敗——因為清單只有一個 agent 時，「這個 agent 的
# stamp 變了嗎」跟「清單裡有任何東西變了嗎」是同一個問題，兩種讀法在
# 這個資料形狀下無法區分。真實環境不是這樣：`state_change_seq` 是全域
# 共用的遞增計數器，同時有其他 agent 在動是常態（規格 2.5 實測六個
# agent 的值落在同一區間、跨兩個 workspace 交錯出現）。
#
# 這裡讓 `agent list` 同時回傳目標 w3n-backend（stamp 固定在 1000，永
# 遠不動）與另一個 agent w3n-frontend（stamp 每次呼叫遞增，且刻意放在
# 陣列的最後一個位置，對應審查者「只看最後一筆」的具體改壞方式），斷
# 言 wait-peer.sh 仍然只依 --peer 指名的對象判斷，不被別人的變動騙
# 過，精確以 7 逾時結束。
rm -f "$T/wait-peer-multi-agent-counter"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
n=0
if [ -f "$T/wait-peer-multi-agent-counter" ]; then
  n="\$(cat "$T/wait-peer-multi-agent-counter")"
fi
n=\$((n + 1))
printf '%s' "\$n" > "$T/wait-peer-multi-agent-counter"
printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"working","state_change_seq":1000,"pane_id":"w3N:p2","tab_id":"w3N:t2"},{"name":"w3n-frontend","workspace_id":"w3N","agent_status":"working","state_change_seq":%s,"pane_id":"w3N:p5","tab_id":"w3N:t5"}]}}' "\$((2000 + n))"
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" wait-peer-multi-agent-deadlock

start=$(date +%s)
rc=0; bash "$SCRIPTS/wait-peer.sh" --peer w3n-backend --timeout 4 --poll 1 >/dev/null 2>&1 || rc=$?
elapsed=$(( $(date +%s) - start ))
if [ "$rc" -eq 7 ]; then
  pass "wait-peer：清單裡有其他 agent 的 stamp 在動，目標對象自己的 stamp 不動時，仍精確以 7 逾時結束（不會被別人的變動騙過）"
else
  bad "wait-peer：得到 rc=$rc（若不是 7，篩選邏輯可能把別的 agent 誤判成目標——這正是簡報要防的錯誤理解）"
fi
if [ "$elapsed" -lt 10 ]; then
  pass "wait-peer：多 agent 情境下也沒有永久等下去"
else
  bad "wait-peer：等了 ${elapsed}s"
fi

# ===== lib/common.sh：前置整理（Task 12）=====
# 前置一：.pending_resend 的加入端（hat_append_pending_resend）已經在
# instruct.sh 節被既有斷言反覆驗證過（該節的斷言全數維持不變、仍然通
# 過，證明搬進 common.sh 之後行為沒有改變）。這裡補的是尚未被任何既有
# 斷言碰過的兩塊：新函式 hat_remove_pending_resend，以及前置二（置換前
# 重新確認目標檔仍存在）。

T_PRE="$T/pending-resend-unit"
mkdir -p "$T_PRE"

# ---- hat_remove_pending_resend：移除陣列第一筆 ----
printf '{"pending_resend":[{"text":"a","kind":"instruct"},{"text":"b","kind":"instruct"}]}' > "$T_PRE/w.json"
hat_remove_pending_resend "$T_PRE/w.json"
remaining="$(jq -c '.pending_resend' "$T_PRE/w.json")"
if [ "$remaining" = '[{"text":"b","kind":"instruct"}]' ]; then
  pass "hat_remove_pending_resend：移除陣列第一筆，保留其餘"
else
  bad "hat_remove_pending_resend：結果是 $remaining"
fi

# ---- hat_remove_pending_resend：欄位缺席／已空時是安全的無動作 ----
printf '{}' > "$T_PRE/empty.json"
rc=0; ( hat_remove_pending_resend "$T_PRE/empty.json" ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "hat_remove_pending_resend：pending_resend 缺席時是安全的無動作"
else
  bad "hat_remove_pending_resend：得到 rc=$rc"
fi
after_empty="$(jq -c '.pending_resend' "$T_PRE/empty.json")"
if [ "$after_empty" = '[]' ]; then
  pass "hat_remove_pending_resend：缺席欄位處理後變成空陣列，不是 null 或報錯"
else
  bad "hat_remove_pending_resend：結果是 $after_empty"
fi

# ---- 前置二：hat_json_set 在 jq 算出新內容之後、mv 之前，若目標檔已
#      經被移除，拒絕置換並以 5 結束，不得讓記錄原地復活 ----
# 用一個「先呼叫真正的 jq 產生正確輸出、再刪掉目標檔」的 jq 樁，模擬
# shutdown-worker.sh 在本函式取得鎖之後、mv 之前，已經完整跑完並移除
# 記錄的情境（兩者搶的是同一把 <file>.lock，因此这個模擬只需要重現
# 「jq 讀取當下檔案還在、mv 之前檔案已經不在」這個時間點，不需要真的
# 跑兩個行程）。
#
# ---- hash -r：bash 的指令雜湊表會讓這個樁被無聲忽略 ----
# 本檔前面（`hat_json_set "$REG/team.json" '.goal_version' '5'` 那一
# 條，非子殼直接呼叫）已經把 `jq` 解析並快取成 `/usr/bin/jq`；bash 的
# 雜湊只認指令名對應到的路徑，不感知該路徑底下的檔案內容或
# `$STUB_BIN` 這個更早的 PATH 目錄後來多了同名檔案，之後任何一次
# `jq` 呼叫都會繼續沿用快取、不會重新搜尋 PATH（已實測：`bash -c` 內
# 先呼叫一次真正的 jq、再於 PATH 更前面的目錄新增同名樁，之後的 `jq`
# 呼叫仍解析成舊路徑，樁完全不會被執行到）。子殼會原封不動繼承這份
# 快取，因此不能指望把呼叫包進 `( ... )` 就能繞開；`hash -r` 必須在
# 父殼（也就是這裡，本測試檔自己的層級）執行，逼下一次 `jq` 呼叫重新
# 搜尋 PATH，才會找到剛剛建立的樁。
mkdir -p "$T_PRE/workers"
victim="$T_PRE/workers/victim.json"
printf '{}' > "$victim"
cat > "$STUB_BIN/jq" <<STUB
#!/usr/bin/env bash
/usr/bin/jq "\$@"
rc=\$?
rm -f "$victim"
exit "\$rc"
STUB
chmod +x "$STUB_BIN/jq"
hash -r

rc=0; out="$( ( hat_json_set "$victim" '.role' '"backend"' ) 2>&1 )" || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "hat_json_set：mv 前目標檔已消失時以 5 結束"
else
  bad "hat_json_set：得到 rc=$rc"
fi
if [ -e "$victim" ]; then
  bad "hat_json_set：目標檔原地復活了（不可逆動作的前提被破壞）"
else
  pass "hat_json_set：目標檔沒有被復活，維持已移除狀態"
fi
case "$out" in
  *已不存在*) pass "hat_json_set：錯誤訊息說明了目標檔已不存在" ;;
  *) bad "hat_json_set：錯誤訊息不如預期：$out" ;;
esac

# ---- 前置一＋前置二疊加：_hat_pending_resend_apply（Task 12 新增，
#      instruct.sh 的 hat_append_pending_resend／watchdog.sh 的
#      hat_remove_pending_resend 共用的底層函式）同樣套用置換前重新確
#      認，理由與 hat_json_set 相同：兩個寫入端都可能在 shutdown-
#      worker.sh 移除記錄之後才拿到鎖 ----
printf '{}' > "$victim"
rc=0; ( hat_append_pending_resend "$victim" 'x' 'instruct' ) >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "hat_append_pending_resend：mv 前目標檔已消失時以 5 結束，不透過共用函式的置換前檢查復活記錄"
else
  bad "hat_append_pending_resend：得到 rc=$rc"
fi
if [ -e "$victim" ]; then
  bad "hat_append_pending_resend：目標檔原地復活了"
else
  pass "hat_append_pending_resend：目標檔沒有被復活"
fi
# 移除樁之後同樣要 hash -r：雜湊表這時指向剛剛刪掉的 $STUB_BIN/jq，
# 不清掉的話後面任何一次 jq 呼叫都會是「找不到檔案」而不是退回真正的
# jq（理由同上方新增樁時的說明）。
rm -f "$STUB_BIN/jq"
hash -r

# ---- 線上故障修正：hat_json_set／_hat_pending_resend_apply 的
#      flock -x 原本無界等待，持鎖者異常死亡時任何碰同一個檔案的呼叫
#      端會永久卡住（見 lib/common.sh hat_lock_timeout_seconds 說
#      明）。用一個背景行程實際持有目標檔的鎖比逾時上限久，驗證呼叫
#      端不會無界等下去，會在逾時後以明確的失敗結束、不寫入 ----
T_LOCK="$T/lock-timeout-unit"
mkdir -p "$T_LOCK/workers"

lock_victim="$T_LOCK/workers/lockvictim.json"
printf '{"role":"backend"}' > "$lock_victim"
# 背景持鎖 5 秒，遠長於下面 1 秒的逾時上限；flock 是本檔已查證位於
# /usr/bin、跑真的完全安全的工具之一（見檔頭「樁遮蔽的結構性修法」一
# 節），不需要樁。
( exec 9>"${lock_victim}.lock"; flock -x 9; sleep 5 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 hat_json_set "$lock_victim" '.role' '"frontend"' ) 2>&1 )" || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$rc" -eq 5 ]; then
  pass "hat_json_set：鎖被持有超過逾時上限時以 5 結束"
else
  bad "hat_json_set：得到 rc=$rc（預期 5），輸出：$out"
fi
if [ "$lock_elapsed" -lt 4 ]; then
  pass "hat_json_set：等鎖有上限，不會等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "hat_json_set：等了 ${lock_elapsed}s，看起來仍是無界等待"
fi
case "$out" in
  *"逾時"*"${lock_victim}.lock"*) pass "hat_json_set：逾時訊息指名了鎖檔與逾時" ;;
  *) bad "hat_json_set：逾時訊息不如預期：$out" ;;
esac
if [ "$(jq -r '.role' "$lock_victim")" = "backend" ]; then
  pass "hat_json_set：沒拿到鎖時不會寫入，欄位維持原值"
else
  bad "hat_json_set：沒拿到鎖卻寫入了，欄位變成 $(jq -r '.role' "$lock_victim")"
fi

rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=abc hat_json_set "$lock_victim" '.role' '"frontend"' ) 2>&1 )" || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "hat_json_set：AGENT_TEAM_LOCK_TIMEOUT_SECONDS 非數字時以 2 結束"
else
  bad "hat_json_set：得到 rc=$rc（預期 2），輸出：$out"
fi

# ---- _hat_pending_resend_apply（經 hat_append_pending_resend）的
#      flock -x 是另一個未套用逾時的呼叫點，同樣要驗證 ----
pend_victim="$T_LOCK/workers/pendvictim.json"
printf '{"pending_resend":[]}' > "$pend_victim"
( exec 9>"${pend_victim}.lock"; flock -x 9; sleep 5 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 hat_append_pending_resend "$pend_victim" 'x' 'instruct' ) 2>&1 )" || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$rc" -eq 5 ]; then
  pass "hat_append_pending_resend：鎖被持有超過逾時上限時以 5 結束"
else
  bad "hat_append_pending_resend：得到 rc=$rc（預期 5），輸出：$out"
fi
if [ "$lock_elapsed" -lt 4 ]; then
  pass "hat_append_pending_resend：等鎖有上限，不會等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "hat_append_pending_resend：等了 ${lock_elapsed}s，看起來仍是無界等待"
fi
if [ "$(jq -r '.pending_resend | length' "$pend_victim")" = "0" ]; then
  pass "hat_append_pending_resend：沒拿到鎖時不會寫入，pending_resend 維持原狀"
else
  bad "hat_append_pending_resend：沒拿到鎖卻寫入了：$(jq -c '.pending_resend' "$pend_victim")"
fi

# ===== team-status.sh / fetch-detail.sh（Task 12）=====
# 本任務自行補上的前置設定：重置 w3n-backend 的 worker 記錄作為本節共
# 同起點，不依賴前面各節（launch-worker／instruct／shutdown-worker／
# peer 系列）跑到最後留下的內容——沿用 instruct.sh 節「本任務自行補上
# 的前置設定」同一個理由：前一節可能已經把這筆記錄改寫或刪除。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend"}' > "$REG/workers/w3n-backend.json"

# ---- Step 1（任務簡報逐字）：team-status.sh 不洩漏標題 ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"done","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2","terminal_title":"洩漏標記_TITLE"}]}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-status-leak

out="$(bash "$SCRIPTS/team-status.sh" 2>&1)"
case "$out" in *洩漏標記*) bad "status：標題外洩" ;; *) pass "status：標題沒有外洩" ;; esac
case "$out" in *w3n-backend*) pass "status：列出了 worker" ;; *) bad "status：沒有列出 worker" ;; esac

# ---- 本任務自行補上：輸出格式與欄位內容正確（Step 1 只驗證了不洩漏
#      與有列出，沒有驗證七個欄位真的都印對）----
case "$out" in
  *"worker=w3n-backend"*"status=done"*"seq=1007"*"held=false"*"pending_resend=0"*)
    pass "status：worker／status／seq／held／pending_resend 欄位內容正確" ;;
  *)
    bad "status：輸出格式不如預期：$out" ;;
esac

# ---- 本任務自行補上：不接受任何參數 ----
rc=0; bash "$SCRIPTS/team-status.sh" --bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "status：帶未知參數以 2 結束"
else
  bad "status：得到 rc=$rc"
fi

# ---- 獨立審查修正：自我續租的呼叫位置——本地守衛擋下時完全不呼叫任
#      何 herdr，正常呼叫時仍會觸發續租（見 lib/common.sh
#      hat_renew_orchestrator_name 呼叫端一致性）----
HERDR_FULL_ARGS="$T/herdr-full-args-team-status-guard"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2" in
  "agent get") printf '{"result":{"agent":{"name":"w3n-orchestrator"}}}' ;;
  "agent list") printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"done","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}' ;;
  *) printf '{"result":{}}' ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-status-renew-position-guard

rc=0; bash "$SCRIPTS/team-status.sh" --bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "status：帶未知參數這個本地守衛仍以 2 結束"
else
  bad "status：得到 rc=$rc"
fi
if grep -Eq 'agent (get|rename)' "$HERDR_FULL_ARGS"; then
  bad "status：帶未知參數被本地守衛擋下時，仍呼叫了 herdr：$(cat "$HERDR_FULL_ARGS")"
else
  pass "status：帶未知參數被本地守衛擋下時，完全不呼叫任何 herdr（自我續租已移到守衛之後）"
fi

: > "$HERDR_FULL_ARGS"
rc=0; bash "$SCRIPTS/team-status.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "status：正常呼叫（無參數，守衛放行）仍以 0 結束"
else
  bad "status：得到 rc=$rc"
fi
if grep -q 'agent get w3N:p1' "$HERDR_FULL_ARGS"; then
  pass "status：正常呼叫仍會觸發自我續租（agent get），移動位置沒有讓續租失效"
else
  bad "status：正常呼叫沒有觸發自我續租：$(cat "$HERDR_FULL_ARGS")"
fi

# ---- 本任務自行補上：unprocessed 欄位真的數對——一筆尚未處理的
#      need-you、一筆已標記 processed_at 的 delivered，只有前者算進
#      unprocessed ----
printf '{"token":"need-you","worker":"w3n-backend","processed_at":null}' > "$REG/inbox/21-w3n-backend.json"
printf '{"token":"delivered","worker":"w3n-backend","processed_at":"2020-01-01T00:00:00Z"}' > "$REG/inbox/22-w3n-backend.json"
out="$(bash "$SCRIPTS/team-status.sh" 2>&1)"
case "$out" in
  *"unprocessed=1"*) pass "status：unprocessed 只算 processed_at 仍是 null 的記錄" ;;
  *) bad "status：unprocessed 計數不對：$out" ;;
esac
rm -f "$REG/inbox/21-w3n-backend.json" "$REG/inbox/22-w3n-backend.json"

# ---- 本任務自行補上：workspace 守衛真的接上——worker 記錄的座標指向
#      別的 workspace 時，那一筆被跳過、不出現在輸出裡，但不會讓整支
#      腳本連 w3n-backend 這種正常記錄都印不出來（唯讀健檢工具，一筆
#      壞記錄不該讓其餘可用的狀態也一起看不到，見腳本檔頭同名一節）----
printf '{"pane_id":"otherws:p9","held":false}' > "$REG/workers/w3n-otherws-status.json"
rc=0; out="$(bash "$SCRIPTS/team-status.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "status：workspace 守衛只跳過那一筆，腳本本身仍以 0 結束"
else
  bad "status：得到 rc=$rc"
fi
case "$out" in
  *w3n-otherws-status*) bad "status：不屬於本 workspace 的記錄仍然出現在輸出裡" ;;
  *) pass "status：不屬於本 workspace 的記錄被跳過，沒有出現在輸出裡" ;;
esac
case "$out" in
  *w3n-backend*) pass "status：其餘正常記錄不受一筆壞記錄影響，仍然印得出來" ;;
  *) bad "status：w3n-backend 也不見了，一筆壞記錄把整份報告拖垮了" ;;
esac
rm -f "$REG/workers/w3n-otherws-status.json"

# ---- 最終審查修正：座標缺席（.pane_id 整個沒寫）時也要跳過，不能被
#      「座標非空且守衛不通過才跳過」這個短路條件當成通過——舊版座標
#      為空字串時 `[ -n "$pane_id" ]` 直接為假，整個條件短路，該筆完
#      全不經 hat_assert_workspace 檢查就被當成通過處理 ----
printf '{"held":false}' > "$REG/workers/w3n-nopane-status.json"
rc=0; out="$(bash "$SCRIPTS/team-status.sh" 2>"$T/status-err")" || rc=$?
status_err="$(cat "$T/status-err")"
if [ "$rc" -eq 0 ]; then
  pass "status：座標缺席時整支腳本仍以 0 結束"
else
  bad "status：得到 rc=$rc"
fi
case "$out" in
  *w3n-nopane-status*) bad "status：座標缺席的記錄沒有被跳過，仍出現在輸出裡" ;;
  *) pass "status：座標缺席的記錄被跳過，沒有出現在輸出裡" ;;
esac
case "$status_err" in
  *w3n-nopane-status*) pass "status：座標缺席時記了一行可查的診斷" ;;
  *) bad "status：座標缺席時沒有留下任何診斷：$status_err" ;;
esac
rm -f "$REG/workers/w3n-nopane-status.json"

# ---- 本任務（線上故障修正）自行補上：自我續租真的接上——名稱掉了時
#      team-status.sh 會先修好，再做自己唯讀健檢的 agent list（見規格
#      「設計項目二」，理由同 instruct.sh 節同名小節）----
HERDR_FULL_ARGS="$T/herdr-full-args-status-renew"
: > "$HERDR_FULL_ARGS"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_FULL_ARGS"
case "\$1 \$2 \$3" in
  "agent get w3N:p1") printf '{"result":{"agent":{"name":"w3n-orchestrator-STALE"}}}' ;;
  *)
    case "\$1 \$2" in
      "agent list") printf '{"result":{"agents":[]}}' ;;
      *) printf '{"result":{}}' ;;
    esac
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" status-self-renew

rc=0; bash "$SCRIPTS/team-status.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "status：自我續租場景下仍以 0 結束"
else
  bad "status：得到 rc=$rc"
fi
rename_line="$(grep -m1 'agent rename' "$HERDR_FULL_ARGS")" || true
case "$rename_line" in
  *'w3N:p1'*'w3n-orchestrator'*)
    pass "status：偵測到 pane 上的名稱掉了，先把它修回 team.json 記的值"
    ;;
  *)
    bad "status：沒有先修好名稱：$rename_line"
    ;;
esac
rename_pos="$(grep -n 'agent rename' "$HERDR_FULL_ARGS" | head -1 | cut -d: -f1)"
list_pos="$(grep -n 'agent list' "$HERDR_FULL_ARGS" | head -1 | cut -d: -f1)"
if [ -n "$rename_pos" ] && [ -n "$list_pos" ] && [ "$rename_pos" -lt "$list_pos" ]; then
  pass "status：自我續租的 rename 發生在 agent list 之前"
else
  bad "status：rename（第 $rename_pos 行）沒有早於 agent list（第 $list_pos 行）"
fi

# ---- Step 2（任務簡報逐字）：白名單欄位缺席時輸出空字串，不是字面
#      null（Task 1 審查留下的 Minor，在這裡補掉）----
sample='{"result":{"agents":[{"workspace_id":"w3N","agent_status":"working","state_change_seq":1052,"pane_id":"w3N:p1","tab_id":"w3N:t1"}]}}'
out="$(hat_whitelist_agents "$sample")"
case "$out" in
  *null*) bad "白名單：缺席欄位印成字面 null（下游會拿它當 agent 名稱去呼叫 herdr）" ;;
  *w3N*)  pass "白名單：缺席欄位輸出空字串而非 null" ;;
  *)      bad "白名單：輸出不如預期：$out" ;;
esac

# ---- Step 3（任務簡報逐字）：fetch-detail 只印路徑不印內容 ----
printf '這是很長的細節內容_CONTENT_MARKER' > "$REG/details/5-w3n-backend.txt"
out="$(bash "$SCRIPTS/fetch-detail.sh" --seq 5 2>&1)"
case "$out" in
  *CONTENT_MARKER*) bad "fetch-detail：把內容印出來了（這會直接進 orchestrator 的 context）" ;;
  *details/5-w3n-backend.txt*) pass "fetch-detail：只印路徑" ;;
  *) bad "fetch-detail：輸出不如預期：$out" ;;
esac

# ---- 本任務自行補上：序號不存在、--seq 非數字、缺 --seq 三種用錯 ----
rc=0; bash "$SCRIPTS/fetch-detail.sh" --seq 999999 >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 5 ]; then
  pass "fetch-detail：序號不存在時以 5 結束"
else
  bad "fetch-detail：得到 rc=$rc"
fi

rc=0; bash "$SCRIPTS/fetch-detail.sh" --seq abc >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "fetch-detail：--seq 非數字時以 2 結束"
else
  bad "fetch-detail：得到 rc=$rc"
fi

rc=0; bash "$SCRIPTS/fetch-detail.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "fetch-detail：缺 --seq 時以 2 結束"
else
  bad "fetch-detail：得到 rc=$rc"
fi

# ===== watchdog.sh（Task 12）=====
# 本節共用的呼叫紀錄檔；每個小節開頭都會視需要清空。
HERDR_CALL_LOG="$T/herdr-call-log-watchdog"
: > "$HERDR_CALL_LOG"

# ---- 本任務自行補上的前置設定：清空 workers/，不讓前面小節（set-
#      worker-field.sh、team-init --recover、shutdown-worker.sh 等）留
#      下的 worker 記錄殘留到本節（線上故障修正新增：worker 身分檢查
#      會拿這一輪的 $whitelisted 以 pane_id 查每一個「已登記」的
#      worker——也就是 workers/ 目錄底下所有檔案，不只是本節自己建立
#      的那幾個。修正前，任何登記過卻沒出現在本節這份極簡樁裡的舊
#      worker 都會被舊行為「查無觀測值，靜默跳過」放過；現在同一種缺
#      席會被判成身分消失而升級，若不清空，前面小節留下的每一個舊
#      worker 檔都會在本節每一次 --once 各多落一筆升級記錄，汙染後面
#      依賴精確 inbox 筆數的斷言）----
rm -rf "$REG/workers"
mkdir -p "$REG/workers"

# ---- 自動推進的閒置停留門檻（見後面「自動推進的閒置停留門檻」小節）之
#      後，第一個閒置輪詢不再立刻推進：要推進得先讓 .last_seq_stamp 等於
#      樁回傳的值（否則這一輪被當成 stamp 變動，停留重新起算，還可能觸發
#      自行恢復活動的歸零），並讓 .last_seq_changed_at 落在夠久以前。
#      wd_seed_dwell <worker> <stamp> 把這兩個欄位寫好：1600 秒前，高於預
#      設 CAP（1500，任何計數都夠）、低於預設停滯門檻（1800，不會先觸發
#      停滯升級）。既有的推進測試用它把「已經閒置夠久」的前提補回來，其
#      餘斷言原樣保留 ----
wd_seed_dwell() {
  local worker="$1" stamp="$2" now
  now="$(date +%s)"
  jq --arg stamp "$stamp" --argjson at "$((now - 1600))" \
    '.last_seq_stamp = $stamp | .last_seq_changed_at = $at' \
    "$REG/workers/$worker.json" > "$T/t" && mv "$T/t" "$REG/workers/$worker.json"
}

# ---- 本任務自行補上的前置設定：重置 w3n-backend 為本節共同起點 ----
printf '{"pane_id":"w3N:p2","held":false,"role":"backend"}' > "$REG/workers/w3n-backend.json"

# ---- Step 4（任務簡報逐字；&&/|| 鏈改寫成 if/then/else/fi；補上本節
#      需要的樁——簡報沒有給，樁若沿用 Step 1 留下的那份不會記錄任何呼
#      叫，兩條斷言都會落空，見任務報告）：idle/done 時自動推進，且計
#      數加一 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-auto-push

jq '.held=false | .auto_push_count=0 | .stage="running"' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 1000
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -q 'agent prompt' "$HERDR_CALL_LOG"; then
  pass "watchdog：idle/done 時自動推進"
else
  bad "watchdog：沒有自動推進"
fi
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "1" ]; then
  pass "watchdog：自動推進計數加一"
else
  bad "watchdog：計數沒動"
fi

# ---- 本任務自行補上：自動推進直接經 hat_herdr agent prompt 送出，不
#      走 instruct.sh——用 --wait／--until／--timeout 這類握手選項的缺
#      席佐證，同時確認持有旗標沒有被設成 true（instruct.sh 才會設）----
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "false" ]; then
  pass "watchdog：自動推進不設持有旗標（不是走 instruct.sh）"
else
  bad "watchdog：持有旗標被設成 true 了"
fi

# ---- 修正迴圈第一輪 High 修補：自動推進整段測試的樁一律用閒置狀
#      態，完成狀態零覆蓋 ----
# 審查者實測：把判斷改成只認閒置（拿掉完成），重跑套件同樣是 327 通
# 過、0 失敗——因為上面那組斷言全程只餵過 agent_status=idle。簡報明
# 講 worker 的 tab 一律不搶焦點、人不會去看，所以停下來時多半回報的
# 是完成狀態（herdr 對閒置的定義是「已準備好接受輸入，且 tab 曾經在
# 聚焦的介面中被看見過」；完成是同一個底層狀態發生在未被看見的背景工
# 作結束之後）——這才是實務上更常見的觸發條件，補一組把狀態設成完成
# 的樁，重跑同一組自動推進斷言。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"done","state_change_seq":2000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-auto-push-done

jq '.held=false | .auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 2000
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  pass "watchdog：done 狀態（背景工作結束後的更常見觸發條件）也會自動推進"
else
  bad "watchdog：done 狀態沒有自動推進"
fi
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "1" ]; then
  pass "watchdog：done 狀態下自動推進計數同樣加一"
else
  bad "watchdog：done 狀態下計數沒動"
fi

# 換回 idle 樁，供下面「達上限」測試使用（沿用檔案既有「換回一般成功
# 樁」的手法，狀態本身在達上限測試裡不是重點，只是延續前面 idle 的既
# 有設定）。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-auto-push-limit-setup

jq '.auto_push_count=10' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 1000
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "10" ]; then
  pass "watchdog：達上限後停止自動推進"
else
  bad "watchdog：超過上限仍在推進"
fi
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：達上限後仍對 worker 送出推進訊息"
else
  pass "watchdog：達上限後不再對 worker 送出推進訊息"
fi
# ---- 本任務自行補上：把簡報留下的 n_inbox_before 變數用起來（簡報字
#      面上算完就沒用到，是遺漏的斷言，見任務報告）：達上限後改為升
#      級，inbox 應該多出一筆 ----
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：達上限後升級摘要真的落了一筆 inbox 記錄"
else
  bad "watchdog：inbox 筆數沒有增加（before=$n_inbox_before after=$n_inbox_after）"
fi
if grep -q 'agent prompt w3n-orchestrator' "$HERDR_CALL_LOG"; then
  pass "watchdog：達上限後嘗試通知 orchestrator"
else
  bad "watchdog：沒有嘗試通知 orchestrator"
fi

# ---- Step 5（任務簡報逐字）：unknown 狀態不得自動推進 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$1 \$2" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"unknown","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-unknown

jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -q 'agent prompt' "$HERDR_CALL_LOG"; then
  bad "watchdog：unknown 狀態被自動推進（可能打斷正在做事的 worker）"
else
  pass "watchdog：unknown 狀態不自動推進"
fi

# ---- 本任務自行補上：blocked 不得送文字下行給那個 worker，但要一律
#      升級給 orchestrator（簡報 Step 6 的註解描述了這個情境，字面程式
#      碼卻沒有實作，見任務報告）；stub 用 idle 而非沿用 Step 5 的
#      unknown，讓斷言真的有鑑別力——unknown 本來就不會自動推進，用它
#      測不出「blocked 特別擋下文字下行」這件事 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-blocked

jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if grep -q 'agent prompt w3n-backend' "$HERDR_CALL_LOG"; then
  bad "watchdog：blocked 的 worker 收到文字下行（會被 herdr 直接拒絕）"
else
  pass "watchdog：blocked 的 worker 不會收到文字下行"
fi
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：blocked 一律升級，落了一筆 inbox 記錄"
else
  bad "watchdog：blocked 沒有升級（before=$n_inbox_before after=$n_inbox_after）"
fi
if grep -q 'agent prompt w3n-orchestrator' "$HERDR_CALL_LOG"; then
  pass "watchdog：blocked 升級時嘗試通知 orchestrator"
else
  bad "watchdog：blocked 升級沒有嘗試通知 orchestrator"
fi

# ---- Step 6（任務簡報逐字；stub 改用 idle，理由見上一段：Step 5／
#      Step 6 沿用同一份 unknown 樁時，這條斷言就算沒實作豁免邏輯也會
#      通過，因為 unknown 本來就不會自動推進，鑑別力不足，見任務報
#      告）：等定案豁免——worker 有未回覆的 need-you 時不得自動推進 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-needyou-exempt

printf '{"token":"need-you","worker":"w3n-backend","processed_at":null}' > "$REG/inbox/11-w3n-backend.json"
jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "0" ]; then
  pass "watchdog：等定案的 worker 豁免自動推進"
else
  bad "watchdog：把等定案誤判成停住"
fi
if grep -q 'agent prompt w3n-backend' "$HERDR_CALL_LOG"; then
  bad "watchdog：等定案的 worker 仍然收到推進訊息（豁免沒有生效）"
else
  pass "watchdog：等定案的 worker 沒有收到任何下行文字"
fi
rm -f "$REG/inbox/11-w3n-backend.json"

# ---- 最終審查 Important：等定案豁免有時間上限，超過就照常升級——沿用
#      上面同一份 idle 樁，把這筆定案請求的 .created_at 設成很久以
#      前，並用 AGENT_TEAM_NEEDYOU_LIMIT_SECONDS 把上限壓到很短，讓
#      「已經等了」明確超過上限 ----
printf '{"token":"need-you","worker":"w3n-backend","processed_at":null,"created_at":"2020-01-01T00:00:00Z"}' > "$REG/inbox/13-w3n-backend.json"
jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
: > "$HERDR_CALL_LOG"
AGENT_TEAM_NEEDYOU_LIMIT_SECONDS=10 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：等定案豁免超過時間上限後改為升級"
else
  bad "watchdog：等定案豁免超過上限仍然沒有升級（before=$n_inbox_before after=$n_inbox_after）"
fi
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：豁免到期時仍對 worker 自動推進了"
else
  pass "watchdog：豁免到期時沒有對 worker 自動推進"
fi
if grep -q 'agent prompt w3n-orchestrator' "$HERDR_CALL_LOG"; then
  pass "watchdog：豁免到期升級時嘗試通知 orchestrator"
else
  bad "watchdog：豁免到期升級沒有嘗試通知 orchestrator"
fi
newest_inbox_entry="$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' -printf '%T@ %p\n' | sort -n | tail -n1 | cut -d' ' -f2-)"
newest_summary="$(jq -r '.summary // empty' "$newest_inbox_entry" 2>/dev/null)"
case "$newest_summary" in
  *定案*) pass "watchdog：豁免到期升級摘要明確指出在等一則未回覆的定案請求" ;;
  *) bad "watchdog：豁免到期升級摘要沒有提到定案：$newest_summary" ;;
esac

# ---- 獨立審查抓到的問題：升級的處置是叫 orchestrator 補一則帶
#      --reply-to <序號> 的回覆，但這則升級的摘要原本只有等待秒數與
#      上限，不含序號；升級自己那筆 inbox 記錄的檔名形狀跟真正的
#      need-you 記錄完全一樣，orchestrator 讀不到序號就只能用升級記錄
#      自己的序號去填，而看門狗本來就已經為了算等待時間找出這筆記錄
#      （seq=13，見上面 $REG/inbox/13-w3n-backend.json），摘要應該把它
#      帶出來 ----
case "$newest_summary" in
  *"--reply-to 13"*) pass "watchdog：豁免到期升級摘要帶出那筆未回覆定案請求的序號，可以直接填進 --reply-to" ;;
  *) bad "watchdog：豁免到期升級摘要沒有帶出序號，orchestrator 拿不到 --reply-to 該填的號碼：$newest_summary" ;;
esac
rm -f "$REG/inbox/13-w3n-backend.json"

# ---- 本任務自行補上：定案請求還在上限內時不受影響，同上一段用同一個
#      短上限，但這筆的 .created_at 設成剛剛，兩相對照佐證上面那組斷
#      言真的在測「超過上限」，不是上限設定本身就會讓任何等定案的
#      worker 一律被升級 ----
printf '{"token":"need-you","worker":"w3n-backend","processed_at":null,"created_at":"%s"}' \
  "$(date -u +%Y-%m-%dT%H:%M:%SZ)" > "$REG/inbox/14-w3n-backend.json"
jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
: > "$HERDR_CALL_LOG"
AGENT_TEAM_NEEDYOU_LIMIT_SECONDS=10000 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -eq "$n_inbox_before" ]; then
  pass "watchdog：定案請求還在上限內時豁免照常生效，不會被升級"
else
  bad "watchdog：還在上限內就被升級了（before=$n_inbox_before after=$n_inbox_after）"
fi
rm -f "$REG/inbox/14-w3n-backend.json"

# ---- 修正迴圈第一輪 High：等定案豁免與 blocked 升級疊加——兩者同時成
#      立時仍要升級，豁免不得把 blocked 升級整段吞掉（見 watchdog.sh
#      hat_wd_process_worker 檔頭「修正迴圈第一輪」一節）----
# 審查者實測：把豁免檢查放在 blocked 升級之前的舊版程式碼跑這個情境
# （worker 同時有未回覆的 need-you，agent_status 又變成 blocked），完
# 全沒有升級發生——這正是設計最想消滅的「卡住、沒人知道、沒有任何訊
# 息」。這裡固定用同一個情境重跑一次，斷言確實有升級（inbox 多一筆、
# 且嘗試通知了 orchestrator）。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-needyou-and-blocked-overlap

printf '{"token":"need-you","worker":"w3n-backend","processed_at":null}' > "$REG/inbox/12-w3n-backend.json"
jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：等定案與 blocked 同時成立時，blocked 升級仍然發生（豁免沒有把它吞掉）"
else
  bad "watchdog：升級沒有發生，等定案豁免把 blocked 升級吞掉了（before=$n_inbox_before after=$n_inbox_after）"
fi
if grep -q 'agent prompt w3n-orchestrator' "$HERDR_CALL_LOG"; then
  pass "watchdog：疊加情境下仍嘗試通知 orchestrator"
else
  bad "watchdog：疊加情境下沒有嘗試通知 orchestrator"
fi
if grep -q 'agent prompt w3n-backend' "$HERDR_CALL_LOG"; then
  bad "watchdog：疊加情境下仍對 blocked 的 worker 送出文字下行"
else
  pass "watchdog：疊加情境下仍然不對 blocked 的 worker 送文字下行"
fi
rm -f "$REG/inbox/12-w3n-backend.json"

# 換回一般成功樁（idle）：上一段疊加測試把 w3n-backend 樁成 blocked，
# Step 7 需要「目標不再是 blocked」這個前提才能驗證補投，不能沿用上一
# 段的樁（同一手法見 grant-peer 節「換回一般成功樁」一節）。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-pending-resend-setup

# ---- Step 7（任務簡報逐字，斷言依最終審查 Critical 修正調整）：待補
#      送補投——目標不再是 blocked 時逐筆補投，成功就清空清單；持有旗
#      標由下行腳本自己收放，本腳本補投完不會去動它（見
#      hat_wd_retry_pending_resend 檔頭「最終審查 Critical」一節：舊版
#      在這裡把旗標寫回 false，會清掉下行腳本剛設下的持有窗口） ----
jq '.pending_resend=[{"text":"goal 更新","kind":"goal-update"}] | .held=true' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")" = "0" ]; then
  pass "watchdog：待補送補投後清空"
else
  bad "watchdog：待補送沒有被補投"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "true" ]; then
  pass "watchdog：補投完全不動持有旗標（收放交給下行腳本自己）"
else
  bad "watchdog：持有旗標被本腳本動了，變成 '$(jq -r '.held' "$REG/workers/w3n-backend.json")'"
fi
if grep -q 'agent prompt w3n-backend goal 更新' "$HERDR_CALL_LOG"; then
  pass "watchdog：補投的內容正確送給了目標 worker"
else
  bad "watchdog：補投內容不對或沒有送出：$(cat "$HERDR_CALL_LOG")"
fi

# ===== watchdog.sh：補投成功歸零 .auto_push_count（本任務自行補上）
#      =====
# hat_wd_retry_pending_resend 補投成功、移除該筆之後，會直接把
# .auto_push_count 歸零（見該函式檔頭「計數重置」一節、watchdog.sh 檔
# 頭「計數重置」一節、lib/common.sh 欄位白名單一節皆明文宣告這個語
# 意）。既有測試都只驗證佇列被消化，沒有任何斷言釘住歸零這一步——這一
# 行日後若被移到「嘗試補投」之後，或整段被刪掉，沒有任何斷言會紅。這
# 裡構造多筆待補送與非零的推進計數，讓補投全部成功，跑一輪之後斷言佇
# 列已消化、且計數確實歸零；.held 固定成 true（比照上面 Step 7 的既有
# 手法）讓補投之後不會緊接著再跑一次自動推進把計數又推回非零，計數才
# 讀得出「補投這一步」單獨的效果。
jq '.pending_resend=[{"text":"a","kind":"instruct"},{"text":"b","kind":"instruct"}] | .held=true | .auto_push_count=7' \
  "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")" = "0" ]; then
  pass "watchdog：補投成功歸零計數——前提確認，佇列已消化"
else
  bad "watchdog：佇列沒有消化，得到 $(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")（前置條件不成立，後面的計數斷言沒有意義）"
fi
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "0" ]; then
  pass "watchdog：hat_wd_retry_pending_resend 補投成功後把 .auto_push_count 歸零"
else
  bad "watchdog：補投成功後 .auto_push_count 是 $(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")，預期 0（歸零這一步可能被移除或挪到了嘗試補投之後）"
fi
jq '.held=false' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"

# ---- 最終審查 Critical：旗標為真、待補送佇列為空、狀態為閒置——套件
#      從未構造過的組合，且正是下行腳本送出下行期間的正常狀態（見
#      hat_wd_retry_pending_resend 檔頭「最終審查 Critical」一節：舊版
#      在這個組合下會把旗標清掉並在同一輪送出自動推進，直接踩爛下行
#      腳本剛設下的持有窗口）。跑一輪之後旗標必須仍是真、自動推進計
#      數不得被推動、也不得送出任何自動推進 ----
jq '.held=true | .pending_resend=[] | .auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "true" ]; then
  pass "watchdog：旗標為真且佇列已空時，看門狗不會清掉旗標"
else
  bad "watchdog：旗標被清掉了，變成 '$(jq -r '.held' "$REG/workers/w3n-backend.json")'（Critical 回歸）"
fi
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "0" ]; then
  pass "watchdog：旗標為真且佇列已空時，自動推進計數沒有被推動"
else
  bad "watchdog：自動推進計數被推動了（Critical 回歸）"
fi
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：旗標為真且佇列已空時仍送出了自動推進（Critical 回歸）"
else
  pass "watchdog：旗標為真且佇列已空時沒有送出任何自動推進"
fi
jq '.held=false' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"

# ---- 本任務自行補上：目標仍是 blocked 時不補投，清單與持有旗標都不
#      動 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-pending-resend-still-blocked

jq '.pending_resend=[{"text":"goal 更新","kind":"goal-update"}] | .held=true' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")" = "1" ]; then
  pass "watchdog：目標仍是 blocked 時不補投，清單保留"
else
  bad "watchdog：目標仍是 blocked 卻補投了"
fi
if [ "$(jq -r '.held' "$REG/workers/w3n-backend.json")" = "true" ]; then
  pass "watchdog：目標仍是 blocked 時持有旗標不放掉"
else
  bad "watchdog：持有旗標被提早放掉"
fi
jq '.pending_resend=[]' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"

# ---- 本任務自行補上：投遞重試——inbox 裡 .delivery=blocked 的上行，
#      orchestrator 離開 blocked 之後補投一次並改成 delivered ----
printf '{"token":"fyi","worker":"w3n-backend","summary":"補投測試摘要","delivery":"blocked","processed_at":null}' > "$REG/inbox/31-w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"idle","state_change_seq":1,"pane_id":"w3N:p1","tab_id":"w3N:t1"},{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":1007,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-inbox-retry
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.delivery' "$REG/inbox/31-w3n-backend.json")" = "delivered" ]; then
  pass "watchdog：orchestrator 離開 blocked 後，上行的 blocked 記錄補投成功"
else
  bad "watchdog：上行記錄的 delivery 是 $(jq -r '.delivery' "$REG/inbox/31-w3n-backend.json")"
fi
if grep -q 'agent prompt w3n-orchestrator 補投測試摘要' "$HERDR_CALL_LOG"; then
  pass "watchdog：補投的上行內容正確送給了 orchestrator"
else
  bad "watchdog：補投內容不對：$(cat "$HERDR_CALL_LOG")"
fi
rm -f "$REG/inbox/31-w3n-backend.json"

# ---- 本任務自行補上：orchestrator 自己也 blocked 時，上行的補投保
#      守跳過，不猜測 ----
printf '{"token":"fyi","worker":"w3n-backend","summary":"不該被補投","delivery":"blocked","processed_at":null}' > "$REG/inbox/32-w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"blocked","state_change_seq":1,"pane_id":"w3N:p1","tab_id":"w3N:t1"},{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1008,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-inbox-retry-orch-blocked
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.delivery' "$REG/inbox/32-w3n-backend.json")" = "blocked" ]; then
  pass "watchdog：orchestrator 自己也 blocked 時，保守跳過上行補投"
else
  bad "watchdog：orchestrator 仍是 blocked 卻仍嘗試補投了"
fi
rm -f "$REG/inbox/32-w3n-backend.json"

# ---- 確認：上面「orchestrator 自己也 blocked 時，保守跳過上行補投」
#      這條既有斷言涵蓋的是 orch_status=blocked（名稱本身還在）；下面
#      要補的是另外兩半——(a) orchestrator_name 這個欄位本身是空字串
#      （team 從未初始化過），(b) orchestrator_name 非空、但這一輪
#      agent list 裡查無此名（名稱已經從 herdr 消失，這才是規格描述的
#      真實故障情境）。三者是 hat_wd_retry_blocked_inbox 同一個早退判
#      斷式裡三個不同分支，不是同一件事，既有斷言不能替代下面這兩組
#      ----

# ---- 本任務自行補上：orchestrator_name 非空、但這一輪 agent list 裡
#      查無此名時不再靜默（線上故障修正新增之二，規格「設計項目三」
#      看門狗側）：team.json 的 .orchestrator_name 欄位值從頭到尾都沒
#      變，但 herdr 端已經不再把任何 pane 跟這個名字綁在一起，用這個
#      名字查這一輪的 agent list 會查無此名，orch_status 因此是空字
#      串。改呼叫共用的 hat_alert_orchestrator_tab 拉警報，並在
#      watchdog.log 留一行 alert 記錄，才 return 0（見 watchdog.sh 檔
#      頭「線上故障修正新增之二」一節）----
hat_json_set "$REG/team.json" '.orchestrator_tab' '"w3N:t1"'
hat_json_set "$REG/team.json" '.orchestrator_tab_label' '"[1] Orchestrator"'
printf '{"token":"fyi","worker":"w3n-backend","summary":"orchestrator 名稱查無時待補送的一筆","delivery":"blocked","processed_at":null}' \
  > "$REG/inbox/33-w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent list")
    printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1009,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
    ;;
  "tab get")
    printf '{"result":{"tab":{"label":"[1] Orchestrator","tab_id":"w3N:t1"}}}'
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-orchestrator-name-not-found

: > "$HERDR_CALL_LOG"
: > "$REG/watchdog.log"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：orchestrator 名稱查無時整輪仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  pass "watchdog：orchestrator 名稱查無時呼叫 tab rename 拉警報"
else
  bad "watchdog：orchestrator 名稱查無卻沒有拉警報：$(cat "$HERDR_CALL_LOG")"
fi
if grep -q 'alert reason=orchestrator_name_missing' "$REG/watchdog.log"; then
  pass "watchdog：orchestrator 名稱查無時在 watchdog.log 留下 alert 記錄"
else
  bad "watchdog：watchdog.log 沒有 alert 記錄：$(cat "$REG/watchdog.log")"
fi
if [ "$(jq -r '.delivery' "$REG/inbox/33-w3n-backend.json")" = "blocked" ]; then
  pass "watchdog：orchestrator 名稱查無時，待補送的上行記錄不會被誤補投"
else
  bad "watchdog：orchestrator 名稱查無卻仍補投了：$(jq -r '.delivery' "$REG/inbox/33-w3n-backend.json")"
fi
if [ "$(jq -r '.orchestrator_alert_active' "$REG/team.json")" = "true" ]; then
  pass "watchdog：orchestrator 名稱查無第一輪把 .orchestrator_alert_active 記成 true（狀態轉換發生）"
else
  bad "watchdog：.orchestrator_alert_active 沒有被記成 true，是 '$(jq -r '.orchestrator_alert_active' "$REG/team.json")'"
fi

# ---- 獨立審查修正：狀態持續成立時不重複寫 log（同一個 orch_status 為
#      空的狀態連續第二輪，不再新增一行 alert）----
alert_lines_before="$(grep -c 'alert reason=orchestrator_name_missing' "$REG/watchdog.log")"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：orchestrator 名稱持續查無的第二輪仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
alert_lines_after="$(grep -c 'alert reason=orchestrator_name_missing' "$REG/watchdog.log")"
if [ "$alert_lines_after" -eq "$alert_lines_before" ]; then
  pass "watchdog：orchestrator 名稱持續查無時，watchdog.log 只增加一行 alert，不是每輪都新增"
else
  bad "watchdog：狀態沒有轉換卻又多寫了一行 alert（before=$alert_lines_before after=$alert_lines_after）"
fi

# ---- 名稱恢復可查（用 blocked 狀態驗證：清空 .orchestrator_alert_active
#      這一步排在「orch_status 是不是 blocked」的判斷之前，用 blocked
#      驗證能同時確定這一步真的不看 blocked／不 blocked，也不會誤觸發
#      inbox 33 的重投）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent list")
    printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"blocked","state_change_seq":1010,"pane_id":"w3N:p1","tab_id":"w3N:t1"}]}}'
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-orchestrator-name-recovered

rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：orchestrator 名稱恢復可查（但正忙於核准框）時仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
if [ "$(jq -r '.orchestrator_alert_active' "$REG/team.json")" = "false" ]; then
  pass "watchdog：orchestrator 名稱恢復可查時 .orchestrator_alert_active 清回 false"
else
  bad "watchdog：.orchestrator_alert_active 沒有清回 false，是 '$(jq -r '.orchestrator_alert_active' "$REG/team.json")'"
fi
if [ "$(jq -r '.delivery' "$REG/inbox/33-w3n-backend.json")" = "blocked" ]; then
  pass "watchdog：名稱恢復但仍 blocked 時，待補送的上行記錄仍不會被誤補投"
else
  bad "watchdog：名稱恢復但仍 blocked 卻補投了：$(jq -r '.delivery' "$REG/inbox/33-w3n-backend.json")"
fi

# ---- 恢復之後又再次查無：這是新的一次轉換，可以再寫一次 alert（不是
#      永久只發一次）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent list")
    printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1011,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
    ;;
  "tab get")
    printf '{"result":{"tab":{"label":"[1] Orchestrator","tab_id":"w3N:t1"}}}'
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-orchestrator-name-missing-again

alert_lines_before_again="$(grep -c 'alert reason=orchestrator_name_missing' "$REG/watchdog.log")"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：恢復之後再次查無時仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
alert_lines_after_again="$(grep -c 'alert reason=orchestrator_name_missing' "$REG/watchdog.log")"
if [ "$alert_lines_after_again" -gt "$alert_lines_before_again" ]; then
  pass "watchdog：恢復之後再次查無算新的一次轉換，watchdog.log 又多了一行 alert（不是永久只發一次）"
else
  bad "watchdog：恢復之後再次查無卻沒有再寫 alert（before=$alert_lines_before_again after=$alert_lines_after_again）"
fi
if [ "$(jq -r '.orchestrator_alert_active' "$REG/team.json")" = "true" ]; then
  pass "watchdog：恢復之後再次查無，.orchestrator_alert_active 重新記成 true"
else
  bad "watchdog：.orchestrator_alert_active 沒有重新記成 true"
fi

rm -f "$REG/inbox/33-w3n-backend.json"

# ---- 本任務自行補上：team.json 的 .orchestrator_name 欄位本身是空字
#      串（team 從未初始化過）時維持單純跳過，不拉警報——這種邊界情況
#      下通常也還沒有 .orchestrator_tab／.orchestrator_tab_label 可用
#      ----
jq 'del(.orchestrator_name)' "$REG/team.json" > "$T/t" && mv "$T/t" "$REG/team.json"
printf '{"token":"fyi","worker":"w3n-backend","summary":"orchestrator_name 欄位缺席時待補送的一筆","delivery":"blocked","processed_at":null}' \
  > "$REG/inbox/34-w3n-backend.json"
: > "$HERDR_CALL_LOG"
: > "$REG/watchdog.log"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：orchestrator_name 欄位缺席時整輪仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "watchdog：orchestrator_name 欄位缺席卻呼叫了 tab rename（team 從未初始化，不該拉警報）"
else
  pass "watchdog：orchestrator_name 欄位缺席時不呼叫 tab rename"
fi
if grep -q 'alert reason=orchestrator_name_missing' "$REG/watchdog.log"; then
  bad "watchdog：orchestrator_name 欄位缺席卻在 watchdog.log 留下 alert 記錄"
else
  pass "watchdog：orchestrator_name 欄位缺席時 watchdog.log 沒有 alert 記錄"
fi
rm -f "$REG/inbox/34-w3n-backend.json"

# 還原：後面的斷言假設 orchestrator_name 存在（見「team-init.sh：自我
# 命名」小節，值固定是 w3n-orchestrator）。
hat_json_set "$REG/team.json" '.orchestrator_name' '"w3n-orchestrator"'

# ---- 本任務自行補上：補投迴圈同時接受 blocked 與 orchestrator_lost
#      兩種 .delivery 值——report.sh 在 agent_not_found 情境下把記錄標
#      成 orchestrator_lost（不是 blocked，見 report.sh 檔頭「投遞失敗
#      不是本腳本的失敗，但依 error.code 分三種處理」一節）；orchestrator
#      名稱恢復可查之後，這兩種來源的待補送記錄要能在同一輪都被撿回
#      去重投，互不干擾 ----
printf '{"token":"fyi","worker":"w3n-backend","summary":"orchestrator_lost 補投測試摘要","delivery":"orchestrator_lost","processed_at":null}' \
  > "$REG/inbox/35-w3n-backend.json"
printf '{"token":"fyi","worker":"w3n-backend","summary":"blocked 補投測試摘要","delivery":"blocked","processed_at":null}' \
  > "$REG/inbox/36-w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"idle","state_change_seq":1,"pane_id":"w3N:p1","tab_id":"w3N:t1"},{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":1010,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-inbox-retry-orchestrator-lost

: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.delivery' "$REG/inbox/35-w3n-backend.json")" = "delivered" ]; then
  pass "watchdog：orchestrator_lost 記錄在名稱恢復可查後被補投成功"
else
  bad "watchdog：orchestrator_lost 記錄的 delivery 是 $(jq -r '.delivery' "$REG/inbox/35-w3n-backend.json")"
fi
if [ "$(jq -r '.delivery' "$REG/inbox/36-w3n-backend.json")" = "delivered" ]; then
  pass "watchdog：同一輪 blocked 記錄也正常補投，跟 orchestrator_lost 記錄互不干擾"
else
  bad "watchdog：blocked 記錄的 delivery 是 $(jq -r '.delivery' "$REG/inbox/36-w3n-backend.json")"
fi
if grep -q 'agent prompt w3n-orchestrator orchestrator_lost 補投測試摘要' "$HERDR_CALL_LOG"; then
  pass "watchdog：orchestrator_lost 記錄補投的內容正確送給了 orchestrator"
else
  bad "watchdog：orchestrator_lost 補投內容不對：$(cat "$HERDR_CALL_LOG")"
fi
rm -f "$REG/inbox/35-w3n-backend.json" "$REG/inbox/36-w3n-backend.json"

jq '.auto_push_count=0 | .held=false' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"

# ---- 線上故障修正：計數重置改成只認 orchestrator 真的送出的下行
#      ----
# 舊機制看的是「worker 有沒有回報 delivered」（丟一筆 token=delivered
# 的 inbox 記錄就會歸零）；這正是 livelock 的成因，已經拿掉（見
# watchdog.sh 檔頭「計數重置」一節、lib/common.sh 欄位白名單一節對
# .last_delivered_at／.auto_push_reset_seen_at 的說明）。新機制改成
# instruct.sh 成功送出下行時寫 .last_delivered_at，watchdog.sh 讀到這
# 個欄位變動才歸零 .auto_push_count；下面兩條斷言驗證的是舊斷言原本要
# 防的同一個風險，只是觸發源換了：(1) 一次成功送達的下行讓計數歸零，
# 該輪接著正常推進一次；(2) 同一次下行不會在後續每一輪重複歸零——沒有
# 新的下行時，計數要正常往上累加，不得卡在原地（否則自動推進上限形同
# 虛設，跟舊斷言防的是同一件事）。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":9000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-reset-on-delivery

jq '.auto_push_count=3 | .held=false | del(.last_delivered_at) | del(.auto_push_reset_seen_at)' \
  "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 9000
# orchestrator 真的送出一則下行：instruct.sh 成功送出後寫
# .last_delivered_at（stub 對 agent prompt 一律回成功）。
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '繼續處理' >/dev/null 2>&1
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "1" ]; then
  pass "watchdog：收到成功下行後計數歸零，這一輪再推進一次變成 1"
else
  bad "watchdog：計數是 $(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")，預期 1"
fi
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "2" ]; then
  pass "watchdog：同一次下行不會在下一輪重複歸零，計數正常累加到 2"
else
  bad "watchdog：計數是 $(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")，預期 2（若卡在 1，代表每輪都被重置，上限形同虛設）"
fi

# ===== watchdog.sh：計數歸零的寫入順序（獨立審查 Medium）=====
# hat_wd_apply_delivery_reset 原本先推進水位線 .auto_push_reset_seen_
# at、才歸零 .auto_push_count；中途死掉會讓水位線已經追上這次下行，但
# 計數卡在舊值——下一輪的「last_delivered != seen」判斷不再成立，這次
# 下行永遠不會再觸發歸零。這裡不驗證正常路徑（已經綠了），而是真的讓
# 「歸零這個動作本身」失敗：用一支 jq 樁只在被要求寫 .auto_push_count
# 時失敗，其餘呼叫原樣轉給真正的 jq。
jq '.auto_push_count=5 | .held=false | .stage="running" | del(.last_delivered_at) | del(.auto_push_reset_seen_at)' \
  "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '寫入順序測試' >/dev/null 2>&1
last_delivered_before="$(jq -r '.last_delivered_at' "$REG/workers/w3n-backend.json")"

# ---- hash -r：見「前置整理」小節同名說明，指令雜湊表不會自己感知
#      PATH 上新增的同名檔案 ----
cat > "$STUB_BIN/jq" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = '.auto_push_count = $v' ]; then
    echo "stub jq: 模擬 .auto_push_count 寫入失敗" >&2
    exit 1
  fi
done
exec /usr/bin/jq "$@"
STUB
chmod +x "$STUB_BIN/jq"
hash -r

bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
seen_after_fail="$(jq -r '.auto_push_reset_seen_at // empty' "$REG/workers/w3n-backend.json")"
count_after_fail="$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")"

rm -f "$STUB_BIN/jq"
hash -r

if [ "$seen_after_fail" != "$last_delivered_before" ]; then
  pass "watchdog：計數歸零這一步失敗時，水位線不會被提前推進（避免這次下行永遠錯過歸零）"
else
  bad "watchdog：水位線在計數歸零失敗的同一輪就被推進了，這次下行以後永遠不會再被歸零（seen=$seen_after_fail last_delivered=$last_delivered_before）"
fi
if [ "$count_after_fail" = "5" ]; then
  pass "watchdog：計數歸零失敗的這一輪，計數維持原值，沒有半途而廢的中間狀態"
else
  bad "watchdog：計數在失敗的這一輪變成了 $count_after_fail，預期維持 5"
fi

# ---- 失敗排除後（拿掉樁）重跑一輪：水位線沒追上，下一輪應該還會再試
#      一次，計數真的歸零並接著推進一次，不會永遠卡在舊值 ----
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
count_after_retry="$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")"
if [ "$count_after_retry" = "1" ]; then
  pass "watchdog：失敗排除後下一輪重新歸零並推進一次，計數不會永遠卡在舊值"
else
  bad "watchdog：計數是 $count_after_retry，預期 1（若不是，代表水位線已經追上、這次下行永遠錯過了歸零，只是照舊值繼續累加）"
fi

# ---- 本任務自行補上、修正迴圈第一輪 High 修補：停滯偵測必須是雙
#      worker 樁，不能只放一個 agent ----
# 審查者實測：上一版樁全程只有 w3n-backend 一個 agent，把判斷改壞成
# 「比對整個名單這一輪跟上一輪有沒有任何變動」（名字無關的錯誤讀
# 法），重跑整份套件得到 327 通過、0 失敗，跟改壞前完全一樣——因為清
# 單只有一個 agent 時，「這個 agent 的 stamp 變了嗎」跟「清單裡有任何
# 東西變了嗎」是同一個問題，兩種讀法在這個資料形狀下無法區分。
# state_change_seq 是全域共用的遞增計數器，同時有其他 agent 在動是常
# 態（規格 2.5 實測六個 agent 的值落在同一區間、跨兩個 workspace 交
# 錯），若誤實作成「名單裡任何一個變了就不算停滯」，會讓「某個 worker
# 真的卡住、但團隊裡其他 worker 還在動」這個最常見的情境被判成沒有停
# 滯，恰好跟 wait-peer.sh 死鎖防護當初撞到的教訓（該檔案 3c25fa1
# commit）同一個成因。
#
# 這裡改成兩個 agent：w3n-backend 的 stamp 固定在 5000 不動（該被判定
# 停滯），w3n-frontend 的 stamp 每次呼叫遞增（不該被判定停滯）；用兩
# 輪、中間夾一個很小的真實 sleep（不使用背景行程或無限迴圈，只用
# --once 各跑一次），並疊上 AGENT_TEAM_STALL_SECONDS 覆寫成極小值，驗
# 證門檻真的可覆寫。
rm -f "$T/watchdog-stall-frontend-counter"
printf '{"pane_id":"w3N:p2","held":false,"role":"backend"}' > "$REG/workers/w3n-backend.json"
printf '{"pane_id":"w3N:p5","held":false,"role":"frontend"}' > "$REG/workers/w3n-frontend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  n=0
  if [ -f "$T/watchdog-stall-frontend-counter" ]; then
    n="\$(cat "$T/watchdog-stall-frontend-counter")"
  fi
  n=\$((n + 1))
  printf '%s' "\$n" > "$T/watchdog-stall-frontend-counter"
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"unknown","state_change_seq":5000,"pane_id":"w3N:p2","tab_id":"w3N:t2"},{"name":"w3n-frontend","workspace_id":"w3N","agent_status":"working","state_change_seq":%s,"pane_id":"w3N:p5","tab_id":"w3N:t5"}]}}' "\$((6000 + n))"
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-stall

n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_STALL_SECONDS=2 AGENT_TEAM_POLL_SECONDS=1 AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_mid=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_mid" -eq "$n_inbox_before" ]; then
  pass "watchdog：第一次觀測到這個 stamp 只是建立基準，還不算停滯"
else
  bad "watchdog：第一輪就升級了，門檻沒有生效（before=$n_inbox_before mid=$n_inbox_mid）"
fi
sleep 3
AGENT_TEAM_STALL_SECONDS=2 AGENT_TEAM_POLL_SECONDS=1 AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_mid" ]; then
  pass "watchdog：stamp 不動的 worker（w3n-backend）連續超過門檻時升級（AGENT_TEAM_STALL_SECONDS 可覆寫）"
else
  bad "watchdog：超過門檻仍未升級（mid=$n_inbox_mid after=$n_inbox_after）"
fi
stall_hit_backend=0
stall_hit_frontend=0
while IFS= read -r -d '' f; do
  who="$(jq -r '.worker // empty' "$f")"
  [ "$who" = "w3n-backend" ] && stall_hit_backend=1
  [ "$who" = "w3n-frontend" ] && stall_hit_frontend=1
done < <(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' -print0)
if [ "$stall_hit_backend" -eq 1 ]; then
  pass "watchdog：停滯升級精確指名 stamp 不動的 w3n-backend"
else
  bad "watchdog：停滯升級沒有指名 w3n-backend"
fi
if [ "$stall_hit_frontend" -eq 0 ]; then
  pass "watchdog：stamp 持續變動的 w3n-frontend 沒有被誤判成停滯（不會被別人不動騙過，也不會被自己會動的名單掩蓋 backend 真的不動）"
else
  bad "watchdog：w3n-frontend 也被判定停滯了，篩選邏輯可能改成了名字無關的錯誤讀法"
fi
rm -f "$REG/workers/w3n-frontend.json"

# ---- 本任務自行補上：AGENT_TEAM_AUTO_PUSH_LIMIT 真的可覆寫——把上限
#      調到 1，計數為 1 時應該直接升級，不再自動推進 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":9999,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-auto-push-limit-override

printf '{"pane_id":"w3N:p2","held":false,"role":"backend","auto_push_count":1}' > "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
AGENT_TEAM_AUTO_PUSH_LIMIT=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：AGENT_TEAM_AUTO_PUSH_LIMIT=1 沒有生效，計數 1 仍被推進"
else
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_LIMIT 可覆寫，調到 1 之後計數 1 就改為升級"
fi

# ---- 本任務自行補上：四個門檻值非數字時以 2 結束 ----
rc=0; AGENT_TEAM_POLL_SECONDS=abc bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_POLL_SECONDS 非數字時以 2 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
rc=0; AGENT_TEAM_STALL_SECONDS=abc bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_STALL_SECONDS 非數字時以 2 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_LIMIT=abc bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_LIMIT 非數字時以 2 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
# ---- 線上故障修正新增：AGENT_TEAM_ESCALATION_REPEAT_SECONDS 同樣要做
#      純數字驗證（見 watchdog.sh 檔頭「升級去重」一節）----
rc=0; AGENT_TEAM_ESCALATION_REPEAT_SECONDS=abc bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_ESCALATION_REPEAT_SECONDS 非數字時以 2 結束"
else
  bad "watchdog：得到 rc=$rc"
fi

# ---- 本任務自行補上：未知參數以 2 結束 ----
rc=0; bash "$SCRIPTS/watchdog.sh" --bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：未知參數以 2 結束"
else
  bad "watchdog：得到 rc=$rc"
fi

# ===== watchdog.sh：自動推進的閒置停留門檻與倍增間隔（線上故障修正）=====
# 見 watchdog.sh 檔頭「自動推進的閒置停留門檻」一節：第 k 次推進（k 是
# 目前的 .auto_push_count，從 0 起算）要求 worker 連續閒置（現在減
# .last_seq_changed_at）至少 min(N * 2^k, CAP) 秒；N 預設 360、CAP 預設
# 1500（AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS／AGENT_TEAM_AUTO_PUSH_MAX_
# INTERVAL_SECONDS）。故障形狀：背景工作等待中的 worker 回合結束顯示為
# idle，舊版每個輪詢（20 秒）都推一次，十次推完升級、orchestrator 一回
# 覆又重來。
# 本節共用的小工具：wd_dwell_stub 寫樁（狀態、state_change_seq 由參數給）、
# wd_dwell_worker 重建 w3n-backend 記錄（count、inflight、stamp、已停留秒
# 數由參數給；stamp 空字串代表從未觀察過）。
wd_dwell_stub() {
  local status="$1" seq="$2"
  cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"$status","state_change_seq":$seq,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
  chmod +x "$STUB_BIN/herdr"
}
wd_dwell_worker() {
  local count="$1" inflight="$2" stamp="$3" dwell="$4" now
  now="$(date +%s)"
  jq -n --argjson c "$count" --arg inflight "$inflight" --arg stamp "$stamp" --argjson at "$((now - dwell))" \
    '{pane_id:"w3N:p2",held:false,role:"backend",stage:"running",auto_push_count:$c}
     | if $inflight != "" then .auto_push_inflight = ($inflight == "true") else . end
     | if $stamp != "" then .last_seq_stamp = $stamp | .last_seq_changed_at = $at else . end' \
    > "$REG/workers/w3n-backend.json"
}
wd_pushed() { grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; }
wd_field() { jq -r ".$1 | if . == null then \"absent\" else . end" "$REG/workers/w3n-backend.json"; }

wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-idle

# ---- 故障本身：剛變成 idle（dwell 0 < N）不得推進 ----
wd_dwell_worker 0 "" 7000 0
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed; then
  bad "watchdog：剛閒置（停留 0 秒，低於 N=360）就被推進了——沒有停留門檻"
else
  pass "watchdog：閒置停留低於 N 時不推進"
fi
if [ "$(wd_field auto_push_count)" = "0" ]; then
  pass "watchdog：停留不足時計數維持 0"
else
  bad "watchdog：停留不足時計數變成 $(wd_field auto_push_count)"
fi

# ---- 停留達 N、計數 0：推進，計數 1，inflight 變 true ----
wd_dwell_worker 0 "" 7000 400
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed; then
  pass "watchdog：停留達 N（計數 0）時推進"
else
  bad "watchdog：停留 400 秒、計數 0 沒有推進"
fi
if [ "$(wd_field auto_push_count)" = "1" ]; then
  pass "watchdog：推進後計數為 1"
else
  bad "watchdog：推進後計數是 $(wd_field auto_push_count)"
fi
if [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：推進成功後 .auto_push_inflight 為 true"
else
  bad "watchdog：推進後 .auto_push_inflight 是 $(wd_field auto_push_inflight)"
fi

# ---- 計數 1 要 2N=720 秒：N 與 2N 之間不推，達 2N 才推 ----
wd_dwell_worker 1 false 7000 400
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed; then
  bad "watchdog：計數 1、停留 400 秒（介於 N 與 2N 之間）就推進了"
else
  pass "watchdog：計數 1 時停留介於 N 與 2N 之間不推進"
fi
wd_dwell_worker 1 false 7000 730
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed && [ "$(wd_field auto_push_count)" = "2" ]; then
  pass "watchdog：計數 1 時停留達 2N 推進，計數變 2"
else
  bad "watchdog：計數 1、停留 730 秒沒有推進（count=$(wd_field auto_push_count)）"
fi

# ---- CAP：計數 3 時 N*2^3=2880 超過 CAP=1500，以 CAP 為準 ----
wd_dwell_worker 3 false 7000 1400
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed; then
  bad "watchdog：計數 3、停留 1400 秒（低於 CAP）就推進了"
else
  pass "watchdog：計數 3 時停留低於 CAP 不推進"
fi
wd_dwell_worker 3 false 7000 1510
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed && [ "$(wd_field auto_push_count)" = "4" ]; then
  pass "watchdog：計數 3 時 N*2^k 超過 CAP，停留達 CAP 即推進（不必等 2880 秒）"
else
  bad "watchdog：計數 3、停留 1510 秒沒有推進（count=$(wd_field auto_push_count)）"
fi

# ---- 環境變數可覆寫：N=10 時停留 15 秒（計數 0）即推進 ----
wd_dwell_worker 0 "" 7000 15
: > "$HERDR_CALL_LOG"
AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=10 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS 可覆寫"
else
  bad "watchdog：AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=10 沒有生效"
fi
wd_dwell_worker 3 false 7000 15
: > "$HERDR_CALL_LOG"
AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=10 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS 可覆寫（計數 3、CAP=10、停留 15 秒即推進）"
else
  bad "watchdog：AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=10 沒有生效"
fi

# ---- 預設上限是 4：計數 4 在沒有環境變數覆寫時升級，且不必等停留時間
#      （達上限升級維持原本的時機）----
wd_dwell_worker 4 false 7000 0
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_before" ] && ! wd_pushed; then
  pass "watchdog：預設上限 4——計數 4 的第一個閒置輪詢就升級，不再推進、不等停留時間"
else
  bad "watchdog：計數 4 沒有照預設上限升級（before=$n_inbox_before after=$n_inbox_after）"
fi

# ---- 自行恢復活動歸零：沒有 inflight 時，stamp 變動且新狀態是 working
#      或 blocked（worker 進入活動狀態）才把計數歸零 ----
wd_dwell_stub working 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-self-resume
wd_dwell_worker 3 false 6000 5000
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "0" ]; then
  pass "watchdog：非推進造成的 stamp 變動（inflight=false）把計數歸零"
else
  bad "watchdog：自行恢復活動後計數是 $(wd_field auto_push_count)，預期 0"
fi
wd_dwell_worker 3 "" 6000 5000
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "0" ]; then
  pass "watchdog：.auto_push_inflight 欄位缺席時視同 false，stamp 變動同樣歸零"
else
  bad "watchdog：inflight 缺席時計數是 $(wd_field auto_push_count)，預期 0"
fi
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-after-self-resume

# ---- stamp 沒變就不歸零（歸零只由 stamp 變動觸發）----
wd_dwell_worker 2 false 7000 100
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "2" ]; then
  pass "watchdog：stamp 沒變時計數不被歸零"
else
  bad "watchdog：stamp 沒變計數卻變成 $(wd_field auto_push_count)"
fi

# ---- 第一次觀察（.last_seq_stamp 缺席）不歸零：安全選項 ----
wd_dwell_worker 3 false "" 0
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "3" ]; then
  pass "watchdog：第一次觀察到 worker（沒有舊 stamp）不歸零"
else
  bad "watchdog：第一次觀察就把計數歸零成 $(wd_field auto_push_count)"
fi

# ---- 推進造成的活動不歸零：inflight=true、stamp 變、狀態 working → 計數
#      與 inflight 都不動；之後 stamp 再變成 idle → 計數不動、inflight 清
#      掉 ----
wd_dwell_stub working 7001
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-working
wd_dwell_worker 2 true 7000 100
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "2" ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：推進造成的活動（inflight=true、working）不歸零，inflight 維持 true"
else
  bad "watchdog：推進造成的活動後 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi
wd_dwell_stub idle 7002
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-working-then-idle
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "2" ] && [ "$(wd_field auto_push_inflight)" = "false" ]; then
  pass "watchdog：推進造成的回合結束（stamp 變、idle）計數不動、inflight 清成 false"
else
  bad "watchdog：回合結束後 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi
if wd_pushed; then
  bad "watchdog：回合剛結束（停留 0 秒）就又推進了"
else
  pass "watchdog：回合剛結束時停留重新起算，不立刻再推"
fi
# 清掉 inflight 之後，下一次自行恢復才歸零。
wd_dwell_stub working 7003
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-spontaneous-after-clear
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "0" ]; then
  pass "watchdog：inflight 清掉之後的下一次活動才被視為自行恢復而歸零"
else
  bad "watchdog：inflight 清掉後的活動沒有歸零，計數 $(wd_field auto_push_count)"
fi
# ---- 審查 I3：idle／done／unknown 之間的 stamp 變動不是自行恢復活動 ----
# inflight=false、stamp 變動、新狀態不是 working／blocked：什麼都不動。
for wd_flap_status in idle "done" unknown; do
  wd_dwell_stub "$wd_flap_status" 7005
  hat_assert_herdr_stubbed "$STUB_BIN" "watchdog-dwell-flap-$wd_flap_status"
  wd_dwell_worker 3 false 7000 100
  bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
  if [ "$(wd_field auto_push_count)" = "3" ]; then
    pass "watchdog：inflight=false、stamp 變動、狀態 $wd_flap_status 不歸零（worker 什麼都沒做）"
  else
    bad "watchdog：狀態 $wd_flap_status 的 stamp 變動把計數變成 $(wd_field auto_push_count)，預期維持 3"
  fi
done
# blocked 是活動狀態：歸零（同一輪接著走 blocked 升級，不影響計數斷言）。
wd_dwell_stub blocked 7006
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-self-resume-blocked
wd_dwell_worker 3 false 7000 100
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "0" ]; then
  pass "watchdog：inflight=false、stamp 變動、狀態 blocked（進入活動狀態）把計數歸零"
else
  bad "watchdog：blocked 的 stamp 變動後計數是 $(wd_field auto_push_count)，預期 0"
fi

# ---- 自行恢復活動歸零時，升級閂鎖同一輪清掉（working 不是升級條件）----
wd_dwell_stub working 7007
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-latch-clear
wd_dwell_worker 4 false 7000 100
jq '.escalation_active="auto_push_limit"' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "0" ] && [ "$(wd_field escalation_active)" = "absent" ]; then
  pass "watchdog：已被閂鎖的達上限升級，自行恢復活動歸零後同一輪閂鎖清空"
else
  bad "watchdog：閂鎖中自行恢復活動後 count=$(wd_field auto_push_count) escalation_active=$(wd_field escalation_active)"
fi

# ---- 推進造成的回合期間 blocked：旗標維持 true、計數不動 ----
wd_dwell_stub blocked 7008
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-inflight-blocked
wd_dwell_worker 2 true 7000 100
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "2" ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：推進造成的回合期間 blocked，計數不動、inflight 維持 true"
else
  bad "watchdog：inflight 期間 blocked 後 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi

# ---- done 的 stamp 變動同樣清掉 inflight、計數不動 ----
wd_dwell_stub "done" 7009
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-inflight-done
wd_dwell_worker 2 true 7000 100
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "2" ] && [ "$(wd_field auto_push_inflight)" = "false" ]; then
  pass "watchdog：inflight=true、stamp 變動、狀態 done 清掉 inflight，計數不動"
else
  bad "watchdog：done 的 stamp 變動後 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi

# ---- 審查 I2：stamp 追蹤是單次轉換，寫入失敗不得造成歸零或清旗標 ----
# 用 jq 樁只在轉換式含 .last_seq_stamp 時失敗（其餘呼叫轉給真的 jq），模
# 擬「stamp 追蹤寫入失敗」；情境：inflight=true、stamp 變動、狀態 idle——
# 正常會清旗標、計數不動；失敗那一輪什麼都不該變（尤其不能出現「旗標已
# 清、stamp 沒追上」，否則下一輪同一個 stamp 變動會在 inflight=false 下
# 被判成自行恢復活動而誤歸零），失敗排除後下一輪照常清旗標、計數仍不歸零。
wd_dwell_stub working 7010
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-stamp-write-fail
wd_dwell_worker 3 true 7000 100
cat > "$STUB_BIN/jq" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  case "$a" in
    *'.last_seq_stamp = $stamp'*)
      echo "stub jq: 模擬 stamp 追蹤寫入失敗" >&2
      exit 1
      ;;
  esac
done
exec /usr/bin/jq "$@"
STUB
chmod +x "$STUB_BIN/jq"
hash -r
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
wd_fail_count="$(wd_field auto_push_count)"
wd_fail_inflight="$(wd_field auto_push_inflight)"
wd_fail_stamp="$(wd_field last_seq_stamp)"
rm -f "$STUB_BIN/jq"
hash -r
if [ "$wd_fail_count" = "3" ] && [ "$wd_fail_inflight" = "true" ] && [ "$wd_fail_stamp" = "7000" ]; then
  pass "watchdog：stamp 追蹤寫入失敗的那一輪，計數、inflight、stamp 都維持原樣（整筆沒變）"
else
  bad "watchdog：寫入失敗那一輪 count=$wd_fail_count inflight=$wd_fail_inflight stamp=$wd_fail_stamp，預期 3／true／7000"
fi
wd_dwell_stub idle 7011
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-stamp-write-retry
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "3" ] && [ "$(wd_field auto_push_inflight)" = "false" ]; then
  pass "watchdog：失敗排除後下一輪照常清掉 inflight，計數沒有被誤歸零"
else
  bad "watchdog：重試那一輪 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)，預期 3／false"
fi

# ---- 再審 Important：自動推進也是先寫 inflight、再送 ----
# (a) inflight 寫入失敗（jq 樁只在寫 .auto_push_inflight 時失敗）：這一輪不
#     得送出（否則送出成功、旗標沒寫，下一輪 working 的 stamp 變動會被當
#     成自發活動而誤歸零），計數不動；失敗排除後下一輪正常推進。
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-inflight-write-fail
wd_dwell_worker 1 false 7000 730
cat > "$STUB_BIN/jq" <<'STUB'
#!/usr/bin/env bash
for a in "$@"; do
  if [ "$a" = '.auto_push_inflight = $v' ]; then
    echo "stub jq: 模擬 .auto_push_inflight 寫入失敗" >&2
    exit 1
  fi
done
exec /usr/bin/jq "$@"
STUB
chmod +x "$STUB_BIN/jq"
hash -r
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
wd_pushed_during_fail=0
if wd_pushed; then wd_pushed_during_fail=1; fi
wd_fail_count="$(wd_field auto_push_count)"
wd_fail_inflight="$(wd_field auto_push_inflight)"
rm -f "$STUB_BIN/jq"
hash -r
if [ "$wd_pushed_during_fail" -eq 0 ] && [ "$wd_fail_count" = "1" ] && [ "$wd_fail_inflight" != "true" ]; then
  pass "watchdog：自動推進的 inflight 寫入失敗時這一輪不送出、計數不動（沒有「送出了卻沒設旗標」）"
else
  bad "watchdog：inflight 寫入失敗那一輪 pushed=$wd_pushed_during_fail count=$wd_fail_count inflight=$wd_fail_inflight"
fi
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed && [ "$(wd_field auto_push_count)" = "2" ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：失敗排除後下一輪照常推進，計數 2、inflight 為 true"
else
  bad "watchdog：重試那一輪 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi
# (b) 送出失敗：旗標在送出之前已設、不收回，計數不加。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":7000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
if [ "\$1 \$2" = "agent prompt" ]; then
  printf '{"error":{"code":"unknown_error","message":"送出失敗"}}' >&2
  exit 1
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-push-send-fails
wd_dwell_worker 1 false 7000 730
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if wd_pushed && [ "$(wd_field auto_push_inflight)" = "true" ] && [ "$(wd_field auto_push_count)" = "1" ]; then
  pass "watchdog：自動推進送出失敗時 inflight 已是 true（先寫再送、不收回），計數仍不加"
else
  bad "watchdog：推進送出失敗後 inflight=$(wd_field auto_push_inflight) count=$(wd_field auto_push_count)"
fi
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-after-push-send-fails

# ---- 審查 I1：旗標在送出「之前」就已經是 true ----
# 樁在收到 agent prompt 的當下把 worker 記錄裡的 .auto_push_inflight 抄到
# 檔案裡，事後比對；instruct.sh 與補投兩條路徑各驗一次。
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":7012,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
if [ "\$1 \$2" = "agent prompt" ]; then
  /usr/bin/jq -r '.auto_push_inflight // "absent"' "$REG/workers/w3n-backend.json" > "$T/inflight-at-send"
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-before-send
rm -f "$T/inflight-at-send"
wd_dwell_worker 3 false 7012 100
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '停手' --kind halt >/dev/null 2>&1
if [ "$(cat "$T/inflight-at-send" 2>/dev/null)" = "true" ]; then
  pass "instruct：agent prompt 送出的當下 .auto_push_inflight 已經是 true（先寫再送）"
else
  bad "instruct：送出當下 inflight 是 '$(cat "$T/inflight-at-send" 2>/dev/null)'，預期 true"
fi
rm -f "$T/inflight-at-send"
wd_dwell_worker 3 false 7012 100
jq '.pending_resend=[{"text":"補投","kind":"instruct"}]' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(cat "$T/inflight-at-send" 2>/dev/null)" = "true" ]; then
  pass "watchdog：補投送出的當下 .auto_push_inflight 已經是 true（先寫再送）"
else
  bad "watchdog：補投送出當下 inflight 是 '$(cat "$T/inflight-at-send" 2>/dev/null)'，預期 true"
fi
# 同一個補投：非 halt 補投成功後計數歸零、inflight 為 true。
if [ "$(wd_field auto_push_count)" = "0" ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：非 halt 補投成功後計數歸零，inflight 為 true"
else
  bad "watchdog：非 halt 補投後 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi

# ---- instruct.sh 結束碼 7（進待補送佇列）：旗標已經在送出之前設成 true，
#      失敗也不收回，最終仍是 true ----
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
printf '{"error":{"code":"agent_blocked","message":"blocked"}}' >&2
exit 1
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" instruct-exit7-inflight
wd_dwell_worker 3 false 7012 100
rc=0; bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '停手' --kind halt >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 7 ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "instruct：結束碼 7（進待補送佇列）時 .auto_push_inflight 仍是 true（送出之前已設、失敗不收回）"
else
  bad "instruct：結束碼 7 路徑 rc=$rc inflight=$(wd_field auto_push_inflight)，預期 7／true"
fi
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-after-exit7

# ---- 叫停不是續杯（延續 instruct.sh「叫停不是續杯」）：成功送達的下行引
#      發的回合不是自發活動——--kind halt 送達後 .auto_push_inflight 為
#      true，之後 stamp 變成 working、再變成 idle，計數都不得歸零 ----
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-halt
wd_dwell_worker 3 false 7000 100
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '停手' --kind halt >/dev/null 2>&1
if [ "$(wd_field auto_push_inflight)" = "true" ] && [ "$(wd_field last_delivered_at)" = "absent" ]; then
  pass "instruct：成功送達 --kind halt 後 .auto_push_inflight 為 true，且仍不寫 .last_delivered_at"
else
  bad "instruct：halt 送達後 inflight=$(wd_field auto_push_inflight) last_delivered_at=$(wd_field last_delivered_at)"
fi
wd_dwell_stub working 7001
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-halt-working
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "3" ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：halt 引發的回合（stamp 變、working）不歸零計數，inflight 維持 true"
else
  bad "watchdog：halt 後 working 輪 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi
wd_dwell_stub idle 7002
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-halt-idle
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "3" ] && [ "$(wd_field auto_push_inflight)" = "false" ]; then
  pass "watchdog：halt 引發的回合結束（stamp 變、idle）計數仍不歸零，inflight 清成 false"
else
  bad "watchdog：halt 後 idle 輪 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)（計數被歸零代表叫停續杯的洞重開了）"
fi

# ---- 非 halt 下行：計數照舊由 .last_delivered_at 水位線歸零 ----
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-nonhalt
wd_dwell_worker 3 false 7000 100
bash "$SCRIPTS/instruct.sh" --to w3n-backend --text '繼續處理' >/dev/null 2>&1
if [ "$(wd_field auto_push_inflight)" = "true" ] && [ "$(wd_field last_delivered_at)" != "absent" ]; then
  pass "instruct：成功送達非 halt 下行後寫 .last_delivered_at，且 .auto_push_inflight 為 true"
else
  bad "instruct：非 halt 送達後 inflight=$(wd_field auto_push_inflight) last_delivered_at=$(wd_field last_delivered_at)"
fi
wd_dwell_stub working 7001
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-nonhalt-working
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
# 水位線歸零只在 idle／done 的輪詢才跑（working 時看門狗在更早處就返回），
# 所以回合結束（idle）那一輪才看得到歸零。
wd_dwell_stub idle 7002
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-nonhalt-idle
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(wd_field auto_push_count)" = "0" ]; then
  pass "watchdog：非 halt 下行仍經 .last_delivered_at 水位線把計數歸零"
else
  bad "watchdog：非 halt 下行後計數是 $(wd_field auto_push_count)，預期 0"
fi

# ---- 補投：halt 那一筆補投成功不歸零計數，但 inflight 設成 true ----
wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-resend-halt
wd_dwell_worker 3 false 7000 100
jq '.pending_resend=[{"text":"停手","kind":"halt"}]' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.pending_resend | length' "$REG/workers/w3n-backend.json")" = "0" ] \
  && [ "$(wd_field auto_push_count)" = "3" ] && [ "$(wd_field auto_push_inflight)" = "true" ]; then
  pass "watchdog：補投 halt 成功後計數不歸零，inflight 為 true"
else
  bad "watchdog：補投 halt 後 count=$(wd_field auto_push_count) inflight=$(wd_field auto_push_inflight)"
fi

wd_dwell_stub idle 7000
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-dwell-validation

# ---- 啟動驗證：新環境變數同樣要純數字（且不超過 9 位數）、1 <= N <= CAP、
#      CAP + 輪詢間隔 <= stall ----
rc=0; AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=abc bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS 非數字時以 2 結束"
else
  bad "watchdog：IDLE_SECONDS=abc 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=abc bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS 非數字時以 2 結束"
else
  bad "watchdog：MAX_INTERVAL_SECONDS=abc 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=0 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=0 時以 2 結束（N 至少 1）"
else
  bad "watchdog：IDLE_SECONDS=0 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1600 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：N 大於 CAP（1600 > 預設 1500）時以 2 結束"
else
  bad "watchdog：N>CAP 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1800 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：CAP 等於預設 stall（1800）時以 2 結束（否則第 4 次推進永遠搶不過停滯升級）"
else
  bad "watchdog：CAP=stall 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_STALL_SECONDS=1000 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：CAP（預設 1500）大於覆寫後的 stall（1000）時以 2 結束"
else
  bad "watchdog：CAP>stall 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_STALL_SECONDS=1520 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：CAP + 輪詢間隔剛好等於 stall（1500 + 20 = 1520）時通過驗證"
else
  bad "watchdog：CAP+POLL=stall 邊界得到 rc=$rc"
fi
rc=0; AGENT_TEAM_STALL_SECONDS=1519 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：CAP + 輪詢間隔比 stall 大 1（1500 + 20 > 1519）時以 2 結束"
else
  bad "watchdog：CAP+POLL>stall 邊界得到 rc=$rc"
fi
rc=0; AGENT_TEAM_POLL_SECONDS=300 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：覆寫輪詢間隔 300 使 CAP + 輪詢間隔剛好等於預設 stall（1800）時通過驗證"
else
  bad "watchdog：POLL=300 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_POLL_SECONDS=301 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：輪詢間隔 301 使 CAP + 輪詢間隔超過預設 stall 時以 2 結束"
else
  bad "watchdog：POLL=301 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=12345678901234567890 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS 為 20 位數時以 2 結束（不回繞）"
else
  bad "watchdog：IDLE_SECONDS 20 位數得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=12345678901234567890 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS 為 20 位數時以 2 結束（不回繞）"
else
  bad "watchdog：MAX_INTERVAL_SECONDS 20 位數得到 rc=$rc"
fi
rc=0; AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=0360 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=0360（前導 0）仍通過驗證，不被當成八進位"
else
  bad "watchdog：IDLE_SECONDS=0360 得到 rc=$rc"
fi
rc=0; AGENT_TEAM_POLL_SECONDS=12345678901234567890 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_POLL_SECONDS 為 20 位數時以 2 結束（不讓 CAP + 輪詢間隔的算術回繞）"
else
  bad "watchdog：POLL_SECONDS 20 位數得到 rc=$rc"
fi
rc=0; AGENT_TEAM_STALL_SECONDS=12345678901234567890 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then
  pass "watchdog：AGENT_TEAM_STALL_SECONDS 為 20 位數時以 2 結束（不讓停滯門檻的算術回繞）"
else
  bad "watchdog：STALL_SECONDS 20 位數得到 rc=$rc"
fi
# 9 位數的邊界：N、CAP、STALL 都是 9 位數且彼此滿足關係（999999000 + 20 <=
# 999999999），三倍預設（NEEDYOU 上限）的算術也不出問題。
rc=0; AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=100000000 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=999999000 \
  AGENT_TEAM_STALL_SECONDS=999999999 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：N、CAP、STALL 恰好 9 位數且滿足關係時通過驗證（含 STALL * 3 的預設算術）"
else
  bad "watchdog：9 位數邊界得到 rc=$rc"
fi

# ===== watchdog.sh：升級去重（線上故障修正）=====
# 見 watchdog.sh 檔頭「升級去重」一節：同一個條件只在「從不成立變成成
# 立」的那一輪發出一次；持續成立時最多每隔 AGENT_TEAM_ESCALATION_
# REPEAT_SECONDS 秒重提一次；條件換了（哪怕上一個條件剛剛才發過）要
# 不受重提間隔壓抑、立刻發；這一輪四個條件都不成立時清空閂鎖，讓下次
# 重新成立能立刻再發。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"

# ---- blocked：從不成立變成成立，立刻升級 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":30000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalation-dedup

n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_first=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_first" -gt "$n_inbox_before" ]; then
  pass "watchdog：升級去重——條件從不成立變成成立時立刻發出"
else
  bad "watchdog：第一次進入 blocked 應該立刻升級，卻沒有（before=$n_inbox_before after=$n_inbox_after_first）"
fi

# ---- 持續 blocked、重提間隔還沒到：不重複發 ----
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_second=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_second" -eq "$n_inbox_after_first" ]; then
  pass "watchdog：升級去重——同一個條件在重提間隔內不會重複發出"
else
  bad "watchdog：重提間隔內又多發了一次（after_first=$n_inbox_after_first after_second=$n_inbox_after_second）"
fi

# ---- 持續 blocked、真的超過重提間隔：重新發一次 ----
sleep 2
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_repeat=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_repeat" -gt "$n_inbox_after_second" ]; then
  pass "watchdog：升級去重——超過 AGENT_TEAM_ESCALATION_REPEAT_SECONDS 後重新提醒一次"
else
  bad "watchdog：超過重提間隔仍未重新升級（after_second=$n_inbox_after_second after_repeat=$n_inbox_after_repeat）"
fi

# ---- 條件換了（blocked → auto_push_limit）：不受重提間隔壓抑，立刻發
#      ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":30001,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalation-dedup-switch

jq '.auto_push_count=99' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
# stamp 對齊樁（30001），否則這一輪會被當成 worker 自己恢復活動而把計數歸零，
# 測不到「條件從 blocked 換成達上限」。
wd_seed_dwell w3n-backend 30001
n_inbox_before_switch=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 AGENT_TEAM_AUTO_PUSH_LIMIT=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_switch=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_switch" -gt "$n_inbox_before_switch" ]; then
  pass "watchdog：升級去重——條件從 blocked 換成 auto_push_limit 時不受重提間隔壓抑，立刻發出"
else
  bad "watchdog：換了條件仍被重提間隔壓抑，沒有立刻升級（before=$n_inbox_before_switch after=$n_inbox_after_switch）"
fi

# ---- 條件不再成立：清空閂鎖 ----
jq '.auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 AGENT_TEAM_AUTO_PUSH_LIMIT=10 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if [ "$(jq -r '.escalation_active // empty' "$REG/workers/w3n-backend.json")" = "" ]; then
  pass "watchdog：升級去重——這一輪沒有任何條件成立時把閂鎖清空"
else
  bad "watchdog：閂鎖沒有清空，殘留 '$(jq -r '.escalation_active' "$REG/workers/w3n-backend.json")'"
fi

# ---- 閂鎖清空後，同一個條件重新成立能立刻再發（不受剛才 100 秒重提
#      間隔殘留影響）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":30002,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalation-dedup-resume

n_inbox_before_resume=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_resume=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_resume" -gt "$n_inbox_before_resume" ]; then
  pass "watchdog：升級去重——閂鎖清空後同一個條件重新成立能立刻再發"
else
  bad "watchdog：閂鎖清空後條件重新成立卻沒有立刻升級（before=$n_inbox_before_resume after=$n_inbox_after_resume）"
fi

# ===== watchdog.sh：blocked 升級不得被停滯偵測永久蓋掉（修正迴圈）=====
# 見 watchdog.sh 檔頭「修正迴圈：blocked 升級搬到停滯偵測之前」一節：
# 一個 `.stage` 是 running、連續卡在核准框超過 AGENT_TEAM_STALL_
# SECONDS 的 worker，第 3 項（停滯偵測）的觸發狀態清單本來就包含
# blocked；若這一項跑在第 2a 項（blocked 一律升級）之前，兩者共用同一
# 個去重閂鎖，第 3 項會搶先把條件切成 stall 並 `return 0`，讓 2a 那一
# 輪起永遠執行不到——摘要因此從「卡在核准框，有 N 筆積壓，需要有人去
# 按」永久退化成看不出積壓量的「已停滯」通用訊息，而卡超過門檻的
# worker 正是積壓最可能已經很可觀的那一個。
#
# state_change_seq 全程固定不動，模擬「真的卡在同一個核准框，沒有任何
# 狀態轉換」；AGENT_TEAM_STALL_SECONDS 覆寫成 2 秒（自動推進停留門檻
# 的兩個環境變數同時壓到 1 秒、輪詢間隔也壓到 1 秒：啟動驗證要求 CAP +
# 輪詢間隔 <= stall、N 至少 1，所以 stall 最小只能是 2）、
# AGENT_TEAM_ESCALATION_REPEAT_SECONDS 未設時預設等於覆寫後的
# stall_seconds（見 watchdog.sh `escalation_repeat_seconds="${AGENT_
# TEAM_ESCALATION_REPEAT_SECONDS:-$stall_seconds}"`），中間夾一個 3 秒
# 的真實 sleep，確保第二輪的 elapsed 同時超過兩個門檻——不論是哪一項
# 搶到，第二輪都一定會落一筆新的升級訊息，斷言因此能直接比對「這筆新
# 訊息是哪個措辭」，不必用推論代替。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","pending_resend":[{"text":"a"},{"text":"b"},{"text":"c"}]}' \
  > "$REG/workers/w3n-blockedstall.json"

cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-blockedstall","workspace_id":"w3N","agent_status":"blocked","state_change_seq":40000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-blocked-vs-stall

# 第一輪：建立 state_change_seq 基準，`.last_seq_changed_at` 剛寫入，
# 停滯偵測的 elapsed 是 0，不會誤觸；blocked 升級本身不看 elapsed，這
# 一輪會先落一筆帶佇列筆數的 blocked 訊息，供後面確認前置狀態正確。
AGENT_TEAM_STALL_SECONDS=2 AGENT_TEAM_POLL_SECONDS=1 AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
first_seq="$(hat_last_seq_for_worker w3n-blockedstall)"
first_summary="$(jq -r '.summary' "$REG/inbox/${first_seq}-w3n-blockedstall.json")"
case "$first_summary" in
  *"核准框"*"待補送佇列"*) pass "watchdog：第一輪（建立基準）就已經是帶佇列筆數的 blocked 訊息" ;;
  *) bad "watchdog：第一輪的訊息不是預期的 blocked 措辭，前置狀態不對：$first_summary" ;;
esac
# ---- 本任務自行補上：待補送筆數的數字本身要被釘住，不能只比對「有
#      這幾個詞」——.pending_resend 構造了 3 筆（a／b／c），jq 取值壞
#      掉（一律算 0 或抓錯欄位）時摘要仍會寫出一個數字、測試仍會照綠，
#      只比對措辭抓不到這種壞法 ----
case "$first_summary" in
  *"有 3 筆下行卡在待補送佇列"*) pass "watchdog：第一輪 blocked 升級摘要精確帶出待補送筆數 3" ;;
  *) bad "watchdog：第一輪 blocked 升級摘要沒有精確帶出待補送筆數 3：$first_summary" ;;
esac

sleep 3
n_inbox_before="$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)"
AGENT_TEAM_STALL_SECONDS=2 AGENT_TEAM_POLL_SECONDS=1 AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after="$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)"
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：blocked 且已超過停滯門檻時，第二輪仍然落了一筆新的升級訊息"
else
  bad "watchdog：得到 before=$n_inbox_before after=$n_inbox_after，第二輪沒有任何新升級（前置條件不成立，後面的訊息內容斷言沒有意義）"
fi

second_seq="$(hat_last_seq_for_worker w3n-blockedstall)"
second_summary="$(jq -r '.summary' "$REG/inbox/${second_seq}-w3n-blockedstall.json")"
case "$second_summary" in
  *"核准框"*"待補送佇列"*)
    pass "watchdog：blocked 且已超過停滯門檻時，第二輪的升級訊息仍是帶佇列筆數的 blocked 訊息，沒有被停滯訊息蓋掉"
    ;;
  *)
    bad "watchdog：blocked 且已超過停滯門檻時，第二輪的升級訊息被換成看不出積壓量的通用訊息：$second_summary"
    ;;
esac
# ---- 本任務自行補上：同上，第二輪的數字也要被釘住 ----
case "$second_summary" in
  *"有 3 筆下行卡在待補送佇列"*) pass "watchdog：第二輪 blocked 升級摘要仍精確帶出待補送筆數 3" ;;
  *) bad "watchdog：第二輪 blocked 升級摘要沒有精確帶出待補送筆數 3：$second_summary" ;;
esac
case "$second_summary" in
  *"已停滯"*)
    bad "watchdog：升級訊息裡混進了停滯偵測的措辭，代表停滯偵測搶先攔截了 blocked 的 worker：$second_summary"
    ;;
  *)
    pass "watchdog：升級訊息沒有被停滯偵測的措辭取代"
    ;;
esac
rm -f "$REG/workers/w3n-blockedstall.json"

# ===== watchdog.sh：升級閂鎖只在真正落地後才記錄（獨立審查 High）=====
# hat_wd_escalate_once 原本先寫 .escalation_active／.escalation_
# last_at，才呼叫 hat_wd_escalate；hat_wd_escalate 內部的配號與六次
# hat_json_set 任一步失敗都是 hat_die 5，那時閂鎖已經先落地——後果是
# 「升級其實沒發出去，系統卻以為發了」，下一輪被自己的重提間隔壓抑到
# 一個重提間隔之後。這裡不驗證正常路徑（已經綠了），而是真的讓
# hat_wd_escalate 內部失敗：把 team.json 的 next_seq 釘死成一個已知值
# （下面用 800），預先在 hat_watchdog_allocate_seq 會配到的那個 inbox
# 檔案的鎖檔上，用背景行程持有 flock，讓 hat_wd_escalate 內第一次
# hat_json_set（寫 .token）真的因為等鎖逾時而 hat_die 5，藉此讓升級動
# 作本身失敗，而不是猜測失敗長什麼樣子。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"
jq '.next_seq=800' "$REG/team.json" > "$T/t" && mv "$T/t" "$REG/team.json"
mkdir -p "$REG/inbox"
expected_seq_file="$REG/inbox/800-w3n-backend.json"
rm -f "$expected_seq_file" "${expected_seq_file}.lock"
# 持鎖時間刻意抓得比逾時上限寬裕很多（8 秒 vs. 1 秒逾時）：watchdog.sh
# 這一輪在真的碰到這個鎖之前，還要先走過待補送補投、需求觀測、停滯判
# 斷等好幾步，每一步都是實際的行程呼叫，這個環境量測到的開銷不穩
# 定，餘裕不夠時持鎖者會在還沒真的產生鎖競爭前就先放手，讓斷言退化成
# 在驗證一個沒有競爭的空情境。
( exec 9>"${expected_seq_file}.lock"; flock -x 9; sleep 8 ) &
lock_holder_pid=$!
sleep 0.3

cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":50000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalation-latch-ordering

AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
wait "$lock_holder_pid"
active_after_failed_escalate="$(jq -r '.escalation_active // empty' "$REG/workers/w3n-backend.json")"
if [ "$active_after_failed_escalate" != "blocked" ]; then
  pass "watchdog：升級動作本身失敗時，閂鎖不會被誤記成「剛發過」"
else
  bad "watchdog：升級明明失敗（inbox 記錄卡在鎖逾時），閂鎖卻已經記成 blocked，下一輪會被重提間隔誤壓抑"
fi

n_inbox_before_retry=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_retry=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_retry" -gt "$n_inbox_before_retry" ]; then
  pass "watchdog：升級失敗排除後，下一輪能立刻重試，不會被誤記的閂鎖壓抑到一個重提間隔之後"
else
  bad "watchdog：下一輪仍然沒有發出升級（before=$n_inbox_before_retry after=$n_inbox_after_retry）"
fi
rm -f "$expected_seq_file"

# ===== watchdog.sh：hat_wd_escalate 依 error.code 分類 .delivery（獨立
#      審查修正：五個升級呼叫點共用的唯一投遞點，原本投遞失敗一律標成
#      blocked，不看實際的 error.code）=====
# 用 blocked 這個呼叫點觸發升級（不需要跨輪等待，最簡單）；驗證的是
# hat_wd_escalate 本身依 AGENT_TEAM_HERDR_ERROR_CODE 分類的行為——它是
# 五個升級呼叫點（含 identity_lost）共用的唯一投遞點，這裡驗證一次即
# 涵蓋其餘四個，不需要逐一在每個呼叫點重複驗證。
# agent list 同時列出 orchestrator 自己（idle，找得到）與這個 worker
# （blocked），讓 hat_wd_retry_blocked_inbox 的「orchestrator 名稱查
# 無」分支這一輪不成立，.orchestrator_alert_active 保持不動——這樣下面
# 「tab rename 是否被呼叫」的斷言才能乾淨地歸因於 hat_wd_escalate 這條
# 新路徑，而不是跟另一個同樣會呼叫 hat_alert_orchestrator_tab 的分支混
# 在一起。pane_id 用 w3N:p5，跟本節其餘測試用的 w3N:p2 分開，避免這個
# worker 假造的 pane_id 被其他仍留著 w3N:p2 的 worker 記錄（例如
# w3n-backend）誤判成「pane 佔用者換人」。

# ---- agent_not_found：.delivery 記 orchestrator_lost，且呼叫
#      hat_alert_orchestrator_tab 拉警報（tab rename）----
printf '{"pane_id":"w3N:p5","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-escalatecode.json"
hat_json_set "$REG/team.json" '.orchestrator_tab' '"w3N:t1"'
hat_json_set "$REG/team.json" '.orchestrator_tab_label' '"[1] Orchestrator"'
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent list")
    printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"idle","state_change_seq":59999,"pane_id":"w3N:p1","tab_id":"w3N:t1"},{"name":"w3n-escalatecode","workspace_id":"w3N","agent_status":"blocked","state_change_seq":60000,"pane_id":"w3N:p5","tab_id":"w3N:t5"}]}}'
    ;;
  "agent prompt")
    printf '{"error":{"code":"agent_not_found","message":"orchestrator 不見了"}}' >&2
    exit 1
    ;;
  "tab get")
    printf '{"result":{"tab":{"label":"[1] Orchestrator","tab_id":"w3N:t1"}}}'
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalate-agent-not-found

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：升級投遞失敗（agent_not_found）時這一輪仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
notfound_seq="$(hat_last_seq_for_worker w3n-escalatecode)"
notfound_record="$REG/inbox/${notfound_seq}-w3n-escalatecode.json"
if [ "$(jq -r '.delivery' "$notfound_record")" = "orchestrator_lost" ]; then
  pass "watchdog：hat_wd_escalate 投遞失敗且 error.code=agent_not_found 時，.delivery 記 orchestrator_lost"
else
  bad "watchdog：.delivery 是 '$(jq -r '.delivery' "$notfound_record")'，不是 orchestrator_lost"
fi
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  pass "watchdog：hat_wd_escalate 遇到 agent_not_found 時確實呼叫 hat_alert_orchestrator_tab（tab rename）"
else
  bad "watchdog：agent_not_found 卻沒有呼叫 tab rename 拉警報：$(cat "$HERDR_CALL_LOG")"
fi

# ---- agent_blocked：維持既有的 .delivery=blocked，不呼叫 tab rename
#      ----
printf '{"pane_id":"w3N:p5","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-escalatecode.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent list")
    printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"idle","state_change_seq":60002,"pane_id":"w3N:p1","tab_id":"w3N:t1"},{"name":"w3n-escalatecode","workspace_id":"w3N","agent_status":"blocked","state_change_seq":60001,"pane_id":"w3N:p5","tab_id":"w3N:t5"}]}}'
    ;;
  "agent prompt")
    printf '{"error":{"code":"agent_blocked","message":"orchestrator 卡在核准框"}}' >&2
    exit 1
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalate-agent-blocked

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：升級投遞失敗（agent_blocked）時這一輪仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
blocked_seq="$(hat_last_seq_for_worker w3n-escalatecode)"
blocked_record="$REG/inbox/${blocked_seq}-w3n-escalatecode.json"
if [ "$(jq -r '.delivery' "$blocked_record")" = "blocked" ]; then
  pass "watchdog：hat_wd_escalate 投遞失敗且 error.code=agent_blocked 時，.delivery 維持 blocked"
else
  bad "watchdog：.delivery 是 '$(jq -r '.delivery' "$blocked_record")'，不是 blocked"
fi
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "watchdog：agent_blocked 不該呼叫 tab rename，卻呼叫了：$(cat "$HERDR_CALL_LOG")"
else
  pass "watchdog：hat_wd_escalate 遇到 agent_blocked 時不呼叫 tab rename"
fi

# ---- 獨立審查抓到的覆蓋度缺口：第三種分類——非 agent_not_found、非
#      agent_blocked 的其他任何錯誤碼，一樣要維持既有的 .delivery=
#      blocked、不呼叫 tab rename（走 hat_wd_escalate 的 else 分支，上
#      面兩種只涵蓋 if／elif）。未知錯誤碼字面沿用 report.sh 既有測試
#      同款的 agent_teapot（該檔「report：未知錯誤碼」小節已在用），不
#      是本檔上面「agent list 失敗」小節已經用掉的 transient_failure，
#      避免撞名混淆 ----
printf '{"pane_id":"w3N:p5","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-escalatecode.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
case "\$1 \$2" in
  "agent list")
    printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"idle","state_change_seq":60004,"pane_id":"w3N:p1","tab_id":"w3N:t1"},{"name":"w3n-escalatecode","workspace_id":"w3N","agent_status":"blocked","state_change_seq":60003,"pane_id":"w3N:p5","tab_id":"w3N:t5"}]}}'
    ;;
  "agent prompt")
    printf '{"error":{"code":"agent_teapot","message":"未知錯誤"}}' >&2
    exit 1
    ;;
  *)
    printf '{"result":{}}'
    ;;
esac
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-escalate-unknown-error-code

: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：升級投遞失敗（未知錯誤碼）時這一輪仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
teapot_seq="$(hat_last_seq_for_worker w3n-escalatecode)"
teapot_record="$REG/inbox/${teapot_seq}-w3n-escalatecode.json"
if [ "$(jq -r '.delivery' "$teapot_record")" = "blocked" ]; then
  pass "watchdog：hat_wd_escalate 投遞失敗且 error.code 是非 agent_not_found／agent_blocked 的其他碼時，.delivery 維持 blocked"
else
  bad "watchdog：.delivery 是 '$(jq -r '.delivery' "$teapot_record")'，不是 blocked"
fi
if grep -q 'tab rename' "$HERDR_CALL_LOG"; then
  bad "watchdog：未知錯誤碼不該呼叫 tab rename，卻呼叫了：$(cat "$HERDR_CALL_LOG")"
else
  pass "watchdog：hat_wd_escalate 遇到未知錯誤碼時不呼叫 tab rename"
fi

rm -f "$REG/workers/w3n-escalatecode.json"

# ===== watchdog.sh：worker 身分消失（線上故障修正新增，規格「設計項目
#      一」；緩衝機制為獨立審查修正新增）=====
# 見 watchdog.sh 檔頭「線上故障修正新增之一」一節：worker 登記的
# pane_id 上，這一輪 agent list 觀測到的名稱如果跟登記值不同（含該
# pane 整個不在清單裡），視為不符；持續不符超過
# HAT_IDENTITY_MISMATCH_GRACE_SECONDS（本檔內部常數，固定 90 秒，不可
# 覆寫）才真的用獨立的升級條件名 identity_lost 升級一次，緩衝中或已升
# 級這一輪都直接 return 0，對這個 worker 的其餘處理（自動推進、停滯偵
# 測、待補送補投）全部跳過。門檻是固定常數，測試改用直接寫入
# `.identity_mismatch_since` 時間戳的方式模擬「已經過了多久」，不用真
# 的 sleep 90 秒。

# ---- 第一輪觀察到不符：只記錄，不升級 ----
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-stranger","workspace_id":"w3N","agent_status":"idle","state_change_seq":1,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-identity-lost-renamed

: > "$HERDR_CALL_LOG"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -eq "$n_inbox_before" ]; then
  pass "watchdog：pane 佔用者換人第一輪只緩衝，不立刻升級"
else
  bad "watchdog：第一輪就升級了，緩衝沒有生效（before=$n_inbox_before after=$n_inbox_after）"
fi
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：身分不符緩衝期間仍對這個 worker 自動推進了"
else
  pass "watchdog：身分不符緩衝期間這一輪不對這個 worker 自動推進"
fi
first_mismatch_since="$(jq -r '.identity_mismatch_since // empty' "$REG/workers/w3n-backend.json")"
case "$first_mismatch_since" in
  '' | *[!0-9]*) bad "watchdog：第一輪應該記錄 .identity_mismatch_since（epoch 秒），卻是 '$first_mismatch_since'" ;;
  *) pass "watchdog：第一輪觀察到不符時記錄 .identity_mismatch_since" ;;
esac
if [ "$(jq -r '.escalation_active // empty' "$REG/workers/w3n-backend.json")" = "" ]; then
  pass "watchdog：緩衝中的第一輪不寫 identity_lost 升級閂鎖"
else
  bad "watchdog：緩衝中的第一輪不該有升級閂鎖，卻是 '$(jq -r '.escalation_active' "$REG/workers/w3n-backend.json")'"
fi

# ---- 第二輪仍然不符，但還沒超過緩衝門檻：仍然不升級（用直接改時間戳
#      模擬「還沒過多久」，不用真的等）----
now_epoch="$(date +%s)"
jq --argjson v "$((now_epoch - 10))" '.identity_mismatch_since = $v' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
n_inbox_before_stillbuffer=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_stillbuffer=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_stillbuffer" -eq "$n_inbox_before_stillbuffer" ]; then
  pass "watchdog：不符只持續 10 秒（遠低於 90 秒門檻）時仍不升級"
else
  bad "watchdog：緩衝門檻還沒到就升級了（before=$n_inbox_before_stillbuffer after=$n_inbox_after_stillbuffer）"
fi
if [ "$(jq -r '.identity_mismatch_since' "$REG/workers/w3n-backend.json")" = "$((now_epoch - 10))" ]; then
  pass "watchdog：緩衝期間 .identity_mismatch_since 保持第一次觀察到的時間，不會被每一輪重新蓋成現在"
else
  bad "watchdog：.identity_mismatch_since 被改寫成 '$(jq -r '.identity_mismatch_since' "$REG/workers/w3n-backend.json")'，緩衝的起點跟著漂移了"
fi

# ---- 第三輪：不符已經持續超過緩衝門檻（91 秒 > 90 秒），真的升級一次
#      ----
now_epoch="$(date +%s)"
jq --argjson v "$((now_epoch - 91))" '.identity_mismatch_since = $v' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
n_inbox_before_escalate=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_escalate=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_escalate" -gt "$n_inbox_before_escalate" ]; then
  pass "watchdog：不符持續超過緩衝門檻後真的升級一次（identity_lost）"
else
  bad "watchdog：超過緩衝門檻卻沒有升級（before=$n_inbox_before_escalate after=$n_inbox_after_escalate）"
fi

identity_seq="$(hat_last_seq_for_worker w3n-backend)"
identity_record="$REG/inbox/${identity_seq}-w3n-backend.json"
if [ "$(jq -r '.token' "$identity_record")" = "fyi" ]; then
  pass "watchdog：身分消失升級記錄的 token 是 fyi"
else
  bad "watchdog：身分消失升級記錄的 token 是 '$(jq -r '.token' "$identity_record")'"
fi
identity_summary="$(jq -r '.summary' "$identity_record")"
case "$identity_summary" in
  *w3n-backend*briefings*w3n-backend.md*) pass "watchdog：身分消失升級訊息含 worker 名字、briefings 字樣，且檔名帶 .md 副檔名" ;;
  *) bad "watchdog：升級訊息不如預期：$identity_summary" ;;
esac
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：身分消失時仍對這個 worker 自動推進了"
else
  pass "watchdog：身分消失時這一輪不對這個 worker 自動推進"
fi
if [ "$(jq -r '.escalation_active' "$REG/workers/w3n-backend.json")" = "identity_lost" ]; then
  pass "watchdog：身分消失升級走的是 identity_lost 這個獨立條件"
else
  bad "watchdog：升級閂鎖記成 '$(jq -r '.escalation_active' "$REG/workers/w3n-backend.json")'，不是 identity_lost"
fi

# ---- 同一個身分消失狀態連續兩輪：第二輪在重提間隔內不重複升級（緩衝
#      門檻已經跨過之後，沿用既有的 escalation_active 去重機制，比照
#      上面「升級去重」小節同型驗證手法）----
n_inbox_before_dedup=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_dedup=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_dedup" -eq "$n_inbox_before_dedup" ]; then
  pass "watchdog：身分消失去重——重提間隔內連續第二輪不重複升級"
else
  bad "watchdog：重提間隔內又多發了一次身分消失升級（before=$n_inbox_before_dedup after=$n_inbox_after_dedup）"
fi

# ---- pane 上的名稱恢復正常：下一輪不再走這條分支，升級閂鎖與緩衝時間
#      戳都被清空，不留殘影（比照「條件不再成立時清空閂鎖」小節同型驗
#      證手法）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":2,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-identity-recovered

n_inbox_before_recover=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_recover=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_recover" -eq "$n_inbox_before_recover" ]; then
  pass "watchdog：pane 名稱恢復正常後，不再走身分消失分支（沒有多發任何升級）"
else
  bad "watchdog：名稱明明恢復了，卻還是多發了一次升級（before=$n_inbox_before_recover after=$n_inbox_after_recover）"
fi
if [ "$(jq -r '.escalation_active // empty' "$REG/workers/w3n-backend.json")" = "" ]; then
  pass "watchdog：pane 名稱恢復正常後，身分消失的升級閂鎖被清空"
else
  bad "watchdog：升級閂鎖沒有清空，殘留 '$(jq -r '.escalation_active' "$REG/workers/w3n-backend.json")'"
fi
if [ "$(jq -r '.identity_mismatch_since // empty' "$REG/workers/w3n-backend.json")" = "" ]; then
  pass "watchdog：pane 名稱恢復正常後，.identity_mismatch_since 緩衝時間戳也被清掉，不留殘影"
else
  bad "watchdog：.identity_mismatch_since 沒有清掉，殘留 '$(jq -r '.identity_mismatch_since' "$REG/workers/w3n-backend.json")'"
fi

# ---- 恢復之後再次不符：必須重新從第一輪緩衝開始，不會因為殘影而立刻
#      升級（驗證清空是真的，不是表面看起來清了）----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-stranger","workspace_id":"w3N","agent_status":"idle","state_change_seq":3,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-identity-lost-again

n_inbox_before_again=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_again=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_again" -eq "$n_inbox_before_again" ]; then
  pass "watchdog：恢復後再次不符，重新從第一輪緩衝開始，不會殘影誤觸發立刻升級"
else
  bad "watchdog：恢復後再次不符第一輪就升級了，緩衝清空是假的（before=$n_inbox_before_again after=$n_inbox_after_again）"
fi
if [ "$(jq -r '.identity_mismatch_since // empty' "$REG/workers/w3n-backend.json")" = "" ]; then
  bad "watchdog：恢復後再次不符，應該重新記錄 .identity_mismatch_since，卻是空的"
else
  pass "watchdog：恢復後再次不符，重新記錄了新的 .identity_mismatch_since"
fi
# 這節其餘測試預期 w3n-backend 的身分是對得上的乾淨狀態，清掉這裡刻意
# 留下的不符狀態，不讓它影響後續章節。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"

# ---- 獨立審查抓到的覆蓋度缺口：above 每一輪都是「pane 還在、名稱換
#      人」（agent list 回應帶著別的名稱 w3n-stranger），從沒測過「pane
#      整個不在清單裡」這個子情境——檔頭「worker 身分消失」一節明講兩者
#      都要視為不符，這裡用一個不含 w3N:p2 的 agent list 回應（改用不
#      相干的 pane w3N:p9）單獨補一次第一輪緩衝的驗證，預期行為與「pane
#      還在但改名」完全一致：只記錄 .identity_mismatch_since，不升級
#      ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-otherguy","workspace_id":"w3N","agent_status":"idle","state_change_seq":4,"pane_id":"w3N:p9","tab_id":"w3N:t9"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-identity-lost-pane-absent

: > "$HERDR_CALL_LOG"
n_inbox_before_absent=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after_absent=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after_absent" -eq "$n_inbox_before_absent" ]; then
  pass "watchdog：pane 整個不在 agent list 清單裡時，第一輪只緩衝，不立刻升級"
else
  bad "watchdog：pane 整個不在清單裡卻第一輪就升級了（before=$n_inbox_before_absent after=$n_inbox_after_absent）"
fi
if [ "$(jq -r '.identity_mismatch_since // empty' "$REG/workers/w3n-backend.json")" = "" ]; then
  bad "watchdog：pane 整個不在清單裡時，應該記錄 .identity_mismatch_since，卻是空的"
else
  pass "watchdog：pane 整個不在清單裡時，第一輪同樣記錄了 .identity_mismatch_since，與「pane 還在但改名」情境一致"
fi

# 收尾：讓 w3n-backend 回到下一節（agent list 失敗）預期的乾淨狀態。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"

# ===== watchdog.sh：agent list 失敗只跳過該輪，不把長駐迴圈帶走（線上
#      故障修正新增，規格「設計項目五」）=====
# 見 watchdog.sh 檔頭「線上故障修正新增之三」一節：`hat_herdr agent
# list` 失敗時原本是裸賦值，`set -euo pipefail` 會讓 errexit 直接把整
# 個長駐輪詢行程帶走；改法是只跳過該輪、在 watchdog.log 留一行 skip，
# `return 0`。用一個依呼叫次數變化行為的樁：第一次呼叫 agent list 失
# 敗，第二次成功，驗證兩輪都以 0 結束、失敗那輪留下 skip 記錄、成功那
# 輪確實執行了正常動作。
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"running","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 3000
rm -f "$T/watchdog-agent-list-counter"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  n=0
  if [ -f "$T/watchdog-agent-list-counter" ]; then
    n="\$(cat "$T/watchdog-agent-list-counter")"
  fi
  n=\$((n + 1))
  printf '%s' "\$n" > "$T/watchdog-agent-list-counter"
  if [ "\$n" -eq 1 ]; then
    printf '{"error":{"code":"transient_failure","message":"暫時性失敗"}}' >&2
    exit 1
  fi
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":3000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-agent-list-transient-failure

: > "$HERDR_CALL_LOG"
: > "$REG/watchdog.log"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：agent list 第一次失敗時，這一輪仍以 0 結束（不被 errexit 帶走）"
else
  bad "watchdog：得到 rc=$rc"
fi
if grep -q 'skip reason=agent_list_failed' "$REG/watchdog.log"; then
  pass "watchdog：agent list 失敗時在 watchdog.log 留下 skip 記錄"
else
  bad "watchdog：watchdog.log 沒有 skip 記錄：$(cat "$REG/watchdog.log")"
fi

rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：agent list 第二次成功時仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  pass "watchdog：agent list 恢復成功後，第二輪確實執行了正常動作（自動推進）"
else
  bad "watchdog：第二輪沒有看到預期的自動推進：$(cat "$HERDR_CALL_LOG")"
fi

# ===== watchdog.sh：.stage 守衛（線上故障修正）=====
# 見 watchdog.sh 檔頭「.stage 守衛」一節：delivered／closing／closed
# 三個關卡時 worker 依契約靜止是正常狀態，第 1（自動推進）、第 3（停
# 滯偵測）兩項都整段跳過；.stage 缺席視同 running；第 2 項的 blocked
# 升級與豁免到期升級不受影響，任何 stage 下都照常發出。

# ---- stage=delivered：不自動推進 ----
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","stage":"delivered","auto_push_count":0}' \
  > "$REG/workers/w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":40000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-stage-guard-delivered

: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：.stage=delivered 時仍被自動推進（worker 依契約靜止的正常狀態被誤判成卡住）"
else
  pass "watchdog：.stage=delivered 時不自動推進"
fi
if [ "$(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")" = "0" ]; then
  pass "watchdog：.stage=delivered 時自動推進計數沒有被動"
else
  bad "watchdog：計數變成 $(jq -r '.auto_push_count' "$REG/workers/w3n-backend.json")"
fi

# ---- stage=delivered：即使 state_change_seq 長時間不動也不判停滯 ----
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_STALL_SECONDS=2 AGENT_TEAM_POLL_SECONDS=1 AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
sleep 3
AGENT_TEAM_STALL_SECONDS=2 AGENT_TEAM_POLL_SECONDS=1 AGENT_TEAM_AUTO_PUSH_IDLE_SECONDS=1 AGENT_TEAM_AUTO_PUSH_MAX_INTERVAL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -eq "$n_inbox_before" ]; then
  pass "watchdog：.stage=delivered 時即使超過停滯門檻也不升級"
else
  bad "watchdog：.stage=delivered 卻仍判定停滯並升級了（before=$n_inbox_before after=$n_inbox_after）"
fi

# ---- stage=closed：同樣不自動推進，不是只對 delivered 特殊處理 ----
jq '.stage="closed" | .auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  bad "watchdog：.stage=closed 時仍被自動推進"
else
  pass "watchdog：.stage=closed 時不自動推進"
fi

# ---- .stage 欄位缺席：視同 running，照常自動推進 ----
jq 'del(.stage) | .auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 40000
: > "$HERDR_CALL_LOG"
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
if grep -Fq "agent prompt w3n-backend $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  pass "watchdog：.stage 欄位缺席時視同 running，照常自動推進"
else
  bad "watchdog：.stage 缺席卻沒有自動推進（launch-worker.sh 啟動時本來就不寫這個欄位，缺席不該被當成已交付）"
fi

# ---- stage=delivered 疊加 blocked：blocked 升級不受 .stage 守衛影響
#      ----
jq '.stage="delivered" | .auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":40010,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-stage-guard-blocked

n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：.stage=delivered 時 blocked 升級不受守衛影響，照常發出"
else
  bad "watchdog：.stage=delivered 讓 blocked 升級也被擋住了（before=$n_inbox_before after=$n_inbox_after）"
fi

# ---- stage=delivered 疊加豁免到期：豁免到期升級不受 .stage 守衛影響
#      ----
jq '.stage="delivered" | .auto_push_count=0' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":40020,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-stage-guard-needyou-expired

printf '{"token":"need-you","worker":"w3n-backend","processed_at":null,"created_at":"2020-01-01T00:00:00Z"}' > "$REG/inbox/91-w3n-backend.json"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_NEEDYOU_LIMIT_SECONDS=10 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：.stage=delivered 時豁免到期升級不受守衛影響，照常發出"
else
  bad "watchdog：.stage=delivered 讓豁免到期升級也被擋住了（before=$n_inbox_before after=$n_inbox_after）"
fi
rm -f "$REG/inbox/91-w3n-backend.json"

# ---- stage=delivered 疊加達上限：達上限升級也受 .stage 守衛影響（線
#      上故障修正：這正是線上實際發生的形狀，故障 registry 裡的
#      w4a-developer-1097-be 當時 .stage=delivered、.auto_push_
#      count=10，「自動推進已達上限 10 次仍是 idle，改為升級」（當時的歷
#      史訊息，當時預設上限是 10，現在是 4）這句話
#      卻仍在 inbox 裡重複了 56 次、是全部訊息裡重複最多的一句——
#      worker 已經不會被推進時，「已達上限」這句話語意失效，指向一件
#      不再發生的事）----
jq '.stage="delivered" | .auto_push_count=10' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
# stamp 對齊樁（40030），避免 stamp 變動被當成自行恢復活動而把計數 10 歸零。
wd_seed_dwell w3n-backend 40030
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":40030,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-stage-guard-auto-push-limit

n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -eq "$n_inbox_before" ]; then
  pass "watchdog：.stage=delivered 時即使計數已達上限也不發出達上限升級"
else
  bad "watchdog：.stage=delivered 卻仍發出達上限升級（before=$n_inbox_before after=$n_inbox_after）"
fi

# ---- 回到 running：閂鎖已經在 delivered 那一輪被清掉，同一個條件
#      （計數仍在上限之上）能立刻重新發出，不被重提間隔壓抑 ----
jq '.stage="running"' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"
n_inbox_before=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
AGENT_TEAM_ESCALATION_REPEAT_SECONDS=100 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
n_inbox_after=$(find "$REG/inbox" -maxdepth 1 -type f -name '*.json' ! -name '*.lock' | wc -l)
if [ "$n_inbox_after" -gt "$n_inbox_before" ]; then
  pass "watchdog：回到 running 後，閂鎖已清空，達上限升級能立刻重新發出"
else
  bad "watchdog：回到 running 後仍未重新發出達上限升級（before=$n_inbox_before after=$n_inbox_after）"
fi

# ---- 本任務自行補上：workspace 守衛真的接上——worker 記錄的座標指向
#      別的 workspace 時，那一筆被跳過，但不會讓整個看門狗行程中止、
#      連本 team 其餘正常的 worker 都不再被照看（見腳本檔頭同名一
#      節）。用一個此時應該會被自動推進的 w3n-backend 佐證：即使
#      registry 裡混著一筆壞記錄，w3n-backend 仍然照常被處理到 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"idle","state_change_seq":12000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-workspace-guard

printf '{"pane_id":"otherws:p9","held":false}' > "$REG/workers/w3n-otherws-watchdog.json"
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","auto_push_count":0}' > "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 12000
: > "$HERDR_CALL_LOG"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：workspace 守衛只跳過那一筆，整個行程仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
if grep -q 'agent prompt w3n-backend' "$HERDR_CALL_LOG"; then
  pass "watchdog：一筆壞記錄不會讓其餘正常 worker（w3n-backend）也不被處理"
else
  bad "watchdog：w3n-backend 沒有被處理到，可能被前面那筆壞記錄連累中止了"
fi
rm -f "$REG/workers/w3n-otherws-watchdog.json"

# ---- 最終審查修正：座標缺席（.pane_id 整個沒寫）時也要跳過，不能被
#      「座標非空且守衛不通過才跳過」這個短路條件當成通過——缺座標比
#      座標對不上更可疑，不該比座標對不上更容易放行。本腳本是長駐行
#      程，記一行日誌到 watchdog.log（唯讀的 team-status.sh 才印到
#      stderr，見那裡同名一節） ----
printf '{"held":false}' > "$REG/workers/w3n-nopane-watchdog.json"
printf '{"pane_id":"w3N:p2","held":false,"role":"backend","auto_push_count":0}' > "$REG/workers/w3n-backend.json"
wd_seed_dwell w3n-backend 12000
: > "$HERDR_CALL_LOG"
: > "$REG/watchdog.log"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then
  pass "watchdog：座標缺席時整個行程仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc"
fi
if grep -q 'agent prompt w3n-backend' "$HERDR_CALL_LOG"; then
  pass "watchdog：座標缺席的一筆不會讓其餘正常 worker（w3n-backend）也不被處理"
else
  bad "watchdog：w3n-backend 沒有被處理到，可能被前面那筆壞記錄連累中止了"
fi
if grep -q 'missing_pane_id' "$REG/watchdog.log"; then
  pass "watchdog：座標缺席時記了一行日誌到 watchdog.log"
else
  bad "watchdog：座標缺席時沒有留下任何日誌：$(cat "$REG/watchdog.log")"
fi
rm -f "$REG/workers/w3n-nopane-watchdog.json"

# ---- 本次修正（Critical 回歸）：worker 記錄在「已進入 hat_wd_process_
#      worker、下一個 hat_json_set 還沒取得鎖」這個空檔被移除（
#      shutdown-worker.sh 關閉序列競態），不得把整個看門狗行程帶走 ----
# 舊版沒有任何保護：hat_json_set 撞上目標檔已不存在會 hat_die 5，那是
# 真正的 exit，會一路穿出 hat_wd_run_once 把長駐的 while 迴圈整個帶
# 走，自動推進／停滯偵測／投遞重試三項一起靜默停止（見 watchdog.sh 檔
# 頭「單一 worker 的致命失敗不得帶走整個行程」一節）。
#
# 時序怎麼造出來：樁在收到第一則自動推進（agent prompt <worker> 加上推進訊息）
# 時就地把那個 worker 的記錄與鎖檔刪掉——呼叫端正是
# hat_wd_process_worker 送出推進之後、緊接著寫 .auto_push_count 之前的
# 那一行，所以這是真的時序，不是等價替身。誰先被處理由 find 的目錄順
# 序決定，樁刻意不假設，改成「第一個收到推進的就是受害者」，下一個必
# 然是倖存者；因此「行程沒被帶走」與「迴圈確實走到下一筆」兩件事跟目
# 錄順序無關，mutation 的紅綠不會因為順序而擺盪。
#
# 兩個 worker 用本節專屬的新名字（w3n-racea／w3n-raceb），不沿用
# w3n-backend：沿用的話會拖進前面章節在 inbox 留下的 need-you 記錄，
# 豁免一旦命中就沒有自動推進可送，時序根本造不出來，斷言會變成在驗證
# 空情境。
rm -f "$T/wd-race-victim"
printf '{"pane_id":"w3N:p6","held":false,"role":"race-a","auto_push_count":0}' > "$REG/workers/w3n-racea.json"
printf '{"pane_id":"w3N:p7","held":false,"role":"race-b","auto_push_count":0}' > "$REG/workers/w3n-raceb.json"
wd_seed_dwell w3n-racea 21000
wd_seed_dwell w3n-raceb 21001
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-racea","workspace_id":"w3N","agent_status":"idle","state_change_seq":21000,"pane_id":"w3N:p6","tab_id":"w3N:t6"},{"name":"w3n-raceb","workspace_id":"w3N","agent_status":"idle","state_change_seq":21001,"pane_id":"w3N:p7","tab_id":"w3N:t7"}]}}'
  exit 0
fi
if [ "\$1 \$2" = "agent prompt" ] && [ "\$4" = "$HAT_AUTO_PUSH_TEXT" ] && [ ! -f "$T/wd-race-victim" ]; then
  printf '%s' "\$3" > "$T/wd-race-victim"
  rm -f "$REG/workers/\$3.json" "$REG/workers/\$3.json.lock"
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-shutdown-race

: > "$HERDR_CALL_LOG"
: > "$REG/watchdog.log"
rc=0; bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>"$T/wd-race-stderr" || rc=$?
wd_race_victim=""
if [ -f "$T/wd-race-victim" ]; then wd_race_victim="$(cat "$T/wd-race-victim")"; fi
if [ "$wd_race_victim" = "w3n-racea" ]; then
  wd_race_survivor="w3n-raceb"
else
  wd_race_survivor="w3n-racea"
fi

# 先確認樁真的觸發了：這一條有無保護都會通過，它不是回歸斷言，而是底
# 下四條的前提——樁沒觸發的話那四條會變成在驗證一個沒有競態的空情境。
case "$wd_race_victim" in
  w3n-racea | w3n-raceb)
    pass "watchdog：樁真的在自動推進的當下移除了那一筆 worker 記錄（受害者=$wd_race_victim）" ;;
  *)
    bad "watchdog：樁沒有觸發，競態時序沒有造出來（受害者='$wd_race_victim'），底下四條斷言不成立" ;;
esac

if [ "$rc" -eq 0 ]; then
  pass "watchdog：worker 記錄在處理途中消失，整個行程仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc——記錄消失把整個看門狗行程帶走了（長駐模式下自動推進／停滯偵測／投遞重試會一起靜默停止）"
fi

if grep -q "skip worker=$wd_race_victim reason=process_failed rc=5 " "$REG/watchdog.log"; then
  pass "watchdog：被跳過的那一筆在 watchdog.log 留下 skip 行（含 worker 名與結束碼）"
else
  bad "watchdog：watchdog.log 沒有 $wd_race_victim 的 skip 行，被跳過的一筆追不出來：$(cat "$REG/watchdog.log")"
fi

if grep -Fq "agent prompt $wd_race_survivor $HAT_AUTO_PUSH_TEXT" "$HERDR_CALL_LOG"; then
  pass "watchdog：壞掉的那一筆之後，迴圈繼續處理下一個 worker（$wd_race_survivor 仍收到自動推進）"
else
  bad "watchdog：$wd_race_survivor 沒有被處理到，被前一筆連累中止了：$(cat "$HERDR_CALL_LOG")"
fi

wd_race_survivor_count="$(jq -r '.auto_push_count' "$REG/workers/$wd_race_survivor.json" 2>/dev/null)" \
  || wd_race_survivor_count="(記錄不存在)"
if [ "$wd_race_survivor_count" = "1" ]; then
  pass "watchdog：下一個 worker 是完整處理完的，推進送出之後的 hat_json_set 也跑到了"
else
  bad "watchdog：$wd_race_survivor 的自動推進計數是 '$wd_race_survivor_count'，預期 1"
fi

if grep -q 'hat_json_set' "$T/wd-race-stderr"; then
  pass "watchdog：子殼不攔截 stderr，hat_die 的原始訊息照樣印得出來（日誌行之外的另一半診斷）"
else
  bad "watchdog：hat_die 的原始訊息被吞掉了，只剩日誌行：$(cat "$T/wd-race-stderr")"
fi

rm -f "$REG/workers/w3n-racea.json" "$REG/workers/w3n-raceb.json" \
  "$REG/workers/w3n-racea.json.lock" "$REG/workers/w3n-raceb.json.lock"

# 收尾：把 w3n-backend 留在一個乾淨、會被下一節（flock 逾時擴大範圍）
# 沿用的狀態。
jq '.auto_push_count=0 | .held=false | .pending_resend=[]' "$REG/workers/w3n-backend.json" > "$T/t" && mv "$T/t" "$REG/workers/w3n-backend.json"

# ===== flock 逾時擴大到全部五處（獨立審查 Critical）=====
# 圈定逾時範圍時只搜了 lib/common.sh 一個檔案，但「檔案鎖是無界等待」
# 是跨檔案的事實：skill 目錄裡實際還有五處裸的 flock -x，watchdog.sh
# 的 hat_watchdog_allocate_seq、report.sh 的 hat_allocate_seq、
# grant-peer.sh 的 hat_grant_add 與 hat_grant_remove、shutdown-
# worker.sh 的主鎖，全部已經比照 lib/common.sh 補上逾時。這裡逐一驗證
# 每一處真的生效：持鎖者握著同一把鎖，逾時上限調短，斷言不會無界等
# 下去、且以該腳本既有的失敗語意收尾，不是猜測補丁存在。

# ---- watchdog.sh：hat_watchdog_allocate_seq（team.json.lock）——它是
#      hat_wd_escalate 配號的唯一入口，五個升級呼叫點全部經過它；掛住
#      的後果比乾淨失敗更糟，`( ... ) || rc=$?` 子殼保護接不到子殼根
#      本不返回的情況，整個長駐迴圈會凍結在這一個 worker 上 ----
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-backend","workspace_id":"w3N","agent_status":"blocked","state_change_seq":60000,"pane_id":"w3N:p2","tab_id":"w3N:t2"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-teamjson-lock-timeout

# 持鎖時間刻意抓得比逾時上限寬裕很多（8 秒 vs. 1 秒逾時），理由同上方
# 「升級閂鎖只在真正落地後才記錄」小節同名說明：watchdog.sh 這一輪要
# 先走過好幾步才會真的碰到這個鎖，餘裕不夠時持鎖者會提早放手。
( exec 9>"$REG/team.json.lock"; flock -x 9; sleep 8 ) &
lock_holder_pid=$!
sleep 0.3
: > "$REG/watchdog.log"
lock_start="$(date +%s)"
AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$lock_elapsed" -lt 5 ]; then
  pass "watchdog.sh：hat_watchdog_allocate_seq 等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "watchdog.sh：等了 ${lock_elapsed}s，hat_watchdog_allocate_seq 看起來仍是無界等待"
fi
if grep -q "skip worker=w3n-backend reason=process_failed rc=5 " "$REG/watchdog.log"; then
  pass "watchdog.sh：team.json 鎖逾時時，該 worker 被跳過並留下 rc=5 的 skip 記錄，不是靜默掛住"
else
  bad "watchdog.sh：watchdog.log 沒有預期的 skip 行：$(cat "$REG/watchdog.log")"
fi

# ---- watchdog.sh：hat_wd_retry_blocked_inbox（<inbox 記錄>.lock）——
#      這個呼叫排在逐筆 worker 保護之外，鎖逾時給了它一條容易撞上的新
#      路徑（Critical）；同時驗證逐筆 inbox 記錄的保護粒度：一筆卡鎖
#      不會連累同一輪其餘待重投的記錄 ----
hat_json_set "$REG/team.json" '.orchestrator_name' '"w3n-orchestrator"'
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[{"name":"w3n-orchestrator","workspace_id":"w3N","agent_status":"idle","state_change_seq":1,"pane_id":"w3N:p1","tab_id":"w3N:t1"}]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-retry-blocked-inbox-lock-timeout

printf '{"token":"fyi","worker":"w3n-lockvictim","summary":"卡鎖那筆","delivery":"blocked","processed_at":null}' > "$REG/inbox/50-w3n-lockvictim.json"
printf '{"token":"fyi","worker":"w3n-locksurvivor","summary":"沒卡鎖那筆","delivery":"blocked","processed_at":null}' > "$REG/inbox/51-w3n-locksurvivor.json"
: > "$HERDR_CALL_LOG"
: > "$REG/watchdog.log"

# 持鎖時間刻意抓得比逾時上限寬裕很多，理由同前面幾處鎖逾時測試。
( exec 9>"$REG/inbox/50-w3n-lockvictim.json.lock"; flock -x 9; sleep 8 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0
AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"

if [ "$lock_elapsed" -lt 5 ]; then
  pass "watchdog：hat_wd_retry_blocked_inbox 等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "watchdog：等了 ${lock_elapsed}s，hat_wd_retry_blocked_inbox 看起來仍是無界等待"
fi
if [ "$rc" -eq 0 ]; then
  pass "watchdog：inbox 補投鎖逾時不會把整個看門狗行程帶走，仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc——inbox 補投鎖逾時把整個看門狗行程帶走了（長駐模式下自動推進／停滯偵測／投遞重試會一起靜默停止）"
fi
if grep -q "skip inbox=50-w3n-lockvictim.json reason=retry_blocked_failed rc=5 " "$REG/watchdog.log"; then
  pass "watchdog：卡鎖的那筆 blocked 記錄在 watchdog.log 留下 skip 行（含檔名與結束碼）"
else
  bad "watchdog：watchdog.log 沒有預期的 skip 行：$(cat "$REG/watchdog.log")"
fi
if [ "$(jq -r '.delivery' "$REG/inbox/50-w3n-lockvictim.json" 2>/dev/null)" = "blocked" ]; then
  pass "watchdog：鎖逾時、沒拿到鎖時卡鎖那筆不會被寫壞，.delivery 原樣還是 blocked"
else
  bad "watchdog：卡鎖那筆的 .delivery 變成 $(jq -r '.delivery' "$REG/inbox/50-w3n-lockvictim.json" 2>/dev/null)，記錄被寫壞了"
fi
if [ "$(jq -r '.delivery' "$REG/inbox/51-w3n-locksurvivor.json" 2>/dev/null)" = "delivered" ]; then
  pass "watchdog：一筆卡鎖的 blocked 記錄不會讓同一輪其餘待重投的記錄也被跳過（w3n-locksurvivor 仍補投成功）"
else
  bad "watchdog：w3n-locksurvivor 沒有補投成功，被前一筆連累中止了：$(jq -r '.delivery' "$REG/inbox/51-w3n-locksurvivor.json" 2>/dev/null)"
fi

rm -f "$REG/inbox/50-w3n-lockvictim.json" "$REG/inbox/50-w3n-lockvictim.json.lock" \
  "$REG/inbox/51-w3n-locksurvivor.json"

# ---- watchdog.sh：hat_wd_retry_blocked_inbox 內部兩處 .orchestrator_
#      alert_active 寫入（team.json.lock）——這兩處落在函式主殼層，不
#      在上面逐筆 inbox 記錄的子殼保護範圍內，鎖逾時原本會以 hat_die 5
#      直接終止整支 watchdog.sh，比一次乾淨的失敗更糟（獨立審查
#      Critical）；驗證呼叫端已經把整次呼叫包進子殼接住結束碼 ----
hat_json_set "$REG/team.json" '.orchestrator_alert_active' 'false'
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$HERDR_CALL_LOG"
if [ "\$1 \$2" = "agent list" ]; then
  printf '{"result":{"agents":[]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-retry-blocked-inbox-teamjson-lock-timeout

# 持鎖時間刻意抓得比逾時上限寬裕很多，理由同前面幾處鎖逾時測試。
( exec 9>"$REG/team.json.lock"; flock -x 9; sleep 8 ) &
lock_holder_pid=$!
sleep 0.3
: > "$REG/watchdog.log"
lock_start="$(date +%s)"
rc=0
AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"

if [ "$lock_elapsed" -lt 5 ]; then
  pass "watchdog：hat_wd_retry_blocked_inbox 內 .orchestrator_alert_active 寫入等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "watchdog：等了 ${lock_elapsed}s，.orchestrator_alert_active 寫入看起來仍是無界等待"
fi
if [ "$rc" -eq 0 ]; then
  pass "watchdog：.orchestrator_alert_active 鎖逾時不會把整個看門狗行程帶走，仍以 0 結束"
else
  bad "watchdog：得到 rc=$rc——.orchestrator_alert_active 鎖逾時把整個看門狗行程帶走了（長駐模式下自動推進／停滯偵測／投遞重試會一起靜默停止）"
fi
if grep -q "skip reason=retry_blocked_inbox_failed rc=5 " "$REG/watchdog.log"; then
  pass "watchdog：.orchestrator_alert_active 寫入鎖逾時時，watchdog.log 留下可辨識的 skip 行"
else
  bad "watchdog：watchdog.log 沒有預期的 skip 行：$(cat "$REG/watchdog.log")"
fi
if [ "$(jq -r '.orchestrator_alert_active' "$REG/team.json")" = "false" ]; then
  pass "watchdog：鎖逾時、沒拿到鎖時 .orchestrator_alert_active 不會被寫壞，原樣還是 false"
else
  bad "watchdog：.orchestrator_alert_active 變成 $(jq -r '.orchestrator_alert_active' "$REG/team.json")，狀態被寫壞了"
fi

# ---- report.sh：hat_allocate_seq（team.json.lock）——worker 上行取號
#      的唯一入口，掛住的後果是那個 worker 從此完全不再回報，而且是靜
#      默的 ----
( exec 9>"$REG/team.json.lock"; flock -x 9; sleep 5 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/report.sh" --token fyi --summary '測試鎖逾時' ) 2>&1 )" || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$lock_elapsed" -lt 4 ]; then
  pass "report.sh：hat_allocate_seq 等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "report.sh：等了 ${lock_elapsed}s，hat_allocate_seq 看起來仍是無界等待"
fi
if [ "$rc" -eq 5 ]; then
  pass "report.sh：team.json 鎖逾時時以 5 結束，訊息：$out"
else
  bad "report.sh：得到 rc=$rc（預期 5），輸出：$out"
fi

# ---- grant-peer.sh：hat_grant_add／hat_grant_remove（<from>.json.lock）
#      ----
printf '{"pane_id":"w3N:p8","held":false}' > "$REG/workers/w3n-grantfrom.json"
printf '{"pane_id":"w3N:p9","held":false}' > "$REG/workers/w3n-grantto.json"

( exec 9>"$REG/workers/w3n-grantfrom.json.lock"; flock -x 9; sleep 5 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/grant-peer.sh" --from w3n-grantfrom --to w3n-grantto ) 2>&1 )" || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$lock_elapsed" -lt 4 ]; then
  pass "grant-peer.sh：hat_grant_add 等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "grant-peer.sh：等了 ${lock_elapsed}s，hat_grant_add 看起來仍是無界等待"
fi
if [ "$rc" -eq 5 ]; then
  pass "grant-peer.sh：hat_grant_add 鎖逾時時以 5 結束，訊息：$out"
else
  bad "grant-peer.sh：得到 rc=$rc（預期 5），輸出：$out"
fi

( exec 9>"$REG/workers/w3n-grantfrom.json.lock"; flock -x 9; sleep 5 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/grant-peer.sh" --from w3n-grantfrom --to w3n-grantto --revoke ) 2>&1 )" || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$lock_elapsed" -lt 4 ]; then
  pass "grant-peer.sh：hat_grant_remove 等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "grant-peer.sh：等了 ${lock_elapsed}s，hat_grant_remove 看起來仍是無界等待"
fi
if [ "$rc" -eq 5 ]; then
  pass "grant-peer.sh：hat_grant_remove 鎖逾時時以 5 結束，訊息：$out"
else
  bad "grant-peer.sh：得到 rc=$rc（預期 5），輸出：$out"
fi
rm -f "$REG/workers/w3n-grantfrom.json" "$REG/workers/w3n-grantto.json" \
  "$REG/workers/w3n-grantfrom.json.lock" "$REG/workers/w3n-grantto.json.lock"

# ---- shutdown-worker.sh：主鎖（<to>.json.lock），從讀取記錄開始一路
#      持有到最後移除記錄為止 ----
printf '{"pane_id":"w3N:pL2","held":false,"tab_id":"w3N:tL2"}' > "$REG/workers/w3n-shutdownlock.json"

( exec 9>"$REG/workers/w3n-shutdownlock.json.lock"; flock -x 9; sleep 5 ) &
lock_holder_pid=$!
sleep 0.3
lock_start="$(date +%s)"
rc=0; out="$( ( AGENT_TEAM_LOCK_TIMEOUT_SECONDS=1 bash "$SCRIPTS/shutdown-worker.sh" --to w3n-shutdownlock --reason "done" --evidence '測試鎖逾時' ) 2>&1 )" || rc=$?
lock_elapsed=$(( $(date +%s) - lock_start ))
wait "$lock_holder_pid"
if [ "$lock_elapsed" -lt 4 ]; then
  pass "shutdown-worker.sh：主鎖等鎖有上限，沒有等到持鎖者釋放才罷休（耗時 ${lock_elapsed}s）"
else
  bad "shutdown-worker.sh：等了 ${lock_elapsed}s，主鎖看起來仍是無界等待"
fi
if [ "$rc" -eq 5 ]; then
  pass "shutdown-worker.sh：主鎖逾時時以 5 結束，訊息：$out"
else
  bad "shutdown-worker.sh：得到 rc=$rc（預期 5），輸出：$out"
fi
if [ -e "$REG/workers/w3n-shutdownlock.json" ]; then
  pass "shutdown-worker.sh：鎖逾時、沒拿到鎖時不會把記錄寫壞或移除，原始記錄還在"
else
  bad "shutdown-worker.sh：鎖逾時之後記錄卻不見了"
fi
rm -f "$REG/workers/w3n-shutdownlock.json" "$REG/workers/w3n-shutdownlock.json.lock"

# ---- 收尾：確認整個 skill 目錄已經收斂——不該再有任何不帶逾時的
#      flock -x 呼叫（搜尋而不是回想改過哪幾個檔案）----
# 錨定在行首（只允許前面有空白）：真正呼叫 flock 的程式碼行一定以
# flock 開頭；散落在檔頭說明裡、引號包住當成技巧名稱提的
# `flock -x "$fd"` 不會以 flock 開頭，不會被這個樣式誤判。
bare_flock_hits="$(grep -rn '^[[:space:]]*flock -x "' "$SCRIPTS" 2>/dev/null || true)"
if [ -z "$bare_flock_hits" ]; then
  pass "flock 逾時：搜過整個 skill 目錄，沒有任何一處 flock -x 仍是無逾時的裸呼叫"
else
  bad "flock 逾時：還有裸的 flock -x 沒有補逾時：$bare_flock_hits"
fi

# ---- 收尾：三處已被事實推翻的殘留敘述都已改寫，且沒有第四處殘留
#      （搜尋而不是回想，同上一節 flock 逾時收尾的做法）----
# 三處：team-init.sh 檔頭「補送設下的新持有旗標會被 watchdog.sh 補發
# 事件的處理流程當成上一輪沒收回的殘留而收掉」、instruct.sh 印給使用
# 者的「看門狗會在解除後補投」、report.sh 印的「看門狗會另行重試投
# 遞」。SKILL.md 由另一條流程處理，不列入這個 scripts 目錄的搜尋範圍。
stale_claim_hits="$(grep -rn '看門狗會另行重試投遞\|看門狗會在解除後補投\|補發事件的處理流程當成「上一輪沒收回的殘留」而收掉' "$SCRIPTS" 2>/dev/null || true)"
if [ -z "$stale_claim_hits" ]; then
  pass "殘留敘述：搜過整個 scripts 目錄，三處已被事實推翻的敘述都沒有殘留副本"
else
  bad "殘留敘述：scripts 目錄還有殘留副本：$stale_claim_hits"
fi

# ---- 收尾（獨立審查修正）：「四個升級呼叫點」的過時殘留——新增
#      identity_lost 之後是五個呼叫點，lib/common.sh 與本測試檔各有
#      一處殘留在跨行註解裡，單行 grep 容易漏掉，這裡合併檢查（搜尋而
#      不是回想）----
old_call_point_count_hits="$(grep -rln '四個升級呼叫點' "$SCRIPTS" 2>/dev/null || true)"
if [ -z "$old_call_point_count_hits" ]; then
  pass "殘留敘述：scripts 目錄搜不到『四個升級呼叫點』殘留，皆已更正成『五個』"
else
  bad "殘留敘述：scripts 目錄還殘留『四個升級呼叫點』：$old_call_point_count_hits"
fi

# ---- 收尾（獨立審查修正）：send-peer.sh 檔頭逐字引用 report.sh 的標
#      題，兩者必須一致——report.sh 這一批已經把標題改成含「依
#      error.code 分三種處理」，send-peer.sh 的引用不能停在舊標題。比
#      對用的子字串刻意只取「但依 error.code 分三種處理」這一段（不含
#      前後的「投遞失敗不是本腳本的失敗」與「不能完全靜默」）：後兩段
#      在兩個檔案裡都跨行折成兩行註解，同一句子逐字比對會落在折行的斷
#      點上而永遠不命中；中間這段沒有跨行，兩檔都在單行內 ----
if grep -qF '但依 error.code 分三種處理' "$SCRIPTS/report.sh" \
  && grep -qF '但依 error.code 分三種處理' "$SCRIPTS/send-peer.sh"; then
  pass "send-peer.sh：檔頭逐字引用的 report.sh 標題與後者實際標題一致"
else
  bad "send-peer.sh：檔頭引用的標題跟 report.sh 實際標題不一致"
fi

# ---- 收尾：references/provider-drivers.md 的門檻值標題與本文內容一致
#      ----
# 該節本文只談 AGENT_TEAM_STALL_SECONDS 一個門檻值，標題卻曾經寫「三
# 個門檻值」——references/script-reference.md 現在數的是六個，「三個」
# 純粹是跟本文對不上的殘
# 留數字，不是那六個的子集說法。
PROVIDER_DRIVERS_MD="$(dirname "$SCRIPTS")/references/provider-drivers.md"
if grep -qF '三個門檻值與低保真的關聯' "$PROVIDER_DRIVERS_MD" 2>/dev/null; then
  bad "provider-drivers.md：標題仍是跟本文對不上的『三個門檻值與低保真的關聯』"
else
  pass "provider-drivers.md：標題不再寫錯誤的『三個』"
fi
if grep -qE '^## .*AGENT_TEAM_STALL_SECONDS.*低保真的關聯' "$PROVIDER_DRIVERS_MD" 2>/dev/null; then
  pass "provider-drivers.md：標題已改成與本文唯一涵蓋的 AGENT_TEAM_STALL_SECONDS 對應"
else
  bad "provider-drivers.md：標題沒有反映本文實際涵蓋的內容"
fi

# ===== 看門狗存活判讀（hat_watchdog_alive_pid）=====
# 本節以後所有看門狗自我脫離相關測試共用一個隔離的 team home，不碰
# $REG：長駐看門狗每輪都會寫 registry，混進 $REG 會汙染其他小節依賴精
# 確筆數的斷言。

# hat_wait_file <path>：最多等 5 秒到檔案存在且非空。
hat_wait_file() {
  local f="$1" i
  for ((i = 0; i < 50; i++)); do
    [ -s "$f" ] && return 0
    sleep 0.1
  done
  return 1
}

WDH_HOME="$T/wd-detach-home"
mkdir -p "$WDH_HOME"
( AGENT_TEAM_HOME="$WDH_HOME" hat_registry_init )
WDH_REG="$(AGENT_TEAM_HOME="$WDH_HOME" hat_registry_root)"
: > "$WDH_REG/watchdog.lock"

# 真持鎖者：setsid 讓它成為 session leader，exec 保留 fd 9 指向鎖檔。
# shellcheck disable=SC2016 # 單引號是刻意的：$$ 與 $1 要由子 bash 展開，不是由本檔展開
setsid bash -c 'exec 9>"$1/watchdog.lock"; flock -n 9; echo $$ > "$1/holder.pid"; exec sleep 600' \
  _ "$WDH_REG" </dev/null >/dev/null 2>&1 &
hat_wait_file "$WDH_REG/holder.pid" || bad "alive_pid：持鎖者沒有啟動"
holder="$(cat "$WDH_REG/holder.pid")"
printf '%s\n' "$holder" >> "$T/bg-pgids"

# 冒牌：同樣是 session leader，但沒有鎖檔 fd。
# shellcheck disable=SC2016 # 單引號是刻意的：$$ 與 $1 要由子 bash 展開，不是由本檔展開
setsid bash -c 'echo $$ > "$1/decoy.pid"; exec sleep 600' _ "$WDH_REG" </dev/null >/dev/null 2>&1 &
hat_wait_file "$WDH_REG/decoy.pid" || bad "alive_pid：冒牌行程沒有啟動"
decoy="$(cat "$WDH_REG/decoy.pid")"
printf '%s\n' "$decoy" >> "$T/bg-pgids"

# 持鎖但不是 session leader：沒有 setsid。
bash -c 'exec 9>"$1/watchdog.lock"; echo $$ > "$1/nonleader.pid"; exec sleep 600' \
  _ "$WDH_REG" </dev/null >/dev/null 2>&1 &
hat_wait_file "$WDH_REG/nonleader.pid" || bad "alive_pid：非 leader 行程沒有啟動"
nonleader="$(cat "$WDH_REG/nonleader.pid")"
printf '%s\n' "$nonleader" >> "$T/bg-pgids"

rm -f "$WDH_REG/watchdog.pid"
if hat_watchdog_alive_pid "$WDH_REG" >/dev/null; then bad "alive_pid：沒有 watchdog.pid 卻判為存活"; else pass "alive_pid：沒有 watchdog.pid 判為未存活"; fi

printf 'not-a-pid\n' > "$WDH_REG/watchdog.pid"
if hat_watchdog_alive_pid "$WDH_REG" >/dev/null; then bad "alive_pid：PID 檔內容不是數字卻判為存活"; else pass "alive_pid：PID 檔內容不是數字判為未存活"; fi

printf '%s\n' "$holder" > "$WDH_REG/watchdog.pid"
out="$(hat_watchdog_alive_pid "$WDH_REG")" && rc=0 || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "$holder" ]; then pass "alive_pid：持鎖的 session leader 判為存活並印出 PID"; else bad "alive_pid：持鎖者得到 rc=$rc out='$out'"; fi

printf '%s\n' "$decoy" > "$WDH_REG/watchdog.pid"
if hat_watchdog_alive_pid "$WDH_REG" >/dev/null; then bad "alive_pid：沒持鎖檔 fd 的 session leader 被判為存活"; else pass "alive_pid：沒持鎖檔 fd 的 session leader 判為未存活"; fi

printf '%s\n' "$nonleader" > "$WDH_REG/watchdog.pid"
if hat_watchdog_alive_pid "$WDH_REG" >/dev/null; then bad "alive_pid：持鎖檔 fd 但不是 session leader 被判為存活"; else pass "alive_pid：不是 session leader 判為未存活"; fi

kill -TERM -- "-$holder" 2>/dev/null || true
kill -TERM -- "-$decoy" 2>/dev/null || true
kill -TERM "$nonleader" 2>/dev/null || true
printf '%s\n' "$holder" > "$WDH_REG/watchdog.pid"
for ((i = 0; i < 50; i++)); do kill -0 "$holder" 2>/dev/null || break; sleep 0.1; done
if hat_watchdog_alive_pid "$WDH_REG" >/dev/null; then bad "alive_pid：持鎖者結束後仍判為存活"; else pass "alive_pid：持鎖者結束後判為未存活"; fi
rm -f "$WDH_REG/watchdog.pid" "$WDH_REG/holder.pid" "$WDH_REG/decoy.pid" "$WDH_REG/nonleader.pid"

# ===== watchdog.sh 自我脫離啟動 =====
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "agent list" ]; then
  printf '{"result":{"agents":[]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-detach

# 呼叫本身要立即返回：子行程的 stdout/stderr 已導向檔案，命令替換在父
# 行程結束時就讀到 EOF。
t0="$(date +%s)"
rc=0; out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/watchdog.sh" 2>&1)" || rc=$?
elapsed=$(( $(date +%s) - t0 ))
wd_pid="$(cat "$WDH_REG/watchdog.pid" 2>/dev/null || true)"
[ -n "$wd_pid" ] && printf '%s\n' "$wd_pid" >> "$T/bg-pgids"
if [ "$rc" -eq 0 ] && [ "$out" = "watchdog=started pid=$wd_pid" ]; then
  pass "watchdog 啟動：以 0 結束並印出 watchdog=started pid=<PID>"
else
  bad "watchdog 啟動：rc=$rc out='$out' pid='$wd_pid'"
fi
if [ "$elapsed" -le 3 ]; then pass "watchdog 啟動：前景呼叫立即返回（${elapsed}s）"; else bad "watchdog 啟動：前景呼叫花了 ${elapsed}s"; fi
if [ "$(hat_watchdog_alive_pid "$WDH_REG" || true)" = "$wd_pid" ]; then
  pass "watchdog 啟動：子行程存活、持鎖且為 session leader"
else
  bad "watchdog 啟動：存活判讀沒有認出 pid=$wd_pid"
fi

rc=0; out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/watchdog.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 4 ] && [[ "$out" == *"$wd_pid"* ]]; then
  pass "watchdog 啟動：已有存活實例時以 4 拒絕並帶出既有 PID"
else
  bad "watchdog 啟動：第二次啟動得到 rc=$rc out='$out'"
fi
if [ "$(cat "$WDH_REG/watchdog.pid")" = "$wd_pid" ]; then pass "watchdog 啟動：被拒絕的第二次啟動沒有動到 watchdog.pid"; else bad "watchdog 啟動：watchdog.pid 被改寫"; fi

rc=0; AGENT_TEAM_HOME="$WDH_HOME" AGENT_TEAM_POLL_SECONDS=abc bash "$SCRIPTS/watchdog.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "watchdog 啟動：門檻不合法同步以 2 結束"; else bad "watchdog 啟動：門檻不合法得到 rc=$rc"; fi

rc=0; AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ "$(cat "$WDH_REG/watchdog.pid")" = "$wd_pid" ] \
  && [ "$(hat_watchdog_alive_pid "$WDH_REG" || true)" = "$wd_pid" ]; then
  pass "watchdog --once：長駐實例在跑時照常跑完一輪，不動 watchdog.pid"
else
  bad "watchdog --once：rc=$rc 或長駐實例受影響"
fi

rc=0; AGENT_TEAM_HOME="$WDH_HOME" HAT_WD_LOCK_FD=200 bash "$SCRIPTS/watchdog.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "watchdog：HAT_WD_LOCK_FD 不指向鎖檔時以 2 拒絕進入長駐迴圈"; else bad "watchdog：偽造 HAT_WD_LOCK_FD 得到 rc=$rc"; fi

kill -TERM -- "-$wd_pid" 2>/dev/null || true
for ((i = 0; i < 50; i++)); do hat_watchdog_alive_pid "$WDH_REG" >/dev/null || break; sleep 0.1; done
if hat_watchdog_alive_pid "$WDH_REG" >/dev/null; then bad "watchdog：收掉長駐實例後仍判為存活"; else pass "watchdog：對 process group 送 SIGTERM 後判為未存活"; fi

# --once 在沒有長駐實例的全新 registry 上不建立鎖檔與 PID 檔。
WDO_HOME="$T/wd-once-home"
mkdir -p "$WDO_HOME"
( AGENT_TEAM_HOME="$WDO_HOME" hat_registry_init )
WDO_REG="$(AGENT_TEAM_HOME="$WDO_HOME" hat_registry_root)"
rc=0; AGENT_TEAM_HOME="$WDO_HOME" bash "$SCRIPTS/watchdog.sh" --once >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ ! -e "$WDO_REG/watchdog.lock" ] && [ ! -e "$WDO_REG/watchdog.pid" ]; then
  pass "watchdog --once：不建立 watchdog.lock 與 watchdog.pid"
else
  bad "watchdog --once：rc=$rc，或建立了 watchdog.lock／watchdog.pid"
fi

# ===== team-status.sh 看門狗行與 shutdown-watchdog.sh =====
# 樁：agent list 先寫標記再睡 30 秒，讓「關閉時有一輪正在跑」可以被製造
# 出來；其餘呼叫照常回空結果。
WD_INFLIGHT="$T/wd-inflight-marker"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2" = "agent list" ]; then
  printf 'inflight\n' > "$WD_INFLIGHT"
  sleep 30
  printf '{"result":{"agents":[]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-shutdown

# hat_pgrp_members <pgid>：印出目前 process group 為 <pgid> 的所有 PID。
hat_pgrp_members() {
  local pg="$1" f stat_line rest pgrp
  for f in /proc/[0-9]*/stat; do
    stat_line="$(cat "$f" 2>/dev/null)" || continue
    rest="${stat_line##*) }"
    IFS=' ' read -r _ _ pgrp _ <<< "$rest"
    if [ "$pgrp" = "$pg" ]; then
      f="${f#/proc/}"
      printf '%s\n' "${f%/stat}"
    fi
  done
}

rm -f "$WD_INFLIGHT"
rc=0; AGENT_TEAM_HOME="$WDH_HOME" AGENT_TEAM_POLL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" >/dev/null 2>&1 || rc=$?
wd_pid="$(cat "$WDH_REG/watchdog.pid" 2>/dev/null || true)"
[ -n "$wd_pid" ] && printf '%s\n' "$wd_pid" >> "$T/bg-pgids"
[ "$rc" -eq 0 ] || bad "shutdown 前置：watchdog.sh 啟動得到 rc=$rc"

# team-status 呼叫 agent list 也會碰到睡 30 秒的樁；改用不睡的樁跑
# team-status，再換回來。
cp "$STUB_BIN/herdr" "$T/herdr-sleepy"
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "agent list" ]; then printf '{"result":{"agents":[]}}'; exit 0; fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-status-alive
out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/team-status.sh" 2>/dev/null)"
if [ "$(printf '%s\n' "$out" | head -n 1)" = "watchdog=alive pid=$wd_pid" ]; then
  pass "status：第一行是 watchdog=alive pid=<PID>（沒有 worker 時也印）"
else
  bad "status：第一行是 '$(printf '%s\n' "$out" | head -n 1)'"
fi
cp "$T/herdr-sleepy" "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-shutdown-sleepy

hat_wait_file "$WD_INFLIGHT" || bad "shutdown 前置：等不到一輪正在跑的 agent list"
rc=0; out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "watchdog=stopped pid=$wd_pid" ]; then
  pass "shutdown：一輪正在跑時以 0 結束並印出 watchdog=stopped pid=<PID>"
else
  bad "shutdown：rc=$rc out='$out'"
fi
sleep 0.5
left="$(hat_pgrp_members "$wd_pid")"
if [ -z "$left" ]; then pass "shutdown：整個 process group 都已結束（跑到一半的那一輪沒有變孤兒）"; else bad "shutdown：process group 還有殘留 PID：$left"; fi
if flock -n "$WDH_REG/watchdog.lock" true; then pass "shutdown：鎖已釋放"; else bad "shutdown：鎖仍被佔住"; fi

cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "agent list" ]; then printf '{"result":{"agents":[]}}'; exit 0; fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-status-dead
out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/team-status.sh" 2>/dev/null)"
if [ "$(printf '%s\n' "$out" | head -n 1)" = "watchdog=dead" ]; then pass "status：停止後第一行是 watchdog=dead"; else bad "status：停止後第一行是 '$(printf '%s\n' "$out" | head -n 1)'"; fi

rc=0; out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "watchdog=not-running" ]; then pass "shutdown：沒有存活實例時印 watchdog=not-running 並以 0 結束"; else bad "shutdown：未存活時得到 rc=$rc out='$out'"; fi

# shellcheck disable=SC2016  # $$ 要由子 shell 展開
setsid bash -c 'echo $$ > "$1/decoy.pid"; exec sleep 600' _ "$WDH_REG" </dev/null >/dev/null 2>&1 &
hat_wait_file "$WDH_REG/decoy.pid" || bad "shutdown：冒牌行程沒有啟動"
decoy="$(cat "$WDH_REG/decoy.pid")"
printf '%s\n' "$decoy" >> "$T/bg-pgids"
printf '%s\n' "$decoy" > "$WDH_REG/watchdog.pid"
rc=0; out="$(AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "watchdog=not-running" ] && kill -0 "$decoy" 2>/dev/null; then
  pass "shutdown：watchdog.pid 指向沒持鎖的冒牌行程時判為未存活，且不殺它"
else
  bad "shutdown：冒牌情境 rc=$rc out='$out'，冒牌是否存活：$(kill -0 "$decoy" 2>/dev/null && echo 是 || echo 否)"
fi
kill -TERM -- "-$decoy" 2>/dev/null || true
rm -f "$WDH_REG/watchdog.pid" "$WDH_REG/decoy.pid"

rc=0; AGENT_TEAM_HOME="$WDH_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" --bogus >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "shutdown：帶參數以 2 結束"; else bad "shutdown：帶參數得到 rc=$rc"; fi

# 鎖 fd 不變量：只有看門狗主行程持有鎖 fd，每輪子殼與迴圈 sleep 都關閉它。
# 上面的 shutdown 測試殺整個 group，拿掉 `{HAT_WD_LOCK_FD}>&-` 也會過；
# 這裡只殺主行程。本塊殺的時候主行程正在等每輪子殼，只釘住每輪子殼那
# 一半；迴圈 sleep 那一半由下一塊釘住。
cp "$T/herdr-sleepy" "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-lockfd-sleepy
rm -f "$WD_INFLIGHT"
rc=0; AGENT_TEAM_HOME="$WDH_HOME" AGENT_TEAM_POLL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" >/dev/null 2>&1 || rc=$?
wd_pid="$(cat "$WDH_REG/watchdog.pid" 2>/dev/null || true)"
[ -n "$wd_pid" ] && printf '%s\n' "$wd_pid" >> "$T/bg-pgids"
[ "$rc" -eq 0 ] || bad "鎖 fd 前置：watchdog.sh 啟動得到 rc=$rc"
hat_wait_file "$WD_INFLIGHT" || bad "鎖 fd 前置：等不到一輪正在跑的 agent list"
# 只殺主行程，不殺 group：讓跑到一半的那一輪與 sleep 成為孤兒。
kill -TERM "$wd_pid" 2>/dev/null || true
for _ in $(seq 1 50); do kill -0 "$wd_pid" 2>/dev/null || break; sleep 0.1; done
if flock -n "$WDH_REG/watchdog.lock" true; then
  pass "watchdog：主行程在等每輪子殼時被殺，鎖立即釋放（每輪子殼不持有鎖 fd）"
else
  bad "watchdog：主行程在等每輪子殼時被殺後鎖仍被佔住（每輪子殼繼承了鎖 fd）"
fi
lock_real="$(realpath "$WDH_REG/watchdog.lock")"
lock_holders=""
for m in $(hat_pgrp_members "$wd_pid"); do
  for fdlink in /proc/"$m"/fd/*; do
    [ "$(readlink "$fdlink" 2>/dev/null)" = "$lock_real" ] && lock_holders="$lock_holders $m"
  done
done
if [ -z "$lock_holders" ]; then
  pass "watchdog：主行程死後殘留的子行程都沒有持有鎖檔 fd"
else
  bad "watchdog：主行程死後這些子行程仍持有鎖檔 fd：$lock_holders"
fi
kill -TERM -- "-$wd_pid" 2>/dev/null || true
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "agent list" ]; then printf '{"result":{"agents":[]}}'; exit 0; fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-lockfd-restored
rm -f "$WDH_REG/watchdog.pid"

# 鎖 fd 不變量的迴圈 sleep 那一半：樁立刻回應並寫標記，輪詢間隔拉到
# 30 秒，標記出現後再等 1 秒，主行程就在迴圈的 sleep 裡；這時只殺主行程。
WD_SLEEPLOOP="$T/wd-sleeploop-marker"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
if [ "\$1 \$2" = "agent list" ]; then
  printf 'ran\n' > "$WD_SLEEPLOOP"
  printf '{"result":{"agents":[]}}'
  exit 0
fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-lockfd-sleeploop
rm -f "$WD_SLEEPLOOP"
rc=0; AGENT_TEAM_HOME="$WDH_HOME" AGENT_TEAM_POLL_SECONDS=30 bash "$SCRIPTS/watchdog.sh" >/dev/null 2>&1 || rc=$?
wd_pid="$(cat "$WDH_REG/watchdog.pid" 2>/dev/null || true)"
[ -n "$wd_pid" ] && printf '%s\n' "$wd_pid" >> "$T/bg-pgids"
[ "$rc" -eq 0 ] || bad "迴圈 sleep 前置：watchdog.sh 啟動得到 rc=$rc"
hat_wait_file "$WD_SLEEPLOOP" || bad "迴圈 sleep 前置：等不到第一輪的 agent list"
sleep 1
kill -TERM "$wd_pid" 2>/dev/null || true
for _ in $(seq 1 50); do kill -0 "$wd_pid" 2>/dev/null || break; sleep 0.1; done
if flock -n "$WDH_REG/watchdog.lock" true; then
  pass "watchdog：主行程在迴圈 sleep 中被殺，鎖立即釋放（sleep 不持有鎖 fd）"
else
  bad "watchdog：主行程在迴圈 sleep 中被殺後鎖仍被佔住（sleep 繼承了鎖 fd）"
fi
kill -TERM -- "-$wd_pid" 2>/dev/null || true
cat > "$STUB_BIN/herdr" <<'STUB'
#!/usr/bin/env bash
if [ "$1 $2" = "agent list" ]; then printf '{"result":{"agents":[]}}'; exit 0; fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" watchdog-lockfd-sleeploop-restored
rm -f "$WDH_REG/watchdog.pid"

# ===== team-init.sh 既有 team 偵測、--archive、--recover 守衛 =====
# report.sh 與 send-peer.sh 小節 export 的 worker 環境變數一路留到這
# 裡；team-init.sh 看到 AGENT_TEAM_SELF／AGENT_TEAM_ROLE 會判定呼叫端是
# worker 而以 9 拒絕。本節模擬 orchestrator，先清掉這四個變數。
unset AGENT_TEAM_SELF AGENT_TEAM_ROLE AGENT_TEAM_STATE_DIR AGENT_TEAM_ORCHESTRATOR
TI_HOME="$T/ti-detect-home"
mkdir -p "$TI_HOME"
TI_REG="$(AGENT_TEAM_HOME="$TI_HOME" hat_registry_root)"
TI_LOG="$T/herdr-call-log-ti-detect"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$TI_LOG"
if [ "\$1 \$2" = "agent list" ]; then printf '{"result":{"agents":[]}}'; exit 0; fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" team-init-detect

rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init 偵測：沒有既有 team 時照常初始化"; else bad "team-init 偵測：全新 registry 得到 rc=$rc"; fi
rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init 偵測：goal 未確認且沒有 worker 時重跑照常（state=none）"; else bad "team-init 偵測：state=none 重跑得到 rc=$rc"; fi
rm -rf "$TI_REG/workers"
rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -d "$TI_REG/workers" ]; then
  pass "team-init 偵測：registry 缺 workers/ 子目錄時照常初始化並補建"
else
  bad "team-init 偵測：缺 workers/ 時得到 rc=$rc"
fi

# running（worker 記錄）
printf '{"pane_id":"w3N:p9"}' > "$TI_REG/workers/w3n-x.json"
before="$(sha256sum "$TI_REG/team.json")"
: > "$TI_LOG"
rc=0; out="$(AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 4 ] && [ "$out" = "existing-team registry=$TI_REG state=running workers=1 watchdog=dead" ]; then
  pass "team-init 偵測：有 worker 記錄時印 existing-team state=running 並以 4 結束"
else
  bad "team-init 偵測：running 得到 rc=$rc out='$out'"
fi
if [ ! -s "$TI_LOG" ] && [ "$(sha256sum "$TI_REG/team.json")" = "$before" ]; then
  pass "team-init 偵測：偵測到既有 team 時不呼叫 herdr、不改 team.json"
else
  bad "team-init 偵測：偵測時呼叫了 herdr 或改了 team.json（herdr 呼叫：$(tr '\n' ';' < "$TI_LOG")）"
fi

rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" --archive >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 4 ] && [ -d "$TI_REG" ] && [ -z "$(find "$(dirname "$TI_REG")" -maxdepth 1 -name "$(basename "$TI_REG").archived-*")" ]; then
  pass "team-init --archive：state=running 時以 4 拒絕，不搬動 registry"
else
  bad "team-init --archive：running 得到 rc=$rc 或 registry 被搬動"
fi

# goal 已確認、還沒派過任何 worker：仍是進行中，不是已收工
rm -f "$TI_REG/workers/w3n-x.json"
jq '.goal_confirmed = true' "$TI_REG/team.json" > "$T/ti.json" && mv "$T/ti.json" "$TI_REG/team.json"
rc=0; out="$(AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 4 ] && [ "$out" = "existing-team registry=$TI_REG state=running workers=0 watchdog=dead" ]; then
  pass "team-init 偵測：goal 已確認但 briefings/ 沒有啟動包副本時判為 state=running"
else
  bad "team-init 偵測：已確認未派工得到 rc=$rc out='$out'"
fi

# finished：曾經派過 worker（briefings/ 留有啟動包副本）、都已關閉
printf 'briefing\n' > "$TI_REG/briefings/w3n-x.md"
rc=0; out="$(AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 4 ] && [ "$out" = "existing-team registry=$TI_REG state=finished workers=0 watchdog=dead" ]; then
  pass "team-init 偵測：goal 已確認、曾派過 worker、目前沒有 worker、看門狗未存活時印 state=finished 並以 4 結束"
else
  bad "team-init 偵測：finished 得到 rc=$rc out='$out'"
fi

rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" --archive --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 2 ]; then pass "team-init：--archive 與 --recover 同時給以 2 結束"; else bad "team-init：兩個旗標同時給得到 rc=$rc"; fi

rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" --archive >/dev/null 2>&1 || rc=$?
archived="$(find "$(dirname "$TI_REG")" -maxdepth 1 -name "$(basename "$TI_REG").archived-*" | head -n 1)"
if [ "$rc" -eq 0 ] && [ -n "$archived" ] && [ "$(jq -r '.goal_confirmed' "$archived/team.json")" = "true" ]; then
  pass "team-init --archive：state=finished 時把舊 registry 改名歸檔"
else
  bad "team-init --archive：finished 得到 rc=$rc archived='$archived'"
fi
if [ "$(jq -r '.goal_confirmed // "absent"' "$TI_REG/team.json")" = "absent" ] && [ -d "$TI_REG/workers" ]; then
  pass "team-init --archive：歸檔後照常初始化出全新 registry（沒有沿用舊的 goal_confirmed）"
else
  bad "team-init --archive：新 registry 的 goal_confirmed=$(jq -r '.goal_confirmed' "$TI_REG/team.json" 2>/dev/null)"
fi

# running（看門狗存活）與 --recover 守衛
rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/watchdog.sh" >/dev/null 2>&1 || rc=$?
ti_wd="$(cat "$TI_REG/watchdog.pid" 2>/dev/null || true)"
[ -n "$ti_wd" ] && printf '%s\n' "$ti_wd" >> "$T/bg-pgids"
[ "$rc" -eq 0 ] || bad "team-init 偵測前置：watchdog.sh 啟動得到 rc=$rc"
rc=0; out="$(AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" 2>/dev/null)" || rc=$?
if [ "$rc" -eq 4 ] && [ "$out" = "existing-team registry=$TI_REG state=running workers=0 watchdog=alive" ]; then
  pass "team-init 偵測：看門狗存活時判為 state=running"
else
  bad "team-init 偵測：看門狗存活時得到 rc=$rc out='$out'"
fi
rc=0; out="$(AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" --recover 2>&1)" || rc=$?
if [ "$rc" -eq 4 ] && [[ "$out" == *shutdown-watchdog.sh* ]]; then
  pass "team-init --recover：看門狗存活時以 4 拒絕並指示先跑 shutdown-watchdog.sh"
else
  bad "team-init --recover：看門狗存活時得到 rc=$rc out='$out'"
fi
AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" >/dev/null 2>&1 || true
rc=0; AGENT_TEAM_HOME="$TI_HOME" bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "team-init --recover：看門狗停止後照常執行"; else bad "team-init --recover：看門狗停止後得到 rc=$rc"; fi

# ===== workspace 指標檔：orchestrator 的 cwd 偏離 team home 時仍找得到
#       registry；非 init 腳本不得建立 .tmp =====
# 回歸的 bug：沒設 AGENT_TEAM_HOME 時 hat_registry_root 取 $PWD 當 team
# home，orchestrator cd 進 registry 的 inbox/ 之後跑腳本，算出
# `<...>/inbox/.tmp/herdr-agent-team/<ws>`，並順手在 inbox/ 底下種出
# .tmp symlink、在 $HOME/.tmp 建新資料夾（唯讀的 team-status.sh 也有）。
# 修法：team-init.sh 另寫 `$HOME/.tmp/herdr-agent-team/workspaces/<ws id>`
# 指標檔；其餘腳本依序採用 AGENT_TEAM_HOME、指標檔，都沒有就以 5 結束；
# hat_registry_root 變成純路徑計算。
#
# 本節全程不動開發機真實的 $HOME：每個情境各自帶一個 $T 底下的假 HOME，
# 並用 env -u 拿掉前面小節匯出的 AGENT_TEAM_HOME。herdr 樁照樣走既有的
# hat_assert_herdr_stubbed 守衛。
PTR_LOG="$T/herdr-call-log-ptr"
cat > "$STUB_BIN/herdr" <<STUB
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$PTR_LOG"
if [ "\$1 \$2" = "agent list" ]; then printf '{"result":{"agents":[]}}'; exit 0; fi
printf '{"result":{}}'
exit 0
STUB
chmod +x "$STUB_BIN/herdr"
hat_assert_herdr_stubbed "$STUB_BIN" workspace-pointer
unset AGENT_TEAM_SELF AGENT_TEAM_ROLE AGENT_TEAM_STATE_DIR AGENT_TEAM_ORCHESTRATOR

# hat_ptr_run <cwd> <fake_home> <command...>
# 在 <cwd> 下、沒有 AGENT_TEAM_HOME、HOME=<fake_home> 的環境跑指令。
hat_ptr_run() {
  local dir="$1" fake_home="$2"
  shift 2
  ( cd "$dir" && env -u AGENT_TEAM_HOME HOME="$fake_home" "$@" )
}

PTR_HOME="$T/ptr-fakehome"
PTR_POINTER="$PTR_HOME/.tmp/herdr-agent-team/workspaces/w3N"
PTR_PROJ="$T/ptr-proj"
PTR_REG="$PTR_PROJ/.tmp/herdr-agent-team/w3N"
mkdir -p "$PTR_HOME" "$PTR_PROJ"

# ---- (d) team-init.sh 寫出指標檔，內容是 team home 的絕對路徑 ----
rc=0; hat_ptr_run "$PTR_PROJ" "$PTR_HOME" bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ]; then pass "指標檔：未設 AGENT_TEAM_HOME 時 team-init.sh 以 PWD 為 team home 並以 0 結束"; else bad "指標檔：team-init.sh 得到 rc=$rc"; fi
if [ -f "$PTR_POINTER" ] && [ "$(cat "$PTR_POINTER")" = "$PTR_PROJ" ]; then
  pass "指標檔：team-init.sh 寫出 workspaces/<ws id>，內容是 team home 的絕對路徑"
else
  bad "指標檔：不存在或內容不對：'$(cat "$PTR_POINTER" 2>/dev/null || true)'（期望 $PTR_PROJ）"
fi
if [ -d "$PTR_REG/inbox" ] && [ "$(find "$PTR_HOME/.tmp/herdr-agent-team/workspaces" -mindepth 1 | wc -l)" -eq 1 ]; then
  pass "指標檔：原子寫入後 workspaces/ 底下只有指標檔本身，沒有殘留暫存檔"
else
  bad "指標檔：registry 沒建好，或 workspaces/ 底下有殘留暫存檔"
fi
printf '{"pane_id":"w3N:p9","held":false}' > "$PTR_REG/workers/w3n-x.json"

# ---- (a)(b) cd 進 registry 的 inbox/ 跑 orchestrator 端腳本 ----
PTR_SNAP_BEFORE="$(find "$PTR_HOME/.tmp" -maxdepth 2 | sort)"
rc=0; out="$(hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" bash "$SCRIPTS/team-status.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [[ "$out" == *"worker=w3n-x "* ]]; then
  pass "指標檔：cwd 在 registry 的 inbox/ 時 team-status.sh 仍成功且指向原 registry（看得到 worker）"
else
  bad "指標檔：cwd 在 inbox/ 時 team-status.sh rc=$rc out='$out'"
fi
rc=0; out="$(hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "watchdog=not-running" ]; then
  pass "指標檔：cwd 在 inbox/ 時 shutdown-watchdog.sh 仍成功"
else
  bad "指標檔：cwd 在 inbox/ 時 shutdown-watchdog.sh rc=$rc out='$out'"
fi
if [ ! -e "$PTR_REG/inbox/.tmp" ] && [ ! -L "$PTR_REG/inbox/.tmp" ]; then
  pass "指標檔：orchestrator 端腳本不在 cwd（inbox/）底下建立 .tmp"
else
  bad "指標檔：inbox/ 底下出現了 .tmp"
fi
PTR_SNAP_AFTER="$(find "$PTR_HOME/.tmp" -maxdepth 2 | sort)"
if [ "$PTR_SNAP_BEFORE" = "$PTR_SNAP_AFTER" ]; then
  pass "指標檔：orchestrator 端腳本不在 \$HOME/.tmp 新增任何專案資料夾"
else
  bad "指標檔：\$HOME/.tmp 多了東西：$(diff <(printf '%s\n' "$PTR_SNAP_BEFORE") <(printf '%s\n' "$PTR_SNAP_AFTER") || true)"
fi

# ---- (c) 沒有指標檔也沒有 AGENT_TEAM_HOME：以 5 結束、不建立任何 .tmp ----
PTR_EMPTY_CWD="$T/ptr-empty-cwd"
PTR_EMPTY_HOME="$T/ptr-empty-home"
mkdir -p "$PTR_EMPTY_CWD" "$PTR_EMPTY_HOME"
for s in team-status.sh shutdown-watchdog.sh watchdog.sh; do
  rc=0; out="$(hat_ptr_run "$PTR_EMPTY_CWD" "$PTR_EMPTY_HOME" bash "$SCRIPTS/$s" 2>&1)" || rc=$?
  if [ "$rc" -eq 5 ] \
    && [[ "$out" == *"$PTR_EMPTY_HOME/.tmp/herdr-agent-team/workspaces/w3N"* ]] \
    && [[ "$out" == *"cwd=$PTR_EMPTY_CWD"* ]] \
    && [[ "$out" == *team-init.sh* ]] && [[ "$out" == *AGENT_TEAM_HOME* ]]; then
    pass "指標檔：$s 無 AGENT_TEAM_HOME 也無指標檔時以 5 結束，訊息附指標檔路徑、cwd 與提示"
  else
    bad "指標檔：$s 無指標檔時 rc=$rc out='$out'"
  fi
done
if [ -z "$(find "$PTR_EMPTY_CWD" -mindepth 1)" ] && [ ! -e "$PTR_EMPTY_HOME/.tmp" ]; then
  pass "指標檔：無指標檔而報錯時，cwd 與 \$HOME 底下都沒有建立任何 .tmp"
else
  bad "指標檔：報錯路徑留下了東西：$(find "$PTR_EMPTY_CWD" "$PTR_EMPTY_HOME" -mindepth 1)"
fi

# ---- (e) hat_renew_orchestrator_name 在無指標檔時仍 return 0、不呼叫 herdr ----
: > "$PTR_LOG"
rc=0
( cd "$PTR_EMPTY_CWD"; unset AGENT_TEAM_HOME; HOME="$PTR_EMPTY_HOME"; export HOME; hat_renew_orchestrator_name ) 2>"$T/ptr-renew-err" || rc=$?
if [ "$rc" -eq 0 ] && [ ! -s "$T/ptr-renew-err" ] && [ ! -s "$PTR_LOG" ]; then
  pass "指標檔：hat_renew_orchestrator_name 無指標檔時以 0 結束、不印訊息、不呼叫 herdr"
else
  bad "指標檔：hat_renew_orchestrator_name 無指標檔時 rc=$rc err='$(cat "$T/ptr-renew-err")' herdr 呼叫='$(cat "$PTR_LOG")'"
fi
if [ -z "$(find "$PTR_EMPTY_CWD" -mindepth 1)" ] && [ ! -e "$PTR_EMPTY_HOME/.tmp" ]; then
  pass "指標檔：hat_renew_orchestrator_name 無指標檔時不建立任何 .tmp"
else
  bad "指標檔：hat_renew_orchestrator_name 留下了東西"
fi

# ---- hat_registry_root 純路徑計算與解析優先序 ----
PTR_PURE_HOME="$T/ptr-pure-home"
PTR_PURE_TEAM="$T/ptr-pure-team"
mkdir -p "$PTR_PURE_HOME" "$PTR_PURE_TEAM"
out="$(AGENT_TEAM_HOME="$PTR_PURE_TEAM" HOME="$PTR_PURE_HOME" hat_registry_root)"
if [ "$out" = "$PTR_PURE_TEAM/.tmp/herdr-agent-team/w3N" ] \
  && [ -z "$(find "$PTR_PURE_TEAM" "$PTR_PURE_HOME" -mindepth 1)" ]; then
  pass "hat_registry_root：純路徑計算，不建立 .tmp 或任何目錄"
else
  bad "hat_registry_root：out='$out'，或建立了東西：$(find "$PTR_PURE_TEAM" "$PTR_PURE_HOME" -mindepth 1)"
fi
# shellcheck disable=SC2016 # 單引號是刻意的：$1 要由子 bash 展開，不是由本檔展開
out="$(cd "$PTR_PURE_TEAM" && env -u AGENT_TEAM_HOME HOME="$PTR_HOME" bash -c 'source "$1"; hat_registry_root' _ "$LIB")"
if [ "$out" = "$PTR_REG" ]; then
  pass "hat_registry_root：未設 AGENT_TEAM_HOME 時取指標檔，不取 cwd"
else
  bad "hat_registry_root：未設 AGENT_TEAM_HOME 時得到 '$out'（期望 $PTR_REG）"
fi
out="$(AGENT_TEAM_HOME="$PTR_PURE_TEAM" HOME="$PTR_HOME" hat_registry_root)"
if [ "$out" = "$PTR_PURE_TEAM/.tmp/herdr-agent-team/w3N" ]; then
  pass "hat_registry_root：AGENT_TEAM_HOME 優先於指標檔"
else
  bad "hat_registry_root：AGENT_TEAM_HOME 與指標檔並存時得到 '$out'"
fi
PTR_BAD_HOME="$T/ptr-bad-home"
mkdir -p "$PTR_BAD_HOME/.tmp/herdr-agent-team/workspaces"
printf 'relative/path\n' > "$PTR_BAD_HOME/.tmp/herdr-agent-team/workspaces/w3N"
rc=0
# shellcheck disable=SC2016 # 單引號是刻意的：$1 要由子 bash 展開，不是由本檔展開
out="$(hat_ptr_run "$PTR_PURE_TEAM" "$PTR_BAD_HOME" bash -c 'source "$1"; hat_registry_root' _ "$LIB" 2>&1)" || rc=$?
if [ "$rc" -eq 5 ] && [[ "$out" == *"不是絕對路徑"* ]]; then
  pass "hat_registry_root：指標檔內容不是絕對路徑時以 5 結束"
else
  bad "hat_registry_root：壞指標檔 rc=$rc out='$out'"
fi

# ---- team-init.sh 仍以 AGENT_TEAM_HOME:-PWD 為準，不被指標檔帶走（含
#      --archive、--recover）----
# 此刻指標檔指向 $PTR_PROJ，而且 $PTR_PROJ 有 worker 記錄（running）。
# 在另一個目錄跑 team-init.sh：若它讀了指標檔，會把它當成既有 team 而以
# 4 拒絕；實際上它以自己的 PWD 為 team home，建立獨立的新 registry，
# 並把指標檔改指向新的 team home。
PTR_PROJ2="$T/ptr-proj2"
mkdir -p "$PTR_PROJ2"
rc=0; hat_ptr_run "$PTR_PROJ2" "$PTR_HOME" bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] && [ -f "$PTR_PROJ2/.tmp/herdr-agent-team/w3N/team.json" ] && [ "$(cat "$PTR_POINTER")" = "$PTR_PROJ2" ]; then
  pass "team-init：不讀指標檔，以自己的 PWD 為 team home 建立 registry 並覆寫指標檔"
else
  bad "team-init：另一個目錄 rc=$rc，或指標檔是 '$(cat "$PTR_POINTER")'"
fi

# --archive：$PTR_PROJ3 是已收工的 team（goal 已確認、有啟動包副本、沒有
# worker）。指標檔此刻指向 $PTR_PROJ2；--archive 必須歸檔 cwd 這個 team
# home 的 registry，不是指標檔指的那個。
PTR_PROJ3="$T/ptr-proj3"
PTR_REG3="$PTR_PROJ3/.tmp/herdr-agent-team/w3N"
mkdir -p "$PTR_PROJ3"
rc=0; hat_ptr_run "$PTR_PROJ3" "$PTR_HOME" bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -ne 0 ]; then bad "team-init --archive 前置：PTR_PROJ3 初始化得到 rc=$rc"; fi
printf '{"goal_confirmed":true}' > "$PTR_REG3/team.json"
printf 'briefing\n' > "$PTR_REG3/briefings/w3n-x.md"
printf '{"pane_id":"w3N:p9","held":false}' > "$PTR_REG/workers/w3n-x.json"
echo "$PTR_PROJ2" > "$PTR_POINTER"
rc=0; out="$(hat_ptr_run "$PTR_PROJ3" "$PTR_HOME" bash "$SCRIPTS/team-init.sh" --archive 2>/dev/null)" || rc=$?
if [ "$rc" -eq 0 ] && [[ "$out" == *"archived=$PTR_REG3.archived-"* ]] && [ "$(cat "$PTR_POINTER")" = "$PTR_PROJ3" ]; then
  pass "team-init --archive：歸檔 PWD 這個 team home 的 registry，不被指標檔帶走，並覆寫指標檔"
else
  bad "team-init --archive：rc=$rc out='$out' 指標檔='$(cat "$PTR_POINTER")'"
fi

# --recover：指標檔此刻指向 $PTR_PROJ3；在 $PTR_PROJ 跑 --recover 必須處理
# $PTR_PROJ 的 worker（把 held 收回成 false），並把指標檔改回 $PTR_PROJ。
printf '{"pane_id":"w3N:p9","held":true}' > "$PTR_REG/workers/w3n-x.json"
rc=0; hat_ptr_run "$PTR_PROJ" "$PTR_HOME" bash "$SCRIPTS/team-init.sh" --recover >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] \
  && [ "$(jq -r '.held' "$PTR_REG/workers/w3n-x.json")" = "false" ] \
  && [ "$(cat "$PTR_POINTER")" = "$PTR_PROJ" ]; then
  pass "team-init --recover：處理 PWD 這個 team home 的 worker，不被指標檔帶走，並覆寫指標檔"
else
  bad "team-init --recover：rc=$rc held='$(jq -r '.held' "$PTR_REG/workers/w3n-x.json")' 指標檔='$(cat "$PTR_POINTER")'"
fi

# ---- watchdog.sh（背景長駐、自我 detach）：cwd 不是 team home 時靠指標檔
#      找到 registry ----
rm -f "$PTR_REG/workers/w3n-x.json"
rc=0; hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" env AGENT_TEAM_POLL_SECONDS=1 bash "$SCRIPTS/watchdog.sh" >"$T/ptr-wd-out" 2>&1 || rc=$?
hat_wait_file "$PTR_REG/watchdog.pid" || bad "指標檔：watchdog.sh 沒有寫出 watchdog.pid"
ptr_wd_pid="$(cat "$PTR_REG/watchdog.pid" 2>/dev/null || true)"
[ -n "$ptr_wd_pid" ] && printf '%s\n' "$ptr_wd_pid" >> "$T/bg-pgids"
if [ "$rc" -eq 0 ] && [[ "$(cat "$T/ptr-wd-out")" == "watchdog=started pid=$ptr_wd_pid" ]]; then
  pass "指標檔：cwd 在 inbox/ 時 watchdog.sh 靠指標檔找到 registry 並成功拉起長駐實例"
else
  bad "指標檔：cwd 在 inbox/ 時 watchdog.sh rc=$rc out='$(cat "$T/ptr-wd-out")'"
fi
sleep 1.5
out="$(hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" bash "$SCRIPTS/team-status.sh" 2>/dev/null | head -n 1)"
if [ "$out" = "watchdog=alive pid=$ptr_wd_pid" ] && [ -z "$(find "$PTR_REG/inbox" -mindepth 1 -name '.tmp')" ]; then
  pass "指標檔：長駐實例在 cwd=inbox/ 的看門狗輪詢下持續存活，team-status.sh 看得到它，inbox/ 沒有 .tmp"
else
  bad "指標檔：長駐實例狀態 out='$out'"
fi

# ---- 長駐子行程釘死在啟動時的 registry：指標檔事後被改指或刪除都不影響
#      它 ----
# 父行程把解析出的 team home 以 AGENT_TEAM_HOME 傳給子行程（見 watchdog.sh
# 檔頭）；否則子行程每輪重讀指標檔，別處的 team-init.sh 覆寫指標檔就會讓
# 它開始處理另一個 team 的 registry，指標檔被刪則每輪失敗而結束。兩道斷
# 言：一、子行程環境真的帶著啟動時的 team home；二、指標檔改指別處再刪
# 掉、跨過數輪輪詢（poll=1 秒）之後，它仍存活，且仍持有原 registry 的鎖。
if tr '\0' '\n' < "/proc/$ptr_wd_pid/environ" 2>/dev/null | grep -qxF "AGENT_TEAM_HOME=$PTR_PROJ"; then
  pass "指標檔：長駐子行程的環境帶著啟動時的 AGENT_TEAM_HOME（釘死 registry）"
else
  bad "指標檔：長駐子行程環境沒有 AGENT_TEAM_HOME=$PTR_PROJ"
fi
printf '%s\n' "$PTR_PROJ2" > "$PTR_POINTER"
sleep 2.5
rm -f "$PTR_POINTER"
sleep 2.5
if hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" env AGENT_TEAM_HOME="$PTR_PROJ" bash "$SCRIPTS/team-status.sh" 2>/dev/null | head -n 1 | grep -qxF "watchdog=alive pid=$ptr_wd_pid"; then
  pass "指標檔：指標檔被改指別處再刪除、跨過數輪輪詢後，長駐實例仍存活並持有原 registry 的鎖"
else
  bad "指標檔：指標檔被改動後長駐實例不見了或不再持有原 registry 的鎖"
fi
printf '%s\n' "$PTR_PROJ" > "$PTR_POINTER"
rc=0; out="$(hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" bash "$SCRIPTS/shutdown-watchdog.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 0 ] && [ "$out" = "watchdog=stopped pid=$ptr_wd_pid" ]; then
  pass "指標檔：cwd 在 inbox/ 時 shutdown-watchdog.sh 停得掉長駐實例"
else
  bad "指標檔：shutdown-watchdog.sh rc=$rc out='$out'"
fi
if [ ! -e "$PTR_REG/inbox/.tmp" ] && [ ! -e "$PTR_EMPTY_CWD/.tmp" ]; then
  pass "指標檔：看門狗全程沒有在 cwd 底下建立 .tmp"
else
  bad "指標檔：看門狗在 cwd 底下建立了 .tmp"
fi

# ---- 相對路徑的 AGENT_TEAM_HOME：非 init 腳本以 5 拒絕，team-init.sh 照收 ----
# 使用者在 shell 匯出相對值（例如 `.`）後 cd 進 inbox/ 跑腳本，若直接採用
# 它，registry 會從 inbox/ 推算，cwd 又影響結果了。非 init 腳本因此以 5
# 結束、不退回讀指標檔；team-init.sh 是唯一把相對值補成絕對路徑的地方。
# 此刻 $PTR_POINTER 仍是有效的指標檔（指向 $PTR_PROJ），用來證明不會退回
# 讀它。
PTR_REL_SNAP_BEFORE="$(find "$PTR_HOME/.tmp" -maxdepth 2 | sort)"
for s in team-status.sh shutdown-watchdog.sh watchdog.sh; do
  rc=0; out="$(hat_ptr_run "$PTR_REG/inbox" "$PTR_HOME" env AGENT_TEAM_HOME=. bash "$SCRIPTS/$s" 2>&1)" || rc=$?
  if [ "$rc" -eq 5 ] \
    && [[ "$out" == *"AGENT_TEAM_HOME"*"'.'"* ]] \
    && [[ "$out" == *"cwd=$PTR_REG/inbox"* ]] \
    && [[ "$out" == *"絕對路徑"* ]]; then
    pass "指標檔：$s 收到相對的 AGENT_TEAM_HOME 時以 5 結束，訊息含收到的值、cwd 與絕對路徑提示（不退回讀指標檔）"
  else
    bad "指標檔：$s 收到 AGENT_TEAM_HOME=. 時 rc=$rc out='$out'"
  fi
done
if [ ! -e "$PTR_REG/inbox/.tmp" ] && [ ! -L "$PTR_REG/inbox/.tmp" ] \
  && [ "$PTR_REL_SNAP_BEFORE" = "$(find "$PTR_HOME/.tmp" -maxdepth 2 | sort)" ]; then
  pass "指標檔：相對的 AGENT_TEAM_HOME 報錯時，cwd 與 \$HOME/.tmp 都沒有建立任何東西"
else
  bad "指標檔：相對的 AGENT_TEAM_HOME 報錯路徑留下了東西"
fi

PTR_REL_CWD="$T/ptr-rel-cwd"
PTR_REL_HOME="$T/ptr-rel-home"
mkdir -p "$PTR_REL_CWD/rel-team" "$PTR_REL_HOME"
rc=0; hat_ptr_run "$PTR_REL_CWD" "$PTR_REL_HOME" env AGENT_TEAM_HOME=rel-team bash "$SCRIPTS/team-init.sh" >/dev/null 2>&1 || rc=$?
if [ "$rc" -eq 0 ] \
  && [ "$(cat "$PTR_REL_HOME/.tmp/herdr-agent-team/workspaces/w3N" 2>/dev/null || true)" = "$PTR_REL_CWD/rel-team" ] \
  && [ -f "$PTR_REL_CWD/rel-team/.tmp/herdr-agent-team/w3N/team.json" ]; then
  pass "team-init：相對的 AGENT_TEAM_HOME 仍成功，指標檔寫入補成絕對路徑後的 team home"
else
  bad "team-init：相對的 AGENT_TEAM_HOME rc=$rc 指標檔='$(cat "$PTR_REL_HOME/.tmp/herdr-agent-team/workspaces/w3N" 2>/dev/null || true)'"
fi

# ---- 指標檔位置已是目錄：寫入失敗要以 5 結束，不能誤報成功 ----
# `mv -f 檔案 目錄` 會把暫存檔搬進目錄並回傳 0；mv -fT 則拒絕覆寫目錄。
PTR_DIR_CWD="$T/ptr-dir-cwd"
PTR_DIR_HOME="$T/ptr-dir-home"
PTR_DIR_POINTER="$PTR_DIR_HOME/.tmp/herdr-agent-team/workspaces/w3N"
mkdir -p "$PTR_DIR_CWD" "$PTR_DIR_POINTER"
rc=0; out="$(hat_ptr_run "$PTR_DIR_CWD" "$PTR_DIR_HOME" bash "$SCRIPTS/team-init.sh" 2>&1)" || rc=$?
if [ "$rc" -eq 5 ] && [[ "$out" == *"寫入指標檔 '$PTR_DIR_POINTER' 失敗"* ]]; then
  pass "指標檔：指標檔位置已是目錄時 team-init.sh 以 5 結束並指出寫入失敗"
else
  bad "指標檔：指標檔位置是目錄時 rc=$rc out='$out'"
fi
if [ -d "$PTR_DIR_POINTER" ] && [ -z "$(find "$PTR_DIR_POINTER" -mindepth 1)" ] \
  && [ -z "$(find "$PTR_DIR_HOME/.tmp/herdr-agent-team/workspaces" -mindepth 1 -maxdepth 1 -name '.pointer.*')" ]; then
  pass "指標檔：寫入失敗後該目錄內與 workspaces/ 底下都沒有殘留暫存檔"
else
  bad "指標檔：寫入失敗後留下了東西：$(find "$PTR_DIR_HOME/.tmp/herdr-agent-team/workspaces" -mindepth 1)"
fi

# ===== 斷言數下限：走到結尾但少跑了，也要看得出來 =====
# EXIT trap 抓的是「沒走到結尾」，這一條抓的是另一半：走到了結尾，但
# 某個段落被跳過、斷言數比預期少。新增斷言時要把這個數字一起改大——
# 這是刻意的成本：一個會隨新增斷言自動放寬的下限抓不到任何東西。數字
# 不含本條斷言自己。
HAT_EXPECTED_ASSERTIONS=962
if [ "$assert_count" -ge "$HAT_EXPECTED_ASSERTIONS" ]; then
  pass "斷言數達到下限（跑了 $assert_count 條，下限 $HAT_EXPECTED_ASSERTIONS）"
else
  bad "斷言數只有 $assert_count 條，低於下限 $HAT_EXPECTED_ASSERTIONS：有段落被整段跳過，不要把「0 FAIL」讀成全綠"
fi

# 走到這一行才算跑完整份套件，見檔頭 _hat_suite_on_exit 的說明。
HAT_SUITE_REACHED_END=1
exit "$fail"
