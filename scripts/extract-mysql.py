#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""解包 MySQL 官方 tar.xz 到目标目录，并把符号链接实体化为文件副本。

为什么需要这个脚本：
    MySQL 的 Linux 通用包在 lib/ 下大量使用符号链接（libmysqlclient.so ->
    libmysqlclient.so.24 -> libmysqlclient.so.24.0.11）。Windows 上创建符号链接需要
    开发者模式或管理员权限，tar.exe 解包会直接报错并中断。这里改为把链接目标复制成
    真实文件，Linux 侧运行时行为一致，只是体积略大。

用法：
    python -I scripts/extract-mysql.py <archive.tar.xz> <dest-dir>

说明：
    - 只解包，不执行包内任何程序。
    - 归档来自官方 CDN，使用 fully_trusted 过滤器以保留原始权限位。
"""

import os
import shutil
import sys
import tarfile

# 需要保留可执行位的目录（相对 dest 的前缀）
EXEC_PREFIXES = (
    "bin/",
    "libexec/",
)


def _extract_members(tf: tarfile.TarFile, dest: str):
    """解普通文件与目录，返回符号链接/硬链接成员列表。"""
    links = []
    for member in tf.getmembers():
        if member.issym() or member.islnk():
            links.append(member)
            continue
        try:
            tf.extract(member, dest, set_attrs=True, filter="fully_trusted")
        except TypeError:
            # Python < 3.12 没有 filter 参数
            tf.extract(member, dest, set_attrs=True)
    return links


def _resolve_link_dir(member: tarfile.TarInfo) -> str:
    """返回链接目标在归档内的相对路径。"""
    if member.islnk():
        # 硬链接的 linkname 相对归档根目录
        return os.path.normpath(member.linkname)
    return os.path.normpath(os.path.join(os.path.dirname(member.name), member.linkname))


def _materialize_links(links, dest: str) -> int:
    """多轮实体化，处理链接指向链接的情况。返回无法解析的链接数。"""
    pending = list(links)
    for _ in range(8):
        if not pending:
            break
        remaining = []
        for member in pending:
            src = os.path.join(dest, _resolve_link_dir(member))
            dst = os.path.join(dest, member.name)
            if not os.path.isfile(src):
                remaining.append(member)
                continue
            os.makedirs(os.path.dirname(dst), exist_ok=True)
            if os.path.exists(dst):
                os.chmod(dst, 0o644)
                os.remove(dst)
            shutil.copy2(src, dst)
            os.chmod(dst, 0o755 if member.name.startswith(EXEC_PREFIXES) else 0o644)
        if len(remaining) == len(pending):
            break
        pending = remaining
    return len(pending)


def main() -> int:
    if len(sys.argv) != 3:
        print("用法: python -I scripts/extract-mysql.py <archive.tar.xz> <dest-dir>", file=sys.stderr)
        return 2

    archive, dest = sys.argv[1], sys.argv[2]
    if not os.path.isfile(archive):
        print(f"压缩包不存在: {archive}", file=sys.stderr)
        return 1

    os.makedirs(dest, exist_ok=True)

    with tarfile.open(archive, "r:xz") as tf:
        links = _extract_members(tf, dest)

    unresolved = _materialize_links(links, dest)
    if unresolved:
        print(f"警告: {unresolved} 个符号链接无法解析（目标文件缺失）", file=sys.stderr)

    # 顶层只有一个 mysql-x.y.z-linux-... 目录，统一收敛为 dest 的内容
    entries = [e for e in os.listdir(dest) if os.path.isdir(os.path.join(dest, e))]
    print(f"解包完成: {dest}，顶层目录 {entries}")
    return 0


if __name__ == "__main__":
    sys.exit(main())