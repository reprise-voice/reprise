#!/bin/bash
# Runs inside the Kamailio image for tls-carrier.sh: /cfg is the config
# directory. Sets up a throwaway CA and carrier stand-ins, runs Kamailio on
# tls-carrier.cfg, sends one request per case and checks what each stand-in got.
set -u
W=/tmp/w; rm -rf $W; mkdir -p $W/certs $W/db
cd $W
# A throwaway CA; carrier certs for good.test; a self-signed cert like a phone's.
openssl req -x509 -newkey rsa:2048 -nodes -keyout ca.key -out ca.crt -days 2 -subj /CN=test-ca 2>/dev/null
mk() { # name, san
  openssl req -newkey rsa:2048 -nodes -keyout $1.key -out $1.csr -subj /CN=$1 2>/dev/null
  printf "subjectAltName=%s\n" "$2" > $1.ext
  openssl x509 -req -in $1.csr -CA ca.crt -CAkey ca.key -CAcreateserial -out $1.crt -days 2 -extfile $1.ext 2>/dev/null
}
mk good.test DNS:good.test
openssl req -x509 -newkey rsa:2048 -nodes -keyout self.key -out self.crt -days 2 -subj /CN=phone 2>/dev/null
cp good.test.crt certs/cert.pem; cp good.test.key certs/key.pem
# The test CA joins the system ones, in the hashed directory and in the
# bundle file, so the profiles load as many CAs as on a real SBC.
cp ca.crt /etc/ssl/certs/test-ca.pem
openssl rehash /etc/ssl/certs 2>/dev/null
cat ca.crt >> /etc/ssl/certs/ca-certificates.crt
echo "127.0.0.1 good.test bad.test" >> /etc/hosts

# Stand-in carriers: each port records what reached it.
serve() { # port cert key
  (sleep 120 | openssl s_server -quiet -accept $1 -cert $2 -key $3 > s$1.out 2> s$1.err &)
}
serve 5061 good.test.crt good.test.key   # by name, right name
serve 5063 good.test.crt good.test.key   # by name, wrong name (bad.test)
serve 5065 good.test.crt good.test.key   # carrier by address, name learned
serve 5067 self.crt self.key             # not a carrier (a phone): default profile
serve 5069 self.crt self.key             # carrier by address, nothing learned, untrusted
serve 5071 self.crt self.key             # by name, from Kamailio itself, untrusted

# Trusted list: 127.0.0.1 is a global carrier (group 3) on 5065 and 5069 only.
cat > db/version <<'X'
table_name(string) table_version(int)
address:6
X
cat > db/address <<'X'
id(int,auto) grp(int) ip_addr(string) mask(int) port(int) tag(string,null)
1:3:127.0.0.1:32:5065:
2:3:127.0.0.1:32:5069:
X

# The section under test, as it is in tls-role.cfg.
cp /cfg/tls-carrier.cfg carriers.cfg
cp /cfg/tls.cfg tls.cfg
sed -i "s#/etc/kazoo/kamailio/certs/#$W/certs/#" tls.cfg

cat > k.cfg <<X
#!KAMAILIO
#!substdef "!MY_HOSTNAME!sbc.test!g"
debug=3
use_dns_cache=no
log_stderror=yes
# About as many processes as the SBC runs, started with the entrypoint's
# options (-m 64 -M 16 -x tlsf): every process has its own TLS contexts, and
# the TLSF allocator does not zero what it hands out.
children=64
tcp_children=64
enable_tls=yes
listen=udp:127.0.0.1:5060
listen=tls:127.0.0.1:5062
mpath="/usr/lib64/kamailio/modules/"
loadmodule "kex.so"
loadmodule "tm.so"
loadmodule "tmx.so"
loadmodule "sl.so"
loadmodule "pv.so"
loadmodule "xlog.so"
loadmodule "textops.so"
loadmodule "siputils.so"
loadmodule "rr.so"
loadmodule "db_text.so"
loadmodule "permissions.so"
loadmodule "evrexec.so"
loadmodule "uac.so"
loadmodule "tls.so"
modparam("tls", "config", "$W/tls.cfg")
modparam("tls", "xavp_cfg", "tls")
# as tls-role.cfg sets them
modparam("tls", "low_mem_threshold1", 1)
modparam("tls", "low_mem_threshold2", 1)
modparam("permissions", "db_url", "text://$W/db")
modparam("permissions", "db_mode", 1)
modparam("permissions", "load_backends", 1)
modparam("evrexec", "exec", "name=evrexec:init;wait=2000000;workers=1;")
include_file "$W/carriers.cfg"

request_route {
    xlog("L_INFO", "TEST relaying \$rm to \$ru\n");
    route(TLS_CARRIER_PROFILE);
    t_on_failure("FAIL");
    if (!t_relay()) { xlog("L_INFO", "TEST t_relay failed for \$ru\n"); }
    exit;
}
failure_route[FAIL] { xlog("L_INFO", "TEST failed \$ru: \$T_reply_code\n"); }
event_route[tm:local-request] { route(TLS_CARRIER_PROFILE_LOCAL); }
event_route[evrexec:init] {
    \$uac_req(method) = "OPTIONS";
    \$uac_req(ruri) = "sip:good.test:5071;transport=tls";
    \$uac_req(turi) = "sip:good.test:5071;transport=tls";
    \$uac_req(furi) = "sip:test@sbc.test";
    uac_req_send();
}
onsend_route { route(TLS_CARRIER_LEARN); }
X
kamailio -c -f k.cfg > check.log 2>&1; echo "config check exit $?"; grep -E "ERROR|CRITICAL|WARNING" check.log | head -10

kamailio -DD -E -m 64 -M 16 -x tlsf -w /tmp -f k.cfg > kam.log 2>&1 &
sleep 8
grep -q "processes (at least)" kam.log && grep -o "processes (at least): [0-9]*" kam.log
if ! kill -0 $(pgrep -o kamailio) 2>/dev/null; then
  echo "FAIL  kamailio did not start"
  grep -E "ERROR|CRITICAL" kam.log | head -10
  exit 1
fi
send() { # ruri
  local cid=$RANDOM$RANDOM
  local msg
  msg=$(printf 'OPTIONS %s SIP/2.0\r\nVia: SIP/2.0/UDP 127.0.0.1:5099;branch=z9hG4bK%s\r\nMax-Forwards: 70\r\nFrom: <sip:t@127.0.0.1>;tag=%s\r\nTo: <%s>\r\nCall-ID: %s\r\nCSeq: 1 OPTIONS\r\nContent-Length: 0\r\n\r\nX' "$1" $cid $cid "$1" $cid)
  printf '%s' "${msg%X}" > /tmp/m
  cat /tmp/m > /dev/udp/127.0.0.1/5060
}
send "sip:a@127.0.0.1:5069;transport=tls"   # before anything is learned
sleep 2
send "sip:a@good.test:5061;transport=tls"
sleep 2
send "sip:a@127.0.0.1:5065;transport=tls"
sleep 2
send "sip:a@127.0.0.1:5067;transport=tls"
sleep 2
send "sip:a@bad.test:5063;transport=tls"
sleep 6
fail=0
expect() { # port, test, count, what
  local got
  got=$(grep -c '^OPTIONS' s$1.out || true)
  if [ "$got" "$2" "$3" ]; then
    echo "ok    $1  $4 (requests: $got)"
  else
    echo "FAIL  $1  $4 (requests: $got, expected $2 $3)"
    fail=1
  fi
}
expect 5061 -eq 1 "carrier by name, matching certificate"
expect 5063 -eq 0 "carrier by a name its certificate does not hold"
expect 5065 -eq 1 "carrier by address, name learned"
expect 5067 -eq 1 "no carrier: default profile"
expect 5069 -eq 0 "carrier by address, untrusted certificate"
expect 5071 -eq 0 "carrier by name, from Kamailio itself, untrusted certificate"
grep -q "certificate verify failed (sni: bad.test)" kam.log || { echo "FAIL  5063 refused for another reason"; fail=1; }
grep -q "certificate verify failed (sni: good.test)" kam.log || { echo "FAIL  5071 refused for another reason"; fail=1; }
grep -q "profile carrier name 'good.test'" kam.log || { echo "FAIL  no request used the carrier profile with a name"; fail=1; }
if [ $fail = 1 ]; then
  echo "== kamailio"
  grep -E "TEST|tls to carrier|certificate verify|ERROR" kam.log | grep -v -E "tcp_read_req|src addr|dst addr" | cut -c1-200 | head -40
fi
exit $fail
