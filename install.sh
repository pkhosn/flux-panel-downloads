#!/bin/bash
set +x

# 获取系统架构
get_architecture() {
    ARCH=$(uname -m)
    case $ARCH in
        x86_64)
            echo "amd64"
            ;;
        aarch64|arm64)
            echo "arm64"
            ;;
        *)
            echo "amd64"  # 默认使用 amd64
            ;;
    esac
}

# 构建下载地址
build_download_url() {
    local ARCH=$(get_architecture)
    echo "https://github.com/pkhosn/flux-panel-downloads/releases/download/2.0.24-beta/gost-${ARCH}"
}

# 下载地址
DOWNLOAD_URL=$(build_download_url)
INSTALL_DIR="/etc/flux_agent"
COUNTRY=$(curl -fsS --connect-timeout 3 --max-time 5 https://ipinfo.io/country 2>/dev/null || true)
if [ "$COUNTRY" = "CN" ]; then
    # 拼接 URL
    DOWNLOAD_URL="https://gh-proxy.com/${DOWNLOAD_URL}"
fi

is_elf_binary() {
  local target_file="$1"
  [[ -s "$target_file" ]] || return 1
  local magic
  magic="$(head -c 4 "$target_file" | od -An -tx1 | tr -d ' \n')"
  [[ "$magic" == "7f454c46" ]]
}

# Use the same fallback for binaries and checksum files. Never disable TLS verification.
download_agent_asset() {
  local source_url="$1" output_path="$2" candidate part_path source_key result attempt previous_size current_size
  local -a candidates=("$source_url" "https://gh-proxy.com/$source_url" "https://ghproxy.net/$source_url")
  if [[ "$COUNTRY" == "CN" ]]; then
    candidates=("https://gh-proxy.com/$source_url" "https://ghproxy.net/$source_url" "$source_url")
  fi
  for candidate in "${candidates[@]}"; do
    source_key=$(printf '%s' "$candidate" | sha256sum)
    source_key=${source_key%% *}
    part_path="${output_path}.${source_key:0:12}.part"
    echo "📥 尝试下载: $candidate" >&2
    for attempt in 1 2; do
      previous_size=0
      [[ ! -f "$part_path" ]] || previous_size=$(wc -c < "$part_path")
      if curl -fL -C - --connect-timeout 5 --max-time 900 --speed-limit 16384 --speed-time 20 "$candidate" -o "$part_path"; then
        mv -f "$part_path" "$output_path" || return 1
        # Remove partial downloads from other sources only after success.
        rm -f "${output_path}."*.part
        return 0
      else
        result=$?
      fi
      current_size=0
      [[ ! -f "$part_path" ]] || current_size=$(wc -c < "$part_path")
      if [[ "$attempt" == 1 && "$current_size" -gt "$previous_size" ]] && [[ "$result" == 28 || "$result" == 18 || "$result" == 56 ]]; then
        echo "⚠️ 下载中断，优先从当前源断点续传..." >&2
      else
        break
      fi
    done
    # Some mirrors do not support Range; start fresh once in that case.
    if [[ "$result" == 33 || "$result" == 36 ]]; then
      rm -f "$part_path"
      if curl -fL --connect-timeout 5 --max-time 900 --speed-limit 16384 --speed-time 20 "$candidate" -o "$part_path"; then
        mv -f "$part_path" "$output_path" || return 1
        rm -f "${output_path}."*.part
        return 0
      fi
    fi
    echo "⚠️ 当前下载源失败，自动尝试下一个；已下载部分保留用于续传。" >&2
  done
  return 1
}

fetch_flux_agent_binary() {
  local output_path="$1"
  local expected_sha256
  local expected_version=2.0.24-beta
  local checksums checksum_path
  checksum_path=$(mktemp) || return 1
  if ! download_agent_asset "https://github.com/pkhosn/flux-panel-downloads/releases/download/${expected_version}/SHA256SUMS" "$checksum_path"; then
    rm -f "$checksum_path" "${checksum_path}."*.part
    echo "❌ 无法下载 Agent 校验文件；现有服务保持不变。"
    return 1
  fi
  checksums=$(cat "$checksum_path")
  rm -f "$checksum_path" "${checksum_path}."*.part
  expected_sha256=$(printf '%s\n' "$checksums" | awk -v name="gost-$(get_architecture)" '$2==name {print $1}')
  [[ "$expected_sha256" =~ ^[0-9a-f]{64}$ ]] || return 1
  echo "⬇️ 下载 flux_agent ${expected_version} 中..."
  if ! download_agent_asset "$(build_download_url)" "$output_path"; then
    echo "❌ Agent 下载失败，请稍后重试；现有程序与配置保持不变。"
    rm -f "$output_path"
    return 1
  fi
  if ! echo "$expected_sha256  $output_path" | sha256sum -c - >/dev/null; then
    echo "❌ Agent 文件校验失败，已停止安装。"
    rm -f "$output_path"
    return 1
  fi

  if ! is_elf_binary "$output_path"; then
    echo "❌ 下载结果不是有效 ELF 二进制。"
    return 1
  fi

  chmod +x "$output_path"
  if ! "$output_path" -V | grep -Fq "$expected_version"; then
    echo "❌ Agent 版本校验失败。"
    rm -f "$output_path"
    return 1
  fi
  return 0
}



# 显示菜单
show_menu() {
  echo "==============================================="
  echo "              管理脚本"
  echo "==============================================="
  echo "请选择操作："
  echo "1. 安装"
  echo "2. 更新"
  echo "3. 卸载"
  echo "4. 退出"
  echo "==============================================="
}

# 删除脚本自身
delete_self() {
  if [[ "${AUTO_DELETE_SCRIPT:-0}" != "1" ]]; then
    return 0
  fi
  echo ""
  echo "🗑️ 操作已完成，正在清理脚本文件..."
  SCRIPT_PATH="$(readlink -f "$0" 2>/dev/null || realpath "$0" 2>/dev/null || echo "$0")"
  sleep 1
  rm -f "$SCRIPT_PATH" && echo "✅ 脚本文件已删除" || echo "❌ 删除脚本文件失败"
}

# 检查并安装 tcpkill
check_and_install_tcpkill() {
  # 检查 tcpkill 是否已安装
  if command -v tcpkill &> /dev/null; then
    return 0
  fi

  # 检测操作系统类型
  OS_TYPE=$(uname -s)

  # 检查是否需要 sudo
  if [[ $EUID -ne 0 ]]; then
    SUDO_CMD="sudo"
  else
    SUDO_CMD=""
  fi

  if [[ "$OS_TYPE" == "Darwin" ]]; then
    if command -v brew &> /dev/null; then
      brew install dsniff &> /dev/null
    fi
    return 0
  fi

  # 检测 Linux 发行版并安装对应的包
  if [ -f /etc/os-release ]; then
    . /etc/os-release
    DISTRO=$ID
  elif [ -f /etc/redhat-release ]; then
    DISTRO="rhel"
  elif [ -f /etc/debian_version ]; then
    DISTRO="debian"
  else
    return 0
  fi

  case $DISTRO in
    ubuntu|debian)
      $SUDO_CMD apt update &> /dev/null
      $SUDO_CMD apt install -y dsniff &> /dev/null
      ;;
    centos|rhel|fedora)
      if command -v dnf &> /dev/null; then
        $SUDO_CMD dnf install -y dsniff &> /dev/null
      elif command -v yum &> /dev/null; then
        $SUDO_CMD yum install -y dsniff &> /dev/null
      fi
      ;;
    alpine)
      $SUDO_CMD apk add --no-cache dsniff &> /dev/null
      ;;
    arch|manjaro)
      $SUDO_CMD pacman -S --noconfirm dsniff &> /dev/null
      ;;
    opensuse*|sles)
      $SUDO_CMD zypper install -y dsniff &> /dev/null
      ;;
    gentoo)
      $SUDO_CMD emerge --ask=n net-analyzer/dsniff &> /dev/null
      ;;
    void)
      $SUDO_CMD xbps-install -Sy dsniff &> /dev/null
      ;;
  esac

  return 0
}


# 获取用户输入的配置参数
get_config_params() {
  if [[ -z "$SERVER_ADDR" || -z "$SECRET" ]]; then
    echo "请输入配置参数："

    if [[ -z "$SERVER_ADDR" ]]; then
      read -p "服务器地址: " SERVER_ADDR
    fi

    if [[ -z "$SECRET" ]]; then
      read -p "密钥: " SECRET
    fi

    if [[ -z "$SERVER_ADDR" || -z "$SECRET" ]]; then
      echo "❌ 参数不完整，操作取消。"
      exit 1
    fi
  fi
}

# 解析命令行参数
while getopts "a:s:p:r:n:" opt; do
  case $opt in
    a) SERVER_ADDR="$OPTARG" ;;
    s) SECRET="$OPTARG" ;;
    p) PROBE_PANEL_URL="$OPTARG" ;;
    r) PROBE_TOKEN="$OPTARG" ;;
    n) PROBE_NAME="$OPTARG" ;;
    *) echo "❌ 无效参数"; exit 1 ;;
  esac
done

# 探针安装复用现有服务；只接受新安装，避免覆盖已有节点身份。
register_probe() {
  if [[ -e "$INSTALL_DIR/config.json" || -e "$INSTALL_DIR/gost.json" || -e "$INSTALL_DIR/flux_agent" ]]; then
    echo "❌ 已存在 flux_agent 配置或程序，不能覆盖安装探针。"
    return 1
  fi
  if [[ ! "$PROBE_PANEL_URL" =~ ^https?://[^/[:space:]]+/?$ || ! "$PROBE_TOKEN" =~ ^[A-Za-z0-9_-]{43}$ ]]; then
    echo "❌ 面板地址或安装凭证无效。"
    return 1
  fi
  if ! command -v python3 >/dev/null 2>&1; then
    echo "❌ 探针注册需要 python3，请安装后重试。"
    return 1
  fi
  PROBE_NAME="${PROBE_NAME:-$(hostname)}"
  # Download and verify before consuming the one-use credential.
  PROBE_MODE=true
  DOWNLOAD_URL="https://github.com/pkhosn/flux-panel-downloads/releases/download/2.0.24-beta/gost-$(get_architecture)"
  mkdir -p "$INSTALL_DIR" || return 1
  fetch_flux_agent_binary "$INSTALL_DIR/flux_agent.new" || return 1
  local request response decoded
  request=$(PROBE_REG_TOKEN="$PROBE_TOKEN" PROBE_REG_NAME="$PROBE_NAME" python3 -c 'import json,os; print(json.dumps({"token":os.environ["PROBE_REG_TOKEN"],"name":os.environ["PROBE_REG_NAME"]}))') || return 1
  response=$(curl -fsS --connect-timeout 5 --max-time 15 -H 'Content-Type: application/json' --data-binary "$request" "${PROBE_PANEL_URL%/}/api/v1/probe/register") || {
    echo "❌ 注册失败，未安装服务；请检查网络，必要时重新生成安装命令。"
    return 1
  }
  decoded=$(printf '%s' "$response" | python3 -c 'import json,sys,re; r=json.load(sys.stdin); d=r.get("data") or {}; s=d.get("secret",""); assert r.get("code")==0 and re.fullmatch("[0-9a-f]{48}",s), r.get("msg","注册失败"); print(s)' 2>/dev/null) || {
    echo "❌ 安装凭证无效、已使用或注册失败，请重新生成命令。"
    return 1
  }
  SECRET="$decoded"
  SERVER_ADDR="${PROBE_PANEL_URL%/}"
  PROBE_MODE=true
  # 探针必须使用支持监控模式的版本，不能回退旧版监听程序。
  DOWNLOAD_URL="https://github.com/pkhosn/flux-panel-downloads/releases/download/2.0.24-beta/gost-$(get_architecture)"
}

# 安装功能
install_flux_agent() {
  echo "🚀 开始安装 flux_agent..."
  if [[ -n "$PROBE_PANEL_URL" || -n "$PROBE_TOKEN" ]]; then
    register_probe || exit 1
  fi
  get_config_params

    # 检查并安装 tcpkill
  check_and_install_tcpkill


  mkdir -p "$INSTALL_DIR"

  # 先构建新版本，失败时保留正在运行的旧服务。
  if [[ "${PROBE_MODE:-false}" != true ]] && ! fetch_flux_agent_binary "$INSTALL_DIR/flux_agent.new"; then
    echo "❌ 安装失败：无法获取有效的 flux_agent 二进制。"
    exit 1
  fi
  if [[ "${PROBE_MODE:-false}" == true ]] && ! "$INSTALL_DIR/flux_agent.new" -V 2>/dev/null | grep -Fq '2.0.24-beta'; then
    rm -f "$INSTALL_DIR/flux_agent.new"
    echo "❌ 下载的 Agent 不支持探针模式，安装终止。"
    exit 1
  fi
  if systemctl list-units --full -all | grep -Fq "flux_agent.service"; then
    echo "🔍 检测到已存在的flux_agent服务"
    systemctl stop flux_agent 2>/dev/null && echo "🛑 停止服务"
    systemctl disable flux_agent 2>/dev/null && echo "🚫 禁用自启"
  fi
  mv -f "$INSTALL_DIR/flux_agent.new" "$INSTALL_DIR/flux_agent"
  echo "✅ flux_agent 已就绪"

  # 打印版本
  echo "🔎 flux_agent 版本：$($INSTALL_DIR/flux_agent -V 2>/dev/null || echo 'unknown')"

  # 写入 config.json (安装时总是创建新的)
  CONFIG_FILE="$INSTALL_DIR/config.json"
  echo "📄 创建新配置: config.json"
  cat > "$CONFIG_FILE" <<EOF
{
  "addr": "$SERVER_ADDR",
  "secret": "$SECRET",
  "probe_mode": ${PROBE_MODE:-false}
}
EOF

  # 写入 gost.json
  GOST_CONFIG="$INSTALL_DIR/gost.json"
  if [[ -f "$GOST_CONFIG" ]]; then
    echo "⏭️ 跳过配置文件: gost.json (已存在)"
  else
    echo "📄 创建新配置: gost.json"
    cat > "$GOST_CONFIG" <<EOF
{}
EOF
  fi

  # 加强权限
  chmod 600 "$INSTALL_DIR"/*.json

  # 创建 systemd 服务
  SERVICE_FILE="/etc/systemd/system/flux_agent.service"
  cat > "$SERVICE_FILE" <<EOF
[Unit]
Description=Flux_agent Proxy Service
After=network-online.target
Wants=network-online.target

[Service]
WorkingDirectory=$INSTALL_DIR
ExecStart=$INSTALL_DIR/flux_agent
Restart=always
RestartSec=5
StartLimitIntervalSec=0

[Install]
WantedBy=multi-user.target
EOF

  # 启动服务
  systemctl daemon-reload
  systemctl enable flux_agent
  systemctl start flux_agent

  # 检查状态
  echo "🔄 检查服务状态..."
  if systemctl is-active --quiet flux_agent; then
    echo "✅ 安装完成，flux_agent服务已启动并设置为开机启动。"
    echo "📁 配置目录: $INSTALL_DIR"
    echo "🔧 服务状态: $(systemctl is-active flux_agent)"
  else
    echo "❌ flux_agent服务启动失败，请执行以下命令查看日志："
    echo "journalctl -u flux_agent -f"
  fi
}

# 更新功能
update_flux_agent() {
  echo "🔄 开始更新 flux_agent..."

  if [[ ! -d "$INSTALL_DIR" ]]; then
    echo "❌ flux_agent 未安装，请先选择安装。"
    return 1
  fi

  echo "📥 自动选择下载源，失败后切换并支持断点续传"

  # 检查并安装 tcpkill
  check_and_install_tcpkill

  # 先下载或编译新版本
  if ! fetch_flux_agent_binary "$INSTALL_DIR/flux_agent.new"; then
    echo "❌ 更新失败：无法获取有效的 flux_agent 二进制。"
    return 1
  fi

  # 停止服务
  if systemctl list-units --full -all | grep -Fq "flux_agent.service"; then
    echo "🛑 停止 flux_agent 服务..."
    systemctl stop flux_agent
  fi

  # 替换文件
  mv "$INSTALL_DIR/flux_agent.new" "$INSTALL_DIR/flux_agent"
  chmod +x "$INSTALL_DIR/flux_agent"

  # 打印版本
  echo "🔎 新版本：$($INSTALL_DIR/flux_agent -V 2>/dev/null || echo 'unknown')"

  # 重启服务
  echo "🔄 重启服务..."
  systemctl start flux_agent

  echo "✅ 更新完成，服务已重新启动。"
}

# 卸载功能
uninstall_flux_agent() {
  echo "🗑️ 开始卸载 flux_agent..."

  read -p "确认卸载 flux_agent 吗？此操作将删除所有相关文件 (y/N): " confirm
  if [[ "$confirm" != "y" && "$confirm" != "Y" ]]; then
    echo "❌ 取消卸载"
    return 0
  fi

  # Stop command delivery before clearing the kernel policy. Keep the service
  # definition until cleanup succeeds, so a failed uninstall remains recoverable.
  local was_active=0
  systemctl is-active --quiet flux_agent && was_active=1
  if systemctl list-units --full -all | grep -Fq "flux_agent.service"; then
    echo "🛑 停止服务..."
    systemctl stop flux_agent 2>/dev/null || return 1
  fi
  if [[ -f "$INSTALL_DIR/node-bandwidth.json" ]]; then
    if ! (cd "$INSTALL_DIR" && ./flux_agent -clear-node-bandwidth); then
      [[ "$was_active" == 1 ]] && systemctl start flux_agent
      echo "❌ 无法清理节点总限速，请先在面板取消限速后重试卸载"
      return 1
    fi
  fi
  systemctl disable flux_agent 2>/dev/null

  # 删除服务文件
  if [[ -f "/etc/systemd/system/flux_agent.service" ]]; then
    rm -f "/etc/systemd/system/flux_agent.service"
    echo "🧹 删除服务文件"
  fi

  # 删除安装目录
  if [[ -d "$INSTALL_DIR" ]]; then
    rm -rf "$INSTALL_DIR"
    echo "🧹 删除安装目录: $INSTALL_DIR"
  fi

  # 重载 systemd
  systemctl daemon-reload

  echo "✅ 卸载完成"
}

# 主逻辑
main() {
  # 如果提供了命令行参数，直接执行安装
  if [[ -n "$PROBE_PANEL_URL" || -n "$PROBE_TOKEN" || ( -n "$SERVER_ADDR" && -n "$SECRET" ) ]]; then
    install_flux_agent
    delete_self
    exit 0
  fi

  # 显示交互式菜单
  while true; do
    show_menu
    read -p "请输入选项 (1-4): " choice

    case $choice in
      1)
        install_flux_agent
        delete_self
        exit 0
        ;;
      2)
        update_flux_agent
        delete_self
        exit 0
        ;;
      3)
        uninstall_flux_agent
        delete_self
        exit 0
        ;;
      4)
        echo "👋 退出脚本"
        delete_self
        exit 0
        ;;
      *)
        echo "❌ 无效选项，请输入 1-4"
        echo ""
        ;;
    esac
  done
}

# 执行主函数
main
