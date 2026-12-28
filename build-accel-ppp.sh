#!/usr/bin/env bash
# =============================================================================
#  build-accel-ppp.sh — 编译并安装 accel-ppp（Debian 13 / trixie）
#
#  用法:
#    sudo bash build-accel-ppp.sh [源码目录]
#
#  默认克隆 github.com/accel-ppp/accel-ppp 到 ~/accel-ppp 并安装到 /usr/local。
#  已验证版本: 1.15.0。可用环境变量 ACCEL_PPP_VERSION 指定 git tag，
#  留空则使用仓库默认分支（最新）。
# =============================================================================
set -euo pipefail

PREFIX=/usr/local
SRC="${1:-$HOME/accel-ppp}"
VERSION="${ACCEL_PPP_VERSION:-}"

[ "$(id -u)" -eq 0 ] || { echo "请用 root 运行: sudo bash $0" >&2; exit 1; }

log() { printf '\033[1;32m[+]\033[0m %s\n' "$*"; }

# ppp 提供 /etc/ppp/ip-up(.d)、ip-down(.d) 等 pppd_compat 回调脚本（accel-ppp 本身不依赖 pppd）
log "安装依赖: build-essential cmake pkg-config git libssl-dev libpcre2-dev ppp"
apt-get update
apt-get install -y build-essential cmake pkg-config git libssl-dev libpcre2-dev ppp

if [ -d "$SRC/.git" ]; then
    log "使用已有源码: $SRC"
else
    if [ -n "$VERSION" ]; then
        log "克隆 accel-ppp $VERSION -> $SRC"
        git clone --depth 1 --branch "$VERSION" https://github.com/accel-ppp/accel-ppp.git "$SRC"
    else
        log "克隆 accel-ppp 默认分支 -> $SRC"
        git clone --depth 1 https://github.com/accel-ppp/accel-ppp.git "$SRC"
    fi
fi

cd "$SRC"
mkdir -p build
cd build

log "cmake 配置"
cmake -DCMAKE_INSTALL_PREFIX="$PREFIX" -DCMAKE_BUILD_TYPE=Release ..

log "编译 (make -j$(nproc))"
make -j"$(nproc)"

log "安装"
make install

log "安装完成:"
ls -l "$PREFIX/sbin/accel-pppd" "$PREFIX/bin/accel-cmd"
"$PREFIX/sbin/accel-pppd" --version
