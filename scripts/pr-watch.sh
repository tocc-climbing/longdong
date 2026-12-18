#!/usr/bin/env bash
# 輪詢 PR 變化；只用 gh，不呼叫模型。有變化就印出並退出。
# 用法：scripts/pr-watch.sh <PR 編號或網址> [間隔秒數，預設 300]
# 退出碼：0 = 已 merge；1 = 有變化需處理；2 = 已關閉未 merge 或用法錯誤。
set -u
pr="${1:-}"
interval="${2:-300}"
[ -n "$pr" ] || { echo "用法：$0 <PR> [間隔秒數]" >&2; exit 2; }

snapshot() {
  gh pr view "$pr" --json state,labels,comments,reviews,statusCheckRollup,mergeable,isDraft \
    --jq '{
      state, isDraft, mergeable,
      labels: [.labels[].name] | sort,
      comments: (.comments | length),
      reviews: (.reviews | length),
      checks: [.statusCheckRollup[]? | {n: (.name // .context), s: (.conclusion // .status // .state)}] | sort_by(.n)
    }' 2>/dev/null
}

prev="$(snapshot)" || true
[ -n "$prev" ] || { echo "讀不到 PR：$pr（gh 未登入或編號錯誤）" >&2; exit 2; }
echo "開始監看 $pr，每 ${interval} 秒一次"
echo "$prev"

while true; do
  sleep "$interval"
  cur="$(snapshot)" || true
  [ -n "$cur" ] || continue   # 暫時連不上就下一輪再試
  state="$(echo "$cur" | jq -r .state)"
  if [ "$state" = "MERGED" ]; then echo "PR 已 merge"; exit 0; fi
  if [ "$state" = "CLOSED" ]; then echo "PR 已關閉（未 merge）"; exit 2; fi
  if [ "$cur" != "$prev" ]; then
    echo "PR 有變化："
    echo "前：$prev"
    echo "後：$cur"
    echo "最新留言："
    gh pr view "$pr" --json comments --jq '.comments[-3:][] | "- \(.author.login)：\(.body)"'
    exit 1
  fi
done
