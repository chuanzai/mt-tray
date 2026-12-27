#!/bin/bash
# 构建并安装 mt-tray 到 ~/.local/bin
set -euo pipefail
cd "$(dirname "$0")"
swift build -c release
mkdir -p "$HOME/.local/bin"
cp .build/release/mt-tray "$HOME/.local/bin/mt-tray"
echo "✓ 已安装: $HOME/.local/bin/mt-tray"