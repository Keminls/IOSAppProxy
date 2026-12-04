#!/usr/bin/env bash
# 从 GitHub Actions 拉取指定 run 的 artifact，解压出 dylib 到 out-downloaded/。
# 用法: bash scripts/fetch-build.sh <run_id> [artifact_name_prefix]
set -euo pipefail

RUN_ID="${1:?需要 run_id}"
PREFIX="${2:-IOSAppProxy}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
OUT="$ROOT/out-downloaded"
mkdir -p "$OUT"

API="https://api.github.com/repos/Keminls/IOSAppProxy"

# 从本机 Git 凭据管理器取 token —— 不落到任何文件，只在环境变量里。
TOKEN="$(printf 'protocol=https\nhost=github.com\n\n' | git credential fill 2>/dev/null \
         | sed -n 's/^password=//p' | head -1)"
if [ -z "$TOKEN" ]; then
  echo "拿不到 GitHub 凭据：请先在本机登录 GitHub（git credential manager）" >&2
  exit 1
fi
AUTH="Authorization: Bearer $TOKEN"

# 1) 找该 run 的 artifact（按前缀匹配）
ARTS="$(curl -sS --ssl-no-revoke -m 30 -H "$AUTH" "$API/actions/runs/$RUN_ID/artifacts")"
ART_ID="$(printf '%s' "$ARTS" | python -c "
import sys,json
d=json.load(sys.stdin)
want='$PREFIX'
a=[x for x in d.get('artifacts',[]) if x['name'].startswith(want) and not x.get('expired')]
if not a:
    print('', end=''); sys.exit(0)
a.sort(key=lambda x: x['id'], reverse=True)
print(a[0]['id'], end='')
")"
if [ -z "$ART_ID" ]; then
  echo "该 run 没有找到以 $PREFIX 开头且未过期的 artifact" >&2
  printf '%s' "$ARTS" | head -c 500 >&2
  exit 1
fi
echo "artifact id=$ART_ID"

# 2) 下载 zip
ZIP="$OUT/artifact-$RUN_ID.zip"
curl -sSL --ssl-no-revoke -m 180 -H "$AUTH" \
  -o "$ZIP" "$API/actions/artifacts/$ART_ID/zip"
echo "下载完成: $(wc -c < "$ZIP") bytes"

# 3) 解压（unzip 可用；否则用 python）
if command -v unzip >/dev/null 2>&1; then
  unzip -oq "$ZIP" -d "$OUT"
else
  python -c "
import zipfile
zipfile.ZipFile('$ZIP').extractall('$OUT')
"
fi

echo "=== 解压结果 ==="
find "$OUT" -type f \( -name '*.dylib' -o -name '*.deb' \) -print -exec ls -l {} \;
