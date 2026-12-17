#!/usr/bin/env bash
#
# Install a renewed TLS certificate in Traefik, without a window where it has
# none.
#
#   ./scripts/renew-cert.sh <certificate> <private-key> [options]
#
# The certificate is the CA's .cer/.crt/.pem, in PEM, DER or PKCS#7, with or
# without its chain; the key is the .key/.pem, in PEM or DER, encrypted or not
# (openssl asks for the passphrase -- Traefik needs it decrypted).
#
#   --chain FILE     the CA's intermediate bundle, when the certificate lacks
#                    it. Without one the issuer is fetched from the URL the
#                    certificate names.
#   --ca-file FILE   verify against this root instead of the system trust
#                    store (a private CA, or a test).
#   --connect ADDR   check the served certificate at ADDR (or ADDR:PORT)
#                    instead of resolving the hostname -- e.g. the VPS's IP
#                    when DNS is unreliable.
#   --dry-run        check and convert, change nothing.
#   -y, --yes        do not ask before deploying.
#
# Settings (DOMAIN, the subdomains, the traefik stack name) come from
# bootstrap.env, as for bootstrap.sh. Run it from wherever docker reaches the
# manager: on the manager itself, or through a docker context.
#
# Docker secrets are immutable, so a renewal used to mean removing Traefik and
# its secrets and recreating both: every site down meanwhile, and down for good
# if the create failed. Instead this checks everything first, creates new
# secrets named after their content, points Traefik at them and checks what it
# then serves. The previous secrets stay until the new certificate is seen
# being served, and a failed check puts them back.
set -euo pipefail
cd "$(dirname "$0")/.."

ENV_FILE="${ENV_FILE:-bootstrap.env}"
SECRET_DIR="${SECRET_DIR:-traefik/secret}"

RED=$'\033[31m'; YELLOW=$'\033[33m'; GREEN=$'\033[32m'; BOLD=$'\033[1m'; OFF=$'\033[0m'
[[ -t 1 ]] || { RED=""; YELLOW=""; GREEN=""; BOLD=""; OFF=""; }

info()  { printf '%s==>%s %s\n' "$BOLD" "$OFF" "$*"; }
ok()    { printf '%s  ok%s %s\n' "$GREEN" "$OFF" "$*"; }
skip()  { printf '    -- %s\n' "$*"; }
warn()  { printf '%swarn%s %s\n' "$YELLOW" "$OFF" "$*" >&2; }
die()   { printf '%sfail%s %s\n' "$RED" "$OFF" "$*" >&2; exit 1; }
have()  { command -v "$1" >/dev/null 2>&1; }

usage() { awk 'NR>1 && /^#/ { sub(/^# ?/, ""); print; next } NR>1 { exit }' "${BASH_SOURCE[0]}"; }

confirm() {
  local reply def="${2:-no}" hint="[y/N]"
  [[ "$def" == yes ]] && hint="[Y/n]"
  (( YES )) && return 0
  [[ -t 0 ]] || return 1
  read -rp "    $1 $hint: " reply
  reply="${reply:-$def}"
  [[ "$reply" =~ ^[Yy] ]]
}

CERT_IN="" KEY_IN="" CHAIN_IN="" CA_FILE="" CONNECT="" DRY_RUN=0 YES=0
while (( $# )); do
  case "$1" in
    --chain)    CHAIN_IN="${2:?--chain needs a file}"; shift ;;
    --ca-file)  CA_FILE="${2:?--ca-file needs a file}"; shift ;;
    --connect)  CONNECT="${2:?--connect needs an address}"; shift ;;
    --dry-run)  DRY_RUN=1 ;;
    -y|--yes)   YES=1 ;;
    -h|--help)  usage; exit 0 ;;
    -*)         die "unknown option: $1 (see --help)" ;;
    *)
      if   [[ -z "$CERT_IN" ]]; then CERT_IN="$1"
      elif [[ -z "$KEY_IN"  ]]; then KEY_IN="$1"
      else die "unexpected argument: $1"
      fi ;;
  esac
  shift
done
[[ -n "$CERT_IN" && -n "$KEY_IN" ]] || { usage >&2; exit 2; }
for f in "$CERT_IN" "$KEY_IN" ${CHAIN_IN:+"$CHAIN_IN"} ${CA_FILE:+"$CA_FILE"}; do
  [[ -f "$f" ]] || die "$f does not exist"
done
have openssl || die "openssl is needed"

# Parsed rather than sourced, as bootstrap.sh does: an exported value wins, and
# nothing in the file can execute.
if [[ -f "$ENV_FILE" ]]; then
  while IFS= read -r line || [[ -n "$line" ]]; do
    [[ "$line" =~ ^[[:space:]]*(#|$) ]] && continue
    key="${line%%=*}"; val="${line#*=}"
    [[ "$key" =~ ^[A-Za-z_][A-Za-z0-9_]*$ ]] || continue
    [[ -n "${!key:-}" ]] || export "$key=$val"
  done < "$ENV_FILE"
fi
[[ -n "${DOMAIN:-}" ]] || die "DOMAIN is not set: run from the repository root with $ENV_FILE present, or export it"
TRAEFIK_STACK="${TRAEFIK_STACK:-traefik}"
OLD_CRT_SECRET="${TLS_CRT_SECRET:-liaxum_crt}"
OLD_KEY_SECRET="${TLS_KEY_SECRET:-liaxum_key}"

# Every name Traefik answers for. A certificate that misses one deploys fine
# and fails only when someone opens that site.
HOSTS=()
for sub in "${VPN_SUBDOMAIN:-vpn}" "${FILES_SUBDOMAIN:-files}" "${MONITOR_SUBDOMAIN:-monitor}" "${MCP_SUBDOMAIN:-mcp}"; do
  HOSTS+=("$sub.$DOMAIN")
done

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
chmod 700 "$WORK"

file_hash() {
  if   have sha256sum; then sha256sum "$1" | cut -c1-12
  elif have shasum;    then shasum -a 256 "$1" | cut -c1-12
  else openssl dgst -sha256 "$1" | awk '{print substr($NF, 1, 12)}'
  fi
}

# Write every certificate in $1 to $2/N.pem, one per file, whatever the
# encoding. CAs ship PEM, DER and PKCS#7 under the same .cer extension, so ask
# openssl rather than trusting the name.
split_certs() {
  local in="$1" dir="$2" pem="$WORK/split.pem"
  mkdir -p "$dir"
  : > "$pem"
  if grep -q -- '-----BEGIN PKCS7-----' "$in" 2>/dev/null; then
    openssl pkcs7 -in "$in" -print_certs > "$pem" 2>/dev/null || true
  elif grep -q -- '-----BEGIN CERTIFICATE-----' "$in" 2>/dev/null; then
    cp "$in" "$pem"
  elif openssl x509 -inform DER -in "$in" -out "$pem" 2>/dev/null; then
    :
  else
    openssl pkcs7 -inform DER -in "$in" -print_certs > "$pem" 2>/dev/null || true
  fi
  # Keep the armoured blocks only: bundles often carry "subject=" lines and
  # other text between them, which Traefik would be handed verbatim.
  awk -v dir="$dir" '
    /-----BEGIN CERTIFICATE-----/ { n++; out = dir "/" n ".pem"; on = 1 }
    on { print > out }
    /-----END CERTIFICATE-----/ { on = 0; close(out) }
  ' "$pem"
  ls "$dir"/*.pem >/dev/null 2>&1
}

pubkey_of_cert() { openssl x509 -in "$1" -noout -pubkey 2>/dev/null; }
subj()           { openssl x509 -in "$1" -noout -subject_hash 2>/dev/null; }
iss()            { openssl x509 -in "$1" -noout -issuer_hash 2>/dev/null; }
self_signed()    { [[ "$(subj "$1")" == "$(iss "$1")" ]]; }
fingerprint()    { openssl x509 -in "$1" -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2; }

# ---------------------------------------------------------------- checks ---

info "checking the new certificate"

# The key first: it identifies which certificate in the file is the leaf.
key_pem="$WORK/key.pem"
encrypted=0
grep -q 'ENCRYPTED' "$KEY_IN" 2>/dev/null && encrypted=1
if (( encrypted )); then
  # Traefik cannot ask for a passphrase, so the stored copy is decrypted.
  # openssl asks on the terminal; its errors are kept, they say what was wrong.
  [[ -t 0 ]] || die "$KEY_IN is encrypted, and there is no terminal to ask for its passphrase on"
  ( umask 077; openssl pkey -in "$KEY_IN" -out "$key_pem" ) \
    || die "could not decrypt $KEY_IN (wrong passphrase?)"
else
  ( umask 077
    openssl pkey -in "$KEY_IN" -out "$key_pem" 2>/dev/null \
      || openssl pkey -inform DER -in "$KEY_IN" -out "$key_pem" 2>/dev/null ) \
    || die "$KEY_IN is not a private key openssl can read (tried PEM and DER)"
fi
key_pub="$(openssl pkey -in "$key_pem" -pubout 2>/dev/null)"
ok "private key read$( (( encrypted )) && printf ' and decrypted (Traefik cannot ask for a passphrase)')"

split_certs "$CERT_IN" "$WORK/in" || die "$CERT_IN holds no certificate openssl can read (tried PEM, DER and PKCS#7)"
[[ -n "$CHAIN_IN" ]] && { split_certs "$CHAIN_IN" "$WORK/chain" || die "$CHAIN_IN holds no certificate"; }

# The leaf is the certificate for this key, wherever it sits in the file.
leaf=""
for c in "$WORK"/in/*.pem; do
  [[ "$(pubkey_of_cert "$c")" == "$key_pub" ]] && { leaf="$c"; break; }
done
[[ -n "$leaf" ]] || die "no certificate in $CERT_IN matches $KEY_IN: they are not a pair. Check that the key is the one this certificate was issued for."
ok "certificate and key are a pair"

# Everything else that came with it, plus --chain, is a candidate
# intermediate. Roots are dropped: clients bring their own, and sending one
# only costs bytes in every handshake.
pool="$WORK/pool"; mkdir -p "$pool"
n=0
for c in "$WORK"/in/*.pem "$WORK"/chain/*.pem; do
  [[ -f "$c" && "$c" != "$leaf" ]] || continue
  self_signed "$c" && continue
  n=$((n + 1)); cp "$c" "$pool/$n.pem"
done

# Order the chain by walking issuers up from the leaf, fetching what is
# missing from the address the certificate itself names (Authority
# Information Access) -- the same file the CA ships, from the CA.
chain=("$leaf")
cur="$leaf"
fetched=0
for depth in 1 2 3 4 5; do
  self_signed "$cur" && break
  want="$(iss "$cur")" next=""
  for c in "$pool"/*.pem; do
    [[ -f "$c" ]] || continue
    [[ "$(subj "$c")" == "$want" ]] && { next="$c"; break; }
  done
  if [[ -z "$next" ]]; then
    url="$(openssl x509 -in "$cur" -noout -text 2>/dev/null \
           | grep -o 'CA Issuers - URI:[^[:space:]]*' | head -1 | sed 's/CA Issuers - URI://')" || true
    [[ -n "$url" ]] || break
    have curl || { warn "curl is needed to fetch the issuer from $url"; break; }
    curl -fsSL --max-time 20 "$url" -o "$WORK/issuer.raw" 2>/dev/null \
      || { warn "could not fetch the issuer from $url"; break; }
    split_certs "$WORK/issuer.raw" "$WORK/fetched$depth" \
      || { warn "fetched $url but it holds no certificate"; break; }
    next="$WORK/fetched$depth/1.pem"
    fetched=$((fetched + 1))
  fi
  self_signed "$next" && break
  chain+=("$next")
  cur="$next"
done

if (( ${#chain[@]} < 2 )); then
  die "only the leaf certificate is available, and its issuer could not be found or fetched. Browsers would cope; Go clients -- tailscale reaching headscale among them -- would not. Pass the CA's intermediate bundle with --chain."
fi
(( fetched )) && ok "fetched $fetched intermediate certificate(s) from the issuer URL the certificate names"

fullchain="$WORK/fullchain.pem"
cat "${chain[@]}" > "$fullchain"
cat "${chain[@]:1}" > "$WORK/intermediates.pem"

# Against the trust store clients use. Without this, a chain that only looks
# complete ships, and the failure shows up on the next tailscale restart.
verify_args=(-untrusted "$WORK/intermediates.pem")
[[ -n "$CA_FILE" ]] && verify_args=(-CAfile "$CA_FILE" "${verify_args[@]}")
if ! out="$(openssl verify "${verify_args[@]}" "$leaf" 2>&1)"; then
  hint=""
  printf '%s' "$out" | grep -q 'unable to get local issuer' \
    && hint=" The root it chains to is not in this machine's trust store: either a certificate is missing from the chain (pass --chain), or the CA is private (pass --ca-file with its root)."
  printf '%s' "$out" | grep -q 'certificate has expired' && hint=" A certificate in the chain has expired."
  die "the chain does not verify: $(printf '%s' "$out" | grep -m1 -i 'error' | sed 's/^error [^:]*: *//').$hint"
fi
ok "chain verifies (${#chain[@]} certificates, root excluded)"

# Names, matched the way TLS clients match: a wildcard covers one label.
sans="$(openssl x509 -in "$leaf" -noout -text 2>/dev/null \
        | grep -o 'DNS:[^,[:space:]]*' | sed 's/^DNS://')" || sans=""
covers() {
  local host="$1" n
  while IFS= read -r n; do
    [[ -n "$n" ]] || continue
    [[ "$n" == "$host" ]] && return 0
    [[ "$n" == '*.'* && "${host#*.}" == "${n#\*.}" && "${host%%.*}" != "$host" ]] && return 0
  done <<<"$sans"
  return 1
}
missing=()
for h in "${HOSTS[@]}"; do covers "$h" || missing+=("$h"); done
(( ${#missing[@]} == 0 )) \
  || die "the certificate does not cover ${missing[*]} (it names: $(printf '%s' "$sans" | tr '\n' ' '))"
ok "covers ${HOSTS[*]}"

openssl x509 -in "$leaf" -noout -checkend 0 >/dev/null 2>&1 || die "the certificate has already expired"
expiry="$(openssl x509 -in "$leaf" -noout -enddate 2>/dev/null | cut -d= -f2)"
if ! openssl x509 -in "$leaf" -noout -checkend $((30 * 86400)) >/dev/null 2>&1; then
  warn "it expires within 30 days ($expiry): is this really the renewed one?"
else
  ok "valid until $expiry"
fi

# The leaf currently deployed, as far as CRT_FILE says. Used to tell a re-run
# from a renewal, and to confirm a rollback.
old_leaf_fp=""
if [[ -n "${CRT_FILE:-}" && -f "$CRT_FILE" ]] && split_certs "$CRT_FILE" "$WORK/old"; then
  old_leaf_fp="$(fingerprint "$WORK/old/1.pem")"
fi
same_cert=0
[[ -n "$old_leaf_fp" && "$old_leaf_fp" == "$(fingerprint "$leaf")" ]] && same_cert=1

# Renewing with the same key keeps whatever that key was exposed to valid for
# another term, which defeats half the point of renewing.
if (( ! same_cert )) && [[ -n "${KEY_FILE:-}" && -f "$KEY_FILE" ]]; then
  if [[ "$(openssl pkey -in "$KEY_FILE" -pubout 2>/dev/null)" == "$key_pub" ]]; then
    warn "this certificate uses the SAME private key as the current one ($KEY_FILE). If that key was ever exposed -- committed, copied, shared -- renewing with it keeps it valid. Ask the CA to issue against a new key (a fresh CSR)."
    confirm "Install it anyway?" no || die "stopped; nothing was changed"
  fi
fi

hash="$(file_hash "$fullchain")"
NEW_CRT_SECRET="liaxum_crt_$hash"
NEW_KEY_SECRET="liaxum_key_$hash"
stamp="$(date +%Y%m%d)"
crt_out="$SECRET_DIR/${stamp}_${hash}_fullchain.pem"
key_out="$SECRET_DIR/${stamp}_${hash}_key.pem"

if (( DRY_RUN )); then
  info "dry run: nothing changed"
  printf '    would write   %s\n    and           %s\n' "$crt_out" "$key_out"
  printf '    would create  secrets %s and %s\n' "$NEW_CRT_SECRET" "$NEW_KEY_SECRET"
  printf '    would move    %s from %s to them, and check what it serves\n' "${TRAEFIK_STACK}_core" "$OLD_CRT_SECRET"
  exit 0
fi

# ------------------------------------------------------------------- swap ---

have docker || die "docker is needed"
[[ "$(docker info --format '{{.Swarm.LocalNodeState}}' 2>/dev/null)" == active ]] \
  || die "docker does not reach a swarm manager here ($(docker context show 2>/dev/null || echo default)). Run this on the manager, or with a docker context pointing at it."

# Saved beside the old ones, so CRT_FILE/KEY_FILE always name what is
# deployed, and bootstrap.sh recreates the same secrets on a rebuild.
mkdir -p "$SECRET_DIR"
( umask 077; cp "$fullchain" "$crt_out"; cp "$key_pem" "$key_out" )
ok "saved $crt_out and $key_out"

secret_exists() { docker secret inspect "$1" >/dev/null 2>&1; }
for pair in "$NEW_CRT_SECRET:$crt_out" "$NEW_KEY_SECRET:$key_out"; do
  name="${pair%%:*}"; file="${pair#*:}"
  if secret_exists "$name"; then
    skip "secret $name exists"
  else
    docker secret create --label renewed-by=renew-cert.sh "$name" "$file" >/dev/null
    ok "created secret $name"
  fi
done

# Rewrite one KEY=value in bootstrap.env, keeping every other line and the
# file's permissions. Not sed -i: its flags differ between GNU and BSD.
set_env() {
  local k="$1" v="$2" tmp
  [[ -f "$ENV_FILE" ]] || { ( umask 077; : > "$ENV_FILE" ); }
  tmp="$(mktemp "$ENV_FILE.XXXXXX")"
  awk -v k="$k" -v v="$v" '
    index($0, k "=") == 1 { print k "=" v; done = 1; next }
    { print }
    END { if (!done) print k "=" v }
  ' "$ENV_FILE" > "$tmp"
  chmod 600 "$tmp"
  mv "$tmp" "$ENV_FILE"
}

deploy_traefik() {
  TLS_CRT_SECRET="$1" TLS_KEY_SECRET="$2" \
    docker stack deploy --detach=true -c traefik/compose.yml "$TRAEFIK_STACK" >/dev/null
}

# What the first host serves, as a fingerprint, or nothing.
# Bounded where coreutils' timeout exists: an unreachable address would
# otherwise hold each attempt for the OS's whole connect timeout.
served() {
  local host="${HOSTS[0]}" addr="${CONNECT:-${HOSTS[0]}}" t=()
  [[ "$addr" == *:* ]] || addr="$addr:443"
  have timeout && t=(timeout 10)
  # ${t[@]+...}: bash 3.2, macOS's, calls an empty array unbound under set -u.
  ${t[@]+"${t[@]}"} openssl s_client -connect "$addr" -servername "$host" </dev/null 2>/dev/null \
    | openssl x509 -noout -fingerprint -sha256 2>/dev/null | cut -d= -f2
}

already=0
[[ "$OLD_CRT_SECRET" == "$NEW_CRT_SECRET" ]] && already=1
if (( already )); then
  skip "Traefik is already set to $NEW_CRT_SECRET; checking that it serves it"
else
  printf '\n    Traefik restarts to pick up the new secrets: its sites drop for a few\n    seconds (host-mode ports cannot be handed over live).\n\n'
  confirm "Switch ${TRAEFIK_STACK}_core to the new certificate now?" yes || die "stopped; the new secrets exist but Traefik still uses the old ones"

  info "switching traefik"
  set_env TLS_CRT_SECRET "$NEW_CRT_SECRET"
  set_env TLS_KEY_SECRET "$NEW_KEY_SECRET"
  set_env CRT_FILE "$crt_out"
  set_env KEY_FILE "$key_out"
  deploy_traefik "$NEW_CRT_SECRET" "$NEW_KEY_SECRET"
fi

want="$(fingerprint "$leaf")"
printf '    waiting for %s to serve it' "${CONNECT:-${HOSTS[0]}}"
got=""
for i in $(seq 1 "${RENEW_WAIT:-30}"); do
  got="$(served)" || got=""
  [[ "$got" == "$want" ]] && break
  printf '.'
  sleep 3
done
printf '\n'

if [[ "$got" != "$want" ]]; then
  if [[ "$OLD_CRT_SECRET" != "$NEW_CRT_SECRET" ]]; then
    warn "Traefik is not serving the new certificate (it serves ${got:-nothing}). Putting the previous secrets back."
    set_env TLS_CRT_SECRET "$OLD_CRT_SECRET"
    set_env TLS_KEY_SECRET "$OLD_KEY_SECRET"
    [[ -n "${CRT_FILE:-}" ]] && set_env CRT_FILE "$CRT_FILE"
    [[ -n "${KEY_FILE:-}" ]] && set_env KEY_FILE "$KEY_FILE"
    deploy_traefik "$OLD_CRT_SECRET" "$OLD_KEY_SECRET"
    # Confirmed like the switch: a rollback that is only in the spec is not
    # one. Without CRT_FILE there is no fingerprint to wait for.
    if [[ -n "$old_leaf_fp" ]]; then
      printf '    waiting for the previous certificate to be served again'
      back=""
      for i in $(seq 1 "${RENEW_WAIT:-30}"); do
        back="$(served)" || back=""
        [[ "$back" == "$old_leaf_fp" ]] && break
        printf '.'
        sleep 3
      done
      printf '\n'
      if [[ "$back" == "$old_leaf_fp" ]]; then
        ok "the previous certificate is served again"
      else
        warn "could not confirm the previous certificate is served (seeing ${back:-nothing}). Check 'docker service ps ${TRAEFIK_STACK}_core'."
      fi
    fi
  fi
  die "the new certificate was not seen being served. Check 'docker service ps ${TRAEFIK_STACK}_core --no-trunc' and Traefik's logs. If the name does not resolve from here, pass --connect with the VPS's address. The new secrets and files are kept for a retry."
fi
ok "Traefik serves the new certificate (sha256 ${want:0:23}...)"
(( already )) && { ok "already installed; nothing to do"; exit 0; }

# Keep the pair just replaced, for a quick way back; drop anything older this
# script made. A secret still in use refuses removal, which is the safe outcome.
for s in $(docker secret ls --filter label=renewed-by=renew-cert.sh --format '{{.Name}}' 2>/dev/null); do
  case "$s" in
    "$NEW_CRT_SECRET"|"$NEW_KEY_SECRET"|"$OLD_CRT_SECRET"|"$OLD_KEY_SECRET") continue ;;
  esac
  docker secret rm "$s" >/dev/null 2>&1 && skip "removed old secret $s"
done

ok "done. The previous pair ($OLD_CRT_SECRET, $OLD_KEY_SECRET) is kept; to go back:"
printf '      TLS_CRT_SECRET=%s TLS_KEY_SECRET=%s docker stack deploy -c traefik/compose.yml %s\n' \
  "$OLD_CRT_SECRET" "$OLD_KEY_SECRET" "$TRAEFIK_STACK"
printf '    and set the same two names in %s.\n' "$ENV_FILE"
