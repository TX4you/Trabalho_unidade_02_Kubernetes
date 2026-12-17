#!/usr/bin/env bash
# Diagnostico nao destrutivo do ambiente HOMOLOG (nao instala, nao altera configuracoes, nao cria cluster).

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

REQUIRED_FAILURES=0
WARNINGS=0

record_fail() {
    log_error "$*"
    REQUIRED_FAILURES=$((REQUIRED_FAILURES + 1))
}

record_warn() {
    log_warn "$*"
    WARNINGS=$((WARNINGS + 1))
}

check_system_resources() {
    log_info "=== 1. Sistema Operacional e Recursos ==="
    local os_name="desconhecido"
    if [ -f /etc/os-release ]; then
        os_name="$(awk -F= '/^PRETTY_NAME=/ { gsub(/"/, "", $2); print $2; exit }' /etc/os-release || true)"
    fi
    log_info "SO: $(uname -s) (${os_name}) | Kernel: $(uname -r)"
    log_info "Arquitetura CPU: $(uname -m)"

    if has_cmd nproc; then
        log_info "CPUs disponiveis: $(nproc)"
    else
        record_warn "Comando 'nproc' indisponivel; nao foi possivel contar CPUs."
    fi

    if has_cmd free; then
        log_info "Memoria RAM:"
        free -h | sed 's/^/       /'
    elif [ -f /proc/meminfo ]; then
        log_info "Memoria RAM (MemTotal/MemAvailable):"
        grep -E '^(MemTotal|MemAvailable):' /proc/meminfo | sed 's/^/       /'
    else
        record_warn "Nao foi possivel inspecionar memoria RAM."
    fi

    if has_cmd df; then
        log_info "Espaco em disco (${PROJECT_ROOT}):"
        df -h "${PROJECT_ROOT}" | sed 's/^/       /'
    else
        record_warn "Comando 'df' indisponivel."
    fi
}

check_required_tools() {
    log_info "=== 2. Dependencias Obrigatorias ==="

    # Docker Engine e daemon
    if has_cmd docker; then
        local docker_ver
        docker_ver="$(docker --version 2>&1 || true)"
        log_ok "Docker CLI: ${docker_ver}"
        if docker info >/dev/null 2>&1; then
            local docker_server_ver
            docker_server_ver="$(docker info --format '{{.ServerVersion}}' 2>/dev/null || echo 'desconhecida')"
            log_ok "Docker Daemon acessivel (ServerVersion: ${docker_server_ver})"
        else
            record_fail "Docker Daemon inacessivel (verifique servico docker e permissoes do usuario)."
        fi
    else
        record_fail "Docker nao encontrado."
    fi

    # K3D e compatibilidade com k3d.io/v1alpha5
    if has_cmd k3d; then
        local k3d_raw k3d_ver
        k3d_raw="$(k3d version 2>&1 | head -n 2 | tr '\n' ' ' || true)"
        k3d_ver="$(extract_semver "${k3d_raw}")"
        log_ok "K3D: ${k3d_raw}"
        if version_ge "${k3d_ver}" "5.5.0"; then
            log_ok "K3D v${k3d_ver} compativel com k3d.io/v1alpha5 (k8s/k3d-config.yaml)."
        else
            record_warn "K3D versao '${k3d_ver:-desconhecida}' pode nao suportar k3d.io/v1alpha5 (exige >= 5.5.0). Em HOMOLOG, confirmar ou usar comando CLI equivalente."
        fi
    else
        record_fail "K3D nao encontrado."
    fi

    # Kubectl
    if has_cmd kubectl; then
        local kubectl_ver
        kubectl_ver="$(kubectl version --client --short 2>/dev/null || kubectl version --client 2>/dev/null | head -n 1 || true)"
        log_ok "kubectl: ${kubectl_ver}"
    else
        record_fail "kubectl nao encontrado."
    fi

    # Helm
    if has_cmd helm; then
        local helm_ver helm_semver
        helm_ver="$(helm version --short 2>/dev/null || helm version 2>/dev/null | head -n 1 || true)"
        helm_semver="$(extract_semver "${helm_ver}")"
        log_ok "Helm: ${helm_ver}"
        if ! version_ge "${helm_semver}" "3.0.0"; then
            record_fail "Helm >= 3.0.0 e obrigatorio (encontrado: ${helm_ver})."
        fi
    else
        record_fail "Helm nao encontrado."
    fi
}

check_optional_tools() {
    log_info "=== 3. Ferramentas Auxiliares / Opcionais ==="

    if has_cmd docker && docker buildx version >/dev/null 2>&1; then
        log_ok "Docker Buildx: $(docker buildx version 2>&1 | head -n 1)"
    else
        record_warn "Docker Buildx nao disponivel (opcional; recomendado para build multi-arch e inspecao remota)."
    fi

    local tool
    for tool in curl jq python3 ss lsof; do
        if has_cmd "${tool}"; then
            log_ok "Auxiliar disponivel: ${tool}"
        else
            record_warn "Auxiliar ausente (opcional): ${tool}"
        fi
    done
}

check_port_8080() {
    log_info "=== 4. Disponibilidade da Porta TCP 8080 ==="
    if has_cmd ss; then
        if ss -ltn '( sport = :8080 )' 2>/dev/null | tail -n +2 | grep -q .; then
            record_warn "Porta TCP 8080 parece estar em uso no host. Libere-a antes de criar o cluster K3D."
        else
            log_ok "Porta TCP 8080 disponivel (verificado via ss)."
        fi
    elif has_cmd lsof; then
        if lsof -iTCP:8080 -sTCP:LISTEN >/dev/null 2>&1; then
            record_warn "Porta TCP 8080 parece estar em uso no host. Libere-a antes de criar o cluster K3D."
        else
            log_ok "Porta TCP 8080 disponivel (verificado via lsof)."
        fi
    else
        record_warn "Nem 'ss' nem 'lsof' disponiveis; nao foi possivel verificar a porta TCP 8080."
    fi
}

check_project_files() {
    log_info "=== 5. Integridade dos Arquivos do Projeto ==="
    local required_files=(
        "Dockerfile"
        "frontend/Dockerfile"
        "frontend/nginx.conf.template"
        "frontend/15-set-resolver.sh"
        "k8s/k3d-config.yaml"
        "k8s/charts/guess-game/Chart.yaml"
        "k8s/charts/guess-game/values.yaml"
    )

    local rel_path
    for rel_path in "${required_files[@]}"; do
        if [ -f "${PROJECT_ROOT}/${rel_path}" ]; then
            log_ok "Encontrado: ${rel_path}"
        else
            record_fail "Arquivo obrigatorio ausente: ${rel_path}"
        fi
    done
}

main() {
    log_info "Raiz do projeto identificada: ${PROJECT_ROOT}"
    check_system_resources
    check_required_tools
    check_optional_tools
    check_port_8080
    check_project_files

    echo ""
    log_info "=== Resumo do Diagnostico ==="
    log_info "Falhas obrigatorias: ${REQUIRED_FAILURES} | Avisos: ${WARNINGS}"

    if [ "${REQUIRED_FAILURES}" -gt 0 ]; then
        log_error "Ambiente nao atende todos os pre-requisitos obrigatorios."
        exit 1
    fi

    log_ok "Ambiente pronto para as proximas etapas em HOMOLOG."
}

main "$@"

