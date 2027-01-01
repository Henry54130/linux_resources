#!/usr/bin/env bash
# setup.sh：Chrome 遠端桌面（讓別的裝置連進這台電腦）。可重複執行，做過的步驟會跳過。
#   ./setup.sh           下載安裝 → 建立設定檔捷徑 → 登入 Google 並設定 PIN → 開機自動啟動（systemd）
#   ./setup.sh --link    只建立設定檔捷徑（還原電腦時用，不需要 sudo）
#   ./setup.sh --login   重新登入（換帳號、換電腦名稱，或網頁上的電腦被刪掉時）
# 桌面設定檔放在 ~/DATA/app_data/chrome-remote-desktop（由 restic 備份），家目錄的是捷徑。
# app_data 已經有設定就沿用；沒有才複製這個資料夾的範本。登入資料綁定這台電腦，不備份，新電腦要重新登入。
set -uo pipefail
SRC="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)/.chrome-remote-desktop-session"
LINK="${HOME:?}/.chrome-remote-desktop-session"
APP="${APP_DATA_ROOT:-$HOME/DATA/app_data}/chrome-remote-desktop"; DST="$APP/.chrome-remote-desktop-session"
START_HOST="${CRD_START_HOST:-/opt/google/chrome-remote-desktop/start-host}"
URL=https://remotedesktop.google.com/headless
die() { echo "✘ $*" >&2; exit 1; }
[ "$(id -u)" -ne 0 ] || die "請用你自己的帳號跑，不要加 sudo（需要時會自己問）"
MODE="${1:-all}"; case "$MODE" in all|--link|--login) ;; *) die "不認得的參數：$MODE" ;; esac

install_pkg() {
  echo "== 1. 安裝 =="
  if [ -x "$START_HOST" ]; then echo "✔ 已經安裝"; return; fi
  [ "$(dpkg --print-architecture)" = amd64 ] || die "Google 只提供 amd64 版本"
  local t; t="$(mktemp -d)" && chmod 755 "$t" || die "建立不了暫存資料夾"
  sudo apt-get update -q && sudo apt-get install -y curl || die "curl 沒有裝成功"
  curl -fL --progress-bar -o "$t/crd.deb" https://dl.google.com/linux/direct/chrome-remote-desktop_current_amd64.deb || die "下載失敗"
  sudo apt-get install -y "$t/crd.deb" || die "安裝失敗"
  rm -r -- "${t:?}"
  [ -x "$START_HOST" ] || die "裝完找不到 $START_HOST"
  echo "✔ 安裝好了"
}
link_config() {
  echo "== 2. 桌面設定檔 =="
  # 舊版的設定只能開 Cinnamon，在沒有 Cinnamon 的電腦上是黑畫面：原本的留一份，換成範本
  if [ -s "$DST" ] && [ ! -x /usr/bin/cinnamon-session-cinnamon2d ] && [ -x /usr/bin/startplasma-x11 ] \
     && grep -q 'exec /usr/bin/cinnamon-session' "$DST" && ! grep -q startplasma "$DST"; then
    local old; old="$DST.cinnamon_$(date +%Y%m%d_%H%M%S)"
    cp -p -- "$DST" "$old" && cp -- "$SRC" "$DST" || die "設定檔沒有換成功"
    echo "✔ 這台沒有 Cinnamon，換成可以開 KDE 的設定。原本的在 $old"
  elif [ -s "$DST" ]; then echo "• 沿用 $DST"
  else
    mkdir -p "$APP" && cp -- "$SRC" "$DST" || die "設定檔沒有複製成功"
    echo "✔ 設定檔放到 $DST"
  fi
  chmod 755 "$DST" || die "無法設定執行權限"   # 沒有執行權限時，會改用登入 shell 讀它
  sh -n "$DST" || die "$DST 的語法有錯，沒有更動家目錄的檔案"
  if [ -e "$LINK" ] && [ ! -L "$LINK" ]; then
    cmp -s "$LINK" "$DST" || { echo "• 家目錄原本的設定和它不同（< 原本　> 現在）："; diff "$LINK" "$DST" | sed 's/^/   /'; }
    mkdir -p "$HOME/Downloads"; local bak; bak="$HOME/Downloads/chrome-remote-desktop-session_$(date +%Y%m%d_%H%M%S)"
    mv -- "$LINK" "$bak" || die "原本的設定沒有備份成功"
    echo "• 原本的設定備份在 $bak"
  fi
  ln -sfn "$DST" "$LINK" || die "捷徑沒有建好"
  echo "✔ $LINK -> $DST"
  [ -x /usr/bin/cinnamon-session-cinnamon2d ] || ! grep -q 'exec /usr/bin/cinnamon' "$DST" || echo "⚠ 這台沒有 Cinnamon 桌面，要改 $DST 最後一行，不然會是黑畫面"
}
login() {
  echo "== 3. 登入 =="
  if [ "$MODE" != --login ] && compgen -G "$HOME/.config/chrome-remote-desktop/host#*.json" >/dev/null; then
    echo "✔ 這台已經登入過。要重新登入：./setup.sh --login"; return
  fi
  [ -t 0 ] || [ -n "${CRD_TEST:-}" ] || die "登入要在終端機裡執行"
  echo "1. 用瀏覽器打開：$URL"
  echo "2. 登入 Google 帳號，按「開始」→「下一步」→「授權」"
  echo "3. 複製「Debian Linux」那一行指令，貼到下面，按 Enter"
  [ -z "${DISPLAY:-}" ] || xdg-open "$URL" >/dev/null 2>&1 &
  local line code name
  read -rsp "貼上（畫面不會顯示）：" line; echo
  # 只取出授權碼，不執行貼上的內容
  code="$(sed -nE "s/.*--code=[\"']?([A-Za-z0-9_\/.-]+).*/\1/p" <<<"$line")"; unset line
  [ -n "$code" ] || die "裡面找不到 --code=，請整行複製，再跑一次"
  read -rp "這台電腦在網頁上顯示的名稱 [$(hostname)]：" name; name="${name:-$(hostname)}"
  echo "接著會請你設定 PIN（至少 6 個數字，連線時要輸入）"
  DISPLAY='' "$START_HOST" --code="$code" --redirect-url="https://remotedesktop.google.com/_/oauthredirect" --name="$name" \
    || die "登入失敗。授權碼只能用一次，而且幾分鐘就過期，請重新複製再跑：./setup.sh --login"
  echo "✔ 登入好了。從別的裝置連線：https://remotedesktop.google.com/access"
}
service() {
  echo "== 4. 開機自動啟動 =="
  # 服務檔由 Google 的套件提供，登入時通常已經啟用；沒有才補上。正在跑的不重啟，才不會斷線
  local u; u="chrome-remote-desktop@$(id -un).service"
  if ! id -nG "$(id -un)" | grep -qw chrome-remote-desktop; then
    { getent group chrome-remote-desktop >/dev/null || sudo groupadd chrome-remote-desktop; } && sudo usermod -aG chrome-remote-desktop "$(id -un)" || die "無法加入 chrome-remote-desktop 群組"
  fi
  systemctl is-enabled -q "$u" 2>/dev/null || sudo systemctl enable "$u" || die "無法設定開機啟動"
  systemctl is-active -q "$u" || sudo systemctl start "$u" || die "服務沒有啟動，看原因：journalctl -u $u"
  echo "✔ $u 已啟用，正在執行"
}
case "$MODE" in
  --link) link_config ;;
  --login) [ -x "$START_HOST" ] || die "還沒安裝，請先跑 ./setup.sh"; login; echo; service ;;
  all) install_pkg; echo; link_config; echo; login; echo; service ;;
esac
