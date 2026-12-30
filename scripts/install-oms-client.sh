#!/usr/bin/env bash
# OMS Client — Instalação self-service (só precisa do token)
# A Central devolve tudo (bundle, Solace, apiUrl). O client só precisa do token.
set -euo pipefail

# URLs e conexões — via parâmetro ou env (Azure variable groups, .env export, etc). Sem IPs hardcoded.
API_URL="${API_URL:-}"
API_PROXY_PORT="${API_PROXY_PORT:-8443}"
LOKI_PORT="${LOKI_PORT:-3100}"
CLIENT_IMAGE_REGISTRY="${CLIENT_IMAGE_REGISTRY:-ghcr.io/amsv-dev}"
OMS_IMAGE_TAG="${OMS_IMAGE_TAG:-latest}"
SOLACE_PORT="${SOLACE_PORT:-1883}"
SOLACE_VPN="${SOLACE_VPN:-default}"
# Canonical logical-host provisioning (legacy REMOTE_TELEGRAF_* still accepted)
LOGICAL_HOST_INFLUX_URL="${LOGICAL_HOST_INFLUX_URL:-${REMOTE_TELEGRAF_OUTPUT_URL:-}}"
LOGICAL_HOST_CONFIG_DIR="${LOGICAL_HOST_CONFIG_DIR:-${REMOTE_TELEGRAF_CONFIG_DIR:-/opt/oms/telegraf}}"
LOGICAL_HOST_IP="${LOGICAL_HOST_IP:-}"

TOKEN=""
SITE_CODE="${SITE_CODE:-}"
COMPOSE_DIR="${COMPOSE_DIR:-}"
OMS_CLIENT_DIR="${OMS_CLIENT_DIR:-$HOME/oms-client}"
HOSTNAME_SHORT="$(hostname -s 2>/dev/null || hostname 2>/dev/null || echo '')"
HOSTNAME_SHORT="${HOSTNAME_SHORT,,}"

usage() {
  cat <<'EOF'
OMS Client — Instalação self-service (token único)

Uso:
  bash install-oms-client.sh <TOKEN> [API_URL]

  TOKEN   — Token de onboarding (obrigatório, enviado pelo admin)
  API_URL — URL da API (parâmetro ou env API_URL; ex: Cloud proxy :8443 ou Central :5000)

Opções:
  --site-code CODE   Site code para assetId (ex: site1 → e2e-test-site1)
  --compose-dir DIR  Diretório do compose
  --oms-client-dir   Raiz do projeto client
  --logical-host-ip  IP do runtime para hosts lógicos (override de LOGICAL_HOST_INFLUX_URL)

Exemplo:
  API_URL=http://<cloud>:8443 bash install-oms-client.sh <TOKEN> --site-code site1
  bash install-oms-client.sh <TOKEN> http://<central>:5000 --site-code site1

A Central devolve: bundle (tenantId, assetId), Solace. O client só precisa do token.
O install faz pull das imagens do runtime antes de arrancar o compose.
OMS_SKIP_IMAGE_PULL=1 salta o pull (lab local com imagens já construídas). Nas VMs o pull mantém-se.
Se a Central não devolver Solace, usa SOLACE_HOST / SOLACE_PASSWORD do ambiente antes de pedir no terminal.
EOF
}

require_env_value() {
  local key="$1"
  local value="${2:-}"
  if [[ -z "$value" ]]; then
    echo "[erro] ${key} em falta na configuração. Abortar para evitar runtime incompleto." >&2
    exit 1
  fi
}

# curl do Git for Windows é MinGW: não escreve em /tmp do MSYS.
host_path() {
  if command -v cygpath >/dev/null 2>&1; then
    cygpath -w "$1"
  else
    printf '%s' "$1"
  fi
}

normalize_site_code() {
  local raw="${1:-}"
  local normalized
  normalized="$(echo "$raw" | sed -E 's/[^a-z0-9]+/-/g; s/^-+//; s/-+$//; s/-+/-/g')"
  [[ -n "$normalized" ]] && echo "$normalized" || echo "main"
}

is_interactive_tty() {
  [[ -t 0 && -t 1 ]]
}

is_generic_site_code() {
  local code="${1:-}"
  case "$code" in
    main|cliente|client|server|ubuntu|linux|vm|host|localhost)
      return 0
      ;;
    *)
      return 1
      ;;
  esac
}

confirm_yes_no() {
  local prompt="$1"
  local answer=""
  echo -n "$prompt"
  read -r answer || true
  case "${answer,,}" in
    y|yes|s|sim) return 0 ;;
    *) return 1 ;;
  esac
}

prompt_site_code_if_needed() {
  local suggested="$1"
  local selected="${SITE_CODE:-}"
  local raw_input=""

  if [[ -n "$selected" ]]; then
    SITE_CODE="$(normalize_site_code "${selected,,}")"
    return
  fi

  if ! is_interactive_tty; then
    SITE_CODE="$(normalize_site_code "$suggested")"
    return
  fi

  echo "[install] Cada VM deve ter um siteCode único dentro do tenant."
  echo "[install] Sugestão baseada no hostname atual: $suggested"

  while true; do
    echo -n "Site code para este asset [$suggested]: "
    read -r raw_input || true
    raw_input="${raw_input:-$suggested}"
    selected="$(normalize_site_code "${raw_input,,}")"

    if [[ -z "$selected" ]]; then
      echo "[erro] siteCode inválido. Tente novamente."
      continue
    fi

    if is_generic_site_code "$selected"; then
      echo "[aviso] '$selected' é genérico e pode colidir entre VMs."
      if confirm_yes_no "Usar mesmo assim? (s/N): "; then
        SITE_CODE="$selected"
        return
      fi
      continue
    fi

    SITE_CODE="$selected"
    return
  done
}

detect_primary_ip() {
  detect_runtime_lan_ip "${API_URL:-}"
}

extract_url_host() {
  local url="${1:-}"
  url="${url#*://}"
  local host="${url%%/*}"
  host="${host%%:*}"
  echo "$host"
}

is_docker_or_loopback_ip() {
  local ip="$1"
  [[ "$ip" == 127.* ]] && return 0
  [[ "$ip" == 172.17.* ]] && return 0
  [[ "$ip" == 172.18.* ]] && return 0
  [[ "$ip" == 169.254.* ]] && return 0
  return 1
}

detect_runtime_lan_ip() {
  local route_target=""
  if [[ -n "${1:-}" ]]; then
    route_target="$(extract_url_host "$1")"
  fi
  if [[ -z "$route_target" || "$route_target" == "localhost" ]]; then
    route_target="1.1.1.1"
  fi
  local ip=""
  if command -v ip >/dev/null 2>&1; then
    ip="$(ip -o -4 route get "$route_target" 2>/dev/null | awk '{for(i=1;i<=NF;i++) if($i=="src") {print $(i+1); exit}}')"
  fi
  if [[ -z "$ip" ]] && command -v hostname >/dev/null 2>&1; then
    local candidate
    for candidate in $(hostname -I 2>/dev/null); do
      if ! is_docker_or_loopback_ip "$candidate"; then
        ip="$candidate"
        break
      fi
    done
  fi
  echo "$ip"
}

while [[ $# -gt 0 ]]; do
  case "$1" in
    --site-code) SITE_CODE="$2"; shift 2 ;;
    --compose-dir) COMPOSE_DIR="$2"; shift 2 ;;
    --oms-client-dir) OMS_CLIENT_DIR="$2"; shift 2 ;;
    --logical-host-ip) LOGICAL_HOST_IP="$2"; shift 2 ;;
    -h|--help) usage; exit 0 ;;
    *)
      [[ -z "$TOKEN" ]] && TOKEN="$1" || { [[ -z "$API_URL" ]] && [[ "${1:0:1}" != "-" ]] && API_URL="$1"; }
      shift
      ;;
  esac
done

# API_URL: parâmetro posicional ou env. Se vazio, pedir interativamente.

# O6 (2026-11-18): detetar checkout local. Se o script corre de DENTRO de um checkout (OMSv2
# completo em client/scripts/, ou o OMS-Client standalone em scripts/), usa a arvore local em vez
# de clonar o repo publico — evita instalar codigo diferente do que se tem a mao. Respeita um
# COMPOSE_DIR explicito (so deteta se nao foi passado).
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]:-$0}")" && pwd)"
if [[ -z "${COMPOSE_DIR:-}" ]] && [[ -f "$SCRIPT_DIR/../compose/docker-compose.yml" ]]; then
  COMPOSE_DIR="$(cd "$SCRIPT_DIR/../compose" && pwd)"
  OMS_CLIENT_DIR="$(dirname "$COMPOSE_DIR")"
  echo "[install] Checkout local detetado em $OMS_CLIENT_DIR — a usar a arvore local (sem clone)."
fi

COMPOSE_DIR="${COMPOSE_DIR:-$OMS_CLIENT_DIR/compose}"
OMS_CLIENT_REPO="${OMS_CLIENT_REPO:-https://github.com/amsv-dev/OMS-Client.git}"

# Em root (edge do cliente) não há `sudo` no mínimo; fora de root, usa-se. $SUDO funciona nos dois.
SUDO=""; [[ "$(id -u 2>/dev/null)" != "0" ]] && command -v sudo >/dev/null 2>&1 && SUDO="sudo"

# apt-get resiliente ao lock do dpkg/apt. Num host acabado de provisionar, o unattended-upgrades
# e os timers apt-daily seguram o lock no 1.º boot; um `apt-get` sem espera aborta logo com
# "Could not get lock /var/lib/dpkg/lock-frontend" e a instalação falha de forma intermitente.
# DPKG::Lock::Timeout faz o apt-get ESPERAR (até 300s) que o lock liberte, em vez de abortar
# (apt moderno: Debian 11+/Ubuntu 20.04+; em versões sem suporte a opção é simplesmente ignorada).
oms_apt_get() {
  $SUDO apt-get -o DPKG::Lock::Timeout=300 "$@"
}

# Pré-requisitos: git, curl (instalar se Debian/Ubuntu)
if [[ -f /etc/debian_version ]]; then
  NEED_APT=
  command -v git >/dev/null 2>&1 || NEED_APT=1
  command -v curl >/dev/null 2>&1 || NEED_APT=1
  if [[ -n "$NEED_APT" ]]; then
    echo "[install] A instalar git e curl..."
    oms_apt_get update -y
    oms_apt_get install -y git curl ca-certificates
  fi
fi
command -v git >/dev/null 2>&1 || { echo "[erro] git não encontrado. Instale: sudo apt-get install git" >&2; exit 1; }
command -v curl >/dev/null 2>&1 || { echo "[erro] curl não encontrado. Instale: sudo apt-get install curl" >&2; exit 1; }

# Se o repo não existe, clonar (bootstrap: script pode ser executado via curl sem clone prévio)
if [[ ! -f "$COMPOSE_DIR/docker-compose.yml" ]]; then
  echo "[install] Repo não encontrado. A clonar $OMS_CLIENT_REPO para $OMS_CLIENT_DIR..."
  mkdir -p "$(dirname "$OMS_CLIENT_DIR")"
  git clone --depth 1 "$OMS_CLIENT_REPO" "$OMS_CLIENT_DIR"
  echo "[install] Clone concluído."
  chmod +x "$OMS_CLIENT_DIR"/scripts/*.sh "$OMS_CLIENT_DIR"/scripts/e2e/*.sh 2>/dev/null || true
fi

# Normalizar +x nos scripts (sync público / Windows→Linux muitas vezes perde o bit).
if [[ -d "$OMS_CLIENT_DIR/scripts" ]]; then
  chmod +x "$OMS_CLIENT_DIR"/scripts/*.sh "$OMS_CLIENT_DIR"/scripts/e2e/*.sh 2>/dev/null || true
fi

# Validar token
if [[ -z "$TOKEN" ]]; then
  echo -n "Token de onboarding: "
  read -r TOKEN
  [[ -z "$TOKEN" ]] && { echo "[erro] Token obrigatório." >&2; exit 1; }
fi

# API URL (necessário para chamar a Central)
if [[ -z "$API_URL" ]]; then
  echo -n "URL da API (Cloud proxy :8443 ou Central :5000): "
  read -r API_URL
  [[ -z "$API_URL" ]] && { echo "[erro] URL da API obrigatória." >&2; exit 1; }
fi
API_URL="${API_URL%/}"

SUGGESTED_SITE_CODE="$(normalize_site_code "$HOSTNAME_SHORT")"
prompt_site_code_if_needed "$SUGGESTED_SITE_CODE"
HOST_IP="$(detect_primary_ip)"

echo "[install] A obter dados da Central (token válido)..."
VALIDATE_URL="${API_URL}/api/console/validate"
[[ -n "$SITE_CODE" ]] && VALIDATE_URL="${VALIDATE_URL}?siteCode=${SITE_CODE}"
# A5 — o api-proxy da Central termina TLS com um cert INTERNO self-signed. Um cliente novo não o conhece,
# e o curl rejeita-o. Antes de validar o token, se a Central é https e o cert ainda não é de confiança,
# busca-se a CA do api-proxy por TOFU (<API_URL>/ca.crt, curl -k na 1.ª vez) e instala-se no trust do SO —
# o mesmo padrão do entrypoint do agente. A partir daí os curls (e o agente) verificam a cadeia a sério.
case "$API_URL" in
  https://*)
    if ! curl -fsS --max-time 8 -o /dev/null -H "X-Tenant-Token: $TOKEN" "$VALIDATE_URL" 2>/dev/null; then
      if curl -fsSk --max-time 10 "${API_URL%/}/ca.crt" -o /tmp/oms-apiproxy-ca.crt 2>/dev/null \
         && grep -q "BEGIN CERTIFICATE" /tmp/oms-apiproxy-ca.crt 2>/dev/null; then
        if command -v update-ca-certificates >/dev/null 2>&1; then
          $SUDO cp /tmp/oms-apiproxy-ca.crt /usr/local/share/ca-certificates/oms-apiproxy-ca.crt 2>/dev/null \
            && $SUDO update-ca-certificates >/dev/null 2>&1 \
            && echo "[install] CA interna do api-proxy instalada (TOFU de ${API_URL%/}/ca.crt)."
        fi
      else
        echo "[install][aviso] não consegui obter a CA do api-proxy (${API_URL%/}/ca.crt) — a validação pode falhar por TLS." >&2
      fi
    fi
    ;;
esac
RESPONSE="$(curl -fsS -H "X-Tenant-Token: $TOKEN" "$VALIDATE_URL")"

# Extrair campos do JSON (python3 ou jq)
extract_py() {
  local py="$1"
  local key="$2"
  printf '%s' "$RESPONSE" | "$py" -c "
import json,sys
d=json.load(sys.stdin)
keys=sys.argv[1].split('.')
v=d
for k in keys:
  v=v.get(k) if isinstance(v,dict) else None
  if v is None: break
sys.stdout.write('' if v is None else str(v))
" "$key" 2>/dev/null || true
}

extract_node() {
  local key="$1"
  printf '%s' "$RESPONSE" | OMS_JSON_KEY="$key" node -e '
let s="";
process.stdin.on("data", (d) => { s += d; });
process.stdin.on("end", () => {
  const d = JSON.parse(s);
  let v = d;
  for (const k of String(process.env.OMS_JSON_KEY || "").split(".")) {
    v = v && typeof v === "object" ? v[k] : undefined;
  }
  process.stdout.write(v == null ? "" : String(v));
});
' 2>/dev/null || true
}

extract() {
  local key="$1"
  local value=""
  if [[ -z "${_OMS_JSON_TOOL:-}" ]]; then
    if command -v jq >/dev/null 2>&1; then
      _OMS_JSON_TOOL=jq
    elif python3 -c 'import json' >/dev/null 2>&1; then
      _OMS_JSON_TOOL=python3
    elif python -c 'import json' >/dev/null 2>&1; then
      _OMS_JSON_TOOL=python
    elif command -v node >/dev/null 2>&1; then
      _OMS_JSON_TOOL=node
    else
      _OMS_JSON_TOOL=none
    fi
  fi
  case "$_OMS_JSON_TOOL" in
    jq) value="$(printf '%s' "$RESPONSE" | jq -r ".${key} // empty" 2>/dev/null || true)" ;;
    python3) value="$(extract_py python3 "$key")" ;;
    python) value="$(extract_py python "$key")" ;;
    node) value="$(extract_node "$key")" ;;
  esac
  if [[ "$value" == "null" ]]; then
    value=""
  fi
  printf '%s' "$value"
}

TENANT_ID="$(extract "runtimeIdentity.tenantId")"
ASSET_ID="$(extract "runtimeIdentity.assetId")"
TENANT_NAME="$(extract "tenantName")"
RUNTIME_ASSET_NAME="$(extract "runtimeAssetName")"
ISSUED_AT="$(extract "runtimeIdentity.issuedAtUtc")"
EXPIRES_AT="$(extract "runtimeIdentity.expiresAtUtc")"
NONCE="$(extract "runtimeIdentity.nonce")"
SIGNATURE="$(extract "runtimeIdentity.signature")"
SITE_CODE="$(extract "runtimeIdentity.siteCode")"
_SOLACE_HOST_ENV="${SOLACE_HOST:-}"
_SOLACE_USERNAME_ENV="${SOLACE_USERNAME:-}"
_SOLACE_PASSWORD_ENV="${SOLACE_PASSWORD:-}"
SOLACE_HOST="$(extract "solace.host")"
SOLACE_USERNAME="$(extract "solace.username")"
SOLACE_PASSWORD="$(extract "solace.password")"
# S21 — porta/TLS do bus que a Central manda (8883+TLS pós-S21). Sem isto o agente ficava no 1883 e, como
# o broker é 8883-only, não ligava. insecure-skip por agora (o CA-trust do cliente é o follow-up).
_EXTRACTED_SOLACE_PORT="$(extract "solace.port")"; [[ -n "$_EXTRACTED_SOLACE_PORT" ]] && SOLACE_PORT="$_EXTRACTED_SOLACE_PORT"
SOLACE_TLS="$(extract "solace.tls")"
SOLACE_TLS_INSECURE="$(extract "solace.tlsInsecure")"
[[ -z "$SOLACE_HOST" && -n "$_SOLACE_HOST_ENV" ]] && SOLACE_HOST="$_SOLACE_HOST_ENV"
[[ -z "$SOLACE_USERNAME" && -n "$_SOLACE_USERNAME_ENV" ]] && SOLACE_USERNAME="$_SOLACE_USERNAME_ENV"
[[ -z "$SOLACE_PASSWORD" && -n "$_SOLACE_PASSWORD_ENV" ]] && SOLACE_PASSWORD="$_SOLACE_PASSWORD_ENV"
unset _SOLACE_HOST_ENV _SOLACE_USERNAME_ENV _SOLACE_PASSWORD_ENV
RESPONSE_API_URL="$(extract "apiUrl")"
OBSERVABILITY_MODE="$(extract "observabilityPolicy.mode")"
MAX_SERVICES="$(extract "observabilityPolicy.maxServices")"
SERVICE_LIMIT_SCOPE="$(extract "observabilityPolicy.serviceLimitScope")"
COLLECTOR_PLACEMENT_STRATEGY="$(extract "observabilityPolicy.collectorPlacementStrategy")"
COLLECTOR_AUTO_SCALE_ENABLED="$(extract "observabilityPolicy.collectorAutoScaleEnabled")"

# Usar apiUrl da resposta se disponível
[[ -n "$RESPONSE_API_URL" ]] && API_URL="${RESPONSE_API_URL%/}"

OBSERVABILITY_MODE="distributed-logical-hosts"
MAX_SERVICES="${MAX_SERVICES:-25}"
SERVICE_LIMIT_SCOPE="${SERVICE_LIMIT_SCOPE:-total}"
COLLECTOR_PLACEMENT_STRATEGY="per-host-group"
COLLECTOR_AUTO_SCALE_ENABLED=false

if [[ -n "$LOGICAL_HOST_IP" ]]; then
  LOGICAL_HOST_INFLUX_URL="http://${LOGICAL_HOST_IP}:${CLIENT_INFLUXDB_HTTP_PORT:-8087}"
fi
if [[ -z "$LOGICAL_HOST_INFLUX_URL" ]]; then
  RUNTIME_LAN_IP="$(detect_runtime_lan_ip "$API_URL")"
  if [[ -z "$RUNTIME_LAN_IP" ]]; then
    echo "[erro] Não foi possível detetar IP LAN do runtime para LOGICAL_HOST_INFLUX_URL. Defina LOGICAL_HOST_INFLUX_URL ou --logical-host-ip." >&2
    exit 1
  fi
  LOGICAL_HOST_INFLUX_URL="http://${RUNTIME_LAN_IP}:${CLIENT_INFLUXDB_HTTP_PORT:-8087}"
fi
echo "[install] LOGICAL_HOST_INFLUX_URL=${LOGICAL_HOST_INFLUX_URL}"
# A InfluxDB local tem de aceitar escritas dos hosts lógicos REMOTOS, na mesma interface que o
# LOGICAL_HOST_INFLUX_URL anuncia. Em loopback (default do compose) o telegraf remoto apanha
# connection-refused e as métricas de host lógico nunca chegam. Derivar o bind do host do URL.
CLIENT_INFLUXDB_BIND_ADDR="${LOGICAL_HOST_INFLUX_URL#http://}"
CLIENT_INFLUXDB_BIND_ADDR="${CLIENT_INFLUXDB_BIND_ADDR#https://}"
CLIENT_INFLUXDB_BIND_ADDR="${CLIENT_INFLUXDB_BIND_ADDR%%:*}"
CLIENT_INFLUXDB_BIND_ADDR="${CLIENT_INFLUXDB_BIND_ADDR%%/*}"
[[ -z "$CLIENT_INFLUXDB_BIND_ADDR" ]] && CLIENT_INFLUXDB_BIND_ADDR="0.0.0.0"
echo "[install] CLIENT_INFLUXDB_BIND_ADDR=${CLIENT_INFLUXDB_BIND_ADDR} (InfluxDB local acessível aos hosts lógicos)"
echo "[install] Telegraf em cada host lógico: credenciais SSH (PEM) via Oramix Console (Cofre), não no .env." >&2

if [[ -z "$TENANT_ID" ]] || [[ -z "$ASSET_ID" ]]; then
  echo "[erro] Resposta inválida da API. Token pode estar expirado." >&2
  echo "$RESPONSE" | head -c 500
  exit 1
fi

require_env_value "API_URL" "$API_URL"
require_env_value "TOKEN" "$TOKEN"
require_env_value "TENANT_ID" "$TENANT_ID"
require_env_value "ASSET_ID" "$ASSET_ID"

# Validar bundle na API
echo "[install] A validar bundle..."
if command -v jq >/dev/null 2>&1; then
  VALIDATE_PAYLOAD="$(jq -cn \
    --arg token "$TOKEN" \
    --arg tenantId "$TENANT_ID" \
    --arg assetId "$ASSET_ID" \
    --arg siteCode "${SITE_CODE:-}" \
    --arg issuedAt "$ISSUED_AT" \
    --arg expiresAt "$EXPIRES_AT" \
    --arg nonce "$NONCE" \
    --arg signature "$SIGNATURE" \
    --arg hostname "${HOSTNAME_SHORT}" \
    --arg address "${HOST_IP}" \
    --arg runtimeHealthStatus "bootstrap-validated" \
    '{
      consoleToken: $token,
      activateRuntime: false,
      runtimeHealthStatus: $runtimeHealthStatus,
      bundle: {
        tenantId: $tenantId,
        assetId: $assetId,
        siteCode: $siteCode,
        issuedAtUtc: $issuedAt,
        expiresAtUtc: $expiresAt,
        nonce: $nonce,
        signatureVersion: "hmac-sha256-v1",
        signature: $signature
      },
      hostname: $hostname,
      address: $address,
      assetName: $hostname,
      instanceLabel: $hostname
    }')"
elif python3 -c 'import json' >/dev/null 2>&1; then
  VALIDATE_PAYLOAD="$(python3 - <<PY
import json
payload = {
  "consoleToken": "$TOKEN",
  "activateRuntime": False,
  "runtimeHealthStatus": "bootstrap-validated",
  "bundle": {
    "tenantId": "$TENANT_ID",
    "assetId": "$ASSET_ID",
    "siteCode": "${SITE_CODE:-}",
    "issuedAtUtc": "$ISSUED_AT",
    "expiresAtUtc": "$EXPIRES_AT",
    "nonce": "$NONCE",
    "signatureVersion": "hmac-sha256-v1",
    "signature": "$SIGNATURE"
  },
  "hostname": "${HOSTNAME_SHORT}",
  "address": "${HOST_IP}",
  "assetName": "${HOSTNAME_SHORT}",
  "instanceLabel": "${HOSTNAME_SHORT}"
}
print(json.dumps(payload))
PY
)"
elif command -v node >/dev/null 2>&1; then
  VALIDATE_PAYLOAD="$(
    INSTALL_JSON_MODE=validate \
    INSTALL_JSON_TOKEN="$TOKEN" \
    INSTALL_JSON_TENANT="$TENANT_ID" \
    INSTALL_JSON_ASSET="$ASSET_ID" \
    INSTALL_JSON_SITE="${SITE_CODE:-}" \
    INSTALL_JSON_ISSUED="$ISSUED_AT" \
    INSTALL_JSON_EXPIRES="$EXPIRES_AT" \
    INSTALL_JSON_NONCE="$NONCE" \
    INSTALL_JSON_SIGNATURE="$SIGNATURE" \
    INSTALL_JSON_HOSTNAME="$HOSTNAME_SHORT" \
    INSTALL_JSON_ADDRESS="$HOST_IP" \
    node -e '
const activate = process.env.INSTALL_JSON_MODE === "activate";
const payload = {
  consoleToken: process.env.INSTALL_JSON_TOKEN || "",
  activateRuntime: activate,
  runtimeHealthStatus: activate ? "active" : "bootstrap-validated",
  bundle: {
    tenantId: process.env.INSTALL_JSON_TENANT || "",
    assetId: process.env.INSTALL_JSON_ASSET || "",
    siteCode: process.env.INSTALL_JSON_SITE || "",
    issuedAtUtc: process.env.INSTALL_JSON_ISSUED || "",
    expiresAtUtc: process.env.INSTALL_JSON_EXPIRES || "",
    nonce: process.env.INSTALL_JSON_NONCE || "",
    signatureVersion: "hmac-sha256-v1",
    signature: process.env.INSTALL_JSON_SIGNATURE || "",
  },
  hostname: process.env.INSTALL_JSON_HOSTNAME || "",
  address: process.env.INSTALL_JSON_ADDRESS || "",
  assetName: process.env.INSTALL_JSON_HOSTNAME || "",
  instanceLabel: process.env.INSTALL_JSON_HOSTNAME || "",
};
if (activate) payload.runtimeCheckedAtUtc = new Date().toISOString();
process.stdout.write(JSON.stringify(payload));
'
  )"
else
  echo "[erro] jq, python3 ou node é obrigatório para gerar payload JSON de validação." >&2
  exit 1
fi
VALIDATE_BUNDLE_TMP="$(host_path "$(mktemp)")"
HTTP_CODE="$(
  curl -sS \
    -o "$VALIDATE_BUNDLE_TMP" \
    -w "%{http_code}" \
    -X POST "${API_URL}/api/console/runtime/validate-bundle" \
    -H "Content-Type: application/json" \
    -H "X-Tenant-Token: $TOKEN" \
    -d "$VALIDATE_PAYLOAD"
)"

if [[ "$HTTP_CODE" -lt 200 || "$HTTP_CODE" -ge 300 ]]; then
  if command -v jq >/dev/null 2>&1; then
    ERROR_MESSAGE="$(jq -r '.message // .validationError // empty' "$VALIDATE_BUNDLE_TMP" 2>/dev/null || true)"
  elif python3 -c 'import json' >/dev/null 2>&1; then
    ERROR_MESSAGE="$(python3 - <<PY 2>/dev/null || true
import json
import sys
try:
    data = json.load(open("$VALIDATE_BUNDLE_TMP"))
    print(data.get("message") or data.get("validationError") or "")
except Exception:
    print("")
PY
)"
  elif command -v node >/dev/null 2>&1; then
    ERROR_MESSAGE="$(INSTALL_JSON_FILE="$VALIDATE_BUNDLE_TMP" node -e '
const fs = require("fs");
try {
  const data = JSON.parse(fs.readFileSync(process.env.INSTALL_JSON_FILE, "utf8"));
  process.stdout.write(String(data.message || data.validationError || ""));
} catch (e) {
  process.stdout.write("");
}
')"
  else
    ERROR_MESSAGE=""
  fi
  if [[ -n "${ERROR_MESSAGE:-}" ]]; then
    echo "[erro] Validação do bundle falhou: $ERROR_MESSAGE" >&2
  else
    echo "[erro] Validação do bundle falhou (HTTP $HTTP_CODE)." >&2
  fi
  echo "[erro] Dica: para outra VM no mesmo tenant, use siteCode único (ex: --site-code vm2)." >&2
  rm -f "$VALIDATE_BUNDLE_TMP"
  exit 1
fi

if command -v jq >/dev/null 2>&1; then
  BOOTSTRAP_STAGE="$(jq -r '.stage // empty' "$VALIDATE_BUNDLE_TMP" 2>/dev/null || true)"
  ASSET_ACTION="$(jq -r '.assetAction // empty' "$VALIDATE_BUNDLE_TMP" 2>/dev/null || true)"
  IDENTITY_WARNING="$(jq -r '.identityWarning // empty' "$VALIDATE_BUNDLE_TMP" 2>/dev/null || true)"
else
  BOOTSTRAP_STAGE=""
  ASSET_ACTION=""
  IDENTITY_WARNING=""
fi

if [[ -n "$BOOTSTRAP_STAGE" ]]; then
  echo "[install] Runtime stage: $BOOTSTRAP_STAGE"
fi
if [[ -n "$ASSET_ACTION" ]]; then
  echo "[install] Runtime asset action: $ASSET_ACTION"
fi
if [[ -n "$IDENTITY_WARNING" ]]; then
  echo "[install][aviso] $IDENTITY_WARNING"
fi

rm -f "$VALIDATE_BUNDLE_TMP"

# Solace: pedir se a Central não devolveu (ou definir SOLACE_HOST via env)
if [[ -z "$SOLACE_HOST" ]]; then
  echo -n "Solace host (IP/hostname da Cloud): "
  read -r SOLACE_HOST
  [[ -z "$SOLACE_HOST" ]] && { echo "[erro] Solace host obrigatório." >&2; exit 1; }
fi
SOLACE_USERNAME="${SOLACE_USERNAME:-default}"
SOLACE_PASSWORD="${SOLACE_PASSWORD:-}"

if [[ -z "$SOLACE_PASSWORD" ]]; then
  echo -n "Solace password: "
  read -rs SOLACE_PASSWORD
  echo
fi

# Docker
if ! command -v docker &>/dev/null; then
  echo "[install] Docker não encontrado. A instalar..."
  if [[ -f /etc/debian_version ]]; then
    oms_apt_get update -y
    oms_apt_get install -y ca-certificates curl gnupg
    $SUDO install -m 0755 -d /etc/apt/keyrings
    curl -fsSL https://download.docker.com/linux/ubuntu/gpg | $SUDO gpg --dearmor -o /etc/apt/keyrings/docker.gpg
    echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/docker.gpg] https://download.docker.com/linux/ubuntu $(. /etc/os-release 2>/dev/null && echo $VERSION_CODENAME || echo jammy) stable" | $SUDO tee /etc/apt/sources.list.d/docker.list >/dev/null
    oms_apt_get update -y
    oms_apt_get install -y docker-ce docker-ce-cli containerd.io docker-buildx-plugin docker-compose-plugin
    $SUDO usermod -aG docker "$USER" 2>/dev/null || true
    echo "[install] Docker instalado."
    echo "[install] 1) Faça 'exit' nesta sessão SSH."
    echo "[install] 2) Volte a entrar na VM por SSH."
    echo "[install] 3) Execute o mesmo comando novamente (o script continuará a partir daqui)."
    exit 0
  else
    echo "[erro] Instalação automática só em Debian/Ubuntu." >&2
    exit 1
  fi
fi

# Compose
if [[ ! -f "$COMPOSE_DIR/docker-compose.yml" ]]; then
  echo "[erro] docker-compose.yml não encontrado em $COMPOSE_DIR" >&2
  echo "Obtenha o bundle client (compose, scripts, automation) em $OMS_CLIENT_DIR" >&2
  exit 1
fi

# Telegraf
if [[ ! -f "$COMPOSE_DIR/telegraf/telegraf.conf" ]] && [[ -f "$COMPOSE_DIR/telegraf.conf" ]]; then
  mkdir -p "$COMPOSE_DIR/telegraf"
  cp "$COMPOSE_DIR/telegraf.conf" "$COMPOSE_DIR/telegraf/telegraf.conf"
fi

# Network e volume
docker network create oms-shared-network 2>/dev/null || true
docker volume create compose_influxdb-local-data 2>/dev/null || true

# LOKI_URL: derivada do URL da Cloud/Central — o cliente NÃO fornece; Promtail envia logs por aqui.
# (Só se vier em env é que usamos; caso contrário derivamos do API_URL/SOLACE_HOST.)
if [[ -n "${LOKI_URL:-}" ]]; then
  : # já definido (env)
elif echo "$API_URL" | grep -qE ":${API_PROXY_PORT}/?$"; then
  LOKI_URL="${API_URL%/}/loki/api/v1/push"
else
  API_HOST="$(echo "$API_URL" | sed -E 's|https?://([^:/]+).*|\1|')"
  if [[ -n "$SOLACE_HOST" ]] && [[ "$API_HOST" == "$SOLACE_HOST" ]]; then
    LOKI_URL="http://${SOLACE_HOST}:${API_PROXY_PORT}/loki/api/v1/push"
  else
    LOKI_URL="http://${API_HOST}:${LOKI_PORT}/loki/api/v1/push"
  fi
fi
# Garantir que nunca fica vazia (fallback pelo mesmo host do API_URL)
if [[ -z "${LOKI_URL:-}" ]]; then
  API_HOST="$(echo "$API_URL" | sed -E 's|https?://([^:/]+).*|\1|')"
  LOKI_URL="http://${API_HOST}:${API_PROXY_PORT}/loki/api/v1/push"
fi

# .env
mkdir -p "$(dirname "$COMPOSE_DIR/.env")"
mkdir -p "$COMPOSE_DIR/secrets"
TOKEN_FILE_PATH="$COMPOSE_DIR/secrets/console-token.txt"
printf '%s' "$TOKEN" > "$TOKEN_FILE_PATH"
chmod 600 "$TOKEN_FILE_PATH" 2>/dev/null || true

# InfluxDB local secrets: gerar na 1ª instalação (não reutilizar defaults de lab em produção).
# Se o volume Influx já existir com setup antigo, manter os mesmos valores no .env.
if [[ -f "$COMPOSE_DIR/.env" ]] && grep -qE '^INFLUXDB_LOCAL_TOKEN=.+' "$COMPOSE_DIR/.env" 2>/dev/null; then
  INFLUXDB_LOCAL_TOKEN="$(grep -E '^INFLUXDB_LOCAL_TOKEN=' "$COMPOSE_DIR/.env" | head -1 | cut -d= -f2- | tr -d '"\r')"
  INFLUXDB_ADMIN_PASSWORD="$(grep -E '^INFLUXDB_ADMIN_PASSWORD=' "$COMPOSE_DIR/.env" | head -1 | cut -d= -f2- | tr -d '"\r')"
fi
if [[ -z "${INFLUXDB_LOCAL_TOKEN:-}" ]]; then
  INFLUXDB_LOCAL_TOKEN="$(openssl rand -hex 24 2>/dev/null || head -c 48 /dev/urandom | xxd -p -c 48)"
fi
if [[ -z "${INFLUXDB_ADMIN_PASSWORD:-}" ]]; then
  INFLUXDB_ADMIN_PASSWORD="$(openssl rand -hex 16 2>/dev/null || head -c 32 /dev/urandom | xxd -p -c 32)"
fi

cat > "$COMPOSE_DIR/.env" <<EOF
TENANT_ID=$TENANT_ID
TENANT_NAME=${TENANT_NAME:-}
ASSET_ID=$ASSET_ID
SITE_CODE=${SITE_CODE:-}
RUNTIME_ASSET_ID=$ASSET_ID
RUNTIME_ASSET_NAME=${RUNTIME_ASSET_NAME:-}
COLLECTOR_TYPE=telegraf
ORIGIN_SCOPE=local
SERVICE_TYPE=host
OBSERVABILITY_MODE=$OBSERVABILITY_MODE
MAX_SERVICES=$MAX_SERVICES
SERVICE_LIMIT_SCOPE=$SERVICE_LIMIT_SCOPE
COLLECTOR_PLACEMENT_STRATEGY=$COLLECTOR_PLACEMENT_STRATEGY
COLLECTOR_AUTO_SCALE_ENABLED=$COLLECTOR_AUTO_SCALE_ENABLED
OMS_COMPOSE_PROJECT_NAME=${OMS_COMPOSE_PROJECT_NAME:-compose}
OMS_COMPOSE_HOST_PROJECT_DIR=$COMPOSE_DIR
CENTRAL_API_URL=$API_URL
CONSOLE_TOKEN=$TOKEN
CONSOLE_TOKEN_FILE=/app/secrets/console-token.txt
CONSOLE_TOKEN_FALLBACKS=
LOGICAL_ASSET_SYNC_INTERVAL_SECONDS=60
LOGICAL_COLLECTOR_CONF_DIR=/app/telegraf-dynamic
LOGICAL_HOST_INFLUX_URL=$LOGICAL_HOST_INFLUX_URL
CLIENT_INFLUXDB_BIND_ADDR=$CLIENT_INFLUXDB_BIND_ADDR
LOGICAL_HOST_CONFIG_DIR=$LOGICAL_HOST_CONFIG_DIR
LOCAL_RUNTIME_API_PORT=5808
LOCAL_RUNTIME_API_URL=/runtime-local
LOKI_URL=$LOKI_URL
SOLACE__HOST=$SOLACE_HOST
SOLACE__PORT=$SOLACE_PORT
SOLACE__TLS=$SOLACE_TLS
SOLACE__TLS_INSECURE=$SOLACE_TLS_INSECURE
SOLACE__VPN=$SOLACE_VPN
SOLACE__USERNAME=$SOLACE_USERNAME
SOLACE__PASSWORD=$SOLACE_PASSWORD
ASPNETCORE_ENVIRONMENT=Production
CLIENT_IMAGE_REGISTRY=$CLIENT_IMAGE_REGISTRY
OMS_IMAGE_TAG=$OMS_IMAGE_TAG
INFLUXDB_ADMIN_PASSWORD=$INFLUXDB_ADMIN_PASSWORD
INFLUXDB_LOCAL_TOKEN=$INFLUXDB_LOCAL_TOKEN
INFLUXDB_LOCAL_ORG=client
INFLUXDB_LOCAL_BUCKET=metrics
EOF

# Hard fail se alguma chave obrigatória ficou vazia no .env (self-service must-have)
for required in TENANT_ID ASSET_ID CENTRAL_API_URL CONSOLE_TOKEN; do
  if ! grep -q "^${required}=.\\+" "$COMPOSE_DIR/.env"; then
    echo "[erro] .env inválido: ${required} vazio ou ausente. Abortar." >&2
    echo "[erro] Execute novamente com token/API corretos: bash scripts/install-oms-client.sh <TOKEN> <API_URL>" >&2
    exit 1
  fi
done

cd "$(dirname "$COMPOSE_DIR")"
if [[ "${OMS_SKIP_IMAGE_PULL:-}" == "1" ]]; then
  echo "[install] OMS_SKIP_IMAGE_PULL=1 — sem pull (imagens locais)."
else
  echo "[install] A atualizar imagens do runtime (pull)..."
  # O5 — rede de segurança: sob `set -euo pipefail`, um `pull access denied` (registo privado) ou uma
  # imagem ainda não publicada abortava a instalação INTEIRA aqui. O pull é best-effort: se falhar,
  # avisa e segue para o `up -d`, que arranca com as imagens em cache/locais. (OMS_SKIP_IMAGE_PULL=1
  # salta-o de propósito.) Se faltar mesmo uma imagem, o erro surge no `up -d`, com contexto claro.
  docker compose -p "${OMS_COMPOSE_PROJECT_NAME:-compose}" -f "$(basename "$COMPOSE_DIR")/docker-compose.yml" --env-file "$(host_path "$COMPOSE_DIR/.env")" pull \
    || echo "[install][aviso] pull falhou (registo privado sem acesso, ou imagem em falta) — a continuar com as imagens em cache. Se o arranque falhar por imagem em falta, verifica o acesso ao registo (ou usa OMS_SKIP_IMAGE_PULL=1 com imagens locais)."
fi

echo "[install] A arrancar stack..."
docker compose -p "${OMS_COMPOSE_PROJECT_NAME:-compose}" -f "$(basename "$COMPOSE_DIR")/docker-compose.yml" --env-file "$(host_path "$COMPOSE_DIR/.env")" up -d --remove-orphans

# Verificação runtime: customer-agent deve receber token e URL central já no container
runtime_env_dump="$(docker inspect client-customer-agent --format '{{range .Config.Env}}{{println .}}{{end}}' 2>/dev/null || true)"
if [[ -z "$runtime_env_dump" ]]; then
  echo "[erro] Não foi possível inspecionar o container client-customer-agent." >&2
  exit 1
fi
for required in CENTRAL_API_URL CONSOLE_TOKEN ASSET_ID RUNTIME_ASSET_ID; do
  if ! grep -q "^${required}=.\\+" <<<"$runtime_env_dump"; then
    echo "[erro] Runtime incompleto: ${required} não está definido no client-customer-agent." >&2
    echo "[erro] Verifique compose/.env e execute novamente o install self-service." >&2
    exit 1
  fi
done

echo "[install] A validar runtime health local antes da ativação..."
if ! docker ps --format '{{.Names}}' | grep -q '^client-customer-agent$'; then
  echo "[erro] customer-agent não está a correr; runtime activation não será concluída." >&2
  exit 1
fi

if ! bash "$OMS_CLIENT_DIR/scripts/runtime-smoke.sh"; then
  echo "[erro] Smoke gate falhou; runtime activation não será concluída." >&2
  exit 1
fi

echo "[install] A ativar runtime asset (catálogo + Grafana)..."
if command -v jq >/dev/null 2>&1; then
  ACTIVATE_PAYLOAD="$(jq -cn \
    --arg token "$TOKEN" \
    --arg tenantId "$TENANT_ID" \
    --arg assetId "$ASSET_ID" \
    --arg siteCode "${SITE_CODE:-}" \
    --arg issuedAt "$ISSUED_AT" \
    --arg expiresAt "$EXPIRES_AT" \
    --arg nonce "$NONCE" \
    --arg signature "$SIGNATURE" \
    --arg hostname "${HOSTNAME_SHORT}" \
    --arg address "${HOST_IP}" \
    --arg runtimeHealthStatus "active" \
    '{
      consoleToken: $token,
      activateRuntime: true,
      runtimeHealthStatus: $runtimeHealthStatus,
      runtimeCheckedAtUtc: (now | todateiso8601),
      bundle: {
        tenantId: $tenantId,
        assetId: $assetId,
        siteCode: $siteCode,
        issuedAtUtc: $issuedAt,
        expiresAtUtc: $expiresAt,
        nonce: $nonce,
        signatureVersion: "hmac-sha256-v1",
        signature: $signature
      },
      hostname: $hostname,
      address: $address,
      assetName: $hostname,
      instanceLabel: $hostname
    }')"
elif python3 -c 'import json' >/dev/null 2>&1; then
  ACTIVATE_PAYLOAD="$(python3 - <<PY
import json
from datetime import datetime, timezone
payload = {
  "consoleToken": "$TOKEN",
  "activateRuntime": True,
  "runtimeHealthStatus": "active",
  "runtimeCheckedAtUtc": datetime.now(timezone.utc).isoformat().replace("+00:00", "Z"),
  "bundle": {
    "tenantId": "$TENANT_ID",
    "assetId": "$ASSET_ID",
    "siteCode": "${SITE_CODE:-}",
    "issuedAtUtc": "$ISSUED_AT",
    "expiresAtUtc": "$EXPIRES_AT",
    "nonce": "$NONCE",
    "signatureVersion": "hmac-sha256-v1",
    "signature": "$SIGNATURE"
  },
  "hostname": "${HOSTNAME_SHORT}",
  "address": "${HOST_IP}",
  "assetName": "${HOSTNAME_SHORT}",
  "instanceLabel": "${HOSTNAME_SHORT}"
}
print(json.dumps(payload))
PY
)"
elif command -v node >/dev/null 2>&1; then
  ACTIVATE_PAYLOAD="$(
    INSTALL_JSON_MODE=activate \
    INSTALL_JSON_TOKEN="$TOKEN" \
    INSTALL_JSON_TENANT="$TENANT_ID" \
    INSTALL_JSON_ASSET="$ASSET_ID" \
    INSTALL_JSON_SITE="${SITE_CODE:-}" \
    INSTALL_JSON_ISSUED="$ISSUED_AT" \
    INSTALL_JSON_EXPIRES="$EXPIRES_AT" \
    INSTALL_JSON_NONCE="$NONCE" \
    INSTALL_JSON_SIGNATURE="$SIGNATURE" \
    INSTALL_JSON_HOSTNAME="$HOSTNAME_SHORT" \
    INSTALL_JSON_ADDRESS="$HOST_IP" \
    node -e '
const activate = process.env.INSTALL_JSON_MODE === "activate";
const payload = {
  consoleToken: process.env.INSTALL_JSON_TOKEN || "",
  activateRuntime: activate,
  runtimeHealthStatus: activate ? "active" : "bootstrap-validated",
  bundle: {
    tenantId: process.env.INSTALL_JSON_TENANT || "",
    assetId: process.env.INSTALL_JSON_ASSET || "",
    siteCode: process.env.INSTALL_JSON_SITE || "",
    issuedAtUtc: process.env.INSTALL_JSON_ISSUED || "",
    expiresAtUtc: process.env.INSTALL_JSON_EXPIRES || "",
    nonce: process.env.INSTALL_JSON_NONCE || "",
    signatureVersion: "hmac-sha256-v1",
    signature: process.env.INSTALL_JSON_SIGNATURE || "",
  },
  hostname: process.env.INSTALL_JSON_HOSTNAME || "",
  address: process.env.INSTALL_JSON_ADDRESS || "",
  assetName: process.env.INSTALL_JSON_HOSTNAME || "",
  instanceLabel: process.env.INSTALL_JSON_HOSTNAME || "",
};
if (activate) payload.runtimeCheckedAtUtc = new Date().toISOString();
process.stdout.write(JSON.stringify(payload));
'
  )"
else
  echo "[erro] jq, python3 ou node é obrigatório para gerar payload JSON de ativação." >&2
  exit 1
fi

ACTIVATE_TMP="$(host_path "$(mktemp)")"
ACTIVATE_HTTP_CODE="$(
  curl -sS \
    -o "$ACTIVATE_TMP" \
    -w "%{http_code}" \
    -X POST "${API_URL}/api/console/runtime/validate-bundle" \
    -H "Content-Type: application/json" \
    -d "$ACTIVATE_PAYLOAD"
)"
if [[ "$ACTIVATE_HTTP_CODE" -lt 200 || "$ACTIVATE_HTTP_CODE" -ge 300 ]]; then
  echo "[erro] Runtime activation falhou (HTTP $ACTIVATE_HTTP_CODE)." >&2
  rm -f "$ACTIVATE_TMP"
  exit 1
fi
if command -v jq >/dev/null 2>&1; then
  ACTIVATE_STAGE="$(jq -r '.stage // empty' "$ACTIVATE_TMP" 2>/dev/null || true)"
  ACTIVATE_ASSET_ACTION="$(jq -r '.assetAction // empty' "$ACTIVATE_TMP" 2>/dev/null || true)"
  [[ -n "$ACTIVATE_STAGE" ]] && echo "[install] Runtime stage: $ACTIVATE_STAGE"
  [[ -n "$ACTIVATE_ASSET_ACTION" ]] && echo "[install] Runtime asset action: $ACTIVATE_ASSET_ACTION"
fi
rm -f "$ACTIVATE_TMP"

ORAMIX_CONSOLE_PORT="${CLIENT_ORAMIX_CONSOLE_HTTP_PORT:-3122}"
CLIENT_IP="$(hostname -I 2>/dev/null | awk '{print $1}' || true)"
echo "[install] Concluído."
echo "[install] Oramix Console (UI): http://${CLIENT_IP:-localhost}:${ORAMIX_CONSOLE_PORT}/"
echo "[install] Proximo passo: abrir o Console e concluir o wizard do Vault (init/unseal + backup das keys)."
echo "[install] (CLI opcional, 1x): bash scripts/vault-ops.sh bootstrap"
echo "[install] Tenant: ${TENANT_NAME:-$TENANT_ID} ($TENANT_ID) | Asset: ${RUNTIME_ASSET_NAME:-$ASSET_ID} ($ASSET_ID)"
echo "[install] Telegraf em cada host: registe credenciais SSH no Oramix Console (Vault → Hosts)."
