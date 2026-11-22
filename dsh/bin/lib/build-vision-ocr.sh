#!/bin/bash
# build-vision-ocr.sh — 编译 Apple Vision OCR 助手（2026-11-09）
# 用法: bash ~/.files/dsh/bin/lib/build-vision-ocr.sh
# 产物: 同目录 vision-ocr（不提交二进制，只提交本脚本与 .swift 源码）
set -euo pipefail
DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SRC="$DIR/vision-ocr.swift"
OUT="$DIR/vision-ocr"
[[ -f "$SRC" ]] || { echo "缺少源码 $SRC" >&2; exit 1; }
swiftc -O "$SRC" -o "$OUT"
echo "已编译：${OUT}（$(stat -f%z "$OUT") 字节）"
"$OUT" --help | head -2
