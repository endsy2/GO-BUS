# Go Bus Express on Kubernetes

Same stack as `docker-compose.prod.yml`, as Kubernetes manifests:

| File | Contents |
|------|----------|
| `../kustomization.yaml` | entry point: namespace `gobus`, secret from `.env.k8s`, shared config, nginx config, image tags |
| `infra.yaml` | postgres, rabbitmq, minio (StatefulSets with volumes), redis |
| `apps.yaml` | eureka, user, bus, booking, gateway, admin frontend, nginx (entry point) |

Target: **Docker Desktop's built-in Kubernetes** (Settings → Kubernetes → Enable).
It can use images you build locally and serves `LoadBalancer` Services on `localhost`.

## 1. Secrets

```bash
cp .env.prod.example .env.k8s     # git-ignored
# fill in every REQUIRED value (passwords, JWT keys from backend/generate-keys.sh)
```

Write values without quotes: kustomize keeps quotes as part of the value.

## 2. Build the images (from the repo root)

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

The admin URLs are baked into the bundle. Rebuild that image when the address changes.

## 3. Deploy

```bash
kubectl config use-context docker-desktop
kubectl apply -k .
kubectl -n gobus get pods -w      # Spring services restart a few times until postgres/eureka are up
```

Open http://localhost. If nothing listens there (other clusters), run
`kubectl -n gobus port-forward svc/nginx 8088:80` and open http://localhost:8088.

## Everyday commands

```bash
kubectl -n gobus logs deploy/booking-service -f
kubectl -n gobus rollout restart deploy/user-service           # after rebuilding its image
kubectl -n gobus port-forward svc/rabbitmq 15672               # RabbitMQ UI
kubectl -n gobus port-forward svc/minio 9001                   # MinIO console
kubectl -n gobus port-forward svc/postgres 5432                # psql / DBeaver
kubectl delete -k .                                            # remove everything except volumes
kubectl delete ns gobus                                        # remove everything including data
```

Changing `.env.k8s` and re-running `kubectl apply -k .` creates a new secret and
rolls the pods automatically.

## Other clusters

- **kind**: `kind load docker-image gobus/user-service:local` (each image) after building.
- **minikube**: `minikube image load gobus/user-service:local`, and `minikube tunnel` for the LoadBalancer.
- **Real cluster**: push the images to a registry and set `newName:` under `images:` in
  `kustomization.yaml`, e.g. `newName: ghcr.io/<you>/user-service`.

## Not included yet

Ingress/TLS, liveness probes, autoscaling, and a public MinIO endpoint for profile
images (`MINIO_PUBLIC_ENDPOINT`). Add them once the basic stack runs.
