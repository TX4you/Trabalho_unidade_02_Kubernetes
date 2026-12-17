# Guess Game — Kubernetes (K3D + Helm)

## 1. Identificação do Trabalho

- **Instituição:** PUC Minas
- **Disciplina:** Conteinerização e Orquestração com Kubernetes
- **Unidade:** 02 — Kubernetes
- **Projeto:** Guess Game *(reimplementação em Kubernetes do trabalho da Unidade I — Docker Compose)*
- **Objetivo acadêmico:** Orquestrar a aplicação Guess Game (React + NGINX, Flask + PostgreSQL 16) em cluster **K3D** com **Helm Chart próprio**, exposição direta pelo frontend via **NodePort**, escalonamento automático do backend com **HPA (`autoscaling/v2`)**, persistência via **StatefulSet + PVC**, isolamento via **NetworkPolicy** e consumo direto de imagens públicas versionadas no Docker Hub sem reconstrução local.

### Tecnologias Utilizadas

| Camada / Ferramenta | Tecnologia / Versão | Finalidade |
| --- | --- | --- |
| Orquestração local | K3D (`k3d.io/v1alpha5` / K3s) | Cluster Kubernetes local leve (com CoreDNS, Metrics Server, `local-path` e NetworkPolicy Controller) |
| Empacotamento K8s | Helm v3 (`Chart 1.0.0`, `appVersion 2.0.0`) | Instalação reproduzível e parametrizada em `/k8s/charts/guess-game` |
| Frontend | React `18.2.0` + NGINX `1.28-alpine` | SPA e proxy reverso `/api/` com resolução dinâmica via CoreDNS |
| Backend | Python `3.12-slim` + Flask `3.0.3` + `psycopg2-binary 2.9.9` | API REST stateless com pool de conexões e probes dedicados |
| Banco de Dados | PostgreSQL `16-alpine` | Persistência relacional em `StatefulSet` + `PVC` (`1Gi`) |

---

## 2. Instalação Rápida — Avaliador / Professor

> **Aviso de estado atual (fase DEV):** O username definitivo do Docker Hub ainda está pendente de confirmação para substituição em `k8s/charts/guess-game/values.yaml` (atualmente protegido pela trava `CHANGE_ME_DOCKERHUB_USER`). Na entrega final homologada, o `values.yaml` conterá o username definitivo já publicado, permitindo executar `./k8s/scripts/deploy.sh` **sem build local, sem `docker login` e sem editar arquivos**. Enquanto o placeholder não for substituído, o deploy requer informar `DOCKERHUB_USER=SEU_USUARIO_DOCKERHUB` apenas durante a homologação.

### 2.1. Pré-requisitos

- **Obrigatórios:** Docker Engine (daemon ativo), `k3d` (recomendado `>= 5.5.0`; fallback CLI suportado em versões anteriores), `kubectl`, `helm` (`>= 3.0.0`), acesso à internet para pull das imagens públicas e porta TCP `8080` livre no host.
- **Opcionais (auxiliares para scripts de validação/diagnóstico):** `curl`, `python3` ou `jq`, `ss` ou `lsof`.

### 2.2. Passo a passo de execução

```bash
# 1. Diagnóstico não destrutivo do ambiente
./k8s/scripts/check-environment.sh

# 2. Criar o cluster K3D 'guess-game' (1 server, 0 agents, sem Traefik, porta 127.0.0.1:8080 -> NodePort 30080)
./k8s/scripts/setup-cluster.sh

# 3. Instalar a aplicação via Helm (consome imagens públicas do Docker Hub, sem rebuild e sem docker login)
# Na entrega final (com values.yaml definitivo):
./k8s/scripts/deploy.sh
# Durante homologação prévia (antes da substituição definitiva em values.yaml):
# DOCKERHUB_USER=SEU_USUARIO_DOCKERHUB ./k8s/scripts/deploy.sh

# 4. Acessar o frontend no navegador:
# http://127.0.0.1:8080

# 5. Validar funcionamento end-to-end (SPA, healthchecks, criação/palpite/404, PVC e HPA)
./k8s/scripts/validate.sh

# 6. Demonstrar escalonamento real do HPA (scale-up > 2 e scale-down para 2 réplicas)
./k8s/scripts/test-hpa.sh

# 7. Limpeza opcional (remove o release Helm preservando o PVC por padrão)
./k8s/scripts/cleanup.sh
# Para remover também o PVC ou o cluster inteiro (solicita confirmações adicionais):
# ./k8s/scripts/cleanup.sh --delete-pvc
# ./k8s/scripts/cleanup.sh --delete-cluster
```

---

## 3. Arquitetura da Solução

```mermaid
flowchart TB
    User["Usuário / Avaliador<br/>http://127.0.0.1:8080"] --> K3D["K3D Port Mapping<br/>127.0.0.1:8080 -> 30080 (server:0)"]
    K3D --> SvcFE["Service: guess-game-frontend<br/>NodePort 30080 -> 80/TCP"]
    SvcFE --> FE["Deployment: Frontend (1 réplica)<br/>React + NGINX 1.28 (envsubst)"]

    FE -->|"/api/* -> 5000/TCP<br/>(NetworkPolicy permitida)"| SvcBE["Service: guess-game-backend<br/>ClusterIP 5000/TCP"]
    SvcBE --> BE["Deployment: Backend (2..5 réplicas)<br/>Flask + ThreadedConnectionPool<br/>initContainer: wait-for-postgres"]

    HPA["HPA: guess-game-backend<br/>autoscaling/v2 (CPU 70%, 2..5)"] -.->|"Escala réplicas"| BE
    MS["Metrics Server (kube-system)"] -.->|"Métricas CPU"| HPA

    BE -->|"5432/TCP<br/>(NetworkPolicy permitida)"| SvcPG["Service: guess-game-postgres<br/>ClusterIP 5432/TCP"]
    SvcPG --> PG["StatefulSet: PostgreSQL 16 (1 réplica)<br/>Headless: guess-game-postgres-headless"]
    PG --> PVC["PVC: data-guess-game-postgres-0<br/>1Gi ReadWriteOnce (local-path)"]

    FE -.->|"DNS 53/UDP+TCP"| DNS["CoreDNS (kube-system)"]
    BE -.->|"DNS 53/UDP+TCP"| DNS
    NetPol["NetworkPolicies (3)<br/>Isolam frontend -> backend -> postgres"] -.->|"Restringe tráfego"| FE
    NetPol -.-> BE
    NetPol -.-> PG
```

### Fluxo de Requisições e Comunicação Interna

1. **Acesso externo único:** O usuário acessa `http://127.0.0.1:8080`, mapeado pelo K3D ao `NodePort 30080` do Service `guess-game-frontend`. Não há dependência de Ingress Controller (Traefik desabilitado).
2. **SPA e Proxy Reverso:** O NGINX serve os arquivos estáticos do React em `/` (`/`, `/maker`, `/breaker`) e encaminha `/api/*` para `http://${BACKEND_HOST}:${BACKEND_PORT}/`, removendo o prefixo `/api` e preservando query strings e headers. O DNS interno é descoberto dinamicamente via `/etc/resolv.conf` (`15-set-resolver.sh`), eliminando qualquer dependência do DNS Docker `127.0.0.11`.
3. **Camada de Aplicação e Dados:** O Service ClusterIP `guess-game-backend` balanceia requisições entre as réplicas gerenciadas pelo HPA. Cada Pod Flask utiliza `ThreadedConnectionPool` conectado ao Service ClusterIP `guess-game-postgres` (`5432/TCP`).

Detalhes completos estão em [docs/ARQUITETURA.md](docs/ARQUITETURA.md).

---

## 4. Componentes Kubernetes Instalados

| Componente Kubernetes | Utilização concreta no projeto (`/k8s/charts/guess-game`) |
| --- | --- |
| **Deployment** | Gerencia `guess-game-frontend` (`1` réplica) e `guess-game-backend` (`2` réplicas quando HPA desligado; `spec.replicas` omitido com HPA ativo para não sobrescrever escalonamento em upgrades) com `RollingUpdate` (`maxUnavailable: 0`, `maxSurge: 1`). |
| **StatefulSet** | Gerencia `guess-game-postgres` (`1` réplica) com identidade estável (`guess-game-postgres-0`), `PGDATA=/var/lib/postgresql/data/pgdata` e volume persistente dedicado. |
| **Service `ClusterIP`** | Expõe internamente `guess-game-backend` (`5000/TCP`) e `guess-game-postgres` (`5432/TCP`), sem exposição externa direta. |
| **Service `NodePort`** | Expõe `guess-game-frontend` (`80/TCP` → `NodePort 30080`), único ponto de entrada externo do cluster. |
| **Headless Service** | `guess-game-postgres-headless` (`clusterIP: None`, `publishNotReadyAddresses: true`), Service governante associado ao `StatefulSet` do PostgreSQL. |
| **ConfigMap** | `guess-game-config` centraliza variáveis não sensíveis (`FLASK_APP`, `FLASK_DB_TYPE`, `FLASK_DB_HOST` FQDN, `FLASK_DB_PORT`, parâmetros do pool, `BACKEND_HOST` FQDN e `BACKEND_PORT`). |
| **Secret** | `guess-game-postgres-secret` armazena `POSTGRES_DB`, `POSTGRES_USER` e `POSTGRES_PASSWORD` compartilhados entre PostgreSQL e Backend; suporta `existingSecret` sem duplicação. |
| **InitContainer** | `wait-for-postgres` no Pod do backend executa `pg_isready` (com timeout real de `60s` via `date +%s`) usando a imagem PostgreSQL do namespace do aluno antes de iniciar o Flask. |
| **PersistentVolumeClaim (PVC)** | `data-guess-game-postgres-0` (`1Gi`, `ReadWriteOnce`), criado automaticamente via `volumeClaimTemplates` do StatefulSet. |
| **StorageClass `local-path`** | Provisionador dinâmico nativo do K3s/K3D utilizado pelo PVC do PostgreSQL. |
| **Probes (Startup / Readiness / Liveness)** | PostgreSQL: `pg_isready` via `sh -c`; Backend: `/health/live` (startup/liveness) e `/health/ready` (`SELECT 1` com timeout, readiness); Frontend: HTTP `GET /`. |
| **HorizontalPodAutoscaler (HPA)** | `guess-game-backend` (`autoscaling/v2`) escala o Deployment backend entre `2` e `5` réplicas com alvo de `70%` de CPU e janela de `scaleDown` de `60s`. |
| **NetworkPolicy** | 3 políticas (`frontend`, `backend`, `postgres`) no namespace do release que restringem o fluxo a `Externo -> Frontend -> Backend -> PostgreSQL`, preservando CoreDNS, probes e Metrics Server. |
| **Helm Chart** | Chart próprio em `/k8s/charts/guess-game` (`version: 1.0.0`, `appVersion: 2.0.0`), com trava que impede instalação com placeholder Docker Hub não substituído. |

---

## 5. Imagens Docker Hub

As três imagens previstas para o namespace do aluno (tag `2.0.0`, arquitetura `linux/amd64`, `imagePullPolicy: IfNotPresent`):

| Componente | Imagem prevista | Origem |
| --- | --- | --- |
| Frontend | `SEU_USUARIO_DOCKERHUB/guess-game-frontend:2.0.0` | Build multi-stage (`frontend/Dockerfile`, `REACT_APP_BACKEND_URL=/api`) |
| Backend | `SEU_USUARIO_DOCKERHUB/guess-game-backend:2.0.0` | Build Python 3.12 Slim (`Dockerfile`, usuário não-root `appuser`) |
| PostgreSQL | `SEU_USUARIO_DOCKERHUB/guess-game-postgres:2.0.0` | Cópia retagueada da imagem oficial `postgres:16-alpine` (sem rebuild) |

- **Sem reconstrução na instalação:** O Helm Chart consome diretamente as imagens públicas do Docker Hub, sem `docker build` e sem `k3d image import`.
- **Status de publicação:** As imagens **ainda não foram publicadas** (etapa pendente de execução manual em HOMOLOG após confirmação do username Docker Hub).

---

## 6. Escalonamento Automático (HPA)

| Parâmetro | Valor configurado |
| --- | --- |
| API / Alvo | `autoscaling/v2` → `Deployment/guess-game-backend` |
| CPU Request / Limit (backend) | `100m` / `500m` |
| Memória Request / Limit (backend) | `128Mi` / `256Mi` |
| Target CPU (`averageUtilization`) | `70%` |
| `minReplicas` / `maxReplicas` | `2` / `5` |
| `scaleDown.stabilizationWindowSeconds` | `60s` |
| Dependência | `metrics-server` nativo do K3s/K3D |

Comandos de acompanhamento (substituindo o contexto apenas se diferente de `k3d-guess-game`):

```bash
kubectl --context k3d-guess-game -n guess-game get hpa -w
kubectl --context k3d-guess-game -n guess-game get pods -l app.kubernetes.io/component=backend -w
kubectl --context k3d-guess-game -n guess-game top pods
```

Execução do teste controlado de carga (gera tráfego HTTP real via frontend em `POST /api/guess/<id>`, sem crescer o banco):

```bash
./k8s/scripts/test-hpa.sh
```

- **Resultado esperado (a confirmar em HOMOLOG):** Com carga paralela, o consumo médio de CPU ultrapassa `70%`, elevando as réplicas de `2` para `3..5` (*scale-up*); após o encerramento automático da carga e a janela de estabilização (`60s`), o HPA reduz as réplicas de volta para `2` (*scale-down*). *Resultados observados serão registrados exclusivamente após execução real em HOMOLOG.*

---

## 7. Persistência de Dados

- O PostgreSQL executa em `StatefulSet` com `volumeClaimTemplates` solicitando `1Gi` (`ReadWriteOnce`, StorageClass `local-path`) e `PGDATA=/var/lib/postgresql/data/pgdata`.
- **Recriação do Pod:** Excluir o Pod `guess-game-postgres-0` recria o container reutilizando o mesmo PVC/PV, preservando os jogos cadastrados (verificável via `./k8s/scripts/test-persistence.sh`).
- **Retenção após `helm uninstall`:** Por segurança, o PVC **não é removido** pelo `helm uninstall` (nem pelo `./k8s/scripts/cleanup.sh` padrão).
- **Riscos e limitações:** Excluir explicitamente o PVC (`--delete-pvc`), o namespace (`--delete-namespace`) ou o cluster K3D (`--delete-cluster`) destrói os dados persistidos. O `local-path` do K3D armazena dados localmente no nó único do cluster e não oferece replicação multi-nó.

---

## 8. Segurança

- **Isolamento de rede:** `NetworkPolicy` habilitada por padrão; Backend e PostgreSQL não possuem exposição externa direta.
- **Credenciais exclusivamente acadêmicas:** O `values.yaml` utiliza credenciais de demonstração (`guess_game` / `guess_game` / `guess_game_demo_only`), com suporte a sobrescrita e `postgres.auth.existingSecret`. Alterar a senha no Secret não altera automaticamente a senha de um banco já inicializado em PVC existente.
- **Menor privilégio:** O container backend executa como usuário não-root `appuser` com `allowPrivilegeEscalation: false`; nenhum Secret é impresso em logs ou evidências.
- **Operação segura:** Todos os scripts fixam explicitamente `--context k3d-guess-game` e exigem confirmação interativa antes de qualquer operação destrutiva.
- **Aviso:** Esta arquitetura tem finalidade acadêmica e **não está endurecida para ambiente produtivo** (ex.: uso de servidor Flask embutido, PostgreSQL single-replica em `local-path` e credenciais demo padrão).

---

## 9. Estrutura do Repositório

Todos os objetos, configurações, Helm Chart e scripts Kubernetes estão centralizados em `/k8s`:

```text
.
├── Dockerfile                         # Imagem do backend Flask (Python 3.12-slim, appuser)
├── guess/                             # Aplicação Flask (rotas, lógica do jogo, healthchecks)
├── repository/                        # Camada de persistência (PostgreSQL pool + advisory lock, Hash, etc.)
├── frontend/                          # Aplicação React + Dockerfile multi-stage + NGINX template/resolver
├── tests/                             # Testes unitários originais do backend
├── docs/
│   ├── ARQUITETURA.md                 # Detalhamento técnico completo e comparação Unidade I x II
│   └── HOMOLOGACAO.md                 # Roteiro faseado (HOM 00 a FINAL) para execução em HOMOLOG
└── k8s/
    ├── k3d-config.yaml                # Configuração declarativa do cluster K3D
    ├── charts/guess-game/             # Helm Chart próprio (Chart.yaml, values.yaml, templates/)
    └── scripts/                       # Scripts operacionais (diagnóstico, build, push, deploy, testes, cleanup)
```

---

## 10. Troubleshooting

| Sintoma | Causa provável | Diagnóstico e ação recomendada |
| --- | --- | --- |
| **Porta 8080 ocupada** | Outro serviço/container escutando em `:8080` | Verifique com `ss -ltn '( sport = :8080 )'` e encerre o processo conflitante antes de rodar `./k8s/scripts/setup-cluster.sh`. |
| **Versão K3D incompatível** | K3D `< 5.5.0` não aceita `k3d.io/v1alpha5` | Confirme `k3d version`. O `setup-cluster.sh` detecta automaticamente e oferece o comando CLI equivalente mediante confirmação. |
| **`ImagePullBackOff`** | Imagem não publicada, privada ou tag/namespace incorreto | Execute `kubectl --context k3d-guess-game -n guess-game describe pod NOME_POD` e valide acesso público com `./k8s/scripts/verify-images.sh`. |
| **`CrashLoopBackOff`** | Falha de conexão ao banco ou configuração inválida | Inspecione `kubectl --context k3d-guess-game -n guess-game logs NOME_POD --previous`. |
| **`InitContainer` pendente** | PostgreSQL ainda inicializando ou inacessível na porta `5432` | Verifique `kubectl --context k3d-guess-game -n guess-game logs NOME_POD -c wait-for-postgres` e o status do Pod `guess-game-postgres-0`. |
| **`PVC Pending`** | `local-path-provisioner` indisponível ou StorageClass divergente | Verifique `kubectl --context k3d-guess-game get storageclass` e `describe pvc -n guess-game`. |
| **Metrics Server indisponível** | Deployment `metrics-server` não pronto no `kube-system` | Verifique `kubectl --context k3d-guess-game -n kube-system get pods,deploy -l k8s-app=metrics-server`. |
| **HPA com `<unknown>`** | Atraso inicial de coleta (~30–60s) ou falta de `requests.cpu` | Aguarde 1 minuto e confira `kubectl --context k3d-guess-game -n guess-game describe hpa guess-game-backend` e `top pods`. |
| **Falhas de DNS** | CoreDNS indisponível ou labels do `kube-system` divergentes | Confira `kubectl --context k3d-guess-game -n kube-system get pods -l k8s-app=kube-dns --show-labels`. |
| **`NetworkPolicy` bloqueando comunicação** | Labels do CoreDNS ou release divergentes | Inspecione `kubectl --context k3d-guess-game -n guess-game describe networkpolicy` e execute `./k8s/scripts/test-network-policy.sh`. |
| **Falha de `readinessProbe`** | PostgreSQL indisponível (`/health/ready` retorna `503`) | Verifique `guess-game-postgres-0`; quando o banco retornar, `/health/ready` recupera automaticamente sem reiniciar o backend. |
| **Erros Helm** | Placeholder `CHANGE_ME_DOCKERHUB_USER` ou release em estado pendente | Verifique `helm --kube-context k3d-guess-game -n guess-game status guess-game` e informe `global.image.namespace` válido se ainda em homologação. |

---

## 11. Documentação Complementar

- **Arquitetura detalhada:** [docs/ARQUITETURA.md](docs/ARQUITETURA.md)
- **Roteiro de homologação (máquina HOMOLOG):** [docs/HOMOLOGACAO.md](docs/HOMOLOGACAO.md)
