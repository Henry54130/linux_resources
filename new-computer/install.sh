#!/usr/bin/env bash
# install.sh：新的 Debian 13 電腦裝桌面和常用程式。用自己的帳號跑，不要加 sudo。可重複執行。
# 一個裝不起來時，其他的照裝，最後列出失敗的並回傳 1。每一步的詳細輸出在 log。
# Tailscale 在重裝步驟一開始就要裝，這裡會認出已經裝好的。Docker CE 由 docker 專案的 setup.sh 裝，不在這裡。
#   ./install.sh            全部
#   ./install.sh tailscale  只裝指定的幾項（名稱見最下面）
set -uo pipefail
REPO="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd)"
die() { echo "✘ $*" >&2; exit 1; }

APT_PACKAGES=(openssh-server git tmux vim zoxide nvtop btop lm-sensors tree du-dust ffmpeg python3-poetry
  flameshot copyq okular libreoffice kitty restic remmina pandoc flatpak libvirt-daemon-system virt-manager)
FLATPAKS=(md.obsidian.Obsidian org.jellyfin.JellyfinDesktop org.jeffvli.feishin io.gitlab.news_flash.NewsFlash
  net.nokyan.Resources org.localsend.localsend_app)

[ "$(id -u)" -ne 0 ] || die "請用你自己的帳號跑，不要加 sudo（需要時會自己問）"
. /etc/os-release
[ "${ID:-}" = debian ] && [ "${VERSION_CODENAME:-}" = trixie ] || die "這支只給 Debian 13，這台是 ${PRETTY_NAME:-不明}"
command -v sudo >/dev/null || die "沒有 sudo。安裝 Debian 時設了 root 密碼就會這樣：跑 su - 之後 apt install sudo && adduser $(id -un) sudo，再登出登入"
echo "安裝軟體需要 sudo。"
sudo -v || die "sudo 沒有通過"
while sleep 50; do sudo -n -v 2>/dev/null || break; done &   # 安裝很久，不要中途再問密碼
KEEPALIVE=$!
TMP="$(mktemp -d)" || die "建立不了暫存資料夾"
trap 'kill "$KEEPALIVE" 2>/dev/null; rm -rf -- "${TMP:?}"' EXIT
chmod 755 "$TMP"   # apt 用另一個帳號讀下載的 .deb
LOG="$HOME/new-computer-install_$(date +%Y%m%d_%H%M%S).log"
FAILED=() TODO=()

apt_get() { sudo env DEBIAN_FRONTEND=noninteractive apt-get -o DPkg::Lock::Timeout=600 "$@"; }
installed() { dpkg-query -W -f='${Status}' "$1" 2>/dev/null | grep -q 'ok installed'; }
apt_one() { installed "$1" || apt_get install -y "$1"; }
get() { curl -fL --retry 3 --connect-timeout 30 -sS -o "$2" "$1"; }

# step 名稱 函式 [參數]：失敗只記下來，繼續下一項。函式在子殼裡跑，set -e 讓中間任何一行失敗就算失敗
step() {
  local name="$1" rc; shift
  printf '== %s ... ' "$name"
  echo "===== $name =====" >>"$LOG"
  (set -e; "$@") >>"$LOG" 2>&1 </dev/null; rc=$?
  if [ "$rc" = 0 ]; then echo "✔"; else echo "✘"; FAILED+=("$name"); fi
}

# 加官方套件來源：金鑰和來源檔都下載成功才放進系統；apt 讀不到就拿掉，不讓它卡住之後的安裝
add_repo() { # 金鑰網址 金鑰位置 來源檔位置 來源檔網址
  get "$1" "$TMP/key"; get "$4" "$TMP/list"
  put_repo "$2" "$3"
}
put_repo() { # 金鑰位置 來源檔位置（內容在 $TMP/key、$TMP/list）
  sudo install -D -m 644 "$TMP/key" "$1"
  sudo install -D -m 644 "$TMP/list" "$2"
  if ! apt_get update -o APT::Update::Error-Mode=any; then
    sudo rm -f -- "$2"; apt_get update || true; return 1
  fi
}

prereqs() { apt_get update; for p in ca-certificates curl gpg xz-utils; do apt_one "$p"; done; }
kde() { apt_one kde-plasma-desktop; }
input_method() { # 參數:子腳本 裝好的依據
  [ -e "$2" ] && { echo "已經裝過"; return 0; }
  sudo env DEBIAN_FRONTEND=noninteractive bash "$REPO/input-method/$1"
}
# 裝好後清單裡只有英文鍵盤，KDE 的 Wayland 也要由 KWin 啟動 fcitx5。只補沒設定過的，自己調過的不改
input_config() {
  local conf="${XDG_CONFIG_HOME:-$HOME/.config}" p d=/usr/share/applications/org.fcitx.Fcitx5.desktop
  p="$conf/fcitx5/profile"
  if [ -e "$p" ] && { grep -qx 'Name=mcbopomofo' "$p" || grep '^Name=' "$p" | grep -qvxE 'Name=(keyboard-us|Default|預設)'; }; then
    echo "輸入法清單已經設定過，保留"
  else
    if pgrep -u "$(id -u)" -x fcitx5 >/dev/null; then fcitx5-remote -e; sleep 2; fi   # 開著的話，結束時會蓋掉剛寫的檔案
    mkdir -p "$conf/fcitx5"
    { printf '[Groups/0]\nName=預設\nDefault Layout=us\nDefaultIM=mcbopomofo\n'
      local i=0 n; for n in keyboard-us mcbopomofo pinyin; do printf '\n[Groups/0/Items/%s]\nName=%s\nLayout=\n' "$i" "$n"; i=$((i + 1)); done
      printf '\n[GroupOrder]\n0=預設\n'; } >"$p"
  fi
  if command -v kwriteconfig6 >/dev/null && [ -z "$(kreadconfig6 --file kwinrc --group Wayland --key InputMethod)" ]; then
    kwriteconfig6 --file kwinrc --group Wayland --key InputMethod "$d"
  fi
}
brave() {
  installed brave-browser && return 0
  [ -e /etc/apt/sources.list.d/brave-browser-release.sources ] || add_repo \
    https://brave-browser-apt-release.s3.brave.com/brave-browser-archive-keyring.gpg /usr/share/keyrings/brave-browser-archive-keyring.gpg \
    /etc/apt/sources.list.d/brave-browser-release.sources https://brave-browser-apt-release.s3.brave.com/brave-browser.sources
  apt_one brave-browser
}
vscodium() {
  installed codium && return 0
  if [ ! -e /etc/apt/sources.list.d/vscodium.sources ]; then
    get https://gitlab.com/paulcarroty/vscodium-deb-rpm-repo/raw/master/pub.gpg "$TMP/pub.gpg"
    gpg --batch --yes --dearmor -o "$TMP/key" "$TMP/pub.gpg"
    printf 'Types: deb\nURIs: https://download.vscodium.com/debs\nSuites: vscodium\nComponents: main\nArchitectures: amd64 arm64\nSigned-by: /usr/share/keyrings/vscodium-archive-keyring.gpg\n' >"$TMP/list"
    put_repo /usr/share/keyrings/vscodium-archive-keyring.gpg /etc/apt/sources.list.d/vscodium.sources
  fi
  apt_one codium
}
tailscale_pkg() {
  installed tailscale && return 0
  [ -e /etc/apt/sources.list.d/tailscale.list ] || add_repo \
    https://pkgs.tailscale.com/stable/debian/trixie.noarmor.gpg /usr/share/keyrings/tailscale-archive-keyring.gpg \
    /etc/apt/sources.list.d/tailscale.list https://pkgs.tailscale.com/stable/debian/trixie.tailscale-keyring.list
  apt_one tailscale
}
flathub() { sudo flatpak remote-add --system --if-not-exists flathub https://dl.flathub.org/repo/flathub.flatpakrepo; }
flatpak_one() { flatpak info --system "$1" >/dev/null 2>&1 || sudo flatpak install --system -y --noninteractive flathub "$1"; }
rclone_pkg() { # Debian 內建的版本太舊，裝官方的 .deb
  apt_one fuse3
  local m; m="$(dpkg-query -W -f='${Maintainer}' rclone 2>/dev/null || true)"
  if command -v rclone >/dev/null && [[ "${m,,}" != *debian* ]]; then return 0; fi   # 已經是官方版
  local v; v="$(curl -fsS --retry 3 https://downloads.rclone.org/version.txt | awk '{print $2}')"
  [[ "$v" =~ ^v[0-9.]+$ ]]
  get "https://downloads.rclone.org/$v/rclone-$v-linux-amd64.deb" "$TMP/rclone-$v-linux-amd64.deb"
  get "https://downloads.rclone.org/$v/SHA256SUMS" "$TMP/sums"
  (cd "$TMP" && grep " rclone-$v-linux-amd64.deb\$" sums | sha256sum -c -)
  chmod 644 "$TMP"/*.deb
  apt_get install -y "$TMP/rclone-$v-linux-amd64.deb"
}
ytdlp() { # Debian 內建的太舊。要更新：sudo yt-dlp -U
  [ -x /usr/local/bin/yt-dlp ] && return 0
  local base=https://github.com/yt-dlp/yt-dlp/releases/latest/download
  get "$base/yt-dlp" "$TMP/yt-dlp"; get "$base/SHA2-256SUMS" "$TMP/ytsums"
  (cd "$TMP" && grep ' yt-dlp$' ytsums | sha256sum -c -)
  sudo install -m 755 "$TMP/yt-dlp" /usr/local/bin/yt-dlp
}
zotero() { # 官網的壓縮檔，放 ~/Apps/Zotero，它自己會更新
  local dir="$HOME/Apps/Zotero"
  if [ ! -x "$dir/zotero" ]; then
    [ ! -e "$dir" ] || { echo "$dir 已經存在但沒有 zotero，沒有更動"; return 1; }
    get "https://www.zotero.org/download/client/dl?channel=release&platform=linux-x86_64" "$TMP/zotero.tar.xz"
    mkdir "$TMP/z"; tar -xf "$TMP/zotero.tar.xz" -C "$TMP/z" --strip-components=1
    test -x "$TMP/z/zotero"
    mkdir -p "$HOME/Apps"; mv "$TMP/z" "$dir"
  fi
  "$dir/set_launcher_icon"
  mkdir -p "$HOME/.local/share/applications"
  ln -sfn "$dir/zotero.desktop" "$HOME/.local/share/applications/zotero.desktop"
}

# Chrome 遠端桌面要貼授權碼和設 PIN，所以不收進 log、放最後跑
crd() {
  echo "== Chrome 遠端桌面"
  if [ ! -t 0 ]; then echo "✘ 不在終端機裡，沒辦法登入"; FAILED+=("Chrome 遠端桌面"); return; fi
  if bash "$REPO/chrome-remote-desktop/setup.sh"; then echo "✔"
  else FAILED+=("Chrome 遠端桌面"); TODO+=("Chrome 遠端桌面之後單獨跑：$REPO/chrome-remote-desktop/setup.sh"); fi
}

ALL=(kde input apt brave vscodium tailscale flatpak rclone yt-dlp zotero crd)
[ $# -gt 0 ] && WANT=("$@") || WANT=("${ALL[@]}")
for w in "${WANT[@]}"; do [[ " ${ALL[*]} " == *" $w "* ]] || die "不認得「$w」，可以用的：${ALL[*]}"; done
want() { [[ " ${WANT[*]} " == *" $1 "* ]]; }

echo "詳細輸出：$LOG"
step "準備下載工具" prereqs
want kde && step "KDE Plasma 桌面" kde
if want input; then
  step "輸入法框架 fcitx5" input_method install-fcitx5.sh /etc/xdg/autostart/org.fcitx.Fcitx5.desktop
  step "小麥注音（要編譯）" input_method install-mcbopomofo.sh /usr/share/fcitx5/addon/mcbopomofo.conf
  step "拼音" input_method install-pinyin.sh /usr/share/fcitx5/addon/pinyin.conf
  step "加進輸入法清單" input_config
fi
if want apt; then for p in "${APT_PACKAGES[@]}"; do step "$p" apt_one "$p"; done; fi
want brave && step "Brave" brave
want vscodium && step "VSCodium" vscodium
want tailscale && step "Tailscale" tailscale_pkg
if want flatpak; then
  step "flatpak" apt_one flatpak
  step "Flathub 來源" flathub
  for f in "${FLATPAKS[@]}"; do step "$f" flatpak_one "$f"; done
fi
want rclone && step "rclone（官方版）" rclone_pkg
want yt-dlp && step "yt-dlp" ytdlp
want zotero && step "Zotero" zotero
want crd && crd

echo
[ ${#TODO[@]} = 0 ] || printf '要你做：%s\n' "${TODO[@]}"
if [ ${#FAILED[@]} -gt 0 ]; then
  echo "✘ 沒有全部裝好，失敗 ${#FAILED[@]} 項："; printf '   - %s\n' "${FAILED[@]}"
  echo "   原因看 $LOG，處理後再跑一次（裝好的會跳過）"; exit 1
fi
echo "✔ 全部裝好了。重開機後在登入畫面進 KDE，輸入法才會生效。"
