#!/usr/bin/env bash
#
# install-sshfs.sh - 从源码编译安装 sshfs 到 ~/.local(无需 sudo,不覆盖系统包)
#
# 为什么: Ubuntu 24.04 apt 只有 3.7.3。3.7.6 修复了 CVE-2026-47187(恶意 SFTP 服务端通过
#         symlink 逃逸读写本地文件)和 CVE-2026-48711(参数注入)。
# 校验:   sha256 锁定在下方;并用维护者 OpenPGP 公钥验签(指纹锁定在下方)。
# 前置:   sudo apt install libfuse3-dev meson ninja-build   (fuse3 运行时与 fusermount3 用系统包)
#
# 用法: tools/install-sshfs.sh [--prefix DIR]

set -euo pipefail

VERSION="3.7.7"
SHA256="893013ce6cdbf6f9fa790c9a4ca2b07eea95139f965f5c14f06b458cbe17f00d"
# Abhinav Agarwal <abhinavagarwal1996@gmail.com>,sshfs 3.7.5+ 发布签名者(3.7.6 两个 CVE 的修复者)
SIGNER_FPR="D7DC77E309C316239A83BF89C1FD89D2B4811220"
URL="https://github.com/libfuse/sshfs/releases/download/sshfs-${VERSION}/sshfs-${VERSION}.tar.xz"
PREFIX="$HOME/.local"
[[ "${1:-}" == --prefix ]] && PREFIX="${2:?缺少目录}"

die() { echo "[ERROR] $*" >&2; exit 1; }
for c in meson ninja gcc pkg-config curl gpg sha256sum; do
    command -v "$c" >/dev/null 2>&1 || die "缺少 $c;先运行: sudo apt install libfuse3-dev meson ninja-build"
done
pkg-config --exists fuse3 || die "缺少 libfuse3-dev;先运行: sudo apt install libfuse3-dev"

# 下载与解压在独立的新目录中进行
WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
cd "$WORK"
curl -fsSLO "$URL"
curl -fsSLO "${URL}.asc"
echo "${SHA256}  sshfs-${VERSION}.tar.xz" | sha256sum -c --quiet || die "sha256 不匹配,中止"

export GNUPGHOME="$WORK/gnupg"; mkdir -m 700 "$GNUPGHOME"
curl -fsSL "https://keys.openpgp.org/vks/v1/by-fingerprint/${SIGNER_FPR}" -o key.asc || die "获取签名公钥失败"
gpg -q --import key.asc 2>/dev/null
# 先完整收集 status 输出再匹配: pipefail 下 grep -q 提前退出会让 gpg 收到 SIGPIPE,把验签成功误判为失败
gpg_status="$(gpg --status-fd 1 --verify "sshfs-${VERSION}.tar.xz.asc" "sshfs-${VERSION}.tar.xz" 2>/dev/null)" \
    || die "签名验证失败,中止"
grep -q "VALIDSIG ${SIGNER_FPR}" <<<"$gpg_status" || die "签名不是预期签名者 ${SIGNER_FPR},中止"
echo "[OK] sha256 与签名验证通过(${SIGNER_FPR})"

tar -xf "sshfs-${VERSION}.tar.xz"
cd "sshfs-${VERSION}"
meson setup build --prefix="$PREFIX" --buildtype=release >/dev/null
ninja -C build
ninja -C build install >/dev/null

"$PREFIX/bin/sshfs" --version 2>&1 | grep -i "sshfs version"
case ":$PATH:" in
    *":$PREFIX/bin:"*) echo "[OK] ${PREFIX}/bin 已在 PATH;当前 sshfs: $(command -v sshfs)" ;;
    *) echo "[WARN] 请把 ${PREFIX}/bin 放到 PATH 最前面,否则仍会使用系统 /usr/bin/sshfs" ;;
esac
echo "已挂载的旧版本 sshfs 需要卸载后重新挂载才会使用新版本。"
