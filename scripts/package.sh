#!/usr/bin/env bash
# scripts/package.sh
#
# 生成工程 → Release 归档（Developer ID 签名 + Hardened Runtime + 安全时间戳）
# → 公证(notarize) → 装订(staple) → 打成 .zip 供本机测试。
#
# 参考 agent-home/Noticky(Perch) 的签名/公证流程，去掉了 Sparkle / GitHub 发布。
#
# 用法：
#   ./scripts/package.sh              # 签名 + 公证 + staple + zip
#   NOTARIZE=0 ./scripts/package.sh   # 只签名 + zip（跳过公证，首次运行需右键→打开）
#
# 依赖：xcodegen；keychain 内有 "Developer ID Application" 证书；
#      NOTARIZE=1 时需已配置 notarytool keychain profile（默认 noticky-notary）。
set -euo pipefail

# ── 常量 ────────────────────────────────────────────────────────────
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

PROJECT="AudioCap.xcodeproj"
SCHEME="AudioCap"
PRODUCT="EchoScribe"
TEAM_ID="T8F5T6HKG8"
SIGN_IDENTITY="Developer ID Application"
NOTARY_PROFILE="${NOTARY_PROFILE:-noticky-notary}"
NOTARIZE="${NOTARIZE:-1}"

BUILD_DIR=".build"
ARCHIVE="${BUILD_DIR}/${PRODUCT}.xcarchive"
DIST_DIR="dist"

VERSION="$(grep -E '^MARKETING_VERSION' AudioCap/Config/Main.xcconfig | sed -E 's/.*= *//' | tr -d ' ')"
VERSION="${VERSION:-1.0}"
APP="${DIST_DIR}/${PRODUCT}.app"
ZIP="${DIST_DIR}/${PRODUCT}-${VERSION}.zip"

echo "==> ${PRODUCT} ${VERSION}  •  team ${TEAM_ID}  •  notarize=${NOTARIZE}"

# ── 预检 ────────────────────────────────────────────────────────────
command -v xcodegen >/dev/null || { echo "ERROR: 需要 xcodegen（brew install xcodegen）" >&2; exit 1; }

security find-identity -v -p codesigning \
    | grep -q "Developer ID Application.*${TEAM_ID}" \
    || { echo "ERROR: keychain 里没有 team ${TEAM_ID} 的 'Developer ID Application' 证书。" >&2; exit 1; }

if [[ "$NOTARIZE" == "1" ]]; then
    xcrun notarytool history --keychain-profile "$NOTARY_PROFILE" >/dev/null 2>&1 \
        || { echo "ERROR: notarytool profile '${NOTARY_PROFILE}' 无效。" >&2
             echo "       先执行： xcrun notarytool store-credentials ${NOTARY_PROFILE} --apple-id <id> --team-id ${TEAM_ID} --password <app-专用密码>" >&2
             echo "       或用 NOTARIZE=0 跳过公证。" >&2
             exit 1; }
fi

# ── 生成工程 ────────────────────────────────────────────────────────
echo "==> xcodegen generate"
xcodegen generate >/dev/null

# ── 清理输出 ────────────────────────────────────────────────────────
rm -rf "$ARCHIVE" "$DIST_DIR"
mkdir -p "$DIST_DIR"

# ── 归档（Release + Developer ID 手动签名）──────────────────────────
# 无第三方 framework，归档产物即最终 .app，无需 exportArchive。
echo "==> Archiving Release (Developer ID)…"
xcodebuild -project "$PROJECT" \
    -scheme "$SCHEME" \
    -configuration Release \
    -derivedDataPath "$BUILD_DIR" \
    -archivePath "$ARCHIVE" \
    -skipPackagePluginValidation \
    EXCLUDED_ARCHS=x86_64 \
    CODE_SIGN_STYLE=Manual \
    DEVELOPMENT_TEAM="$TEAM_ID" \
    "CODE_SIGN_IDENTITY=${SIGN_IDENTITY}" \
    PROVISIONING_PROFILE_SPECIFIER="" \
    "OTHER_CODE_SIGN_FLAGS=--timestamp" \
    ENABLE_HARDENED_RUNTIME=YES \
    -quiet \
    archive

BUILT_APP="${ARCHIVE}/Products/Applications/${PRODUCT}.app"
[[ -d "$BUILT_APP" ]] || { echo "ERROR: 归档里没有 .app：$BUILT_APP" >&2; exit 1; }
ditto "$BUILT_APP" "$APP"

# ── 校验签名 ────────────────────────────────────────────────────────
echo "==> 校验 codesign"
codesign --verify --deep --strict --verbose=2 "$APP"
codesign -d --verbose=2 "$APP" 2>&1 | grep -E "Authority|TeamIdentifier|Runtime|Timestamp" || true

# ── 打包 zip（Apple 要求的 ditto 形式，避免 AppleDouble 破坏签名封印）──
echo "==> 打 zip"
ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"

# ── 公证 + 装订 ─────────────────────────────────────────────────────
if [[ "$NOTARIZE" == "1" ]]; then
    echo "==> 提交公证（--wait 阻塞直到 Apple 回执）…"
    LOG="${DIST_DIR}/notary.log"
    if ! xcrun notarytool submit "$ZIP" --keychain-profile "$NOTARY_PROFILE" --wait 2>&1 | tee "$LOG"; then
        echo "ERROR: 公证失败，详见 $LOG" >&2
        echo "       明细： xcrun notarytool log <submission-id> --keychain-profile ${NOTARY_PROFILE}" >&2
        exit 1
    fi
    echo "==> staple 装订票据到 .app"
    xcrun stapler staple "$APP"
    xcrun stapler validate "$APP"

    echo "==> Gatekeeper 评估"
    spctl -a -t exec -vv "$APP" 2>&1 || true

    # 重新打包，让 zip 内的 .app 带上 staple 票据
    echo "==> 重新打 zip（含公证票据）"
    rm -f "$ZIP"
    ditto -c -k --sequesterRsrc --keepParent "$APP" "$ZIP"
else
    echo "==> 跳过公证（NOTARIZE=0）。首次运行请右键 → 打开以绕过 Gatekeeper。"
fi

echo
echo "================================================================"
echo "打包完成： ${PRODUCT} ${VERSION}"
echo "  .app : ${ROOT}/${APP}"
echo "  .zip : ${ROOT}/${ZIP} ($(du -h "$ZIP" | cut -f1))"
[[ "$NOTARIZE" == "1" ]] && echo "  公证 : 已 staple，双击即可运行（无 Gatekeeper 警告）"
echo "================================================================"
