#!/usr/bin/env bash
# Validacao funcional e estrutural end-to-end da aplicacao Guess Game em HOMOLOG.
# Utiliza contratos HTTP reais da aplicacao e dados sinteticos exclusivos de homologacao.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

HTTP_TIMEOUT="${HTTP_TIMEOUT:-10}"
HPA_METRICS_WAIT="${HPA_METRICS_WAIT:-90}"

http_request() {
    # Uso: http_request METHOD URL [JSON_BODY]
    # Imprime: "<http_code>\n<body>"
    local method="$1"
    local url="$2"
    local body="${3:-}"
    local tmp_body code
    tmp_body="$(mktemp)"
    if [ -n "${body}" ]; then
        code="$(curl -sS --max-time "${HTTP_TIMEOUT}" -o "${tmp_body}" -w '%{http_code}' \
            -X "${method}" -H 'Content-Type: application/json' -d "${body}" "${url}")"
    else
        code="$(curl -sS --max-time "${HTTP_TIMEOUT}" -o "${tmp_body}" -w '%{http_code}' \
            -X "${method}" "${url}")"
    fi
    printf '%s\n' "${code}"
    cat "${tmp_body}"
    rm -f "${tmp_body}"
}

assert_json_field() {
    local json_text="$1"
    local field="$2"
    local expected="$3"
    local mode="${4:-exact}"

    if has_cmd python3; then
        python3 - "${field}" "${expected}" "${mode}" <<PY <<<"${json_text}"
import json, sys
field, expected, mode = sys.argv[1], sys.argv[2], sys.argv[3]
data = json.loads(sys.stdin.read())
val = str(data.get(field, ""))
if mode == "exact" and val != expected:
    sys.exit(1)
if mode == "prefix" and not val.startswith(expected):
    sys.exit(1)
if mode == "nonempty" and not val:
    sys.exit(1)
PY
    else
        case "${mode}" in
            exact)    printf '%s' "${json_text}" | grep -Eq "\"${field}\"[[:space:]]*:[[:space:]]*\"${expected}\"" ;;
            prefix)   printf '%s' "${json_text}" | grep -Eq "\"${field}\"[[:space:]]*:[[:space:]]*\"${expected}" ;;
            nonempty) printf '%s' "${json_text}" | grep -Eq "\"${field}\"[[:space:]]*:[[:space:]]*\"[^\"]+\"" ;;
        esac
    fi
}

extract_json_field() {
    local json_text="$1"
    local field="$2"
    if has_cmd python3; then
        python3 - "${field}" <<PY <<<"${json_text}"
import json, sys
data = json.loads(sys.stdin.read())
print(data.get(sys.argv[1], ""))
PY
    else
        printf '%s' "${json_text}" | sed -n "s/.*\"${field}\"[[:space:]]*:[[:space:]]*\"\([^\"]*\)\".*/\1/p" | head -n 1
    fi
}

main() {
    require_cmd curl
    require_kube_context

    local fullname
    fullname="$(release_fullname)"

    log_info "=== 1. Validacao de Objetos Kubernetes (${KUBE_NAMESPACE}) ==="
    local pg_ready fe_ready be_ready pvc_phase
    pg_ready="$(kctl -n "${KUBE_NAMESPACE}" get statefulset "${fullname}-postgres" -o jsonpath='{.status.readyReplicas}')"
    fe_ready="$(kctl -n "${KUBE_NAMESPACE}" get deployment "${fullname}-frontend" -o jsonpath='{.status.readyReplicas}')"
    be_ready="$(kctl -n "${KUBE_NAMESPACE}" get deployment "${fullname}-backend" -o jsonpath='{.status.readyReplicas}')"
    pvc_phase="$(kctl -n "${KUBE_NAMESPACE}" get pvc "data-${fullname}-postgres-0" -o jsonpath='{.status.phase}')"

    [ "${pg_ready:-0}" -ge 1 ] || die "PostgreSQL StatefulSet sem replicas prontas (${pg_ready:-0})."
    [ "${fe_ready:-0}" -ge 1 ] || die "Frontend Deployment sem replicas prontas (${fe_ready:-0})."
    [ "${be_ready:-0}" -ge 2 ] || die "Backend Deployment com menos de 2 replicas prontas (${be_ready:-0})."
    [ "${pvc_phase}" = "Bound" ] || die "PVC PostgreSQL nao esta Bound (estado: ${pvc_phase:-desconhecido})."
    log_ok "Replicas prontas: postgres=${pg_ready}, frontend=${fe_ready}, backend=${be_ready} | PVC=${pvc_phase}"

    log_info "Aguardando metricas validas no HPA (timeout: ${HPA_METRICS_WAIT}s)..."
    local start_ts now_ts hpa_cpu=""
    start_ts="$(date +%s)"
    while true; do
        hpa_cpu="$(kctl -n "${KUBE_NAMESPACE}" get hpa "${fullname}-backend" -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || true)"
        if printf '%s' "${hpa_cpu}" | grep -Eq '^[0-9]+$'; then
            log_ok "HPA operacional com metrica de CPU disponivel (${hpa_cpu}%)."
            break
        fi
        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "${HPA_METRICS_WAIT}" ]; then
            die "Timeout aguardando metricas validas de CPU no HPA '${fullname}-backend'."
        fi
        sleep 5
    done

    log_info "=== 2. Validacao do Frontend e Rotas SPA ==="
    local route resp code body
    for route in "/" "/maker" "/breaker"; do
        resp="$(http_request GET "${FRONTEND_URL}${route}")"
        code="$(printf '%s\n' "${resp}" | head -n 1)"
        body="$(printf '%s\n' "${resp}" | tail -n +2)"
        [ "${code}" = "200" ] || die "Rota '${route}' retornou HTTP ${code} (esperado 200)."
        printf '%s' "${body}" | grep -qi 'id="root"' || die "Rota '${route}' nao retornou HTML React esperado."
        log_ok "GET ${route} -> HTTP 200 (SPA valida)"
    done

    log_info "=== 3. Validacao dos Healthchecks via Proxy NGINX ==="
    local hc_path expected_status
    for pair in "/api/health:ok" "/api/health/live:alive" "/api/health/ready:ready"; do
        hc_path="${pair%%:*}"
        expected_status="${pair#*:}"
        resp="$(http_request GET "${FRONTEND_URL}${hc_path}")"
        code="$(printf '%s\n' "${resp}" | head -n 1)"
        body="$(printf '%s\n' "${resp}" | tail -n +2)"
        [ "${code}" = "200" ] || die "GET ${hc_path} retornou HTTP ${code} (esperado 200)."
        assert_json_field "${body}" "status" "${expected_status}" exact || die "GET ${hc_path} retornou payload inesperado: ${body}"
        log_ok "GET ${hc_path} -> HTTP 200 (${body})"
    done

    log_info "=== 4. Validacao Funcional End-to-End (Frontend -> Backend -> PostgreSQL) ==="
    local synth_word="homologk8s"

    resp="$(http_request POST "${FRONTEND_URL}/api/create" "{\"password\":\"${synth_word}\"}")"
    code="$(printf '%s\n' "${resp}" | head -n 1)"
    body="$(printf '%s\n' "${resp}" | tail -n +2)"
    [ "${code}" = "200" ] || die "POST /api/create retornou HTTP ${code} (esperado 200)."
    assert_json_field "${body}" "game_id" "" nonempty || die "POST /api/create nao retornou game_id valido: ${body}"
    local game_id
    game_id="$(extract_json_field "${body}" "game_id")"
    [ "${#game_id}" -eq 8 ] || die "game_id com tamanho inesperado: '${game_id}'."
    log_ok "POST /api/create -> HTTP 200 (game_id=${game_id})"

    # Palpite incorreto
    resp="$(http_request POST "${FRONTEND_URL}/api/guess/${game_id}" '{"guess":"erradotst1"}')"
    code="$(printf '%s\n' "${resp}" | head -n 1)"
    body="$(printf '%s\n' "${resp}" | tail -n +2)"
    [ "${code}" = "200" ] || die "POST /api/guess/${game_id} (incorreto) retornou HTTP ${code}."
    assert_json_field "${body}" "result" "Incorrect" prefix || die "Resposta inesperada para palpite incorreto: ${body}"
    log_ok "POST /api/guess/${game_id} (incorreto) -> HTTP 200 (${body})"

    # Palpite correto
    resp="$(http_request POST "${FRONTEND_URL}/api/guess/${game_id}" "{\"guess\":\"${synth_word}\"}")"
    code="$(printf '%s\n' "${resp}" | head -n 1)"
    body="$(printf '%s\n' "${resp}" | tail -n +2)"
    [ "${code}" = "200" ] || die "POST /api/guess/${game_id} (correto) retornou HTTP ${code}."
    assert_json_field "${body}" "result" "Correct" exact || die "Resposta inesperada para palpite correto: ${body}"
    log_ok "POST /api/guess/${game_id} (correto) -> HTTP 200 (${body})"

    # Jogo inexistente -> HTTP 404
    resp="$(http_request POST "${FRONTEND_URL}/api/guess/INVALID0" '{"guess":"teste"}')"
    code="$(printf '%s\n' "${resp}" | head -n 1)"
    body="$(printf '%s\n' "${resp}" | tail -n +2)"
    [ "${code}" = "404" ] || die "POST /api/guess/INVALID0 retornou HTTP ${code} (esperado 404)."
    assert_json_field "${body}" "error" "Game not found" exact || die "Payload 404 inesperado: ${body}"
    log_ok "POST /api/guess/INVALID0 -> HTTP 404 (${body})"

    log_ok "Todas as validacoes funcionais e estruturais foram aprovadas!"
}

main "$@"

