#!/usr/bin/env bash
# Limpeza controlada do ambiente HOMOLOG (release Helm, PVC opcional, namespace opcional e cluster K3D opcional).
# Preserva PVC por padrao, nao exclui imagens Docker, nao executa prune e exige confirmacoes explicitas.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

DELETE_PVC=false
DELETE_NAMESPACE=false
DELETE_CLUSTER=false

usage() {
    cat <<EOF
Uso: $0 [--delete-pvc] [--delete-namespace] [--delete-cluster]

Opcoes:
  --delete-pvc        Exclui tambem o PVC do PostgreSQL (DESTROI DADOS; exige confirmacao adicional).
  --delete-namespace  Exclui o namespace '${KUBE_NAMESPACE}' (DESTROI TODOS OS RECURSOS/PVCs DO NAMESPACE).
  --delete-cluster    Exclui o cluster K3D '${CLUSTER_NAME}' (DESTROI TODO O CLUSTER).
EOF
}

parse_args() {
    while [ "$#" -gt 0 ]; do
        case "$1" in
            --delete-pvc)       DELETE_PVC=true ;;
            --delete-namespace) DELETE_NAMESPACE=true ;;
            --delete-cluster)   DELETE_CLUSTER=true ;;
            -h|--help)          usage; exit 0 ;;
            *)                  die "Opcao desconhecida: $1" ;;
        esac
        shift
    done
}

main() {
    parse_args "$@"
    validate_target_consistency

    echo ""
    log_info "=== Alvos de Limpeza Identificados ==="
    log_info "Cluster K3D : ${CLUSTER_NAME}"
    log_info "Contexto    : ${KUBE_CONTEXT}"
    log_info "Namespace   : ${KUBE_NAMESPACE}"
    log_info "Release Helm: ${HELM_RELEASE}"
    log_info "Excluir PVC : ${DELETE_PVC} | Excluir Namespace: ${DELETE_NAMESPACE} | Excluir Cluster: ${DELETE_CLUSTER}"
    echo ""

    if has_cmd kubectl && kubectl config get-contexts -o name 2>/dev/null | grep -Fxq "${KUBE_CONTEXT}"; then
        # Confirma identidade do cluster K3D antes de qualquer operacao destrutiva
        if ! kctl get node "k3d-${CLUSTER_NAME}-server-0" >/dev/null 2>&1; then
            die "Identidade do cluster no contexto '${KUBE_CONTEXT}' nao corresponde ao cluster K3D '${CLUSTER_NAME}'. Operacao abortada."
        fi

        log_info "Recursos atuais no namespace '${KUBE_NAMESPACE}':"
        kctl -n "${KUBE_NAMESPACE}" get all,pvc,hpa,networkpolicy 2>/dev/null || log_info "(namespace ausente ou sem recursos)"
        echo ""

        # 1. Helm uninstall (preserva PVC por padrao, validando que o release pertence ao chart guess-game)
        if has_cmd helm && hctl -n "${KUBE_NAMESPACE}" status "${HELM_RELEASE}" >/dev/null 2>&1; then
            verify_release_identity
            local confirm_rel=""
            read -r -p "Digite 'REMOVER' para desinstalar o release Helm '${HELM_RELEASE}' (PVC sera preservado): " confirm_rel
            if [ "${confirm_rel}" = "REMOVER" ]; then
                hctl -n "${KUBE_NAMESPACE}" uninstall "${HELM_RELEASE}"
                log_ok "Release '${HELM_RELEASE}' removido. PVC PostgreSQL preservado."
            else
                log_info "Desinstalacao do release Helm pulada."
            fi
        else
            log_info "Release Helm '${HELM_RELEASE}' nao encontrado em '${KUBE_NAMESPACE}'."
        fi

        # 2. Exclusao opcional de PVC
        if [ "${DELETE_PVC}" = "true" ]; then
            local fullname pvc_name
            fullname="$(release_fullname)"
            pvc_name="data-${fullname}-postgres-0"
            if kctl -n "${KUBE_NAMESPACE}" get pvc "${pvc_name}" >/dev/null 2>&1; then
                log_warn "ATENCAO: excluir o PVC '${pvc_name}' destruira permanentemente os dados do PostgreSQL!"
                local confirm_pvc=""
                read -r -p "Digite 'EXCLUIR-PVC' para confirmar a exclusao do PVC '${pvc_name}': " confirm_pvc
                if [ "${confirm_pvc}" = "EXCLUIR-PVC" ]; then
                    kctl -n "${KUBE_NAMESPACE}" delete pvc "${pvc_name}"
                    log_ok "PVC '${pvc_name}' excluido."
                else
                    log_info "Exclusao do PVC cancelada."
                fi
            else
                log_info "PVC '${pvc_name}' nao encontrado."
            fi
        fi

        # 3. Exclusao opcional de Namespace
        if [ "${DELETE_NAMESPACE}" = "true" ]; then
            if kctl get namespace "${KUBE_NAMESPACE}" >/dev/null 2>&1; then
                log_warn "ATENCAO: excluir o namespace '${KUBE_NAMESPACE}' destruira TODOS os recursos e PVCs contidos nele!"
                local confirm_ns=""
                read -r -p "Digite 'EXCLUIR-NAMESPACE' para confirmar a exclusao de '${KUBE_NAMESPACE}': " confirm_ns
                if [ "${confirm_ns}" = "EXCLUIR-NAMESPACE" ]; then
                    kctl delete namespace "${KUBE_NAMESPACE}"
                    log_ok "Namespace '${KUBE_NAMESPACE}' excluido."
                else
                    log_info "Exclusao do namespace cancelada."
                fi
            else
                log_info "Namespace '${KUBE_NAMESPACE}' nao encontrado."
            fi
        fi
    else
        log_warn "Contexto '${KUBE_CONTEXT}' nao encontrado; etapas de Helm/Kubernetes ignoradas."
    fi

    # 4. Exclusao opcional do cluster K3D
    if [ "${DELETE_CLUSTER}" = "true" ]; then
        require_cmd k3d
        if k3d cluster list --no-headers 2>/dev/null | awk '{print $1}' | grep -Fxq "${CLUSTER_NAME}"; then
            log_warn "ATENCAO: excluir o cluster K3D '${CLUSTER_NAME}' destruira todos os workloads e dados persistidos no cluster!"
            local confirm_cl=""
            read -r -p "Digite 'EXCLUIR-CLUSTER' para confirmar a exclusao do cluster '${CLUSTER_NAME}': " confirm_cl
            if [ "${confirm_cl}" = "EXCLUIR-CLUSTER" ]; then
                k3d cluster delete "${CLUSTER_NAME}"
                log_ok "Cluster K3D '${CLUSTER_NAME}' excluido."
            else
                log_info "Exclusao do cluster cancelada."
            fi
        else
            log_info "Cluster K3D '${CLUSTER_NAME}' nao encontrado."
        fi
    fi

    log_info "Limpeza finalizada. Imagens Docker locais e configuracoes globais foram preservadas."
}

main "$@"

