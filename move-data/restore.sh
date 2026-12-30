#!/usr/bin/env bash
# restore.sh：在新電腦上把 USB 裡的打包檔解開成 ~/DATA。由 pack.py 放進 USB，和打包檔在同一個資料夾。
#   bash /media/…/DATA-日期-時間/restore.sh
# 先檢查打包檔完整，再解開；擁有者用編號還原。已經有 ~/DATA 就停下，不會覆蓋。最後問要不要接著安裝 docker。
set -uo pipefail
HERE="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
SELF="$HERE/$(basename -- "${BASH_SOURCE[0]}")"
die() { printf '\n✘ %s\n' "$*" >&2; exit 1; }
yes() { local a; read -rp "$1" a; [ "$a" = y ] || [ "$a" = Y ]; }
info() { sed -n "s/^$1=\([0-9]*\)\$/\1/p" "$HERE/info.txt"; }
gb() { awk -v b="$1" 'BEGIN{printf "%.1f GB", b/1e9}'; }
show() { [ ! -t 1 ] || printf '\r\033[K%s' "$*"; }

# ---------- 用 root 跑的部分：檢查、解開 ----------
if [ "${1:-}" = --extract ]; then
  DST="$2"; TMP="$DST-restoring"; TAR_BYTES="$(info tar_bytes)"
  total="$(cd "$HERE" && sed 's/^[0-9a-f]*  //' SHA256SUMS | xargs -d '\n' stat -c %s -- | awk '{s+=$1}END{printf "%d", s}')" || die "打包檔少了幾個"
  parts=(); base=0; sum="$(mktemp)"; trap 'rm -f "$sum"' EXIT
  while read -r want p; do
    sha256sum <"$HERE/$p" >"$sum" & pid=$!
    while kill -0 "$pid" 2>/dev/null; do
      pos="$(awk '/^pos/{print $2}' "/proc/$pid/fdinfo/0" 2>/dev/null)"
      show "… 檢查打包檔：$(((base + ${pos:-0}) * 100 / (total + 1)))%"; sleep 0.3
    done
    wait "$pid" || die "$p 讀不出來，USB 可能壞了。什麼都沒還原"
    [ "$(cut -d' ' -f1 "$sum")" = "$want" ] || die "$p 壞了，和打包時不一樣。什麼都沒還原。換另一份打包檔，或回舊電腦重新打包"
    base=$((base + $(stat -c %s "$HERE/$p"))); parts+=("$HERE/$p")
  done <"$HERE/SHA256SUMS"
  [ ${#parts[@]} -gt 0 ] || die "SHA256SUMS 是空的"
  show ""; echo "✔ 打包檔完整"

  mkdir -m 700 "$TMP" || die "沒辦法建立 $TMP"
  tick=(); [ ! -t 1 ] || tick=(--checkpoint=5000 --checkpoint-action="exec=printf '\r\033[K… 解開：%d%%' \$((TAR_CHECKPOINT * 1024000 / ($TAR_BYTES + 1)))")
  cat -- "${parts[@]}" | zstd -dcq | LC_ALL=C.UTF-8 tar --extract -f - -C "$TMP" --preserve-permissions --same-owner --numeric-owner --warning=no-timestamp \
    --acls --xattrs --xattrs-include='*' "${tick[@]}" || die "解開到一半失敗，看上面的訊息。沒完成的留在 $TMP，再跑一次會先問要不要刪掉"
  show ""; echo "… 等資料寫進硬碟"; sync -f "$TMP" || die "寫入硬碟失敗"
  # -T -n：中途有人建立了 DATA 也不會覆蓋
  mv -nT "$TMP" "$DST"; [ ! -e "$TMP" ] || die "$DST 已經存在，解開的內容留在 $TMP"
  exit 0
fi

# ---------- 用你的帳號跑的部分 ----------
[ "$(id -u)" -ne 0 ] || die "請用你自己的帳號跑，不要加 sudo"
DST="${HOME:?}/DATA"; TMP="$DST-restoring"
[ -f "$HERE/SHA256SUMS" ] && [ -f "$HERE/info.txt" ] || die "$HERE 裡沒有完整的打包檔"
[ ! -e "$DST" ] && [ ! -L "$DST" ] || die "已經有 $DST，沒有更動。要重新還原就先把它改名"
FILES="$(info files)"; BYTES="$(info bytes)"; OWNER="$(info uid)"
[ -n "$FILES" ] && [ -n "$BYTES" ] && [ -n "$OWNER" ] && [ -n "$(info tar_bytes)" ] || die "info.txt 壞了"

echo "打包檔：$HERE"
echo "還原到：$DST（$FILES 個，$(gb "$BYTES")）"
FREE="$(df -B1 --output=avail "$HOME" | tail -1)"
[ "$FREE" -gt $((BYTES + FILES * 4096)) ] || die "空間不夠，只剩 $(gb "$FREE")"
[ "$OWNER" = "$(id -u)" ] || echo "⚠ 舊電腦的帳號編號是 $OWNER，這個帳號是 $(id -u)。擁有者照編號還原，DATA 會不屬於你。請改用編號 $OWNER 的帳號（安裝系統時的第一個帳號通常是 1000）"
echo "需要 sudo：還原擁有者和權限，缺少 zstd 時安裝"
yes "開始嗎？[y/N] " || die "已取消，什麼都沒改"
if [ -e "$TMP" ]; then
  yes "上次還原到一半，留下 $TMP。刪掉重來嗎？[y/N] " || die "已取消"
  sudo rm -rf --one-file-system -- "$TMP" || die "刪不掉 $TMP"
fi
command -v zstd >/dev/null || { echo "… 安裝 zstd"; sudo apt-get update -q >/dev/null; sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q zstd >/dev/null; } || die "zstd 沒有裝成功，請先連上網路"
sudo bash "$SELF" --extract "$DST"; rc=$?
[ "$rc" -le 128 ] || die "已中斷，還沒有還原。再跑一次就會重來"
[ "$rc" = 0 ] || exit 1
echo "✔ 還原好了：$DST"

# ---------- 接著安裝 docker ----------
CODE="$HOME/code/docker"
repo="$(find "$DST/app_data/docker/gitea/data/gitea/git/repositories" -mindepth 2 -maxdepth 2 -name docker.git 2>/dev/null | head -1)"
if [ -z "$repo" ] && [ ! -d "$CODE" ]; then echo "• DATA 裡沒有 docker 專案，到這裡結束"; exit 0; fi
if ! yes "接著取出 docker 專案到 $CODE 並執行 setup.sh 嗎？[y/N] "; then
  echo "之後要做：git clone $repo $CODE && $CODE/setup.sh"; exit 0
fi
command -v git >/dev/null || sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q git >/dev/null || die "git 沒有裝成功"
if [ ! -d "$CODE" ]; then mkdir -p "${CODE%/*}" && git clone -q "$repo" "$CODE" || die "docker 專案取不出來"; fi
"$CODE/setup.sh" || die "docker 的 setup.sh 沒有完成，看上面的訊息。DATA 已經還原好，修好後直接再跑 $CODE/setup.sh"
