#!/usr/bin/env bash
# Publica no Docker Hub as imagens locais ja construidas.
# Suporta retomada parcial via PUSH_TARGETS (all ou lista separada por virgula: frontend,backend,postgres).
# Nunca solicita senha diretamente, nunca exibe credenciais e nao reconstroi imagens.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

ALLOW_OVERWRITE="${ALLOW_OVERWRITE:-false}"
PUSH_TARGETS="${PUSH_TARGETS:-all}"
SELECTED_IMAGES=()

resolve_selected_images() {
    if [ "${PUSH_TARGETS}" = "all" ]; then
        SELECTED_IMAGES=("${FRONTEND_IMAGE}" "${BACKEND_IMAGE}" "${POSTGRES_IMAGE}")
        return 0
    fi

    local IFS=','
    local item
    for item in ${PUSH_TARGETS}; do
        case "${item}" in
            frontend) SELECTED_IMAGES+=("${FRONTEND_IMAGE}") ;;
            backend)  SELECTED_IMAGES+=("${BACKEND_IMAGE}") ;;
            postgres) SELECTED_IMAGES+=("${POSTGRES_IMAGE}") ;;
            *)
                die "Valor invalido em PUSH_TARGETS: '${item}'. Use 'all' ou combinacao de frontend,backend,postgres."
                ;;
        esac
    done

    if [ "${#SELECTED_IMAGES[@]}" -eq 0 ]; then
        die "Nenhuma imagem selecionada em PUSH_TARGETS."
    fi
}

check_local_images() {
    local img actual_platform
    for img in "${SELECTED_IMAGES[@]}"; do
        if ! docker image inspect "${img}" >/dev/null 2>&1; then
            die "Imagem local nao encontrada: ${img}. Execute k8s/scripts/build-images.sh antes de publicar."
        fi
        actual_platform="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${img}")"
        if [ "${actual_platform}" != "${TARGET_PLATFORM}" ]; then
            die "Arquitetura local divergente para ${img}: esperado '${TARGET_PLATFORM}', obtido '${actual_platform}'."
        fi
    done
    log_ok "Imagens locais selecionadas validadas com plataforma ${TARGET_PLATFORM}."
}

check_docker_auth_hint() {
    local docker_cfg="${HOME}/.docker/config.json"
    if [ ! -f "${docker_cfg}" ] || ! grep -Eq '"(auths|credsStore|credHelpers)"' "${docker_cfg}" 2>/dev/null; then
        log_warn "Autenticacao Docker Hub nao detectada em ${docker_cfg}."
        log_warn "Antes de prosseguir, autentique manualmente em seu terminal com: docker login"
    else
        log_info "Configuracao Docker encontrada. Certifique-se de estar autenticado como '${DOCKERHUB_USER}' (via 'docker login')."
    fi
}

check_remote_overwrite() {
    local existing_remote=()
    local inconclusive_remote=()
    local img out

    log_info "Verificando existencia previa das tags selecionadas no Docker Hub..."
    for img in "${SELECTED_IMAGES[@]}"; do
        if out="$(docker manifest inspect "${img}" 2>&1)"; then
            existing_remote+=("${img}")
        else
            if printf '%s' "${out}" | grep -Eqi '(no such manifest|manifest unknown|not found|404)'; then
                log_ok "Tag remota ainda nao existe: ${img}"
            else
                inconclusive_remote+=("${img}")
                log_warn "Consulta remota inconclusiva para ${img} (rede, autenticacao ou rate limit)."
            fi
        fi
    done

    if [ "${#existing_remote[@]}" -gt 0 ]; then
        log_warn "As seguintes tags ja existem remotamente no Docker Hub:"
        for img in "${existing_remote[@]}"; do
            printf '       - %s\n' "${img}" >&2
        done
        if [ "${ALLOW_OVERWRITE}" != "true" ]; then
            die "Publicacao abortada para evitar sobrescrita. Altere IMAGE_TAG, use PUSH_TARGETS para retomar apenas pendentes ou autorize com ALLOW_OVERWRITE=true."
        fi
        log_warn "ALLOW_OVERWRITE=true informado; sobrescrita explicitamente autorizada."
    fi

    if [ "${#inconclusive_remote[@]}" -gt 0 ] && [ "${ALLOW_OVERWRITE}" != "true" ]; then
        die "Consulta remota inconclusiva impediu confirmar ausencia de sobrescrita. Verifique rede/login ou autorize explicitamente com ALLOW_OVERWRITE=true."
    fi
}

main() {
    require_docker_daemon
    compute_image_refs
    resolve_selected_images
    check_local_images
    check_docker_auth_hint
    check_remote_overwrite

    echo ""
    log_info "=== Plano de Publicacao no Docker Hub (PUSH_TARGETS=${PUSH_TARGETS}) ==="
    local idx=1
    local img
    for img in "${SELECTED_IMAGES[@]}"; do
        printf '  %d. %s  ->  docker.io/%s\n' "${idx}" "${img}" "${img}"
        idx=$((idx + 1))
    done
    echo ""
    log_info "Certifique-se de que os repositorios no Docker Hub estejam configurados como PUBLICOS:"
    log_info "  https://hub.docker.com/repositories/${DOCKERHUB_USER}"
    echo ""

    local confirm=""
    read -r -p "Digite 'PUBLICAR' para confirmar o envio: " confirm
    if [ "${confirm}" != "PUBLICAR" ]; then
        die "Publicacao cancelada pelo usuario."
    fi

    local pushed=()
    for img in "${SELECTED_IMAGES[@]}"; do
        log_info "Publicando ${img}..."
        if docker push "${img}"; then
            pushed+=("${img}")
            log_ok "Publicada: ${img}"
        else
            log_error "Falha ao publicar: ${img}"
            if [ "${#pushed[@]}" -gt 0 ]; then
                log_warn "Publicacao parcial — imagens ja enviadas antes da falha:"
                local done_img
                for done_img in "${pushed[@]}"; do
                    printf '       - %s\n' "${done_img}" >&2
                done
                log_info "Para retomar apenas as pendentes sem sobrescrever as ja enviadas, execute com PUSH_TARGETS=..."
            else
                log_info "Nenhuma imagem foi publicada antes da falha."
            fi
            log_info "Verifique autenticacao ('docker login') e permissoes no namespace '${DOCKERHUB_USER}'."
            exit 1
        fi
    done

    echo ""
    log_ok "Publicacao concluida com sucesso para todas as imagens selecionadas (${DOCKERHUB_USER}, tag ${IMAGE_TAG})."
    log_info "Proximo passo recomendado: DOCKERHUB_USER=${DOCKERHUB_USER} IMAGE_TAG=${IMAGE_TAG} k8s/scripts/verify-images.sh"
}

main "$@"
