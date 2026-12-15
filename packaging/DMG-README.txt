Velxio 桌面版 — 安装说明
========================

系统要求
--------
- macOS 26 (Tahoe) 或更新
- Intel x86_64 Mac；Apple Silicon 需要 Rosetta 2

安装
----
1. 把 Velxio 拖到 Applications（应用程序）文件夹。
2. 首次打开如果被系统拦截（"Apple 无法验证..."）：
   - 打开 系统设置 → 隐私与安全性，点 "仍要打开"；或
   - 在终端执行（必须先拷贝到 Applications，DMG 本身是只读的）：
       xattr -dr com.apple.quarantine /Applications/Velxio.app
3. 启动后等几秒，内置后端会自动就绪。

工具链：不内置，按需下载
------------------------
这个包只带运行环境（前端、Python 后端、QEMU 仿真库），编译用的
Arduino core 在第一次使用对应板子时联网下载：

- AVR（Uno / Nano / Mega）：首次编译时下载
- STM32（Blue Pill / Black Pill / F4）：首次编译时下载
- RP2040 / Pico、ATtiny85：首次编译时下载

下载位置是 arduino-cli 的默认数据目录（macOS：
~/Library/Arduino15），只下一次，之后离线可用。

ESP32：首次编译时自动安装
--------------------------
ESP32 / ESP32-S3 / ESP32-C3 不预装。第一次编译 ESP 程序时，App 会
自动下载并安装 ESP-IDF 5.5.4 + arduino-esp32 3.3.10（约 4 GB）到：

  ~/Library/Application Support/Velxio/esp/

进度会显示在编译卡片的进度条上。安装只需要一次，之后离线可用。
国内直连 GitHub / Espressif 较慢，建议开代理（App 会自动识别
HTTP 代理端口，或用 VELXIO_HTTP_PROXY 指定）。

注意
----
- 第一次编译某块板需要联网；之后离线可用。
- 这个 App 没有开发者签名/公证，按上面的步骤放行即可。
- 磁盘占用：App 约 0.4 GB；core 和编译缓存按需另算。

卸载
----
删除 Velxio.app，并删除以下目录：
  ~/Library/Application Support/Velxio
  ~/Library/Caches/Velxio
  ~/Library/Logs/Velxio
（~/Library/Arduino15 是 arduino-cli 的公共目录，可能还有别的工具在用，按需保留）

License: AGPLv3 — 源码与许可见项目仓库。
