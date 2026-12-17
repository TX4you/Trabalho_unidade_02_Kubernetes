#!/usr/bin/env bash
# Cria e valida o cluster K3D 'guess-game' sem registry local, sem importacao de imagens e sem Traefik.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

CLUSTER_READY_TIMEOUT="${CLUSTER_READY_TIMEOUT:-180}"

wait_for_deployment() {
    local ns="$1"
    local name="$2"
    local timeout_sec="$3"
    log_info "Aguardando Deployment ${ns}/${name} ficar disponivel (timeout: ${timeout_sec}s)..."
    local start_ts now_ts
    start_ts="$(date +%s)"
    until kctl -n "${ns}" get deployment "${name}" >/dev/null 2>&1; do
        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "${timeout_sec}" ]; then
            die "Timeout aguardando criacao do Deployment ${ns}/${name}."
        fi
        sleep 2
    done
    kctl -n "${ns}" rollout status "deployment/${name}" --timeout="${timeout_sec}s"
}

main() {
    validate_target_consistency
    require_docker_daemon
    require_cmd k3d
    require_cmd kubectl

    [ -f "${K3D_CONFIG_PATH}" ] || die "Arquivo de configuracao K3D nao encontrado: ${K3D_CONFIG_PATH}"

    if k3d cluster list --no-headers 2>/dev/null | awk '{print $1}' | grep -Fxq "${CLUSTER_NAME}"; then
        die "Cluster K3D '${CLUSTER_NAME}' ja existe. Este script nao exclui nem recria clusters automaticamente. Use o cluster existente ou remova manualmente via k8s/scripts/cleanup.sh."
    fi

    if ! check_port_8080_free; then
        die "Porta TCP 8080 esta em uso no host. Libere a porta antes de criar o cluster K3D."
    fi

    local k3d_raw k3d_ver
    k3d_raw="$(k3d version 2>&1 | head -n 2 | tr '\n' ' ' || true)"
    k3d_ver="$(extract_semver "${k3d_raw}")"
    log_info "K3D detectado: ${k3d_raw}"

    if version_ge "${k3d_ver}" "5.5.0"; then
        log_info "Criando cluster '${CLUSTER_NAME}' usando ${K3D_CONFIG_PATH}..."
        k3d cluster create --config "${K3D_CONFIG_PATH}"
    else
        log_warn "K3D versao '${k3d_ver:-desconhecida}' pode nao suportar k3d.io/v1alpha5 (exige >= 5.5.0)."
        log_warn "Fallback CLI disponivel:"
        log_warn "  k3d cluster create ${CLUSTER_NAME} --servers 1 --agents 0 -p 127.0.0.1:8080:30080@server:0 --k3s-arg --disable=traefik@server:*"
        local ans=""
        read -r -p "Deseja criar o cluster utilizando o comando CLI de fallback? (s/N): " ans
        if [ "${ans}" != "s" ] && [ "${ans}" != "S" ]; then
            die "Criacao do cluster cancelada pelo usuario."
        fi
        k3d cluster create "${CLUSTER_NAME}" \
            --servers 1 \
            --agents 0 \
            -p "127.0.0.1:8080:30080@server:0" \
            --k3s-arg "--disable=traefik@server:*"
    fi

    require_kube_context
    log_ok "Contexto Kubernetes verificado: ${KUBE_CONTEXT}"

    log_info "Aguardando Node ficar Ready (timeout: ${CLUSTER_READY_TIMEOUT}s)..."
    kctl wait --for=condition=Ready node --all --timeout="${CLUSTER_READY_TIMEOUT}s"

    wait_for_deployment "kube-system" "coredns" "${CLUSTER_READY_TIMEOUT}"
    wait_for_deployment "kube-system" "metrics-server" "${CLUSTER_READY_TIMEOUT}"
    wait_for_deployment "kube-system" "local-path-provisioner" "${CLUSTER_READY_TIMEOUT}"

    if ! kctl get storageclass local-path >/dev/null 2>&1; then
        die "StorageClass 'local-path' nao encontrada no cluster."
    fi
    log_ok "StorageClass 'local-path' confirmada."

    if kctl -n kube-system get deployment traefik >/dev/null 2>&1; then
        log_warn "Traefik detectado em kube-system apesar da diretriz --disable=traefik."
    else
        log_ok "Traefik desabilitado conforme arquitetura."
    fi

    echo ""
    log_info "=== Estado do Cluster (${KUBE_CONTEXT}) ==="
    kctl get nodes -o wide
    kctl -n kube-system get pods
    log_ok "Cluster K3D '${CLUSTER_NAME}' pronto para instalacao da aplicacao."
}

main "$@"

