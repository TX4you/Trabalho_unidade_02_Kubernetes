#!/usr/bin/env bash
# Verifica remotamente existencia, acesso publico anonimo, manifesto, digest e arquitetura das 3 imagens no Docker Hub.
# Isola completamente o DOCKER_CONFIG (sem credential helpers implicitos), nao baixa camadas completas e falha de forma segura.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

ANON_DOCKER_CONFIG=""

cleanup() {
    if [ -n "${ANON_DOCKER_CONFIG}" ] && [ -d "${ANON_DOCKER_CONFIG}" ]; then
        rm -rf "${ANON_DOCKER_CONFIG}"
    fi
}
trap cleanup EXIT

parse_manifest_info() {
    # Recebe JSON de `docker manifest inspect --verbose` via stdin e imprime: "<plat_ok>|<platforms>|<digest>"
    local target_os="${TARGET_PLATFORM%%/*}"
    local target_arch="${TARGET_PLATFORM#*/}"

    if has_cmd python3; then
        python3 - "${target_os}" "${target_arch}" <<'PY'
import json
import sys

target_os, target_arch = sys.argv[1], sys.argv[2]
raw = sys.stdin.read().strip()
try:
    data = json.loads(raw)
except Exception:
    print("INCONCLUSIVO|erro_parse|desconhecido")
    sys.exit(0)

entries = data if isinstance(data, list) else [data]
platforms = []
matched_digest = ""
first_digest = ""

for entry in entries:
    desc = entry.get("Descriptor") or {}
    digest = desc.get("digest") or entry.get("Ref") or ""
    if digest and not first_digest:
        first_digest = digest
    plat = desc.get("platform") or {}
    os_name = plat.get("os") or ""
    arch_name = plat.get("architecture") or ""
    if os_name and arch_name:
        label = f"{os_name}/{arch_name}"
        if label not in platforms:
            platforms.append(label)
        if os_name == target_os and arch_name == target_arch:
            matched_digest = digest or first_digest

if not platforms:
    print(f"INCONCLUSIVO|desconhecida|{first_digest or 'indisponivel'}")
elif matched_digest:
    print(f"OK|{','.join(platforms)}|{matched_digest}")
else:
    print(f"DIVERGENTE|{','.join(platforms)}|{first_digest or 'indisponivel'}")
PY
    elif has_cmd jq; then
        jq -r --arg tos "${target_os}" --arg tarch "${target_arch}" '
            (if type == "array" then . else [.] end) as $items |
            ($items | map(.Descriptor.platform | select(. != null) | "\(.os)/\(.architecture)") | unique) as $plats |
            ($items | map(select(.Descriptor.platform.os == $tos and .Descriptor.platform.architecture == $tarch) | .Descriptor.digest) | first // "") as $mdigest |
            ($items | map(.Descriptor.digest // empty) | first // "indisponivel") as $fdigest |
            (if ($plats | length) == 0 then "INCONCLUSIVO" elif $mdigest != "" then "OK" else "DIVERGENTE" end) + "|" +
            (if ($plats | length) > 0 then ($plats | join(",")) else "desconhecida" end) + "|" +
            (if $mdigest != "" then $mdigest else $fdigest end)
        '
    else
        echo "INCONCLUSIVO|parser_ausente|indisponivel"
    fi
}

classify_failure() {
    local err_text="$1"
    if printf '%s' "${err_text}" | grep -Eqi '(toomanyrequests|rate limit|429)'; then
        printf 'RATE_LIMIT'
    elif printf '%s' "${err_text}" | grep -Eqi '(timeout|no such host|temporary failure|connection refused|tls|i/o timeout|502|503|504)'; then
        printf 'REDE'
    elif printf '%s' "${err_text}" | grep -Eqi '(unauthorized|denied|authentication required|401|403)'; then
        printf 'AUTH_OU_PRIVADA'
    elif printf '%s' "${err_text}" | grep -Eqi '(no such manifest|manifest unknown|not found|404)'; then
        printf 'INEXISTENTE'
    else
        printf 'INCONCLUSIVA'
    fi
}

main() {
    require_cmd docker
    compute_image_refs

    if ! has_cmd python3 && ! has_cmd jq; then
        log_warn "Nem 'python3' nem 'jq' encontrados; a confirmacao de arquitetura falhara de forma segura (INCONCLUSIVO)."
    fi

    # Configuracao temporaria explicita sem auths e sem credential helpers do host.
    ANON_DOCKER_CONFIG="$(create_anon_docker_config)"

    local failures=0
    local rows=()
    local img

    log_info "Verificando manifestos remotos no Docker Hub (modo estritamente anonimo, plataforma ${TARGET_PLATFORM})..."

    for img in "${FRONTEND_IMAGE}" "${BACKEND_IMAGE}" "${POSTGRES_IMAGE}"; do
        local status_label="INCONCLUSIVA"
        local public_access="INCONCLUSIVO"
        local plat_status="N/A"
        local platforms="-"
        local digest="-"
        local anon_out=""

        if anon_out="$(DOCKER_CONFIG="${ANON_DOCKER_CONFIG}" docker manifest inspect --verbose "${img}" 2>&1)"; then
            status_label="EXISTE"
            public_access="SIM"
            local parsed
            parsed="$(printf '%s' "${anon_out}" | parse_manifest_info)"
            IFS='|' read -r plat_status platforms digest <<< "${parsed}"

            if [ "${plat_status}" = "OK" ]; then
                log_ok "${img}: publica, ${TARGET_PLATFORM} confirmada (${digest})."
            else
                log_error "${img}: publica, mas arquitetura '${platforms}' (${plat_status}) nao confirma '${TARGET_PLATFORM}'."
                failures=$((failures + 1))
            fi
        else
            local reason
            reason="$(classify_failure "${anon_out}")"
            if [ "${reason}" = "RATE_LIMIT" ] || [ "${reason}" = "REDE" ] || [ "${reason}" = "INCONCLUSIVA" ]; then
                status_label="INCONCLUSIVA(${reason})"
                public_access="INCONCLUSIVO"
                log_error "${img}: falha inconclusiva na consulta anonima (${reason}). Nao e possivel confirmar acesso publico."
            else
                # Tenta diferenciar imagem privada de imagem inexistente usando sessao local (se autenticada)
                local auth_out=""
                if auth_out="$(docker manifest inspect "${img}" 2>&1)"; then
                    status_label="PRIVADA"
                    public_access="NAO"
                    log_error "${img}: existe no Docker Hub, mas e PRIVADA (incompativel com instalacao anonima em cluster limpo)."
                else
                    local auth_reason
                    auth_reason="$(classify_failure "${auth_out}")"
                    if [ "${auth_reason}" = "INEXISTENTE" ] || [ "${reason}" = "INEXISTENTE" ]; then
                        status_label="INEXISTENTE"
                        public_access="NAO"
                        log_error "${img}: tag ou repositorio nao encontrado no Docker Hub."
                    else
                        status_label="INCONCLUSIVA(${auth_reason})"
                        public_access="INCONCLUSIVO"
                        log_error "${img}: consulta inconclusiva (${auth_reason}); verifique visibilidade publica, rede ou rate limit."
                    fi
                fi
            fi
            failures=$((failures + 1))
        fi

        rows+=("${img}|${status_label}|${public_access}|${platforms}|${digest}")
    done

    echo ""
    log_info "=== Resumo Consolidado da Verificacao Remota ==="
    printf '%-48s %-20s %-13s %-16s %s\n' "IMAGEM" "ESTADO" "PUBLICA" "PLATAFORMA" "DIGEST"
    local row r_img r_st r_pub r_plat r_dig
    for row in "${rows[@]}"; do
        IFS='|' read -r r_img r_st r_pub r_plat r_dig <<< "${row}"
        printf '%-48s %-20s %-13s %-16s %s\n' "${r_img}" "${r_st}" "${r_pub}" "${r_plat}" "${r_dig}"
    done

    echo ""
    if [ "${failures}" -gt 0 ]; then
        log_error "Verificacao falhou ou ficou inconclusiva para ${failures} imagem(ns). Corrija antes de instalar no K3D."
        exit 1
    fi

    log_ok "Todas as 3 imagens estao publicas e prontas para consumo anonimo no K3D (${TARGET_PLATFORM})."
}

main "$@"
