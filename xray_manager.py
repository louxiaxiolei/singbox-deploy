#!/usr/bin/env python3
"""Independent XHTTP node manager. No sing-box files or services are modified."""
import fcntl
import getpass
import hashlib
import ipaddress
import json
import os
from pathlib import Path
import platform
import re
import secrets
import shutil
import socket
import subprocess
import tempfile
import time
import urllib.parse
import urllib.error
import urllib.request
import uuid
import zipfile

try:
    from node_links import validate_text
except ImportError:
    validate_text = None  # standalone older deployment

ROOT = Path("/etc/singbox-deploy-xray")
UNITS = Path("/etc/systemd/system")
MODES = ("reality", "tls-h3", "argo-h2", "argo-h3")
RELEASE = "https://api.github.com/repos/XTLS/Xray-core/releases/latest"
PREFIX = "singbox-xray-"


def run(*args, timeout=30, capture=False):
    return subprocess.run([str(a) for a in args], check=True, timeout=timeout,
                          text=True, stdout=subprocess.PIPE if capture else None,
                          stderr=subprocess.PIPE if capture else None).stdout


def domain(value):
    if not re.fullmatch(r"(?=.{1,253}$)(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?", value):
        raise ValueError("请输入有效域名，不要包含协议、端口或路径")
    return value.lower()


def address(value):
    try:
        return str(ipaddress.ip_address(value))
    except ValueError:
        return domain(value)


def port_number(value):
    if not value.isascii() or not value.isdecimal() or not 1 <= int(value) <= 65535:
        raise ValueError("端口必须为 1–65535")
    return int(value)


def free_port(udp=False, loopback=False, requested=None):
    family = socket.AF_INET
    bind = "127.0.0.1" if loopback else "0.0.0.0"
    with socket.socket(family, socket.SOCK_DGRAM if udp else socket.SOCK_STREAM) as s:
        s.bind((bind, requested or 0))
        return s.getsockname()[1]


def write(path, value, mode=0o600):
    # Exclusive creation: never overwrite an existing config or unit.
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    with os.fdopen(fd, "w", encoding="utf-8") as f:
        f.write(value)


def download(url, path):
    run("curl", "--proto", "=https", "--proto-redir", "=https",
        "-fLSs", "--retry", "2", "--connect-timeout", "10",
        "--max-time", "150", "-o", path, url, timeout=170)


def verify_digest(archive, digest):
    entries = re.findall(r"(?im)^\s*SHA2?-?256\s*[:=]\s*([0-9a-f]{64})\s*$", digest)
    if not entries:
        # Official Xray digest also uses SHA2-256= ... or SHA256= ...
        entries = re.findall(r"(?im)^\s*SHA2?-?256\s*\([^\n]*\)\s*=\s*([0-9a-f]{64})\s*$", digest)
    if len(entries) != 1:
        raise ValueError("官方 SHA256 校验文件格式异常")
    h = hashlib.sha256()
    with open(archive, "rb") as f:
        for chunk in iter(lambda: f.read(1024*1024), b""):
            h.update(chunk)
    if not secrets.compare_digest(h.hexdigest(), entries[0].lower()):
        raise ValueError("Xray SHA256 校验失败")


def core_version(core):
    result = run(core, "version", timeout=15, capture=True)
    if not result.startswith("Xray "):
        raise ValueError("Xray 核心不可运行")
    return result.splitlines()[0]


def install_core():
    arch = {"x86_64": "64", "aarch64": "arm64-v8a"}.get(platform.machine())
    if not arch:
        raise ValueError("Xray 新模块仅支持 x86_64/aarch64")
    cores = ROOT / "cores"
    cores.mkdir(mode=0o700, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=cores) as tmp:
        temp = Path(tmp)
        download(RELEASE, temp / "release.json")
        release = json.loads((temp / "release.json").read_text())
        version = release["tag_name"]
        if not re.fullmatch(r"v[0-9]+\.[0-9]+\.[0-9]+", version):
            raise ValueError("无法识别稳定版本")
        dest = cores / version
        if dest.exists():
            core_version(dest / "xray")
            return dest / "xray"
        name = f"Xray-linux-{arch}.zip"
        url = f"https://github.com/XTLS/Xray-core/releases/download/{version}/{name}"
        download(url, temp / name)
        download(url + ".dgst", temp / "digest")
        verify_digest(temp / name, (temp / "digest").read_text())
        staged = temp / "core"
        staged.mkdir(mode=0o700)
        with zipfile.ZipFile(temp / name) as z:
            # Extract selected regular files only; no archive paths or symlinks.
            for n in ("xray", "geoip.dat", "geosite.dat"):
                if n not in z.namelist():
                    if n == "xray":
                        raise ValueError("压缩包中缺少 xray")
                    continue
                with z.open(n) as src, open(staged / n, "wb") as dst:
                    shutil.copyfileobj(src, dst)
                os.chmod(staged / n, 0o700 if n == "xray" else 0o600)
        core_version(staged / "xray")
        staged.rename(dest)
        return dest / "xray"


def keys(core):
    output = run(core, "x25519", capture=True)
    values = {}
    for line in output.splitlines():
        name, sep, value = line.partition(":")
        if sep:
            values[name.lower().replace(" ", "")] = value.strip()
    private = values.get("privatekey", "")
    public = values.get("password(publickey)", values.get("password", values.get("publickey", "")))
    if not all(re.fullmatch(r"[A-Za-z0-9_-]{43}", v) for v in (private, public)):
        raise ValueError("无法解析 Xray x25519 输出")
    return private, public


def config_pair(mode, host, port, client_id, path, node, sni, private="", public="", sid=""):
    if mode not in MODES:
        raise ValueError("未知协议")
    argo = mode.startswith("argo")
    server = {"network": "xhttp", "security": "none",
              "xhttpSettings": {"path": path, "mode": "packet-up"}}
    client = {"network": "xhttp", "security": "tls",
              "xhttpSettings": {"path": path, "mode": "packet-up"}}
    query = {"encryption": "none", "type": "xhttp", "path": path, "mode": "packet-up", "sni": sni}
    if mode == "reality":
        server.update(security="reality", realitySettings={
            "target": sni + ":443", "serverNames": [sni], "privateKey": private, "shortIds": [sid]})
        client.update(security="reality", realitySettings={
            "serverName": sni, "fingerprint": "chrome", "password": public, "shortId": sid})
        query.update(security="reality", fp="chrome", pbk=public, sid=sid)
    else:
        alpn = "h2" if mode == "argo-h2" else "h3"
        client["tlsSettings"] = {"serverName": sni, "alpn": [alpn]}
        query.update(security="tls", alpn=alpn)
        if mode == "tls-h3":
            server.update(security="tls", tlsSettings={"alpn": ["h3"], "certificates": [
                {"certificateFile": str(node / "cert.pem"), "keyFile": str(node / "key.pem")}]})
    config = {"log": {"loglevel": "warning"}, "inbounds": [{
        "listen": "127.0.0.1" if argo else "0.0.0.0", "port": port, "protocol": "vless",
        "settings": {"clients": [{"id": client_id}], "decryption": "none"}, "streamSettings": server}],
        "outbounds": [{"protocol": "freedom"}]}
    endpoint = 443 if argo else port
    outbound = {"protocol": "vless", "settings": {"vnext": [
        {"address": host, "port": endpoint, "users": [{"id": client_id, "encryption": "none"}]}]},
        "streamSettings": client}
    uri_host = "[" + host + "]" if ":" in host else host
    link = f"vless://{client_id}@{uri_host}:{endpoint}?" + urllib.parse.urlencode(query) + "#XHTTP-" + mode
    return config, outbound, link


def unit_text(command, after="network-online.target"):
    # Paths are generated under ROOT; cloudflared executable is checked separately.
    return ("[Unit]\nDescription=Independent XHTTP node\nWants=network-online.target\n"
            f"After={after}\n[Service]\nType=simple\nExecStart={command}\n"
            "Restart=on-failure\nRestartSec=3\nLimitCORE=0\nNoNewPrivileges=true\n"
            "PrivateTmp=true\nProtectSystem=full\n[Install]\nWantedBy=multi-user.target\n")


def service(*args):
    return run("systemctl", *args)


def active(name):
    return subprocess.run(["systemctl", "is-active", "--quiet", name], timeout=10).returncode == 0


def readiness(metrics):
    try:
        with urllib.request.build_opener(urllib.request.ProxyHandler({})).open(
                f"http://127.0.0.1:{metrics}/ready", timeout=2) as response:
            return response.status == 200
    except (OSError, urllib.error.URLError):
        return False


def wait_service(name, ready=lambda: True, seconds=35):
    for _ in range(seconds):
        if active(name) and ready():
            time.sleep(1)
            if active(name) and ready():
                return
        time.sleep(1)
    raise RuntimeError(f"{name} 启动或健康检查未通过")


def cloudflared_binary():
    path = shutil.which("cloudflared")
    if not path:
        raise ValueError("请先从 Cloudflare 官方安装 cloudflared（本模块不会改动现有隧道）")
    binary = Path(path).resolve()
    if not re.fullmatch(r"/[A-Za-z0-9_./+-]+", str(binary)):
        raise ValueError("cloudflared 路径包含不支持的字符")
    run(binary, "--version", capture=True)
    if "--token-file" not in run(binary, "tunnel", "run", "--help", capture=True):
        raise ValueError("cloudflared 版本不支持 --token-file，请独立更新后重试")
    return binary


def validate_cert(cert, key, sni):
    # checkhost may exit successfully even on mismatch in some OpenSSL versions.
    result = run("openssl", "x509", "-in", cert, "-noout", "-checkhost", sni, capture=True)
    if "does match certificate" not in result:
        raise ValueError("证书域名不匹配")
    run("openssl", "x509", "-in", cert, "-noout", "-checkend", "86400", capture=True)
    a = run("openssl", "x509", "-in", cert, "-pubkey", "-noout", capture=True)
    b = run("openssl", "pkey", "-in", key, "-passin", "pass:", "-pubout", capture=True)
    if a != b:
        raise ValueError("证书与私钥不匹配")


def rollback(node, units):
    # Only newly-created units and files are owned by this transaction.
    errors = []
    for name in reversed(units):
        try:
            service("stop", name)
            service("disable", name)
        except Exception as exc:
            errors.append(str(exc))
    if errors:
        print("回滚未完全成功，保留配置供手工处理：", node, errors)
        return False
    for name in reversed(units):
        (UNITS / name).unlink(missing_ok=True)
    service("daemon-reload")
    shutil.rmtree(node)
    return True


def create(mode):
    argo = mode.startswith("argo")
    udp = mode == "tls-h3"
    if argo:
        host = sni = domain(input("Cloudflare 新隧道公开域名: ").strip())
        cf = cloudflared_binary()
        token = getpass.getpass("独立新 Tunnel 的 Token（不回显）: ").strip()
        if not re.fullmatch(r"[A-Za-z0-9_+/=-]{20,4096}", token):
            raise ValueError("Token 格式无效")
        for existing in (ROOT / "nodes").glob("node-*/token"):
            if secrets.compare_digest(existing.read_text().strip(), token):
                raise ValueError("此 Token 已被本模块节点使用，请创建新 Tunnel")
    else:
        host = address(input("客户端连接的公网 IPv4/域名: ").strip())
        if ":" in host:
            raise ValueError("当前直连模块监听 IPv4，请填写 IPv4 或其域名")
        sni = domain(input("REALITY 目标域名（不含端口）: " if mode == "reality" else "TLS 证书域名: ").strip())
        if udp:
            cert = Path(input("有效 TLS fullchain.pem 路径: ").strip()).resolve(strict=True)
            key = Path(input("TLS 私钥路径: ").strip()).resolve(strict=True)
            validate_cert(cert, key, sni)
            run("openssl", "verify", "-purpose", "sslserver", "-verify_hostname", sni, "-untrusted", cert, cert, capture=True)
    choice = input("本地监听端口（留空自动选择）: ").strip()
    port = free_port(udp=udp, loopback=argo, requested=port_number(choice) if choice else None)
    if argo:
        print(f"请在 Cloudflare 新建独立 Tunnel，公开主机名 {host} 回源 HTTP 127.0.0.1:{port}；"
              "不要复用已有隧道 Token。绕过缓存，关闭该路径的交互式验证；H3 需开启域名 HTTP/3。")
    else:
        print(f"请自行放行 {'UDP' if udp else 'TCP'} {port}，本模块不修改防火墙。")
    if input("确认新增独立节点？输入 YES: ").strip() != "YES":
        return
    core = install_core()
    node = Path(tempfile.mkdtemp(prefix="node-", dir=ROOT / "nodes"))
    name = PREFIX + node.name
    units = []
    def install_unit(unit, body):
        write(UNITS / unit, body, 0o644)
        units.append(unit)
        service("daemon-reload")
        service("start", unit)
    try:
        private, public = keys(core) if mode == "reality" else ("", "")
        if udp:
            for src, name_part in ((cert, "cert.pem"), (key, "key.pem")):
                shutil.copyfile(src, node / name_part)
                os.chmod(node / name_part, 0o600)
        config, outbound, link = config_pair(mode, host, port, str(uuid.uuid4()), "/" + secrets.token_hex(8),
                                             node, sni, private, public, secrets.token_hex(8))
        if validate_text is not None:
            validate_text(link)
            print("节点链接格式验证通过")
        write(node / "config.json", json.dumps(config, indent=2))
        write(node / "outbound.json", json.dumps(outbound, indent=2))
        write(node / "link.txt", link + "\n")
        write(node / "meta.json", json.dumps({"mode": mode, "port": port, "core": str(core), "host": host}))
        run(core, "run", "-test", "-config", node / "config.json", timeout=20)
        install_unit(name + ".service", unit_text(f"{core} run -config {node}/config.json"))
        # Confirm actual bound port; for UDP check ss; TCP probes local listener.
        def listener():
            flag = "-lunp" if udp else "-ltnp"
            pid = run("systemctl", "show", "-p", "MainPID", "--value", name + ".service", capture=True).strip()
            return any(line.split()[3].rsplit(":", 1)[-1] == str(port) and f"pid={pid}," in line and pid != "0"
                       for line in run("ss", "-H", flag, capture=True).splitlines() if len(line.split()) >= 5)
        wait_service(name + ".service", listener)
        if argo:
            write(node / "token", token + "\n")
            write(node / "cloudflared.yml", "{}\n")
            metrics = free_port(loopback=True)
            cf_name = name + "-tunnel.service"
            transport = "quic" if mode == "argo-h3" else "http2"
            install_unit(cf_name, unit_text(f"{cf} tunnel --config {node}/cloudflared.yml --no-autoupdate --protocol {transport} "
                         f"--metrics 127.0.0.1:{metrics} run --token-file {node}/token",
                         after=f"network-online.target {name}.service"))
            wait_service(cf_name, lambda: readiness(metrics))
        for unit in units:
            service("enable", unit)
    except (Exception, KeyboardInterrupt):
        rollback(node, units)
        raise
    print("节点已安装（本地服务健康检查通过，未验证外部客户端连通性）")
    print(link)
    print("完整客户端 outbound JSON:", node / "outbound.json")


def manage():
    for node in sorted((ROOT / "nodes").glob("node-*")):
        if not re.fullmatch(r"node-[a-z0-9_]+", node.name) or not node.is_dir() or node.is_symlink():
            continue
        try:
            meta = json.loads((node / "meta.json").read_text())
            name = PREFIX + node.name
            print(node.name, meta["mode"], meta["port"], "运行" if active(name + ".service") else "未运行")
        except (OSError, ValueError, KeyError):
            print(node.name, "配置不完整，请检查")
    selected = input("输入节点 ID（留空返回）: ").strip()
    if not selected:
        return
    if not re.fullmatch(r"node-[a-z0-9_]+", selected):
        raise ValueError("无效 ID")
    node = ROOT / "nodes" / selected
    if not node.is_dir() or node.is_symlink():
        raise ValueError("节点不存在")
    name = PREFIX + selected
    units = [u for u in (name + ".service", name + "-tunnel.service") if (UNITS / u).is_file()]
    action = input("1.查看链接 2.验证配置 3.删除节点 0.返回: ").strip()
    if action == "1":
        print((node / "link.txt").read_text())
    elif action == "2":
        meta = json.loads((node / "meta.json").read_text())
        run(meta["core"], "run", "-test", "-config", node / "config.json")
        for u in units:
            print(u, active(u))
    elif action == "3" and input("确认删除此 Xray 节点？输入 DELETE: ") == "DELETE":
        rollback(node, units)


def main():
    if os.geteuid() != 0 or not Path("/run/systemd/system").is_dir():
        raise RuntimeError("Xray 新模块需要 root 和 systemd；原 sing-box 菜单不受影响")
    for tool in ("curl", "ss", "openssl", "systemctl"):
        if not shutil.which(tool):
            raise RuntimeError("缺少依赖: " + tool)
    os.umask(0o077)
    ROOT.mkdir(mode=0o700, exist_ok=True)
    (ROOT / "nodes").mkdir(mode=0o700, exist_ok=True)
    with open(ROOT / ".lock", "a") as lock:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        while True:
            print("\n=== 独立 Xray / XHTTP 管理 ===\n1. VLESS XHTTP REALITY\n2. VLESS XHTTP TLS H3\n"
                  "3. VLESS XHTTP Argo H2\n4. VLESS XHTTP Argo H3\n5. 管理 Xray 节点\n0. 返回")
            choice = input("选择: ").strip()
            if choice == "0":
                return
            try:
                if choice in ("1", "2", "3", "4"):
                    create(MODES[int(choice)-1])
                elif choice == "5":
                    manage()
                else:
                    print("无效选项")
            except (Exception, KeyboardInterrupt) as exc:
                print("操作失败:", exc)


if __name__ == "__main__":
    try:
        main()
    except (Exception, KeyboardInterrupt) as exc:
        print("Xray 管理退出:", exc)
        raise SystemExit(1)
