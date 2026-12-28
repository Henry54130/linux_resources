#!/bin/bash
set -e

echo "=================================================="
echo "      開始安裝 Chrome 遠端桌面 (Host 端)          "
echo "=================================================="

# 1. 更新並安裝 wget 與相關工具
echo "👉 1. 更新套件清單並安裝基礎工具..."
sudo apt update
sudo apt install -y wget curl

# 2. 下載並安裝 Chrome 遠端桌面 官方 .deb 包
echo "👉 2. 下載 Chrome 遠端桌面 安裝包..."
TEMP_DEB=$(mktemp)
wget -O "$TEMP_DEB" https://dl.google.com/linux/direct/chrome-remote-desktop_current_amd64.deb

echo "👉 3. 安裝 Chrome 遠端桌面 套件..."
sudo apt install -y "$TEMP_DEB"
rm -f "$TEMP_DEB"

# 3. 建立群組並將目前用戶加入群組中
echo "👉 4. 設定權限群組..."
if ! getent group chrome-remote-desktop > /dev/null; then
    sudo groupadd chrome-remote-desktop
fi
sudo usermod -a -G chrome-remote-desktop "$USER"
echo "✅ 已將用戶 $USER 加入 chrome-remote-desktop 群組"

# 4. 桌面設定檔放在 ~/DATA/app_data，家目錄是捷徑；已有的設定沿用
echo "👉 5. 接回桌面會話設定檔..."
"$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/setup-crd-session.sh"

echo "=================================================="
echo "🎉 Chrome 遠端桌面安裝與基本設定完成！"
echo ""
echo "👉 接下來請進行以下手續來啟動遠端存取："
echo "1. 使用「本機瀏覽器」打開網頁："
echo "   https://remotedesktop.google.com/headless"
echo "2. 登入你的 Google 帳號，並點選「設定另一台電腦」開始。"
echo "3. 依據網頁提示點選下方的「複製」按鈕取得一串以 'DISPLAY=...' 開頭的 Debian Linux 設定指令。"
echo "4. 將複製的指令貼到「本機終端機」中執行，並設定 6 位數的 PIN 碼即可！"
echo "=================================================="
