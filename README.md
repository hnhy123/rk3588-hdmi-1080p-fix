# Really RK3588 直播机 HDMI 便携屏修复补丁 v1.0

## 症状

插某些 3200x2000 便携 HDMI 屏（典型 EDID：首选时序 `3200x2000@90Hz / 629MHz`、声明不支持 RGB）时：

- 冷启动后 **HDMI 外屏和内置 LVDS 屏同时黑屏**；
- 机器实际已经 **Kernel panic 死机**（约开机 8～15 秒），网络、SSH 都不通；
- 换另一块便携屏正常；开机后再插这块屏也不会出画面；
- 拔掉 HDMI 冷启动，机器一切正常。

## 原因（已用源码和开机日志确认）

1. 该屏 EDID 的首选 DTD 是 `3200x2000@90Hz，pixel clock 629.00MHz`，超过 RK3588 HDMI TX 的 **600MHz 上限**（内核 `HDMI20_MAX_RATE`，`phy-rockchip-samsung-hdptx.c`），PHY 配置返回 `-EINVAL`：
   `Failed to configure phy: -22`。
2. 开机时 DRM 对所有 connector 做一次原子提交，HDMI 这一路失败导致整个提交失败，**连内置 LVDS 屏也不亮**，并每秒重试。
3. 随后 wireplumber 关闭 HDMI 音频时，`dw_hdmi_qp_audio_disable()` 仍去读已经不可访问的 HDMI 寄存器，触发 **SError → Kernel panic**。
4. 该 EDID 还有畸形点：Feature 字节声明“不支持 RGB 4:4:4”，并声称 10/12bit deep color。
5. 实测这块屏的 HDMI 输入**只接受 1080p/720p 级别的标准时序**，EDID 里的 3200x2000、2560x1440 都是从 eDP 规格抄来的假时序（Windows 上看到的 3200x2000 是桌面分辨率被 GPU 缩放后按 1080p 信号输出，或走的是 USB-C/DP）。

## 补丁做了什么

| 改动 | 作用 |
|---|---|
| `/boot/armbianEnv.txt` 的 `extraargs` 增加 `video=HDMI-A-x:1920x1080@60` | 保证内核开机第一次 modeset 就是 1080p（2 秒时根文件系统还没挂载，读不到 EDID 固件，只能靠这条参数），不再触发 PHY 失败和 panic |
| 同上增加 `drm.edid_firmware=HDMI-A-x:edid/really-hdmi-edid.bin` | 注入修正 EDID：只暴露 1080p/720p 等安全模式，设置界面不再出现 3200x2000/90Hz 这类“选了就黑”的选项 |
| 安装 `/lib/firmware/edid/really-hdmi-edid.bin` | 修正后的 256 字节 EDID（首选 1080p60、RGB 4:4:4、8bit） |

连接器名（`HDMI-A-1` / `HDMI-A-2`）由脚本自动识别。

## 适用环境

- Armbian 26.11.10 / 内核 7.3.x-edge-rockchip64（Really TVI2340R 等同款镜像）；
- 内核开启 `CONFIG_DRM_LOAD_EDID_FIRMWARE=y`（本镜像已开启）；
- u-boot 使用 `/boot/armbianEnv.txt` 传参（Armbian 默认）。

> 注意：如果机器的根文件系统和 u-boot 读取的 `/boot` 不在同一块盘（例如 eMMC 与 M.2 SATA 是两块 UUID 相同的克隆盘），请确认编辑的是 u-boot 实际读取的那个 `/boot/armbianEnv.txt`。

## 安装

```bash
tar xzf rk3588-hdmi-1080p-fix-v1.0.tar.gz
cd rk3588-hdmi-1080p-fix
sudo ./install.sh
```

安装完成后 **保持 HDMI 屏插着，断电重启**。

其它用法：

```bash
sudo ./install.sh --check       # 只检查状态（内核支持、EDID 校验、启动参数、当前模式）
sudo ./install.sh --boot-only   # 只加 video= 开机保护，不做 EDID 覆盖
sudo ./install.sh --uninstall   # 卸载（恢复原状）
```

## 验证

重启后：

```bash
sudo ./install.sh --check
# /sys/class/drm/card*-HDMI-A-*/modes 里应只有 1080p/720p 等安全模式
# cat /sys/kernel/debug/dri/1/state | grep -A12 HDMI
#   应看到 output_format=RGB, output_bpc=8, tmds_char_rate=148500000
dmesg | grep -iE "Failed to configure phy|SError"   # 应为 0 条
```

## 副作用与限制

- **EDID 覆盖认端口不认屏**：任何显示器插到该 HDMI 口都只会看到这份 EDID 的模式（上限 1080p）。如果还要接 4K 显示器，请改用 `--boot-only`（只保证开机不 panic，不限制分辨率）。
- 这块屏的 HDMI 输入上限就是 1080p，**原生 3200x2000 在 HDMI 上无法实现**；若屏和主机都支持，可改用 USB-C/DP 连接。
- `--boot-only` 模式下设置里仍会列出 3200x2000/90Hz，选中会黑屏（但不会再 panic）。

## 卸载 / 回滚

```bash
sudo ./install.sh --uninstall
```

安装时自动备份了原始启动配置：`/boot/armbianEnv.txt.bak-hdmifix`。卸载只会删除本补丁添加的参数和 EDID 文件，不会覆盖后来做过的其他修改。

## 文件清单

```
install.sh                    安装/检查/卸载脚本
edid/really-hdmi-edid.bin     修正后的 EDID（md5 28d23b5f43a96aa8fd127aaae11c33db）
docs/evidence.txt             关键日志与源码证据
LICENSE                       MIT
VERSION                       版本号
```

## 长期方案建议（给维护者）

本补丁是配置级规避。内核层面更彻底的两处修改：

1. `dw_hdmi_qp` 增加 `mode_valid`，拒绝 TMDS character rate > 600MHz 的模式 —— 这类畸形 EDID 屏会自动降级到可用模式，无需给所有屏强制一份 EDID；
2. 给 `dw_hdmi_qp_audio_disable()` 增加“未 configure 时直接返回”的保护 —— 显示配置失败不应触发 SError 打死整机。

在完成内核修复前，建议所有出货镜像都带 `video=<HDMI>:1920x1080@60` 这条兜底参数。
