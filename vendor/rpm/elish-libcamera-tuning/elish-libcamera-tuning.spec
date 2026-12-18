# elish-libcamera-tuning —— libcamera Simple/SoftISP 调优 YAML（B-202）
#
# Arch 原方案用 pacman NoExtract 防包升级覆盖调优文件；Fedora/dnf 无等价指令，
# 采用「rpm 包装 + %config(noreplace)」等价实现：
#   * 包升级不覆盖本地改动（%config(noreplace)）
#   * rpm -V 可校验文件完整性
#   * 未来 libcamera 若自带同名文件 → 触发 file conflict（事务失败，fail-safe），
#     不会像未拥有文件那样被静默覆盖
Name:           elish-libcamera-tuning
Version:        1
Release:        1%{?dist}
Summary:        Xiaomi elish Simple/SoftISP tuning profiles for libcamera
License:        CC0-1.0
BuildArch:      noarch

%description
elish（小米平板 5 Pro）OV13B10/OV8856 相机的 libcamera Simple/SoftISP
调优配置：写入 OmniVision 10-bit 64-LSB 硬件预置黑电平（16-bit 标度 4096），
避免 SoftISP 从暗部直方图猜测 BLC 导致偏色（上游 bug.md B-202）。
CCM（色彩校准矩阵）刻意留空，待 ColorChecker 色卡实测数据后另行补充。

%install
mkdir -p %{buildroot}%{_datadir}/libcamera/ipa/simple
install -m 0644 %{_sourcedir}/ov13b10.yaml %{buildroot}%{_datadir}/libcamera/ipa/simple/
install -m 0644 %{_sourcedir}/ov8856.yaml %{buildroot}%{_datadir}/libcamera/ipa/simple/

%files
%config(noreplace) %{_datadir}/libcamera/ipa/simple/ov13b10.yaml
%config(noreplace) %{_datadir}/libcamera/ipa/simple/ov8856.yaml

%changelog
* Fri Dec 18 2026 elish-fedora <root@localhost> - 1-1
- 初始版本：ov13b10/ov8856 Simple/SoftISP 调优 YAML（等价 pacman NoExtract 守卫）
