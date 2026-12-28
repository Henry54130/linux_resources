# Chrome 遠端桌面

讓別的裝置用 Google 帳號連進這台電腦。

```bash
./setup.sh           # 下載安裝、建立設定檔捷徑、登入
./setup.sh --link    # 只建立捷徑
./setup.sh --login   # 重新登入
```

桌面設定檔的正本在 `~/DATA/app_data/chrome-remote-desktop/`，家目錄的 `.chrome-remote-desktop-session` 是捷徑。這裡的是範本，只在正本不存在時使用。改完正本後，重啟才會生效，會中斷目前的遠端連線：

```bash
sudo systemctl restart chrome-remote-desktop@$USER
```
