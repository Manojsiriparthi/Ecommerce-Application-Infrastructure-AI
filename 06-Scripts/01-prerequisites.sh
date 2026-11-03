#!/usr/bin/env bash
# =============================================================================
# pip-project-ecommerce — Interactive Tool Installer
# =============================================================================
# Usage:
#   chmod +x install-tools.sh
#   ./install-tools.sh
#
# The script asks which tools you want, then installs only those.
# Supports Ubuntu and Amazon Linux for Nexus; other tool installers may be Ubuntu-only.
#
# Available tools:
#   docker      — Container runtime
#   git         — Version control
#   java        — Java 17 (required for Jenkins)
#   jenkins     — CI/CD server (runs as service, NOT docker container)
#   kubectl     — Kubernetes CLI
#   helm        — Kubernetes package manager
#   terraform   — Infrastructure as Code
#   awscli      — AWS CLI v2
#   trivy       — Container vulnerability scanner (runs via Docker)
#   sonarqube   — SAST code analysis (runs via Docker container)
#   prometheus  — Metrics collection (runs via Docker container)
#   grafana     — Metrics dashboards (runs via Docker container)
#   kind        — Local Kubernetes cluster (for testing only)
#   nexus       — Nexus Repository Manager (native systemd service)
#   jq          — JSON processor (lightweight, always useful)
#   yq          — YAML processor (used by CI pipeline)
#
# NOTE: SonarQube, Prometheus, Grafana, Trivy run as Docker containers.
#       You must install Docker first before selecting those tools.
# =============================================================================

set -euo pipefail

# ── Colours ──────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}  $1"; }
success() { echo -e "${GREEN}[OK]${NC}    $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}  $1"; }
header()  { echo -e "\n${BOLD}${BLUE}══════════════════════════════════════${NC}"; echo -e "${BOLD}${BLUE}  $1${NC}"; echo -e "${BOLD}${BLUE}══════════════════════════════════════${NC}"; }

# ── Root check ───────────────────────────────────────────────────────────────
if [[ $EUID -ne 0 ]]; then
  echo -e "${RED}Run as root or with sudo:${NC}  sudo ./install-tools.sh"
  exit 1
fi

# ── OS check ─────────────────────────────────────────────────────────────────
OS_ID="unknown"
if [[ -r /etc/os-release ]]; then
  . /etc/os-release
  OS_ID="${ID:-unknown}"
fi
if [[ "$OS_ID" != "ubuntu" && "$OS_ID" != "amzn" ]]; then
  warn "Detected OS '$OS_ID'. Nexus supports Ubuntu and Amazon Linux; other tool installers may need adjustments."
else
  info "Detected operating system: $PRETTY_NAME"
fi

# =============================================================================
# WELCOME BANNER
# =============================================================================
clear
echo -e "${BOLD}${GREEN}"
echo "  ╔═══════════════════════════════════════════════════╗"
echo "  ║   pip-project-ecommerce — Tool Installer          ║"
echo "  ║   Select only the tools you need for this server  ║"
echo "  ╚═══════════════════════════════════════════════════╝"
echo -e "${NC}"

echo -e "${YELLOW}Available tools (type the name, separated by spaces or commas):${NC}"
echo ""
echo -e "  ${BOLD}Core:${NC}"
echo "    docker      — Container runtime (install this first)"
echo "    git         — Version control"
echo "    jq          — JSON processor"
echo "    yq          — YAML processor"
echo "    awscli      — AWS CLI v2"
echo ""
echo -e "  ${BOLD}CI/CD Server (Jenkins machine):${NC}"
echo "    java        — Java 17 (required by Jenkins)"
echo "    jenkins     — CI/CD server (systemd service)"
echo "    terraform   — Infrastructure as Code"
echo "    kubectl     — Kubernetes CLI"
echo "    helm        — Kubernetes package manager"
echo "    trivy       — Vulnerability scanner (needs Docker)"
echo ""
echo -e "  ${BOLD}Code Quality (runs as Docker container):${NC}"
echo "    sonarqube   — SAST analysis server (needs Docker)"
echo ""
echo -e "  ${BOLD}Monitoring (standalone Docker on this server):${NC}"
echo "    prometheus  — Local metrics collection (needs Docker)"
echo "    grafana     — Local dashboards (needs Docker)"
echo ""
echo -e "  ${BOLD}Artifact Repository:${NC}"
echo "    nexus       — Nexus Repository Manager (ports 8083-8099)"
echo ""
echo -e "  ${BOLD}Local testing only:${NC}"
echo "    kind        — Local Kubernetes cluster"
echo ""
echo -e "${CYAN}Examples:${NC}"
echo "  docker git                    → install Docker and Git only"
echo "  java jenkins docker git       → Jenkins server setup"
echo "  docker sonarqube              → SonarQube on this machine"
echo "  nexus                         → Nexus Repository Manager"
echo "  docker kubectl helm awscli    → EKS management machine"
echo "  EKS ArgoCD: installed by 01-Infrastructure/modules/eks-addons"
echo "  EKS monitoring: Terraform in 01-Infrastructure/environments/prod"
echo ""

# ── Read user input ───────────────────────────────────────────────────────────
echo -ne "${BOLD}Which tools do you want to install? ${NC}"
read -r user_input

# Normalise: replace commas with spaces, lowercase, split into array
TOOLS=()
IFS=' ,' read -ra raw_tools <<< "$(echo "$user_input" | tr '[:upper:]' '[:lower:]')"
for t in "${raw_tools[@]}"; do
  [[ -n "$t" ]] && TOOLS+=("$t")
done

if [[ ${#TOOLS[@]} -eq 0 ]]; then
  echo -e "${RED}No tools selected. Exiting.${NC}"
  exit 0
fi

echo ""
echo -e "${BOLD}You selected: ${GREEN}${TOOLS[*]}${NC}"
echo -ne "Confirm installation? [y/N]: "
read -r confirm
[[ "$confirm" != "y" && "$confirm" != "Y" ]] && { echo "Aborted."; exit 0; }

# =============================================================================
# HELPERS
# =============================================================================
has_tool() { command -v "$1" &>/dev/null; }

selected() {
  local tool="$1"
  for t in "${TOOLS[@]}"; do
    [[ "$t" == "$tool" ]] && return 0
  done
  return 1
}

apt_update_done=false
NEXUS_HOME="/opt/sonatype/nexus"
NEXUS_DATA_DIR="/opt/sonatype/sonatype-work/nexus3"
NEXUS_PORT=""
GRAFANA_PASSWORD_FILE="/root/.grafana_admin_password"

apt_update() {
  if [[ "$apt_update_done" == false ]]; then
    info "Updating apt package list..."
    apt-get update -y -q
    apt_update_done=true
  fi
}

# =============================================================================
# INSTALL FUNCTIONS
# =============================================================================

install_jq() {
  header "Installing jq"
  apt_update
  apt-get install -y -q jq
  success "jq $(jq --version) installed"
}

install_yq() {
  header "Installing yq"
  YQ_VERSION="v4.40.5"
  curl -fsSL "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" \
    -o /usr/local/bin/yq
  chmod +x /usr/local/bin/yq
  success "yq $(yq --version) installed"
}

install_git() {
  header "Installing Git"
  apt_update
  apt-get install -y -q git
  success "git $(git --version) installed"
}

install_docker() {
  header "Installing Docker"
  if has_tool docker; then
    success "Docker already installed: $(docker --version)"
    return
  fi
  case "$OS_ID" in
    ubuntu)
      apt_update
      apt-get install -y -q ca-certificates curl gnupg lsb-release
      install -m 0755 -d /etc/apt/keyrings
      curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
        | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
      chmod a+r /etc/apt/keyrings/docker.gpg
      echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
        https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
        > /etc/apt/sources.list.d/docker.list
      apt-get update -y -q
      apt-get install -y -q docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
      ;;
    amzn)
      if has_tool dnf; then
        dnf install -y docker
      else
        amazon-linux-extras install docker -y
      fi
      ;;
    *)
      echo -e "${RED}Docker installation supports Ubuntu and Amazon Linux only (detected: $OS_ID).${NC}"
      return 1
      ;;
  esac
  systemctl enable docker
  systemctl start docker
  # Add ubuntu/ec2-user to docker group so sudo is not needed
  for user in ubuntu ec2-user; do
    id "$user" &>/dev/null && usermod -aG docker "$user" && \
      info "Added $user to docker group (re-login to take effect)"
  done
  success "Docker $(docker --version) installed"
}

install_java() {
  header "Installing Java 17"
  apt_update
  apt-get install -y -q fontconfig openjdk-17-jre
  success "$(java -version 2>&1 | head -1)"
}

install_jenkins() {
  header "Installing Jenkins"
  if ! has_tool java; then
    warn "Java not found. Installing Java first..."
    install_java
  fi
  curl -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2023.key \
    | tee /usr/share/keyrings/jenkins-keyring.asc > /dev/null
  echo "deb [signed-by=/usr/share/keyrings/jenkins-keyring.asc] \
    https://pkg.jenkins.io/debian-stable binary/" \
    | tee /etc/apt/sources.list.d/jenkins.list > /dev/null
  apt-get update -y -q
  apt-get install -y -q jenkins
  systemctl enable jenkins
  systemctl start jenkins
  success "Jenkins installed and started"
  echo -e "  ${YELLOW}Access Jenkins at:${NC} http://$(curl -s http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || hostname -I | awk '{print $1}'):8080"
}

get_ec2_public_ip() {
  local token
  token=$(curl -fsS --max-time 2 -X PUT \
    http://169.254.169.254/latest/api/token \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null || true)
  [[ -n "$token" ]] || return 1
  curl -fsS --max-time 2 \
    -H "X-aws-ec2-metadata-token: $token" \
    http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || return 1
}

nexus_port_available() {
  if ss -H -ltn "sport = :$1" 2>/dev/null | grep -q .; then
    return 1
  fi
  return 0
}

find_free_nexus_port() {
  local port
  for port in {8083..8099}; do
    if nexus_port_available "$port"; then
      printf '%s\n' "$port"
      return 0
    fi
  done
  return 1
}

set_nexus_property() {
  local key="$1" value="$2" properties="$NEXUS_HOME/etc/nexus.properties"
  if grep -q "^${key}=" "$properties"; then
    sed -i "s|^${key}=.*|${key}=${value}|" "$properties"
  else
    printf '\n%s=%s\n' "$key" "$value" >> "$properties"
  fi
}

install_nexus() {
  header "Installing Nexus Repository Manager"
  case "$OS_ID" in
    ubuntu)
      apt_update
      apt-get install -y -q curl tar gzip openjdk-17-jre-headless iproute2
      ;;
    amzn)
      if has_tool dnf; then
        dnf install -y curl tar gzip java-17-amazon-corretto-headless iproute
      else
        yum install -y curl tar gzip java-17-amazon-corretto-headless iproute
      fi
      ;;
    *)
      echo -e "${RED}Nexus installation supports Ubuntu and Amazon Linux only (detected: $OS_ID).${NC}"
      return 1
      ;;
  esac

  if [[ ! -r /proc/meminfo ]]; then
    warn "Could not check available memory. Nexus Repository works best with at least 4 GiB RAM."
  else
    local memory_kib
    memory_kib=$(awk '/MemTotal/ {print $2}' /proc/meminfo)
    if (( memory_kib < 4194304 )); then
      warn "This machine has less than 4 GiB RAM; Nexus may be slow or fail under load."
    fi
  fi

  if systemctl is-active --quiet nexus; then
    NEXUS_PORT=$(sed -n 's/^application-port=//p' "$NEXUS_HOME/etc/nexus.properties" 2>/dev/null | tail -n 1)
    if [[ "$NEXUS_PORT" =~ ^[0-9]+$ ]] && (( NEXUS_PORT < 8080 || NEXUS_PORT > 8082 )); then
      success "Nexus is already running on port $NEXUS_PORT"
      return
    fi
    systemctl stop nexus
  fi

  if [[ ! -x "$NEXUS_HOME/bin/nexus" ]]; then
    if [[ -e "$NEXUS_HOME" ]]; then
      echo -e "${RED}Found an incomplete Nexus installation at $NEXUS_HOME; refusing to overwrite it.${NC}"
      return 1
    fi
    local temp_dir extracted_dir
    temp_dir=$(mktemp -d)
    curl -fsSL https://download.sonatype.com/nexus/3/latest-unix.tar.gz \
      -o "$temp_dir/nexus.tar.gz"
    tar -xzf "$temp_dir/nexus.tar.gz" -C "$temp_dir"
    extracted_dir=$(find "$temp_dir" -mindepth 1 -maxdepth 1 -type d -name 'nexus-*' -print -quit)
    if [[ -z "$extracted_dir" ]]; then
      rm -rf "$temp_dir"
      echo -e "${RED}Could not find the Nexus installation directory in the downloaded archive.${NC}"
      return 1
    fi
    mkdir -p "$(dirname "$NEXUS_HOME")"
    mv "$extracted_dir" "$NEXUS_HOME"
    rm -rf "$temp_dir"
  fi

  if ! id nexus &>/dev/null; then
    useradd --system --home-dir "$NEXUS_DATA_DIR" --shell /sbin/nologin nexus
  fi
  mkdir -p "$NEXUS_DATA_DIR"
  chown -R nexus:nexus /opt/sonatype

  local configured_port
  configured_port=$(sed -n 's/^application-port=//p' "$NEXUS_HOME/etc/nexus.properties" 2>/dev/null | tail -n 1)
  if [[ "$configured_port" =~ ^[0-9]+$ ]] && (( configured_port >= 8083 && configured_port <= 8099 )) && nexus_port_available "$configured_port"; then
    NEXUS_PORT="$configured_port"
  else
    NEXUS_PORT=$(find_free_nexus_port) || {
      echo -e "${RED}No free Nexus port found between 8083 and 8099.${NC}"
      return 1
    }
  fi

  set_nexus_property application-port "$NEXUS_PORT"
  set_nexus_property application-host "0.0.0.0"

  local vmoptions="$NEXUS_HOME/bin/nexus.vmoptions"
  if grep -q '^-Dkaraf.data=' "$vmoptions"; then
    sed -i "s|^-Dkaraf.data=.*|-Dkaraf.data=$NEXUS_DATA_DIR|" "$vmoptions"
  else
    printf '\n-Dkaraf.data=%s\n' "$NEXUS_DATA_DIR" >> "$vmoptions"
  fi
  printf 'run_as_user="nexus"\n' > "$NEXUS_HOME/bin/nexus.rc"
  chown -R nexus:nexus /opt/sonatype

  cat > /etc/systemd/system/nexus.service <<EOF
[Unit]
Description=Nexus Repository Manager
After=network.target

[Service]
Type=simple
User=nexus
Group=nexus
LimitNOFILE=65536
ExecStart=$NEXUS_HOME/bin/nexus run
Restart=on-failure
TimeoutStartSec=300

[Install]
WantedBy=multi-user.target
EOF

  systemctl daemon-reload
  systemctl enable --now nexus
  success "Nexus Repository started on port $NEXUS_PORT"

  local public_ip
  public_ip=$(get_ec2_public_ip || true)
  if [[ -n "$public_ip" ]]; then
    echo -e "  ${YELLOW}URL:${NC} http://${public_ip}:${NEXUS_PORT}"
  else
    echo -e "  ${YELLOW}URL:${NC} http://<server-public-ip>:${NEXUS_PORT}"
  fi
  warn "Allow TCP port $NEXUS_PORT in the EC2 security group (preferably from your admin IP) and host firewall."
}

install_awscli() {
  header "Installing AWS CLI v2"
  if has_tool aws; then
    success "AWS CLI already installed: $(aws --version)"
    return
  fi
  apt_update
  apt-get install -y -q unzip curl
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp/
  /tmp/aws/install
  rm -rf /tmp/awscliv2.zip /tmp/aws
  success "AWS CLI $(aws --version) installed"
}

install_kubectl() {
  header "Installing kubectl"
  KUBECTL_VERSION="v1.32.0"
  curl -fsSL "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    -o /usr/local/bin/kubectl
  chmod +x /usr/local/bin/kubectl
  success "kubectl $(kubectl version --client --short 2>/dev/null || kubectl version --client) installed"
}

install_helm() {
  header "Installing Helm"
  if has_tool helm; then
    success "Helm already installed: $(helm version --short)"
    return
  fi
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 | bash
  success "Helm $(helm version --short) installed"
}

install_terraform() {
  header "Installing Terraform"
  if has_tool terraform; then
    success "Terraform already installed: $(terraform version | head -1)"
    return
  fi
  apt_update
  apt-get install -y -q gnupg software-properties-common
  curl -fsSL https://apt.releases.hashicorp.com/gpg \
    | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg
  echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \
    https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
    > /etc/apt/sources.list.d/hashicorp.list
  apt-get update -y -q
  apt-get install -y -q terraform
  success "Terraform $(terraform version | head -1) installed"
}

install_trivy() {
  header "Installing Trivy (via Docker)"
  if ! has_tool docker; then
    warn "Docker is required for Trivy. Installing Docker first..."
    install_docker
  fi
  # Pull Trivy image — runs on-demand, no persistent container
  docker pull aquasec/trivy:0.56.2
  # Create a wrapper script so 'trivy' works as a command
  cat > /usr/local/bin/trivy << 'TRIVY_WRAPPER'
#!/usr/bin/env bash
docker run --rm \
  -v /var/run/docker.sock:/var/run/docker.sock \
  -v "$HOME/.trivy-cache:/root/.cache/" \
  aquasec/trivy:0.56.2 "$@"
TRIVY_WRAPPER
  chmod +x /usr/local/bin/trivy
  success "Trivy installed (runs via Docker). Usage: trivy image nginx:latest"
}

install_sonarqube() {
  header "Installing SonarQube (Docker container)"
  if ! has_tool docker; then
    warn "Docker is required. Installing Docker first..."
    install_docker
  fi
  # Set kernel parameter required by Elasticsearch inside SonarQube
  sysctl -w vm.max_map_count=524288
  sysctl -w fs.file-max=131072
  echo "vm.max_map_count=524288" >> /etc/sysctl.conf
  echo "fs.file-max=131072"      >> /etc/sysctl.conf

  docker volume create sonarqube_data    2>/dev/null || true
  docker volume create sonarqube_logs    2>/dev/null || true
  docker volume create sonarqube_extensions 2>/dev/null || true

  # Stop existing container if running
  docker stop sonarqube 2>/dev/null || true
  docker rm   sonarqube 2>/dev/null || true

  docker run -d \
    --name sonarqube \
    --restart unless-stopped \
    -p 9000:9000 \
    -v sonarqube_data:/opt/sonarqube/data \
    -v sonarqube_logs:/opt/sonarqube/logs \
    -v sonarqube_extensions:/opt/sonarqube/extensions \
    -e SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true \
    sonarqube:community

  success "SonarQube container started"
  echo -e "  ${YELLOW}URL:${NC}      http://$(curl -s http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || hostname -I | awk '{print $1}'):9000"
  echo -e "  ${YELLOW}Username:${NC} admin"
  echo -e "  ${YELLOW}Password:${NC} admin  (change on first login)"
  echo -e "  ${YELLOW}Wait ~2 minutes for SonarQube to fully start${NC}"
}

install_prometheus() {
  header "Installing standalone Prometheus (Docker)"
  if ! has_tool docker; then
    warn "Docker is required. Installing Docker first..."
    install_docker
  fi
  mkdir -p /opt/prometheus
  cat > /opt/prometheus/prometheus.yml << 'PROM_CONFIG'
global:
  scrape_interval: 15s
  evaluation_interval: 15s

scrape_configs:
  - job_name: "prometheus"
    static_configs:
      - targets: ["localhost:9090"]

  - job_name: "node"
    static_configs:
      - targets: ["host.docker.internal:9100"]
PROM_CONFIG

  docker stop prometheus 2>/dev/null || true
  docker rm   prometheus 2>/dev/null || true

  docker run -d \
    --name prometheus \
    --restart unless-stopped \
    -p 9090:9090 \
    -v /opt/prometheus/prometheus.yml:/etc/prometheus/prometheus.yml:ro \
    prom/prometheus:latest \
    --config.file=/etc/prometheus/prometheus.yml \
    --storage.tsdb.retention.time=15d

  success "Standalone Prometheus container started → :9090"
}

install_grafana() {
  header "Installing standalone Grafana (Docker)"
  if ! has_tool docker; then
    warn "Docker is required. Installing Docker first..."
    install_docker
  fi
  if ! has_tool openssl; then
    case "$OS_ID" in
      ubuntu)
        apt_update
        apt-get install -y -q openssl
        ;;
      amzn)
        if has_tool dnf; then
          dnf install -y openssl
        else
          yum install -y openssl
        fi
        ;;
      *)
        echo -e "${RED}OpenSSL is required to generate a Grafana password.${NC}"
        return 1
        ;;
    esac
  fi
  if [[ ! -s "$GRAFANA_PASSWORD_FILE" ]]; then
    local existing_password=""
    if has_tool docker; then
      existing_password=$(docker inspect grafana \
        --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null \
        | sed -n 's/^GF_SECURITY_ADMIN_PASSWORD=//p' | head -n 1)
    fi
    if [[ -n "$existing_password" ]]; then
      printf '%s\n' "$existing_password" > "$GRAFANA_PASSWORD_FILE"
    else
      openssl rand -base64 32 > "$GRAFANA_PASSWORD_FILE"
    fi
  fi
  chmod 600 "$GRAFANA_PASSWORD_FILE"

  docker volume create grafana_data 2>/dev/null || true
  docker stop grafana 2>/dev/null || true
  docker rm   grafana 2>/dev/null || true

  docker run -d \
    --name grafana \
    --restart unless-stopped \
    -p 3000:3000 \
    -v grafana_data:/var/lib/grafana \
    -e "GF_SECURITY_ADMIN_PASSWORD=$(< "$GRAFANA_PASSWORD_FILE")" \
    -e GF_USERS_ALLOW_SIGN_UP=false \
    grafana/grafana:latest

  success "Standalone Grafana container started → :3000  |  username: admin"
}

# =============================================================================
# MAIN — run selected installs
# =============================================================================
header "Starting installation"

selected jq          && install_jq
selected yq          && install_yq
selected git         && install_git
selected docker      && install_docker
selected awscli      && install_awscli
selected java        && install_java
selected jenkins     && install_jenkins
selected kubectl     && install_kubectl
selected helm        && install_helm
selected terraform   && install_terraform
selected trivy       && install_trivy
selected sonarqube   && install_sonarqube
selected prometheus  && install_prometheus
selected grafana     && install_grafana
selected kind        && install_kind
selected nexus       && install_nexus

# =============================================================================
# SUMMARY
# =============================================================================
header "Installation Summary"

ALL_TOOLS="jq yq git docker awscli java jenkins kubectl helm terraform trivy sonarqube prometheus grafana kind nexus"

for tool in $ALL_TOOLS; do
  if selected "$tool"; then
    # Check if it actually got installed
    case "$tool" in
      java)       has_tool java       && echo -e "  ${GREEN}✅ java${NC}       $(java -version 2>&1 | head -1)" || echo -e "  ${RED}❌ java       — check errors above${NC}" ;;
      jenkins)    systemctl is-active jenkins &>/dev/null && echo -e "  ${GREEN}✅ jenkins${NC}    running" || echo -e "  ${RED}❌ jenkins    — check errors above${NC}" ;;
      docker)     has_tool docker      && echo -e "  ${GREEN}✅ docker${NC}     $(docker --version)" || echo -e "  ${RED}❌ docker     — check errors above${NC}" ;;
      sonarqube)  docker ps | grep -q sonarqube  && echo -e "  ${GREEN}✅ sonarqube${NC}  container running → :9000" || echo -e "  ${RED}❌ sonarqube  — check errors above${NC}" ;;
      prometheus) docker ps | grep -q prometheus && echo -e "  ${GREEN}✅ prometheus${NC} container running → :9090" || echo -e "  ${RED}❌ prometheus — check errors above${NC}" ;;
      grafana)    docker ps | grep -q grafana    && echo -e "  ${GREEN}✅ grafana${NC}    container running → :3000" || echo -e "  ${RED}❌ grafana    — check errors above${NC}" ;;
      trivy)      has_tool trivy      && echo -e "  ${GREEN}✅ trivy${NC}      Docker wrapper ready" || echo -e "  ${RED}❌ trivy      — check errors above${NC}" ;;
      nexus)      systemctl is-active --quiet nexus && echo -e "  ${GREEN}✅ nexus${NC}      running → :${NEXUS_PORT}" || echo -e "  ${RED}❌ nexus       — check errors above${NC}" ;;
      *)          has_tool "$tool"    && echo -e "  ${GREEN}✅ $tool${NC}" || echo -e "  ${RED}❌ $tool — check errors above${NC}" ;;
    esac
  fi
done

if selected jenkins || selected nexus || selected grafana; then
  header "Initial Admin Credentials"
  warn "These credentials are printed to this terminal. Do not capture this output in shared logs."

  if selected jenkins; then
    if [[ -s /var/lib/jenkins/secrets/initialAdminPassword ]]; then
      echo -e "  ${YELLOW}Jenkins initial admin password:${NC} $(< /var/lib/jenkins/secrets/initialAdminPassword)"
    else
      echo -e "  ${YELLOW}Jenkins initial admin password:${NC} unavailable; check /var/lib/jenkins/secrets/initialAdminPassword"
    fi
  fi

  if selected nexus; then
    if systemctl is-active --quiet nexus; then
      for attempt in {1..12}; do
        [[ -s "$NEXUS_DATA_DIR/admin.password" ]] && break
        sleep 5
      done
    fi
    if [[ -s "$NEXUS_DATA_DIR/admin.password" ]]; then
      echo -e "  ${YELLOW}Nexus initial admin password:${NC} $(< "$NEXUS_DATA_DIR/admin.password")"
    else
      echo -e "  ${YELLOW}Nexus initial admin password:${NC} not available yet; check $NEXUS_DATA_DIR/admin.password"
    fi
  fi

  if selected grafana; then
    if [[ -s "$GRAFANA_PASSWORD_FILE" ]]; then
      echo -e "  ${YELLOW}Standalone Grafana admin password:${NC} $(< "$GRAFANA_PASSWORD_FILE")"
    else
      echo -e "  ${YELLOW}Standalone Grafana admin password:${NC} unavailable; check $GRAFANA_PASSWORD_FILE"
    fi
  fi
fi

header "Credential and Configuration Lookup"
echo "Jenkins initial password: sudo cat /var/lib/jenkins/secrets/initialAdminPassword"
echo "Nexus initial password:   sudo cat /opt/sonatype/sonatype-work/nexus3/admin.password"
echo "Standalone Grafana password: sudo cat /root/.grafana_admin_password"
echo "Standalone Prometheus config: sudo cat /opt/prometheus/prometheus.yml"
echo "EKS Grafana password: kubectl -n monitoring get secret kube-prometheus-stack-grafana -o jsonpath='{.data.admin-password}' | base64 --decode; echo"
echo "EKS ArgoCD password: kubectl -n argocd get secret argocd-initial-admin-secret -o jsonpath='{.data.password}' | base64 --decode; echo"
echo "EKS ArgoCD application: kubectl apply -f 03-Kubernetes/argocd/ecommerce-app.yaml"
echo "EKS monitoring stack: Terraform in 01-Infrastructure/environments/prod"
echo "Prometheus has no password configured by this installer or the production EKS monitoring stack."

echo ""
echo -e "${BOLD}${GREEN}Done!${NC}"
echo ""
echo -e "${YELLOW}Note:${NC} If you installed Docker, log out and back in for group permissions to take effect."
echo -e "      Or run: ${CYAN}newgrp docker${NC}"
echo ""
