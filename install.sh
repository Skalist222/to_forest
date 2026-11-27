#!/usr/bin/env bash
# myvpn: reproducible Xray installation on a fresh Debian/Ubuntu VPS.
set -Eeuo pipefail
umask 077
VERSION=v26.10.31
IP=""
STATE=/var/lib/myvpn/state.json
CONF=/etc/myvpn
EXPORT=/root/myvpn-client
BIN=/opt/myvpn/bin/xray
UNIT=/etc/systemd/system/myvpn.service
WORK=""
cleanup() { [[ -z "$WORK" ]] || rm -rf -- "$WORK"; }
trap cleanup EXIT
trap 'echo "ERROR at line $LINENO. See journalctl -u myvpn -n 80 --no-pager" >&2' ERR
fail() { echo "ERROR: $*" >&2; exit 1; }
while (($#)); do
  case "$1" in
    --ip) [[ $# -ge 2 ]] || fail 'Missing IPv4'; IP=$2; shift 2;;
    --version) [[ $# -ge 2 ]] || fail 'Missing version'; VERSION=v${2#v}; shift 2;;
    --help|-h) echo 'Usage: sudo bash install.sh [--ip PUBLIC_IPV4] [--version v26.10.31]'; exit 0;;
    *) fail "Unknown argument: $1";;
  esac
done
[[ $EUID -eq 0 ]] || fail 'Run as root or with sudo.'
[[ "$VERSION" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'Invalid Xray version.'
[[ -f /etc/os-release ]] || fail 'Linux required.'
. /etc/os-release
[[ "$ID" == ubuntu || "$ID" == debian ]] || fail 'Supported OS: Debian or Ubuntu.'
[[ -d /run/systemd/system ]] || fail 'A running systemd is required.'
case "$(uname -m)" in
  x86_64) ARCH=64;; aarch64|arm64) ARCH=arm64-v8a;; *) fail 'Supported architecture: x86_64 or ARM64.';;
esac
exec 9>/run/lock/myvpn-install.lock
flock -n 9 || fail 'Another installation is running.'
export DEBIAN_FRONTEND=noninteractive
apt-get update -q
apt-get install -y --no-install-recommends ca-certificates curl unzip openssl python3 iproute2 util-linux
if [[ -z "$IP" ]]; then
  IP=$(curl -4fsS --connect-timeout 8 --max-time 15 https://api.ipify.org || curl -4fsS --connect-timeout 8 --max-time 15 https://ifconfig.me/ip) || fail 'Cannot detect IPv4. Use --ip.'
fi
python3 - "$IP" <<'PY'
import ipaddress,sys
try:
    a=ipaddress.IPv4Address(sys.argv[1])
    if not a.is_global or a.is_multicast: raise ValueError()
except ValueError: sys.exit('Use a public unicast IPv4 address with --ip.')
PY
# Do not replace unrelated services using these ports.
for port in 443 8445; do
  listeners=$(ss -H -ltnp "sport = :$port")
  if [[ -n "$listeners" ]]; then
    pid=$(systemctl show myvpn.service -p MainPID --value 2>/dev/null || true)
    [[ "$pid" =~ ^[1-9][0-9]*$ ]] || fail "TCP $port is occupied: $listeners"
    while IFS= read -r line; do
      [[ "$line" == *"pid=$pid,"* ]] || fail "TCP $port is occupied by another service: $line"
    done <<< "$listeners"
  fi
done
WORK=$(mktemp -d)
BASE="https://github.com/XTLS/Xray-core/releases/download/$VERSION/Xray-linux-$ARCH.zip"
fetch() { curl --proto '=https' --proto-redir '=https' -fLsS --retry 3 --connect-timeout 10 --max-time 180 "$1" -o "$2"; }
echo "[1/5] Downloading Xray $VERSION ($ARCH)"
fetch "$BASE" "$WORK/xray.zip"
fetch "$BASE.dgst" "$WORK/xray.zip.dgst"
EXPECTED=$(awk -F '= ' '/256=/ {print $2}' "$WORK/xray.zip.dgst" | tr -d '\r')
[[ "$EXPECTED" =~ ^[0-9a-fA-F]{64}$ ]] || fail 'Invalid release SHA-256 file.'
printf '%s  %s\n' "${EXPECTED,,}" "$WORK/xray.zip" | sha256sum --check --status || fail 'Xray checksum mismatch.'
unzip -q "$WORK/xray.zip" xray -d "$WORK"
chmod 0755 "$WORK/xray"
"$WORK/xray" version
if ! getent passwd myvpn >/dev/null; then
  useradd --system --user-group --home-dir /nonexistent --shell /usr/sbin/nologin myvpn
fi
[[ "$(id -u myvpn)" != 0 && "$(id -g myvpn)" != 0 ]] || fail 'Unsafe myvpn account.'
GROUP=$(id -gn myvpn)
install -d -m 0755 /opt/myvpn /opt/myvpn/bin
install -d -m 0700 /var/lib/myvpn "$EXPORT"
install -d -m 0750 -o root -g "$GROUP" "$CONF"

echo '[2/5] Generating persistent credentials and client profiles'
python3 - "$WORK" "$STATE" "$IP" <<'PY'
import json, os, re, secrets, subprocess, sys, uuid
from pathlib import Path
from urllib.parse import urlencode, quote
work, state_file, ip = Path(sys.argv[1]), Path(sys.argv[2]), sys.argv[3]
xray = work/'xray'
def run(*args):
    return subprocess.check_output([str(a) for a in args], text=True).strip()
def write(name, data):
    p=work/name
    p.write_text(json.dumps(data, ensure_ascii=False, indent=2)+'\n' if not isinstance(data,str) else data, encoding='utf-8')
    p.chmod(0o600)
def new_certificate():
    subprocess.run(['openssl','req','-x509','-newkey','rsa:2048','-sha256','-nodes','-days','365',
                    '-subj',f'/CN={ip}','-addext',f'subjectAltName=IP:{ip}',
                    '-addext','basicConstraints=critical,CA:FALSE',
                    '-addext','keyUsage=critical,digitalSignature,keyEncipherment',
                    '-addext','extendedKeyUsage=serverAuth',
                    '-keyout',str(work/'tls.key'),'-out',str(work/'tls.crt')],check=True,
                   stdout=subprocess.DEVNULL,stderr=subprocess.DEVNULL)
    return (work/'tls.crt').read_text(),(work/'tls.key').read_text()
if state_file.exists():
    state=json.loads(state_file.read_text())
    if state.get('schema')!=1: raise SystemExit('Unknown state schema')
else:
    lines=run(xray,'x25519')
    private=re.search(r'^\s*Private\s*Key\s*:\s*([\w-]+)\s*$',lines,re.M|re.I)
    public=re.search(r'^\s*(?:Password(?:\s*\(Public\s*Key\))?|Public\s*Key)\s*:\s*([\w-]+)\s*$',lines,re.M|re.I)
    if not private or not public: raise SystemExit('Cannot parse xray x25519 output; no credentials printed.')
    state={'schema':1,'uuid':str(uuid.uuid4()),'private_key':private[1],'public_key':public[1],
           'short_id':secrets.token_hex(8),'path':'/'+secrets.token_hex(12)+'/'}
uuid.UUID(state['uuid'])
for key in ('private_key','public_key'):
    if not re.fullmatch(r'[A-Za-z0-9_-]{43}',state[key]): raise SystemExit('Invalid X25519 key')
if not re.fullmatch(r'[0-9a-f]{16}',state['short_id']): raise SystemExit('Invalid short ID')
if not state['path'].startswith('/'): raise SystemExit('Invalid XHTTP path')
renew=state.get('ip')!=ip or not state.get('tls_cert') or not state.get('tls_key')
if not renew:
    (work/'tls.crt').write_text(state['tls_cert'])
    renew=subprocess.run(['openssl','x509','-checkend','2592000','-noout','-in',str(work/'tls.crt')],stdout=subprocess.DEVNULL).returncode!=0
if renew:
    state['tls_cert'],state['tls_key']=new_certificate()
state['ip']=ip
(work/'tls.crt').write_text(state['tls_cert'])
(work/'tls.key').write_text(state['tls_key'])
pin=run('openssl','x509','-in',work/'tls.crt','-noout','-fingerprint','-sha256').split('=',1)[1].replace(':','').lower()
path=state['path']; uid=state['uuid']; sni='github.com'
def transport(security, settings):
    return {'network':'xhttp','security':security,security+'Settings':settings,
            'xhttpSettings':{'path':path,'mode':'auto'}}
reality_server={'show':False,'target':sni+':443','xver':0,'serverNames':[sni],
                'privateKey':state['private_key'],'shortIds':[state['short_id']]}
tls_server={'minVersion':'1.2','alpn':['h2','http/1.1'],'certificates':[{
    'certificate':state['tls_cert'].splitlines(),'key':state['tls_key'].splitlines()}]}
def inbound(port,tag,stream):
    return {'listen':'0.0.0.0','port':port,'protocol':'vless','tag':tag,
            'settings':{'clients':[{'id':uid,'email':'myvpn'}],'decryption':'none'},'streamSettings':stream}
server={'log':{'loglevel':'warning','access':'none'},'inbounds':[
    inbound(443,'reality',transport('reality',reality_server)),
    inbound(8445,'tls',transport('tls',tls_server))],
    'outbounds':[{'protocol':'freedom','tag':'direct'},{'protocol':'blackhole','tag':'blocked'}],
    'routing':{'domainStrategy':'IPOnDemand','rules':[
      {'type':'field','ip':['0.0.0.0/8','10.0.0.0/8','100.64.0.0/10','127.0.0.0/8','169.254.0.0/16','172.16.0.0/12','192.168.0.0/16','224.0.0.0/4','240.0.0.0/4','::/128','::1/128','fc00::/7','fe80::/10','ff00::/8'],'outboundTag':'blocked'}]}}
write('config.json',server)
real_client={'serverName':sni,'fingerprint':'chrome','password':state['public_key'],'shortId':state['short_id'],'spiderX':'/'}
tls_client={'serverName':ip,'fingerprint':'chrome','alpn':['h2','http/1.1'],'pinnedPeerCertSha256':pin}
def client(port,security,settings):
    return {'log':{'loglevel':'warning'},'inbounds':[{'listen':'127.0.0.1','port':10808,'protocol':'socks',
            'settings':{'auth':'noauth','udp':True},'tag':'socks'}],
            'outbounds':[{'protocol':'vless','tag':'proxy','settings':{'vnext':[{'address':ip,'port':port,
              'users':[{'id':uid,'encryption':'none'}]}]},'streamSettings':transport(security,settings)}]}
write('reality.json',client(443,'reality',real_client))
write('tls.json',client(8445,'tls',tls_client))
params={'encryption':'none','security':'reality','sni':sni,'fp':'chrome','pbk':state['public_key'],
        'sid':state['short_id'],'spx':'/','type':'xhttp','path':path,'mode':'auto'}
link=f'vless://{uid}@{ip}:443?{urlencode(params,quote_via=quote)}#myvpn-REALITY'
write('reality-link.txt',link+'\n')
write('connection.txt',f'IPv4: {ip}\nUUID: {uid}\nXHTTP path: {path}\nREALITY port: 443\nREALITY SNI: {sni}\nREALITY public key/password: {state["public_key"]}\nREALITY shortId: {state["short_id"]}\nTLS port: 8445\nTLS serverName: {ip}\nTLS leaf SHA256: {pin}\nSOCKS5: 127.0.0.1:10808\n')
write('state.json',state)
PY

echo '[3/5] Validating server and client JSON'
for file in config.json reality.json tls.json; do
  "$WORK/xray" run -test -config "$WORK/$file"
done
# Keep the previously working files until the staged configuration passes validation.
for file in "$BIN" "$CONF/config.json" "$UNIT"; do
  if [[ -f "$file" ]]; then cp -p "$file" "$WORK/old-$(basename "$file")"; fi
done
WAS_ACTIVE=0
if systemctl is-active --quiet myvpn; then WAS_ACTIVE=1; fi
install -m 0755 "$WORK/xray" "$BIN.new"
mv -f "$BIN.new" "$BIN"
install -m 0640 -o root -g "$GROUP" "$WORK/config.json" "$CONF/config.json.new"
mv -f "$CONF/config.json.new" "$CONF/config.json"
cat > "$WORK/myvpn.service" <<EOF
[Unit]
Description=MyVPN (Xray)
Wants=network-online.target
After=network-online.target

[Service]
Type=simple
User=myvpn
Group=$GROUP
ExecStart=$BIN run -config $CONF/config.json
Restart=on-failure
RestartSec=3s
AmbientCapabilities=CAP_NET_BIND_SERVICE
CapabilityBoundingSet=CAP_NET_BIND_SERVICE
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectHome=true
UMask=0077
LimitNOFILE=65536

[Install]
WantedBy=multi-user.target
EOF
install -m 0644 "$WORK/myvpn.service" "$UNIT"
systemctl daemon-reload
echo '[4/5] Starting myvpn.service'
if ! systemctl restart myvpn || ! (sleep 2; systemctl is-active --quiet myvpn && ss -H -ltn 'sport = :443' | grep -q . && ss -H -ltn 'sport = :8445' | grep -q .); then
  journalctl -u myvpn -n 30 --no-pager >&2 || true
  systemctl stop myvpn || true
  for file in "$BIN" "$CONF/config.json" "$UNIT"; do
    old="$WORK/old-$(basename "$file")"
    if [[ -f "$old" ]]; then cp -p "$old" "$file"; else rm -f "$file"; fi
  done
  systemctl daemon-reload
  if ((WAS_ACTIVE)); then systemctl start myvpn || true; fi
  fail 'Service failed to start; previous files restored.'
fi
# Save state before connectivity checks so a repeat never loses the generated identity.
install -m 0600 "$WORK/state.json" "$STATE.new"
mv -f "$STATE.new" "$STATE"
for file in reality.json tls.json reality-link.txt connection.txt; do
  install -m 0600 "$WORK/$file" "$EXPORT/$file"
done
systemctl enable myvpn
if command -v ufw >/dev/null && LC_ALL=C ufw status | grep -q '^Status: active'; then
  ufw allow 443/tcp
  ufw allow 8445/tcp
fi

echo '[5/5] Testing both tunnels via temporary local SOCKS5 clients'
# Local tests verify authentication, encryption and outbound traffic; they do not prove external reachability.
python3 - "$WORK" "$BIN" <<'PY'
import json, socket, subprocess, sys, time
from pathlib import Path
work, binary=Path(sys.argv[1]),sys.argv[2]
failed=[]
for name in ('reality','tls'):
    config=json.loads((work/(name+'.json')).read_text())
    with socket.socket() as sock:
        sock.bind(('127.0.0.1',0)); port=sock.getsockname()[1]
    config['inbounds'][0]['port']=port
    config['outbounds'][0]['settings']['vnext'][0]['address']='127.0.0.1'
    test=work/('test-'+name+'.json'); test.write_text(json.dumps(config))
    with (work/('test-'+name+'.log')).open('w+') as log:
        proc=subprocess.Popen([binary,'run','-config',str(test)],stdout=log,stderr=log)
        try:
            for i in range(30):
                if proc.poll() is not None: break
                try:
                    with socket.create_connection(('127.0.0.1',port),timeout=.2): break
                except OSError: time.sleep(.2)
            success=False
            if proc.poll() is None:
                for url in ('https://example.com/','https://www.cloudflare.com/cdn-cgi/trace'):
                    ret=subprocess.run(['curl','-fsS','--noproxy','','--socks5-hostname',f'127.0.0.1:{port}',
                      '--connect-timeout','8','--max-time','20','-o','/dev/null',url],stdout=subprocess.DEVNULL)
                    if ret.returncode==0: success=True; break
            print(f'{name}: '+('OK' if success else 'FAIL'),flush=True)
            if not success:
                failed.append(name); log.seek(0); print(log.read()[-3000:],file=sys.stderr)
        finally:
            if proc.poll() is None:
                proc.terminate()
                try: proc.wait(timeout=5)
                except subprocess.TimeoutExpired: proc.kill(); proc.wait()
if failed: sys.exit('Local tunnel tests failed: '+', '.join(failed))
PY
printf '\nMyVPN is active. Client profiles: %s\nBackup (SECRET): %s\n' "$EXPORT" "$STATE"
printf 'Allow inbound TCP 443 and 8445 in the VPS provider firewall.\n'
printf 'Read the primary VLESS link: sudo cat %s/reality-link.txt\n' "$EXPORT"
