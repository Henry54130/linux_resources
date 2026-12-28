#!/usr/bin/env bash
# setup-crd-session.sh：Chrome 遠端桌面的桌面設定放在 ~/DATA/app_data/chrome-remote-desktop（由 restic 備份），
# 家目錄的 .chrome-remote-desktop-session 是捷徑。可重複執行，不需要 sudo。
#   app_data 還沒有設定：複製這個 repo 的 .chrome-remote-desktop-session 過去
#   app_data 已經有設定：沿用，不覆蓋（以後要改就改那一份）
# 不會重啟遠端桌面；連線中的桌面不受影響，下次啟動才套用。
set -uo pipefail
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/.chrome-remote-desktop-session"
LINK="${HOME:?}/.chrome-remote-desktop-session"
APP="${APP_DATA_ROOT:-$HOME/DATA/app_data}/chrome-remote-desktop"; DST="$APP/.chrome-remote-desktop-session"
die() { echo "✘ $*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || die "請用你自己的帳號跑，不要加 sudo"

if [ -s "$DST" ]; then echo "• 沿用 $DST"
else
  mkdir -p "$APP" && cp -- "$SRC" "$DST" || die "設定檔沒有複製成功"
  echo "✔ 設定檔放到 $DST"
fi
chmod 755 "$DST" || die "無法設定執行權限"   # 沒有執行權限時，會改用登入 shell 讀它
sh -n "$DST" || die "$DST 的語法有錯，沒有更動家目錄的檔案"

if [ -e "$LINK" ] && [ ! -L "$LINK" ]; then
  if ! cmp -s "$LINK" "$DST"; then
    echo "• 家目錄原本的設定和它不同（< 原本　> 現在）："; diff "$LINK" "$DST" | sed 's/^/   /'
  fi
  mkdir -p "$HOME/Downloads"; bak="$HOME/Downloads/chrome-remote-desktop-session_$(date +%Y%m%d_%H%M%S)"
  mv -- "$LINK" "$bak" || die "原本的設定沒有備份成功"
  echo "• 原本的設定備份在 $bak"
fi
ln -sfn "$DST" "$LINK" || die "捷徑沒有建好"
echo "✔ $LINK -> $DST"
