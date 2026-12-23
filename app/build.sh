#!/bin/bash
# 编译 FanControl.app（原生壳 + Web UI）
set -e
cd "$(dirname "$0")"

APP=build/FanControl.app
/bin/rm -rf build
mkdir -p "$APP/Contents/MacOS" "$APP/Contents/Resources"

clang++ -O2 -std=c++17 -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
    -c alienfx/AlienFX_SDK.cpp -o build/AlienFX_SDK.o
clang++ -O2 -std=c++17 -fobjc-arc -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
    -c alienfx/AlienFX_Bridge.mm -o build/AlienFX_Bridge.o

clang -O2 -fobjc-arc -Wall -Wno-unused-parameter -Wno-deprecated-declarations \
    -o "$APP/Contents/MacOS/FanControl" \
    main.m AppDelegate.m AFBridge.m SysMonitor.m PerfPopoverView.m curve.m curveview.m afclient.c \
    AFXController.m alienfx/ScreenStateObserver.m \
    build/AlienFX_SDK.o build/AlienFX_Bridge.o \
    -lc++ -framework Cocoa -framework IOKit -framework WebKit -framework Carbon -framework ApplicationServices

/bin/cp Info.plist "$APP/Contents/Info.plist"
plutil -lint "$APP/Contents/Info.plist" >/dev/null

# 打包 Web 资源（HTML/CSS/JS/字体）
/bin/cp -R web "$APP/Contents/Resources/web"

# 应用图标
/bin/cp FanControl.icns "$APP/Contents/Resources/FanControl.icns"

# 临时自签名（保证 macOS TCC 输入监控 / 辅助功能权限绑定稳定）
codesign --force --deep --sign - "$APP"

echo "完成：$APP"
file "$APP/Contents/MacOS/FanControl"
ls -l "$APP/Contents/MacOS/FanControl"
echo "Web 资源：$(find "$APP/Contents/Resources/web" -type f | wc -l | tr -d ' ') 个文件"
