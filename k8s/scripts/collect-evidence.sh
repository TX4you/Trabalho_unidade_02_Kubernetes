#!/usr/bin/env bash
# Coleta EXCLUSIVAMENTE DE LEITURA de evidencias reais de HOMOLOG em docs/evidencias/raw/<RUN_ID>/.
# Nao executa validate.sh nem testes destrutivos implicitamente; consome logs das fases anteriores.
# Nunca coleta Secrets, senhas, tokens, variaveis sensiveis ou credenciais Docker.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

RUN_ID="${RUN_ID:-$(date -u +%Y%m%d-%H%M%SZ)}"
EVIDENCE_DIR="${PROJECT_ROOT}/docs/evidencias/raw/${RUN_ID}"

BUILD_LOG_FILE="${BUILD_LOG_FILE:-}"
VERIFY_LOG_FILE="${VERIFY_LOG_FILE:-}"
VALIDATE_LOG_FILE="${VALIDATE_LOG_FILE:-}"
NETPOL_LOG_FILE="${NETPOL_LOG_FILE:-}"
PERSISTENCE_LOG_FILE="${PERSISTENCE_LOG_FILE:-}"
HPA_LOG_FILE="${HPA_LOG_FILE:-}"

SECTION_ERRORS=0
MISSING_EVIDENCES=0

save_section() {
    local file_name="$1"
    shift
    local rc=0
    {
        printf '=== Coletado em %s ===\n\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        "$@"
    } > "${EVIDENCE_DIR}/${file_name}" 2>&1 || rc=$?

    printf '\n=== EXIT_CODE=%s ===\n' "${rc}" >> "${EVIDENCE_DIR}/${file_name}"
    if [ "${rc}" -ne 0 ]; then
        log_warn "Secao '${file_name}' retornou codigo ${rc} (registrado no arquivo)."
        SECTION_ERRORS=$((SECTION_ERRORS + 1))
    fi
}

collect_env() {
    printf 'SO: %s | Kernel: %s | Arch: %s\n' "$(uname -s)" "$(uname -r)" "$(uname -m)"
    has_cmd docker  && docker --version  || echo "docker: ausente"
    has_cmd k3d     && k3d version       || echo "k3d: ausente"
    has_cmd kubectl && kubectl version --client || echo "kubectl: ausente"
    has_cmd helm    && helm version --short     || echo "helm: ausente"
}

collect_images() {
    echo "--- Imagens e ImageIDs ativos nos Pods (${KUBE_NAMESPACE}) ---"
    kctl -n "${KUBE_NAMESPACE}" get pods -o custom-columns='POD:.metadata.name,CONTAINER:.spec.containers[*].name,IMAGE:.spec.containers[*].image,IMAGE_ID:.status.containerStatuses[*].imageID'
}

collect_cluster() {
    echo "--- k3d cluster list ---"
    has_cmd k3d && k3d cluster list || echo "k3d indisponivel"
    echo ""
    echo "--- Nodes ---"
    kctl get nodes -o wide
    echo ""
    echo "--- kube-system Pods e Services ---"
    kctl -n kube-system get pods,svc
    echo ""
    echo "--- StorageClasses ---"
    kctl get storageclass
}

collect_helm() {
    # Nao executa 'helm get values' nem 'helm get manifest' para evitar exposicao de Secrets.
    echo "--- helm list (${KUBE_NAMESPACE}) ---"
    hctl -n "${KUBE_NAMESPACE}" list
    echo ""
    echo "--- helm status (${HELM_RELEASE}) ---"
    hctl -n "${KUBE_NAMESPACE}" status "${HELM_RELEASE}"
}

collect_workloads() {
    kctl -n "${KUBE_NAMESPACE}" get deployments,statefulsets,pods,svc,endpoints -o wide
}

collect_pvc() {
    kctl -n "${KUBE_NAMESPACE}" get pvc -o wide
    echo ""
    kctl -n "${KUBE_NAMESPACE}" describe pvc
}

collect_netpol() {
    kctl -n "${KUBE_NAMESPACE}" get networkpolicy -o wide
    echo ""
    kctl -n "${KUBE_NAMESPACE}" describe networkpolicy
}

collect_metrics_hpa() {
    echo "--- kubectl top pods ---"
    kctl -n "${KUBE_NAMESPACE}" top pods
    echo ""
    echo "--- HPA ---"
    kctl -n "${KUBE_NAMESPACE}" get hpa -o wide
    echo ""
    kctl -n "${KUBE_NAMESPACE}" describe hpa
}

attach_log_or_mark_pending() {
    local label="$1"
    local src_file="$2"
    local dest_name="$3"
    local summary_file="${EVIDENCE_DIR}/00-RESUMO-COLETA.txt"

    if [ -n "${src_file}" ] && [ -f "${src_file}" ]; then
        cp "${src_file}" "${EVIDENCE_DIR}/${dest_name}"
        printf '[PRESENTE] %-24s <- %s\n' "${label}" "${src_file}" >> "${summary_file}"
    else
        printf '[PENDENTE] %-24s (arquivo nao informado ou inexistente)\n' "${label}" >> "${summary_file}"
        MISSING_EVIDENCES=$((MISSING_EVIDENCES + 1))
    fi
}

main() {
    require_kube_context
    verify_release_identity

    mkdir -p "${EVIDENCE_DIR}"
    log_info "Coletando evidencias brutas (somente leitura) em: ${EVIDENCE_DIR}"

    save_section "01-ambiente.txt" collect_env
    save_section "02-imagens-cluster.txt" collect_images
    save_section "03-cluster-k3d.txt" collect_cluster
    save_section "04-helm-release.txt" collect_helm
    save_section "05-workloads-servicos.txt" collect_workloads
    save_section "06-pvc.txt" collect_pvc
    save_section "07-networkpolicies.txt" collect_netpol
    save_section "08-metricas-hpa.txt" collect_metrics_hpa

    local summary_file="${EVIDENCE_DIR}/00-RESUMO-COLETA.txt"
    {
        printf 'Coleta de Evidencias (Somente Leitura)\n'
        printf 'RUN_ID: %s\n' "${RUN_ID}"
        printf 'Timestamp UTC: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
        printf 'Cluster/Contexto: %s / %s\n' "${CLUSTER_NAME}" "${KUBE_CONTEXT}"
        printf 'Namespace/Release: %s / %s\n\n' "${KUBE_NAMESPACE}" "${HELM_RELEASE}"
        printf '=== Logs de Testes Anexados ===\n'
    } > "${summary_file}"

    attach_log_or_mark_pending "HOM01_BUILD"       "${BUILD_LOG_FILE}"       "09-hom01-build.txt"
    attach_log_or_mark_pending "HOM02_VERIFY"      "${VERIFY_LOG_FILE}"      "10-hom02-verify-images.txt"
    attach_log_or_mark_pending "HOM05_VALIDATE"    "${VALIDATE_LOG_FILE}"    "11-hom05-validate.txt"
    attach_log_or_mark_pending "HOM05_NETPOL"      "${NETPOL_LOG_FILE}"      "12-hom05-network-policy.txt"
    attach_log_or_mark_pending "HOM06_PERSISTENCE" "${PERSISTENCE_LOG_FILE}" "13-hom06-persistence.txt"
    attach_log_or_mark_pending "HOM07_HPA"         "${HPA_LOG_FILE}"         "14-hom07-hpa-history.txt"

    {
        printf '\n=== Status da Coleta ===\n'
        printf 'Erros em secoes de leitura: %s\n' "${SECTION_ERRORS}"
        printf 'Evidencias externas pendentes: %s\n' "${MISSING_EVIDENCES}"
        if [ "${SECTION_ERRORS}" -gt 0 ] || [ "${MISSING_EVIDENCES}" -gt 0 ]; then
            printf 'STATUS: INCOMPLETA (NAO APROVADA - complete as evidencias pendentes e revise erros).\n'
        else
            printf 'STATUS: COMPLETA (evidencias brutas reunidas; revise e sanitize antes de copiar para docs/evidencias/entrega/).\n'
        fi
    } >> "${summary_file}"

    cat "${summary_file}"

    if [ "${SECTION_ERRORS}" -gt 0 ] || [ "${MISSING_EVIDENCES}" -gt 0 ]; then
        log_warn "Coleta finalizada como INCOMPLETA em ${EVIDENCE_DIR} (erros=${SECTION_ERRORS}, pendentes=${MISSING_EVIDENCES})."
        exit 1
    fi

    log_ok "Coleta completa em ${EVIDENCE_DIR} (evidencias brutas ignoradas pelo Git; sanitize antes de mover para docs/evidencias/entrega/)."
}

main "$@"
