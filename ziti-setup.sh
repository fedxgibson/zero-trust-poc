#!/usr/bin/env bash
# Setup de un solo uso para el overlay de identidad OpenZiti sobre la
# arista opa-gateway -> opa. Ver theory/05-microseg-identity-overlay.md
# y theory/components/openziti.md para el detalle de qué hace cada paso.
#
# Prerrequisito: el controller ya arriba y healthy.
#   docker compose up -d ziti-controller
#   docker compose ps ziti-controller   # esperar "healthy"
#
# Uso: ./ziti-setup.sh

set -euo pipefail

ZITI_PWD="${ZITI_PWD:-admin}"

echo "==> Login al controller"
docker compose exec ziti-controller ziti edge login ziti-controller:1280 -y -u admin -p "$ZITI_PWD"

echo "==> Configs intercept/host y service para opa:8181"
docker compose exec ziti-controller ziti edge create config "opa-intercept-config" intercept.v1 \
  '{"portRanges":[{"high":8181,"low":8181}],"addresses":["opa.internal"],"protocols":["tcp"]}'
docker compose exec ziti-controller ziti edge create config "opa-host-config" host.v1 \
  '{"address":"opa","port":8181,"forwardProtocol":true,"allowedProtocols":["tcp"]}'
docker compose exec ziti-controller ziti edge create service "opa-svc" \
  --configs "opa-intercept-config,opa-host-config" \
  --role-attributes 'opa.services'

echo "==> Políticas dial/bind"
docker compose exec ziti-controller ziti edge create service-policy "opa-dial-policy" Dial \
  --semantic AnyOf --service-roles '#opa.services' --identity-roles '#opa.clients'
docker compose exec ziti-controller ziti edge create service-policy "opa-bind-policy" Bind \
  --semantic AnyOf --service-roles '#opa.services' --identity-roles '#opa.servers'

echo "==> Rol de bind para el router embebido (lado host, ya sabe llegar a opa por Docker DNS)"
docker compose exec ziti-controller ziti edge update identity quickstart-router --role-attributes=opa.servers

echo "==> Identidad de router para el sidecar tproxy de opa-gateway (lado dial)"
docker compose exec ziti-controller ziti edge create edge-router "opa-gateway-router" \
  --jwt-output-file=/home/ziggy/opa-gateway-router.jwt --tunneler-enabled
docker compose exec ziti-controller ziti edge update identity opa-gateway-router --role-attributes=opa.clients

echo "==> Extrayendo el JWT de enrolamiento"
docker compose cp ziti-controller:/home/ziggy/opa-gateway-router.jwt ./opa-gateway-router.jwt

echo "==> Sanity check de políticas"
docker compose exec ziti-controller ziti edge policy-advisor services -q

cat <<'EOF'

Listo. Próximos pasos:
  1. Pegá el contenido de ./opa-gateway-router.jwt en ZITI_OPA_GATEWAY_ENROLL_TOKEN (.env)
  2. rm ./opa-gateway-router.jwt
  3. docker compose up -d ziti-router-opa-gateway opa-gateway
  4. Reiniciá Traefik si venías de una config sin el overlay: docker compose restart traefik
EOF
