#!/usr/bin/env bash
#
# 收集 Theos 产物，按「真实存在的架构」切成单个 dylib。
#
# 用法：
#   bash scripts/collect-artifacts.sh IOSAppProxy              # 完整版，版本号取自 control
#   bash scripts/collect-artifacts.sh IOSAppProxy-safe         # 安全模式
#   bash scripts/collect-artifacts.sh IOSAppProxy 1.6.1        # 手动指定版本
#
# 产物名带版本：IOSAppProxy-1.6.1-arm64e.dylib
# 这样下载下来一堆包也不会分不清哪个是哪个版本。
#
# 关键点：find 必须排除 .dSYM。
# Theos 会在 .theos/obj/<arch>/IOSAppProxy.dylib.dSYM/Contents/Resources/DWARF/
# 下放一个同名的调试符号文件，它不是 fat Mach-O，下面这种写法会直接失败：
#   lipo: input file (...dSYM/Contents/Resources/DWARF/IOSAppProxy.dylib) must be
#   a fat file when the -thin option is specified
#
set -euo pipefail

PREFIX="${1:-IOSAppProxy}"

# 版本号：优先命令行第二个参数，否则从 control 里读，再不行用 dev
VERSION="${2:-}"
if [ -z "$VERSION" ] && [ -f control ]; then
  VERSION="$(grep -m1 '^Version:' control | awk '{print $2}' | tr -d '\r')"
fi
[ -n "$VERSION" ] || VERSION="dev"

OUT="out"
mkdir -p "$OUT"

echo "版本：$VERSION"

LIST="$(mktemp)"
# -prune 掉 .dSYM 整棵子树，只留真正的二进制
find .theos -name "*.dSYM" -prune -o -type f -name "*.dylib" -print0 2>/dev/null > "$LIST" || true

SEEN=""
while IFS= read -r -d '' f; do
  [ -f "$f" ] || continue

  id="$(shasum "$f" | awk '{print $1}')"
  case " $SEEN " in
    *" $id "*) continue ;;
  esac
  SEEN="$SEEN $id"

  archs="$(lipo -archs "$f" 2>/dev/null || true)"
  [ -n "$archs" ] || continue

  count="$(echo "$archs" | wc -w | tr -d ' ')"
  if [ "$count" -gt 1 ]; then
    # fat：按架构拆开，文件名直接对应架构
    for a in $archs; do
      lipo -thin "$a" "$f" -output "$OUT/${PREFIX}-${VERSION}-$a.dylib"
    done
  else
    # 已经是单架构（Theos 的中间产物就是这种），直接改名复制
    cp "$f" "$OUT/${PREFIX}-${VERSION}-${archs}.dylib"
  fi
done < "$LIST"

# strip 本地符号（约 14–18KB）：Makefile 里的 -Wl,-x 被 Theos 的链接顺序吃掉了，
# 这里在最终切片上直接 strip -x，只去本地符号、保留导出符号，不影响 dyld 加载与注入。
for f in "$OUT"/*.dylib; do
  [ -f "$f" ] || continue
  strip -x "$f" 2>/dev/null || true
done

rm -f "$LIST"

ls -1 "$OUT"/*.dylib 2>/dev/null || true
