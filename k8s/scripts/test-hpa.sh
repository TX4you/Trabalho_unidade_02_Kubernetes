#!/usr/bin/env bash
# Teste real e controlado de autoscaling (HPA) do backend via trafego HTTP no frontend.
# Comprova estado inicial (2 Ready), carga HTTP valida (HTTP 200), scale-up (>2 Ready) e scale-down (2 Ready).
# Nao altera replicas/requests/targetCPU, nao injeta carga artificial dentro dos containers e nao cresce o banco.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

LOAD_CONCURRENCY="${LOAD_CONCURRENCY:-12}"
LOAD_MAX_DURATION="${LOAD_MAX_DURATION:-180}"
SCALEDOWN_TIMEOUT="${SCALEDOWN_TIMEOUT:-300}"
HPA_INIT_WAIT="${HPA_INIT_WAIT:-90}"
POLL_INTERVAL="${POLL_INTERVAL:-10}"
HPA_LOG_FILE="${HPA_LOG_FILE:-}"

WORKER_PIDS=()
STATS_DIR=""

cleanup_resources() {
    if [ "${#WORKER_PIDS[@]}" -gt 0 ]; then
        log_info "Encerrando ${#WORKER_PIDS[@]} worker(s) de carga HTTP..."
        local pid
        for pid in "${WORKER_PIDS[@]}"; do
            kill "${pid}" 2>/dev/null || true
        done
        wait "${WORKER_PIDS[@]}" 2>/dev/null || true
        WORKER_PIDS=()
    fi
    if [ -n "${STATS_DIR}" ] && [ -d "${STATS_DIR}" ]; then
        rm -rf "${STATS_DIR}"
    fi
}

trap cleanup_resources EXIT INT TERM

stop_load_workers() {
    if [ "${#WORKER_PIDS[@]}" -gt 0 ]; then
        log_info "Encerrando ${#WORKER_PIDS[@]} worker(s) de carga HTTP..."
        local pid
        for pid in "${WORKER_PIDS[@]}"; do
            kill "${pid}" 2>/dev/null || true
        done
        wait "${WORKER_PIDS[@]}" 2>/dev/null || true
        WORKER_PIDS=()
    fi
}

record_line() {
    local line="$1"
    printf '%s\n' "${line}"
    if [ -n "${HPA_LOG_FILE}" ]; then
        mkdir -p "$(dirname "${HPA_LOG_FILE}")"
        printf '%s\n' "${line}" >> "${HPA_LOG_FILE}"
    fi
}

get_hpa_and_ready_snapshot() {
    local hpa_name="$1"
    local cpu cur des ready
    cpu="$(kctl -n "${KUBE_NAMESPACE}" get hpa "${hpa_name}" -o jsonpath='{.status.currentMetrics[0].resource.current.averageUtilization}' 2>/dev/null || echo 'N/A')"
    cur="$(kctl -n "${KUBE_NAMESPACE}" get hpa "${hpa_name}" -o jsonpath='{.status.currentReplicas}' 2>/dev/null || echo '0')"
    des="$(kctl -n "${KUBE_NAMESPACE}" get hpa "${hpa_name}" -o jsonpath='{.status.desiredReplicas}' 2>/dev/null || echo '0')"
    ready="$(kctl -n "${KUBE_NAMESPACE}" get deployment "${hpa_name}" -o jsonpath='{.status.readyReplicas}' 2>/dev/null || echo '0')"
    printf '%s|%s|%s|%s' "${cpu:-N/A}" "${cur:-0}" "${des:-0}" "${ready:-0}"
}

extract_game_id() {
    local json_text="$1"
    if has_cmd python3; then
        python3 - <<'PY' <<<"${json_text}"
import json, sys
print(json.loads(sys.stdin.read()).get("game_id", ""))
PY
    else
        printf '%s' "${json_text}" | sed -n 's/.*"game_id"[[:space:]]*:[[:space:]]*"\([^"]*\)".*/\1/p' | head -n 1
    fi
}

summarize_load_http_stats() {
    local ok_total=0
    local err_total=0
    local f ok err
    for f in "${STATS_DIR}"/worker-*.stat; do
        [ -f "${f}" ] || continue
        ok="$(grep -c '^200$' "${f}" 2>/dev/null || true)"
        err="$(grep -vc '^200$' "${f}" 2>/dev/null || true)"
        ok_total=$((ok_total + ok))
        err_total=$((err_total + err))
    done
    printf '%s|%s' "${ok_total}" "${err_total}"
}

main() {
    require_cmd curl
    require_kube_context
    verify_release_identity

    [ "${LOAD_CONCURRENCY}" -ge 1 ] && [ "${LOAD_CONCURRENCY}" -le 40 ] || die "LOAD_CONCURRENCY deve estar entre 1 e 40."
    [ "${LOAD_MAX_DURATION}" -ge 30 ] && [ "${LOAD_MAX_DURATION}" -le 600 ] || die "LOAD_MAX_DURATION deve estar entre 30 e 600 segundos."

    local fullname hpa_name
    fullname="$(release_fullname)"
    hpa_name="${fullname}-backend"

    log_info "=== 1. Confirmando Metrics Server e Estado Inicial (2 Replicas Ready) ==="
    if ! kctl -n "${KUBE_NAMESPACE}" top pods >/dev/null 2>&1; then
        die "Metrics Server indisponivel (falha em 'kubectl top pods -n ${KUBE_NAMESPACE}')."
    fi
    log_ok "Metrics Server operacional."

    local start_ts now_ts snap cpu cur des ready
    start_ts="$(date +%s)"
    while true; do
        snap="$(get_hpa_and_ready_snapshot "${hpa_name}")"
        IFS='|' read -r cpu cur des ready <<< "${snap}"
        if printf '%s' "${cpu}" | grep -Eq '^[0-9]+$' && [ "${cur}" -eq 2 ] && [ "${des}" -eq 2 ] && [ "${ready}" -eq 2 ]; then
            log_ok "Estado inicial confirmado: current=${cur}, desired=${des}, ready=${ready}, CPU=${cpu}%."
            break
        fi
        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "${HPA_INIT_WAIT}" ]; then
            die "Timeout aguardando estado inicial do HPA (2 replicas Ready e metrica valida). Atual: current=${cur}, desired=${des}, ready=${ready}, CPU=${cpu}%."
        fi
        log_info "Aguardando estado inicial (current=${cur}, desired=${des}, ready=${ready}, CPU=${cpu}%)..."
        sleep 5
    done

    log_info "=== 2. Criando Jogo Unico de Carga (Evita Crescimento do Banco) ==="
    local create_resp game_id
    create_resp="$(curl -sS --max-time 10 -X POST -H 'Content-Type: application/json' \
        -d '{"password":"hpaloadbenchmarkword"}' "${FRONTEND_URL}/api/create")"
    game_id="$(extract_game_id "${create_resp}")"
    [ "${#game_id}" -eq 8 ] || die "Falha ao criar jogo de carga: ${create_resp}"
    log_ok "Jogo de carga criado (game_id=${game_id}). Carga usara exclusivamente POST /api/guess/${game_id} (sem insercoes adicionais)."

    record_line "TIMESTAMP_UTC | FASE | CPU_PCT | CURRENT | DESIRED | READY"
    record_line "$(date -u +%Y-%m-%dT%H:%M:%SZ) | INICIAL | ${cpu}% | ${cur} | ${des} | ${ready}"

    STATS_DIR="$(mktemp -d)"

    log_info "=== 3. Iniciando Carga HTTP Controlada via Frontend (concorrencia=${LOAD_CONCURRENCY}, max=${LOAD_MAX_DURATION}s) ==="
    local i
    for ((i = 1; i <= LOAD_CONCURRENCY; i++)); do
        (
            local stat_file="${STATS_DIR}/worker-${i}.stat"
            while true; do
                local code
                code="$(curl -s --max-time 5 -o /dev/null -w '%{http_code}' -X POST \
                    -H 'Content-Type: application/json' \
                    -d '{"guess":"zyxwvutsrqponmlkjihg"}' \
                    "${FRONTEND_URL}/api/guess/${game_id}" 2>/dev/null || echo '000')"
                printf '%s\n' "${code}" >> "${stat_file}"
            done
        ) &
        WORKER_PIDS+=("$!")
    done

    local scale_up_ok=false
    local max_ready="${ready}"
    local max_cpu=0
    start_ts="$(date +%s)"

    while true; do
        sleep "${POLL_INTERVAL}"
        snap="$(get_hpa_and_ready_snapshot "${hpa_name}")"
        IFS='|' read -r cpu cur des ready <<< "${snap}"
        record_line "$(date -u +%Y-%m-%dT%H:%M:%SZ) | SCALE_UP | ${cpu}% | ${cur} | ${des} | ${ready}"

        if printf '%s' "${cpu}" | grep -Eq '^[0-9]+$' && [ "${cpu}" -gt "${max_cpu}" ]; then
            max_cpu="${cpu}"
        fi
        if [ "${ready}" -gt "${max_ready}" ]; then
            max_ready="${ready}"
        fi

        if [ "${cur}" -gt 2 ] && [ "${des}" -gt 2 ] && [ "${ready}" -gt 2 ]; then
            scale_up_ok=true
            log_ok "Scale-up comprovado com replicas adicionais efetivamente Ready! current=${cur}, desired=${des}, ready=${ready}, CPU=${cpu}%."
            break
        fi

        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "${LOAD_MAX_DURATION}" ]; then
            log_warn "Duracao maxima de carga (${LOAD_MAX_DURATION}s) atingida."
            break
        fi
    done

    stop_load_workers

    local http_stats ok_200 err_other
    http_stats="$(summarize_load_http_stats)"
    IFS='|' read -r ok_200 err_other <<< "${http_stats}"
    record_line "$(date -u +%Y-%m-%dT%H:%M:%SZ) | CARGA_HTTP_RESUMO | HTTP_200=${ok_200} | NAO_200=${err_other}"

    if [ "${ok_200}" -eq 0 ] || [ "${ok_200}" -le "${err_other}" ]; then
        die "Carga HTTP invalida: HTTP_200=${ok_200}, NAO_200=${err_other}. Requisicoes com erro nao comprovam carga funcional valida."
    fi
    log_ok "Carga HTTP funcional confirmada: HTTP_200=${ok_200}, NAO_200=${err_other}."

    if [ "${scale_up_ok}" != "true" ]; then
        log_error "Scale-up com replicas Ready (>2) NAO observado dentro de ${LOAD_MAX_DURATION}s (pico CPU=${max_cpu}%, max Ready=${max_ready})."
        log_error "Diagnostico: a carga com LOAD_CONCURRENCY=${LOAD_CONCURRENCY} pode ter sido insuficiente para ultrapassar 70% de CPU neste hardware. Reexecute aumentando LOAD_CONCURRENCY (ex.: 20-30)."
        exit 1
    fi

    log_info "=== 4. Carga Encerrada — Aguardando Scale-Down para 2 Replicas Ready (timeout=${SCALEDOWN_TIMEOUT}s) ==="
    local scale_down_ok=false
    start_ts="$(date +%s)"

    while true; do
        sleep "${POLL_INTERVAL}"
        snap="$(get_hpa_and_ready_snapshot "${hpa_name}")"
        IFS='|' read -r cpu cur des ready <<< "${snap}"
        record_line "$(date -u +%Y-%m-%dT%H:%M:%SZ) | SCALE_DOWN | ${cpu}% | ${cur} | ${des} | ${ready}"

        if [ "${cur}" -eq 2 ] && [ "${des}" -eq 2 ] && [ "${ready}" -eq 2 ]; then
            scale_down_ok=true
            log_ok "Scale-down comprovado! current=${cur}, desired=${des}, ready=${ready}, CPU=${cpu}%."
            break
        fi

        now_ts="$(date +%s)"
        if [ $((now_ts - start_ts)) -ge "${SCALEDOWN_TIMEOUT}" ]; then
            log_error "Timeout (${SCALEDOWN_TIMEOUT}s) aguardando scale-down para 2 replicas Ready (atual: current=${cur}, desired=${des}, ready=${ready}, CPU=${cpu}%)."
            break
        fi
    done

    if [ "${scale_down_ok}" != "true" ]; then
        exit 1
    fi

    log_ok "Teste de HPA concluido com sucesso! Pico Ready=${max_ready} (CPU max ${max_cpu}%, HTTP_200=${ok_200}), retorno confirmado para 2 replicas Ready."
}

main "$@"
