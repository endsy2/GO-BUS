#!/usr/bin/env bash
# ─────────────────────────────────────────────────────────────────────────────
#  Build the images and deploy Go Bus to Kubernetes (see k8s/GETTING-STARTED.md)
#
#  ./k8s/up.sh                         # dev: build all 6 images, deploy, wait, print URLs
#  ./k8s/up.sh dev user-service        # rebuild + restart only these services
#  ./k8s/up.sh dev --no-build          # just apply the manifests (after YAML / .env changes)
#  ./k8s/up.sh staging                 # needs REGISTRY=ghcr.io/you (images are pushed)
#
#  Env vars:
#    PUBLIC_URL  address baked into the admin UI   (default http://localhost)
#    REGISTRY    push images to <REGISTRY>/<name>:<tag>   (required for staging/prod)
# ─────────────────────────────────────────────────────────────────────────────
set -euo pipefail
cd "$(dirname "$0")/.."                       # repo root

ENV_NAME=dev
BUILD=1
SERVICES=()
for arg in "$@"; do
  case "$arg" in
    dev|staging|prod) ENV_NAME=$arg ;;
    --no-build)       BUILD=0 ;;
    -h|--help)        sed -n 2,13p "$0"; exit 0 ;;
    *)                SERVICES+=("$arg") ;;
  esac
done

ALL=(eureka-server user-service bus-service booking-service gateway-service admin-frontend)
[ ${#SERVICES[@]} -eq 0 ] && SERVICES=("${ALL[@]}")

OVERLAY=k8s/overlays/$ENV_NAME
NS=gobus-$ENV_NAME
TAG=$([ "$ENV_NAME" = dev ] && echo local || echo "$ENV_NAME")
PUBLIC_URL=${PUBLIC_URL:-http://localhost}
REGISTRY=${REGISTRY:-}

step() { printf '\n\033[1;34m▶ %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31m✖ %s\033[0m\n' "$*" >&2; exit 1; }

context_dir() {
  case "$1" in
    eureka-server)   echo backend/go-bus-registry-service ;;
    user-service)    echo backend/go-bus-user-service ;;
    bus-service)     echo backend/go-bus-bus-service ;;
    booking-service) echo backend/go-bus-booking-service ;;
    gateway-service) echo backend/go-bus-gateway-service ;;
    admin-frontend)  echo "admin frontend/go-bus-admin" ;;
    *) die "unknown service '$1' (choose from: ${ALL[*]})" ;;
  esac
}

# ── 1. Checks ────────────────────────────────────────────────────────────────
for svc in "${SERVICES[@]}"; do context_dir "$svc" >/dev/null || exit 1; done
step "Checking tools and cluster ($ENV_NAME → namespace $NS)"
command -v kubectl >/dev/null || die "kubectl not found"
command -v docker  >/dev/null || die "docker not found"
docker info >/dev/null 2>&1   || die "Docker is not running (start OrbStack / Docker Desktop)"
kubectl get nodes >/dev/null 2>&1 || die "No cluster reachable. Context: $(kubectl config current-context 2>/dev/null || echo none)"
echo "kubectl context: $(kubectl config current-context)"
if [ "$ENV_NAME" != dev ] && [ "$BUILD" = 1 ] && [ -z "$REGISTRY" ]; then
  die "$ENV_NAME pulls images from a registry: run with REGISTRY=<registry> (and set newName in $OVERLAY/kustomization.yaml)"
fi

if [ ! -f "$OVERLAY/.env" ]; then
  cp .env.prod.example "$OVERLAY/.env"
  die "Created $OVERLAY/.env from the template. Fill in the REQUIRED values, then run this again."
fi
missing=()
for key in POSTGRES_PASSWORD RABBITMQ_PASSWORD MINIO_ROOT_PASSWORD JWT_PRIVATE_KEY JWT_PUBLIC_KEY \
           ADMIN_DEFAULT_PASSWORD TELEGRAM_BOT_TOKEN TELEGRAM_ALERT_CHAT_ID GRAFANA_ADMIN_PASSWORD; do
  grep -qE "^${key}=.+" "$OVERLAY/.env" || missing+=("$key")
done
[ ${#missing[@]} -eq 0 ] || die "Empty in $OVERLAY/.env: ${missing[*]}"
grep -qE '^[A-Z_]+="' "$OVERLAY/.env" && echo "⚠ $OVERLAY/.env has quoted values: kustomize keeps the quotes as part of the value"

# ── 2. Build ─────────────────────────────────────────────────────────────────
if [ "$BUILD" = 1 ]; then
  for svc in "${SERVICES[@]}"; do
    dir=$(context_dir "$svc")
    image=gobus/$svc:$TAG
    step "Building $image"
    if [ "$svc" = admin-frontend ]; then
      docker build -t "$image" "$dir" \
        --build-arg REACT_APP_BASE_URL="$PUBLIC_URL" \
        --build-arg REACT_APP_WS_URL="$PUBLIC_URL/bus-service/ws/bus"
    else
      docker build -t "$image" "$dir"
    fi
    if [ -n "$REGISTRY" ]; then
      docker tag "$image" "$REGISTRY/$svc:$TAG"
      docker push "$REGISTRY/$svc:$TAG"
    fi
  done
fi

# ── 3. Deploy ────────────────────────────────────────────────────────────────
step "Applying $OVERLAY"
kubectl apply -k "$OVERLAY"

# The tag (:local) doesn't change between builds, so restart rebuilt services to pick up the new image
if [ "$BUILD" = 1 ]; then
  for svc in "${SERVICES[@]}"; do kubectl -n "$NS" rollout restart "deploy/$svc"; done
fi

# ── 4. Wait ──────────────────────────────────────────────────────────────────
step "Waiting for pods (Spring services restart a few times until postgres/eureka are up)"
failed=()
for kind_name in $(kubectl -n "$NS" get deploy,statefulset -o name); do
  kubectl -n "$NS" rollout status "$kind_name" --timeout=6m >/dev/null 2>&1 && echo "✔ $kind_name" \
    || { echo "✖ $kind_name"; failed+=("$kind_name"); }
done
kubectl -n "$NS" get pods

if [ ${#failed[@]} -gt 0 ]; then
  printf '\n\033[1;31mNot ready: %s\033[0m\n' "${failed[*]}"
  echo "Debug: kubectl -n $NS describe pod -l app=<name>   |   kubectl -n $NS logs deploy/<name> --previous"
  exit 1
fi

# ── 5. Done ──────────────────────────────────────────────────────────────────
step "Go Bus ($ENV_NAME) is up"
cat <<EOF
  App          $PUBLIC_URL   (if nothing answers: kubectl -n $NS port-forward svc/nginx 8088:80)
  Grafana      kubectl -n $NS port-forward svc/grafana 3000        → http://localhost:3000  (admin)
  Prometheus   kubectl -n $NS port-forward svc/prometheus 9090     → http://localhost:9090/targets
  RabbitMQ     kubectl -n $NS port-forward svc/rabbitmq 15672      → http://localhost:15672
  MinIO        kubectl -n $NS port-forward svc/minio 9001          → http://localhost:9001
  Logs         kubectl -n $NS logs deploy/<name> -f
  Remove       kubectl delete -k $OVERLAY        (keeps data)   |   kubectl delete ns $NS   (deletes data)
EOF
