#!/bin/bash
set -e

if [ "$EUID" -ne 0 ]; then
    echo "錯誤：請使用 sudo 執行此安裝腳本！"
    exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

echo "=== 1. 安裝 Fcitx5 輸入法框架與支援庫 ==="
apt-get update
# 舊版本沒有全部的 frontend（Debian 12 沒有 -all，Ubuntu 22.04 / Mint 21 也沒有 -qt6），有的才裝
frontends=()
for p in fcitx5-frontend-{all,gtk2,gtk3,gtk4,qt5,qt6}; do
  if apt-cache show "$p" >/dev/null 2>&1; then frontends+=("$p"); else echo "這個系統沒有 $p，略過"; fi
done
apt-get install -y \
  fcitx5 \
  fcitx5-config-qt \
  fcitx5-data \
  fcitx5-modules \
  im-config \
  "${frontends[@]}"

echo "=== 2. 設定預設輸入法框架為 Fcitx5 ==="
im-config -n fcitx5

echo "=== 3. 配置系統環境變數 ==="
mkdir -p /etc/environment.d
cat << 'ENV_EOF' > /etc/environment.d/99-fcitx5.conf
GTK_IM_MODULE=fcitx
QT_IM_MODULE=fcitx
XMODIFIERS=@im=fcitx
SDL_IM_MODULE=fcitx
GLFW_IM_MODULE=ibus
ENV_EOF

echo "=== 4. 配置全域桌面開機自啟動 ==="
mkdir -p /etc/xdg/autostart
install -m 644 "$SCRIPT_DIR/config/org.fcitx.Fcitx5.desktop" /etc/xdg/autostart/org.fcitx.Fcitx5.desktop

echo "Fcitx5 基礎框架安裝與自啟動配置完成！"
exit 0
