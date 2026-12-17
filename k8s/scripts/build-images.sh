#!/usr/bin/env bash
# Constroi localmente as imagens backend e frontend e retagueia PostgreSQL para o Docker Hub do aluno.
# Nao publica imagens, nao remove imagens existentes, nao executa containers nem testes.

set -Eeuo pipefail

# shellcheck source=common.sh
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/common.sh"
setup_error_trap

verify_local_image() {
    local img="$1"
    if ! docker image inspect "${img}" >/dev/null 2>&1; then
        die "Imagem local esperada nao encontrada apos build/tag: ${img}"
    fi

    local actual_platform
    actual_platform="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${img}")"
    if [ "${actual_platform}" != "${TARGET_PLATFORM}" ]; then
        die "Arquitetura divergente para ${img}: esperado '${TARGET_PLATFORM}', obtido '${actual_platform}'."
    fi
}

print_summary() {
    log_info "=== Resumo das Imagens Locais ==="
    printf '%-52s %-15s %-14s %-12s\n' "IMAGEM" "ID" "PLATAFORMA" "TAMANHO"
    local img img_id img_plat img_size
    for img in "${FRONTEND_IMAGE}" "${BACKEND_IMAGE}" "${POSTGRES_IMAGE}"; do
        img_id="$(docker image inspect --format '{{.Id}}' "${img}" | sed 's/^sha256://' | cut -c1-12)"
        img_plat="$(docker image inspect --format '{{.Os}}/{{.Architecture}}' "${img}")"
        img_size="$(docker image inspect --format '{{.Size}}' "${img}" | awk '{ printf "%.1fMB", $1/1048576 }')"
        printf '%-52s %-15s %-14s %-12s\n' "${img}" "${img_id}" "${img_plat}" "${img_size}"
    done
}

main() {
    require_docker_daemon
    compute_image_refs

    [ -f "${PROJECT_ROOT}/Dockerfile" ] || die "Dockerfile do backend nao encontrado em ${PROJECT_ROOT}/Dockerfile"
    [ -f "${PROJECT_ROOT}/frontend/Dockerfile" ] || die "Dockerfile do frontend nao encontrado em ${PROJECT_ROOT}/frontend/Dockerfile"
    [ -f "${PROJECT_ROOT}/frontend/nginx.conf.template" ] || die "Template NGINX ausente em ${PROJECT_ROOT}/frontend/nginx.conf.template"
    [ -f "${PROJECT_ROOT}/frontend/15-set-resolver.sh" ] || die "Script resolver ausente em ${PROJECT_ROOT}/frontend/15-set-resolver.sh"

    log_info "Raiz do projeto: ${PROJECT_ROOT}"
    log_info "Plataforma alvo: ${TARGET_PLATFORM} | Tag: ${IMAGE_TAG}"

    log_info "1/3 Construindo imagem do backend: ${BACKEND_IMAGE}"
    DOCKER_BUILDKIT=1 docker build \
        --platform "${TARGET_PLATFORM}" \
        -f "${PROJECT_ROOT}/Dockerfile" \
        -t "${BACKEND_IMAGE}" \
        "${PROJECT_ROOT}"

    log_info "2/3 Construindo imagem do frontend (REACT_APP_BACKEND_URL=/api): ${FRONTEND_IMAGE}"
    DOCKER_BUILDKIT=1 docker build \
        --platform "${TARGET_PLATFORM}" \
        --build-arg REACT_APP_BACKEND_URL=/api \
        -f "${PROJECT_ROOT}/frontend/Dockerfile" \
        -t "${FRONTEND_IMAGE}" \
        "${PROJECT_ROOT}/frontend"

    log_info "3/3 Obtendo e retagueando imagem oficial do PostgreSQL (${POSTGRES_SOURCE_IMAGE} -> ${POSTGRES_IMAGE})"
    docker pull --platform "${TARGET_PLATFORM}" "${POSTGRES_SOURCE_IMAGE}"
    local pg_source_digest
    pg_source_digest="$(docker image inspect --format '{{if .RepoDigests}}{{index .RepoDigests 0}}{{else}}{{.Id}}{{end}}' "${POSTGRES_SOURCE_IMAGE}")"
    log_info "Digest da imagem oficial PostgreSQL de origem: ${pg_source_digest}"
    docker tag "${POSTGRES_SOURCE_IMAGE}" "${POSTGRES_IMAGE}"

    log_info "Validando existencia, tags e arquitetura (${TARGET_PLATFORM}) das 3 imagens locais..."
    verify_local_image "${FRONTEND_IMAGE}"
    verify_local_image "${BACKEND_IMAGE}"
    verify_local_image "${POSTGRES_IMAGE}"

    print_summary
    log_ok "Build e tag concluidos com sucesso. Nenhuma imagem foi publicada."
}

main "$@"

