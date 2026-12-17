#!/usr/bin/env bash
# Valida comunicacoes permitidas e bloqueadas pelas NetworkPolicies do release.
# Executa controles positivos e DNS antes dos testes negativos, diferenciando DNS, utilitario, destino e bloqueio real.
# Usa nome unico por execucao e UID para o Pod temporario, nunca excluindo recursos preexistentes.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

DIAG_POD_NAME="netpol-diag-$(date -u +%Y%m%d%H%M%S)-$$"
DIAG_POD_CREATED=false
DIAG_POD_UID=""
DIAG_IMAGE="${DIAG_IMAGE:-busybox:1.36.1}"
NET_TIMEOUT="${NET_TIMEOUT:-4}"
FAILURES=0

cleanup_diag_pod() {
    if [ "${DIAG_POD_CREATED}" != "true" ] || [ -z "${DIAG_POD_UID}" ]; then
        return 0
    fi
    local current_uid=""
    current_uid="$(kctl -n "${KUBE_NAMESPACE}" get pod "${DIAG_POD_NAME}" -o jsonpath='{.metadata.uid}' 2>/dev/null || true)"
    if [ -n "${current_uid}" ] && [ "${current_uid}" = "${DIAG_POD_UID}" ]; then
        log_info "Removendo Pod diagnostico desta execucao '${DIAG_POD_NAME}' (UID=${DIAG_POD_UID})..."
        kctl -n "${KUBE_NAMESPACE}" delete pod "${DIAG_POD_NAME}" --ignore-not-found=true --wait=false >/dev/null 2>&1 || true
    fi
}
trap cleanup_diag_pod EXIT INT TERM

record_fail() {
    log_error "$*"
    FAILURES=$((FAILURES + 1))
}

assert_tcp_blocked() {
    local pod="$1"
    local desc="$2"
    local host="$3"
    local port="$4"

    if ! kctl -n "${KUBE_NAMESPACE}" exec "${pod}" -- sh -c "command -v nc >/dev/null 2>&1"; then
        record_fail "[UTILITARIO AUSENTE] 'nc' indisponivel em '${pod}'; teste '${desc}' inconclusivo."
        return 0
    fi

    local out=""
    local rc=0
    out="$(kctl -n "${KUBE_NAMESPACE}" exec "${pod}" -- nc -z -w "${NET_TIMEOUT}" "${host}" "${port}" 2>&1)" || rc=$?

    if [ "${rc}" -eq 0 ]; then
        record_fail "[BLOQUEIO FALHOU] ${desc} conseguiu conectar em ${host}:${port}!"
        return 0
    fi

    if printf '%s' "${out}" | grep -Eqi '(bad address|name does not resolve|try again|unknown host)'; then
        record_fail "[FALHA DE DNS] ${desc} falhou na resolucao DNS de '${host}' (${out}); nao comprova bloqueio de NetworkPolicy."
    else
        log_ok "[BLOQUEADO] ${desc} bloqueado em ${host}:${port} (rc=${rc})."
    fi
}

main() {
    require_kube_context
    verify_release_identity

    local fullname fe_pod be_pod be_fqdn pg_fqdn
    fullname="$(release_fullname)"
    be_fqdn="${fullname}-backend.${KUBE_NAMESPACE}.svc.cluster.local"
    pg_fqdn="${fullname}-postgres.${KUBE_NAMESPACE}.svc.cluster.local"

    log_info "=== 1. Verificando NetworkPolicies Ativas e Pods do Release ==="
    local np_count
    np_count="$(kctl -n "${KUBE_NAMESPACE}" get networkpolicy -l "app.kubernetes.io/instance=${HELM_RELEASE}" --no-headers 2>/dev/null | wc -l | tr -d ' ')"
    [ "${np_count}" -ge 3 ] || die "Esperadas ao menos 3 NetworkPolicies para o release '${HELM_RELEASE}' (encontradas: ${np_count})."
    log_ok "${np_count} NetworkPolicies ativas encontradas."

    fe_pod="$(kctl -n "${KUBE_NAMESPACE}" get pods -l "app.kubernetes.io/instance=${HELM_RELEASE},app.kubernetes.io/component=frontend" -o jsonpath='{.items[0].metadata.name}')"
    be_pod="$(kctl -n "${KUBE_NAMESPACE}" get pods -l "app.kubernetes.io/instance=${HELM_RELEASE},app.kubernetes.io/component=backend" -o jsonpath='{.items[0].metadata.name}')"
    [ -n "${fe_pod}" ] || die "Pod frontend nao encontrado."
    [ -n "${be_pod}" ] || die "Pod backend nao encontrado."

    log_info "=== 2. Controles Positivos e Resolucao DNS (Provam Destinos Ativos e DNS Funcional) ==="
    local positive_ok=true

    if kctl -n "${KUBE_NAMESPACE}" exec "${fe_pod}" -- sh -c "command -v getent >/dev/null 2>&1 && getent hosts '${be_fqdn}' >/dev/null && getent hosts '${pg_fqdn}' >/dev/null"; then
        log_ok "[DNS] Frontend resolve ${be_fqdn} e ${pg_fqdn}."
    else
        record_fail "[DNS] Falha na resolucao DNS a partir do Frontend (${fe_pod})."
        positive_ok=false
    fi

    if kctl -n "${KUBE_NAMESPACE}" exec "${fe_pod}" -- sh -c "wget -q -T ${NET_TIMEOUT} -O - http://${be_fqdn}:5000/health | grep -q ok"; then
        log_ok "[PERMITIDO] Frontend -> Backend:5000 ativo e respondendo."
    else
        record_fail "[DESTINO/CONEXAO] Controle positivo Frontend -> Backend:5000 falhou."
        positive_ok=false
    fi

    if kctl -n "${KUBE_NAMESPACE}" exec "${be_pod}" -- python -c "import socket; socket.getaddrinfo('${pg_fqdn}', 5432); s = socket.create_connection(('${pg_fqdn}', 5432), timeout=${NET_TIMEOUT}); s.close()"; then
        log_ok "[DNS + PERMITIDO] Backend resolve e conecta em PostgreSQL:5432 (destino comprovadamente ativo)."
    else
        record_fail "[DESTINO/CONEXAO] Controle positivo Backend -> PostgreSQL:5432 falhou."
        positive_ok=false
    fi

    if [ "${positive_ok}" != "true" ]; then
        die "Controles positivos falharam; testes negativos abortados para nao confundir destino indisponivel ou DNS com bloqueio de NetworkPolicy."
    fi

    log_info "=== 3. Teste Negativo: Frontend -> PostgreSQL:5432 ==="
    assert_tcp_blocked "${fe_pod}" "Frontend -> PostgreSQL" "${pg_fqdn}" 5432

    log_info "=== 4. Testes Negativos com Pod Temporario Unico (${DIAG_POD_NAME}, imagem ${DIAG_IMAGE}) ==="
    if kctl -n "${KUBE_NAMESPACE}" get pod "${DIAG_POD_NAME}" >/dev/null 2>&1; then
        die "Colisao inesperada: Pod '${DIAG_POD_NAME}' ja existe. Abortado sem excluir recurso preexistente."
    fi

    kctl -n "${KUBE_NAMESPACE}" run "${DIAG_POD_NAME}" \
        --image="${DIAG_IMAGE}" \
        --restart=Never \
        --labels="app.kubernetes.io/component=netpol-diag,app.kubernetes.io/created-by=test-network-policy" \
        --command -- sh -c "sleep 120" >/dev/null
    DIAG_POD_CREATED=true
    DIAG_POD_UID="$(kctl -n "${KUBE_NAMESPACE}" get pod "${DIAG_POD_NAME}" -o jsonpath='{.metadata.uid}')"
    log_info "Pod temporario criado: ${DIAG_POD_NAME} (UID=${DIAG_POD_UID})"

    kctl -n "${KUBE_NAMESPACE}" wait --for=condition=Ready "pod/${DIAG_POD_NAME}" --timeout=60s >/dev/null

    if kctl -n "${KUBE_NAMESPACE}" exec "${DIAG_POD_NAME}" -- sh -c "nslookup '${be_fqdn}' >/dev/null 2>&1 && nslookup '${pg_fqdn}' >/dev/null 2>&1"; then
        log_ok "[DNS] Pod nao autorizado resolve ${be_fqdn} e ${pg_fqdn}."
    else
        die "[DNS] Pod temporario falhou na resolucao DNS; testes negativos seriam inconclusivos."
    fi

    assert_tcp_blocked "${DIAG_POD_NAME}" "Pod nao autorizado -> Backend" "${be_fqdn}" 5000
    assert_tcp_blocked "${DIAG_POD_NAME}" "Pod nao autorizado -> PostgreSQL" "${pg_fqdn}" 5432

    echo ""
    if [ "${FAILURES}" -gt 0 ]; then
        die "Validacao de NetworkPolicy falhou em ${FAILURES} verificacao(oes)."
    fi

    log_ok "Todas as regras de NetworkPolicy, controles positivos e DNS foram comprovadas com sucesso!"
}

main "$@"
