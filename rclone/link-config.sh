#!/usr/bin/env bash
# link-config.sh：rclone 的登入設定放在 ~/DATA/app_data/rclone（由 restic 加密備份），~/.config/rclone 是捷徑。可重複執行。
#   第一次：把 ~/.config/rclone 整個搬過去，再建捷徑
#   新電腦：還原 ~/DATA 後跑一次，接回捷徑，不用重新登入
# 連結的是資料夾，不是檔案：rclone 更新登入時會換掉 rclone.conf 這個檔案。正在跑的掛載不受影響。
set -uo pipefail
SRC="${HOME:?}/.config/rclone"; DST="${APP_DATA_ROOT:-$HOME/DATA/app_data}/rclone"
die() { echo "✘ $*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || die "請用你自己的帳號跑，不要加 sudo"

if [ -L "$SRC" ]; then
  [ "$(readlink -f "$SRC")" = "$(readlink -f "$DST")" ] && [ -f "$DST/rclone.conf" ] && { echo "✔ rclone 設定已經在 $DST"; exit 0; }
  [ -d "$DST" ] || die "$SRC 是捷徑，但連到的不是 $DST"
elif [ -e "$SRC" ]; then
  if [ -f "$SRC/rclone.conf" ] && [ -f "$DST/rclone.conf" ]; then die "$SRC 和 $DST 都有設定，沒有更動。請先決定留哪一份"; fi
  if [ -f "$SRC/rclone.conf" ]; then
    [ -d "$(dirname "$DST")" ] || die "找不到 $(dirname "$DST")"
    [ ! -e "$DST" ] || rmdir "$DST" 2>/dev/null || die "$DST 已經有其他檔案，沒有更動"
    # 同一顆硬碟上是改名，不會有搬一半的狀態
    mv -T "$SRC" "$DST" || die "搬移失敗"
    ln -s "$DST" "$SRC" || { mv -T "$DST" "$SRC"; die "捷徑沒有建好，已搬回原位"; }
    chmod 700 "$DST"; chmod 600 "$DST/rclone.conf"
    echo "✔ 已搬到 $DST，$SRC 改成捷徑"; exit 0
  fi
  rmdir "$SRC" 2>/dev/null || die "$SRC 裡有檔案但沒有 rclone.conf，沒有更動"
fi
[ -f "$DST/rclone.conf" ] || die "還沒有 rclone 設定，請先執行 setup-*.sh"
mkdir -p "$(dirname "$SRC")" && ln -sfn "$DST" "$SRC" || die "捷徑沒有建好"
chmod 700 "$DST"; chmod 600 "$DST/rclone.conf"
echo "✔ 接回 $SRC -> $DST"
