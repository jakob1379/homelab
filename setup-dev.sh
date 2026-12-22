#!/usr/bin/env bash
set -euo pipefail

# Setup script for homelab development environment
# Copies .env.example when needed, generates dev-safe app keys, and reports missing required values

# Color codes for output
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

log_info() {
    echo -e "${GREEN}[INFO]${NC} $*"
}

log_warn() {
    echo -e "${YELLOW}[WARN]${NC} $*"
}

log_error() {
    echo -e "${RED}[ERROR]${NC} $*"
}

collect_required_env_refs() {
    local file="$1"
    local in_env_block=0
    local env_indent=0
    local current_path=""
    local current_required=1
    local line trimmed_line indent

    while IFS= read -r line || [[ -n "$line" ]]; do
        trimmed_line=${line#"${line%%[![:space:]]*}"}
        indent=$(( ${#line} - ${#trimmed_line} ))

        if (( in_env_block )) && [[ -n "$trimmed_line" ]] && (( indent <= env_indent )); then
            if [[ -n "$current_path" && $current_required -eq 1 ]]; then
                printf '%s\n' "$current_path"
            fi
            in_env_block=0
            current_path=""
            current_required=1
        fi

        if [[ $trimmed_line =~ ^env_file:[[:space:]]*\[(.*)\][[:space:]]*$ ]]; then
            while IFS= read -r inline_ref; do
                [[ -n "$inline_ref" ]] && printf '%s\n' "$inline_ref"
            done < <(grep -oE '\.?/\.env-[A-Za-z0-9_-]+' <<< "$trimmed_line" || true)
            continue
        fi

        if [[ $trimmed_line =~ ^env_file:[[:space:]]*$ ]]; then
            in_env_block=1
            env_indent=$indent
            current_path=""
            current_required=1
            continue
        fi

        if (( in_env_block )); then
            if [[ $trimmed_line =~ ^-[[:space:]]+path:[[:space:]]*(\.?/\.env-[A-Za-z0-9_-]+)[[:space:]]*$ ]]; then
                if [[ -n "$current_path" && $current_required -eq 1 ]]; then
                    printf '%s\n' "$current_path"
                fi
                current_path="${BASH_REMATCH[1]}"
                current_required=1
                continue
            fi

            if [[ $trimmed_line =~ ^required:[[:space:]]*false[[:space:]]*$ ]]; then
                current_required=0
            fi
        fi
    done < "$file"

    if (( in_env_block )) && [[ -n "$current_path" && $current_required -eq 1 ]]; then
        printf '%s\n' "$current_path"
    fi
}

has_config_value() {
    local var_name="$1"

    if [[ -n "${!var_name-}" ]]; then
        return 0
    fi

    [[ -f ".env" ]] && grep -Eq "^[[:space:]]*(export[[:space:]]+)?${var_name}[[:space:]]*[=:][[:space:]]*([^[:space:]\"']|\"[^\"]|'[^']|[\"']$)" ".env"
}

generate_base64_key() {
    if command -v openssl >/dev/null 2>&1; then
        openssl rand -base64 32 | tr -d '\n'
        return 0
    fi

    head -c 32 /dev/urandom | base64 | tr -d '\n'
}

set_env_value() {
    local var_name="$1"
    local var_value="$2"
    local env_file="$3"
    local tmp_file

    tmp_file=$(mktemp)

    if [[ -f "$env_file" ]]; then
        grep -Ev "^${var_name}=" "$env_file" > "$tmp_file" || true
    fi

    printf '%s=%s\n' "$var_name" "$var_value" >> "$tmp_file"
    mv "$tmp_file" "$env_file"
}

ensure_generated_dev_key() {
    local var_name="$1"

    if has_config_value "$var_name"; then
        return 0
    fi

    if [[ ! -f ".env" ]]; then
        log_warn ".env is missing, so $var_name was not generated"
        return 1
    fi

    set_env_value "$var_name" "$(generate_base64_key)" ".env"
    log_info "Generated development key: $var_name"
}

ensure_speedtest_app_key() {
    local existing_value

    if [[ -f ".env" ]] && grep -Eq "^SPEEDTEST_APP_KEY=.+" ".env"; then
        existing_value=$(grep -E "^SPEEDTEST_APP_KEY=" ".env" | tail -n 1)
        existing_value=${existing_value#SPEEDTEST_APP_KEY=}

        if [[ "$existing_value" == base64:* ]]; then
            set_env_value SPEEDTEST_APP_KEY "${existing_value#base64:}" ".env"
            log_info "Normalized development key format: SPEEDTEST_APP_KEY"
        fi

        return 0
    fi

    if [[ -n "${SPEEDTEST_APP_KEY-}" ]]; then
        return 0
    fi

    if [[ ! -f ".env" ]]; then
        log_warn ".env is missing, so SPEEDTEST_APP_KEY was not generated"
        return 1
    fi

    set_env_value SPEEDTEST_APP_KEY "$(generate_base64_key)" ".env"
    log_info "Generated development key: SPEEDTEST_APP_KEY"
}

ensure_ci_placeholder() {
    local var_name="$1"
    local var_value="$2"
    local ci_value="${CI-}"

    case "${ci_value,,}" in
        1|true|yes|on) ;;
        *) return 0 ;;
    esac

    if has_config_value "$var_name"; then
        return 0
    fi

    if [[ ! -f ".env" ]]; then
        log_warn ".env is missing, so $var_name was not set for CI validation"
        return 1
    fi

    set_env_value "$var_name" "$var_value" ".env"
    log_info "Set CI placeholder: $var_name"
}

ensure_dev_placeholder() {
    local var_name="$1"
    local var_value="$2"

    if has_config_value "$var_name"; then
        return 0
    fi

    if [[ ! -f ".env" ]]; then
        log_warn ".env is missing, so $var_name was not set for local validation"
        return 1
    fi

    set_env_value "$var_name" "$var_value" ".env"
    log_info "Set development placeholder: $var_name"
}

ensure_local_tls_artifacts() {
    local cert_dir="config/traefik/certs"
    local dyn_file="config/traefik/dyn/local-certs.generated.yml"
    local cert_file="$cert_dir/localhost.me.pem"
    local key_file="$cert_dir/localhost.me-key.pem"
    local ci_value="${CI-}"

    mkdir -p "$cert_dir" "config/traefik/dyn"

    if [[ ! -s "$cert_file" || ! -s "$key_file" ]]; then
        if command -v mkcert >/dev/null 2>&1; then
            log_info "Generating local TLS certificate with mkcert for localhost.me"
            mkcert -cert-file "$cert_file" -key-file "$key_file" localhost.me "*.localhost.me"
        elif [[ "${ci_value,,}" =~ ^(1|true|yes|on)$ ]] && command -v openssl >/dev/null 2>&1; then
            log_warn "mkcert is unavailable in CI; generating a temporary self-signed certificate for compose validation"
            openssl req -x509 -newkey rsa:2048 -nodes -days 30 \
                -keyout "$key_file" \
                -out "$cert_file" \
                -subj "/CN=localhost.me" \
                -addext "subjectAltName=DNS:localhost.me,DNS:*.localhost.me"
        else
            log_error "Local HTTPS requires mkcert. Install it, run 'mkcert -install', then rerun setup-dev.sh"
            return 1
        fi
    fi

    chmod 600 "$key_file"

    cat > "$dyn_file" <<EOF
---
tls:
  certificates:
    - certFile: /etc/traefik/certs/localhost.me.pem
      keyFile: /etc/traefik/certs/localhost.me-key.pem
EOF

    log_info "Local Traefik TLS certificate configured: $cert_file"
}

show_generation_hints() {
    log_info "Generator hints:"
    if command -v mkpasswd >/dev/null 2>&1; then
        log_info "  mkpasswd -l 32 -s 1      # passwords"
    fi
    log_info "  openssl rand -base64 32   # app keys and secrets"
}

show_usage() {
    cat <<EOF
Usage: $0 [OPTIONS]

Prepare the homelab development environment.

Options:
    --help, -h    Show this help message

This script:
- Optionally copies .env.example to .env if missing
- Creates mkcert-backed local TLS files for https://*.localhost.me
- Generates random app keys in .env when safe for local development
- Sets local dummy OpenVPN and DumbAssets values when missing so compose config can render
- Verifies required env_file references from included compose files
- Reports required secrets that must be set manually
- Leaves optional service env overrides optional

Run this script before starting the homelab and pods stacks with docker compose.
EOF
}

# Parse arguments
while [[ $# -gt 0 ]]; do
    case $1 in
        --help|-h)
            show_usage
            exit 0
            ;;
        *)
            log_error "Unknown argument: $1"
            show_usage
            exit 1
            ;;
    esac
done

log_info "Setting up the homelab development environment..."
log_info "setup-dev.sh generates local TLS files and app keys, sets local OpenVPN and DumbAssets placeholders, and leaves optional service env overrides optional"

# Verify that all env_file references used by the root compose include set exist.
missing_env_files=()
while IFS= read -r included_file; do
    while IFS= read -r env_ref; do
        env_name=${env_ref#./}
        env_path="$(dirname "$included_file")/$env_name"
        if [[ ! -f "$env_path" ]]; then
            missing_env_files+=("$env_path")
        fi
    done < <(collect_required_env_refs "$included_file")
done < <(sed -n 's/^  - \(services\/[^ ]*\.yml\).*/\1/p' docker-compose.yml)

if (( ${#missing_env_files[@]} > 0 )); then
    log_warn "Some env_file references from docker-compose.yml are still missing:"
    printf ' - %s\n' "${missing_env_files[@]}"
fi

# Optional: Create .env from .env.example if missing
if [[ ! -f ".env" && -f ".env.example" ]]; then
    log_warn "Copying .env.example to .env"
    cp .env.example .env
elif [[ ! -f ".env" ]]; then
    log_info "No .env file found. You can create one for custom environment variables."
fi

ci_placeholder_failures=0
ensure_ci_placeholder PAPERLESS_ADMIN_PASSWORD ci-paperless-admin-password || ci_placeholder_failures=1

if (( ci_placeholder_failures > 0 )); then
    log_error "Failed to set one or more CI placeholders"
    exit 1
fi

dev_placeholder_failures=0
ensure_local_tls_artifacts || dev_placeholder_failures=1
ensure_dev_placeholder OPENVPN_USER local-openvpn-user || dev_placeholder_failures=1
ensure_dev_placeholder OPENVPN_PASSWORD local-openvpn-password || dev_placeholder_failures=1
ensure_dev_placeholder DUMBASSETS_PIN 1234 || dev_placeholder_failures=1

if (( dev_placeholder_failures > 0 )); then
    log_error "Failed to set one or more development placeholders"
    exit 1
fi

if has_config_value LISTMONK_db__password; then
    log_error "LISTMONK_db__password was renamed to LISTMONK_DB_PASSWORD"
    log_error "Set LISTMONK_DB_PASSWORD to the password your Listmonk database already uses, remove LISTMONK_db__password, then rerun setup-dev.sh"
    exit 1
fi

generated_key_failures=0
for generated_key in PAPERLESS_DBPASS IMMICH_DB_PASSWORD LISTMONK_DB_PASSWORD PAPERLESS_SECRET_KEY NEXTAUTH_SECRET MEILI_MASTER_KEY DUMBASSETS_SESSION_SECRET HERMES_DASHBOARD_BASIC_AUTH_PASSWORD HERMES_DASHBOARD_BASIC_AUTH_SECRET; do
    if ! ensure_generated_dev_key "$generated_key"; then
        generated_key_failures=1
    fi
done
if ! ensure_speedtest_app_key; then
    generated_key_failures=1
fi

required_vars=(
    IMMICH_DB_PASSWORD
    LISTMONK_DB_PASSWORD
    PAPERLESS_DBPASS
    PAPERLESS_ADMIN_PASSWORD
    PAPERLESS_SECRET_KEY
    NEXTAUTH_SECRET
    MEILI_MASTER_KEY
    RUSTFS_ACCESS_KEY
    RUSTFS_SECRET_KEY
    OPENVPN_USER
    OPENVPN_PASSWORD
    SPEEDTEST_APP_KEY
    DUMBASSETS_PIN
    DUMBASSETS_SESSION_SECRET
    HERMES_DASHBOARD_BASIC_AUTH_PASSWORD
    HERMES_DASHBOARD_BASIC_AUTH_SECRET
)

missing_required_vars=()
for required_var in "${required_vars[@]}"; do
    if ! has_config_value "$required_var"; then
        missing_required_vars+=("$required_var")
    fi
done

if (( ${#missing_required_vars[@]} > 0 )); then
    log_warn "Missing required variables for docker compose --profile dev:"
    printf ' - %s\n' "${missing_required_vars[@]}"
    log_warn "Set them in .env, direnv, or Dockhand before starting the stack"
    show_generation_hints
elif (( generated_key_failures > 0 )); then
    log_warn "Some development keys were not generated automatically"
    show_generation_hints
fi

log_info "Setup complete!"
log_info ""
log_info "Next steps:"
log_info "1. Start the main homelab stack (infra + apps):"
log_info "   docker compose --profile dev up --wait"
log_info "2. Start the separate Dockhand bootstrap stack:"
log_info "   docker compose -f docker-compose.pods.yml up -d"
log_info "3. Start only infrastructure:"
log_info "   docker compose --profile infra up -d"
log_info "4. Start only applications (requires infra running):"
log_info "   docker compose --profile apps up -d"
log_info "5. Start Home Assistant:"
log_info "   docker compose --profile service up -d ha"
log_info "6. Start the production ACME stack after setting DOMAIN, ACME_EMAIL, and CF_DNS_API_TOKEN:"
log_info "   docker compose --profile prod up -d"
log_info "7. Set required secrets in .env, direnv, or Dockhand before docker compose up"
log_info ""
log_info "View main stack status: docker compose ps"
log_info "View pods stack status: docker compose -f docker-compose.pods.yml ps"
log_info "Stop main stack: docker compose down"
log_info "Stop pods stack: docker compose -f docker-compose.pods.yml down"
