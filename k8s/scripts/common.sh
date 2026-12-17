#!/usr/bin/env bash
# Funcoes e parametros compartilhados pelos scripts operacionais de HOMOLOG.
# Este arquivo deve ser carregado via 'source', nao executado diretamente.

set -Eeuo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "${SCRIPT_DIR}/../.." && pwd)"

DOCKERHUB_USER="${DOCKERHUB_USER:-}"
IMAGE_TAG="${IMAGE_TAG:-2.0.0}"
TARGET_PLATFORM="${TARGET_PLATFORM:-linux/amd64}"
POSTGRES_SOURCE_IMAGE="${POSTGRES_SOURCE_IMAGE:-postgres:16-alpine}"

CLUSTER_NAME="${CLUSTER_NAME:-guess-game}"
KUBE_CONTEXT="${KUBE_CONTEXT:-k3d-${CLUSTER_NAME}}"
HELM_RELEASE="${HELM_RELEASE:-guess-game}"
KUBE_NAMESPACE="${KUBE_NAMESPACE:-guess-game}"
CHART_PATH="${PROJECT_ROOT}/k8s/charts/guess-game"
K3D_CONFIG_PATH="${PROJECT_ROOT}/k8s/k3d-config.yaml"
FRONTEND_URL="${FRONTEND_URL:-http://127.0.0.1:8080}"

FRONTEND_REPO_NAME="guess-game-frontend"
BACKEND_REPO_NAME="guess-game-backend"
POSTGRES_REPO_NAME="guess-game-postgres"

FRONTEND_IMAGE=""
BACKEND_IMAGE=""
POSTGRES_IMAGE=""

log_info() {
    printf '[INFO] %s\n' "$*"
}

log_ok() {
    printf '[OK]   %s\n' "$*"
}

log_warn() {
    printf '[WARN] %s\n' "$*" >&2
}

log_error() {
    printf '[ERRO] %s\n' "$*" >&2
}

die() {
    log_error "$*"
    exit 1
}

on_error() {
    local exit_code="$1"
    local line_no="$2"
    local failed_cmd="$3"
    log_error "Falha (codigo ${exit_code}) na linha ${line_no}: ${failed_cmd}"
}

setup_error_trap() {
    trap 'on_error "$?" "${LINENO}" "${BASH_COMMAND}"' ERR
}

has_cmd() {
    command -v "$1" >/dev/null 2>&1
}

require_cmd() {
    local cmd="$1"
    if ! has_cmd "$cmd"; then
        die "Comando obrigatorio nao encontrado: ${cmd}"
    fi
}

require_docker_daemon() {
    require_cmd docker
    if ! docker info >/dev/null 2>&1; then
        die "Docker daemon inacessivel. Verifique se o servico Docker esta em execucao e se o usuario possui permissao."
    fi
}

validate_dockerhub_user() {
    if [ -z "${DOCKERHUB_USER}" ]; then
        die "Variavel obrigatoria DOCKERHUB_USER nao definida. Exemplo: DOCKERHUB_USER=SEU_USUARIO_DOCKERHUB $0"
    fi

    case "${DOCKERHUB_USER}" in
        CHANGE_ME_DOCKERHUB_USER|*placeholder*|*PLACEHOLDER*|*seu_usuario*|*SEU_USUARIO*|*your_user*|*\<*|*\>*)
            die "DOCKERHUB_USER contem valor placeholder invalido ('${DOCKERHUB_USER}'). Informe seu usuario real do Docker Hub."
            ;;
    esac

    if ! printf '%s' "${DOCKERHUB_USER}" | grep -Eq '^[a-z0-9][a-z0-9_-]{2,29}$'; then
        die "DOCKERHUB_USER invalido ('${DOCKERHUB_USER}'). Use apenas letras minusculas, numeros, '-' ou '_' (3 a 30 caracteres)."
    fi
}

read_chart_dockerhub_user() {
    local values_file="${CHART_PATH}/values.yaml"
    if [ ! -f "${values_file}" ]; then
        return 0
    fi
    awk '
        /^global:/ { in_global=1; next }
        in_global && /^[^[:space:]]/ { in_global=0; in_img=0 }
        in_global && /^[[:space:]]+image:/ { in_img=1; next }
        in_img && /^[[:space:]]+namespace:/ {
            val=$2
            gsub(/["'\'']/, "", val)
            print val
            exit
        }
    ' "${values_file}"
}

resolve_dockerhub_user_from_env_or_chart() {
    if [ -z "${DOCKERHUB_USER}" ]; then
        DOCKERHUB_USER="$(read_chart_dockerhub_user)"
    fi
    validate_dockerhub_user
}

validate_image_tag() {
    if [ -z "${IMAGE_TAG}" ]; then
        die "IMAGE_TAG nao pode ser vazia."
    fi

    if [ "${IMAGE_TAG}" = "latest" ]; then
        die "IMAGE_TAG='latest' nao e permitida. Utilize uma tag versionada explicita (padrao: 2.0.0)."
    fi

    if ! printf '%s' "${IMAGE_TAG}" | grep -Eq '^[A-Za-z0-9_][A-Za-z0-9._-]{0,127}$'; then
        die "IMAGE_TAG invalida ('${IMAGE_TAG}')."
    fi
}

validate_target_platform() {
    if [ -z "${TARGET_PLATFORM}" ]; then
        die "TARGET_PLATFORM nao pode ser vazia."
    fi

    if ! printf '%s' "${TARGET_PLATFORM}" | grep -Eq '^[a-z0-9]+/[a-z0-9]+(/[a-z0-9]+)?$'; then
        die "TARGET_PLATFORM invalida ('${TARGET_PLATFORM}'). Exemplo esperado: linux/amd64."
    fi

    if [ "${TARGET_PLATFORM}" != "linux/amd64" ]; then
        log_warn "TARGET_PLATFORM='${TARGET_PLATFORM}' difere do padrao esperado 'linux/amd64' (OVA do curso)."
    fi
}

compute_image_refs() {
    validate_dockerhub_user
    validate_image_tag
    validate_target_platform

    FRONTEND_IMAGE="${DOCKERHUB_USER}/${FRONTEND_REPO_NAME}:${IMAGE_TAG}"
    BACKEND_IMAGE="${DOCKERHUB_USER}/${BACKEND_REPO_NAME}:${IMAGE_TAG}"
    POSTGRES_IMAGE="${DOCKERHUB_USER}/${POSTGRES_REPO_NAME}:${IMAGE_TAG}"
}

extract_semver() {
    printf '%s' "$1" | grep -Eo '[0-9]+\.[0-9]+\.[0-9]+' | head -n 1 || true
}

version_ge() {
    local current="$1"
    local required="$2"
    if [ -z "${current}" ] || [ -z "${required}" ]; then
        return 1
    fi
    [ "$(printf '%s\n%s\n' "${required}" "${current}" | sort -V | head -n 1)" = "${required}" ]
}

release_fullname() {
    if [[ "${HELM_RELEASE}" == *"guess-game"* ]]; then
        printf '%s' "${HELM_RELEASE}"
    else
        printf '%s-guess-game' "${HELM_RELEASE}"
    fi
}

kctl() {
    kubectl --context "${KUBE_CONTEXT}" "$@"
}

hctl() {
    helm --kube-context "${KUBE_CONTEXT}" "$@"
}

validate_target_consistency() {
    # Garante combinacao consistente entre CLUSTER_NAME, KUBE_CONTEXT, KUBE_NAMESPACE e HELM_RELEASE.
    [ -n "${CLUSTER_NAME}" ] || die "CLUSTER_NAME nao pode ser vazio."
    [ -n "${KUBE_NAMESPACE}" ] || die "KUBE_NAMESPACE nao pode ser vazio."
    [ -n "${HELM_RELEASE}" ] || die "HELM_RELEASE nao pode ser vazio."

    local expected_ctx="k3d-${CLUSTER_NAME}"
    if [ "${KUBE_CONTEXT}" != "${expected_ctx}" ]; then
        die "Inconsistencia detectada: KUBE_CONTEXT='${KUBE_CONTEXT}' nao corresponde a CLUSTER_NAME='${CLUSTER_NAME}' (esperado '${expected_ctx}')."
    fi

    case "${KUBE_NAMESPACE}" in
        kube-system|kube-public|kube-node-lease|default)
            die "Namespace '${KUBE_NAMESPACE}' nao e permitido para operacoes do projeto guess-game. Utilize um namespace dedicado (padrao: guess-game)."
            ;;
    esac
}

require_kube_context() {
    require_cmd kubectl
    validate_target_consistency

    if ! kubectl config get-contexts -o name 2>/dev/null | grep -Fxq "${KUBE_CONTEXT}"; then
        die "Contexto Kubernetes '${KUBE_CONTEXT}' nao encontrado. Execute k8s/scripts/setup-cluster.sh primeiro."
    fi
    if ! kctl cluster-info >/dev/null 2>&1; then
        die "Cluster Kubernetes do contexto '${KUBE_CONTEXT}' inacessivel."
    fi

    # Confirma identidade efetiva do cluster K3D (node esperado k3d-<CLUSTER_NAME>-server-0)
    local expected_node="k3d-${CLUSTER_NAME}-server-0"
    if ! kctl get node "${expected_node}" >/dev/null 2>&1; then
        die "Identidade do cluster divergente no contexto '${KUBE_CONTEXT}': node esperado '${expected_node}' nao encontrado."
    fi
}

verify_release_identity() {
    # Garante que o release alvo pertence efetivamente ao chart guess-game antes de operacoes modificadoras/destrutivas.
    require_cmd helm
    local chart_col
    chart_col="$(hctl -n "${KUBE_NAMESPACE}" list --filter "^${HELM_RELEASE}$" --no-headers 2>/dev/null | awk '{print $9}' | head -n 1 || true)"
    if [ -z "${chart_col}" ]; then
        die "Release Helm '${HELM_RELEASE}' nao encontrado no namespace '${KUBE_NAMESPACE}' (contexto '${KUBE_CONTEXT}')."
    fi
    if [[ "${chart_col}" != guess-game-* ]]; then
        die "Release '${HELM_RELEASE}' em '${KUBE_NAMESPACE}' pertence ao chart '${chart_col}', nao ao projeto 'guess-game'. Operacao abortada por seguranca."
    fi
}

create_anon_docker_config() {
    local tmp_dir
    tmp_dir="$(mktemp -d)"
    # Configuracao explicita sem auths e sem credential helpers implicitos do sistema.
    printf '{"auths":{},"credsStore":"","credHelpers":{}}\n' > "${tmp_dir}/config.json"
    printf '%s' "${tmp_dir}"
}

check_port_8080_free() {
    if has_cmd ss; then
        if ss -ltn '( sport = :8080 )' 2>/dev/null | tail -n +2 | grep -q .; then
            return 1
        fi
        return 0
    elif has_cmd lsof; then
        if lsof -iTCP:8080 -sTCP:LISTEN >/dev/null 2>&1; then
            return 1
        fi
        return 0
    fi
    log_warn "Nem 'ss' nem 'lsof' disponiveis; verificacao da porta 8080 inconclusiva."
    return 0
}
