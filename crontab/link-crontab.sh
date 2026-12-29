#!/usr/bin/env bash
# link-crontab.sh：讓 ~/DATA 裡的 crontab 文字檔和系統的排程保持一樣。可重複執行。
#   ./link-crontab.sh                 自動找 ~/DATA/app_data 裡的 crontab 檔；沒有就用目前的排程建立 app_data/crontab/crontab
#   ./link-crontab.sh ~/DATA/某個檔案   指定檔案
#   ./link-crontab.sh --unlink        停止同步，目前的排程留著
# cron 不接受捷徑和硬連結（會說 CAN'T OPEN、HARD LINKS），所以改成每分鐘比對一次：
#   改了文字檔 → 一分鐘內套用；用 crontab -e 改 → 寫回文字檔；兩邊都改 → 以文字檔為準，另一份存成 crontab.conflict
# 文字檔寫錯時不會套用，原本的排程照跑，錯誤在 ~/.local/state/link-crontab/error.log。
set -uo pipefail
export LC_ALL=C.UTF-8   # cron 執行時沒有語系，固定下來才會和手動跑一樣
SELF="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)/$(basename -- "${BASH_SOURCE[0]}")"
APP="${HOME:?}/DATA/app_data"; ST="$HOME/.local/state/link-crontab"; MARK="# LINK_CRONTAB"
die() { echo "✘ $*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || die "請用你自己的帳號跑，不要加 sudo"
live() { crontab -l 2>/dev/null | grep -avF "$MARK"; }          # 系統現在的排程，不含同步那一行
load() { # 套用文字檔；成功才記成上次同步的內容
  local t rc; t="$(mktemp)"; cp "$1" "$t"; [ -z "$(tail -c1 "$t")" ] || echo >>"$t"
  { cat "$t"; echo "* * * * * \"$SELF\" --sync $MARK"; } | crontab - ; rc=$?
  [ "$rc" != 0 ] || cp "$t" "$ST/last"
  rm -f "$t"; return "$rc"
}

case "${1:-}" in
  --sync)
    F="$(cat "$ST/file")" || exit 1
    [ -f "$F" ] || exit 0                                      # DATA 不在時不動排程
    exec 9>"$ST/lock"; flock -n 9 || exit 0
    norm() { cat "$1"; [ -z "$(tail -c1 "$1")" ] || echo; }     # 沒有換行結尾也算一樣
    f=0; l=0; norm "$F" | cmp -s - "$ST/last" || f=1; live | cmp -s - "$ST/last" || l=1
    [ "$f$l" != 00 ] || { : >"$ST/error.log"; exit 0; }
    if [ "$f" = 1 ]; then
      [ "$l" = 0 ] || live >"$F.conflict"
      load "$F" 2>"$ST/error.log" && : >"$ST/error.log"
    else
      # 寫進原本的檔案，不換掉它
      live >"$ST/new" && cat "$ST/new" >"$F" && cp "$ST/new" "$ST/last"
    fi
    exit ;;
  --unlink) live | crontab - && echo "✔ 已停止同步，排程留著"; exit ;;
  -*) die "不認得的參數：$1" ;;
esac

command -v crontab >/dev/null || { sudo apt-get update -q && sudo apt-get install -y cron; } || die "cron 沒有裝成功"
if [ $# -gt 0 ]; then F="$(readlink -f -- "$1")"; [ -f "$F" ] || die "找不到 $1"
else
  [ -d "$APP" ] || die "找不到 $APP"
  mapfile -t found < <(find "$APP" -maxdepth 2 -type f \( -name 'crontab' -o -name 'crontab.txt' -o -name '*.crontab' \) 2>/dev/null)
  [ ${#found[@]} -le 1 ] || { printf '   %s\n' "${found[@]}"; die "有好幾個 crontab 檔，請指定一個：./link-crontab.sh 檔案"; }
  F="${found[0]:-}"
fi
mkdir -p "$ST"; cur="$(live)"
if [ -z "$F" ]; then
  [ -n "$cur" ] || die "$APP 裡沒有 crontab 檔，系統也沒有排程"
  F="$APP/crontab/crontab"; mkdir -p "${F%/*}"; printf '%s\n' "$cur" >"$F"; echo "• 用目前的排程建立 $F"
fi

echo "檔案：$F"
old="$(grep -av '^ *#' "$F" | grep -oE '/home/[A-Za-z0-9._-]+' | sort -u | grep -vxF "$HOME" | while read -r h; do [ -d "$h" ] || echo "$h"; done)"
if [ -n "$old" ]; then echo "- 檔案裡的 $(tr '\n' ' ' <<<"$old")不在這台電腦，會改成 $HOME"; fi
if [ -n "$cur" ] && [ "$cur" != "$(cat "$F")" ]; then
  echo "- 系統現在的排程和檔案不同（< 系統，> 檔案），會換成檔案的內容，原本的存到 $ST/before.txt："
  diff <(printf '%s\n' "$cur") "$F" | sed 's/^/    /'
fi
echo "- 之後每分鐘同步一次"
read -rp "開始嗎？[y/N] " a; [ "$a" = y ] || [ "$a" = Y ] || die "已取消，什麼都沒改"
[ -z "$cur" ] || [ "$cur" = "$(cat "$F")" ] || printf '%s\n' "$cur" >"$ST/before.txt"
for h in $old; do sed -i --follow-symlinks "s#${h//./\\.}\([/\" ]\|\$\)#$HOME\1#g" "$F"; done
printf '%s\n' "$F" >"$ST/file"
load "$F" || die "cron 不接受這個檔案，排程沒有改"
echo "✔ 連結好了。以後直接改 $F 就好"
