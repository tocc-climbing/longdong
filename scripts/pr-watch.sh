#!/usr/bin/env bash
# 監看 PR 變化並可跨重啟續接；只用 gh 與 jq，不呼叫模型。
#
# 用法：scripts/pr-watch.sh [選項] <PR 編號或網址> [間隔秒數，預設 300]
#   --once      只比對一次就退出（接手時先用它補讀停機期間的變更）
#   --notify    偵測到新 head 時，在原 PR 留一則帶標記的回覆（每個 head 只留一次）
#   --reset     清掉游標，下次當作第一次
#   -R repo     指定 owner/repo（預設用目前目錄的倉庫）
#
# 游標：${PR_WATCH_STATE_DIR:-~/.cache/pr-watch}/<owner>__<repo>__<PR>.json
# 記錄：同目錄 .log，每次偵測到的事件都附加一份，重啟後可回頭看。
# 比對內容：head SHA、留言（ID 與內文）、審查（ID 與狀態）、標籤、檢查、草稿、可合併性、PR 狀態。
# 游標在印出事件的同一刻寫入，所以同一個事件只會回報一次。
#
# 退出碼：0 已 merge；1 有變化；2 已關閉未 merge／用法錯誤；3 連續讀取失敗；5 --once 且無變化。
# 喚醒：背景執行時，退出本身就是「背景工作完成」的通知；不支援背景通知的 agent，
#       每次回合開頭先跑 --once。
set -u

once=0; notify=0; reset=0; repo_arg=()
while [ $# -gt 0 ]; do
  case "$1" in
    --once) once=1; shift ;;
    --notify) notify=1; shift ;;
    --reset) reset=1; shift ;;
    -R) repo_arg=(-R "$2"); shift 2 ;;
    --) shift; break ;;
    -*) echo "不認得的選項：$1" >&2; exit 2 ;;
    *) break ;;
  esac
done
pr="${1:-}"
interval="${2:-300}"
[ -n "$pr" ] || { echo "用法：$0 [--once] [--notify] [--reset] [-R owner/repo] <PR> [間隔秒數]" >&2; exit 2; }


# 取得一份規格化快照；失敗回傳非 0。
snapshot() {
  gh pr view "$pr" ${repo_arg[@]+"${repo_arg[@]}"} \
    --json state,isDraft,mergeable,headRefOid,labels,comments,reviews,statusCheckRollup,url 2>/dev/null |
  jq -c '{
    url, state, isDraft, mergeable,
    head: .headRefOid,
    labels: ([.labels[].name] | sort),
    comments: [.comments[] | select(.body | contains("pr-watch:head=") | not) | {id, a: (.author.login // ""), b: .body}],
    reviews: [.reviews[] | {id, a: (.author.login // ""), s: .state, b: .body}],
    checks: ([.statusCheckRollup[]? | {n: (.name // .context), s: (.conclusion // .status // .state)}] | sort_by(.n))
  }'
}

# 比對兩份快照，一行一個事件。
diff_events() {
  jq -r --argjson p "$1" --argjson c "$2" -n '
    def idx(a): reduce a[] as $x ({}; .[$x.id] = $x);
    ( if $p.head != $c.head then "新提交：\($p.head[0:7]) → \($c.head[0:7])" else empty end ),
    ( if $p.state != $c.state then "狀態：\($p.state) → \($c.state)" else empty end ),
    ( if $p.isDraft != $c.isDraft then "草稿：\($p.isDraft) → \($c.isDraft)" else empty end ),
    ( if $p.mergeable != $c.mergeable then "可合併性：\($p.mergeable) → \($c.mergeable)" else empty end ),
    ( ($c.labels - $p.labels)[] | "加標籤：\(.)" ),
    ( ($p.labels - $c.labels)[] | "移標籤：\(.)" ),
    ( idx($p.comments) as $pi | $c.comments[]
      | if $pi[.id] == null then "新留言（\(.a)）：\(.b[0:300] | gsub("\n";" "))"
        elif $pi[.id].b != .b then "留言被修改（\(.a)）：\(.b[0:300] | gsub("\n";" "))"
        else empty end ),
    ( idx($p.reviews) as $pi | $c.reviews[]
      | if $pi[.id] == null then "新審查（\(.a)，\(.s)）：\(.b[0:300] | gsub("\n";" "))"
        elif $pi[.id].s != .s or $pi[.id].b != .b then "審查變更（\(.a)，\(.s)）"
        else empty end ),
    ( $c.checks[] | . as $x | select(any($p.checks[]; . == $x) | not) | "檢查：\(.n) \(.s)" )
  '
}

repo_key() { # 從 PR 網址取 owner__repo__PR，做游標檔名
  echo "$1" | sed -E 's#^https?://[^/]+/([^/]+)/([^/]+)/pull/([0-9]+).*#\1__\2__\3#'
}

retry_snapshot() { # 最多連試 5 次；全失敗回傳 1
  local n=0 s
  while [ $n -lt 5 ]; do
    s="$(snapshot)" && [ -n "$s" ] && { printf '%s' "$s"; return 0; }
    n=$((n+1)); [ "$n" -lt 5 ] && sleep "${PR_WATCH_RETRY_SLEEP:-5}"
  done
  return 1
}

cur="$(retry_snapshot)" || { echo "讀不到 PR：$pr（gh 未登入、網路或編號錯誤）" >&2; exit 3; }
dir="${PR_WATCH_STATE_DIR:-$HOME/.cache/pr-watch}"
mkdir -p "$dir"
key="$(repo_key "$(echo "$cur" | jq -r .url)")"
cursor="$dir/$key.json"
log="$dir/$key.log"
[ "$reset" = 1 ] && rm -f "$cursor"

save() { printf '%s' "$1" > "$cursor.tmp" && mv "$cursor.tmp" "$cursor"; }

post_notify() { # $1 = 新 head
  local sha="$1" marker found
  marker="<!-- pr-watch:head=$sha -->"
  found="$(gh pr view "$pr" ${repo_arg[@]+"${repo_arg[@]}"} --json comments --jq '.comments[].body' 2>/dev/null | grep -cF "$marker")"
  [ "${found:-0}" -gt 0 ] && return 0
  gh pr comment "$pr" ${repo_arg[@]+"${repo_arg[@]}"} --body "偵測到新提交 \`${sha:0:7}\`，工程對話已被喚醒、正在接手處理。$marker" >/dev/null 2>&1 || true
}

report() { # $1 = 事件文字, $2 = 新快照
  printf '%s\n' "$1"
  { echo "## $(date '+%Y-%m-%d %H:%M:%S')"; printf '%s\n' "$1"; } >> "$log"
  save "$2"
}

# 第一次：沒有游標就建立，並視為「無變化」。
if [ ! -f "$cursor" ]; then
  save "$cur"
  echo "開始監看 $pr（游標：$cursor）"
  [ "$once" = 1 ] && exit 5
  prev="$cur"
else
  prev="$(cat "$cursor")"
fi

evaluate() { # 讀入 cur，與 prev 比；有事件就回報並結束程序
  local ev state
  state="$(echo "$cur" | jq -r .state)"
  ev="$(diff_events "$prev" "$cur")"
  if [ -n "$ev" ]; then
    report "$ev" "$cur"
    if [ "$notify" = 1 ] && [ "$(echo "$prev" | jq -r .head)" != "$(echo "$cur" | jq -r .head)" ]; then
      post_notify "$(echo "$cur" | jq -r .head)"
    fi
    case "$state" in MERGED) exit 0 ;; CLOSED) exit 2 ;; *) exit 1 ;; esac
  fi
  case "$state" in
    MERGED) save "$cur"; echo "PR 已 merge"; exit 0 ;;
    CLOSED) save "$cur"; echo "PR 已關閉（未 merge，視為取消或取代，不算交付成功）"; exit 2 ;;
  esac
}

evaluate
[ "$once" = 1 ] && exit 5

while true; do
  sleep "$interval"
  cur="$(retry_snapshot)" || { echo "連續讀取失敗，停止監看：$pr" >&2; exit 3; }
  evaluate
done
