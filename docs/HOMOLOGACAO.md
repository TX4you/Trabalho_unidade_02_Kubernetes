# Roteiro de Homologação — Máquina HOMOLOG

Este documento orienta a execução manual, controlada e faseada na **máquina HOMOLOG**. **Não execute todas as fases em um único comando**; avance somente após cumprir a condição de saída de cada etapa.

### Convenção de Logs por Execução

Antes de iniciar uma sessão de homologação, defina variáveis de sessão no terminal da máquina HOMOLOG (substituindo `SEU_USUARIO_DOCKERHUB` pelo seu usuário real no Docker Hub):

```bash
set -o pipefail
export DOCKERHUB_USER=SEU_USUARIO_DOCKERHUB
export IMAGE_TAG=2.0.0
export RUN_ID="$(date -u +%Y%m%d-%H%M%SZ)"
export LOG_DIR="docs/evidencias/raw/logs-${RUN_ID}"
mkdir -p "${LOG_DIR}"
```

---

## HOM 00 — Diagnóstico do Ambiente

- **Objetivo:** Confirmar SO, arquitetura, recursos, versões de Docker/K3D/kubectl/Helm, porta TCP `8080` e integridade dos arquivos.
- **Pré-requisitos:** Projeto transferido para HOMOLOG; Docker daemon ativo.
- **Comandos reais:**
  ```bash
  set -o pipefail
  ./k8s/scripts/check-environment.sh 2>&1 | tee "${LOG_DIR}/hom00-check-env.log"
  ```
- **Resultado esperado:** Saída `0`, zero falhas obrigatórias, porta `8080` livre e versões registradas.
- **Critérios de aceite:** Todas as dependências obrigatórias (`docker`, `k3d`, `kubectl`, `helm >= 3.0.0`) e arquivos do projeto validados.
- **Evidências necessárias:** `${LOG_DIR}/hom00-check-env.log` (incluindo versão exata do `k3d` para confirmar suporte a `v1alpha5`).
- **Tratamento de falhas:** Liberar porta `8080` ou corrigir permissões do Docker daemon antes de prosseguir; anotar se `k3d < 5.5.0`.
- **Condição para avançar:** `check-environment.sh` finalizado com código `0`.

---

## HOM 01 — Build das Imagens (`linux/amd64`, tag `2.0.0`)

- **Objetivo:** Construir localmente `backend` e `frontend` (`REACT_APP_BACKEND_URL=/api`) e retaguear `postgres:16-alpine` sem reconstrução.
- **Pré-requisitos:** HOM 00 aprovada; `DOCKERHUB_USER` válido definido.
- **Comandos reais:**
  ```bash
  set -o pipefail
  ./k8s/scripts/build-images.sh 2>&1 | tee "${LOG_DIR}/hom01-build.log"
  ```
- **Resultado esperado:** Três imagens locais com plataforma `linux/amd64`, tag `2.0.0`, digest oficial do PostgreSQL registrado e tabela resumo exibida.
- **Critérios de aceite:** Código de saída `0`; arquitetura `linux/amd64` confirmada nas 3 imagens.
- **Evidências necessárias:** `${LOG_DIR}/hom01-build.log` (nomes, IDs, tamanhos e digest de origem do PostgreSQL).
- **Tratamento de falhas:** Em host ARM64, verificar emulação QEMU/BuildKit; corrigir erro de build em DEV se necessário.
- **Condição para avançar:** As 3 imagens locais validadas com `linux/amd64`.

---

## HOM 02 — Publicação e Verificação Anônima no Docker Hub

- **Objetivo:** Publicar as 3 imagens no Docker Hub do aluno como **públicas** e comprovar acesso anônimo e arquitetura `linux/amd64`.
- **Pré-requisitos:** HOM 01 aprovada; conta Docker Hub ativa; repositórios configurados como públicos.
- **Comandos reais:**
  ```bash
  # 1. Autenticação manual interativa (não redirecionar para log)
  docker login

  # 2. Publicação confirmada (exigirá digitar PUBLICAR)
  set -o pipefail
  ./k8s/scripts/push-images.sh 2>&1 | tee "${LOG_DIR}/hom02-push.log"

  # 3. Verificação remota estritamente anônima
  ./k8s/scripts/verify-images.sh 2>&1 | tee "${LOG_DIR}/hom02-verify.log"
  ```
- **Resultado esperado:** Push concluído para as 3 imagens; `verify-images.sh` reporta `ESTADO=EXISTE`, `PUBLICA=SIM`, `PLATAFORMA=linux/amd64` e digests para todas.
- **Critérios de aceite:** Código `0` em ambos os scripts; nenhuma imagem privada ou inconclusiva.
- **Evidências necessárias:** `${LOG_DIR}/hom02-push.log` e `${LOG_DIR}/hom02-verify.log`.
- **Tratamento de falhas:** Em falha parcial de push, retomar apenas pendentes com `PUSH_TARGETS=backend,postgres ./k8s/scripts/push-images.sh`; se marcada como `PRIVADA`, alterar visibilidade para Public no Docker Hub.
- **Condição para avançar:** `verify-images.sh` aprovado para as 3 imagens.

---

## HOM 03 — Provisionamento do Cluster K3D

- **Objetivo:** Criar cluster K3D `guess-game` (1 server, 0 agents, `127.0.0.1:8080:30080`, sem Traefik) e confirmar CoreDNS, Metrics Server e `local-path`.
- **Pré-requisitos:** HOM 02 aprovada; porta `8080` livre; nenhum cluster `guess-game` preexistente.
- **Comandos reais:**
  ```bash
  set -o pipefail
  ./k8s/scripts/setup-cluster.sh 2>&1 | tee "${LOG_DIR}/hom03-cluster.log"
  ```
- **Resultado esperado:** Contexto `k3d-guess-game` ativo, Node `Ready`, CoreDNS/Metrics Server/Local Path Provisioner disponíveis e Traefik ausente.
- **Critérios de aceite:** Código `0`; StorageClass `local-path` presente.
- **Evidências necessárias:** `${LOG_DIR}/hom03-cluster.log`.
- **Tratamento de falhas:** Se `k3d < 5.5.0`, confirmar fallback CLI oferecido pelo script; se já existir cluster antigo, avaliar limpeza via `cleanup.sh --delete-cluster`.
- **Condição para avançar:** Cluster `guess-game` totalmente pronto.

---

## HOM 04 — Instalação via Helm

- **Objetivo:** Validar Chart (`helm lint`/`helm template`) e instalar release `guess-game` no namespace `guess-game` consumindo apenas imagens públicas do Docker Hub.
- **Pré-requisitos:** HOM 03 aprovada; imagens públicas confirmadas.
- **Comandos reais:**
  ```bash
  set -o pipefail
  ./k8s/scripts/deploy.sh 2>&1 | tee "${LOG_DIR}/hom04-deploy.log"
  ```
- **Resultado esperado:** `verify-images.sh`, `helm lint`, `helm template` e `helm upgrade --install` concluídos; todos os Pods `Running`/`Ready`, PVC `Bound`, HPA e 3 NetworkPolicies ativos.
- **Critérios de aceite:** Código `0`; URL `http://127.0.0.1:8080` exibida sem exposição de Secrets no log.
- **Evidências necessárias:** `${LOG_DIR}/hom04-deploy.log`.
- **Tratamento de falhas:** Inspecionar `kubectl --context k3d-guess-game -n guess-game describe pod` e logs de `wait-for-postgres`.
- **Condição para avançar:** Todos os workloads disponíveis e saudáveis.

---

## HOM 05 — Validação Funcional e NetworkPolicy

- **Objetivo:** Comprovar SPA, healthchecks, criação/adivinhação/404, PVC, métricas HPA e isolamento de rede (`NetworkPolicy`).
- **Pré-requisitos:** HOM 04 aprovada.
- **Comandos reais:**
  ```bash
  set -o pipefail
  ./k8s/scripts/validate.sh 2>&1 | tee "${LOG_DIR}/hom05-validate.log"
  ./k8s/scripts/test-network-policy.sh 2>&1 | tee "${LOG_DIR}/hom05-netpol.log"
  ```
- **Resultado esperado:** Todos os endpoints HTTP validados em código e payload; controles positivos e DNS aprovados; conexões indevidas bloqueadas e Pod temporário `netpol-diag-tmp` removido.
- **Critérios de aceite:** Código `0` em ambos os scripts.
- **Evidências necessárias:** `${LOG_DIR}/hom05-validate.log` e `${LOG_DIR}/hom05-netpol.log`.
- **Tratamento de falhas:** Conferir labels do CoreDNS em `kube-system` caso haja falha de DNS sob NetworkPolicy.
- **Condição para avançar:** Validação funcional e NetworkPolicies 100% aprovadas.

---

## HOM 06 — Persistência e Resiliência

- **Objetivo:** Comprovar preservação de dados no PVC após exclusão controlada do Pod PostgreSQL e recuperação automática do backend sem reinício manual.
- **Pré-requisitos:** HOM 05 aprovada.
- **Comandos reais:**
  ```bash
  set -o pipefail
  ./k8s/scripts/test-persistence.sh 2>&1 | tee "${LOG_DIR}/hom06-persistence.log"
  ```
  *(O script solicitará digitar `CONFIRMAR` antes de excluir `pod/guess-game-postgres-0`.)*
- **Resultado esperado:** Jogo criado antes da falha permanece acessível após recriação do Pod; UID/PV do PVC inalterados; `/health/live` permanece `200` e `/health/ready` alterna `503 -> 200` automaticamente.
- **Critérios de aceite:** Código `0`; nenhuma perda de dado e sem reinício manual do backend.
- **Evidências necessárias:** `${LOG_DIR}/hom06-persistence.log`.
- **Tratamento de falhas:** Verificar `kubectl --context k3d-guess-game -n guess-game describe pvc` e logs do backend.
- **Condição para avançar:** Persistência e autorrecuperação comprovadas.

---

## HOM 07 — Comprovação Real do HPA

- **Objetivo:** Demonstrar scale-up (`> 2` réplicas) sob carga HTTP real via frontend e scale-down de volta para `2` réplicas após cessar a carga.
- **Pré-requisitos:** HOM 06 aprovada; Metrics Server operacional.
- **Comandos reais:**
  ```bash
  set -o pipefail
  HPA_LOG_FILE="${LOG_DIR}/hom07-hpa-history.log" \
    ./k8s/scripts/test-hpa.sh 2>&1 | tee "${LOG_DIR}/hom07-hpa.log"
  ```
- **Resultado esperado:** Estado inicial `2` réplicas; durante carga, CPU ultrapassa `70%` e réplicas sobem para `3..5`; após encerramento automático da carga, réplicas retornam para `2`.
- **Critérios de aceite:** Código `0`; scale-up e scale-down efetivamente registrados com timestamps UTC.
- **Evidências necessárias:** `${LOG_DIR}/hom07-hpa.log` e `${LOG_DIR}/hom07-hpa-history.log`.
- **Tratamento de falhas:** Se a carga com `LOAD_CONCURRENCY=12` for insuficiente no hardware, reexecutar aumentando `LOAD_CONCURRENCY` (ex.: `20` a `30`, respeitando o limite máximo de `40`).
- **Condição para avançar:** Scale-up e scale-down comprovados.

---

## HOM 08 — Instalação em Cluster Limpo Seguindo Exclusivamente o README

- **Objetivo:** Reproduzir a experiência exata do professor: cluster limpo, sem `docker login`, sem build local, seguindo apenas o `README.md` (critério que evita limite de nota em 70%).
- **Pré-requisitos:** HOM 07 aprovada; `values.yaml` atualizado com o username definitivo do Docker Hub (após fechamento DEV 08).
- **Comandos reais:**
  ```bash
  # 1. Remover cluster anterior com confirmação explícita
  ./k8s/scripts/cleanup.sh --delete-cluster

  # 2. Executar literalmente os passos da Seção 2 do README.md
  set -o pipefail
  ./k8s/scripts/setup-cluster.sh 2>&1 | tee "${LOG_DIR}/hom08-clean-cluster.log"
  ./k8s/scripts/deploy.sh 2>&1 | tee "${LOG_DIR}/hom08-clean-deploy.log"
  ./k8s/scripts/validate.sh 2>&1 | tee "${LOG_DIR}/hom08-clean-validate.log"
  ```
- **Resultado esperado:** Instalação limpa sem correções manuais, frontend acessível em `http://127.0.0.1:8080` e `validate.sh` aprovado.
- **Critérios de aceite:** Execução fiel ao `README.md` com código `0` em todas as etapas.
- **Evidências necessárias:** `${LOG_DIR}/hom08-clean-*.log`.
- **Tratamento de falhas:** Qualquer erro encontrado deve ser corrigido em DEV e revalidado integralmente em cluster limpo.
- **Condição para avançar:** Instalação limpa pelo README 100% reproduzível.

---

## HOM 09 — Consolidação de Evidências (Somente Leitura)

- **Objetivo:** Reunir estado real do cluster e anexar os logs reais das fases anteriores em `docs/evidencias/raw/${RUN_ID}/` sem executar testes nem coletar Secrets.
- **Pré-requisitos:** HOM 08 aprovada.
- **Comandos reais:**
  ```bash
  BUILD_LOG_FILE="${LOG_DIR}/hom01-build.log" \
  VERIFY_LOG_FILE="${LOG_DIR}/hom02-verify.log" \
  VALIDATE_LOG_FILE="${LOG_DIR}/hom05-validate.log" \
  NETPOL_LOG_FILE="${LOG_DIR}/hom05-netpol.log" \
  PERSISTENCE_LOG_FILE="${LOG_DIR}/hom06-persistence.log" \
  HPA_LOG_FILE="${LOG_DIR}/hom07-hpa-history.log" \
    ./k8s/scripts/collect-evidence.sh
  ```
- **Resultado esperado:** Diretório `docs/evidencias/raw/${RUN_ID}/` preenchido com `00-RESUMO-COLETA.txt` (`STATUS: COMPLETA`) e arquivos `01-ambiente.txt` a `14-hom07-hpa-history.txt`, sem credenciais ou Secrets.
- **Critérios de aceite:** Código `0` (todas as evidências presentes, zero pendentes); inspeção visual confirma ausência de senhas/tokens. Evidências selecionadas e sanitizadas podem ser copiadas manualmente para `docs/evidencias/entrega/` (versionável).
- **Evidências necessárias:** Pasta `docs/evidencias/raw/${RUN_ID}/` (brutas, ignoradas pelo Git) e, opcionalmente, resumo sanitizado em `docs/evidencias/entrega/`.
- **Tratamento de falhas:** Se o script sair com código `1` (`INCOMPLETA`), verificar no `00-RESUMO-COLETA.txt` qual fase ficou pendente e informar o arquivo correspondente.
- **Condição para avançar:** Evidências completas e auditadas.

---

## FINAL — Auditoria e Publicação no Novo Repositório Git

- **Objetivo:** Verificar limpeza do diretório (sem `.env`, sem relatórios internos, sem credenciais), inicializar o novo repositório Git e publicar a entrega.
- **Pré-requisitos:** Todas as fases HOM 00–09 aprovadas e autorização explícita do aluno.
- **Comandos reais:**
  ```bash
  git init -b main
  git status
  # Conferir que .env, Enunciado.txt, docs/relatorios/, docs/TRANSFERENCIA_DEV_HOMOLOG.md e .idea/ NÃO aparecem para commit
  git add .
  git commit -m "feat: entrega trabalho unidade 02 kubernetes (k3d + helm + hpa)"
  git remote add origin URL_NOVO_REPOSITORIO_GIT
  git push -u origin main
  ```
- **Resultado esperado:** Novo repositório Git limpo, com todos os artefatos Kubernetes em `/k8s` e `README.md` validado.
- **Critérios de aceite:** Clone limpo + execução pelo `README.md` funcionando sem correções.
- **Evidências necessárias:** Link do repositório Git e histórico de homologação preservado fora do commit final (ou conforme orientação do professor).
- **Tratamento de falhas:** Caso algum arquivo indevido apareça no `git status`, revisar `.gitignore` antes do commit.
- **Condição para avançar:** Entrega finalizada.

