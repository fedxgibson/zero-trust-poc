"""
opa-gateway: adaptador entre el protocolo forwardAuth de Traefik y la API
de decisión de OPA.

Traefik llama a /authorize en cada request protegida y espera 200 (permitir)
o cualquier otro código (denegar). Este servicio arma el documento "input"
para OPA a partir de los headers que Traefik reenvía automáticamente
(X-Forwarded-*) y de los headers que dejó oauth2-proxy en el hop anterior
de la cadena (X-Auth-Request-*).

Principio de diseño: fail closed. Si OPA no responde o responde algo
inesperado, la decisión es DENEGAR, nunca permitir.
"""

import os

import requests
from flask import Flask, Response, request

app = Flask(__name__)

OPA_URL = os.environ.get("OPA_URL", "http://opa:8181/v1/data/authz/allow")
OPA_TIMEOUT_SECONDS = float(os.environ.get("OPA_TIMEOUT_SECONDS", "2"))


@app.route("/authorize", methods=["GET"])
def authorize() -> Response:
    groups_header = request.headers.get("X-Auth-Request-Groups", "")
    groups = [g.strip() for g in groups_header.split(",") if g.strip()]

    opa_input = {
        "input": {
            "user": request.headers.get("X-Auth-Request-User", ""),
            "email": request.headers.get("X-Auth-Request-Email", ""),
            "groups": groups,
            "method": request.headers.get("X-Forwarded-Method", request.method),
            "path": request.headers.get("X-Forwarded-Uri", request.path),
            "host": request.headers.get("X-Forwarded-Host", request.host),
        }
    }

    try:
        resp = requests.post(OPA_URL, json=opa_input, timeout=OPA_TIMEOUT_SECONDS)
        resp.raise_for_status()
        allowed = resp.json().get("result") is True
    except (requests.RequestException, ValueError):
        allowed = False

    if allowed:
        return Response(status=200)
    return Response("Forbidden by policy", status=403)


@app.route("/healthz", methods=["GET"])
def healthz() -> Response:
    return Response("ok", status=200)


if __name__ == "__main__":
    app.run(host="0.0.0.0", port=4181)
