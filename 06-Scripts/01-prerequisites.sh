#!/usr/bin/env bash
# =============================================================================
#
#   pip-project-ecommerce — Server Prerequisites Installer
#
#   What this script installs (in order):
#
#     1.  System base packages   curl, wget, unzip, git, jq, gnupg, etc.
#     2.  yq                     YAML processor (used by CI pipeline)
#     3.  Java 21                Required by Jenkins (OpenJDK 21)
#     4.  Jenkins                CI/CD server (runs as systemd service)
#     5.  Docker                 Container runtime + Compose v2 plugin
#     6.  kubectl                Kubernetes CLI (v1.32)
#     7.  Helm                   Kubernetes package manager (v3)
#     8.  Terraform              Infrastructure as Code
#     9.  AWS CLI v2             AWS operations
#    10.  Trivy                  Container vulnerability scanner
#    11.  SonarQube              SAST code analysis (Docker container)
#
#   Supported OS : Ubuntu 20.04 / 22.04 / 24.04 / 24.10
#   Run as       : root  or  sudo ./01-prerequisites.sh
#
#   Usage:
#     chmod +x 06-Scripts/01-prerequisites.sh
#     sudo ./06-Scripts/01-prerequisites.sh
#
#   Notes:
#     - Script is idempotent — safe to re-run, skips already-installed tools
#     - SonarQube runs as a Docker container on port 9000
#     - Jenkins runs as a native systemd service on port 8080
#     - All repo keys are downloaded fresh on each run to avoid stale key issues
#
# =============================================================================

set -euo pipefail

# -----------------------------------------------------------------------------
# COLOURS  — used throughout for clear output
# -----------------------------------------------------------------------------
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
CYAN='\033[0;36m'
BOLD='\033[1m'
NC='\033[0m'   # No Colour / Reset

# -----------------------------------------------------------------------------
# LOGGING HELPERS
# -----------------------------------------------------------------------------
info()    { echo -e "${CYAN}[INFO]${NC}     $1"; }
success() { echo -e "${GREEN}[OK]${NC}       $1"; }
warn()    { echo -e "${YELLOW}[WARN]${NC}     $1"; }
skip()    { echo -e "${YELLOW}[SKIP]${NC}     $1 — already installed"; }
fail()    { echo -e "${RED}[FAIL]${NC}     $1"; exit 1; }
header()  {
  echo ""
  echo -e "${BOLD}${BLUE}══════════════════════════════════════════════════${NC}"
  echo -e "${BOLD}${BLUE}  $1${NC}"
  echo -e "${BOLD}${BLUE}══════════════════════════════════════════════════${NC}"
}

# -----------------------------------------------------------------------------
# ROOT CHECK  — must run as root or with sudo
# -----------------------------------------------------------------------------
if [[ $EUID -ne 0 ]]; then
  fail "Please run as root or with sudo:\n  sudo ./06-Scripts/01-prerequisites.sh"
fi

# -----------------------------------------------------------------------------
# OS CHECK  — Ubuntu only
# -----------------------------------------------------------------------------
if [[ ! -r /etc/os-release ]]; then
  fail "/etc/os-release not found — this script requires Ubuntu"
fi
source /etc/os-release

if [[ "${ID:-}" != "ubuntu" ]]; then
  fail "Unsupported OS: ${ID:-unknown}. This script supports Ubuntu only."
fi

info "Detected OS: $PRETTY_NAME"

# -----------------------------------------------------------------------------
# UBUNTU CODENAME RESOLUTION
#
# Jenkins, Docker, Terraform, Trivy all publish packages for Ubuntu LTS
# releases: focal (20.04), jammy (22.04), noble (24.04).
#
# Ubuntu 24.10 is called "resolute" — it is NOT an LTS and has no packages
# in those repos. We detect this and fall back to "noble" (24.04 LTS) so
# every apt repo entry works correctly.
# -----------------------------------------------------------------------------
RAW_CODENAME="${VERSION_CODENAME:-noble}"

case "$RAW_CODENAME" in
  focal|jammy|noble)
    REPO_CODENAME="$RAW_CODENAME"
    info "Ubuntu codename: $REPO_CODENAME (LTS — full repo support)"
    ;;
  *)
    REPO_CODENAME="noble"
    warn "Ubuntu '$RAW_CODENAME' has no packages in Jenkins/Docker/Terraform repos."
    warn "Using 'noble' (24.04 LTS) for all third-party apt repo entries."
    ;;
esac

# -----------------------------------------------------------------------------
# APT HELPER  — only runs apt-get update once unless forced
# -----------------------------------------------------------------------------
APT_UPDATED=false

apt_update() {
  # Pass "force" to always re-run update (needed after adding new repos)
  if [[ "${1:-}" == "force" ]] || [[ "$APT_UPDATED" == false ]]; then
    info "Running apt-get update..."
    apt-get update -y -qq
    APT_UPDATED=true
  fi
}

apt_install() {
  # Installs packages quietly, non-interactive
  DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$@"
}

has_cmd() {
  # Returns 0 if command exists, 1 if not
  command -v "$1" &>/dev/null
}

# -----------------------------------------------------------------------------
# GET SERVER PUBLIC IP  — used to display access URLs at the end
# Uses EC2 IMDSv2 token-based metadata endpoint (works on all EC2 instances)
# -----------------------------------------------------------------------------
get_public_ip() {
  local token
  # Request a short-lived IMDSv2 token (valid 60 seconds)
  token=$(curl -fsS --max-time 3 \
    -X PUT "http://169.254.169.254/latest/api/token" \
    -H "X-aws-ec2-metadata-token-ttl-seconds: 60" 2>/dev/null || echo "")

  if [[ -n "$token" ]]; then
    # Use token to get public IP from instance metadata
    curl -fsS --max-time 3 \
      -H "X-aws-ec2-metadata-token: $token" \
      "http://169.254.169.254/latest/meta-data/public-ipv4" 2>/dev/null \
      || hostname -I | awk '{print $1}'
  else
    # Not on EC2 or IMDSv2 not available — use first local IP
    hostname -I | awk '{print $1}'
  fi
}

# =============================================================================
# BANNER
# =============================================================================
clear
echo -e "${BOLD}${GREEN}"
echo "  ╔══════════════════════════════════════════════════════════╗"
echo "  ║   pip-project-ecommerce — Prerequisites Installer        ║"
echo "  ║                                                          ║"
echo "  ║   Installs: Java 21 · Jenkins · Docker · kubectl         ║"
echo "  ║             Helm · Terraform · AWS CLI · Trivy           ║"
echo "  ║             jq · yq · git · SonarQube (Docker)          ║"
echo "  ╚══════════════════════════════════════════════════════════╝"
echo -e "${NC}"
echo -e "  Server     : $(hostname)"
echo -e "  Ubuntu     : $PRETTY_NAME"
echo -e "  Repo base  : $REPO_CODENAME"
echo ""

# =============================================================================
# STEP 1 — SYSTEM BASE PACKAGES
# =============================================================================
header "Step 1 of 11 — System base packages"

# Install essential tools needed by later steps
# - curl, wget     : downloading repo keys and binaries
# - gnupg          : verifying GPG signatures on repo keys
# - lsb-release    : reading Ubuntu version info
# - ca-certificates: trusting HTTPS connections
# - unzip          : extracting AWS CLI zip
# - git            : version control
# - jq             : JSON processor (used by deploy scripts)
# - openssl        : used by some health checks
# - fontconfig     : required by Jenkins/Java

apt_update
apt_install \
  curl \
  wget \
  unzip \
  gnupg \
  lsb-release \
  ca-certificates \
  software-properties-common \
  apt-transport-https \
  git \
  jq \
  openssl \
  fontconfig

success "Base packages installed"
success "git  : $(git --version)"
success "jq   : $(jq --version)"

# =============================================================================
# STEP 2 — YQ (YAML processor)
# =============================================================================
header "Step 2 of 11 — yq (YAML processor)"

# yq is used by the CI pipeline to patch Kubernetes YAML files with new image
# tags. We pin a specific version for reproducibility.

if has_cmd yq && yq --version 2>/dev/null | grep -q "mikefarah"; then
  skip "yq — $(yq --version)"
else
  YQ_VERSION="v4.44.1"
  info "Downloading yq ${YQ_VERSION} from GitHub..."
  curl -fsSL \
    "https://github.com/mikefarah/yq/releases/download/${YQ_VERSION}/yq_linux_amd64" \
    -o /usr/local/bin/yq
  chmod +x /usr/local/bin/yq
  success "yq installed: $(yq --version)"
fi

# =============================================================================
# STEP 3 — JAVA 21
# =============================================================================
header "Step 3 of 11 — Java 21 (OpenJDK)"

# Jenkins requires Java 21 or later (as of Jenkins LTS 2025).
# We first try the standard Ubuntu package (available in noble/24.04 main
# repos). If not found, we add the Adoptium (Eclipse Temurin) repo which
# works across all supported Ubuntu versions.

JAVA_MAJOR=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1 || echo "0")

if [[ "$JAVA_MAJOR" == "21" ]]; then
  skip "Java 21 — $(java -version 2>&1 | head -1)"
else
  [[ "$JAVA_MAJOR" != "0" ]] && warn "Found Java ${JAVA_MAJOR} — installing Java 21 alongside it"

  # Try Ubuntu's native package first (noble has openjdk-21 in main)
  if apt-cache show openjdk-21-jdk &>/dev/null 2>&1; then
    info "Installing openjdk-21-jdk from Ubuntu repos..."
    apt_install openjdk-21-jdk
  else
    # Add Adoptium (Eclipse Temurin) repo — works on focal/jammy/noble/resolute
    info "openjdk-21 not in Ubuntu repos — adding Adoptium (Temurin) repo..."
    wget -qO - https://packages.adoptium.net/artifactory/api/gpg/key/public \
      | gpg --dearmor -o /usr/share/keyrings/adoptium.gpg
    echo "deb [signed-by=/usr/share/keyrings/adoptium.gpg] \
      https://packages.adoptium.net/artifactory/deb ${REPO_CODENAME} main" \
      > /etc/apt/sources.list.d/adoptium.list
    apt_update force
    apt_install temurin-21-jdk
  fi

  # Set Java 21 as the system default if multiple versions exist
  JAVA_21_PATH=$(update-alternatives --list java 2>/dev/null | grep "21" | head -1 || echo "")
  if [[ -n "$JAVA_21_PATH" ]]; then
    update-alternatives --set java "$JAVA_21_PATH"
    info "Set Java 21 as default: $JAVA_21_PATH"
  fi

  # Verify
  JAVA_MAJOR=$(java -version 2>&1 | awk -F '"' '/version/ {print $2}' | cut -d. -f1)
  [[ "$JAVA_MAJOR" == "21" ]] || fail "Java 21 installation failed (got version ${JAVA_MAJOR})"
  success "Java installed: $(java -version 2>&1 | head -1)"
fi

# Export JAVA_HOME so Jenkins installer can find it
export JAVA_HOME
JAVA_HOME=$(dirname "$(dirname "$(readlink -f "$(which java)")")")
info "JAVA_HOME = $JAVA_HOME"

# =============================================================================
# STEP 4 — JENKINS LTS
# =============================================================================
header "Step 4 of 11 — Jenkins LTS"

# Jenkins is installed as a native systemd service (NOT a Docker container).
# This is the official recommended approach for a CI/CD server because:
#   - It survives Docker daemon restarts
#   - It has direct access to the filesystem for workspace management
#   - It integrates cleanly with systemd for startup/monitoring
#
# KEY FIX: Jenkins changed their GPG key in 2025.
#   Old key file: jenkins.io-2023.key  — EXPIRED, causes NO_PUBKEY error
#   New key file: jenkins.io-2026.key  — current, from official docs
#
# Source: https://www.jenkins.io/doc/book/installing/linux/

if systemctl is-active --quiet jenkins 2>/dev/null; then
  skip "Jenkins — $(systemctl is-active jenkins)"
else
  # --- Remove any stale/broken Jenkins repo entries from previous failed runs ---
  info "Cleaning up any stale Jenkins repo entries..."
  rm -f /etc/apt/sources.list.d/jenkins.list
  rm -f /usr/share/keyrings/jenkins-keyring.asc
  rm -f /etc/apt/keyrings/jenkins-keyring.asc

  # --- Add fresh Jenkins repo key (2026 key — current as of 2025) ---
  info "Downloading Jenkins GPG key (jenkins.io-2026.key)..."
  install -m 0755 -d /etc/apt/keyrings

  # wget is used here because the official Jenkins docs specify wget
  # -q = quiet, -O = output to specific file path
  wget -qO /etc/apt/keyrings/jenkins-keyring.asc \
    https://pkg.jenkins.io/debian-stable/jenkins.io-2026.key

  # Verify the key was downloaded and is non-empty
  [[ -s /etc/apt/keyrings/jenkins-keyring.asc ]] \
    || fail "Jenkins GPG key download failed — check internet connectivity"

  # --- Add Jenkins LTS apt repository ---
  info "Adding Jenkins LTS apt repository..."
  echo "deb [signed-by=/etc/apt/keyrings/jenkins-keyring.asc] \
    https://pkg.jenkins.io/debian-stable binary/" \
    > /etc/apt/sources.list.d/jenkins.list

  # Force apt update to pick up the new Jenkins repo
  apt_update force

  # --- Install Jenkins ---
  info "Installing Jenkins..."
  apt_install jenkins

  # --- Enable and start Jenkins service ---
  systemctl enable jenkins
  systemctl start jenkins

  # --- Wait for Jenkins to become active (can take up to 60 seconds) ---
  info "Waiting for Jenkins service to start (up to 60s)..."
  for i in $(seq 1 12); do
    if systemctl is-active --quiet jenkins; then
      break
    fi
    echo "  [$i/12] Jenkins not ready yet, waiting 5s..."
    sleep 5
  done

  if systemctl is-active --quiet jenkins; then
    success "Jenkins is running"
  else
    warn "Jenkins service did not start within 60s"
    warn "Check status: sudo systemctl status jenkins"
    warn "Check logs:   sudo journalctl -u jenkins -n 50"
  fi

  PUBLIC_IP=$(get_public_ip)
  success "Jenkins URL: http://${PUBLIC_IP}:8080"
fi

# =============================================================================
# STEP 5 — DOCKER CE + COMPOSE V2
# =============================================================================
header "Step 5 of 11 — Docker CE + Docker Compose v2"

# Docker is used by:
#   - Jenkins to build and push container images
#   - SonarQube (runs as a container)
#   - Trivy (can run via Docker as well as natively)
#
# We install Docker CE (Community Edition) with the Compose v2 plugin.
# Compose v2 is a Go binary plugin (docker compose) not the old Python
# docker-compose. The CI pipeline uses "docker compose" (v2 syntax).

if has_cmd docker && docker compose version &>/dev/null 2>&1; then
  skip "Docker — $(docker --version) | Compose $(docker compose version --short)"
else
  # --- Add Docker's official GPG key ---
  info "Adding Docker GPG key..."
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL https://download.docker.com/linux/ubuntu/gpg \
    | gpg --dearmor -o /etc/apt/keyrings/docker.gpg
  chmod a+r /etc/apt/keyrings/docker.gpg

  # --- Add Docker apt repository ---
  # Uses REPO_CODENAME so resolute (24.10) falls back to noble (24.04)
  info "Adding Docker apt repository (codename: ${REPO_CODENAME})..."
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] \
    https://download.docker.com/linux/ubuntu ${REPO_CODENAME} stable" \
    > /etc/apt/sources.list.d/docker.list

  apt_update force

  # --- Install Docker packages ---
  info "Installing Docker CE packages..."
  apt_install \
    docker-ce \
    docker-ce-cli \
    containerd.io \
    docker-buildx-plugin \
    docker-compose-plugin

  # --- Enable and start Docker ---
  systemctl enable docker
  systemctl start docker

  # --- Add jenkins user to docker group ---
  # This allows Jenkins pipeline jobs to run "docker build/push" without sudo
  if id jenkins &>/dev/null; then
    usermod -aG docker jenkins
    info "Added jenkins user to docker group (Jenkins jobs can now run Docker)"
  fi

  # --- Add ubuntu/ec2-user to docker group ---
  # Allows the login user to run docker without sudo after re-login
  for LOGIN_USER in ubuntu ec2-user; do
    if id "$LOGIN_USER" &>/dev/null; then
      usermod -aG docker "$LOGIN_USER"
      info "Added $LOGIN_USER to docker group (re-login to apply)"
    fi
  done

  success "Docker installed: $(docker --version)"
  success "Compose plugin:   $(docker compose version)"
fi

# =============================================================================
# STEP 6 — KUBECTL
# =============================================================================
header "Step 6 of 11 — kubectl (Kubernetes CLI)"

# kubectl is the command-line tool for interacting with Kubernetes clusters.
# It is used by the deploy script (04-deploy-app.sh) to apply manifests,
# wait for rollouts, and manage the ecommerce namespace.
#
# We download a pinned version binary directly from the official Kubernetes
# release server instead of using apt, because the apt repo lags behind.

if has_cmd kubectl; then
  skip "kubectl — $(kubectl version --client --short 2>/dev/null | head -1)"
else
  KUBECTL_VERSION="v1.32.0"
  info "Downloading kubectl ${KUBECTL_VERSION}..."
  curl -fsSL \
    "https://dl.k8s.io/release/${KUBECTL_VERSION}/bin/linux/amd64/kubectl" \
    -o /usr/local/bin/kubectl
  chmod +x /usr/local/bin/kubectl
  success "kubectl installed: $(kubectl version --client --short 2>/dev/null | head -1)"
fi

# =============================================================================
# STEP 7 — HELM
# =============================================================================
header "Step 7 of 11 — Helm v3 (Kubernetes package manager)"

# Helm is used by Terraform's eks-addons module (Helm provider) to install:
#   - AWS Load Balancer Controller
#   - Karpenter (node autoscaler)
#   - kube-prometheus-stack (Prometheus + Grafana)
#   - ArgoCD
#   - Falco, KEDA, and other platform tools
#
# The official Helm installer script handles version detection automatically.

if has_cmd helm; then
  skip "Helm — $(helm version --short)"
else
  info "Installing Helm via official get-helm-3 script..."
  curl -fsSL https://raw.githubusercontent.com/helm/helm/main/scripts/get-helm-3 \
    | bash
  success "Helm installed: $(helm version --short)"
fi

# =============================================================================
# STEP 8 — TERRAFORM
# =============================================================================
header "Step 8 of 11 — Terraform"

# Terraform is used to provision all AWS infrastructure:
#   VPC, EKS, Aurora, ElastiCache, IAM, ECR, SNS, Route53, WAF, etc.
# See: 01-Infrastructure/environments/dev/ and prod/

if has_cmd terraform; then
  skip "Terraform — $(terraform version | head -1)"
else
  # --- Add HashiCorp GPG key ---
  info "Adding HashiCorp GPG key..."
  curl -fsSL https://apt.releases.hashicorp.com/gpg \
    | gpg --dearmor -o /usr/share/keyrings/hashicorp-archive-keyring.gpg

  # --- Add HashiCorp apt repository ---
  info "Adding HashiCorp apt repository (codename: ${REPO_CODENAME})..."
  echo "deb [signed-by=/usr/share/keyrings/hashicorp-archive-keyring.gpg] \
    https://apt.releases.hashicorp.com ${REPO_CODENAME} main" \
    > /etc/apt/sources.list.d/hashicorp.list

  apt_update force
  apt_install terraform

  success "Terraform installed: $(terraform version | head -1)"
fi

# =============================================================================
# STEP 9 — AWS CLI v2
# =============================================================================
header "Step 9 of 11 — AWS CLI v2"

# AWS CLI v2 is used by all deploy/setup scripts to interact with AWS:
#   - ECR login (docker push)
#   - SSM Parameter Store reads/writes
#   - Secrets Manager reads
#   - EKS kubeconfig update
#   - S3, SNS, IAM operations
#
# We download the official AWS installer zip — there is no apt package for
# AWS CLI v2 (the apt package is v1 and outdated).

if has_cmd aws; then
  skip "AWS CLI — $(aws --version)"
else
  info "Downloading AWS CLI v2 installer..."
  curl -fsSL "https://awscli.amazonaws.com/awscli-exe-linux-x86_64.zip" \
    -o /tmp/awscliv2.zip

  info "Extracting AWS CLI v2 installer..."
  unzip -q /tmp/awscliv2.zip -d /tmp/

  info "Running AWS CLI v2 installer..."
  /tmp/aws/install --update

  # Clean up installer files
  rm -rf /tmp/awscliv2.zip /tmp/aws

  success "AWS CLI installed: $(aws --version)"
fi

# =============================================================================
# STEP 10 — TRIVY (Container Vulnerability Scanner)
# =============================================================================
header "Step 10 of 11 — Trivy (container vulnerability scanner)"

# Trivy scans Docker images for CVEs (Common Vulnerabilities and Exposures).
# The CI pipeline runs Trivy on every built image before pushing to ECR.
# It fails the pipeline if CRITICAL vulnerabilities >= 5.
#
# We install Trivy natively via apt (not Docker) so Jenkins can run it
# directly without needing a Docker socket mount.

if has_cmd trivy; then
  skip "Trivy — $(trivy --version | head -1)"
else
  # --- Add Trivy GPG key ---
  info "Adding Trivy GPG key..."
  curl -fsSL https://aquasecurity.github.io/trivy-repo/deb/public.key \
    | gpg --dearmor -o /usr/share/keyrings/trivy.gpg

  # --- Add Trivy apt repository ---
  info "Adding Trivy apt repository (codename: ${REPO_CODENAME})..."
  echo "deb [signed-by=/usr/share/keyrings/trivy.gpg] \
    https://aquasecurity.github.io/trivy-repo/deb ${REPO_CODENAME} main" \
    > /etc/apt/sources.list.d/trivy.list

  apt_update force
  apt_install trivy

  success "Trivy installed: $(trivy --version | head -1)"
fi

# =============================================================================
# STEP 11 — SONARQUBE (Docker container)
# =============================================================================
header "Step 11 of 11 — SonarQube Community Edition (Docker container)"

# SonarQube performs static code analysis (SAST) on the application code.
# The CI pipeline sends code to SonarQube and waits for the quality gate.
# It runs as a Docker container because:
#   - No apt/deb package exists for SonarQube
#   - Docker gives it an isolated environment with its own JVM settings
#   - Easy to upgrade by pulling a new image tag
#
# IMPORTANT — SonarQube uses Elasticsearch internally, which requires
# two kernel settings to be increased from their Ubuntu defaults:
#
#   vm.max_map_count = 524288  (default: 65530)
#     Elasticsearch needs more virtual memory map areas
#
#   fs.file-max = 131072  (default: varies, often lower)
#     Elasticsearch opens many file descriptors
#
# Without these, SonarQube's Elasticsearch fails to start and the container
# exits immediately with errors like:
#   "max virtual memory areas vm.max_map_count [65530] is too low"

# --- Set required kernel parameters for SonarQube Elasticsearch ---
CURRENT_MAP=$(sysctl -n vm.max_map_count 2>/dev/null || echo "0")
if [[ "$CURRENT_MAP" -lt 524288 ]]; then
  info "Setting vm.max_map_count=524288 (required by SonarQube Elasticsearch)..."
  sysctl -w vm.max_map_count=524288

  # Persist across reboots by writing to sysctl.conf
  if grep -q "vm.max_map_count" /etc/sysctl.conf; then
    sed -i "s/.*vm.max_map_count.*/vm.max_map_count=524288/" /etc/sysctl.conf
  else
    echo "vm.max_map_count=524288" >> /etc/sysctl.conf
  fi
  info "vm.max_map_count=524288 persisted to /etc/sysctl.conf"
fi

CURRENT_FILE=$(sysctl -n fs.file-max 2>/dev/null || echo "0")
if [[ "$CURRENT_FILE" -lt 131072 ]]; then
  info "Setting fs.file-max=131072..."
  sysctl -w fs.file-max=131072

  if grep -q "fs.file-max" /etc/sysctl.conf; then
    sed -i "s/.*fs.file-max.*/fs.file-max=131072/" /etc/sysctl.conf
  else
    echo "fs.file-max=131072" >> /etc/sysctl.conf
  fi
fi

# --- Check if SonarQube container is already running ---
if docker ps --format '{{.Names}}' 2>/dev/null | grep -q "^sonarqube$"; then
  skip "SonarQube container (status: running)"
else
  # Remove stopped/crashed container if it exists
  if docker ps -a --format '{{.Names}}' 2>/dev/null | grep -q "^sonarqube$"; then
    info "Removing stopped SonarQube container..."
    docker rm -f sonarqube 2>/dev/null || true
  fi

  # --- Create Docker named volumes for SonarQube persistence ---
  # Data and logs survive container restarts and upgrades
  info "Creating Docker volumes for SonarQube data, logs, and extensions..."
  docker volume create sonarqube_data       2>/dev/null || true
  docker volume create sonarqube_logs       2>/dev/null || true
  docker volume create sonarqube_extensions 2>/dev/null || true

  # --- Pull SonarQube Community Edition image ---
  info "Pulling SonarQube Community Edition image..."
  docker pull sonarqube:community

  # --- Start SonarQube container ---
  #
  # Flags explained:
  #   -d                           : run in background (detached mode)
  #   --name sonarqube             : container name for easy management
  #   --restart unless-stopped     : auto-restart on reboot or crash
  #   -p 9000:9000                 : expose SonarQube UI on port 9000
  #   SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true
  #                                : skip Elasticsearch bootstrap checks
  #                                  (safe for single-node dev setup)
  #   -v sonarqube_data:...        : persist analysis data across restarts
  #   -v sonarqube_logs:...        : persist logs for debugging
  #   -v sonarqube_extensions:...  : persist installed plugins
  #
  info "Starting SonarQube container..."
  docker run -d \
    --name sonarqube \
    --restart unless-stopped \
    -p 9000:9000 \
    -e SONAR_ES_BOOTSTRAP_CHECKS_DISABLE=true \
    -v sonarqube_data:/opt/sonarqube/data \
    -v sonarqube_logs:/opt/sonarqube/logs \
    -v sonarqube_extensions:/opt/sonarqube/extensions \
    sonarqube:community

  # --- Wait for SonarQube to become healthy ---
  # SonarQube takes 1-3 minutes to initialise Elasticsearch and the web server.
  # We poll /api/system/status every 5 seconds for up to 3 minutes.
  info "Waiting for SonarQube to become healthy (up to 3 minutes)..."
  SONAR_READY=false
  for i in $(seq 1 36); do
    HTTP_CODE=$(curl -s -o /dev/null -w "%{http_code}" \
      http://localhost:9000/api/system/status 2>/dev/null || echo "000")

    if [[ "$HTTP_CODE" == "200" ]]; then
      STATUS=$(curl -s http://localhost:9000/api/system/status \
        | grep -o '"status":"[^"]*"' | cut -d'"' -f4 2>/dev/null || echo "")
      if [[ "$STATUS" == "UP" ]]; then
        SONAR_READY=true
        break
      fi
    fi
    echo "  [$i/36] Waiting... (HTTP ${HTTP_CODE})"
    sleep 5
  done

  if [[ "$SONAR_READY" == true ]]; then
    success "SonarQube is UP and healthy"
  else
    warn "SonarQube container started but health check timed out"
    warn "It may still be initialising. Check: docker logs sonarqube"
  fi

  PUBLIC_IP=$(get_public_ip)
  success "SonarQube URL: http://${PUBLIC_IP}:9000"
  info "Default login: admin / admin  (you will be forced to change on first login)"
fi

# =============================================================================
# VERIFICATION  — confirm every tool is installed and working
# =============================================================================
header "Verification — checking all tools"

FAILED_TOOLS=()

check_tool() {
  local TOOL_NAME="$1"
  local VERSION_CMD="$2"
  local VERSION_OUTPUT

  VERSION_OUTPUT=$(eval "$VERSION_CMD" 2>/dev/null | head -1 || echo "")

  if [[ -n "$VERSION_OUTPUT" ]]; then
    printf "  ${GREEN}✅  %-14s${NC}  %s\n" "$TOOL_NAME" "$VERSION_OUTPUT"
  else
    printf "  ${RED}❌  %-14s${NC}  NOT FOUND or FAILED\n" "$TOOL_NAME"
    FAILED_TOOLS+=("$TOOL_NAME")
  fi
}

echo ""
check_tool "java"       "java -version 2>&1 | head -1"
check_tool "jenkins"    "systemctl is-active jenkins 2>/dev/null && echo 'active (running on :8080)'"
check_tool "docker"     "docker --version"
check_tool "compose"    "docker compose version"
check_tool "kubectl"    "kubectl version --client --short 2>/dev/null | head -1"
check_tool "helm"       "helm version --short"
check_tool "terraform"  "terraform version | head -1"
check_tool "aws"        "aws --version"
check_tool "jq"         "jq --version"
check_tool "yq"         "yq --version"
check_tool "git"        "git --version"
check_tool "trivy"      "trivy --version | head -1"
check_tool "sonarqube"  "docker ps --format '{{.Names}}' | grep -q '^sonarqube$' && echo 'container running on :9000'"
echo ""

if [[ ${#FAILED_TOOLS[@]} -gt 0 ]]; then
  warn "These tools need attention: ${FAILED_TOOLS[*]}"
  warn "Re-run this script to retry failed installations."
else
  success "All 13 tools verified ✅"
fi

# =============================================================================
# SUMMARY  — access URLs and next steps
# =============================================================================
header "Summary — Access URLs and Next Steps"

PUBLIC_IP=$(get_public_ip)

echo -e "${BOLD}Service Access:${NC}"
echo -e "  Jenkins   :  http://${PUBLIC_IP}:8080"
echo -e "  SonarQube :  http://${PUBLIC_IP}:9000"
echo ""
echo -e "${BOLD}Jenkins Initial Admin Password:${NC}"
echo -e "  sudo cat /var/lib/jenkins/secrets/initialAdminPassword"
echo ""
echo -e "${BOLD}SonarQube Credentials:${NC}"
echo -e "  Username  :  admin"
echo -e "  Password  :  admin  (change on first login)"
echo ""
echo -e "${BOLD}Important — Docker group permissions:${NC}"
echo -e "  You must log out and back in for Docker group to take effect."
echo -e "  OR run this in your current session:  ${CYAN}newgrp docker${NC}"
echo ""
echo -e "${BOLD}Next Steps:${NC}"
echo -e "  1. Log out and back in (Docker group)"
echo -e "  2. Open Jenkins:   http://${PUBLIC_IP}:8080"
echo -e "  3. Install suggested plugins in Jenkins"
echo -e "  4. Open SonarQube: http://${PUBLIC_IP}:9000  (wait ~2 min for first start)"
echo -e "  5. Set Terraform env vars before running infrastructure:"
echo -e "     ${CYAN}export TF_VAR_db_master_password=\"YourStrongPass123\"${NC}"
echo -e "     ${CYAN}export TF_VAR_jwt_secret=\"your-jwt-secret-min-32-chars\"${NC}"
echo -e "     ${CYAN}export TF_VAR_internal_service_key=\"your-key-min-32-chars\"${NC}"
echo -e "     ${CYAN}export TF_VAR_redis_auth_token=\"your-redis-min-16-chars\"${NC}"
echo -e "  6. Verify AWS role:  ${CYAN}aws sts get-caller-identity${NC}"
echo -e "  7. Run Terraform:    ${CYAN}./06-Scripts/03-terraform.sh dev ap-south-1 apply${NC}"
echo ""
echo -e "${BOLD}${GREEN}Installation complete!${NC}"
echo ""
