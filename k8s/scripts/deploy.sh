#!/usr/bin/env bash
# Instala ou atualiza a aplicacao Guess Game via Helm Chart no cluster K3D 'guess-game'.
# Nao executa builds, nao exige docker login e nao expoe Secrets em logs ou arquivos.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

DEPLOY_TIMEOUT="${DEPLOY_TIMEOUT:-240}"

main() {
    require_cmd helm
    require_kube_context

    [ -d "${CHART_PATH}" ] || die "Helm Chart nao encontrado em ${CHART_PATH}"

    resolve_dockerhub_user_from_env_or_chart
    validate_image_tag
    validate_target_platform

    log_info "Validando disponibilidade publica anonima das imagens no Docker Hub antes da instalacao..."
    DOCKERHUB_USER="${DOCKERHUB_USER}" \
    IMAGE_TAG="${IMAGE_TAG}" \
    TARGET_PLATFORM="${TARGET_PLATFORM}" \
        "${SCRIPT_DIR}/verify-images.sh"

    local helm_set_args=(
        "--set" "global.image.namespace=${DOCKERHUB_USER}"
        "--set" "global.image.tag=${IMAGE_TAG}"
        "--set" "networkPolicy.enabled=true"
    )

    log_info "Executando helm lint em ${CHART_PATH}..."
    helm lint "${CHART_PATH}" "${helm_set_args[@]}"

    log_info "Validando renderizacao de templates (helm template -> /dev/null, sem expor Secrets)..."
    helm template "${HELM_RELEASE}" "${CHART_PATH}" \
        --namespace "${KUBE_NAMESPACE}" \
        "${helm_set_args[@]}" >/dev/null
    log_ok "helm lint e helm template validados com sucesso."

    log_info "Instalando/atualizando release '${HELM_RELEASE}' no namespace '${KUBE_NAMESPACE}' (contexto: ${KUBE_CONTEXT})..."
    hctl upgrade --install "${HELM_RELEASE}" "${CHART_PATH}" \
        --namespace "${KUBE_NAMESPACE}" \
        --create-namespace \
        "${helm_set_args[@]}" \
        --wait \
        --timeout "${DEPLOY_TIMEOUT}s"

    local fullname
    fullname="$(release_fullname)"

    log_info "Verificando disponibilidade dos workloads..."
    kctl -n "${KUBE_NAMESPACE}" rollout status "statefulset/${fullname}-postgres" --timeout="${DEPLOY_TIMEOUT}s"
    kctl -n "${KUBE_NAMESPACE}" rollout status "deployment/${fullname}-backend" --timeout="${DEPLOY_TIMEOUT}s"
    kctl -n "${KUBE_NAMESPACE}" rollout status "deployment/${fullname}-frontend" --timeout="${DEPLOY_TIMEOUT}s"

    echo ""
    log_info "=== Recursos Instalados (${KUBE_NAMESPACE}) ==="
    kctl -n "${KUBE_NAMESPACE}" get deployments,statefulsets,pods,svc,pvc,hpa,networkpolicy

    echo ""
    log_ok "Instalacao concluida com sucesso!"
    log_info "Acesse a aplicacao em: ${FRONTEND_URL}"
}

main "$@"

