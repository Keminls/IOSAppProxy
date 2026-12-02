#!/usr/bin/env bash
#
# 收集 Theos 产物，按「真实存在的架构」切成单个 dylib。
#
# 用法：
#   bash scripts/collect-artifacts.sh IOSAppProxy        # 完整版
#   bash scripts/collect-artifacts.sh IOSAppProxy-safe   # 安全模式
#
# 关键点：find 必须排除 .dSYM。
# Theos 会在 .theos/obj/<arch>/IOSAppProxy.dylib.dSYM/Contents/Resources/DWARF/
# 下放一个同名的调试符号文件，它不是 fat Mach-O，下面这种写法会直接失败：
#   lipo: input file (...dSYM/Contents/Resources/DWARF/IOSAppProxy.dylib) must be
#   a fat file when the -thin option is specified
#
set -euo pipefail

PREFIX="${1:-IOSAppProxy}"
OUT="out"

mkdir -p "$OUT"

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
      lipo -thin "$a" "$f" -output "$OUT/${PREFIX}-$a.dylib"
    done
  else
    # 已经是单架构（Theos 的中间产物就是这种），直接改名复制
    cp "$f" "$OUT/${PREFIX}-${archs}.dylib"
  fi
done < "$LIST"

rm -f "$LIST"
