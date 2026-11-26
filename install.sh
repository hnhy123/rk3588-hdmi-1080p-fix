#!/bin/bash
# ============================================================
# Really RK3588 直播机 HDMI 便携屏修复补丁 v1.0
#
# 解决的问题：插某款 3200x2000 便携 HDMI 屏冷启动时，内外屏全黑、
# 系统 panic（dw_hdmi_qp 音频 shutdown 触发 SError）。
#
# 做法：
#   1) 用 video=HDMI-A-x:1920x1080@60 保证内核开机首帧就是安全模式；
#   2) 用 drm.edid_firmware 注入一份修正 EDID，让系统只看到 1080p
#      及以下的安全模式，避免用户误选 3200x2000/90Hz 导致黑屏。
#
# 用法：
#   sudo ./install.sh              # 安装（推荐）
#   sudo ./install.sh --check      # 只检查当前状态，不改动
#   sudo ./install.sh --uninstall  # 卸载
#   sudo ./install.sh --boot-only  # 只加 video= 开机保护，不做 EDID 覆盖
# ============================================================
set -euo pipefail

EDID_NAME="really-hdmi-edid.bin"
EDID_MD5="28d23b5f43a96aa8fd127aaae11c33db"
ENV_FILE="/boot/armbianEnv.txt"
BAK_FILE="${ENV_FILE}.bak-hdmifix"
FW_DIR="/lib/firmware/edid"
FW_DST="${FW_DIR}/${EDID_NAME}"
SRC_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
EDID_SRC="${SRC_DIR}/edid/${EDID_NAME}"
VIDEO_MODE="1920x1080@60"

ACTION="install"
BOOT_ONLY=0

usage() {
	cat <<'EOF'
Really RK3588 HDMI 便携屏修复补丁 v1.0

用法：
  sudo ./install.sh              安装（video= 开机保护 + 修正 EDID 覆盖）
  sudo ./install.sh --check      只检查当前状态，不改动任何文件
  sudo ./install.sh --uninstall  卸载（移除启动参数和 EDID 文件）
  sudo ./install.sh --boot-only  只加 video=1920x1080@60 开机保护，不覆盖 EDID

说明：
  --boot-only 适合"不想限制其他 HDMI 显示器分辨率"的用户：开机不会再 panic，
  但设置里仍会列出 3200x2000/90Hz，选中会导致外屏黑（不会死机）。

安装后需保持 HDMI 屏插着，断电重启验证。
EOF
}

die()  { printf '错误: %s\n' "$*" >&2; exit 1; }
info() { printf '[*] %s\n' "$*"; }
ok()   { printf '[OK] %s\n' "$*"; }

need_root() {
	[ "$(id -u)" -eq 0 ] || die "需要 root 权限，请用: sudo $0 $*"
}

# 自动识别 HDMI 连接器名（优先已连接的那个）
detect_conn() {
	local c name first=""
	for c in /sys/class/drm/card*-HDMI-A-*; do
		[ -e "$c/status" ] || continue
		name=$(basename "$c" | sed -E 's/^card[0-9]+-//')
		[ -n "$name" ] || continue
		[ -z "$first" ] && first="$name"
		if [ "$(cat "$c/status" 2>/dev/null)" = "connected" ]; then
			printf '%s' "$name"
			return 0
		fi
	done
	[ -n "$first" ] && { printf '%s' "$first"; return 0; }
	return 1
}

edid_param_path() {
	if [ -e /sys/module/drm/parameters/edid_firmware ]; then
		echo /sys/module/drm/parameters/edid_firmware
	elif [ -e /sys/module/drm_kms_helper/parameters/edid_firmware ]; then
		echo /sys/module/drm_kms_helper/parameters/edid_firmware
	fi
}

kernel_supports_edid() {
	grep -qE '^CONFIG_DRM_LOAD_EDID_FIRMWARE=y' "/boot/config-$(uname -r)" 2>/dev/null \
		|| [ -n "$(edid_param_path)" ]
}

# 幂等添加启动参数
add_arg() {
	local arg="$1"
	if grep -qF -- "$arg" "$ENV_FILE"; then
		ok "启动参数已存在: $arg"
		return 0
	fi
	if grep -q '^extraargs=' "$ENV_FILE"; then
		sed -i "s|^extraargs=\(.*\)\$|extraargs=\1 ${arg}|" "$ENV_FILE"
	else
		printf 'extraargs=%s\n' "$arg" >> "$ENV_FILE"
	fi
	ok "已添加启动参数: $arg"
}

# 只删除本补丁加的参数，不碰其他内容
del_args() {
	sed -i -E 's| *video=HDMI-A-[0-9]+:1920x1080@60||g' "$ENV_FILE"
	sed -i -E 's| *drm\.edid_firmware=HDMI-A-[0-9]+:edid/really-hdmi-edid\.bin||g' "$ENV_FILE"
}

do_check() {
	local conn
	echo "=== 主机信息 ==="
	uname -srm
	echo
	echo "=== EDID 固件覆盖支持 ==="
	if kernel_supports_edid; then
		ok "内核支持 EDID firmware 覆盖"
		local p; p=$(edid_param_path)
		[ -n "$p" ] && info "当前 edid_firmware = $(cat "$p" 2>/dev/null)"
	else
		printf '[!] 内核未开启 CONFIG_DRM_LOAD_EDID_FIRMWARE，无法使用 EDID 覆盖\n'
	fi
	echo
	echo "=== 已安装的 EDID 文件 ==="
	if [ -f "$FW_DST" ]; then
		local sum; sum=$(md5sum "$FW_DST" | awk '{print $1}')
		if [ "$sum" = "$EDID_MD5" ]; then ok "$FW_DST ($sum)"; else printf '[!] %s 校验不符 (%s)\n' "$FW_DST" "$sum"; fi
	else
		printf '[!] 未安装 %s\n' "$FW_DST"
	fi
	echo
	echo "=== 启动参数 ($ENV_FILE) ==="
	grep -E '^(extraargs|rootdev)=' "$ENV_FILE" 2>/dev/null || printf '[!] 未找到 %s\n' "$ENV_FILE"
	echo
	echo "=== HDMI 连接器 ==="
	if conn=$(detect_conn); then
		local c
		for c in /sys/class/drm/card*-"$conn"; do
			[ -e "$c/status" ] || continue
			printf '%s: status=%s enabled=%s\n' "$(basename "$c")" \
				"$(cat "$c/status" 2>/dev/null)" "$(cat "$c/enabled" 2>/dev/null)"
			printf '支持模式: '
			sort -u "$c/modes" 2>/dev/null | tr '\n' ' '; echo
			break
		done
		echo
		echo "=== 当前输出 ==="
		local sf
		sf=$(grep -l "$conn" /sys/kernel/debug/dri/*/state 2>/dev/null | head -1)
		[ -n "$sf" ] && sed -n "/$conn/,/connector\[/p" "$sf" 2>/dev/null | grep -E 'crtc=|output_|tmds'
	else
		printf '[!] 未找到 HDMI 连接器\n'
	fi
}

do_install() {
	need_root "$@"
	[ -f "$EDID_SRC" ] || die "缺少 EDID 文件: $EDID_SRC"
	local sum; sum=$(md5sum "$EDID_SRC" | awk '{print $1}')
	[ "$sum" = "$EDID_MD5" ] || die "EDID 文件校验失败（$sum），包可能损坏"
	[ -f "$ENV_FILE" ] || die "找不到 $ENV_FILE，这不是 Armbian 系统？"
	if [ "$BOOT_ONLY" -eq 0 ]; then
		kernel_supports_edid || die "内核未开启 CONFIG_DRM_LOAD_EDID_FIRMWARE，无法做 EDID 覆盖（可改用 --boot-only）"
	fi
	local conn; conn=$(detect_conn) || die "未找到 HDMI 连接器"
	info "使用 HDMI 连接器: $conn"

	if [ "$BOOT_ONLY" -eq 0 ]; then
		mkdir -p "$FW_DIR"
		install -m 644 "$EDID_SRC" "$FW_DST"
		ok "已安装 EDID: $FW_DST"
	fi

	[ -f "$BAK_FILE" ] || { cp -a "$ENV_FILE" "$BAK_FILE"; ok "已备份: $BAK_FILE"; }

	add_arg "video=${conn}:${VIDEO_MODE}"
	if [ "$BOOT_ONLY" -eq 0 ]; then
		add_arg "drm.edid_firmware=${conn}:edid/${EDID_NAME}"
		local p; p=$(edid_param_path)
		if [ -n "$p" ]; then
			echo "${conn}:edid/${EDID_NAME}" > "$p" 2>/dev/null || \
				info "未能立即写入运行时参数（重启后仍然生效）"
		fi
	else
		info "已选择 --boot-only：不做 EDID 覆盖，设置里仍会列出 3200x2000/90Hz（选中会黑屏，但不会死机）"
	fi

	sync
	echo
	ok "安装完成。请保持 HDMI 屏插着，断电重启验证。"
	echo "    检查状态: sudo $0 --check"
	echo "    卸载:     sudo $0 --uninstall"
}

do_uninstall() {
	need_root "$@"
	[ -f "$ENV_FILE" ] || die "找不到 $ENV_FILE"
	del_args
	rm -f "$FW_DST"
	ok "已移除启动参数和 EDID 文件"
	[ -f "$BAK_FILE" ] && info "安装前备份保留在 $BAK_FILE"
	echo "请重启生效。"
}

ACTION="install"
while [ $# -gt 0 ]; do
	case "$1" in
		--check)     ACTION="check" ;;
		--uninstall) ACTION="uninstall" ;;
		--boot-only) BOOT_ONLY=1 ;;
		-h|--help)   usage; exit 0 ;;
		*)           die "未知参数: $1（--help 查看用法）" ;;
	esac
	shift
done

case "$ACTION" in
	check)     do_check ;;
	install)   do_install "$@" ;;
	uninstall) do_uninstall "$@" ;;
esac
