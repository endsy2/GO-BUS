# Go Bus Express on Kubernetes

Same stack as `docker-compose.prod.yml`, as Kustomize **base + overlays**.
**First time? Follow [GETTING-STARTED.md](GETTING-STARTED.md)** to build the images and deploy step by step.

```
k8s/
├── base/                         # everything shared by all environments
│   ├── kustomization.yaml        # resource list, labels, gobus-config + nginx-conf ConfigMaps
│   ├── namespace.yaml
│   ├── nginx/nginx.conf          # also mounted by docker-compose.prod.yml
│   ├── infra/<name>/             # postgres, rabbitmq, minio (statefulset + headless service), redis
│   └── apps/<name>/              # eureka-server, user/bus/booking/gateway-service, admin-frontend, nginx
└── overlays/
    ├── dev/                      # namespace gobus-dev,     tag :local,   Spring profile dev, small requests
    ├── staging/                  # namespace gobus-staging, tag :staging, Spring profile prod
    └── prod/                     # namespace gobus-prod,    tag :prod,    2 replicas + PDBs, 20Gi database
```

Each overlay adds what differs per environment: **namespace, Secret (`.env`), Spring profile,
image tags, patches**. Everything else lives in `base/`. Never apply `base/` directly.

| Overlay | What it changes |
|---------|-----------------|
| `dev` | `resources-small.yaml` lowers Spring requests to fit a laptop |
| `staging` | nothing beyond namespace/secret/tags: prod config at single replicas |
| `prod` | `replicas.yaml` (2× user-service, gateway-service, admin-frontend, nginx), `pdb.yaml`, `storage.yaml` (postgres 20Gi) |

bus-service and booking-service stay at **1 replica everywhere**: they use an in-memory STOMP
broker and `@Scheduled` jobs, which break or double-run with more pods. Eureka also stays at 1.

### Conventions

- **Secrets**: each overlay has its own git-ignored `.env`, turned into the `gobus-env` Secret.
  Each pod reads only the keys it needs (`secretKeyRef`). A key marked `optional: true` may be missing;
  a missing required key stops the pod with `CreateContainerConfigError` (same as compose's `${VAR:?}`).
  When a service needs a new secret, add it to every overlay's `.env` **and** to that service's `deployment.yaml`.
- **Config**: `gobus-config` (hostnames/ports) is in `base/kustomization.yaml`; overlays merge in
  `SPRING_PROFILES_ACTIVE`. Kustomize hashes ConfigMap/Secret names, so a change rolls the pods automatically.
- **Probes** (Spring services): `startupProbe` gives up to 5 min to boot, `livenessProbe`
  (`/actuator/health/liveness`) restarts a stuck JVM, `readinessProbe` (`/actuator/health`, includes
  DB/Redis) only takes the pod out of the Service.
- **Resources**: every container has CPU/memory requests and a memory limit (no CPU limit, to avoid throttling).
- **Security**: Spring pods run as uid 10001, with no privilege escalation and all capabilities dropped.
- **Labels**: `app: <name>` is the selector. Kustomize adds `app.kubernetes.io/part-of: gobus` and
  `app.kubernetes.io/instance: <env>` to everything.
- `enableServiceLinks: false` on every pod: otherwise k8s injects `REDIS_PORT=tcp://...`
  style vars that clash with our own `REDIS_PORT` / `RABBITMQ_*` / `POSTGRES_PORT`.
- There is no `depends_on`: a service that starts before postgres/eureka crashes and restarts until they are up.
- To add a component: create `base/apps/<name>/` with `deployment.yaml`, `service.yaml`, `kustomization.yaml`,
  and add one line to `base/kustomization.yaml`.

## 1. Secrets (per environment)

```bash
cp .env.prod.example k8s/overlays/dev/.env     # git-ignored; same for staging / prod
# fill in every REQUIRED value (passwords, JWT keys from backend/generate-keys.sh)
```

Write values without quotes: kustomize keeps quotes as part of the value.
Use different passwords and JWT keys per environment.

## 2. Build the images (from the repo root)

Dev uses tag `:local` (Docker Desktop / OrbStack see local images directly):

```bash
docker build -t gobus/eureka-server:local   backend/go-bus-registry-service
docker build -t gobus/user-service:local    backend/go-bus-user-service
docker build -t gobus/bus-service:local     backend/go-bus-bus-service
docker build -t gobus/booking-service:local backend/go-bus-booking-service
docker build -t gobus/gateway-service:local backend/go-bus-gateway-service
docker build -t gobus/admin-frontend:local "admin frontend/go-bus-admin" \
  --build-arg REACT_APP_BASE_URL=http://localhost \
  --build-arg REACT_APP_WS_URL=http://localhost/bus-service/ws/bus
```

The admin URLs are baked into the bundle, so build admin-frontend **once per environment**
with that environment's public address.

For staging/prod: push to a registry and, in that overlay's `images:`, set
`newName: <registry>/<image>` and an immutable `newTag` (e.g. the git SHA) instead of `:staging` / `:prod`.

## 3. Deploy

```bash
kubectl apply -k k8s/overlays/dev
kubectl -n gobus-dev get pods -w      # Spring services restart a few times until postgres/eureka are up
```

Open http://localhost. Each overlay's nginx is a `LoadBalancer` on port 80, so if you run two
environments on one local cluster, only one gets localhost:80. Reach the other with
`kubectl -n gobus-staging port-forward svc/nginx 8088:80` → http://localhost:8088.

See exactly what an overlay applies (needs its `.env`): `kubectl kustomize k8s/overlays/prod | less`

## Everyday commands (replace `dev` with your environment)

```bash
kubectl -n gobus-dev logs deploy/booking-service -f
kubectl -n gobus-dev describe pod -l app=user-service           # probe failures, missing secret keys
kubectl -n gobus-dev rollout restart deploy/user-service        # after rebuilding its image
kubectl -n gobus-dev port-forward svc/rabbitmq 15672            # RabbitMQ UI
kubectl -n gobus-dev port-forward svc/minio 9001                # MinIO console
kubectl -n gobus-dev port-forward svc/postgres 5432             # psql / DBeaver
kubectl delete -k k8s/overlays/dev                              # remove everything except volumes
kubectl delete ns gobus-dev                                     # remove everything including data
```

### Coming from the old single-namespace layout

The old setup deployed into namespace `gobus`. Remove it (data included) with `kubectl delete ns gobus`,
or copy data out first with `kubectl -n gobus exec postgres-0 -- pg_dumpall -U <user>`.

## Monitoring & Telegram alerts

`base/monitoring/` runs **Prometheus** (scrapes metrics, evaluates `prometheus/alerts.yml`) and
**Alertmanager** (groups alerts, sends them to Telegram), in every environment.

- **What's scraped**: every pod with annotation `prometheus.io/scrape: "true"`. The Spring services
  expose `/actuator/prometheus` (micrometer-registry-prometheus) and RabbitMQ exposes `:15692/metrics`. nginx
  returns 404 for `/actuator/prometheus`, so metrics never leave the cluster.
- **Alerts**: ServiceDown, ServiceRestarting, HighErrorRate (>5% 5xx), SlowResponses (>1s avg),
  JvmHeapHigh (>90%), DbConnectionPoolExhausted, RabbitMqBacklog. Edit `prometheus/alerts.yml`; re-apply rolls Prometheus.
- **Telegram setup**: in the overlay's `.env` set `TELEGRAM_BOT_TOKEN` (create a bot with @BotFather)
  and `TELEGRAM_ALERT_CHAT_ID` (add the bot to a group, send a message, read `chat.id` from
  `https://api.telegram.org/bot<TOKEN>/getUpdates`; group ids start with `-`). Both are required:
  without them only the alertmanager pod fails (`CreateContainerConfigError`). Messages carry `[dev]` / `[staging]` / `[prod]`.

```bash
kubectl -n gobus-dev port-forward svc/prometheus 9090      # http://localhost:9090/alerts, /targets
kubectl -n gobus-dev port-forward svc/alertmanager 9093    # http://localhost:9093
# Send a test alert to Telegram:
kubectl -n gobus-dev exec deploy/alertmanager -- amtool alert add TestAlert severity=info \
  --annotation=summary="Test from Go Bus" --alertmanager.url=http://localhost:9093
```

### Grafana

`base/monitoring/grafana/` comes up with the **Prometheus** and **Alertmanager** data sources and the
**Go Bus — Overview** dashboard (home page) already loaded. Panels: service up/down, requests/s, 5xx ratio,
average and slowest-endpoint latency, JVM heap, CPU, DB connections, RabbitMQ messages. Filter by service at the top.

```bash
kubectl -n gobus-dev port-forward svc/grafana 3000     # http://localhost:3000  user admin / GRAFANA_ADMIN_PASSWORD
```

Dashboards live in git: edits made in the UI are lost when the pod restarts. To keep one, use
Share → Export → Save to file, put the JSON in `base/monitoring/grafana/`, and add it to the
`grafana-dashboards` generator in `base/monitoring/kustomization.yaml`. Community dashboards
(e.g. ID 4701 "JVM Micrometer") can be imported from the UI the same way.

Not included: Postgres/Redis exporters (their outages show up as ServiceDown/DbConnectionPoolExhausted on the apps),
node/cluster metrics (kube-state-metrics), and persistent metrics history (Prometheus uses an emptyDir).

## Other clusters

- **kind**: `kind load docker-image gobus/user-service:local` (each image) after building.
- **minikube**: `minikube image load gobus/user-service:local`, and `minikube tunnel` for the LoadBalancer.

## Not included yet

Ingress/TLS, sealed/external secrets, NetworkPolicies, autoscaling, and a public MinIO endpoint for
profile images (`MINIO_PUBLIC_ENDPOINT`). Prod is where Ingress + TLS and managed Postgres pay off first.
