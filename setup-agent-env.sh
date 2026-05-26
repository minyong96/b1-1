#!/usr/bin/env bash
set -euo pipefail

# ============================================================
# Agent App OrbStack Setup Script
# final version:
# - minimal packages
# - firewalld
# - Ubuntu ssh.socket support
# - binary-only app execution: agent-app-linux-x86 / agent-app-linux-arm64
# - macOS zip metadata cleanup
# - AGENT_KEY_PATH is key directory
# - secret.key is created for actual binary check
# - t_secret.key is also created for assignment evidence compatibility
# - background app start with strict checks
# ============================================================

INPUT_APP_PATH="${1:-}"

ADMIN_USER="agent-admin"
DEV_USER="agent-dev"
TEST_USER="agent-test"

COMMON_GROUP="agent-common"
CORE_GROUP="agent-core"

AGENT_HOME="/home/${ADMIN_USER}/agent-app"
AGENT_PORT="15034"
AGENT_UPLOAD_DIR="${AGENT_HOME}/upload_files"
AGENT_KEY_DIR="${AGENT_HOME}/api_keys"
AGENT_KEY_PATH="${AGENT_KEY_DIR}"
AGENT_KEY_FILE="${AGENT_KEY_DIR}/secret.key"
AGENT_LEGACY_KEY_FILE="${AGENT_KEY_DIR}/t_secret.key"
AGENT_LOG_DIR="/var/log/agent-app"

AGENT_ENV_FILE="${AGENT_HOME}/.agent-env"
AGENT_BIN_DIR="${AGENT_HOME}/bin"
START_SCRIPT="${AGENT_BIN_DIR}/start-agent.sh"
MONITOR_SCRIPT="${AGENT_BIN_DIR}/monitor.sh"

STAGING_DIR="/tmp/agent-app-staging"
STAGING_ZIP="/tmp/agent-app.zip"

APP_STDOUT_LOG="${AGENT_LOG_DIR}/agent-app.out"
APP_PID_FILE="${AGENT_LOG_DIR}/agent-app.pid"

SETUP_LOG="/tmp/setup-agent-env.$(date +%Y%m%d%H%M%S).log"
exec > >(tee -a "${SETUP_LOG}") 2>&1
trap 'echo "[ERROR] Setup failed at line ${LINENO}. Log: ${SETUP_LOG}" >&2' ERR

info() { echo "[INFO] $*"; }
ok() { echo "[OK] $*"; }
warn() { echo "[WARNING] $*"; }
fail() { echo "[ERROR] $*" >&2; exit 1; }

require_root() {
  if [[ "${EUID}" -ne 0 ]]; then
    fail "Run with sudo. Example: sudo bash setup-agent-env-final.sh /Users/minyoing/Downloads/agent-app.zip"
  fi
}

resolve_input_path() {
  local input="$1"

  if [[ -z "${input}" ]]; then
    fail "agent-app zip or directory path is required. Example: sudo bash setup-agent-env-final.sh /Users/minyoing/Downloads/agent-app.zip"
  fi

  if [[ -e "${input}" ]]; then
    echo "${input}"
    return 0
  fi

  if [[ "${input}" == /Users/* ]]; then
    local orb_path="/mnt/mac${input}"
    if [[ -e "${orb_path}" ]]; then
      echo "${orb_path}"
      return 0
    fi
  fi

  fail "Input path not found: ${input}"
}

install_packages() {
  info "Installing minimal required packages..."

  export DEBIAN_FRONTEND=noninteractive

  apt-get update -y
  apt-get install -y \
    unzip \
    zip \
    acl \
    firewalld \
    dbus \
    openssh-server \
    cron \
    procps \
    iproute2 \
    file \
    python3
}

prepare_app_zip() {
  local resolved_path="$1"

  rm -rf "${STAGING_DIR}"
  mkdir -p "${STAGING_DIR}"

  if [[ -f "${resolved_path}" ]]; then
    case "${resolved_path}" in
      *.zip)
        info "Copying app zip from: ${resolved_path}"
        cp "${resolved_path}" "${STAGING_ZIP}"
        ;;
      *)
        fail "File input must be .zip: ${resolved_path}"
        ;;
    esac
  elif [[ -d "${resolved_path}" ]]; then
    info "Input is directory. Creating zip from: ${resolved_path}"

    local parent_dir
    local base_name

    parent_dir="$(dirname "${resolved_path}")"
    base_name="$(basename "${resolved_path}")"

    rm -f "${STAGING_ZIP}"

    (
      cd "${parent_dir}"
      zip -qr "${STAGING_ZIP}" "${base_name}"
    )
  else
    fail "Unsupported input path: ${resolved_path}"
  fi

  [[ -f "${STAGING_ZIP}" ]] || fail "Failed to prepare staging zip: ${STAGING_ZIP}"
  ok "Prepared staging zip: ${STAGING_ZIP}"
}

create_groups_and_users() {
  info "Creating groups and users..."

  getent group "${COMMON_GROUP}" >/dev/null || groupadd "${COMMON_GROUP}"
  getent group "${CORE_GROUP}" >/dev/null || groupadd "${CORE_GROUP}"

  for user in "${ADMIN_USER}" "${DEV_USER}" "${TEST_USER}"; do
    if id "${user}" >/dev/null 2>&1; then
      info "User already exists: ${user}"
    else
      useradd -m -s /bin/bash "${user}"
      ok "Created user: ${user}"
    fi
  done

  usermod -aG "${COMMON_GROUP},${CORE_GROUP}" "${ADMIN_USER}"
  usermod -aG "${COMMON_GROUP},${CORE_GROUP}" "${DEV_USER}"
  usermod -aG "${COMMON_GROUP}" "${TEST_USER}"

  ok "Users/groups configured"
}

configure_ssh() {
  info "Configuring SSH..."

  local sshd_config="/etc/ssh/sshd_config"
  local ssh_port="20022"

  if [[ ! -f "${sshd_config}" ]]; then
    warn "sshd_config not found. Skipping SSH config."
    return 0
  fi

  cp "${sshd_config}" "${sshd_config}.bak.$(date +%Y%m%d%H%M%S)"

  # 1) Make the main sshd config explicit.
  #    Do not rely on the default Port 22 being commented out.
  if grep -qE '^[#[:space:]]*Port[[:space:]]+' "${sshd_config}"; then
    sed -i "s/^[#[:space:]]*Port[[:space:]].*/Port ${ssh_port}/" "${sshd_config}"
  else
    echo "Port ${ssh_port}" >> "${sshd_config}"
  fi

  if grep -qE '^[#[:space:]]*PermitRootLogin[[:space:]]+' "${sshd_config}"; then
    sed -i 's/^[#[:space:]]*PermitRootLogin[[:space:]].*/PermitRootLogin no/' "${sshd_config}"
  else
    echo "PermitRootLogin no" >> "${sshd_config}"
  fi

  # 2) If sshd_config.d has an explicit Port 22, it can override or confuse
  #    the effective config/generator result. Make visible Port directives consistent.
  if [[ -d /etc/ssh/sshd_config.d ]]; then
    while IFS= read -r conf_file; do
      if grep -qE '^[[:space:]]*Port[[:space:]]+' "${conf_file}"; then
        cp "${conf_file}" "${conf_file}.bak.$(date +%Y%m%d%H%M%S)"
        sed -i "s/^[[:space:]]*Port[[:space:]].*/Port ${ssh_port}/" "${conf_file}"
      fi
    done < <(find /etc/ssh/sshd_config.d -type f -name '*.conf' 2>/dev/null | sort)
  fi

  mkdir -p /run/sshd

  # 3) Validate sshd config before touching the running service.
  if command -v sshd >/dev/null 2>&1; then
    sshd -t || fail "sshd config validation failed"
  fi

  # 4) Ubuntu 22.04 may use systemd socket activation.
  #    In that case, ssh.socket itself can own the LISTEN port, not sshd.
  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^ssh\.socket'; then
    info "Detected ssh.socket. Applying systemd socket override for port ${ssh_port}..."

    mkdir -p /etc/systemd/system/ssh.socket.d

    cat > /etc/systemd/system/ssh.socket.d/listen.conf <<EOF
[Socket]
ListenStream=
ListenStream=0.0.0.0:${ssh_port}
ListenStream=[::]:${ssh_port}
EOF

    systemctl daemon-reload || fail "systemctl daemon-reload failed"

    # Stop both units first so the old sshd process cannot keep :22 open.
    systemctl stop ssh 2>/dev/null || true
    systemctl stop sshd 2>/dev/null || true
    systemctl stop ssh.socket 2>/dev/null || true

    # If a stale sshd still owns :22, terminate only that listener.
    # This is mainly for local VM/container practice environments.
    if ss -tulnp 2>/dev/null | grep -qE ':(22)\s+.*sshd'; then
      warn "Stale sshd is still listening on 22. Terminating old sshd listener..."
      local stale_pids
      stale_pids="$(ss -tulnp 2>/dev/null \
        | awk '/:22[[:space:]]/ && /sshd/ {print}' \
        | sed -n 's/.*pid=\([0-9][0-9]*\).*/\1/p' \
        | sort -u \
        | tr '\n' ' ')"

      if [[ -n "${stale_pids}" ]]; then
        # shellcheck disable=SC2086
        kill ${stale_pids} 2>/dev/null || true
        sleep 1
      fi
    fi

    systemctl enable ssh.socket 2>/dev/null || true
    systemctl start ssh.socket || fail "Failed to start ssh.socket"

    # Start ssh.service if available, but do not hide a hard failure when neither unit works.
    systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || true
  else
    info "ssh.socket not detected. Restarting ssh service directly..."

    if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -qE '^ssh\.service|^sshd\.service'; then
      systemctl daemon-reload || fail "systemctl daemon-reload failed"
      systemctl enable ssh 2>/dev/null || systemctl enable sshd 2>/dev/null || true
      systemctl restart ssh 2>/dev/null || systemctl restart sshd 2>/dev/null || fail "Failed to restart SSH service"
    else
      service ssh restart 2>/dev/null || service sshd restart 2>/dev/null || fail "SSH service restart failed"
    fi
  fi

  ok "SSH config updated: Port ${ssh_port}, PermitRootLogin no"

  echo
  echo "====== SSH CONFIG CHECK ======"
  grep -E '^(Port|PermitRootLogin)' "${sshd_config}" || true

  if [[ -d /etc/ssh/sshd_config.d ]]; then
    grep -RniE '^[[:space:]]*Port[[:space:]]+' /etc/ssh/sshd_config.d 2>/dev/null || true
  fi

  echo
  echo "====== SSH EFFECTIVE CONFIG CHECK ======"
  if command -v sshd >/dev/null 2>&1; then
    sshd -T 2>/dev/null | grep -Ei '^(port|permitrootlogin)\b' || true
  fi

  echo
  echo "====== SSH SOCKET CONFIG CHECK ======"
  systemctl cat ssh.socket 2>/dev/null || true

  echo
  echo "====== SSH LISTEN CHECK ======"
  ss -tulnp 2>/dev/null | grep -E ':(20022|22)\s' || true

  # 5) Hard verification: the assignment requires SSH on 20022, not 22.
  if ! ss -tulnp 2>/dev/null | grep -qE ':20022\s'; then
    fail "SSH is not listening on ${ssh_port}. Check: systemctl status ssh.socket ssh"
  fi

  if ss -tulnp 2>/dev/null | grep -qE ':22\s'; then
    fail "SSH is still listening on 22. Old sshd/socket was not fully replaced."
  fi

  ok "SSH is listening only on ${ssh_port}"
}

configure_firewall() {
  info "Configuring firewalld..."

  if ! command -v firewall-cmd >/dev/null 2>&1; then
    warn "firewall-cmd not found. Skipping firewall setup."
    return 0
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^dbus\.service'; then
    systemctl start dbus 2>/dev/null || true
  else
    service dbus start 2>/dev/null || true
  fi

  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^firewalld\.service'; then
    systemctl enable firewalld 2>/dev/null || true
    systemctl restart firewalld 2>/dev/null || true
  else
    service firewalld restart 2>/dev/null || true
  fi

  if ! firewall-cmd --state >/dev/null 2>&1; then
    warn "firewalld is not running. OrbStack/container may limit firewall control."
    return 0
  fi

  local zone
  zone="$(firewall-cmd --get-default-zone 2>/dev/null || echo public)"

  info "Using firewalld zone: ${zone}"

  firewall-cmd --permanent --zone="${zone}" --remove-service=ssh 2>/dev/null || true
  firewall-cmd --permanent --zone="${zone}" --remove-port=22/tcp 2>/dev/null || true
  firewall-cmd --permanent --zone="${zone}" --remove-port=80/tcp 2>/dev/null || true
  firewall-cmd --permanent --zone="${zone}" --remove-port=443/tcp 2>/dev/null || true

  firewall-cmd --permanent --zone="${zone}" --add-port=20022/tcp
  firewall-cmd --permanent --zone="${zone}" --add-port="${AGENT_PORT}/tcp"
  firewall-cmd --reload

  ok "firewalld configured. Allowed ports: 20022/tcp, ${AGENT_PORT}/tcp"

  echo
  echo "====== FIREWALLD STATUS ======"
  firewall-cmd --state || true
  firewall-cmd --list-all || true
}

extract_app() {
  info "Extracting app..."

  rm -rf "${AGENT_HOME}"
  mkdir -p "${AGENT_HOME}"
  mkdir -p "${STAGING_DIR}"

  unzip -q "${STAGING_ZIP}" -d "${STAGING_DIR}"

  local top_dirs_count
  local first_entry

  top_dirs_count="$(find "${STAGING_DIR}" -mindepth 1 -maxdepth 1 -type d | wc -l | tr -d ' ')"
  first_entry="$(find "${STAGING_DIR}" -mindepth 1 -maxdepth 1 | head -n 1 || true)"

  if [[ "${top_dirs_count}" == "1" && -d "${first_entry}" ]]; then
    info "Detected single top-level directory: ${first_entry}"
    shopt -s dotglob
    cp -R "${first_entry}/"* "${AGENT_HOME}/"
    shopt -u dotglob
  else
    shopt -s dotglob
    cp -R "${STAGING_DIR}/"* "${AGENT_HOME}/"
    shopt -u dotglob
  fi

  rm -rf "${AGENT_HOME}/__MACOSX"
  find "${AGENT_HOME}" -name '._*' -delete
  find "${AGENT_HOME}" -name '.DS_Store' -delete

  rm -rf "${STAGING_DIR}"

  ok "App extracted to: ${AGENT_HOME}"

  echo
  echo "====== APP FILE CANDIDATES ======"
  find "${AGENT_HOME}" -maxdepth 4 -type f \
    ! -path "${AGENT_HOME}/bin/*" \
    ! -path "*/__MACOSX/*" \
    ! -name "._*" \
    ! -name ".DS_Store" \
    -exec file {} \; | sort || true
}

create_directories_and_env() {
  info "Creating directories/env/key..."

  mkdir -p "${AGENT_UPLOAD_DIR}"
  mkdir -p "${AGENT_KEY_DIR}"
  mkdir -p "${AGENT_LOG_DIR}"
  mkdir -p "${AGENT_BIN_DIR}"

  echo "agent_api_key_test" > "${AGENT_KEY_FILE}"
  echo "agent_api_key_test" > "${AGENT_LEGACY_KEY_FILE}"

  cat > "${AGENT_ENV_FILE}" <<EOF
export AGENT_HOME="${AGENT_HOME}"
export AGENT_PORT="${AGENT_PORT}"
export AGENT_UPLOAD_DIR="${AGENT_UPLOAD_DIR}"
export AGENT_KEY_PATH="${AGENT_KEY_PATH}"
export AGENT_LOG_DIR="${AGENT_LOG_DIR}"
EOF

  ok "Environment file created: ${AGENT_ENV_FILE}"
  ok "Key file created: ${AGENT_KEY_FILE}"
  ok "Legacy assignment key file also created: ${AGENT_LEGACY_KEY_FILE}"
}

create_start_script() {
  info "Creating start script..."

  cat > "${START_SCRIPT}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

ENV_FILE="/home/agent-admin/agent-app/.agent-env"

if [[ ! -f "${ENV_FILE}" ]]; then
  echo "[ERROR] env file not found: ${ENV_FILE}" >&2
  exit 1
fi

source "${ENV_FILE}"

cd "${AGENT_HOME}"

echo "====== AGENT APP START ======"
echo "AGENT_HOME=${AGENT_HOME}"
echo "AGENT_PORT=${AGENT_PORT}"
echo "AGENT_UPLOAD_DIR=${AGENT_UPLOAD_DIR}"
echo "AGENT_KEY_PATH=${AGENT_KEY_PATH}"
echo "AGENT_LOG_DIR=${AGENT_LOG_DIR}"
echo

ARCH="$(uname -m)"
echo "[INFO] Detected architecture: ${ARCH}"

if [[ "${ARCH}" == "x86_64" ]]; then
  APP_BIN="${AGENT_HOME}/agent-app-linux-x86"
elif [[ "${ARCH}" == "aarch64" || "${ARCH}" == "arm64" ]]; then
  APP_BIN="${AGENT_HOME}/agent-app-linux-arm64"
else
  echo "[ERROR] Unsupported architecture: ${ARCH}"
  exit 1
fi

if [[ ! -f "${APP_BIN}" ]]; then
  echo "[ERROR] App binary not found: ${APP_BIN}"
  echo "Available files:"
  find "${AGENT_HOME}" -maxdepth 3 -type f \
    ! -path "*/__MACOSX/*" \
    ! -name "._*" \
    ! -name ".DS_Store" \
    | sort
  exit 1
fi

chmod +x "${APP_BIN}"

echo "[INFO] Executing app binary: ${APP_BIN}"
exec "${APP_BIN}"
EOF

  chmod 750 "${START_SCRIPT}"
  ok "Start script created: ${START_SCRIPT}"
}

create_monitor_script() {
  info "Creating monitor script..."

  cat > "${MONITOR_SCRIPT}" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail

AGENT_HOME="${AGENT_HOME:-/home/agent-admin/agent-app}"
AGENT_PORT="${AGENT_PORT:-15034}"
AGENT_LOG_DIR="${AGENT_LOG_DIR:-/var/log/agent-app}"

LOG_FILE="${AGENT_LOG_DIR}/monitor.log"

CPU_THRESHOLD="20"
MEM_THRESHOLD="10"
DISK_THRESHOLD="80"

timestamp() {
  date '+%Y-%m-%d %H:%M:%S'
}

rotate_log_if_needed() {
  local max_size=$((10 * 1024 * 1024))
  local max_files=10

  mkdir -p "${AGENT_LOG_DIR}"

  if [[ ! -f "${LOG_FILE}" ]]; then
    touch "${LOG_FILE}"
    return 0
  fi

  local size
  size="$(stat -c%s "${LOG_FILE}" 2>/dev/null || echo 0)"

  if (( size < max_size )); then
    return 0
  fi

  for ((i=max_files-1; i>=1; i--)); do
    if [[ -f "${LOG_FILE}.${i}" ]]; then
      mv "${LOG_FILE}.${i}" "${LOG_FILE}.$((i+1))"
    fi
  done

  mv "${LOG_FILE}" "${LOG_FILE}.1"
  touch "${LOG_FILE}"
}

find_agent_pid() {
  local pid=""

  pid="$(pgrep -f 'agent-app-linux-x86|agent-app-linux-arm64' | head -n 1 || true)"

  if [[ -z "${pid}" ]]; then
    pid="$(pgrep -f "${AGENT_HOME}" | grep -v "$$" | head -n 1 || true)"
  fi

  echo "${pid}"
}

check_port() {
  ss -tuln 2>/dev/null | grep -q ":${AGENT_PORT} "
}



check_firewall() {
  if command -v firewall-cmd >/dev/null 2>&1; then
    if firewall-cmd --state 2>/dev/null | grep -qi "running"; then
      echo "[OK] firewalld is active"
      return 0
    fi
  fi

  if command -v systemctl >/dev/null 2>&1; then
    if systemctl is-active --quiet firewalld 2>/dev/null; then
      echo "[OK] firewalld is active"
      return 0
    fi
  fi

  if pgrep -f 'firewalld' >/dev/null 2>&1; then
    echo "[OK] firewalld is active"
    return 0
  fi

  echo "[WARNING] firewalld is not active"
}



read_cpu_total_idle() {
  awk '/^cpu / {
    idle=$5
    total=0
    for (i=2; i<=NF; i++) total += $i
    print total, idle
  }' /proc/stat
}

get_cpu_usage() {
  local first second
  first="$(read_cpu_total_idle)"
  sleep 0.2
  second="$(read_cpu_total_idle)"

  awk -v a="${first}" -v b="${second}" '
    BEGIN {
      split(a, x, " ")
      split(b, y, " ")

      total_diff = y[1] - x[1]
      idle_diff = y[2] - x[2]

      if (total_diff <= 0) {
        printf "0.0"
      } else {
        printf "%.1f", (100 * (total_diff - idle_diff) / total_diff)
      }
    }
  '
}

get_mem_usage() {
  free | awk '/Mem:/ { printf "%.1f", ($3/$2)*100 }'
}

get_disk_usage() {
  df / | awk 'NR==2 { gsub("%", "", $5); print $5 }'
}

print_warning_if_needed() {
  local label="$1"
  local value="$2"
  local threshold="$3"

  if awk -v v="${value}" -v t="${threshold}" 'BEGIN { exit !(v > t) }'; then
    echo "[WARNING] ${label} threshold exceeded (${value}% > ${threshold}%)"
  fi
}

rotate_log_if_needed

PID="$(find_agent_pid)"

echo "====== SYSTEM MONITOR RESULT ======"
echo
echo "[HEALTH CHECK]"

if [[ -z "${PID}" ]]; then
  echo "Checking process 'agent-app-linux-x86 or agent-app-linux-arm64'... [FAIL]"
  exit 1
else
  echo "Checking process 'agent-app-linux-x86 or agent-app-linux-arm64'... [OK] (PID: ${PID})"
fi

if check_port; then
  echo "Checking port ${AGENT_PORT}... [OK]"
else
  echo "Checking port ${AGENT_PORT}... [FAIL]"
  exit 1
fi

echo
echo "[FIREWALL]"
check_firewall

CPU_USAGE="$(get_cpu_usage)"
MEM_USAGE="$(get_mem_usage)"
DISK_USED="$(get_disk_usage)"

echo
echo "[RESOURCE MONITORING]"
echo "CPU Usage : ${CPU_USAGE}%"
echo "MEM Usage : ${MEM_USAGE}%"
echo "DISK Used  : ${DISK_USED}%"

echo
print_warning_if_needed "CPU" "${CPU_USAGE}" "${CPU_THRESHOLD}"
print_warning_if_needed "MEM" "${MEM_USAGE}" "${MEM_THRESHOLD}"
print_warning_if_needed "DISK_USED" "${DISK_USED}" "${DISK_THRESHOLD}"

LOG_LINE="[$(timestamp)] PID:${PID} CPU:${CPU_USAGE}% MEM:${MEM_USAGE}% DISK_USED:${DISK_USED}%"
echo "${LOG_LINE}" >> "${LOG_FILE}"

echo
echo "[INFO] Log appended: ${LOG_FILE}"
EOF

  chmod 750 "${MONITOR_SCRIPT}"
  ok "Monitor script created: ${MONITOR_SCRIPT}"
}

apply_permissions() {
  info "Applying ownership, permissions, ACL..."

  chown "${ADMIN_USER}:${ADMIN_USER}" "/home/${ADMIN_USER}"
  chmod 750 "/home/${ADMIN_USER}"

  touch "/home/${ADMIN_USER}/.bash_profile"
  chown "${ADMIN_USER}:${ADMIN_USER}" "/home/${ADMIN_USER}/.bash_profile"
  chmod 644 "/home/${ADMIN_USER}/.bash_profile"

  chown -R "${ADMIN_USER}:${COMMON_GROUP}" "${AGENT_HOME}"
  chown -R "${ADMIN_USER}:${COMMON_GROUP}" "${AGENT_UPLOAD_DIR}"
  chown -R "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_KEY_DIR}"
  chown -R "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_LOG_DIR}"

  chown "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_BIN_DIR}"
  chmod 750 "${AGENT_BIN_DIR}"

  chown "${ADMIN_USER}:${CORE_GROUP}" "${START_SCRIPT}"
  chmod 750 "${START_SCRIPT}"

  chown "${DEV_USER}:${CORE_GROUP}" "${MONITOR_SCRIPT}"
  chmod 750 "${MONITOR_SCRIPT}"

  chown "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_ENV_FILE}"
  chmod 640 "${AGENT_ENV_FILE}"

  chown "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_KEY_FILE}"
  chmod 660 "${AGENT_KEY_FILE}"

  chown "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_LEGACY_KEY_FILE}"
  chmod 660 "${AGENT_LEGACY_KEY_FILE}"

  chmod +x "${AGENT_HOME}/agent-app-linux-x86" 2>/dev/null || true
  chmod +x "${AGENT_HOME}/agent-app-linux-arm64" 2>/dev/null || true

  chmod 750 "${AGENT_HOME}"
  chmod 770 "${AGENT_UPLOAD_DIR}"
  chmod 770 "${AGENT_KEY_DIR}"
  chmod 770 "${AGENT_LOG_DIR}"

  setfacl -m "g:${COMMON_GROUP}:rwx" "${AGENT_UPLOAD_DIR}"
  setfacl -m "d:g:${COMMON_GROUP}:rwx" "${AGENT_UPLOAD_DIR}"

  setfacl -m "g:${CORE_GROUP}:rwx" "${AGENT_KEY_DIR}"
  setfacl -m "d:g:${CORE_GROUP}:rwx" "${AGENT_KEY_DIR}"

  setfacl -m "g:${CORE_GROUP}:rwx" "${AGENT_LOG_DIR}"
  setfacl -m "d:g:${CORE_GROUP}:rwx" "${AGENT_LOG_DIR}"

  setfacl -x "u:${TEST_USER}" "${AGENT_KEY_DIR}" 2>/dev/null || true
  setfacl -x "u:${TEST_USER}" "${AGENT_LOG_DIR}" 2>/dev/null || true

  ok "Permissions and ACL applied"
}

register_cron() {
  info "Registering cron for ${ADMIN_USER}..."

  local cron_line
  cron_line="* * * * * AGENT_HOME=${AGENT_HOME} AGENT_PORT=${AGENT_PORT} AGENT_LOG_DIR=${AGENT_LOG_DIR} ${MONITOR_SCRIPT} >> ${AGENT_LOG_DIR}/monitor-cron.out 2>&1"

  sudo -u "${ADMIN_USER}" bash -c "
    crontab -l 2>/dev/null | grep -v '${MONITOR_SCRIPT}' > /tmp/${ADMIN_USER}-cron || true
    echo '${cron_line}' >> /tmp/${ADMIN_USER}-cron
    crontab /tmp/${ADMIN_USER}-cron
    rm -f /tmp/${ADMIN_USER}-cron
  "

  if command -v systemctl >/dev/null 2>&1 && systemctl list-unit-files | grep -q '^cron\.service'; then
    systemctl enable cron 2>/dev/null || true
    systemctl restart cron 2>/dev/null || true
  else
    service cron restart 2>/dev/null || warn "cron service restart failed"
  fi

  ok "Cron registered"
}

start_agent_app_background() {
  info "Starting agent app in background as ${ADMIN_USER}..."

  mkdir -p "${AGENT_LOG_DIR}"
  touch "${APP_STDOUT_LOG}"

  chown -R "${ADMIN_USER}:${CORE_GROUP}" "${AGENT_LOG_DIR}"
  chmod 770 "${AGENT_LOG_DIR}"
  chmod 660 "${APP_STDOUT_LOG}"

  [[ -x "${START_SCRIPT}" ]] || fail "Start script is not executable: ${START_SCRIPT}"
  [[ -r "${AGENT_ENV_FILE}" ]] || fail "Env file is not readable: ${AGENT_ENV_FILE}"

  echo
  echo "====== START SCRIPT DRY RUN CHECK ======"
  sudo -u "${ADMIN_USER}" -g "${CORE_GROUP}" bash -c "
    source '${AGENT_ENV_FILE}'
    echo AGENT_HOME=\$AGENT_HOME
    echo AGENT_PORT=\$AGENT_PORT
    echo AGENT_UPLOAD_DIR=\$AGENT_UPLOAD_DIR
    echo AGENT_KEY_PATH=\$AGENT_KEY_PATH
    echo AGENT_LOG_DIR=\$AGENT_LOG_DIR
    echo ARCH=\$(uname -m)
    test -d \"\$AGENT_HOME\"
    test -d \"\$AGENT_KEY_PATH\"
    test -r \"\$AGENT_KEY_PATH/secret.key\"
    test -w \"\$AGENT_LOG_DIR\"
  "

  if [[ -f "${APP_PID_FILE}" ]]; then
    local old_pid
    old_pid="$(cat "${APP_PID_FILE}" 2>/dev/null || true)"

    if [[ -n "${old_pid}" ]] && kill -0 "${old_pid}" 2>/dev/null; then
      warn "Stopping existing agent app process: ${old_pid}"
      kill "${old_pid}" 2>/dev/null || true
      sleep 1
    fi
  fi

  : > "${APP_STDOUT_LOG}"

  sudo -u "${ADMIN_USER}" -g "${CORE_GROUP}" bash -c "
    source '${AGENT_ENV_FILE}'
    nohup '${START_SCRIPT}' > '${APP_STDOUT_LOG}' 2>&1 &
    echo \$! > '${APP_PID_FILE}'
  "

  chown "${ADMIN_USER}:${CORE_GROUP}" "${APP_PID_FILE}" 2>/dev/null || true
  chmod 660 "${APP_PID_FILE}" 2>/dev/null || true

  sleep 3

  echo
  echo "====== BACKGROUND APP OUTPUT: ${APP_STDOUT_LOG} ======"
  tail -n 160 "${APP_STDOUT_LOG}" || true

  echo
  echo "====== BACKGROUND PROCESS CHECK ======"

  local app_pid
  app_pid="$(cat "${APP_PID_FILE}" 2>/dev/null || true)"
  echo "APP_PID=${app_pid}"

  if [[ -z "${app_pid}" ]] || ! kill -0 "${app_pid}" 2>/dev/null; then
    fail "Agent process is not running. Check log: ${APP_STDOUT_LOG}"
  fi

  ok "Agent process is running: ${app_pid}"

  echo
  echo "====== BACKGROUND PORT CHECK ======"

  if ss -tulnp 2>/dev/null | grep -q ":${AGENT_PORT} "; then
    ss -tulnp 2>/dev/null | grep ":${AGENT_PORT} " || true
    ok "Agent app is listening on port ${AGENT_PORT}"
  else
    fail "Agent process exists, but port ${AGENT_PORT} is not listening. Check log: ${APP_STDOUT_LOG}"
  fi
}

print_background_only_summary() {
  echo
  echo "============================================================"
  echo " BACKGROUND APP STARTED"
  echo "============================================================"
  echo
  echo "[SETUP LOG]"
  echo "  ${SETUP_LOG}"
  echo
  echo "[APP BACKGROUND]"
  echo "  APP_LOG      : ${APP_STDOUT_LOG}"
  echo "  APP_PID_FILE : ${APP_PID_FILE}"
  echo "  APP_PORT     : ${AGENT_PORT}"
  echo
  echo "[CHECK APP]"
  echo "  sudo tail -n 100 ${APP_STDOUT_LOG}"
  echo "  ss -tulnp | grep ${AGENT_PORT}"
  echo
  echo "[NOW YOU CAN RUN MONITOR]"
  echo "  sudo -u ${ADMIN_USER} -g ${CORE_GROUP} ${MONITOR_SCRIPT}"
  echo
}

main() {
  require_root

  echo "====== AGENT APP ORBSTACK SETUP START ======"
  echo "[SETUP LOG] ${SETUP_LOG}"

  local resolved_path
  resolved_path="$(resolve_input_path "${INPUT_APP_PATH}")"

  info "Input path    : ${INPUT_APP_PATH}"
  info "Resolved path : ${resolved_path}"

  install_packages
  prepare_app_zip "${resolved_path}"
  create_groups_and_users
  configure_ssh
  configure_firewall
  extract_app
  create_directories_and_env
  create_start_script
  create_monitor_script
  apply_permissions
  register_cron
  start_agent_app_background
  print_background_only_summary
}

main "$@"
