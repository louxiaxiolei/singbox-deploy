#!/usr/bin/env python3
"""Offline node URI validation, private TXT export and local QR generation."""
import argparse
import base64
import binascii
import ipaddress
import json
import os
from pathlib import Path
import re
import shutil
import stat
import subprocess
import sys
import tempfile
import urllib.parse as url
import uuid

ROOTS = (Path("/etc/singbox-deploy/nodes"), Path("/etc/singbox-deploy-xray/nodes"),
         Path("/etc/singbox-deploy-v2/nodes"))
EXPORT = Path("/root/singbox-node-exports")


def require(condition, message):
    if not condition:
        raise ValueError(message)


def b64(value):
    require(isinstance(value, str) and bool(re.fullmatch(r"[A-Za-z0-9+/_-]+={0,2}", value)),
            "Base64 编码错误")
    try:
        return base64.b64decode(value + "=" * (-len(value) % 4), altchars=b"-_", validate=True)
    except (ValueError, binascii.Error):
        raise ValueError("Base64 编码错误") from None


def uid(value):
    try:
        uuid.UUID(value)
    except (ValueError, TypeError, AttributeError):
        raise ValueError("UUID 无效") from None


def endpoint(host, port):
    require(isinstance(host, str) and bool(host), "缺少服务器地址")
    try:
        ipaddress.ip_address(host)
    except ValueError:
        require(bool(re.fullmatch(r"(?=.{1,253}$)[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?)*", host)),
                "服务器地址格式错误")
        require(not re.fullmatch(r"[0-9.]+", host), "IP 地址无效")
    require(isinstance(port, (int, str)) and not isinstance(port, bool) and
            bool(re.fullmatch(r"[0-9]{1,5}", str(port))) and 1 <= int(port) <= 65535,
            "端口无效")


def validate_text(text):
    """Return exactly one unchanged URI, allowing a single terminal LF/CRLF."""
    if text.endswith("\r\n"):
        text = text[:-2]
    elif text.endswith("\n"):
        text = text[:-1]
    require(bool(text) and len(text) <= 8192, "链接为空或过长")
    require(not any(c.isspace() or ord(c) < 32 or ord(c) == 127 for c in text),
            "链接含空格或换行，禁止自动拼接")
    require(not re.search(r"%(?![0-9A-Fa-f]{2})", text), "百分号编码错误")
    scheme, sep, body = text.partition("://")
    require(sep and scheme in ("vless", "vmess", "ss", "hysteria2", "hy2",
                                "tuic", "trojan", "anytls"), "不支持的链接协议")
    if scheme == "vmess":
        try:
            data = json.loads(b64(body))
        except (ValueError, UnicodeError):
            raise ValueError("VMess Base64/JSON 无效") from None
        require(isinstance(data, dict), "VMess JSON 无效")
        endpoint(data.get("add"), data.get("port"))
        uid(data.get("id"))
        require(bool(data.get("net")), "VMess 缺少传输方式")
        if data["net"] == "ws":
            require(isinstance(data.get("path"), str) and data["path"].startswith("/"), "VMess WS 路径无效")
        return text
    try:
        u = url.urlsplit(text)
        endpoint(u.hostname, u.port)
        q = url.parse_qs(u.query, keep_blank_values=True, strict_parsing=True)
    except (ValueError, UnicodeError):
        raise ValueError("地址、端口或查询参数无效") from None
    require(all(len(v) == 1 for v in q.values()), "存在重复查询参数")
    q = {k: v[0] for k, v in q.items()}
    user = url.unquote(u.username or "")
    password = url.unquote(u.password or "")
    require(bool(user), "缺少认证信息")
    require(not any(c.isspace() or ord(c) < 32 for c in user + password), "认证信息格式错误")
    if scheme == "vless":
        uid(user)
        require(not password and q.get("encryption") == "none", "VLESS 认证或加密字段无效")
        require(q.get("type") in ("tcp", "raw", "xhttp", "ws", "grpc"), "VLESS 传输方式无效")
        require(q.get("security") in ("none", "reality", "tls"), "VLESS security 无效")
        if q["security"] in ("tls", "reality"):
            require(bool(q.get("sni")), "缺少 SNI")
        if q["security"] == "reality":
            require(len(b64(q.get("pbk", ""))) == 32, "REALITY 公钥无效")
            sid = q.get("sid")
            require(isinstance(sid, str) and bool(re.fullmatch(r"(?:[0-9A-Fa-f]{2}){0,8}", sid)), "REALITY Short ID 无效")
            require(bool(q.get("fp")), "REALITY 缺少指纹")
        if q["type"] == "xhttp":
            require(q.get("path", "").startswith("/") and q.get("mode") in ("auto", "packet-up", "stream-up", "stream-one"),
                    "XHTTP 路径或模式无效")
        if q.get("flow"):
            require(q["flow"] == "xtls-rprx-vision" and q["type"] in ("tcp", "raw"), "VLESS Flow 与传输不匹配")
    elif scheme == "tuic":
        uid(user)
        require(bool(password), "TUIC 缺少密码")
    elif scheme == "ss":
        if not password:
            try:
                method, password = b64(user).decode("utf-8").split(":", 1)
            except (ValueError, UnicodeError):
                raise ValueError("Shadowsocks 认证编码无效") from None
        else:
            method = user
        require(bool(method and password), "Shadowsocks 缺少加密方式或密码")
        if method.startswith("2022-blake3-"):
            size = {"2022-blake3-aes-128-gcm": 16, "2022-blake3-aes-256-gcm": 32,
                    "2022-blake3-chacha20-poly1305": 32}.get(method)
            require(size and all(len(b64(part)) == size for part in password.split(":")), "SS2022 密钥无效")
    return text


def read_link(path):
    require(path.is_file() and not path.is_symlink(), "链接文件不存在或是软链接")
    require(path.stat().st_size <= 8192 + 2, "文件过长")
    return validate_text(path.read_bytes().decode("utf-8"))


def discover(roots=ROOTS):
    result = []
    for root in roots:
        if not root.is_dir() or root.is_symlink():
            continue
        for p in sorted(root.glob("*.link")) + sorted(root.glob("node-*/link.txt")):
            if p.is_symlink() or p.parent.is_symlink():
                continue
            result.append(p)
    return result


def private_dir(directory):
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    require(directory.is_dir() and not directory.is_symlink(), "导出目录不安全")
    require(directory.stat().st_uid == os.geteuid(), "导出目录所有者不正确")
    directory.chmod(0o700)


def export_links(paths, directory=EXPORT):
    links = [read_link(p) for p in paths]
    require(bool(links), "无有效节点")
    private_dir(directory)
    fd, filename = tempfile.mkstemp(prefix="nodes-", suffix=".txt", dir=directory)
    try:
        with os.fdopen(fd, "w", encoding="utf-8", newline="\n") as f:
            f.write("\n".join(links) + "\n")
    except BaseException:
        Path(filename).unlink(missing_ok=True)
        raise
    return Path(filename)


def ensure_qr():
    exe = shutil.which("qrencode")
    if exe:
        return exe
    if input("缺少二维码工具 qrencode，是否安装系统软件包？[y/N]: ").strip().lower() != "y":
        raise RuntimeError("已取消安装，可继续导出 TXT")
    if shutil.which("apk"):
        cmd = ["apk", "add", "--no-cache", "libqrencode-tools"]
    elif shutil.which("apt-get"):
        subprocess.run(["apt-get", "update"], check=True, timeout=180)
        cmd = ["apt-get", "install", "-y", "--no-install-recommends", "qrencode"]
    elif shutil.which("dnf"):
        cmd = ["dnf", "install", "-y", "qrencode"]
    else:
        raise RuntimeError("请手动安装 qrencode")
    subprocess.run(cmd, check=True, timeout=180)
    exe = shutil.which("qrencode")
    require(bool(exe), "qrencode 安装失败，请检查软件源")
    return exe


def qr(path, directory=EXPORT, exe=None):
    text = read_link(path)
    exe = exe or ensure_qr()
    private_dir(directory)
    # Pass the URI via stdin, never in argv or an external URL.
    fd, filename = tempfile.mkstemp(prefix="node-", suffix=".png", dir=directory)
    os.close(fd)
    try:
        subprocess.run([exe, "-t", "PNG", "-l", "M", "-s", "5", "-m", "4", "-o", filename],
                       input=text.encode("utf-8"), check=True, timeout=20)
        require(Path(filename).stat().st_size > 0, "二维码文件为空")
        os.chmod(filename, 0o600)
    except BaseException:
        Path(filename).unlink(missing_ok=True)
        raise
    try:
        subprocess.run([exe, "-t", "UTF8", "-l", "M", "-m", "2"],
                       input=text.encode("utf-8"), check=True, timeout=20)
    except (OSError, subprocess.SubprocessError):
        print("终端二维码显示失败，可使用 PNG 文件")
    return Path(filename)


def menu():
    while True:
        paths = discover()
        if not paths:
            print("暂无本项目节点链接"); return
        valid = []
        print("\n=== 节点链接工具（本地处理，不上传）===")
        for i, path in enumerate(paths, 1):
            try:
                read_link(path); valid.append(path); status = "通过"
            except (OSError, UnicodeError, ValueError):
                status = "格式异常"
            print(f"{i}. {path.parent.name}/{path.name} [{status}]")
        print("a. 导出全部有效链接 TXT  |  0. 返回")
        choice = input("选择节点序号: ").strip().lower()
        try:
            if choice == "0":
                return
            if choice == "a":
                print("TXT:", export_links(valid))
                if len(valid) != len(paths):
                    print("异常链接已跳过，原文件未修改")
                continue
            require(choice.isdigit() and 1 <= int(choice) <= len(paths), "无效序号")
            p = paths[int(choice)-1]
            text = read_link(p)
            action = input("1. 查看完整链接  2. 二维码+PNG  3. 导出TXT  0. 返回: ").strip()
            if action == "1":
                print(text); print("请优先用 TXT/二维码，避免终端自动换行")
            elif action == "2":
                print("PNG:", qr(p))
            elif action == "3":
                print("TXT:", export_links([p]))
        except (ValueError, OSError, RuntimeError, subprocess.SubprocessError) as exc:
            print("操作失败:", exc)
        print("导出文件包含节点凭据，请用 SFTP 私下下载，不要公开。")


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("action", choices=("validate", "menu"))
    args = parser.parse_args()
    if args.action == "validate":
        try:
            validate_text(sys.stdin.read(8195))
        except (ValueError, UnicodeError) as exc:
            print("链接格式检查失败:", exc, file=sys.stderr)
            return 1
        print("节点链接格式验证通过", file=sys.stderr)
    else:
        menu()
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except (KeyboardInterrupt, EOFError):
        sys.exit(0)
