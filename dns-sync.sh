#!/bin/bash

set -Eeuo pipefail
shopt -s inherit_errexit      # bash 4.4+: abort subshells too


TOOL_VERSION="3.0.97"
TOOL_VERSION_DATE="2025-11-16" # Date of the version update

# Build custom User-Agent string for all Pi-hole API calls
# This adds support for edge cases where useragent whitelisting is applied
CURL_VERSION=$(curl --version | head -n1 | awk '{print $2}')
DNS_SYNC_UA="dns-sync/${TOOL_VERSION} - curl/${CURL_VERSION}"

debug_enabled=${debug_enabled:-0}
debug_level=${debug_level:-0}
errors=${errors:-0}
# ——— Status flags and counters ———
dry_run=0
changes_made=0

export GIT_TERMINAL_PROMPT=0
export GIT_SSH_COMMAND="${GIT_SSH_COMMAND:-ssh -oBatchMode=yes}"

# HARD CODED VARIABLES
readonly TOOL_NAME="dns-sync"
readonly CONF_NAME="$TOOL_NAME.conf"
LOG_FILE="/var/log/dns-sync.log"
BIN_PATH="/usr/local/bin"
TOOL_FULL_PATH="$BIN_PATH/$TOOL_NAME"
LOCAL_CONFIG_DIR="/etc/dns-sync"                                      # no trailing slash
TEMP_DIR="${TEMP_DIR:-/tmp/dns-sync}"                                 # Temporary directory for updates
readonly TOOL_ROOT="/opt/dns-sync"
readonly DNS_REPO_DIR="$TOOL_ROOT/lists"
readonly YQ_BINARY="$TOOL_ROOT/yq"
readonly DEPENDENCIES=("git" "cron" "curl" "yq" "jq" "logrotate")     # List of required dependencies


OS_NAME=""
OS_VERSION=""
PIHOLE_SID=""
PIHOLE_CSRF=""

# Set custom User Agent that is whitelisted on reverse proxy
export GIT_HTTP_USER_AGENT="gitlabUA_p43asd3"

# Declare global associative arrays
declare -gA all_processed_entries
declare -gA added_entries
declare -gA updated_entries
declare -gA removed_entries
declare -gA current_entries
declare -gA exception_entries

malformed_entries_count=0

# --- Color codes for terminal output ---
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
BLUE='\033[0;34m'
ORANGE='\033[0;91m'
MAGENTA='\033[0;35m'
PINK='\033[38;5;206m'
WHITE='\033[1;37m'
BG_BLUE='\033[44m'
BG_GREEN='\033[42m'
BG_MAGENTA='\033[45m'
BG_DARK_GRAY='\033[100m'
BG_YELLOW='\033[43m'
BG_RED='\033[41m'
BOLD='\033[1m'
ITALIC='\033[3m'
NC='\033[0m' # No Color

# --- Standardised exit codes ---
EXIT_OK=0
EXIT_CONFIG=2      # invalid/missing config
EXIT_DEPS=3        # dependency install/availability issue
EXIT_GIT=4         # git/clone/auth/fetch problem
EXIT_API=5         # Pi-hole API/auth/network error
EXIT_IO=6          # filesystem/permissions/path problems
EXIT_USAGE=64      # CLI misuse / exclusivity errors

# A generic curl return‐code holder (used in v6 auth & fetch)
rc=0

# ✔ ✖ →


setup_debug_environment() {
  if (( debug_level >= 2 )); then
    # Enable libcurl and Git packet tracing
    export GIT_CURL_VERBOSE=1
    export GIT_TRACE_PACKET=1
    export GIT_TRACE=1
    log "${WHITE}   DEBUG    ${NC} - ${ORANGE}Git HTTP tracing enabled (GIT_CURL_VERBOSE, GIT_TRACE_PACKET, GIT_TRACE)${NC}"
  fi
  echo -e ""
}


error_handler() {
  log "${RED}An error occurred. Exiting.${NC}"
  cleanup_temp_dir
  [[ -n "$PIHOLE_SID" ]] && logout_pihole_v6
  exit 1
}


exit_handler() {
  cleanup_temp_dir
  [[ -n "$PIHOLE_SID" ]] && logout_pihole_v6
  exit
}


trap error_handler ERR
trap exit_handler EXIT


lock_or_exit() {
  local lf="/var/lock/dns-sync.lock"
  exec 200>"$lf"

  # non‑blocking grab
  if ! flock -n 200; then
    echo "dns-sync already running; exiting."
    # disable ERR/EXIT here so we don't try to call cleanup before funcs exist
    trap - ERR EXIT
    exit 1
  fi

  # on SIGINT or SIGTERM, release the lock and then exit
  # EXIT trap will still fire cleanup
  trap 'flock -u 200; exit' INT TERM
}

lock_or_exit


# Function to load the configuration file
load_config() {
    # Usage: load_config [config_file_path]
    log "${BG_BLUE}   CONFIG   ${NC} - [→] Loading Config...${NC}"

    local config_file_path="${1:-}"

    case "${RUN_MODE:-run}" in
      install)
        # install: look for exactly one .conf in CWD unless explicit path provided
        if [[ -n "$config_file_path" && -f "$config_file_path" ]]; then
          log "${BG_BLUE}   CONFIG   ${NC} - [→] Local config (explicit): ${config_file_path}"
          source "$config_file_path"
        else
          local conf_files=($(find . -maxdepth 1 -name "*.conf"))
          if [[ ${#conf_files[@]} -eq 0 ]]; then
              log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: No .conf found for installation.${NC}"
              exit 1
          elif [[ ${#conf_files[@]} -gt 1 ]]; then
              log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: Multiple .conf files found; please specify one.${NC}"
              exit 1
          else
              log "${BG_BLUE}   CONFIG   ${NC} - [→] Local config: ${conf_files[0]}"
              source "${conf_files[0]}"
          fi
        fi
        ;;
      *)
        if [[ -n "$config_file_path" && -f "$config_file_path" ]]; then
            log "${BG_BLUE}   CONFIG   ${NC} - [→] Loading config from: $config_file_path"
            source "$config_file_path"
        elif [[ -f "$LOCAL_CONFIG_DIR/$CONF_NAME" ]]; then
            log "${BG_BLUE}   CONFIG   ${NC} - [→] Loading config from: $LOCAL_CONFIG_DIR/$CONF_NAME"
            source "$LOCAL_CONFIG_DIR/$CONF_NAME"
        elif [[ -f "$DNS_REPO_DIR/$CONF_NAME" ]]; then
            log "${BG_BLUE}   CONFIG   ${NC} - [→] Loading config from: $DNS_REPO_DIR/$CONF_NAME"
            source "$DNS_REPO_DIR/$CONF_NAME"
        else
            log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: Configuration file not found.${NC}"
            exit 1
        fi
        ;;
    esac

    # DEBUG: Masked token logging
    if (( debug_enabled )); then
      if [[ -n "${PIHOLE_API_TOKEN:-}" ]]; then
        log "${WHITE}   DEBUG    ${NC} - ${ORANGE}[-] PIHOLE_API_TOKEN is set (first 4 chars: ${PIHOLE_API_TOKEN:0:4}…).${NC}"
      else
        log "${WHITE}   DEBUG    ${NC} - ${RED}[X] PIHOLE_API_TOKEN is EMPTY after sourcing conf.${NC}"
      fi
    fi

    export PIHOLE_VERSION PIHOLE_API_URL PIHOLE_API_TOKEN
    log "${BG_BLUE}   CONFIG   ${NC} - ${GREEN}[✔] Configuration loaded successfully.${NC}"
}


# Function to clean up temporary directory
cleanup_temp_dir() {
    if [[ -d "$TEMP_DIR" ]]; then
        rm -rf "$TEMP_DIR"
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${GREEN}[✔] Cleaned up temporary directory $TEMP_DIR${NC}"
    fi
}


# If either name or token is set, both must be set (for private HTTPS auth).
validate_credential_pair() {
    local name="$1" token="$2" label="$3"
    if [[ -n "$name" || -n "$token" ]]; then
        if [[ -z "$name" || -z "$token" ]]; then
            log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: Incomplete ${label} credentials: both *_TOKEN_NAME and *_ACCESS_TOKEN must be set, or leave both empty for public/SSH.${NC}"
            exit 1
        fi
    fi
}


# Function to validate all required configuration variables
check_all_configurations() {
    log "${BG_BLUE}   CONFIG   ${NC} - [→] Checking all required variables are set..."
    local missing_vars=()

    case "${RUN_MODE:-run}" in
      update_tool)
        # Tokens optional. Only require URL/bin/tool name.
        local required_vars=( "TOOL_NAME" "BIN_PATH" "TOOL_REPO_URL" )
        ;;
      install|*)
        # Tokens optional for public/SSH. Still require the URLs etc.
        local required_vars=(
          "TOOL_NAME" "LOG_FILE"
          "TOOL_REPO_URL"
          "DNS_REPO_URL"
          "LOCAL_REPO_DIR" "PIHOLE_LIST_DIR" "PIHOLE_CUSTOM_LIST"
          "CUSTOM_CRON" "CUSTOM_UPDATE_CRON"
          "BIN_PATH" "LOCATION_CONFIG"
        )
        ;;
    esac

    for var in "${required_vars[@]}"; do
        if [[ -z "${!var:-}" ]]; then
            missing_vars+=("$var")
        fi
    done
    if ((${#missing_vars[@]})); then
        log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: Missing configuration variables:${NC} ${missing_vars[*]}"
        exit $EXIT_CONFIG
    fi

    # if creds are supplied, enforce pairs
    validate_credential_pair "${TOOL_TOKEN_NAME:-}" "${TOOL_ACCESS_TOKEN:-}" "TOOL repo"
    validate_credential_pair "${DNS_TOKEN_NAME:-}"  "${DNS_ACCESS_TOKEN:-}"  "DNS repo"

    # Placeholder guard: only complain if the value is present AND equals the placeholder.
    if [[ "${RUN_MODE:-run}" != "update_tool" ]]; then
      declare -A placeholder_values=(
          [TOOL_REPO_URL]="https://github.com/yourusername/dns-sync-tool.git"
          [TOOL_TOKEN_NAME]="your-tool-token-name"
          [TOOL_ACCESS_TOKEN]="your-tool-access-token"
          [DNS_REPO_URL]="https://github.com/yourusername/dns-lists.git"
          [DNS_TOKEN_NAME]="your-dns-token-name"
          [DNS_ACCESS_TOKEN]="your-dns-access-token"
      )
      local vars_with_placeholders=()
      for var in "${!placeholder_values[@]}"; do
          # Only flag if user actually set it to the placeholder
          if [[ -n "${!var:-}" && "${!var}" == "${placeholder_values[$var]}" ]]; then
              vars_with_placeholders+=("$var")
          fi
      done
      if ((${#vars_with_placeholders[@]})); then
          log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: Placeholder values present:${NC} ${vars_with_placeholders[*]}"
          exit 1
      fi
    fi

    # Server config presence
    if [[ "${RUN_MODE:-run}" == "run" || "${RUN_MODE:-run}" == "update_lists" || "${RUN_MODE:-run}" == "list" ]]; then
        local expected_file="${DNS_REPO_DIR}/servers/${LOCATION_CONFIG}_server.yml"
        if [[ ! -f "$expected_file" ]]; then
            log "${BG_BLUE}   CONFIG   ${NC} - ${YELLOW}[!] Server config missing: ${expected_file}${NC}"
            update_git_repo "$DNS_REPO_URL" "$DNS_REPO_DIR" "${DNS_TOKEN_NAME:-}" "${DNS_ACCESS_TOKEN:-}" "DNS"
            if [[ ! -f "$expected_file" ]]; then
                log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: Server config still missing after sync: ${expected_file}${NC}"
                exit 1
            fi
        fi
        log "${BG_BLUE}   CONFIG   ${NC} - ${GREEN}[✔] Server configuration found: ${expected_file}${NC}"
    fi

    # Pi-hole v6 vars
    if [[ "${RUN_MODE:-run}" != "update_tool" && "${PIHOLE_VERSION:-}" == "6" ]]; then
        for var in PIHOLE_API_URL PIHOLE_API_TOKEN; do
            if [[ -z "${!var:-}" ]]; then
                log "${BG_BLUE}   CONFIG   ${NC} - ${RED}[✖] ERROR: ${var} must be set for Pi-hole v6 mode.${NC}"
                exit 1
            fi
        done
    fi

    log "${BG_BLUE}   CONFIG   ${NC} - ${GREEN}[✔] All configuration checks passed.${NC}\n"
}



# Function to check if running as root
check_root() {
    log "${BG_BLUE} ROOT CHECK ${NC} - [→] Checking tool is running as root..."
    if [[ $EUID -ne 0 ]]; then
        log "${BG_BLUE} ROOT CHECK ${NC} - ${RED}[✖] ERROR: ${YELLOW}This script must be run as root.${NC}\n"
        exit 1
    else
        log "${BG_BLUE} ROOT CHECK ${NC} - ${GREEN}[✔] Tool running as root.${NC}\n"
    fi
}


# Function to detect operating system and architecture
detect_os_architecture() {
    log "${BG_BLUE} ARCH CHECK ${NC} - [→] Detecting OS architecture...${NC}"
    local os
    local architecture

    # Detect the OS
    case "$(uname)" in
        Linux)
            os="linux"
            ;;
        Darwin)
            os="darwin"
            ;;
        FreeBSD)
            os="freebsd"
            ;;
        OpenBSD)
            os="openbsd"
            ;;
        NetBSD)
            os="netbsd"
            ;;
        *)
            log "${BG_BLUE} ARCH CHECK ${NC} - ${RED} [✖] Unsupported operating system: $(uname)${NC}\n"
            exit 1
            ;;
    esac

    # Detect the system architecture
    architecture=$(uname -m)
    case "$architecture" in
        x86_64)
            architecture="amd64"
            ;;
        i386|i686)
            architecture="386"
            ;;
        armv6l|armv7l)
            architecture="arm"
            ;;
        aarch64|arm64)
            architecture="arm64"
            ;;
        *)
            log "${BG_BLUE} ARCH CHECK ${NC} - ${RED} [✖] Unsupported architecture: $architecture${NC}\n"
            exit 1
            ;;
    esac

    # Create the final OS and architecture string for yq
    OS_ARCH="${os}_${architecture}"
    YQ_OS_ARCH="yq_${os}_${architecture}"

    log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS and architecture: ${MAGENTA}$OS_ARCH${NC}"
}


# Function to get the OS version
get_os_version() {
    # Check for /etc/os-release, which is available on most modern Linux distributions
    if [ -f /etc/os-release ]; then
        . /etc/os-release
        OS_NAME="$NAME"
        OS_VERSION="$VERSION_ID"
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    fi

    # Fallback to lsb_release if available (commonly found on Ubuntu, Debian, etc.)
    if command -v lsb_release &> /dev/null; then
        OS_NAME=$(lsb_release -si)
        OS_VERSION=$(lsb_release -sr)
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    fi

    # Fallback to checking specific distro files (older Linux systems)
    if [ -f /etc/lsb-release ]; then
        . /etc/lsb-release
        OS_NAME="$DISTRIB_ID"
        OS_VERSION="$DISTRIB_RELEASE"
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    elif [ -f /etc/debian_version ]; then
        OS_NAME="Debian"
        OS_VERSION=$(cat /etc/debian_version)
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    elif [ -f /etc/redhat-release ]; then
        OS_NAME=$(cat /etc/redhat-release | cut -d' ' -f1) # Extract RedHat name
        OS_VERSION=$(cat /etc/redhat-release | cut -d' ' -f3) # Extract version number
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    elif [ -f /etc/centos-release ]; then
        OS_NAME=$(cat /etc/centos-release | cut -d' ' -f1) # Extract CentOS name
        OS_VERSION=$(cat /etc/centos-release | cut -d' ' -f4) # Extract version number
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    elif [ -f /etc/SuSE-release ]; then
        OS_NAME="SuSE"
        OS_VERSION=$(cat /etc/SuSE-release | grep VERSION | awk '{print $3}')
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    elif [ -f /etc/slackware-version ]; then
        OS_NAME="Slackware"
        OS_VERSION=$(cat /etc/slackware-version)
        log "${BG_BLUE} ARCH CHECK ${NC} - ${GREEN}[✔] Detected OS Version: ${MAGENTA}$OS_NAME $OS_VERSION${NC}\n"
        return
    fi

    # If none of the above methods worked, output a generic fallback
    OS_NAME="Unknown"
    OS_VERSION="Unknown"
    log "${BG_BLUE} ARCH CHECK ${NC} - ${YELLOW}[-] WARNING: Unable to determine the OS version.${NC}\n"
}


# Function to check if the system is Debian or Ubuntu
is_debian_or_ubuntu() {
    if [[ -f /etc/os-release ]]; then
        . /etc/os-release
        if [[ "$ID" == "debian" || "$ID" == "ubuntu" ]]; then
            return 0  # True, it's Debian or Ubuntu
        else
            return 1  # False, it's not Debian or Ubuntu
        fi
    elif [[ -f /etc/debian_version ]]; then
        return 0  # Fallback for older systems or derivatives
    else
        return 1  # False, it's not Debian/Ubuntu
    fi
}


# Compare two dot-delimited version strings a.b.c...
# Returns 0 (success) if $1 ≥ $2, 1 otherwise.
version_diff() {
    local IFS=.
    local i
    local ver1=($1) ver2=($2)

    # pad shorter with zeros
    for (( i=${#ver1[@]}; i<${#ver2[@]}; i++ )); do ver1[i]=0; done
    for (( i=${#ver2[@]}; i<${#ver1[@]}; i++ )); do ver2[i]=0; done

    for (( i=0; i<${#ver1[@]}; i++ )); do
        # numeric compare
        if (( 10#${ver1[i]} > 10#${ver2[i]} )); then
            return 0
        elif (( 10#${ver1[i]} < 10#${ver2[i]} )); then
            return 1
        fi
    done
    # all segments equal
    return 0
}


# Redact secrets from any string that gets logged (tokens, passwords, basic-auth in URLs, SID/CSRF)
redact_secrets() {
    local s="$1"

    # Mask common URL basic-auth: https://user:password@host → https://user:*****@host
    s="$(printf '%s' "$s" | sed -E 's#(https?://[^:/[:space:]]+:)[^@/[:space:]]+@#\1*****@#g')"

    # Mask query-like tokens: sid=..., csrf=..., token=...
    s="$(printf '%s' "$s" \
        | sed -E 's/([?&])(sid|csrf|token|access_token)=[^&[:space:]]+/\1\2=*****/gi')"

    # Mask values of known sensitive env vars if present
    local secret_vars=(
        PIHOLE_API_TOKEN
        TOOL_ACCESS_TOKEN DNS_ACCESS_TOKEN
        TOOL_TOKEN_NAME   DNS_TOKEN_NAME
        API_TOKEN API_KEY SECRET PASSWORD
    )
    local v val
    for v in "${secret_vars[@]}"; do
        val="${!v:-}"
        if [[ -n "$val" ]]; then
            # Replace raw value anywhere it appears
            s="${s//${val}/*****}"
        fi
    done

    printf '%s' "$s"
}

# Function to log messages to console and log file (with redaction + debug support)
log() {
    local message="$1"
    local redacted
    redacted="$(redact_secrets "$message")"

    # Strip ANSI for file logging
    local clean_message
    clean_message=$(echo -e "$redacted" | sed 's/\x1b\[[0-9;]*[a-zA-Z]//g')

    local ts
    ts=$(date "+%Y-%m-%d %H:%M:%S")
    local logfile="${LOG_FILE:-/var/log/dns-sync.log}"

    # Only print DEBUG-prefixed lines when debug is enabled
    if [[ "$redacted" == "[DEBUG]"* ]]; then
        if (( debug_enabled )); then
            echo -e "$redacted"
            [[ $EUID -eq 0 ]] && echo "[$ts]: $clean_message" >> "$logfile"
        fi
    else
        echo -e "$redacted"
        [[ $EUID -eq 0 ]] && echo "[$ts]: $clean_message" >> "$logfile"
    fi
}



# Function to display help message
print_help() {
    echo -e "${BOLD}${GREEN}Usage:${NC} $0 [OPTIONS]"
    echo
    echo -e "${BOLD}${YELLOW}Options:${NC}"
    echo -e "  ${BOLD}${BLUE}-h,   --help${NC}            Display this help message."
    echo -e "  ${BOLD}${BLUE}-i,   --install${NC}         Run the installation script. ${ORANGE}Cannot be used with other options.${NC}"
    echo -e "  ${BOLD}${BLUE}-up,  --update-tool${NC}     Check for updates to the tool and update if available."
    echo -e "  ${BOLD}${BLUE}-ul,  --update-lists${NC}    Update the DNS lists from the DNS repository."
    echo -e "  ${BOLD}${BLUE}      --validate${NC}         Validate config, repo access, and (if v6) API auth; no changes."

    echo -e "  ${BOLD}${BLUE}-c,   --config-file${NC}     Specify a custom configuration file."
    echo -e "  ${BOLD}${BLUE}-l,   --location${NC}        Set the location configuration."
    echo -e "  ${BOLD}${BLUE}-ls,  --list${NC}            List all configurations and their DNS entries."
    echo -e "  ${BOLD}${BLUE}-tf,  --test-function${NC}   Run a specific function for debugging purposes."
    echo -e "  ${BOLD}${BLUE}-v,   --version${NC}         Display the version information."

    echo -e "  Debug commands are available"
    echo
    echo -e "  ${BOLD}${BLUE}--debug ${NC}                 Enable debug output (equivalent to --debug-level=1)"
    echo -e "  ${BOLD}${BLUE}--debug-level=<n> ${NC}       Set debug verbosity (levels: 1=parsed, 2=raw curl & HTTP bodies)"

    echo
    echo -e "${BOLD}${YELLOW}Examples:${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--help${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--install${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--update-tool${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--update-lists${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--config-file /path/to/config${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--location my_location${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--version${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--list${NC}"
    echo -e "  $TOOL_NAME ${BOLD}--test-function function_name${NC}"

    echo
    echo -e "${BOLD}${YELLOW}Notes:${NC}"
    echo -e "  ${ORANGE}--install${NC} and ${ORANGE}--update-tool${NC} are exclusive options and cannot be used with others."
    echo -e "  ${BLUE}--config-file${NC} and ${BLUE}--location${NC} can be used independently or together."
    echo
    echo -e "${BOLD}${YELLOW}Permissions:${NC}"
    echo -e "${BLUE}root${NC} ${YELLOW}permissions are required to run, install or update this script.${NC}"
}


# Function to check for required dependencies
check_dependencies() {
    log "${BG_BLUE} DEP CHECK  ${NC} - [→] Checking for required dependencies...${NC}"

    mkdir -p "$TOOL_ROOT"   # ensure vendored path exists

    local missing_dependencies=()
    local dependencies=("${DEPENDENCIES[@]}")

    for dep in "${dependencies[@]}"; do
        if [[ "$dep" == "yq" ]]; then
            # yq - check for our vendored binary
            if [[ ! -x "$TOOL_ROOT/yq" ]]; then
                log "${BG_BLUE} DEP CHECK  ${NC} - ${YELLOW}[-] yq (vendored) is not installed.${NC}"
                missing_dependencies+=("yq")
            else
                log "${BG_BLUE} DEP CHECK  ${NC} - ${BLUE}[-] yq (vendored) is installed.${NC}"
            fi
        else
            if ! command -v "$dep" &> /dev/null; then
                log "${BG_BLUE} DEP CHECK  ${NC} - ${YELLOW}[-] $dep is not installed.${NC}"
                missing_dependencies+=("$dep")
            else
                log "${BG_BLUE} DEP CHECK  ${NC} - ${BLUE}[-] $dep is installed.${NC}"
            fi
        fi
    done

    if [ ${#missing_dependencies[@]} -ne 0 ]; then
        install_dependencies "${missing_dependencies[@]}"
    else
        log "${BG_BLUE} DEP CHECK  ${NC} - ${GREEN}[✔] All dependencies are installed.${NC}\n"
    fi
}


# Function to install required dependencies
install_dependencies() {
    local deps=("$@")
    local missing=0
    local yq_version="v4.44.3"

    # map uname -m to yq binary names
    local arch
    arch=$(uname -m)
    case "$arch" in
        x86_64) arch="linux_amd64" ;;
        aarch64) arch="linux_arm64" ;;
        armv7l|armv6l) arch="linux_arm" ;;
        *) arch="linux_amd64" ;;
    esac

    # Separate apt-deps vs yq
    local apt_deps=()
    for d in "${deps[@]}"; do
        [[ "$d" == "yq" ]] || apt_deps+=("$d")
    done

    # 1) Install apt-based deps
    if is_debian_or_ubuntu && [ ${#apt_deps[@]} -gt 0 ]; then
        log "${BG_BLUE} DEP CHECK  ${NC} - [→] Updating package lists…${NC}"
        apt-get update -qq
        for pkg in "${apt_deps[@]}"; do
            log "${BG_BLUE} DEP CHECK  ${NC} - [→] Installing ${BLUE}$pkg${NC}…"
            if DEBIAN_FRONTEND=noninteractive apt-get install -y "$pkg" &> /dev/null; then
                log "${BG_BLUE} DEP CHECK  ${NC} - ${GREEN}[✔] $pkg installed successfully.${NC}"
            else
                log "${BG_BLUE} DEP CHECK  ${NC} - ${RED}[✖] Failed to install $pkg.${NC}"
                missing=$((missing+1))
            fi
        done
    else
        for pkg in "${apt_deps[@]}"; do
            log "${BG_BLUE} DEP CHECK  ${NC} - ${YELLOW}[!] Please install $pkg manually.${NC}"
            missing=$((missing+1))
        done
    fi

    # 2) Vendor Mike Farrah's yq into $TOOL_ROOT/yq
    if [[ " ${deps[*]} " == *" yq "* ]]; then
        local yq_dest="$TOOL_ROOT/yq"
        local yq_tmp="${yq_dest}.tmp.$$"

        # Ensure target directory exists
        mkdir -p "$TOOL_ROOT"

        log "${BG_BLUE} DEP CHECK  ${NC} - [→] Installing Mike Farrah yq to ${MAGENTA}$yq_dest${NC}…"
        # Retry and download atomically
        if curl -sS --fail --retry 3 --retry-delay 2 \
             -L "https://github.com/mikefarah/yq/releases/download/${yq_version}/yq_${arch}" \
             -o "$yq_tmp" \
           && chmod +x "$yq_tmp" \
           && mv -f "$yq_tmp" "$yq_dest"; then
            log "${BG_BLUE} DEP CHECK  ${NC} - ${GREEN}[✔] yq installed successfully.${NC}"
        else
            rm -f "$yq_tmp"
            log "${BG_BLUE} DEP CHECK  ${NC} - ${RED}[✖] Failed to install yq.${NC}"
            missing=$((missing+1))
        fi
    fi

    # Final check
    if [ $missing -ne 0 ]; then
        log "${BG_BLUE} DEP CHECK  ${NC} - ${RED}[✖] Some dependencies failed to install. Exiting.${NC}"
        exit $EXIT_DEPS
    else
        log "${BG_BLUE} DEP CHECK  ${NC} - ${GREEN}[✔] All dependencies installed successfully.${NC}\n"
    fi
}



# Function to install the script
install_script() {
    # We need deps (git/curl/jq) before we can clone
    check_dependencies
    log "${BG_BLUE} INSTALLER  ${NC} - [→] Starting tool installation...${NC}"

    # Version sanity if an older binary exists (no install yet)
    local installed_version=""
    local new_version="$TOOL_VERSION"
    if [[ -f "$BIN_PATH/$TOOL_NAME" ]]; then
        installed_version=$(grep '^TOOL_VERSION=' "$BIN_PATH/$TOOL_NAME" | head -n1 | cut -d'=' -f2- | sed 's/#.*//' | tr -d ' "')
        if [[ -n "$installed_version" ]]; then
            log "${BG_BLUE} INSTALLER  ${NC} - [-] Installed version: ${MAGENTA}${installed_version}${NC}"
            log "${BG_BLUE} INSTALLER  ${NC} - [-] New version: ${MAGENTA}${new_version}${NC}"
            if ! version_diff "$new_version" "$installed_version"; then
                log "${BG_BLUE} INSTALLER  ${NC} - ${RED}[✖] Installed version (${installed_version}) is newer than current (${new_version}). Exiting.${NC}"
                exit 1
            fi
        else
            log "${BG_BLUE} INSTALLER  ${NC} - ${YELLOW}[!] Unable to determine installed version. Proceeding.${NC}"
        fi
    fi

    # --- Clone DNS repo FIRST; abort if it fails or isn't sane ---
    # Don't pre-create $DNS_REPO_DIR; let git do it (update_git_repo creates tmp and swaps in)
    if ! update_git_repo "$DNS_REPO_URL" "$DNS_REPO_DIR" "$DNS_TOKEN_NAME" "$DNS_ACCESS_TOKEN" "DNS"; then
        log "${BG_BLUE} INSTALLER  ${NC} - ${RED}[✖] DNS repo clone failed and no valid cache exists. Installation cannot continue.${NC}"
        log "${BG_BLUE} INSTALLER  ${NC} - ${YELLOW}[!] Fix credentials/network and re-run: ${BLUE}$TOOL_NAME --install${NC}"
        exit $EXIT_GIT
    fi

    # Extra sanity: must have expected server file for this LOCATION_CONFIG
    local expected_file="${DNS_REPO_DIR}/servers/${LOCATION_CONFIG}_server.yml"
    if [[ ! -f "$expected_file" ]]; then
        log "${BG_BLUE} INSTALLER  ${NC} - ${RED}[✖] Expected server config missing after sync: ${expected_file}${NC}"
        log "${BG_BLUE} INSTALLER  ${NC} - ${YELLOW}[!] Check LOCATION_CONFIG, access rights, and repo contents, then re-run install.${NC}"
        exit 1
    fi

    # Create config dir and install files
    mkdir -p "$LOCAL_CONFIG_DIR"

    # Ensure log directory/file exist with sane perms
    mkdir -p "$(dirname "$LOG_FILE")"
    : > "$LOG_FILE" || true
    chown root:root "$LOG_FILE" 2>/dev/null || true
    chmod 0640 "$LOG_FILE" 2>/dev/null || true

    # Configure log rotation
    install_logrotate

    # Install/refresh the tool binary
    if cp -u "$0" "$BIN_PATH/$TOOL_NAME"; then
        chmod +x "$BIN_PATH/$TOOL_NAME"
        log "${BG_BLUE} INSTALLER  ${NC} - ${GREEN}[✔] Tool installed to $BIN_PATH/$TOOL_NAME${NC}"
    else
        log "${BG_BLUE} INSTALLER  ${NC} - ${RED}[✖] Failed to install the tool to $BIN_PATH/$TOOL_NAME${NC}"
        exit 1
    fi

    # Copy config (backup if it already exists)
    if [[ -f "$LOCAL_CONFIG_DIR/$CONF_NAME" ]]; then
        log "${BG_BLUE} INSTALLER  ${NC} - ${YELLOW}[!] Existing configuration file found at $LOCAL_CONFIG_DIR/$CONF_NAME${NC}"
        if ! cp -f "$LOCAL_CONFIG_DIR/$CONF_NAME" "$LOCAL_CONFIG_DIR/$CONF_NAME.bak"; then
            log "${BG_BLUE} INSTALLER  ${NC} - ${RED}[✖] Failed to backup the existing configuration file.${NC}"
            exit 1
        fi
        log "${BG_BLUE} INSTALLER  ${NC} - ${GREEN}[✔] Backed up existing configuration file to $LOCAL_CONFIG_DIR/$CONF_NAME.bak${NC}"
    fi
    if cp -u "$CONF_NAME" "$LOCAL_CONFIG_DIR/$CONF_NAME"; then
        chmod 600 "$LOCAL_CONFIG_DIR/$CONF_NAME"
        log "${BG_BLUE} INSTALLER  ${NC} - ${GREEN}[✔] Configuration file copied to $LOCAL_CONFIG_DIR/$CONF_NAME${NC}"
    else
        log "${BG_BLUE} INSTALLER  ${NC} - ${RED}[✖] Failed to copy the configuration file to $LOCAL_CONFIG_DIR/$CONF_NAME${NC}"
        exit 1
    fi

    # Setup cron job
    cron_job_setup

    log "      \n${BOLD}${GREEN}🚀 Tool install complete! 🚀${NC}\n"
    exit 0
}


# Setup log rotation
install_logrotate() {
  local lr="/etc/logrotate.d/${TOOL_NAME}"
  local log="${LOG_FILE:-/var/log/dns-sync.log}"

  # Make sure the log exists (installer should have done this already)
  mkdir -p "$(dirname "$log")"
  : > "$log" || true
  chown root:root "$log" 2>/dev/null || true
  chmod 0640 "$log" 2>/dev/null || true

  cat > "$lr" <<EOF
${log} {
    weekly
    size 5M
    rotate 7
    compress
    delaycompress
    missingok
    notifempty
    copytruncate
    create 0640 root root
}
EOF

  # Quick syntax test (won't rotate now, just validates)
  if command -v logrotate >/dev/null 2>&1; then
    logrotate -d "$lr" >/dev/null 2>&1 && \
      log "${BG_BLUE} INSTALLER  ${NC} - ${GREEN}[✔] Logrotate config installed at $lr${NC}" || \
      log "${BG_BLUE} INSTALLER  ${NC} - ${YELLOW}[!] Logrotate config installed, but dry-run reported warnings.${NC}"
  else
    log "${BG_BLUE} INSTALLER  ${NC} - ${YELLOW}[!] logrotate binary not found in PATH; config still written to $lr${NC}"
  fi
}



# Clone the tool repo into a fresh destination without any caching/backups.
# Supports public HTTPS, SSH, and private HTTPS (if TOKEN_NAME + ACCESS_TOKEN provided).
# Usage: clone_tool_repo <repo_url> <dest_dir> <token_name> <token>
clone_tool_repo() {
    local repo_url="$1"
    local dest_dir="$2"
    local token_name="$3"
    local access_token="$4"

    # Temporarily disable ERR trap and errexit; we'll handle failures ourselves.
    local _prev_err_trap
    _prev_err_trap="$(trap -p ERR)"
    trap '' ERR
    set +e

    # Build URL (SSH as-is; HTTPS with/without basic auth)
    local repo_url_auth repo_url_safe
    if [[ "$repo_url" =~ ^(git@|ssh://) ]]; then
        repo_url_auth="$repo_url"
        repo_url_safe="$repo_url"
    else
        if [[ -n "${token_name:-}" && -n "${access_token:-}" ]]; then
            repo_url_auth="${repo_url/https:\/\//https://${token_name}:${access_token}@}"
            repo_url_safe="${repo_url/https:\/\//https://${token_name}:*****@}"
        else
            repo_url_auth="$repo_url"
            repo_url_safe="$repo_url"
        fi
    fi

    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Syncing TOOL from ${MAGENTA}${repo_url_safe}${NC}"

    # Always start clean; no-cache policy for tool updates
    rm -rf -- "$dest_dir"
    mkdir -p -- "$(dirname "$dest_dir")"

    # Clone into a unique temp dir first, then swap in
    local tmpdir
    tmpdir="$(mktemp -d "${dest_dir}.tmp.XXXX")" || {
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Failed to create temp directory for clone.${NC}"
        # restore traps
        eval "$_prev_err_trap"
        set -e
        return 1
    }

    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Fresh-cloning into ${BLUE}${tmpdir}${NC}"

    git clone --depth=1 "$repo_url_auth" "$tmpdir" 2>&1 \
      | sed "s|$access_token|*****|g" \
      | while IFS= read -r line; do
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[-] ${line}${NC}"
        done
    local st=${PIPESTATUS[0]}

    if (( st != 0 )); then
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Failed to clone tool repo; check URL/credentials/network.${NC}"
        if [[ "$repo_url" =~ ^(git@|ssh://) ]]; then
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] Using SSH? Ensure the host has valid SSH keys and repo access.${NC}"
        else
            if [[ -z "${token_name:-}" || -z "${access_token:-}" ]]; then
                log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] If this is a private repository, set TOOL_TOKEN_NAME and TOOL_ACCESS_TOKEN, or use an SSH URL.${NC}"
            fi
        fi
        rm -rf -- "$tmpdir"
        eval "$_prev_err_trap"
        set -e
        return 1
    fi

    # Atomically replace destination
    mv -f -- "$tmpdir" "$dest_dir" 2>/dev/null || {
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Failed to move cloned repo into place (${dest_dir}).${NC}"
        rm -rf -- "$tmpdir"
        eval "$_prev_err_trap"
        set -e
        return 1
    }

    log "${BG_BLUE}  GIT SYNC  ${NC} - ${GREEN}[✔] Cloned tool repo successfully into ${BLUE}${dest_dir}${NC}"

    # Restore traps & errexit
    eval "$_prev_err_trap"
    set -e
    return 0
}


# Update the tool from the repo using a truly ephemeral temp base.
# - Clones to /tmp/dns-sync-update.XXXX (unique per run)
# - Compares version and checksum before replacing the installed binary
# - Leaves current install intact on any failure
update_tool_function() {
    # 0) Create a per-run temp dir
    local tmpdir
    tmpdir="$(mktemp -d "/tmp/dns-sync-update.XXXX")" || {
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Failed to create ephemeral temp directory for update.${NC}"
        return 1
    }

    # 1) Fresh clone of the tool repo into tmpdir (no caching)
    if ! clone_tool_repo "$TOOL_REPO_URL" "$tmpdir" "${TOOL_TOKEN_NAME:-}" "${TOOL_ACCESS_TOKEN:-}"; then
        # clone_tool_repo already logged helpful hints
        rm -rf -- "$tmpdir" 2>/dev/null || true
        return 1
    fi

    # 2) Locate the new script in the cloned repo
    local new_script="$tmpdir/$TOOL_NAME.sh"
    if [[ ! -f "$new_script" ]]; then
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Cloned repo does not contain ${TOOL_NAME}.sh at the root.${NC}"
        rm -rf -- "$tmpdir" 2>/dev/null || true
        return 1
    fi

    # 3) Read versions
    local current_version="$TOOL_VERSION"
    local new_version
    new_version="$(grep -E '^TOOL_VERSION=' "$new_script" | sed -E 's/^TOOL_VERSION="([^"]+)".*$/\1/')" || true

    if [[ -z "$new_version" ]]; then
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Unable to parse TOOL_VERSION from cloned script.${NC}"
        rm -rf -- "$tmpdir" 2>/dev/null || true
        return 1
    fi

    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Local version: ${MAGENTA}${current_version}${NC}"
    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Repo version:  ${MAGENTA}${new_version}${NC}"

    # 4) Decide if we need to update
    local needs_update=0
    if version_diff "$new_version" "$current_version" && [[ "$new_version" != "$current_version" ]]; then
        log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Newer version detected: ${current_version} → ${new_version}"
        needs_update=1
    else
        # Same or older; if same, compare checksums
        if [[ "$new_version" == "$current_version" && -f "$BIN_PATH/$TOOL_NAME" ]]; then
            local sha_local sha_new
            read -r sha_local _ < <(sha256sum "$BIN_PATH/$TOOL_NAME")
            read -r sha_new   _ < <(sha256sum "$new_script")
            if [[ "$sha_local" != "$sha_new" ]]; then
                log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Version tags match but code differs (checksum mismatch)."
                needs_update=1
            else
                log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] No update; versions and checksums match.${NC}"
            fi
        elif [[ ! -f "$BIN_PATH/$TOOL_NAME" ]]; then
            # Fresh install of the binary via updater (edge case)
            needs_update=1
        else
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] No update; installed (${current_version}) ≥ repo (${new_version}).${NC}"
        fi
    fi

    # 5) Apply update if needed (atomic enough for a single file)
    if (( needs_update )); then
        if cp -f -- "$new_script" "$BIN_PATH/$TOOL_NAME" && chmod +x "$BIN_PATH/$TOOL_NAME"; then
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${GREEN}[✔] Tool updated to version ${MAGENTA}${new_version}${NC} at ${BLUE}${BIN_PATH}/${TOOL_NAME}${NC}"
        else
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Failed to install updated binary to ${BIN_PATH}/${TOOL_NAME}.${NC}"
            rm -rf -- "$tmpdir" 2>/dev/null || true
            return 1
        fi
    fi

    rm -rf -- "$tmpdir" 2>/dev/null || true
    log "\n${GREEN}DNS-SYNC: Tool update process complete at $(date)${NC}\n"
    return 0
}



is_cron_nickname() {
    case "$1" in
      @reboot|@hourly|@daily|@weekly|@monthly|@yearly|@annually) return 0;;
      *) return 1;;
    esac
}

# Function to validate cron schedule format
validate_cron_schedule() {
    local schedule="$1" type="$2"
    local regex='^((\*|([0-5]?[0-9])|(\*/[0-9]+)|([0-5]?[0-9](-[0-5]?[0-9])?(,[0-5]?[0-9])*))\s+){4}(\*|([0-5]?[0-9])|(\*/[0-9]+)|([0-5]?[0-9](-[0-5]?[0-9])?(,[0-5]?[0-9])*))$'
    if is_cron_nickname "$schedule" || [[ "$schedule" =~ $regex ]]; then
      log "${BG_BLUE}  CRON JOB  ${NC} - ${GREEN}[→] Valid cron schedule format for $type: $schedule.${NC}"
      return
    fi
    if [[ $type == "polling" ]]; then
      log "${BG_BLUE}  CRON JOB  ${NC} - ${YELLOW}[!] Invalid schedule '$schedule' (polling). Using default */5 * * * *.${NC}"
      CUSTOM_CRON="*/5 * * * *"
    else
      log "${BG_BLUE}  CRON JOB  ${NC} - ${YELLOW}[!] Invalid schedule '$schedule' (update). Using default 0 0 * * *.${NC}"
      CUSTOM_UPDATE_CRON="0 0 * * *"
    fi
}


# Function to set up cron jobs
cron_job_setup() {
    log "\n${BG_BLUE}  CRON JOB  ${NC} - [→] Setting up cron jobs...${NC}"

    # Validate any custom cron timings are valid
    validate_cron_schedule "$CUSTOM_CRON" "polling"
    validate_cron_schedule "$CUSTOM_UPDATE_CRON" "update"

    # Define the cron job commands
    local main_cron_job="$CUSTOM_CRON $TOOL_FULL_PATH"
    local update_cron_job="$CUSTOM_UPDATE_CRON $TOOL_FULL_PATH --update-tool"

    # Get existing cron jobs, handle the case where no crontab exists
    local existing_cron_jobs
    existing_cron_jobs=$(crontab -l 2>/dev/null || true)

    # Remove existing cron jobs that match the script's cron jobs
    existing_cron_jobs=$(echo "$existing_cron_jobs" | grep -vF -x "$main_cron_job" | grep -vF -x "$update_cron_job")

    # Combine existing cron jobs with the new jobs
    local new_cron_jobs
    new_cron_jobs=$(printf "%s\n%s\n%s\n" "$existing_cron_jobs" "$main_cron_job" "$update_cron_job")

    # Attempt to update the crontab
    if echo "$new_cron_jobs" | crontab -; then
        log "${BG_BLUE}  CRON JOB  ${NC} - ${GREEN}[-] Crontab updated.${NC}"
        log "${BG_BLUE}  CRON JOB  ${NC} - ${GREEN}[✔] Cron jobs set up successfully.${NC}\n"
    else
        log "${BG_BLUE}  CRON JOB  ${NC} - ${RED}[✖] Failed to update cron jobs.${NC}\n"
        return 1
    fi
}


# URL-encode a string (spaces → %20, others → %XX)
urlencode() {
    local str="$1" out c esc
    out=""
    for ((i=0; i<${#str}; i++)); do
        c=${str:i:1}
        case "$c" in
            [a-zA-Z0-9.~_-]) out+="$c" ;;
            ' ') out+="%20" ;;
            *) printf -v esc '%%%02X' "'$c"; out+="$esc" ;;
        esac
    done
    echo "$out"
}


# Function to pull the latest updates from the Git repository
update_git_repo() {
    # Temporarily disable ERR trap and errexit so we can handle git failures ourselves
    local _prev_err_trap
    _prev_err_trap="$(trap -p ERR)"
    trap '' ERR
    set +e

    local repo_url="$1"
    local local_repo_dir="$2"
    local token_name="$3"
    local access_token="$4"
    local repo_type="$5"

    # Build the URL we actually use:
    # - SSH URLs: use as-is and don't try to inject tokens
    # - HTTPS without creds: use as-is (public)
    # - HTTPS with creds: inject basic auth
    local repo_url_auth repo_url_safe
    if [[ "$repo_url" =~ ^(git@|ssh://) ]]; then
        repo_url_auth="$repo_url"
        repo_url_safe="$repo_url"
    else
        if [[ -n "${token_name:-}" && -n "${access_token:-}" ]]; then
            repo_url_auth="${repo_url/https:\/\//https://${token_name}:${access_token}@}"
            repo_url_safe="${repo_url/https:\/\//https://${token_name}:*****@}"
        else
            repo_url_auth="$repo_url"
            repo_url_safe="$repo_url"
        fi
    fi

    local GIT_LOG_PREFIX="${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[-] "

    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Syncing ${repo_type} from ${MAGENTA}${repo_url_safe}${NC}"
    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Local repository directory is ${BLUE}${local_repo_dir}${NC}"

    # Ensure parent directory exists
    mkdir -p "$(dirname "$local_repo_dir")"

    # ——— 1) If already a Git repo, fetch & hard-reset to origin ———
    if [[ -d "$local_repo_dir/.git" ]]; then
        # Make sure remote URL is up to date (auth or not)
        git -C "$local_repo_dir" remote set-url origin "$repo_url_auth" 2>/dev/null

        log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Fetching latest from origin…"
        git -C "$local_repo_dir" fetch --prune 2>&1 \
          | sed "s|$access_token|*****|g" \
          | while read -r line; do log "${GIT_LOG_PREFIX}${line}${NC}"; done
        local fetch_status=${PIPESTATUS[0]}

        if (( fetch_status != 0 )); then
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] git fetch failed; using cached copy${NC}"
            # Restore traps & errexit, report success (we keep cache)
            eval "$_prev_err_trap"
            set -e
            return 0
        fi

        # Determine branch (fallback to master if detached or error)
        local branch
        branch=$(git -C "$local_repo_dir" rev-parse --abbrev-ref HEAD 2>/dev/null)
        [[ -z "$branch" || "$branch" == "HEAD" ]] && branch="master"

        log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Resetting local to origin/${branch}…"
        git -C "$local_repo_dir" reset --hard "origin/${branch}" 2>&1 \
          | while read -r line; do log "${GIT_LOG_PREFIX}${line}${NC}"; done
        local reset_status=${PIPESTATUS[0]}

        if (( reset_status == 0 )); then
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${GREEN}[✔] Repo reset to origin/${branch}${NC}"
        else
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] git reset failed; using cached copy${NC}"
        fi

        # Restore traps & errexit and exit success (cache remains valid)
        eval "$_prev_err_trap"
        set -e
        return 0
    fi

    # ——— 2) Otherwise, shallow-clone into a temp dir and swap in ———
    local tmp_repo
    tmp_repo="$(mktemp -d "${local_repo_dir}.tmp.XXXX")"
    log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Cloning into temporary directory ${BLUE}${tmp_repo}${NC}…"

    git clone --depth=1 "$repo_url_auth" "$tmp_repo" 2>&1 \
      | sed "s|$access_token|*****|g" \
      | while read -r line; do log "${GIT_LOG_PREFIX}${line}${NC}"; done
    local clone_status=${PIPESTATUS[0]}

    if (( clone_status != 0 )); then
        # No existing repo/cache to fall back to
        log "${BG_BLUE}  GIT SYNC  ${NC} - ${RED}[✖] Clone failed and no cache exists; aborting.${NC}"
        # Helpful hint depending on auth method
        if [[ ! "$repo_url" =~ ^(git@|ssh://) ]]; then
            if [[ -z "${token_name:-}" || -z "${access_token:-}" ]]; then
                log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] If this is a private repository, provide *_TOKEN_NAME and *_ACCESS_TOKEN, or use an SSH URL with host SSH keys.${NC}"
            fi
        else
            log "${BG_BLUE}  GIT SYNC  ${NC} - ${YELLOW}[!] Using SSH? Ensure the host has valid SSH keys and repo access.${NC}"
        fi
        rm -rf "$tmp_repo"
        eval "$_prev_err_trap"
        set -e
        return 1
    fi

    # Success: atomically replace any existing dir (back up & prune old backups)
    if [[ -d "$local_repo_dir" ]]; then
        local backup="${local_repo_dir}_old_$(date +%F_%T)"
        log "${BG_BLUE}  GIT SYNC  ${NC} - [→] Backing up existing directory to ${BLUE}${backup}${NC}"
        mv "$local_repo_dir" "$backup"

        # Prune old backups, keep the newest one
        local parent_dir base_name
        parent_dir="$(dirname "$local_repo_dir")"
        base_name="$(basename "$local_repo_dir")"
        cd "$parent_dir" || { rm -rf "$tmp_repo"; eval "$_prev_err_trap"; set -e; return 1; }
        ls -1d "${base_name}_old_"* 2>/dev/null \
          | sort -r \
          | tail -n +2 \
          | xargs -r rm -rf
    fi

    mv "$tmp_repo" "$local_repo_dir"
    log "${BG_BLUE}  GIT SYNC  ${NC} - ${GREEN}[✔] Cloned ${repo_type} into ${BLUE}${local_repo_dir}${NC}"

    # Restore traps & errexit
    eval "$_prev_err_trap"
    set -e
    return 0
}

# Function to update and sort the custom.list (Pi-hole v5)
update_and_sort_custom_list() {
    local pihole_custom_list="$PIHOLE_CUSTOM_LIST"
    local tmp_list
    tmp_list="$(mktemp)" || { log "${BG_BLUE}  UPDATING  ${NC} - ${RED}[✖] Failed to create temp file.${NC}"; exit $EXIT_IO; }

    # Init diff maps fresh each run
    declare -gA added_entries=()
    declare -gA removed_entries=()
    declare -gA updated_entries=()

    # Apply exceptions and drop them from desired entries
    apply_exceptions
    for domain in "${!exception_entries[@]}"; do
        if [[ -n "${all_processed_entries[$domain]:-}" ]]; then
            unset "all_processed_entries[$domain]"
            log "${BG_BLUE} EXCEPTION  ${NC} - [-] Exception applied, removing entry for: ${MAGENTA}$domain${NC}"
        fi
    done
    log "${BG_BLUE} EXCEPTION  ${NC} - ${GREEN}[✔] Exceptions applied and removed from DNS entries.${NC}\n"

    # Compute added / updated vs current_entries (v5 has single IP string per domain)
    local d
    for d in "${!all_processed_entries[@]}"; do
        if [[ -z "${current_entries[$d]:-}" ]]; then
            added_entries["$d"]="${all_processed_entries[$d]}"
        elif [[ "${current_entries[$d]}" != "${all_processed_entries[$d]}" ]]; then
            updated_entries["$d"]="${current_entries[$d]} -> ${all_processed_entries[$d]}"
        fi
    done

    # Compute removed: domains present in current but not in desired (post-exceptions)
    for d in "${!current_entries[@]}"; do
        if [[ -z "${all_processed_entries[$d]:-}" ]]; then
            removed_entries["$d"]="${current_entries[$d]}"
        fi
    done

    # Stats
    local total_entries=${#all_processed_entries[@]}
    log "${BG_MAGENTA}    INFO    ${NC} - ${MAGENTA}[→] Total entries to be written: ${NC}${total_entries}"
    log "${BG_MAGENTA}    INFO    ${NC} - ${MAGENTA}[→] Number of malformed entries: ${NC}${malformed_entries_count}"
    log "${BG_MAGENTA}    INFO    ${NC} - ${MAGENTA}[→] Number of entries added: ${NC}${#added_entries[@]}"
    log "${BG_MAGENTA}    INFO    ${NC} - ${MAGENTA}[→] Number of entries removed: ${NC}${#removed_entries[@]}"
    log "${BG_MAGENTA}    INFO    ${NC} - ${MAGENTA}[→] Number of entries updated: ${NC}${#updated_entries[@]}"
    log "${BG_MAGENTA}    INFO    ${NC} - ${GREEN}[✔] DNS list generated${NC}\n"

    # Detail logs
    if (( ${#added_entries[@]} )); then
        log "${BG_BLUE}  SORTING   ${NC} - ${GREEN}[+] Entries added:${NC}"
        for d in "${!added_entries[@]}"; do
            log "    ${added_entries[$d]} $d"
        done
    fi
    if (( ${#removed_entries[@]} )); then
        log "${BG_BLUE}  SORTING   ${NC} - ${RED}[-] Entries removed:${NC}"
        for d in "${!removed_entries[@]}"; do
            log "    ${removed_entries[$d]} $d"
        done
    fi
    if (( ${#updated_entries[@]} )); then
        log "${BG_BLUE}  SORTING   ${NC} - ${YELLOW}[~] Entries updated:${NC}"
        for d in "${!updated_entries[@]}"; do
            log "    $d: ${updated_entries[$d]}"
        done
    fi

    # Build new file: ONE line per IP: "IP domain"
    for d in "${!all_processed_entries[@]}"; do
        read -r -a ips <<< "${all_processed_entries[$d]}"
        for ip in "${ips[@]}"; do
            printf '%s %s\n' "$ip" "$d" >> "$tmp_list"
        done
    done

    # Sort deterministically by domain then IP(s)
    LC_ALL=C sort -k2,2 -k1,1 "$tmp_list" -o "$tmp_list"

    # Ensure target exists for diff
    [[ -f "$pihole_custom_list" ]] || : > "$pihole_custom_list"

    # Compare, optionally apply
    if diff -q <(LC_ALL=C sort "$tmp_list") <(LC_ALL=C sort "$pihole_custom_list") >/dev/null; then
        log "${BG_BLUE}  UPDATING  ${NC} - ${BLUE}[-] No changes in DNS lists. Skipping update of custom.list.${NC}\n"
        changes_made=0
        rm -f "$tmp_list"
        return 0
    fi

    if (( dry_run )); then
        log "${BG_MAGENTA}  DRY-RUN   ${NC} - [→] Changes detected but not writing ${pihole_custom_list} in dry-run mode.${NC}\n"
        changes_made=0
        rm -f "$tmp_list"
        return 0
    fi

    # Apply changes atomically
    if mv -f -- "$tmp_list" "$pihole_custom_list"; then
        chmod 644 "$pihole_custom_list" || true
        changes_made=1
        log "${BG_BLUE}  UPDATING  ${NC} - ${GREEN}[✔] custom.list updated.${NC}\n"
    else
        rm -f "$tmp_list"
        log "${BG_BLUE}  UPDATING  ${NC} - ${RED}[✖] Failed to write ${pihole_custom_list}.${NC}"
        exit $EXIT_IO
    fi
}



# Function to process DNS lists from the configuration file
process_dns_lists() {
    local location_name="$1"
    local path="$2"
    local config_dir="servers"
    local server_config_file="${location_name}_server.yml"

    # Reset desired map so deletions are detected
    declare -gA all_processed_entries=()

    log "\n${BG_BLUE} PROCESSING ${NC} - [→] Processing server configuration file at: ${MAGENTA}$path/$config_dir/$server_config_file${NC}"

    if [[ ! -f "$path/$config_dir/$server_config_file" ]]; then
        log "${BG_BLUE} PROCESSING ${NC} - ${RED}[✖] ERROR: Configuration file $server_config_file not found. Exiting.${NC}"
        exit 1
    fi

    mapfile -t dns_lists < <("${YQ_BINARY}" eval '.dns_lists[]' "$path/$config_dir/$server_config_file")
    if [[ ${#dns_lists[@]} -eq 0 ]]; then
        log "${BG_BLUE} PROCESSING ${NC} - ${RED}[✖] ERROR: No lists found in $server_config_file. Exiting.${NC}"
        exit 1
    fi

    log "${BG_BLUE} PROCESSING ${NC} - ${BLUE}[→] Starting to process DNS lists...${NC}"
    for list_name in "${dns_lists[@]}"; do
        local git_list_file="$path/lists/$list_name.conf"
        if [[ -f "$git_list_file" ]]; then
            log "${BG_BLUE} PROCESSING ${NC} - [→] Processing list: ${MAGENTA}$list_name${NC} from file ${MAGENTA}$git_list_file${NC}"
            update_dns_list "$git_list_file"
        else
            log "${BG_BLUE} PROCESSING ${NC} - ${YELLOW}[!] WARNING: List file ${MAGENTA}$git_list_file${NC} not found. Skipping this list."
        fi
    done

    log "${BG_BLUE} PROCESSING ${NC} - ${GREEN}[✔] Finished processing all DNS lists${NC}\n"
}


# Function to update DNS list entries
update_dns_list() {
    set +e
    local git_list_file="$1"
    local ip domain line

    while IFS= read -r raw_line || [[ -n "$raw_line" ]]; do
        # Strip CR (Windows) and normalize whitespace
        line="${raw_line%$'\r'}"
        line=$(printf "%s" "$line" \
            | tr '\t' ' ' \
            | sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//')

        # skip comments/empty
        [[ "$line" =~ ^# ]] || [[ -z "$line" ]] && continue

        # split into ip + domain
        read -r ip domain <<<"$line"
        ip=${ip//[[:space:]]/}
        domain=${domain//[[:space:]]/}

        # validate
        if ! is_valid_ip "$ip"; then
            log "${YELLOW}   WARNING   - [!] ${NC} Invalid IP '$ip' in $git_list_file, skipping"
            continue
        fi
        if ! is_valid_domain "$domain"; then
            log "${YELLOW}   WARNING   - [!] ${NC} Invalid domain '$domain' in $git_list_file, skipping"
            continue
        fi

        # accumulate
        all_processed_entries["$domain"]+="$ip "
    done < "$git_list_file"

    # de-dupe each domain’s IP string
    local d
    for d in "${!all_processed_entries[@]}"; do
        read -r -a ips <<< "${all_processed_entries[$d]}"
        mapfile -t uniq_ips < <(printf '%s\n' "${ips[@]}" | awk '!seen[$0]++')
        all_processed_entries["$d"]="${uniq_ips[*]}"
    done

    set -e
    log "${BG_BLUE} PROCESSING ${NC} - ${GREEN}[✔] $git_list_file processed.${NC}"
}



# Function to read existing entries from the custom.list file
read_current_entries() {
    local pihole_custom_list="$PIHOLE_CUSTOM_LIST"
    current_entries=()

    if [[ ! -f "$pihole_custom_list" ]]; then
        log "${BG_BLUE} PROCESSING ${NC} - ${YELLOW}[!] WARNING: Can't find custom.list at ${MAGENTA}$pihole_custom_list${NC}. A new one will be created.${NC}"
        : > "$pihole_custom_list"
        return
    fi

    # Read each line, strip CR if present, and accumulate IPs per domain
    while IFS= read -r raw || [[ -n "$raw" ]]; do
        # Strip Windows line ending
        local line="${raw%$'\r'}"
        # Skip blanks and comments
        [[ -z "$line" || "$line" =~ ^# ]] && continue

        local ip domain
        read -r ip domain _ <<<"$line"
        [[ -z "$ip" || -z "$domain" ]] && continue

        # Append IP to domain’s list
        current_entries["$domain"]+="$ip "
    done < "$pihole_custom_list"

    # Trim trailing spaces from each value
    local d
    for d in "${!current_entries[@]}"; do
        current_entries["$d"]="$(echo "${current_entries[$d]}" | xargs)"
    done
}


# Function to apply exceptions to DNS entries
apply_exceptions() {
    exception_entries=()

    local exceptions_file="${DNS_REPO_DIR}/exceptions/${LOCATION_CONFIG}_exceptions.conf"

    if [[ -f "$exceptions_file" ]]; then
        log "\n${BG_BLUE} EXCEPTIONS ${NC} - [→] Reading exceptions from $exceptions_file${NC}\n"

        while IFS= read -r line || [[ -n "$line" ]]; do
            # Skip lines starting with #
            [[ "$line" =~ ^# ]] && continue

            # Process non-comment lines
            if [[ -n "$line" ]]; then
                exception_entries["$line"]=1
            fi
        done < "$exceptions_file"
    else
        log "${BG_BLUE} EXCEPTION  ${NC} - ${YELLOW}[!] WARNING: No exceptions file found for $LOCATION_CONFIG, skipping exceptions.${NC}"
    fi
}



# Function to validate IP addresses (both IPv4 and IPv6)
is_valid_ip() {
  local ip="$1"
  if [[ "$ip" =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]]; then
    IFS='.' read -r a b c d <<<"$ip"
    for n in $a $b $c $d; do [[ $n -ge 0 && $n -le 255 ]] || return 1; done
    return 0
  fi
  # Use getent if available for IPv6 (accepts compressed forms)
  if command -v getent >/dev/null && getent ahosts "$ip" 2>/dev/null | grep -q ' RAW ' ; then
    return 0
  fi
  # Fallback: very permissive IPv6 (covers :: forms)
  [[ "$ip" =~ ^([[:xdigit:]]{0,4}:){2,7}[[:xdigit:]]{0,4}$ || "$ip" =~ ^::1$ || "$ip" =~ ^::$ ]] && return 0
  return 1
}



# Stricter but practical domain/hostname validation.
# Accepts single-label hostnames and FQDNs, optional trailing dot.
# Each label: 1–63 chars, alnum + hyphen (not starting/ending with hyphen).
is_valid_domain() {
    local d="$1"

    # Remove optional trailing dot
    [[ "$d" == *"." ]] && d="${d%.}"

    # Total length constraint (RFC max 253); single labels allowed
    if (( ${#d} == 0 || ${#d} > 253 )); then
        return 1
    fi

    # Split by dots and validate each label
    IFS='.' read -r -a labels <<< "$d"
    for lbl in "${labels[@]}"; do
        # length 1..63
        (( ${#lbl} >= 1 && ${#lbl} <= 63 )) || return 1
        # must start/end alnum
        [[ "$lbl" =~ ^[A-Za-z0-9] ]] || return 1
        [[ "$lbl" =~ [A-Za-z0-9]$ ]] || return 1
        # allowed chars are alnum or hyphen
        [[ "$lbl" =~ ^[A-Za-z0-9-]+$ ]] || return 1
    done

    return 0
}



# Function to reload Pi-hole service
reload_pihole() {
    # Dry‑run guard
    if (( dry_run )); then
        log "${BG_MAGENTA}  DRY-RUN    ${NC} - [→] Would reload Pi-hole service but skipping in dry‑run mode"
        return
    fi

    # Fix permissions of custom.list so pihole user can read
    log "${BG_BLUE}   RELOAD   ${NC} - [→] Setting permissions of custom.list${NC}"
    chown pihole:pihole "$PIHOLE_CUSTOM_LIST"
    chmod 644 "$PIHOLE_CUSTOM_LIST"

    log "${BG_BLUE}   RELOAD   ${NC} - ${BLUE}[→] Reloading Pi-hole service${NC}"

    {
        pihole restartdns 2>&1
    } | while IFS= read -r line; do
        log "${BG_BLUE}   RELOAD   ${NC} - ${MAGENTA}Output:${NC} $line"
    done

    # Check the exit status of the pihole command
    if [[ ${PIPESTATUS[0]} -ne 0 ]]; then
        log "${BG_BLUE}   RELOAD   ${NC} - ${RED}[✖] ERROR: Failed to reload Pi-hole service.${NC}\n"
        exit 1
    else
        log "${BG_BLUE}   RELOAD   ${NC} - ${GREEN}[✔] Pi-hole service reloaded successfully.${NC}\n"
    fi
}


# Function to list all configurations and their DNS entries
list_configs() {
    local filter_location="$1"
    local servers_dir="$DNS_REPO_DIR/servers"
    local lists_dir="$DNS_REPO_DIR/lists"

    if [[ ! -d "$servers_dir" ]]; then
        log "${RED}Error: Servers directory $servers_dir does not exist.${NC}"
        log "${YELLOW}Check that the DNS repository has been downloaded.${NC}"
        exit 1
    fi

    if [[ ! -d "$lists_dir" ]]; then
        log "${RED}Error: Lists directory $lists_dir does not exist.${NC}"
        exit 1
    fi

    # Loop over all server YAML files
    for server_file in "$servers_dir"/*_server.yml; do
        if [[ -f "$server_file" ]]; then
            local location_name
            location_name=$(basename "$server_file" "_server.yml")

            # If a location filter is provided, skip other locations
            if [[ -n "$filter_location" && "$location_name" != "$filter_location" ]]; then
                continue
            fi

            printf '%b\n' "${GREEN}Location: $location_name${NC}"

            # Extract the lists specified in the server YAML file
            mapfile -t dns_lists < <("${YQ_BINARY}" eval '.dns_lists[]' "$server_file")

            # Process each list specified in the server YAML file
            for list_name in "${dns_lists[@]}"; do
                local list_file="$lists_dir/$list_name.conf"

                printf '%b\n' "${YELLOW}Contents of ${BLUE}$list_name.conf${YELLOW}:${NC}"

                if [[ -f "$list_file" ]]; then
                    # Print the contents of the list file
                    while IFS= read -r line || [[ -n "$line" ]]; do
                        # Skip comment lines or empty lines
                        [[ "$line" =~ ^# ]] || [[ -z "$line" ]] && continue

                        # Split the line into IP and domain
                        read -r ip domain <<< "$line"

                        # Validate IP address format
                        if [[ ! $ip =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
                            printf '%b\n' "  ${RED}Invalid entry: '$line'. Expected format: 'IP DOMAIN'. Skipping...${NC}"
                            continue
                        fi

                        # Print the entry
                        printf '%b\n' "  $ip\t$domain"
                    done < "$list_file"
                else
                    printf '%b\n' "${ORANGE}Warning: List file $list_file not found.${NC}"
                fi

                echo  # Add a blank line after each list
            done

            echo  # Add a blank line after each location
        fi
    done
}


standard_run() {
    # CLI location override
    if [[ -n "$cli_location_config" ]]; then
        LOCATION_CONFIG="$cli_location_config"
    fi

    # Sanity: basic config presence (may bootstrap the repo)
    check_all_configurations
    log "${NC}${BG_MAGENTA}    INFO    ${NC} - [→] Server location set to ${BLUE}$LOCATION_CONFIG${NC} and is valid.${NC}\n"

    validate_cron_schedule "$CUSTOM_CRON" "polling"
    validate_cron_schedule "$CUSTOM_UPDATE_CRON" "update"
    log "${BG_BLUE}  CRON JOB  ${NC} - ${GREEN}[✔] Custom cron schedules validated.${NC}\n"

    malformed_entries_count=0
    changes_made=0

    if [[ "$PIHOLE_VERSION" == "6" ]]; then
        authenticate_pihole_v6
    fi

    # Always ensure we’re on the latest lists before processing
    update_git_repo "$DNS_REPO_URL" "$DNS_REPO_DIR" "$DNS_TOKEN_NAME" "$DNS_ACCESS_TOKEN" "DNS"

    process_dns_lists "$LOCATION_CONFIG" "$DNS_REPO_DIR"

    if [[ "$PIHOLE_VERSION" == "5" ]]; then
        read_current_entries
        update_and_sort_custom_list
        (( changes_made )) && reload_pihole
    else
        sync_dns_records_v6
    fi

    if (( errors )); then
        log "${BG_BLUE}  COMPLETE  ${NC} - DNS sync finished ${MAGENTA}with ERRORS${NC} at ${MAGENTA}$(date)${NC}"
        log "${BG_BLUE}  COMPLETE  ${NC} - ${RED}Some issues occurred; please check ${YELLOW}$LOG_FILE${NC}${NC}"
        log "\n${BOLD}${RED}  ⚠️ DNS Sync Completed with Errors!  ⚠️${NC}\n"
    else
        log "${BG_BLUE}  COMPLETE  ${NC} - DNS sync process complete at ${MAGENTA}$(date)${NC}"
        log "${BG_BLUE}  COMPLETE  ${NC} - ${GREEN}All changes processed successfully.${NC}"
        log "\n${BOLD}${GREEN}🚀 DNS Sync Complete! 🚀${NC}\n"
    fi
}


authenticate_pihole_v6() {
    log "${BG_BLUE}  SYNC API  ${NC} - [→] Authenticating to Pi-hole v6 API…"

    if [[ -z "${PIHOLE_API_TOKEN:-}" ]]; then
        log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] PIHOLE_API_TOKEN is not set.${NC}"
        exit 1
    fi

    local CURL_INSECURE_OPTS=""
    local insecure="${PIHOLE_INSECURE:-true}"; insecure="${insecure,,}"
    if [[ "$insecure" =~ ^(1|true|yes)$ ]]; then
        CURL_INSECURE_OPTS="-k"
        log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}[-] Insecure HTTPS allowed (curl -k)${NC}"
    fi

    local url="${PIHOLE_API_URL%/}/auth"
    local payload raw status body rc=0

    if ! payload=$(jq -n --arg pw "$PIHOLE_API_TOKEN" '{"password": $pw}'); then
        log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] Failed to build JSON payload.${NC}"
        exit 1
    fi

    if (( debug_level >= 2 )); then
        echo "[DEBUG] AUTH cmd: curl $CURL_INSECURE_OPTS -s -w \"\n%{http_code}\" -X POST \"$url\" -H \"Content-Type: application/json\" -H \"User-Agent: $DNS_SYNC_UA\" -d '$payload'"
    fi

    if (( debug_level >= 2 )); then
        raw=$(
          curl $CURL_INSECURE_OPTS -s \
               --retry 3 --retry-delay 2 --retry-all-errors \
               -w "\n%{http_code}" \
               -X POST "$url" \
               -H "Content-Type: application/json" \
               -H "User-Agent: $DNS_SYNC_UA" \
               -d "$payload"
        ) || rc=$?
    else
        raw=$(
          curl $CURL_INSECURE_OPTS -s \
               --retry 3 --retry-delay 2 --retry-all-errors \
               -w "\n%{http_code}" \
               -X POST "$url" \
               -H "Content-Type: application/json" \
               -H "User-Agent: $DNS_SYNC_UA" \
               -d "$payload" 2>/dev/null
        ) || rc=$?
    fi

    status="${raw##*$'\n'}"
    body="${raw%$'\n'*}"

    if (( debug_level >= 2 )); then
        echo "[DEBUG] AUTH response body:"; echo "$body" | sed 's/^/    /'
        echo "[DEBUG] AUTH HTTP status: $status (rc=$rc)"
    fi

    if (( rc != 0 )); then
        log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] Network error (curl exit code ${rc}).${NC}"
        log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}Hint:${NC} Check PIHOLE_API_URL reachability and TLS."
        exit $EXIT_API
    fi

    case "$status" in
        200) ;;
        401|403)
            log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] Authentication failed (HTTP ${status}).${NC}"
            log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}Hint:${NC} PIHOLE_API_TOKEN is invalid or lacks permissions."
            exit $EXIT_API
            ;;
        404)
            log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] Endpoint not found (HTTP 404).${NC}"
            log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}Hint:${NC} PIHOLE_API_URL looks wrong for v6 (e.g. https://host/admin/api)."
            exit $EXIT_API
            ;;
        *)
            local api_msg api_hint
            api_msg=$(jq -r '.error.message // empty' <<<"$body" 2>/dev/null || true)
            api_hint=$(jq -r '.error.hint    // empty' <<<"$body" 2>/dev/null || true)
            log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] Auth request failed (HTTP ${status}).${NC}"
            [[ -n "$api_msg"  ]] && log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}Error:${NC} ${api_msg}"
            [[ -n "$api_hint" ]] && log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}Hint:${NC}  ${api_hint}"
            exit $EXIT_API
            ;;
    esac

    PIHOLE_SID=$(jq -r '.session.sid   // empty' <<<"$body")
    PIHOLE_CSRF=$(jq -r '.session.csrf // empty' <<<"$body")
    if [[ -z "$PIHOLE_SID" ]]; then
        log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] No session ID returned in success response.${NC}"
        exit $EXIT_API
    fi

    log "${BG_BLUE}  SYNC API  ${NC} - ${GREEN}✔ Authenticated successfully (SID=${PIHOLE_SID:0:6}…)${NC}"
}


# Fetch current hosts from Pi‑hole v6, trim whitespace correctly,
# and build an array of all IPs for each domain
get_current_local_dns_v6() {
    log "${BG_BLUE}  SYNC API  ${NC} - [→] Fetching current Pi-hole DNS hosts…"

    local CURL_INSECURE_OPTS=""
    local insecure="${PIHOLE_INSECURE:-true}"; insecure="${insecure,,}"
    if [[ "$insecure" =~ ^(1|true|yes)$ ]]; then
        CURL_INSECURE_OPTS="-k"
        log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}[-] Insecure HTTPS allowed (curl -k)${NC}"
    fi

    local url="${PIHOLE_API_URL%/}/config/dns/hosts?sid=${PIHOLE_SID}"
    local raw status body rc=0

    if (( debug_level >= 2 )); then
        echo "[DEBUG] GET cmd: curl $CURL_INSECURE_OPTS -s -w \"\n%{http_code}\" -H \"X-FTL-SID: $PIHOLE_SID\" -H \"User-Agent: $DNS_SYNC_UA\" \"$url\""
        raw=$(
          curl $CURL_INSECURE_OPTS -s \
               --retry 3 --retry-delay 2 --retry-all-errors \
               -w "\n%{http_code}" \
               -H "X-FTL-SID: $PIHOLE_SID" \
               -H "User-Agent: $DNS_SYNC_UA" \
               "$url"
        ) || rc=$?
    else
        raw=$(
          curl $CURL_INSECURE_OPTS -s \
               --retry 3 --retry-delay 2 --retry-all-errors \
               -w "\n%{http_code}" \
               -H "X-FTL-SID: $PIHOLE_SID" \
               -H "User-Agent: $DNS_SYNC_UA" \
               "$url" 2>/dev/null
        ) || rc=$?
    fi

    status="${raw##*$'\n'}"
    body="${raw%$'\n'*}"

    if (( debug_level >= 2 )); then
        echo "[DEBUG] GET response body:"; echo "$body" | sed 's/^/    /'
        echo "[DEBUG] GET HTTP status: $status (rc=$rc)"
    fi

    if (( rc != 0 )); then
        log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] Network error (curl exit code ${rc}).${NC}"
        log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}Hint:${NC} Check PIHOLE_API_URL and network connectivity."
        exit 1
    fi

    if [[ "$status" -ne 200 ]]; then
        log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] GET config/dns/hosts failed (HTTP ${status}).${NC}"
        exit 1
    fi

    current_entries=()
    mapfile -t raw_hosts < <(jq -r '.config.dns.hosts[]?' <<<"$body")
    for line in "${raw_hosts[@]}"; do
        entry=$(echo "$line" | xargs)
        ip=${entry%% *}
        domain=${entry#* }
        current_entries["$domain"]+="$ip "
    done
    for d in "${!current_entries[@]}"; do
        current_entries["$d"]=$(echo "${current_entries[$d]}" | xargs)
    done

    log "${BG_BLUE}  SYNC API  ${NC} - ${GREEN}✔ Loaded ${#current_entries[@]} domains from Pi-hole (HTTP $status).${NC}"
}



# Build diff sets, but skip any domain where the sole existing IP exactly matches
# the desired one.  Then hand off to apply_dns_changes_v6.
sync_dns_records_v6() {
    log "${BG_BLUE}  SYNC API  ${NC} - [→] Computing DNS changes for Pi-hole v6…"

    # Fetch the current Pi‑hole hosts into current_entries[]
    get_current_local_dns_v6

    # Reset diff arrays
    declare -gA added_entries=()
    declare -gA removed_entries=()

    # Apply exceptions so we know what to skip
    apply_exceptions
    for d in "${!exception_entries[@]}"; do
        unset all_processed_entries["$d"]
    done

    # 1) For each desired domain, diff its IP lists
    for domain in "${!all_processed_entries[@]}"; do
        # desired IP array
        read -r -a want_ips <<<"${all_processed_entries[$domain]}"
        # current IP array (or empty)
        read -r -a have_ips <<<"${current_entries[$domain]:-}"

        # any extras in Pi‑hole? schedule removal
        for ip in "${have_ips[@]}"; do
            if ! printf '%s\n' "${want_ips[@]}" | grep -Fxq "$ip"; then
                removed_entries["$domain"]+="$ip "
            fi
        done

        # any missing in Pi‑hole? schedule add
        for ip in "${want_ips[@]}"; do
            if ! printf '%s\n' "${have_ips[@]}" | grep -Fxq "$ip"; then
                added_entries["$domain"]+="$ip "
            fi
        done
    done

    # 2) Any domains that exist in Pi‑hole but no longer in desired? remove all their IPs
    for domain in "${!current_entries[@]}"; do
        if [[ -z "${all_processed_entries[$domain]:-}" && -z "${exception_entries[$domain]:-}" ]]; then
            removed_entries["$domain"]="${current_entries[$domain]}"
        fi
    done

    log "    INFO     - [→] Entries to add:    ${#added_entries[@]}"
    log "    INFO     - [→] Entries to remove: ${#removed_entries[@]}"

    # nothing to do?
    if (( ${#added_entries[@]} + ${#removed_entries[@]} == 0 )); then
        log "${BG_BLUE}  SYNC API  ${NC} - ${BLUE}[-] No changes (after exceptions). Skipping API calls.${NC}"
        return
    fi

    apply_dns_changes_v6 added_entries removed_entries
}


# Apply deletes, updates, adds.  Log HTTP status on every call,
# treat 200/204/201 as success, everything else as failure.
apply_dns_changes_v6() {
    declare -n adds=$1 deletes=$2
    local domain ip elem url raw status body rc=0

    local CURL_INSECURE_OPTS=""
    local insecure="${PIHOLE_INSECURE:-true}"; insecure="${insecure,,}"
    if [[ "$insecure" =~ ^(1|true|yes)$ ]]; then
        CURL_INSECURE_OPTS="-k"
        log "${BG_BLUE}  SYNC API  ${NC} - ${YELLOW}[-] Insecure HTTPS allowed for change calls (curl -k)${NC}"
    fi

    if (( dry_run )); then
        log "${BG_MAGENTA}  DRY-RUN   ${NC} - [→] Would sync DNS changes via Pi-hole API but skipping in dry-run mode"
        for domain in "${!deletes[@]}"; do
            for ip in ${deletes[$domain]}; do
                log "${BG_MAGENTA}  DRY-RUN   ${NC} - [Y] Would DELETE: $ip → $domain"
            done
        done
        for domain in "${!adds[@]}"; do
            for ip in ${adds[$domain]}; do
                log "${BG_MAGENTA}  DRY-RUN   ${NC} - [Y] Would ADD:    $ip → $domain"
            done
        done
        return
    fi

    # --- DELETIONS ---
    for domain in "${!deletes[@]}"; do
      for ip in ${deletes[$domain]}; do
        elem=$(urlencode "$ip $domain")
        url="${PIHOLE_API_URL%/}/config/dns%2Fhosts/${elem}?sid=${PIHOLE_SID}"

        if (( debug_level >= 2 )); then
          echo "[DEBUG] DELETE cmd: curl $CURL_INSECURE_OPTS -s -w \"%{http_code}\" -X DELETE \"$url\" -H \"accept: application/json\" -H \"sid: $PIHOLE_SID\""
          raw=$(
            curl $CURL_INSECURE_OPTS -s -w "\n%{http_code}" \
                 -X DELETE "$url" \
                 -H "accept: application/json" \
                 -H "sid: $PIHOLE_SID"
          ) || rc=$?
        else
          raw=$(
            curl $CURL_INSECURE_OPTS -s -w "\n%{http_code}" \
                 -X DELETE "$url" \
                 -H "accept: application/json" \
                 -H "sid: $PIHOLE_SID" 2>/dev/null
          ) || rc=$?
        fi

        status="${raw##*$'\n'}"; body="${raw%$'\n'*}"
        if (( debug_level >= 2 )); then
          echo "[DEBUG] DELETE response body:"; echo "$body" | sed 's/^/    /'
          echo "[DEBUG] DELETE HTTP status: $status (rc=$rc)"
        fi

        if (( rc == 0 )) && (( status >= 200 && status < 300 )); then
          log "${BG_BLUE}  SYNC API  ${NC} - ${GREEN}[✔] Deleted $ip → $domain (HTTP $status)${NC}"
        else
          log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] HTTP $status on DELETE $ip → $domain${NC}"
        fi
      done
    done

    # --- ADDITIONS ---
    for domain in "${!adds[@]}"; do
      for ip in ${adds[$domain]}; do
        elem=$(urlencode "$ip $domain")
        url="${PIHOLE_API_URL%/}/config/dns%2Fhosts/${elem}?sid=${PIHOLE_SID}"

        if (( debug_level >= 2 )); then
          echo "[DEBUG] PUT cmd: curl $CURL_INSECURE_OPTS -s -w \"%{http_code}\" -X PUT \"$url\" -H \"accept: application/json\" -H \"sid: $PIHOLE_SID\""
          raw=$(
            curl $CURL_INSECURE_OPTS -s -w "\n%{http_code}" \
                 -X PUT "$url" \
                 -H "accept: application/json" \
                 -H "sid: $PIHOLE_SID"
          ) || rc=$?
        else
          raw=$(
            curl $CURL_INSECURE_OPTS -s -w "\n%{http_code}" \
                 -X PUT "$url" \
                 -H "accept: application/json" \
                 -H "sid: $PIHOLE_SID" 2>/dev/null
          ) || rc=$?
        fi

        status="${raw##*$'\n'}"; body="${raw%$'\n'*}"
        if (( debug_level >= 2 )); then
          echo "[DEBUG] PUT response body:"; echo "$body" | sed 's/^/    /'
          echo "[DEBUG] PUT HTTP status: $status (rc=$rc)"
        fi

        if (( rc == 0 )) && (( status >= 200 && status < 300 )); then
          log "${BG_BLUE}  SYNC API  ${NC} - ${GREEN}[✔] Added $ip → $domain (HTTP $status)${NC}"
        else
          log "${BG_BLUE}  SYNC API  ${NC} - ${RED}[✖] HTTP $status on PUT $ip → $domain${NC}"
        fi
      done
    done
}



# Function to revoke session, called upon completion or crash via TRAP
logout_pihole_v6() {
    log "${BG_GREEN}  SHUTDOWN  ${NC} - [→] Logging out of Pi-hole API session…"

    # Allow insecure HTTPS if PIHOLE_INSECURE is truthy
    local CURL_INSECURE_OPTS=""
    local insecure="${PIHOLE_INSECURE:-true}"; insecure="${insecure,,}"
    if [[ "$insecure" =~ ^(1|true|yes)$ ]]; then
        CURL_INSECURE_OPTS="-k"
        log "${BG_GREEN}  SHUTDOWN  ${NC} - ${YELLOW}[-] Insecure HTTPS allowed for logout (curl -k)${NC}"
    fi

    curl $CURL_INSECURE_OPTS -s --fail --retry 3 --retry-delay 2 --retry-all-errors \
         -X DELETE "${PIHOLE_API_URL%/}/auth?sid=${PIHOLE_SID}" \
         -H "X-FTL-SID: $PIHOLE_SID" \
         -H "X-FTL-CSRF: $PIHOLE_CSRF" >/dev/null \
      && log "${BG_GREEN}  SHUTDOWN  ${NC} - ${GREEN}[✔] Logged out successfully.${NC}" \
      || log "${BG_RED}  SHUTDOWN  ${NC} - ${YELLOW}[!] Logout may have failed.${NC}"
}


# Ensure we are root (wrapper for consistency)
require_root() {
    check_root
}

# Load config either from --config-file or defaults (mode-aware inside load_config)
load_config_any() {
    if [[ -n "${custom_config_file:-}" ]]; then
        load_config "$custom_config_file"
    else
        load_config
    fi
}

# Collect OS facts needed by some modes
require_system_facts() {
    detect_os_architecture
    get_os_version
}


# Function to print the current mode or CLI flag being run
print_current_mode() {
    case "${RUN_MODE:-run}" in
        install)
            log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}install mode${NC} (${BOLD}--install${NC})"
            ;;
        update_tool)
            log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}update tool mode${NC} (${BOLD}--update-tool${NC})"
            ;;
        update_lists)
            log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}update lists mode${NC} (${BOLD}--update-lists${NC})"
            ;;
        list)
            log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}list mode${NC} (${BOLD}--list${NC})"
            ;;
        run)
            if [[ -n "${debug_function:-}" ]]; then
                log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}test function mode${NC} (${BOLD}--test-function ${debug_function}${NC})"
            elif [[ -n "${custom_config_file:-}" && -n "${cli_location_config:-}" ]]; then
                log "${BG_MAGENTA}    MODE    ${NC} - Running with custom config and location (${BOLD}--config-file $custom_config_file${NC}, ${BOLD}--location $cli_location_config${NC})"
            elif [[ -n "${custom_config_file:-}" ]]; then
                log "${BG_MAGENTA}    MODE    ${NC} - Running with custom config file (${BOLD}--config-file $custom_config_file${NC})"
            elif [[ -n "${cli_location_config:-}" ]]; then
                log "${BG_MAGENTA}    MODE    ${NC} - Running with custom location (${BOLD}--location $cli_location_config${NC})"
            else
                log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}default mode${NC}"
            fi
            ;;
    esac
}



# Function to check if the script is running interactively or not
check_interactive_mode() {
    if [[ -t 0 && -t 1 ]]; then
        # Both stdin and stdout are connected to a terminal
        log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}interactive mode${NC} (started by user)\n"
    else
        # Either stdin or stdout is not connected to a terminal
        log "${BG_MAGENTA}    MODE    ${NC} - Running in ${BLUE}non-interactive mode${NC} (e.g., via cron)\n"
    fi
}


run_validate() {
    # No root required for most checks, but we do need deps & config
    load_config_any
    check_all_configurations

    # Deps (will install on Debian/Ubuntu; otherwise warn/error)
    check_dependencies

    log "${BG_BLUE}  VALIDATE  ${NC} - [→] Verifying Git access to repositories…"

    # Helper to try ls-remote with either HTTPS+token or SSH
    _validate_repo_access() {
        local url="$1" token_name="$2" token="$3" label="$4"
        local url_auth url_safe

        if [[ "$url" =~ ^https?:// ]]; then
            if [[ -n "$token_name" && -n "$token" ]]; then
                url_auth="${url/https:\/\//https://${token_name}:${token}@}"
                url_safe="${url/https:\/\//https://${token_name}:*****@}"
            else
                url_auth="$url"
                url_safe="$url"
            fi
        else
            # SSH or other scheme
            url_auth="$url"
            url_safe="$url"
        fi

        # Disable interactive prompts
        GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$url_auth" &>/dev/null
        local rc=$?
        if (( rc != 0 )); then
            log "${BG_BLUE}  VALIDATE  ${NC} - ${RED}[✖] Cannot access ${label} repo: ${MAGENTA}$url_safe${NC}"
            exit $EXIT_GIT
        fi
        log "${BG_BLUE}  VALIDATE  ${NC} - ${GREEN}[✔] Access OK for ${label} repo: ${MAGENTA}$url_safe${NC}"
    }

    # Tool repo is optional in some deployments, but we validate if set
    if [[ -n "${TOOL_REPO_URL:-}" ]]; then
        _validate_repo_access "$TOOL_REPO_URL" "${TOOL_TOKEN_NAME:-}" "${TOOL_ACCESS_TOKEN:-}" "TOOL"
    fi

    # DNS repo is required
    _validate_repo_access "$DNS_REPO_URL" "${DNS_TOKEN_NAME:-}" "${DNS_ACCESS_TOKEN:-}" "DNS"

    # Pi-hole v6 API auth probe (non-destructive)
    if [[ "${PIHOLE_VERSION:-}" == "6" ]]; then
        log "${BG_BLUE}  VALIDATE  ${NC} - [→] Checking Pi-hole v6 API authentication…"
        authenticate_pihole_v6 || exit $EXIT_API
        logout_pihole_v6 || true
        log "${BG_BLUE}  VALIDATE  ${NC} - ${GREEN}[✔] Pi-hole API auth OK.${NC}"
    fi

    log "${BG_BLUE}  VALIDATE  ${NC} - ${GREEN}[✔] Validation completed successfully.${NC}"
    exit $EXIT_OK
}


main() {
    # Single source of truth for mode: install|update_tool|update_lists|list|run
    RUN_MODE="run"

    # Common flags/vars
    custom_config_file=""
    cli_location_config=""
    list_location=""
    debug_function=""
    dry_run=0
    debug_enabled=${debug_enabled:-0}
    debug_level=${debug_level:-0}

    # Exclusivity guard and “mixing” flags
    local exclusive_option_used=0
    local config_file_set=0
    local location_set=0
    local show_version=0
    local show_help=0
    local validate_mode=0


    # Banner
    log "\n"
    log "${BOLD}${MAGENTA}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log "${BOLD}${GREEN}★ ${ORANGE}DNS-SYNC ${PINK}⚡ ${BOLD}${YELLOW}Starting Run...${NC}"
    log "${BOLD}${MAGENTA}━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━${NC}"
    log "${BLUE}📆   ${BOLD}${GREEN}Date: ${NC}${YELLOW}$(date '+%A, %B %d, %Y')${NC}"
    log "${BLUE}🕒   ${BOLD}${GREEN}Time: ${NC}${YELLOW}$(date '+%H:%M:%S %Z')${NC}"
    log "${BLUE}💾   ${BOLD}${GREEN}Version: ${NC}${YELLOW}$TOOL_VERSION${NC}"
    log "${BLUE}#️⃣    ${BOLD}${GREEN}Release: ${NC}${YELLOW}$TOOL_VERSION_DATE${NC}"
    log "${BLUE}📶   ${BOLD}${GREEN}Host IP: ${NC}${YELLOW}$(hostname -I)${NC}\n"

    # ---- Parse args (set RUN_MODE and flags) ----

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -h|--help)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--help' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; show_help=1; shift
                ;;
            -i|--install)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--install' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; RUN_MODE="install"; shift
                ;;
            --validate)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--validate' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; validate_mode=1; RUN_MODE="validate"; shift
                ;;
            -up|--update-tool)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--update-tool' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; RUN_MODE="update_tool"; shift
                ;;
            -ul|--update-lists)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--update-lists' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; RUN_MODE="update_lists"; shift
                ;;
            -c|--config-file)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--config-file' cannot be used with exclusive options.${NC}" && exit $EXIT_USAGE
                custom_config_file="${2:-}"; config_file_set=1; shift 2
                ;;
            -l|--location)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--location' cannot be used with exclusive options.${NC}" && exit $EXIT_USAGE
                cli_location_config="${2:-}"; location_set=1; shift 2
                ;;
            -v|--version)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--version' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; show_version=1; shift
                ;;
            -ls|--list)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--list' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; RUN_MODE="list"
                if (( $# >= 2 )) && [[ $2 != -* ]]; then
                    list_location="$2"; shift 2
                else
                    shift
                fi
                ;;
            -tf|--test-function)
                [[ $exclusive_option_used -eq 1 ]] && echo -e "${RED}Error: '--test-function' cannot be used with other options.${NC}" && exit $EXIT_USAGE
                exclusive_option_used=1; debug_function="${2:-}"; shift 2
                ;;
            --dry-run)
                dry_run=1; shift
                ;;
            --debug)
                debug_enabled=1; debug_level=1; shift
                ;;
            --debug-level=*)
                debug_enabled=1; debug_level="${1#*=}"; shift
                ;;
            --)
                shift; break
                ;;
            *)
                echo -e "${RED}Error: Unexpected option: $1${NC}"; exit $EXIT_USAGE
                ;;
        esac
    done

    if [[ $exclusive_option_used -eq 1 && ( $config_file_set -eq 1 || $location_set -eq 1 ) ]]; then
        echo -e "${RED}Error: '--help', '--install', '--validate', '--update-tool', '--update-lists', and '--list' cannot be combined with '--config-file' or '--location'.${NC}"
        exit $EXIT_USAGE
    fi

    [[ $show_help -eq 1 ]] && print_help && exit $EXIT_OK
    [[ $show_version -eq 1 ]] && echo -e "${BOLD}${GREEN}$TOOL_NAME${NC} ${BOLD}Version:${NC} ${YELLOW}$TOOL_VERSION${NC} ${BLUE}($TOOL_VERSION_DATE)${NC}\n" && exit $EXIT_OK

    setup_debug_environment
    print_current_mode
    [[ $dry_run -eq 1 ]] && log "${BG_MAGENTA}    MODE    ${NC} - Running in ${YELLOW}dry-run mode${NC}. No changes will be made to Pi-hole."
    check_interactive_mode


    case "$RUN_MODE" in
        validate)
            run_validate
            ;;
        install)
            require_root
            require_system_facts
            load_config_any
            check_all_configurations
            install_script
            ;;
        update_tool)
            require_root
            require_system_facts
            load_config_any
            check_all_configurations
            update_tool_function
            ;;
        update_lists)
            require_root
            load_config_any
            check_all_configurations
            update_git_repo "$DNS_REPO_URL" "$DNS_REPO_DIR" "$DNS_TOKEN_NAME" "$DNS_ACCESS_TOKEN" "DNS"
            log "\n${BG_BLUE}  COMPLETE  ${NC} - DNS lists update process complete at ${MAGENTA}$(date)${NC}\n"
            ;;
        list)
            load_config_any
            check_all_configurations
            list_configs "$list_location"
            ;;
        run|*)
            require_root
            require_system_facts
            check_dependencies
            load_config_any
            standard_run
            ;;
    esac
}

main "$@"
