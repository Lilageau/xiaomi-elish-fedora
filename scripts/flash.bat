@echo off
chcp 65001 >nul
setlocal enabledelayedexpansion

set "BASE=%~dp0.."
set "FASTBOOT=%~dp0..\tools\windows\fastboot.exe"
set "IMGDIR=%~dp0..\images"

REM 期望 sha256（与 docs/安装指南.md 保持一致）
set "UB_SHA=fe8ef7d340306b608059f3fcb07d3f9793b256479a01abf6e61daaa15c2f3968"
set "CSOT_SHA=fea74fd50bd09727d7f8c1db76fbf598116cba637a76de597984cd2ff77988c0"
set "BOE_SHA=d98758a6462fb050a71307f086bd3fcc10c35b0b5036857de237fd2d2aef9725"
set "ROOTFS_SHA=31940b062cb9f8414e3abc90580f6304be10d25d3be911a90c657e9e1dd5e186"

echo.
echo ============================================================
echo   小米平板5 Pro (elish) - Linux 刷机工具
echo ============================================================
echo.

if not exist "%FASTBOOT%" (
    echo [错误] 找不到 fastboot.exe: %FASTBOOT%
    echo        请确认已解压完整发布包，tools\windows\fastboot.exe 存在。
    pause
    exit /b 1
)

echo [1/7] 检测设备（Fastboot 模式）...
"%FASTBOOT%" getvar product >nul 2>&1
if errorlevel 1 (
    echo [错误] 未检测到 Fastboot 设备，请确认：
    echo       1. 平板已重启到 Fastboot（分区完成后执行 adb reboot bootloader）；
    echo       2. 数据线已连接，驱动已装好。
    echo.
    echo 当前已连接设备：
    "%FASTBOOT%" devices
    pause
    exit /b 1
)

echo [2/7] 选择面板型号（决定刷哪个 esp 镜像）...
echo.
echo     CSOT 华星光电  -> 输入 csot
echo     BOE  京东方    -> 输入 boe
echo.
echo     如何确认面板？分区前在 recovery 的 adb shell 里执行
echo     cat /proc/cmdline，看 msm_drm.dsi_display0 的值：
echo       含 k81_42_02_0a = CSOT；含 k81_35_02_0b = BOE。
echo.
set /p PANEL=请输入面板 (csot / boe): 

if /i "%PANEL%"=="csot" (
    set "ESP=%IMGDIR%\esp-csot.img"
    set "ESP_SHA=%CSOT_SHA%"
) else if /i "%PANEL%"=="boe" (
    set "ESP=%IMGDIR%\esp-boe.img"
    set "ESP_SHA=%BOE_SHA%"
) else (
    echo [错误] 输入无效，请输入 csot 或 boe。
    pause
    exit /b 1
)

set "UBOOT=%IMGDIR%\u-boot.img"
set "ROOTFS=%IMGDIR%\rootfs.img"

echo.
echo [3/7] 校验镜像 sha256（务必全部 OK 再刷）...
call :chksum "%UBOOT%"
if /i not "%CHK%"=="%UB_SHA%" (
    echo [错误] u-boot.img 校验失败！
    echo        期望: %UB_SHA%
    echo        实际: %CHK%
    goto :fail
)
echo   [OK] u-boot.img

call :chksum "%ESP%"
if /i not "%CHK%"=="%ESP_SHA%" (
    echo [错误] esp 镜像校验失败！
    echo        期望: %ESP_SHA%
    echo        实际: %CHK%
    goto :fail
)
echo   [OK] %PANEL% 面板 esp 镜像

call :chksum "%ROOTFS%"
if /i not "%CHK%"=="%ROOTFS_SHA%" (
    echo [错误] rootfs.img 校验失败！
    echo        期望: %ROOTFS_SHA%
    echo        实际: %CHK%
    goto :fail
)
echo   [OK] rootfs.img

echo.
echo [4/7] 擦除 dtbo_b（首次必做，移除 Android DTBO overlay）...
"%FASTBOOT%" erase dtbo_b
if errorlevel 1 (
    echo [警告] 擦除 dtbo_b 失败（可跳过，但首次刷机建议先擦除）。
)

echo [5/7] 刷写 U-Boot 到 boot_b...
"%FASTBOOT%" flash boot_b "%UBOOT%"
if errorlevel 1 goto :fail

echo [6/7] 刷写 esp（systemd-boot + 内核 + initramfs + %PANEL% DTB）...
"%FASTBOOT%" flash esp "%ESP%"
if errorlevel 1 goto :fail

echo [7/7] 刷写 linux（Fedora btrfs 根分区，约 9GB，较慢请耐心）...
"%FASTBOOT%" flash linux "%ROOTFS%"
if errorlevel 1 goto :fail

echo.
echo 切换到 slot b（Linux）...
"%FASTBOOT%" set_active b
if errorlevel 1 (
    echo [警告] set_active b 失败，可手动执行：fastboot set_active b
)

echo.
echo ============================================================
echo   刷机完成！
echo     重启进入 Linux：fastboot reboot
echo     （或直接长按电源键开机）
echo.
echo   返回 Android 双启动：fastboot set_active a
echo ============================================================
pause
exit /b 0

:fail
echo.
echo [失败] 刷机未完成，请根据上面的错误信息排查后重试。
echo        常见原因：驱动问题 / 线材问题 / 镜像损坏 / 分区未建好。
pause
exit /b 1

:chksum
set "CHK="
for /f "skip=1 delims=" %%i in ('certutil -hashfile "%~1" SHA256 2^>nul') do (
    if not defined CHK set "CHK=%%i"
)
exit /b 0
