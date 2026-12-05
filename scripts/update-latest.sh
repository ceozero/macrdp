#!/bin/bash
# macrdp 一键更新 / 安装脚本
#
# 功能：
#   1. 首次运行自动检测本机签名证书（默认 macrdp-dev），如不存在则自动生成并信任
#      （只需输入一次 macOS 登录密码，后续更新用同一证书重签，录屏/辅助功能权限不会失效）
#   2. 从 GitHub Latest Build 下载对应架构（arm64 / x86_64）的最新 DMG
#   3. 覆盖安装 macrdp.app 到 /Applications，清除隔离属性（xattr -cr），并清理旧版 macrdpController.app
#   4. 使用本机固定证书 macrdp-dev 从内到外重签整个 macrdp.app 并校验签名
#   5. 自动重启 macrdp 后台服务（LaunchAgent）和菜单栏界面
#
# 用法：
#   ./update-latest.sh                    # 从 GitHub Latest Build 下载并更新
#   ./update-latest.sh --dmg path/to.dmg  # 使用本地 DMG 文件安装并重签
#   ./update-latest.sh --no-restart       # 仅安装重签，不重启服务/菜单栏
#
# 可选环境变量：
#   MACRDP_REPO=ceozero/macrdp            # GitHub 仓库
#   MACRDP_RELEASE_TAG=latest             # Release 标签
#   APP_DIR=/Applications                 # 安装目录
#   CERT_NAME=macrdp-dev                  # 本地自签证书名称
#   TARGET_ARCH=arm64|x86_64              # 手动指定架构（默认自动检测）
#   BUNDLE_PREFIX=com.clintcan            # Bundle ID / LaunchAgent 前缀
set -euo pipefail

# Wrap everything in main() so bash loads the entire script into memory before
# running — safe even when invoked from inside /Applications/macrdp.app/Contents/Resources/
# (which gets replaced mid-run) or piped via `curl ... | bash`.
main() {
    local REPO="${MACRDP_REPO:-ceozero/macrdp}"
    local RELEASE_TAG="${MACRDP_RELEASE_TAG:-latest}"
    local APP_DIR="${APP_DIR:-/Applications}"
    local CERT_NAME="${CERT_NAME:-macrdp-dev}"
    local BUNDLE_PREFIX="${BUNDLE_PREFIX:-com.clintcan}"
    local LABEL="${BUNDLE_PREFIX}.macrdp"
    local LOCAL_DMG=""
    local NO_RESTART=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --dmg)
                [ $# -ge 2 ] || { echo "错误：--dmg 需要指定文件路径" >&2; exit 1; }
                LOCAL_DMG="$2"
                shift 2
                ;;
            --no-restart)
                NO_RESTART=1
                shift
                ;;
            -h|--help)
                cat <<'USAGE'
macrdp 一键更新脚本

用法：
  update-latest.sh                    从 GitHub Latest Build 自动下载对应架构 DMG 并更新
  update-latest.sh --dmg <file.dmg>   从本地 DMG 安装并使用本机证书重签
  update-latest.sh --no-restart       更新完成后不重启服务和菜单栏
  update-latest.sh -h, --help         显示此帮助

环境变量：
  MACRDP_REPO        GitHub 仓库（默认 ceozero/macrdp）
  MACRDP_RELEASE_TAG Release 标签（默认 latest）
  APP_DIR            安装目录（默认 /Applications）
  CERT_NAME          本地代码签名证书名称（默认 macrdp-dev）
  TARGET_ARCH        手动指定架构 arm64 或 x86_64（默认自动检测）
USAGE
                exit 0
                ;;
            *)
                echo "未知参数：$1（使用 --help 查看用法）" >&2
                exit 1
                ;;
        esac
    done

    if [ "$(uname -s)" != "Darwin" ]; then
        echo "错误：此脚本仅支持 macOS。" >&2
        exit 1
    fi

    # 1. 自动检测架构（若在 Apple Silicon 上通过 Rosetta 运行，自动纠正为 arm64）
    local ARCH="${TARGET_ARCH:-$(uname -m)}"
    if [ -z "${TARGET_ARCH:-}" ] && [ "$ARCH" = "x86_64" ]; then
        if [ "$(sysctl -n sysctl.proc_translated 2>/dev/null || echo 0)" = "1" ]; then
            ARCH="arm64"
        fi
    fi
    case "$ARCH" in
        arm64|aarch64) ARCH="arm64" ;;
        x86_64)        ARCH="x86_64" ;;
        *)
            echo "错误：不支持的架构：$ARCH（仅支持 arm64 / x86_64）" >&2
            exit 1
            ;;
    esac

    # Global (not local) so the EXIT trap can still read them after main() returns.
    WORK_DIR="$(mktemp -d)"
    MOUNT_POINT=""
    cleanup() {
        if [ -n "${MOUNT_POINT:-}" ] && [ -d "${MOUNT_POINT:-}" ]; then
            hdiutil detach "$MOUNT_POINT" -quiet 2>/dev/null \
                || hdiutil detach "$MOUNT_POINT" -force -quiet 2>/dev/null || true
        fi
        if [ -n "${WORK_DIR:-}" ] && [ -d "${WORK_DIR:-}" ]; then
            rm -rf "$WORK_DIR"
        fi
    }
    trap cleanup EXIT

    # 2. 检查 / 创建本地代码签名证书（确保每次更新签名身份一致，TCC 权限不丢失）
    ensure_signing_cert "$CERT_NAME" "$WORK_DIR"

    # 3. 获取 DMG（本地文件或从 GitHub Latest Build 下载）
    local DMG_PATH=""
    if [ -n "$LOCAL_DMG" ]; then
        [ -f "$LOCAL_DMG" ] || { echo "错误：未找到 DMG 文件：$LOCAL_DMG" >&2; exit 1; }
        DMG_PATH="$LOCAL_DMG"
        echo "==> 使用本地安装包：$DMG_PATH"
    else
        local DMG_NAME="macrdp-${ARCH}.dmg"
        local DMG_URL="https://github.com/${REPO}/releases/download/${RELEASE_TAG}/${DMG_NAME}"
        DMG_PATH="${WORK_DIR}/${DMG_NAME}"
        echo "==> 正在下载最新版本（${ARCH}）：${DMG_URL}"
        curl -fL --progress-bar --retry 3 --retry-delay 2 -o "$DMG_PATH" "$DMG_URL"
    fi

    # 4. 挂载 DMG
    echo "==> 挂载 DMG..."
    MOUNT_POINT="$(hdiutil attach "$DMG_PATH" -nobrowse -readonly -noverify 2>/dev/null \
        | awk -F'\t' '/\/Volumes\// {print $NF; exit}')"
    if [ -z "$MOUNT_POINT" ] || [ ! -d "$MOUNT_POINT" ]; then
        echo "错误：挂载 DMG 失败：$DMG_PATH" >&2
        exit 1
    fi
    local SRC_APP="${MOUNT_POINT}/macrdp.app"
    if [ ! -d "$SRC_APP" ]; then
        echo "错误：DMG 中未找到 macrdp.app（挂载路径：$MOUNT_POINT）" >&2
        exit 1
    fi

    # 5. 安装到 /Applications 并清除隔离属性（xattr -cr）
    local DEST_APP="${APP_DIR}/macrdp.app"
    local LEGACY_CTRL="${APP_DIR}/macrdpController.app"
    local WAS_TRAY_RUNNING=0
    if pgrep -x macrdptray >/dev/null 2>&1; then
        WAS_TRAY_RUNNING=1
        echo "==> 关闭正在运行的 macrdp 菜单栏界面..."
        osascript -e 'tell application id "'"$LABEL"'" to quit' >/dev/null 2>&1 || true
        osascript -e 'tell application id "'"$LABEL"'.controller" to quit' >/dev/null 2>&1 || true
        sleep 0.5
        pkill -x macrdptray >/dev/null 2>&1 || true
    fi

    echo "==> 安装到 ${DEST_APP}..."
    local NEED_SUDO=0
    if ! mkdir -p "$APP_DIR" 2>/dev/null || [ ! -w "$APP_DIR" ]; then
        NEED_SUDO=1
        echo "    ${APP_DIR} 需要管理员权限，将使用 sudo 复制文件..."
    fi

    if [ "$NEED_SUDO" -eq 1 ]; then
        sudo rm -rf "$DEST_APP"
        sudo cp -R "$SRC_APP" "$DEST_APP"
        # 将所有权归还当前用户，确保后续用登录钥匙串里的证书 codesign 无需 root
        sudo chown -R "$(id -un):$(id -gn)" "$DEST_APP"
        if [ -d "$LEGACY_CTRL" ]; then
            sudo rm -rf "$LEGACY_CTRL"
            echo "==> 已清理旧版 ${LEGACY_CTRL}（现已合并入 macrdp.app）"
        fi
    else
        rm -rf "$DEST_APP"
        cp -R "$SRC_APP" "$DEST_APP"
        if [ -d "$LEGACY_CTRL" ]; then
            rm -rf "$LEGACY_CTRL"
            echo "==> 已清理旧版 ${LEGACY_CTRL}（现已合并入 macrdp.app）"
        fi
    fi

    echo "==> 清除隔离属性（xattr -cr）..."
    xattr -cr "$DEST_APP"

    # 6. 使用本机固定证书从内到外重签
    echo "==> 使用证书 \"${CERT_NAME}\" 重签 ${DEST_APP}..."
    resign_app "$DEST_APP" "$CERT_NAME"

    local INSTALLED_VER
    INSTALLED_VER="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' \
        "${DEST_APP}/Contents/Info.plist" 2>/dev/null || echo "unknown")"

    # 7. 重启 macrdp 后台服务与菜单栏
    if [ "$NO_RESTART" -eq 0 ]; then
        local UID_NUM
        UID_NUM="$(id -u)"
        local DOMAIN="gui/${UID_NUM}"
        local SERVICE="${DOMAIN}/${LABEL}"
        local PLIST="${HOME}/Library/LaunchAgents/${LABEL}.plist"

        if launchctl print "$SERVICE" >/dev/null 2>&1; then
            echo "==> 重启 macrdp 后台服务（${LABEL}）..."
            launchctl kickstart -k "$SERVICE"
        elif [ -f "$PLIST" ]; then
            echo "==> 加载并启动 macrdp 后台服务（${LABEL}）..."
            launchctl bootstrap "$DOMAIN" "$PLIST" 2>/dev/null || true
            launchctl enable "$SERVICE" 2>/dev/null || true
            launchctl kickstart -k "$SERVICE" 2>/dev/null || true
        else
            echo "==> 尚未配置 LaunchAgent，稍后打开 macrdp.app 点击“启动”即可自动配置。"
        fi

        if [ "$WAS_TRAY_RUNNING" -eq 1 ] || [ ! -f "$PLIST" ]; then
            echo "==> 启动 macrdp 菜单栏应用..."
            open "$DEST_APP"
        fi
    fi

    echo
    echo "更新完成：${DEST_APP}（v${INSTALLED_VER}，签名证书：${CERT_NAME}）"
    echo "提示：首次切换到 ${CERT_NAME} 证书后若系统再次提示权限，在“系统设置 → 隐私与安全性”中确认一次即可，之后更新将持续保留权限。"
}

ensure_signing_cert() {
    local CERT_NAME="$1"
    local WORK_DIR="$2"

    # 已存在且可信的代码签名证书，直接复用
    if security find-identity -v -p codesigning 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
        echo "==> 检测到本机签名证书：${CERT_NAME}"
        return 0
    fi

    local LOGIN_KEYCHAIN
    LOGIN_KEYCHAIN="$(security login-keychain 2>/dev/null | tr -d ' "' || true)"
    [ -n "$LOGIN_KEYCHAIN" ] || LOGIN_KEYCHAIN="${HOME}/Library/Keychains/login.keychain-db"

    local CERT_DIR="${WORK_DIR}/cert"
    mkdir -p "$CERT_DIR"

    # 若证书和私钥已存在但尚未信任（例如上次弹窗点了取消），直接补信任，避免重复生成同名证书
    if security find-identity -p codesigning 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
        echo "==> 发现已导入但尚未信任的证书 \"${CERT_NAME}\"，正在设置代码签名信任（可能需要输入登录密码）..."
        security find-certificate -c "$CERT_NAME" -p "$LOGIN_KEYCHAIN" > "${CERT_DIR}/cert.pem"
        security add-trusted-cert -p codeSign -k "$LOGIN_KEYCHAIN" "${CERT_DIR}/cert.pem"
    else
        echo "==> 未检测到本地签名证书 \"${CERT_NAME}\"，正在自动创建并信任（仅首次需要输入一次登录密码）..."
        local OPENSSL_BIN
        if [ -x /usr/bin/openssl ]; then
            OPENSSL_BIN="/usr/bin/openssl"
        else
            OPENSSL_BIN="$(command -v openssl)"
        fi
        [ -n "$OPENSSL_BIN" ] || { echo "错误：未找到 openssl 命令" >&2; exit 1; }

        local P12_FLAGS=()
        if "$OPENSSL_BIN" version 2>/dev/null | grep -q '^OpenSSL 3\.'; then
            P12_FLAGS+=(-legacy)
        fi

        "$OPENSSL_BIN" req -x509 -newkey rsa:2048 \
            -keyout "${CERT_DIR}/key.pem" -out "${CERT_DIR}/cert.pem" \
            -days 3650 -nodes \
            -subj "/CN=${CERT_NAME}" \
            -addext "keyUsage=critical,digitalSignature" \
            -addext "extendedKeyUsage=critical,codeSigning" \
            -addext "basicConstraints=critical,CA:FALSE" >/dev/null 2>&1

        "$OPENSSL_BIN" pkcs12 -export ${P12_FLAGS[@]+"${P12_FLAGS[@]}"} \
            -out "${CERT_DIR}/cert.p12" \
            -inkey "${CERT_DIR}/key.pem" -in "${CERT_DIR}/cert.pem" \
            -passout pass:macrdp-tmp >/dev/null 2>&1

        security import "${CERT_DIR}/cert.p12" \
            -k "$LOGIN_KEYCHAIN" \
            -P macrdp-tmp \
            -T /usr/bin/codesign >/dev/null

        security add-trusted-cert -p codeSign -k "$LOGIN_KEYCHAIN" "${CERT_DIR}/cert.pem"
    fi

    if ! security find-identity -v -p codesigning 2>/dev/null | grep -q "\"${CERT_NAME}\""; then
        echo "错误：证书 \"${CERT_NAME}\" 创建或信任失败，请检查钥匙串访问中的信任设置。" >&2
        exit 1
    fi
    echo "==> 本地签名证书 \"${CERT_NAME}\" 已就绪"
}

resign_app() {
    local APP="$1"
    local CERT_NAME="$2"
    local SIGN_ARGS=(--force --options runtime --timestamp=none -s "$CERT_NAME")

    # 1. 内嵌智能卡 IFD 驱动
    if [ -f "${APP}/Contents/Resources/ifd-macrdp.bundle/Contents/MacOS/libifd_macrdp.dylib" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/Resources/ifd-macrdp.bundle/Contents/MacOS/libifd_macrdp.dylib"
    fi
    if [ -d "${APP}/Contents/Resources/ifd-macrdp.bundle" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/Resources/ifd-macrdp.bundle"
    fi

    # 2. 内嵌 CoreAudio 麦克风驱动
    if [ -f "${APP}/Contents/Resources/macrdp-mic.driver/Contents/MacOS/macrdp-mic" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/Resources/macrdp-mic.driver/Contents/MacOS/macrdp-mic"
    fi
    if [ -d "${APP}/Contents/Resources/macrdp-mic.driver" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/Resources/macrdp-mic.driver"
    fi

    # 3. 辅助可执行文件（HUD / 遮罩屏）
    if [ -f "${APP}/Contents/Resources/macrdphud" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/Resources/macrdphud"
    fi
    if [ -f "${APP}/Contents/Resources/macrdpshield" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/Resources/macrdpshield"
    fi

    # 4. 服务端与菜单栏主程序，最后封签整个 .app 包
    codesign "${SIGN_ARGS[@]}" "${APP}/Contents/MacOS/macrdp"
    if [ -f "${APP}/Contents/MacOS/macrdptray" ]; then
        codesign "${SIGN_ARGS[@]}" "${APP}/Contents/MacOS/macrdptray"
    fi
    codesign "${SIGN_ARGS[@]}" "$APP"
    codesign --verify --deep --strict "$APP"
}

main "$@"
