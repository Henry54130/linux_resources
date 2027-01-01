# 新電腦要裝的程式

Debian 13。裝 KDE Plasma、輸入法（小麥注音加拼音）和常用程式，清單在 `install.sh` 裡。

```bash
git clone https://github.com/Henry54130/linux_resources.git ~/code/linux_resources
~/code/linux_resources/new-computer/install.sh
```

- 用自己的帳號跑，不要加 sudo
- 可以重跑，裝好的會跳過。有裝不起來的，其他照裝，最後列出來
- 最後裝 Chrome 遠端桌面時要貼授權碼和設 PIN
- 裝完重開機，在登入畫面進 KDE
- Docker CE 不在這裡裝，由 docker 專案的 `setup.sh` 裝
- 顯示卡驅動不在這裡裝
