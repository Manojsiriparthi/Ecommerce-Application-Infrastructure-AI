#!/usr/bin/env bash
# =============================================================================
# pip-project-ecommerce — Prerequisites Installer
# =============================================================================
# Automatically installs all required tools for the CI/CD server:
#
#   ✅ Java 21          (required by Jenkins)
#   ✅ Jenkins          (CI/CD server — systemd service)
#   ✅ Docker           (container runtime + compose v2)
#   ✅ kubectl          (Kubernetes CLI — v1.32)
#   ✅ Helm             (Kubernetes package manager — v3)
#   ✅ Terraform        (Infrastructure as Code — latest)
#   ✅ AWS CLI v2       (AWS operations)
#   ✅ jq               (JSON processor)
#   ✅ yq               (YAML processor)
#   ✅ git              (version control)
#   ✅ trivy            (container vulnerability scanner)
#
# USAGE:
#   chmod +x 06-Scripts/01-prerequisites.sh
#   sudo ./06-Scripts/01-prerequisites.sh
#
# Supports: Ubuntu 20.04 / 22.04 / 24.04
# Run as:   root or sudo
# =============================================================================

set -euo pipefail

# ── Colours ───────────────────────────────────────────────────────────────────
RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
BLUE='\033[0;34m'; CYAN='\033[0;36m'; BOLD='\033[1m'; NC='\033[0m'

info()    { echo -e "${CYAN}[INFO]${NC}    $1"; }
success() { echo -e "${GREEN}[OK]${NC}      $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}    $1"; }
fail()    { echo -e "${RED}[FAIL]${NC}    $1"; exit 1; }
header()  {
  echo ""
  echo -e "${BOLD}${BLUE}══════════════════════════════════════════${NC}"
  echo -e "${BOLD}${BLUE}  $1${NC}"
  echo -e "${BOLD}${BLUE}══════════════════════════════════════════${NC}"
}
skip()    { echo -e "${YELLOW}[SKIP]${NC}    $1 already installed — skipping"; }

# ── Root check ────────────────────────────────────────────────────────────────
[[ $EUID -eq 0 ]] || fail "Run as root or with sudo:  sudo ./06-Scripts/01-prerequisites.sh"

# ── OS check ──────────────────────────────────────────────────────────────────
[[ -r /etc/os-release ]] || fail "/etc/os-release not found — this script requires Ubuntu"
. /etc/os-release
[[ "${ID:-}" == "ubuntu" ]] || fail "This script supports Ubuntu only (detected: ${ID:-unknown})"
info "OS: $PRETTY_NAME"

# ── Banner ────────────────────────────────────────────────────────────────────
clear
echo -e "${BOLD}${GREEN}"
echo "  ╔════════════════════════════════════════════════════╗"
echo "  ║   pip-project-ecommerce — Prerequisites Installer  ║"
echo "  ║                                                    ║"
echo "  ║   Installing:                                      ║"
echo "  ║     Java 21 · Jenkins · Docker · kubectl           ║"
echo "  ║     Helm · Terraform · AWS CLI · jq · yq           ║"
echo "  ║     git · Trivy                                    ║"
echo "  ╚════════════════════════════════════════════════════╝"
echo -e "${NC}"

# ── Helpers ───────────────────────────────────────────────────────────────────
has_cmd() { command -v "$1" &>/dev/null; }
APT_UPDATED=false

apt_update() {
  if [[ "$APT_UPDATED" == false ]]; then
    info "Updating apt package index..."
    apt-get update -y -q
    APT_UPDATED=true
  fi
}

apt_install() {
  apt_update
  DEBIAN_FRONTEND=noninteractive apt-get install -y -q "$@"
}

get_public_ip() {
  local token
  token=$(curl -fsS --max-time 3 -X PUT \
    http://169.254.169.254/latest/api/token \
    -H 'X-aws-ec2-metadata-token-ttl-seconds: 60' 2>/dev/null || echo "")
  if [[ -n "$token" ]]; then
    curl -fsS --max-time 3 \
      -H "X-aws-ec2-metadata-token: $token" \
      http://169.254.169.254/latest/meta-data/public-ipv4 2>/dev/null || hostname -I | awk '{print $1}'
  else
    hostname -I | awk '{print $1}'
  fi
}

# =============================================================================
# 1. SYSTEM PACKAGES
# =============================================================================
header "1. System packages"
apt_install \
  curl wget unzip gnupg lsb-release ca-certificates \
  software-properties-common apt-transport-https \
  git jq openssl fontconfig

success "System packages installed"
success "git   $(git --version)"
success "jq    $(jq --version)"

# =============================================================================
# 2. YQ (YAML processor)
# =============================================================================
header "2. yq — YAML processor"

if has_cmd yq && yq --version 2>/dev/null | grep -q "mikefarah"; then
  skip "yq $(yq --version)"
else
  YQ_VERSION="v4.44.1"
  info "Downloading yq ${YQ_VERSION}..."
  curl -fsSL \
    "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" \
    -o /usr/local/bin/yq
  chmod +x /usr/local/bin/yq
  success "yq $(yq --version) installed"
fi

# =============================================================================
# 3. JAVA 21
# =============================================================================
header "3. Java 21"

JAVA_VER=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1 || echo "0")

if [[ "$JAVA_VER" == "21" ]]; then
  skip "Java 21 ($(java -version 2>&1 | head -1))"
else
  if [[ "$JAVA_VER" != "0" && "$JAVA_VER" != "21" ]]; then
    warn "Found Java ${JAVA_VER} — will install Java 21 alongside it"
  fi

  info "Installing Java 21 (OpenJDK)..."

  # Ubuntu 24.04 has openjdk-21 in main repos
  # Ubuntu 22.04 needs it from deadsnakes or direct
  if apt-cache show openjdk-21-jdk &>/dev/null 2>&1; then
    apt_install openjdk-21-jdk
  else
    # Add Adoptium (Eclipse Temurin) repo — works on all Ubuntu versions
    info "Adding Adoptium (Temurin) repository..."
    wget -qO - https://packages.adoptium.net/artifactory/api/gpg/key/public \
      | gpg --dearmor -o /usr/share/keyrings/adoptium.gpg
    echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] \
      https://packages.adoptium.net/artifactory/deb \
      $(lsb_release -cs) main" \
      > /etc/apt/sources.list.d/adoptium.list
    APT_UPDATED=false   # force re-update after adding new repo
    apt_install temurin-21-jdk
  fi

  # Set Java 21 as default
  update-alternatives --set java \
    "$(update-alternatives --list java | grep "21" | head -1)" 2>/dev/null || true
  update-alternatives --set javac \
    "$(update-alternatives --list javac | grep "21" | head -1)" 2>/dev/null || true

  JAVA_VER=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1)
  [[ "$JAVA_VER" == "21" ]] || fail "Java 21 installation failed (got version ${JAVA_VER})"
  success "Java $(java -version 2>&1 | head -1)"
fi

export JAVA_HOME=$(dirname $(dirname $(readlink -f $(which java))))
info "JAVA_HOME: $JAVA_HOME"

# =============================================================================
# 4. JENKINS
# =============================================================================
header "4. Jenkins (LTS)"

if systemctl is-active --quiet jenkins 2>/dev/null; then
  skip "Jenkins (already running)"
else
  info "Adding Jenkins LTS repository..."
  curl -fsSL https://pkg.jenkins.io/debian-stable/jenkins.io-2023.key \
    | tee /usr/share/keyrings/jenkins-keyring.asc > /dev/null

  echo "deb [signed-by=/usr/share/keyrings/jenkins-keyring.asc] \
    https://pkg.jenkins.io/debian-stable binary/" \
    > /etc/apt/sources.list.d/jenkins.list

  APT_UPDATED=false
  apt_install jenkins

  systemctl enable jenkins
  systemctl start jenkins

  # Wait for Jenkins to fully start
  info "Waiting for Jenkins to start (up to 60s)..."
  for i in $(seq 1 12); do
    systemctl is-active --quiet jenkins && break
    echo -n "  [$i/12] waiting..."
    sleep 5
    echo ""
  done

  systemctl is-active --quiet jenkins \
    && success "Jenkins started successfully" \
    || warn "Jenkins may still be starting — check: systemctl status jenkins"

  PUBLIC_IP=$(get_public_ip)
  success "Jenkins URL: http://${PUBLIC_IP}:8080"
fi

# =============================================================================
# 5. DOCKER
# =============================================================================
header "5. Docker (CE + Compose v2)"

if has_cmd docker && docker compose version &>/dev/null 2>&1; then
  skip "Docker $(docker --version) + Compose $(docker compose version --short)"
else
  info "Adding Docker repository..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg

  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/ubuntu $(lsb_release -cs) stable" \
    > /etc/apt/sources.list.d/docker.list

  APT_UPDATED=false
  apt_install \
    docker-ce \
    docker-ce-cli \
    containerd.io \
    docker-buildx-plugin \
    docker-compose-plugin

  systemctl enable docker
  systemctl start docker

  # Add jenkins user to docker group so Jenkins jobs can run docker
  usermod -aG docker jenkins 2>/dev/null && \
    info "Added jenkins user to docker group" || true

  # Add ubuntu/ec2-user to docker group
  for user in ubuntu ec2-user; do
    id "$user" &>/dev/null && \
      usermod -aG docker "$user" && \
      info "Added $user to docker group (re-login to take effect)" || true
  done

  success "Docker $(docker --version)"
  success "Docker Compose $(docker compose version --short)"
fi

# =============================================================================
# 6. kubectl
# =============================================================================
header "6. kubectl (v1.32)"

if has_cmd kubectl; then
  skip "kubectl $(kubectl version --client --short 2>/dev/null | head -1)"
else
  KUBECTL_VERSION="v1.32.0"
  info "Downloading kubectl ${KUBECTL_VERSION}..."
  curl -fsSL \
    "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    -o /usr/local/bin/kubectl
  chmod +x /usr/local/bin/kubectl
  success "kubectl $(kubectl version --client --short 2>/dev/null | head -1)"
fi

# =============================================================================
# 7. HELM
# =============================================================================
header "7. Helm v3"

if has_cmd helm; then
  skip "Helm $(helm version --short)"
else
  info "Installing Helm via official installer..."
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 \
    | DESIRED_VERSION="" bash
  success "Helm $(helm version --short)"
fi

# =============================================================================
# 8. TERRAFORM
# =============================================================================
header "8. Terraform (latest)"

if has_cmd terraform; then
  skip "Terraform $(terraform version | head -1)"
else
  info "Adding HashiCorp repository..."
  curl -fsSL https://apt.releases.hashicorp.com/gpg \
    | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg

  echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \
    https://apt.releases.hashicorp.com $(lsb_release -cs) main" \
    > /etc/apt/sources.list.d/hashicorp.list

  APT_UPDATED=false
  apt_install terraform
  success "Terraform $(terraform version | head -1)"
fi

# =============================================================================
# 9. AWS CLI v2
# =============================================================================
header "9. AWS CLI v2"

if has_cmd aws; then
  skip "AWS CLI $(aws --version)"
else
  info "Downloading AWS CLI v2..."
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" \
    -o /tmp/awscliv2.zip
  unzip -q /tmp/awscliv2.zip -d /tmp/
  /tmp/aws/install --update
  rm -rf /tmp/awscliv2.zip /tmp/aws
  success "AWS CLI $(aws --version)"
fi

# =============================================================================
# 10. TRIVY
# =============================================================================
header "10. Trivy (container vulnerability scanner)"

if has_cmd trivy; then
  skip "Trivy $(trivy --version | head -1)"
else
  info "Adding Trivy repository..."
  curl -fsSL https://aquasecurity.github.io/trivy-repo/deb/public.key \
    | gpg --dearmor -o /usr/share/keyrings/trivy.gpg

  echo "deb [signed-by=/usr/share/keyrings/trivy.gpg] \
    https://aquasecurity.github.io/trivy-repo/deb \
    $(lsb_release -cs) main" \
    > /etc/apt/sources.list.d/trivy.list

  APT_UPDATED=false
  apt_install trivy
  success "Trivy $(trivy --version | head -1)"
fi

# =============================================================================
# VERIFY — check every tool is working
# =============================================================================
header "Verification — all tools"

FAILED=()

check() {
  local name="$1"
  local version_cmd="$2"
  local version
  version=$(eval "$version_cmd" 2>/dev/null | head -1 || echo "")
  if [[ -n "$version" ]]; then
    echo -e "  ${GREEN}✅  %-12s${NC} %s" "$name" "$version"
  else
    echo -e "  ${RED}❌  %-12s${NC} NOT FOUND" "$name"
    FAILED+=("$name")
  fi
}

check "java"      "java -version 2>&1 | head -1"
check "jenkins"   "systemctl is-active jenkins && echo 'active (running)'"
check "docker"    "docker --version"
check "compose"   "docker compose version"
check "kubectl"   "kubectl version --client --short 2>/dev/null | head -1"
check "helm"      "helm version --short"
check "terraform" "terraform version | head -1"
check "aws"       "aws --version"
check "jq"        "jq --version"
check "yq"        "yq --version"
check "git"       "git --version"
check "trivy"     "trivy --version | head -1"

echo ""

if [[ ${#FAILED[@]} -gt 0 ]]; then
  warn "The following tools failed verification: ${FAILED[*]}"
  warn "Re-run this script or install them manually."
else
  success "All tools installed and verified ✅"
fi

# =============================================================================
# CREDENTIALS & NEXT STEPS
# =============================================================================
header "Credentials & Next Steps"

PUBLIC_IP=$(get_public_ip)

echo -e "${BOLD}Jenkins:${NC}"
echo -e "  URL:              http://${PUBLIC_IP}:8080"
echo -e "  Initial password: sudo cat /var/lib/jenkins/secrets/initialAdminPassword"
echo ""
echo -e "${BOLD}Next steps:${NC}"
echo -e "  1. ${CYAN}Log out and back in${NC} (or run: newgrp docker) — Docker group takes effect"
echo -e "  2. Open Jenkins: http://${PUBLIC_IP}:8080"
echo -e "  3. Install suggested plugins in Jenkins"
echo -e "  4. Set Terraform env vars:"
echo -e "     ${CYAN}export TF_VAR_db_master_password=\"YourPassword123\"${NC}"
echo -e "     ${CYAN}export TF_VAR_jwt_secret=\"your-jwt-secret-min-32-chars\"${NC}"
echo -e "     ${CYAN}export TF_VAR_internal_service_key=\"your-key-min-32-chars\"${NC}"
echo -e "     ${CYAN}export TF_VAR_redis_auth_token=\"your-redis-token-min-16\"${NC}"
echo -e "  5. Verify AWS role:  ${CYAN}aws sts get-caller-identity${NC}"
echo -e "  6. Run Terraform:    ${CYAN}./06-Scripts/03-terraform.sh dev ap-south-1 apply${NC}"
echo ""
echo -e "${BOLD}${GREEN}Done!${NC}"
echo ""
