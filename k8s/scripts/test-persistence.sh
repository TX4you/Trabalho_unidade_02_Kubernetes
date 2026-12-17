#!/usr/bin/env bash
# Valida persistencia de dados no PostgreSQL (PVC) e recuperacao automatica do backend apos recriacao do Pod PostgreSQL.
# Nao exclui PVC, nao altera tabelas diretamente e exige confirmacao antes de excluir o Pod PostgreSQL.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

RECOVERY_TIMEOUT="${RECOVERY_TIMEOUT:-180}"
HTTP_TIMEOUT="${HTTP_TIMEOUT:-8}"

extract_field() {
    local json_text="$1"
    local field="$2"
    if has_cmd python3; then
        python3 - "${field}" <<PY <<<"${json_text}"
import json, sys
print(json.loads(sys.stdin.read()).get(sys.argv[1], ""))
PY
    else
        printf '%s' "${json_text}" | sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
    fi
}

main() {
    require_cmd curl
    require_kube_context
    verify_release_identity

    local fullname pg_pod pvc_name
    fullname="$(release_fullname)"
    pg_pod="${fullname}-postgres-0"
    pvc_name="data-${pg_pod}"

    log_info "=== 1. Captura do Estado Inicial (PVC e Backend) ==="
    local pvc_uid_before pvc_pv_before backend_pod
    pvc_uid_before="$(kctl -n "${KUBE_NAMESPACE}" get pvc "${pvc_name}" -o jsonpath='{.metadata.uid}')"
    pvc_pv_before="$(kctl -n "${KUBE_NAMESPACE}" get pvc "${pvc_name}" -o jsonpath='{.spec.volumeName}')"
    backend_pod="$(kctl -n "${KUBE_NAMESPACE}" get pods -l "app.kubernetes.io/instance=${HELM_RELEASE},app.kubernetes.io/component=backend" -o jsonpath='{.items[0].metadata.name}')"
    local backend_restarts_before
    backend_restarts_before="$(kctl -n "${KUBE_NAMESPACE}" get pod "${backend_pod}" -o jsonpath='{.status.containerStatuses[0].restartCount}')"

    [ -n "${pvc_uid_before}" ] || die "PVC '${pvc_name}' nao encontrado em '${KUBE_NAMESPACE}'."
    [ -n "${backend_pod}" ] || die "Nenhum Pod backend encontrado em '${KUBE_NAMESPACE}'."
    log_info "PVC: ${pvc_name} | PV: ${pvc_pv_before} | UID: ${pvc_uid_before}"
    log_info "Pod backend de referencia: ${backend_pod} (restarts: ${backend_restarts_before})"

    log_info "=== 2. Criacao e Confirmacao de Jogo de Teste ==="
    local synth_word="persistk8s"
    local create_resp game_id guess_resp result
    create_resp="$(curl -sS --max-time "${HTTP_TIMEOUT}" -X POST -H 'Content-Type: application/json' \
        -d "{\"password\":\"${synth_word}\"}" "${FRONTEND_URL}/api/create")"
    game_id="$(extract_field "${create_resp}" "game_id")"
    [ "${#game_id}" -eq 8 ] || die "Falha ao criar jogo de teste: ${create_resp}"

    guess_resp="$(curl -sS --max-time "${HTTP_TIMEOUT}" -X POST -H 'Content-Type: application/json' \
        -d "{\"guess\":\"${synth_word}\"}" "${FRONTEND_URL}/api/guess/${game_id}")"
    result="$(extract_field "${guess_resp}" "result")"
    [ "${result}" = "Correct" ] || die "Jogo recem-criado nao respondeu corretamente: ${guess_resp}"
    log_ok "Jogo de teste criado e confirmado antes da falha: game_id=${game_id}"

    echo ""
    log_warn "Acao controlada: excluir exclusivamente o Pod '${pg_pod}' no namespace '${KUBE_NAMESPACE}' (contexto: ${KUBE_CONTEXT})."
    log_warn "O PVC '${pvc_name}' NAO sera excluido."
    local confirm=""
    read -r -p "Digite 'CONFIRMAR' para excluir o Pod PostgreSQL e testar a persistencia: " confirm
    if [ "${confirm}" != "CONFIRMAR" ]; then
        die "Teste de persistencia cancelado pelo usuario."
    fi

    log_info "=== 3. Exclusao Controlada do Pod PostgreSQL e Observacao de Probes ==="
    kctl -n "${KUBE_NAMESPACE}" delete pod "${pg_pod}" --wait=false

    sleep 3
    log_info "Verificando comportamento durante indisponibilidade temporaria do PostgreSQL:"
    local svc_live svc_ready pod_live pod_ready
    svc_live="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "${FRONTEND_URL}/api/health/live" || echo 'ERR')"
    svc_ready="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "${FRONTEND_URL}/api/health/ready" || echo 'ERR')"
    pod_live="$(kctl -n "${KUBE_NAMESPACE}" exec "${backend_pod}" -- python -c "import urllib.request; print(urllib.request.urlopen('http://127.0.0.1:5000/health/live', timeout=3).status)" 2>/dev/null || echo 'ERR')"
    pod_ready="$(kctl -n "${KUBE_NAMESPACE}" exec "${backend_pod}" -- python -c "import urllib.request, urllib.error
try:
    print(urllib.request.urlopen('http://127.0.0.1:5000/health/ready', timeout=5).status)
except urllib.error.HTTPError as e:
    print(e.code)" 2>/dev/null || echo 'ERR')"

    log_info "  Via Service/Frontend -> /api/health/live: HTTP ${svc_live} | /api/health/ready: HTTP ${svc_ready}"
    log_info "  Direto no Pod (${backend_pod}) -> /health/live: HTTP ${pod_live} | /health/ready: HTTP ${pod_ready}"
    log_info "  (Nota: quando todos os Pods backend falham readiness, o Service pode remover endpoints e retornar 502/503, enquanto o Pod permanece vivo em /health/live=200 e sinaliza 503 em /health/ready.)"

    log_info "=== 4. Aguardando Recriacao do PostgreSQL e Recuperacao Automatica do Backend ==="
    kctl -n "${KUBE_NAMESPACE}" rollout status "statefulset/${fullname}-postgres" --timeout="${RECOVERY_TIMEOUT}s"
    kctl -n "${KUBE_NAMESPACE}" wait --for=condition=Ready "pod/${pg_pod}" --timeout="${RECOVERY_TIMEOUT}s"
    log_ok "Pod '${pg_pod}' recriado e Ready."

    local start_ts now_ts ready_code
    start_ts="$(date +%s)"
    while true; do
        ready_code="$(curl -sS --max-time 5 -o /dev/null -w '%{http_code}' "${FRONTEND_URL}/api/health/ready" || echo '000')"
        if [ "${ready_code}" = "200" ]; then
            log_ok "Backend recuperou automaticamente (/api/health/ready -> HTTP 200) sem reinicio manual."
            break
        fi
        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "${RECOVERY_TIMEOUT}" ]; then
            die "Timeout aguardando recuperacao automatica do backend (/api/health/ready permaneceu HTTP ${ready_code})."
        fi
        sleep 5
    done

    log_info "=== 5. Validacao de Reutilizacao do PVC e Integridade dos Dados ==="
    local pvc_uid_after pvc_pv_after backend_restarts_after
    pvc_uid_after="$(kctl -n "${KUBE_NAMESPACE}" get pvc "${pvc_name}" -o jsonpath='{.metadata.uid}')"
    pvc_pv_after="$(kctl -n "${KUBE_NAMESPACE}" get pvc "${pvc_name}" -o jsonpath='{.spec.volumeName}')"
    backend_restarts_after="$(kctl -n "${KUBE_NAMESPACE}" get pod "${backend_pod}" -o jsonpath='{.status.containerStatuses[0].restartCount}' 2>/dev/null || echo 'N/A')"

    [ "${pvc_uid_before}" = "${pvc_uid_after}" ] || die "UID do PVC mudou apos recriacao do Pod PostgreSQL!"
    [ "${pvc_pv_before}" = "${pvc_pv_after}" ] || die "PV associado ao PVC mudou (${pvc_pv_before} -> ${pvc_pv_after})!"
    log_ok "PVC reutilizado intacto (PV=${pvc_pv_after}, UID=${pvc_uid_after})."
    log_info "Restarts do Pod backend (${backend_pod}): antes=${backend_restarts_before}, depois=${backend_restarts_after}."

    guess_resp="$(curl -sS --max-time "${HTTP_TIMEOUT}" -X POST -H 'Content-Type: application/json' \
        -d "{\"guess\":\"${synth_word}\"}" "${FRONTEND_URL}/api/guess/${game_id}")"
    result="$(extract_field "${guess_resp}" "result")"
    [ "${result}" = "Correct" ] || die "Jogo '${game_id}' nao foi recuperado apos reinicio do PostgreSQL: ${guess_resp}"

    log_ok "Persistencia comprovada! Jogo '${game_id}' permaneceu disponivel apos recriacao do Pod PostgreSQL."
}

main "$@"

