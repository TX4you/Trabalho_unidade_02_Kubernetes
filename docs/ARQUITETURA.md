# Arquitetura — Guess Game em Kubernetes (K3D + Helm)

## 1. Arquitetura Lógica e de Implantação

A aplicação **Guess Game** é composta por três camadas desacopladas executadas em um único cluster **K3D** (`guess-game`, 1 server, 0 agents, Traefik desabilitado), todas instaladas via Helm Chart próprio (`/k8s/charts/guess-game`) no namespace `guess-game`:

```mermaid
flowchart LR
    subgraph Host["Host Local (127.0.0.1)"]
        Browser["Browser / curl<br/>:8080"]
    end

    subgraph K3D["Cluster K3D: guess-game (K3s)"]
        subgraph NS_KS["Namespace: kube-system"]
            CoreDNS["CoreDNS (:53)"]
            Metrics["Metrics Server"]
            LPP["local-path-provisioner"]
        end

        subgraph NS_APP["Namespace: guess-game"]
            SvcFE["Service NodePort<br/>guess-game-frontend<br/>:80 -> 30080"]
            PodFE["Deployment Frontend (1)<br/>React + NGINX 1.28"]
            SvcBE["Service ClusterIP<br/>guess-game-backend :5000"]
            PodBE["Deployment Backend (2..5)<br/>Flask 3.0 + Pool"]
            HPA["HPA autoscaling/v2<br/>CPU 70% (min 2, max 5)"]
            SvcPG["Service ClusterIP<br/>guess-game-postgres :5432"]
            SvcPGH["Headless Service<br/>guess-game-postgres-headless"]
            PodPG["StatefulSet PostgreSQL 16 (1)"]
            PVC["PVC 1Gi (local-path)"]
        end
    end

    Browser -->|"HTTP :8080 -> 30080"| SvcFE --> PodFE
    PodFE -->|"/api/* -> :5000"| SvcBE --> PodBE
    PodBE -->|":5432"| SvcPG --> PodPG
    SvcPGH -.->|"Identidade DNS"| PodPG
    PodPG --> PVC
    LPP -.->|"Provisiona"| PVC
    Metrics -.->|"Métricas CPU"| HPA -.->|"Escala"| PodBE
    PodFE -.->|"DNS :53"| CoreDNS
    PodBE -.->|"DNS :53"| CoreDNS
```

---

## 2. Fluxos de Comunicação e Ciclo de Inicialização

```mermaid
sequenceDiagram
    participant PG as PostgreSQL StatefulSet
    participant Init as Backend initContainer
    participant BE as Backend Flask (2..5)
    participant FE as Frontend NGINX
    participant User as Usuário (:8080)

    PG->>PG: initdb (PVC vazio) + pg_isready (127.0.0.1:5432)
    Init->>PG: pg_isready -t 5 (timeout real 60s via date +%s)
    PG-->>Init: Accepting connections
    Init-->>BE: Exit 0 (libera container principal)
    BE->>PG: pg_advisory_xact_lock + CREATE TABLE IF NOT EXISTS game
    FE->>FE: 15-set-resolver.sh (/etc/resolv.conf) + envsubst (BACKEND_*)
    User->>FE: GET / (ou /maker, /breaker)
    FE-->>User: 200 OK (SPA React)
    User->>FE: POST /api/create ou /api/guess/ID
    FE->>BE: Proxy sem prefixo /api (resolução dinâmica CoreDNS)
    BE->>PG: INSERT / SELECT via ThreadedConnectionPool
    PG-->>BE: Resultado
    BE-->>FE: JSON HTTP 200 / 404
    FE-->>User: Resposta JSON
```

- **Independência de startup do Frontend:** O NGINX gera `/etc/nginx/resolver.conf` dinamicamente a partir de `/etc/resolv.conf` (`15-set-resolver.sh`) e usa `set $backend_upstream http://${BACKEND_HOST}:${BACKEND_PORT};` com `proxy_pass $backend_upstream;`. A resolução DNS ocorre em tempo de requisição, evitando falhas de inicialização caso o backend ainda não esteja pronto.
- **Proteção `envsubst`:** `NGINX_ENVSUBST_FILTER=^BACKEND_` impede que variáveis nativas do NGINX (`$uri`, `$host`, `$remote_addr`, `$proxy_add_x_forwarded_for`, `$scheme`, `$backend_upstream`, `$1`) sejam substituídas.

---

## 3. Portas, Protocolos e Matriz de NetworkPolicy

| Componente | Porta Container | Service | Porta Service | Exposição |
| --- | ---: | --- | ---: | --- |
| Frontend | `80/TCP` | `guess-game-frontend` (`NodePort`) | `80` → `30080` | Externa via K3D (`127.0.0.1:8080`) |
| Backend | `5000/TCP` | `guess-game-backend` (`ClusterIP`) | `5000` | Exclusivamente interna |
| PostgreSQL | `5432/TCP` | `guess-game-postgres` (`ClusterIP`) + Headless (`clusterIP: None`) | `5432` | Exclusivamente interna |

### Matriz de Comunicação (`networkPolicy.enabled: true`)

| Origem | Destino | Porta / Protocolo | Política |
| --- | --- | --- | --- |
| Externo (K3D NodePort) | Frontend | `80/TCP` | **Permitido** |
| Frontend (mesmo release) | Backend (mesmo release) | `5000/TCP` | **Permitido** |
| Backend / `initContainer` (mesmo release) | PostgreSQL (mesmo release) | `5432/TCP` | **Permitido** |
| Frontend e Backend | CoreDNS (`kube-system` + `k8s-app: kube-dns`, AND lógico) | `53/UDP`, `53/TCP` | **Permitido** |
| Frontend | PostgreSQL | `5432/TCP` | **Bloqueado** |
| Pod não autorizado / outro release | Backend ou PostgreSQL | `5000/TCP`, `5432/TCP` | **Bloqueado** |
| PostgreSQL | Qualquer destino (egress) | Qualquer | **Bloqueado** (`egress: []`; respostas TCP autorizadas via `conntrack`) |
| Pod `loadgen` (mesmo namespace) | Backend | `5000/TCP` | **Bloqueado por padrão** (`networkPolicy.loadgen.enabled: false`) |

*Exceções inerentes ao plano de controle/nó Kubernetes:* No K3s (`kube-router`), tráfego originado diretamente do nó local (como `startupProbe`/`readinessProbe`/`livenessProbe` executadas pelo `kubelet` e pacotes NodePort SNATados para o Pod do frontend) é permitido pelo CNI independentemente de `podSelector`, e o `metrics-server` coleta métricas da Summary API do `kubelet` sem atravessar as `NetworkPolicies` do namespace da aplicação.

---

## 4. Recursos Computacionais, Probes e HPA

| Container | CPU Request / Limit | Memória Request / Limit | Startup Probe | Readiness Probe | Liveness Probe |
| --- | --- | --- | --- | --- | --- |
| **PostgreSQL** | `100m` / `500m` | `256Mi` / `512Mi` | `pg_isready` (`5s × 24`) | `pg_isready` (`10s × 3`) | `pg_isready` (`15s × 3`) |
| **Backend (`initContainer`)** | `25m` / `100m` | `32Mi` / `64Mi` | N/A | N/A | N/A |
| **Backend (Flask)** | `100m` / `500m` | `128Mi` / `256Mi` | `GET /health/live` (`5s × 24`) | `GET /health/ready` (`10s`, timeout `10s`, `× 2`) | `GET /health/live` (`15s × 3`) |
| **Frontend (NGINX)** | `50m` / `200m` | `64Mi` / `128Mi` | `GET /` (`5s × 12`) | `GET /` (`10s × 3`) | `GET /` (`15s × 3`) |

- **Contratos de Healthcheck:** `/health` (`200 {"status": "ok"}`, legado preservado), `/health/live` (`200 {"status": "alive"}`, independente do banco) e `/health/ready` (`200 {"status": "ready"}` ou `503 {"status": "not_ready"}`, valida `SELECT 1` com `statement_timeout=2000ms` via `set_config`).
- **HPA (`autoscaling/v2`):** Alvo `Deployment/guess-game-backend`, `minReplicas: 2`, `maxReplicas: 5`, `averageUtilization: 70` sobre `cpu`, `scaleDown.stabilizationWindowSeconds: 60`. Quando habilitado, `spec.replicas` é omitido do Deployment para preservar o escalonamento em upgrades Helm.

---

## 5. Conexões PostgreSQL, Concorrência, RollingUpdate e Persistência

- **Pool de conexões:** `ThreadedConnectionPool` (`minconn=1`, `maxconn=5`, `connect_timeout=3s`, configuráveis por `FLASK_DB_POOL_MIN`, `FLASK_DB_POOL_MAX`, `FLASK_DB_CONNECT_TIMEOUT`). Conexões fechadas ou com `OperationalError`/`InterfaceError` são descartadas (`putconn(conn, close=True)`), conexões não retornam em `idle in transaction` e `PoolError` propaga sem vazamento (nunca convertido em HTTP 404).
- **Recuperação pós-restart do banco:** Operações de leitura (`retrieve`, `check_health`) descartam a conexão obsoleta e tentam uma reconexão automática; escritas (`store`) **não** são repetidas automaticamente quando o resultado transacional é incerto.
- **Advisory lock transacional:** `_create_game_table()` executa `SELECT pg_advisory_xact_lock(73492101)` antes de `CREATE TABLE IF NOT EXISTS game`, serializando a criação da tabela entre múltiplas réplicas no boot em banco vazio.
- **RollingUpdate:** `maxUnavailable: 0` e `maxSurge: 1` mantêm disponibilidade contínua durante atualizações. Com HPA até 5 réplicas, `maxSurge: 1` e `maxconn=5`, espera-se uma ordem de grandeza de ~30 conexões de aplicação em pico de rollout — **estimativa operacional, não limite absoluto** (há conexões transitórias durante drenagem de Pods, `pg_isready` e eventuais clientes administrativos), ainda com folga frente ao `max_connections=100` padrão do PostgreSQL 16.
- **Persistência:** `StatefulSet` + `volumeClaimTemplates` (`1Gi`, `ReadWriteOnce`, `local-path`, `PGDATA=/var/lib/postgresql/data/pgdata`). O PVC é retido após `helm uninstall` e reutilizado na recriação do Pod.

---

## 6. Comparação: Unidade I (Docker Compose) × Unidade II (Kubernetes)

| Aspecto | Unidade I — Docker Compose | Unidade II — Kubernetes (K3D + Helm) |
| --- | --- | --- |
| Orquestração | `docker-compose.yml` local | Cluster K3D + Helm Chart próprio (`/k8s/charts/guess-game`) |
| Build de imagens | Build local (`docker compose up --build`) | Imagens públicas versionadas (`2.0.0`) no Docker Hub, sem rebuild |
| Exposição | `ports: 8080:80` | `Service NodePort 30080` + mapeamento K3D `127.0.0.1:8080:30080` |
| DNS e Proxy NGINX | `resolver 127.0.0.11` (exclusivo Docker) | `15-set-resolver.sh` (`/etc/resolv.conf`) + `envsubst` (`BACKEND_HOST` FQDN) |
| Escalonamento backend | Fixo (`deploy.replicas: 2`) | Dinâmico via HPA (`autoscaling/v2`, `2..5` réplicas, CPU 70%) |
| Isolamento de rede | Redes bridge (`app-network`, `data-network`) | Services `ClusterIP` + 3 `NetworkPolicies` por release |
| Ordem de inicialização | `depends_on: service_healthy` | `initContainer` (`wait-for-postgres`, timeout real `60s`) |
| Healthchecks | `healthcheck` do Compose (`/health` único) | `startupProbe`, `livenessProbe` (`/health/live`) e `readinessProbe` (`/health/ready`) |
| Persistência | Volume Docker local (`postgres_data`) | `StatefulSet` + `PVC` (`1Gi`, `local-path`) retido no uninstall |

---

## 7. Decisões Técnicas e Limitações

- **Escopo acadêmico:** Mantido o servidor Flask embutido (`flask run`) e PostgreSQL single-replica em `local-path`, preservando integralmente as regras de negócio e o código React da Unidade I.
- **Sem Ingress Controller:** Traefik desabilitado no K3D para reduzir consumo de recursos e atender diretamente ao requisito de acesso pela porta do frontend.
- **Credenciais demo:** `values.yaml` traz credenciais acadêmicas com suporte a sobrescrita e `existingSecret`; alterar a senha no Secret não altera a senha de um PostgreSQL já inicializado em PVC existente.

