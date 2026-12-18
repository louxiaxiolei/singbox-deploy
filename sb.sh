#!/usr/bin/env bash
# Unified VPS installer and manager; intended for fresh Debian/Ubuntu VPS with systemd.
set -Eeuo pipefail
umask 077
export PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin
[[ $EUID -eq 0 ]] || { echo '请使用 root 运行'; exit 1; }
BASE_URL='https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/relay'
CACHE=/usr/local/lib/sb-manager
mkdir -p "$CACHE"
chmod 700 "$CACHE"
fetch() {
  local path=$1 dst=$2 tmp
  tmp=$(mktemp)
  if ! curl -fLSs --retry 2 --connect-timeout 10 --max-time 50 "$BASE_URL/$path" -o "$tmp"; then
    rm -f "$tmp";echo "下载失败: $path" >&2;return 1
  fi
  [[ -s "$tmp" ]] || { rm -f "$tmp";echo '下载内容为空' >&2;return 1; }
  case "$dst" in *.py) python3 -m py_compile "$tmp" || { rm -f "$tmp";return 1; };; *.sh) bash -n "$tmp" || { rm -f "$tmp";return 1; };; esac
  install -m 700 "$tmp" "$dst"
  rm -f "$tmp"
}

# Local link tools; download once and verify the exact bundled version.
links_ready(){
  local cache=/usr/local/lib/singbox-deploy/node_links.py tmp
  if ! command -v python3 >/dev/null 2>&1; then
    case "$( . /etc/os-release; printf '%s' "$ID" )" in
      alpine) apk add --no-cache python3 || return 1;;
      debian|ubuntu) DEBIAN_FRONTEND=noninteractive apt-get update && DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y --no-install-recommends python3 || return 1;;
      rocky) dnf install -y python3 || return 1;;
      *) echo '请先安装 Python 3.8+' >&2; return 1;;
    esac
  fi
  python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3,8) else 1)' || { echo '需要 Python 3.8+' >&2; return 1; }
  command -v sha256sum >/dev/null || { echo '缺少 sha256sum' >&2; return 1; }
  if [[ -f "$cache" ]] && printf '%s  %s\n' '1630e9555ee9afee0a7b5795827f4bf262e359ad9d82169afae78fad31ba84c5' "$cache" | sha256sum -c - >/dev/null 2>&1; then return 0; fi
  mkdir -p /usr/local/lib/singbox-deploy
  tmp=$(mktemp /usr/local/lib/singbox-deploy/.links-XXXXXX) || return 1
  if command -v curl >/dev/null 2>&1; then
    curl -fsSL --connect-timeout 8 --max-time 45 'https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/relay/node_links.py' -o "$tmp" || { rm -f "$tmp"; return 1; }
  elif command -v wget >/dev/null 2>&1; then
    wget -qO "$tmp" -T 45 'https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/relay/node_links.py' || { rm -f "$tmp"; return 1; }
  else
    rm -f "$tmp"; echo '缺少 curl 或 wget' >&2; return 1
  fi
  if ! printf '%s  %s\n' '1630e9555ee9afee0a7b5795827f4bf262e359ad9d82169afae78fad31ba84c5' "$tmp" | sha256sum -c - >/dev/null 2>&1; then
    rm -f "$tmp"; echo '链接工具校验失败，未替换旧版本' >&2; return 1
  fi
  chmod 700 "$tmp" && mv -f "$tmp" "$cache" || { rm -f "$tmp"; return 1; }
}
links_menu(){ links_ready && python3 /usr/local/lib/singbox-deploy/node_links.py menu; }

ensure_curl() {
  if command -v curl >/dev/null; then return; fi
  echo '缺少 curl；请先安装 curl';return 1
}
ensure_python() {
  if command -v python3 >/dev/null;then return;fi
  echo '缺少 python3；Debian/Ubuntu 可执行 apt-get update && apt-get install -y python3';return 1
}
systemd_required() {
  [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null || { echo '中转与落地管理需要 systemd';return 1; }
}
singbox_version() (
  ulimit -c 0
  local out
  command -v sing-box >/dev/null || return 1
  out=$(timeout -k 2 15 sing-box version 2>/dev/null) || return 1
  [[ "$out" == "sing-box version "* ]] || return 1
  printf '%s\n' "${out%%$'\n'*}"
)
singbox_required() {
  singbox_version >/dev/null || { echo '核心未安装或运行异常，请先选择 1 修复并安装节点';return 1; }
}
node_install() {
  fetch install.sh "$CACHE/install.sh" || return
  bash "$CACHE/install.sh"
}
relay_menu() {
  local action=${1:-menu}
  ensure_python && systemd_required && singbox_required || return
  if [[ ! -d /etc/singbox-deploy/nodes ]] || ! compgen -G '/etc/singbox-deploy/nodes/*.json' >/dev/null;then
    echo '请先选择 1 安装本项目节点；本模块不会修改其他 sing-box 服务';return
  fi
  fetch relay-enhancement/relay_manager.py "$CACHE/relay_manager.py" || return
  case "$action" in
    wizard) python3 "$CACHE/relay_manager.py" --wizard;;
    restore) python3 "$CACHE/relay_manager.py" --restore;;
    batch) python3 "$CACHE/relay_manager.py" --batch;;
    *) python3 "$CACHE/relay_manager.py";;
  esac
}
landing_create() {
  ensure_python && systemd_required && singbox_required || return
  command -v openssl >/dev/null || { echo '缺少 openssl';return; }
  links_ready || return 1
  fetch relay-enhancement/landing_manager.py "$CACHE/landing_manager.py" || return
  PYTHONPATH=/usr/local/lib/singbox-deploy python3 "$CACHE/landing_manager.py"
}
landing_manage() {
  ensure_python && systemd_required && singbox_required || return
  fetch relay-enhancement/landing_control.py "$CACHE/landing_control.py" || return
  python3 "$CACHE/landing_control.py"
}
status() {
  echo '=== sing-box ==='
  singbox_version || echo '核心未安装或运行异常，请选择 1 修复'
  echo '=== 本项目普通节点 ==='
  local f id
  for f in /etc/singbox-deploy/nodes/*.json;do
    [[ -f "$f" ]] || continue
    id=${f##*/};id=${id%.json}
    printf '%s | ' "$id"
    systemctl is-active "singbox-deploy-$id.service" 2>/dev/null || true
  done
  echo '=== 本项目落地节点 ==='
  for f in /etc/singbox-deploy-v2/nodes/*.json;do
    [[ -f "$f" ]] || continue
    id=${f##*/};id=${id%.json}
    printf '%s | ' "$id"
    systemctl is-active "singbox-landing-$id.service" 2>/dev/null || true
  done
  echo '=== 备份目录（只显示文件名，不输出凭据） ==='
  for d in /root/singbox-deploy-backups /etc/singbox-deploy/relay-backups /etc/singbox-deploy-v2/backups;do
    if [[ -d "$d" ]];then echo "$d";find "$d" -maxdepth 1 -type f -printf '  %f\n' | tail -20;fi
  done
  echo '提示：原 Neburst 专用 /etc/sing-box/config.json 不由此通用菜单管理。'
}
remote_relay_manage() {
  local host port user target remote_cmd
  command -v ssh >/dev/null 2>&1 || { echo '缺少 SSH 客户端（openssh-client）';return 1; }
  read -r -p '远程中转 VPS IP/域名: ' host
  if [[ ! "$host" =~ ^[a-zA-Z0-9._:-]+$ || "$host" == -* ]];then echo '地址格式无效';return 1;fi
  read -r -p 'SSH 端口 [22]: ' port
  port=${port:-22}
  if [[ ! "$port" =~ ^[0-9]+$ ]] || ((10#$port<1 || 10#$port>65535));then echo 'SSH 端口无效';return 1;fi
  read -r -p 'SSH 用户 [root]: ' user
  user=${user:-root}
  [[ "$user" =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] || { echo 'SSH 用户名无效';return 1; }
  if [[ "$user" != root ]];then echo '当前仅支持 root SSH 登录（远程节点配置需要 root）';return 1;fi
  target="$user@$host"
  echo "即将通过 SSH 登录 $target:$port"
  echo '首次连接请核对远程 SSH 主机指纹；不会禁用主机密钥验证。'
  echo '远程端需已通过本项目安装入口节点。'
  echo '进入远程菜单后，选择 9 批量设置落地；没有落地时先添加 Akile HY2 URI。'
  echo '提示：Akile HY2 URI 在 /etc/singbox-deploy-v2/nodes/*.link，包含密码，勿公开。'
  read -r -p '确认连接？输入 YES: ' confirm_remote
  [[ "$confirm_remote" == YES ]] || { echo '已取消';return 0; }
  remote_cmd='command -v curl >/dev/null 2>&1 && bash -c "$(curl -fsSL https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/relay/sb.sh)"'
  ssh -tt -p "$port" -o ConnectTimeout=10 -o StrictHostKeyChecking=ask -- "$target" "$remote_cmd"
}
# Xray dependencies are installed only when the independent Xray menu is selected.
xray_missing_deps(){
  local ip_pkg=$1
  if ! command -v python3 >/dev/null 2>&1 ||
     ! python3 -c 'import sys, ssl, fcntl, zipfile, urllib.request; sys.exit(0 if sys.version_info >= (3, 8) else 1)' >/dev/null 2>&1; then
    printf '%s\n' python3
  fi
  if ! command -v curl >/dev/null 2>&1 || ! curl --version >/dev/null 2>&1; then printf '%s\n' curl; fi
  if ! command -v openssl >/dev/null 2>&1 || ! openssl version >/dev/null 2>&1; then printf '%s\n' openssl; fi
  if ! command -v ss >/dev/null 2>&1 || ! ss -V >/dev/null 2>&1; then printf '%s\n' "$ip_pkg"; fi
  if [[ ! -s /etc/ssl/certs/ca-certificates.crt &&
        ! -s /etc/pki/tls/certs/ca-bundle.crt &&
        ! -s /etc/ssl/cert.pem ]]; then
    printf '%s\n' ca-certificates
  fi
  return 0
}
xray_ensure_deps() (
  [[ -d /run/systemd/system ]] && command -v systemctl >/dev/null 2>&1 ||
    { echo 'Xray 模块需要运行中的 systemd；原 sing-box 功能仍可使用' >&2; return 1; }
  local ID='' manager ip_pkg
  local -a missing=()
  if [[ ! -r /etc/os-release ]]; then echo '无法识别 Linux 系统' >&2; return 1; fi
  . /etc/os-release
  case "$ID" in
    debian|ubuntu) manager=apt-get; ip_pkg=iproute2;;
    rocky) manager=dnf; ip_pkg=iproute;;
    alpine) manager=apk; ip_pkg=iproute2;;
    *) echo "Xray 自动依赖安装暂不支持系统: $ID" >&2; return 1;;
  esac
  mapfile -t missing < <(xray_missing_deps "$ip_pkg")
  ((${#missing[@]})) || return 0
  printf '检测到 Xray 依赖缺失或异常，自动安装: %s\n' "${missing[*]}"
  if ! command -v "$manager" >/dev/null 2>&1; then
    echo "缺少系统包管理器: $manager" >&2; return 1
  fi
  case "$manager" in
    apt-get)
      if ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get -o Acquire::Retries=2 -o APT::Update::Error-Mode=any update ||
         ! DEBIAN_FRONTEND=noninteractive NEEDRESTART_MODE=l apt-get install -y --no-install-recommends --no-upgrade "${missing[@]}"; then
        echo 'Xray 依赖安装失败，请检查 APT 软件源、网络或磁盘空间；未启动 Xray' >&2; return 1
      fi;;
    dnf)
      if ! dnf -y --setopt=install_weak_deps=False install "${missing[@]}"; then
        echo 'Xray 依赖安装失败，请检查 DNF 软件源、网络或磁盘空间；未启动 Xray' >&2; return 1
      fi;;
    apk)
      if ! apk add --no-cache "${missing[@]}"; then
        echo 'Xray 依赖安装失败，请检查 APK 软件源、网络或磁盘空间；未启动 Xray' >&2; return 1
      fi;;
  esac
  hash -r
  mapfile -t missing < <(xray_missing_deps "$ip_pkg")
  if ((${#missing[@]})); then
    printf 'Xray 依赖安装后仍不可用: %s（Python 需要 3.8+）；未启动 Xray\n' "${missing[*]}" >&2
    return 1
  fi
  echo 'Xray 依赖检查通过'
)
xray_menu(){
  local cache=/usr/local/lib/singbox-deploy/xray_manager.py tmp
  xray_ensure_deps || return 1
  links_ready || return 1
  mkdir -p /usr/local/lib/singbox-deploy
  tmp=$(mktemp /usr/local/lib/singbox-deploy/.xray-XXXXXX) || return 1
  if command -v curl >/dev/null 2>&1 && curl -fsSL --connect-timeout 8 --max-time 45 "https://raw.githubusercontent.com/louxiaxiolei/singbox-deploy/relay/xray_manager.py" -o "$tmp" &&
     python3 -c 'import sys; compile(open(sys.argv[1],"rb").read(), sys.argv[1], "exec")' "$tmp"; then
    chmod 700 "$tmp" && mv -f "$tmp" "$cache" || { rm -f "$tmp"; return 1; }
  else
    echo 'Xray 模块更新失败，尝试本地缓存。'
  fi
  rm -f "$tmp"
  [[ -s "$cache" ]] || { echo '暂无缓存，请联网后再试'; return 1; }
  PYTHONPATH=/usr/local/lib/singbox-deploy python3 "$cache"
}
while true;do
  echo
  echo '====== Sing-box 一键管理 ======'
  echo '1. 安装主流代理节点'
  echo '2. 查看、管理已有节点'
  echo '3. 一键配置中转（选择节点 → 落地 → 测试 → 启用）'
  echo '4. 恢复节点直连'
  echo '5. 创建落地节点'
  echo '6. 管理落地节点（停用 / 启用 / 删除）'
  echo '7. 查看运行状态和备份' 
  echo '8. 中转高级管理（添加/查看/删除落地）'
  echo '9. 批量设置本机多个入口使用同一落地'
  echo '10. 通过 SSH 管理远程中转 VPS（Akile 落地）'
  echo '11. 独立 Xray / XHTTP 管理'
  echo '12. 节点链接校验 / 二维码 / TXT 导出'
  echo '0. 退出'
  read -r -p '请选择: ' choice || exit 0
  case "$choice" in
    1) ensure_curl && node_install || true;;
    2) ensure_curl && node_install || true;;
    3) ensure_curl && relay_menu wizard || true;;
    4) ensure_curl && relay_menu restore || true;;
    5) ensure_curl && landing_create || true;;
    6) ensure_curl && landing_manage || true;;
    7) status;;
    8) ensure_curl && relay_menu || true;;
    9) ensure_curl && relay_menu batch || true;;
    10) remote_relay_manage || true;;
    11) xray_menu || true;;
    12) links_menu || true;;
    0) exit 0;;
    *) echo '无效选项';;
  esac
done
