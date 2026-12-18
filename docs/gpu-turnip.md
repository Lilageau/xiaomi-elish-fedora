# Turnip（freedreno Vulkan）——opt-in 测试驱动

Fedora 45 的 `mesa-vulkan-drivers` 已提供 Turnip（freedreno Vulkan）ICD。
本文档的 mesa-turnip 是从 **Mesa main 固定提交**编译的更新 Turnip 快照，
仅替换 `/usr/lib64/libvulkan_freedreno.so` 与
`/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json` 两个文件，
**不动 GL/EGL 栈**（Fedora 官方 `mesa` 继续负责）。

用途：在 Adreno 650 上测试比发行版更新的 Turnip 驱动（例如排查
WorkBuddy 等 Electron 应用的 GPU 花屏、Vulkan 游戏兼容性），而不改动
默认镜像的图形栈。**默认 rootfs 不构建、不安装本组件。**

## 1. 固定源码

- 提交：`42859b98440e52b55bc8e48e1d68b70a21e33fd0`（Mesa main，2026-12-14，
  `VERSION` = `27.0.0-devel`）
- 归档：
  `https://gitlab.freedesktop.org/mesa/mesa/-/archive/42859b98440e52b55bc8e48e1d68b70a21e33fd0/mesa-42859b98440e52b55bc8e48e1d68b70a21e33fd0.tar.gz`
- sha256：`cfa6de098966acbd84bf877e1df6b7fdba5ff62e724e694dc6d8a0af9856035e`
  （`scripts/build-rootfs.sh` 内锁定；与原项目 `packages/local/mesa-turnip-git` 同一 pin）

升级到更新快照：改 `scripts/build-rootfs.sh` 里的 `MESA_COMMIT` 与 sha256，
重新运行 `--with-turnip` 构建。

## 2. 构建（随 rootfs 一起）

```sh
sudo bash scripts/build-rootfs.sh --with-turnip
```

脚本在 chroot 内用 meson 编译（`-Dvulkan-drivers=freedreno`，GL/EGL/GBM 全关，
`-Dllvm=disabled`），然后安装两个文件：

- `/usr/lib64/libvulkan_freedreno.so`（Fedora aarch64 标准 libdir）
- `/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json`

> 与原项目差异：Arch 包装到 `/usr/lib/`（Arch 无 lib64 分离），本项目按
> Fedora 惯例装到 `/usr/lib64/`；Arch 走 `makepkg` + `pacman -U`，本项目
> 直接在 rootfs 构建的 chroot 里安装。

不加 `--with-turnip` 时整个流程跳过（下载、编译、安装都不执行），默认
镜像不含 Turnip 快照，也不会因缺少它而失败。

**依赖（chroot 内由脚本自动安装）**：meson ninja-build python3-mako
python3-pyyaml python3-packaging libdrm-devel libdisplay-info-devel
wayland-devel wayland-protocols-devel vulkan-headers glslang
spirv-tools-devel expat-devel zlib-devel gcc gcc-c++。

## 3. 安装到真机

默认镜像不含本组件时，可手动把两个文件放到设备的相同路径（先备份原文件），
或重新刷入 `--with-turnip` 构建的 rootfs。手动覆盖后执行 `ldconfig`。

## 4. 验证

```sh
rpm -qf /usr/lib64/libvulkan_freedreno.so        # 应仍报 mesa-vulkan-drivers（文件被覆盖但包记录不变）
vulkaninfo --summary                              # 需安装 vulkan-tools
```

`vulkaninfo --summary` 中 `GPU0` 期望：

- `deviceName` 含 `Adreno` 与 `650`，`vendorID = 0x5143`
- `driverName = turnip Mesa driver`，`driverInfo = Mesa 27.0.0-devel`
- `driverID = DRIVER_ID_MESA_TURNIP`，`apiVersion ≥ 1.3`

GNOME 镜像默认不带 `vulkan-tools`，仅测试时安装：`dnf install vulkan-tools`。

若驱动未列出，可显式指定 ICD：

```sh
VK_DRIVER_FILES=/usr/share/vulkan/icd.d/freedreno_icd.aarch64.json vulkaninfo --summary
```

## 5. 回滚到发行版驱动

```sh
sudo dnf reinstall mesa-vulkan-drivers
```

`dnf reinstall` 会还原被覆盖的两个文件。之后重复第 4 节验证，
`driverInfo` 应回到 Fedora 发行版的 Mesa 版本。

## 6. 风险

- 这是 Mesa main 快照而非发行版。它绑定固定提交日期的 libdrm/loader/内核
  接口；若快照要求更新的 libdrm 或其他库，驱动会加载失败，需要重新 pin。
- 只装 Vulkan 驱动；GL/EGL 继续用发行版 `mesa`，两者版本可能不一致。
  `dnf upgrade mesa*` 后建议重新测试，必要时重编快照。
- 覆盖安装不改 rpm 数据库，`dnf verify`/`rpm -V` 会报这两个文件被修改
  （预期现象，回滚用 `dnf reinstall`）。
- Turnip 依赖内核加载的 Adreno 固件（a650_gmu.bin / a650_sqe.fw / a650_zap.mbn，
  本镜像已内置）；固件缺失表现为 loader 失败，与本包无关。
