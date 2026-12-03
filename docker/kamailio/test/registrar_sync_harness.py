"""Plays Kazoo's side of Kamailio's registrar sync, for registrar-sync.sh.

Standard library only: it talks to the broker through LavinMQ's HTTP API.
It answers authn_req as Kazoo's registrar would, registers phones over UDP
with digest authentication, records the live reg_success Kamailio publishes,
and publishes reg_sync as a restarting ecallmgr does, collecting the replays
sent back to its own queue.

    python3 registrar_sync_harness.py scenario   the checks below
    python3 registrar_sync_harness.py sync NAME  one sync to queue NAME
    python3 registrar_sync_harness.py ready QUEUE  wait until QUEUE has a consumer

The scenario prints one line per check and exits 1 if any failed. Kamailio's
own log is checked by the shell script, by the queue name each sync used.

The Kamailio under test runs with REGISTRAR_SYNC_TIMER_INTERVAL (usrloc's
write-back timer) set to WRITE_BACK_S, so a binding stays out of the
location table long enough to be seen missing from a replay.
"""

import base64
import hashlib
import json
import os
import random
import socket
import sys
import threading
import time
import urllib.error
import urllib.request
import uuid

BROKER = os.environ.get("HARNESS_BROKER_API", "http://lavinmq:15672/api")
CREDENTIALS = os.environ.get("HARNESS_BROKER_CREDENTIALS", "test:test")
KAMAILIO = os.environ.get("HARNESS_KAMAILIO", "kamailio")
REALM = "sync.test"
PASSWORD = "harness-secret"
ACCOUNT_ID = "0123456789abcdef0123456789abcdef"
WRITE_BACK_S = int(os.environ.get("HARNESS_WRITE_BACK_S", "20"))

AUTHN_QUEUE = "harness-authn"
LIVE_QUEUE = "harness-live"

FAILURES = []


def check(ok, what):
    print(("ok   " if ok else "FAIL ") + what, flush=True)
    if not ok:
        FAILURES.append(what)


# -- broker, through the HTTP API ---------------------------------------------

def api(method, path, body=None):
    headers = {
        "Authorization": "Basic " + base64.b64encode(CREDENTIALS.encode()).decode(),
        "Content-Type": "application/json",
    }
    data = None if body is None else json.dumps(body).encode()
    request = urllib.request.Request(BROKER + path, data=data, headers=headers, method=method)
    with urllib.request.urlopen(request, timeout=10) as response:
        text = response.read().decode()
        return json.loads(text) if text else None


def declare_queue(name, exchange, routing_key):
    api("PUT", "/queues/%2F/" + name, {"durable": False, "auto_delete": False})
    api("POST", "/bindings/%2F/e/" + exchange + "/q/" + name, {"routing_key": routing_key})


def publish(exchange, routing_key, payload):
    properties = {"content_type": "application/json"}
    if "Msg-ID" in payload:
        properties["message_id"] = payload["Msg-ID"]
    api("POST", "/exchanges/%2F/" + exchange + "/publish",
        {"routing_key": routing_key, "payload": json.dumps(payload),
         "payload_encoding": "string", "properties": properties})


def get(queue, count=100):
    messages = api("POST", "/queues/%2F/" + queue + "/get",
                   {"count": count, "ack_mode": "reject_requeue_false", "encoding": "auto"})
    return [json.loads(m["payload"]) for m in messages or []]


def headers():
    return {"App-Name": "registrar-sync-harness", "App-Version": "1",
            "Node": "harness@localhost", "Msg-ID": str(uuid.uuid4())}


# -- Kazoo's registrar: authn_req -> authn_resp -------------------------------

def answer_authn(stop):
    while not stop.is_set():
        for request in get(AUTHN_QUEUE):
            if request.get("Event-Name") != "authn_req":
                continue
            user = request.get("Auth-User")
            reply = dict(headers())
            reply.update({
                "Event-Category": "directory", "Event-Name": "authn_resp",
                "Msg-ID": request["Msg-ID"],
                "Auth-Password": PASSWORD, "Auth-Method": "password",
                "Custom-Channel-Vars": {
                    "Account-ID": ACCOUNT_ID, "Authorizing-ID": "device-" + user,
                    "Username": user, "Realm": REALM,
                },
            })
            publish("targeted", request["Server-ID"], reply)
        time.sleep(0.05)


# -- a phone ------------------------------------------------------------------

class Phone:
    def __init__(self, user):
        self.user = user
        self.kamailio = socket.gethostbyname(KAMAILIO)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("0.0.0.0", 0))
        self.sock.connect((self.kamailio, 5060))
        self.ip, self.port = self.sock.getsockname()
        self.call_id = uuid.uuid4().hex
        self.tag = uuid.uuid4().hex[:8]
        self.cseq = 0
        self.sock.settimeout(1.0)

    def request(self, authorization=None, expires=600):
        self.cseq += 1
        lines = [
            "REGISTER sip:%s SIP/2.0" % REALM,
            "Via: SIP/2.0/UDP %s:%d;branch=z9hG4bK%s;rport" % (self.ip, self.port, uuid.uuid4().hex[:16]),
            "Max-Forwards: 70",
            "From: <sip:%s@%s>;tag=%s" % (self.user, REALM, self.tag),
            "To: <sip:%s@%s>" % (self.user, REALM),
            "Call-ID: %s" % self.call_id,
            "CSeq: %d REGISTER" % self.cseq,
            "Contact: <sip:%s@%s:%d>" % (self.user, self.ip, self.port),
            "Expires: %d" % expires,
            "User-Agent: registrar-sync-harness",
        ]
        if authorization:
            lines.append("Authorization: " + authorization)
        lines += ["Content-Length: 0", "", ""]
        self.sock.send("\r\n".join(lines).encode())

    def final_response(self, deadline):
        while time.time() < deadline:
            try:
                data = self.sock.recv(65535).decode(errors="replace")
            except socket.timeout:
                continue
            head = data.split("\r\n")
            if not head[0].startswith("SIP/2.0 "):
                continue  # a keepalive OPTIONS from the registrar
            if "CSeq: %d REGISTER" % self.cseq not in data:
                continue
            code = int(head[0].split()[1])
            if code >= 200:
                return code, data
        return None, None

    def register(self, expires=600):
        self.request(expires=expires)
        code, response = self.final_response(time.time() + 15)
        if code != 401:
            return code
        challenge = [l for l in response.split("\r\n") if l.lower().startswith("www-authenticate:")][0]
        params = dict(p.strip().split("=", 1) for p in challenge.split("Digest", 1)[1].split(","))
        nonce = params["nonce"].strip('"')
        uri = "sip:%s" % REALM
        ha1 = hashlib.md5(("%s:%s:%s" % (self.user, REALM, PASSWORD)).encode()).hexdigest()
        ha2 = hashlib.md5(("REGISTER:%s" % uri).encode()).hexdigest()
        digest = hashlib.md5(("%s:%s:%s" % (ha1, nonce, ha2)).encode()).hexdigest()
        self.request('Digest username="%s", realm="%s", nonce="%s", uri="%s", response="%s", algorithm=MD5'
                     % (self.user, REALM, nonce, uri, digest), expires=expires)
        code, _ = self.final_response(time.time() + 15)
        return code


# -- ecallmgr's side of the sync ----------------------------------------------

def sync(queue, settle=4.0, timeout=30.0):
    """Publish reg_sync naming QUEUE, collect what comes back until it has
    been quiet for SETTLE seconds."""
    declare_queue(queue, "targeted", queue)
    request = dict(headers())
    request.update({"Event-Category": "directory", "Event-Name": "reg_sync", "Server-ID": queue})
    publish("registrar", "registration.sync", request)
    replies, quiet_since, start = [], time.time(), time.time()
    while time.time() - start < timeout:
        got = get(queue)
        if got:
            replies += got
            quiet_since = time.time()
        elif time.time() - quiet_since >= settle:
            break
        time.sleep(0.2)
    return {r.get("Username"): r for r in replies if r.get("Event-Name") == "reg_success"}


def live_events():
    return {e.get("Username"): e for e in get(LIVE_QUEUE) if e.get("Event-Name") == "reg_success"}


def scenario():
    declare_queue(AUTHN_QUEUE, "registrar", "authn.endpoint.req.#")
    declare_queue(LIVE_QUEUE, "registrar", "registration.success.#")
    stop = threading.Event()
    threading.Thread(target=answer_authn, args=(stop,), daemon=True).start()
    try:
        # 1. An empty table: the replay ends on an empty page, which is not a
        #    failure (the shell checks the log for harness-sync-empty).
        replayed = sync("harness-sync-empty")
        check(replayed == {}, "an empty location table replays nothing")

        # 2. A phone registers; the live reg_success carries Registered-At.
        phone = Phone("alpha")
        before = int(time.time())
        code = phone.register()
        check(code == 200, "alpha registers (got %s)" % code)
        live = {}
        for _ in range(50):
            live.update(live_events())
            if "alpha" in live:
                break
            time.sleep(0.2)
        event = live.get("alpha", {})
        registered_at = event.get("Registered-At")
        check(isinstance(registered_at, int) and abs(registered_at - before) <= 5,
              "the live reg_success carries Registered-At, the registration time (%r)" % registered_at)

        # 3. A sync inside usrloc's write-back window: the binding has no row
        #    yet, so the replay cannot see it. This is the gap ecallmgr's
        #    second sync (registrar_resync_delay_ms) covers.
        early = sync("harness-sync-early")
        check("alpha" not in early,
              "a binding usrloc has not written back yet (timer %d s) is not in the first replay" % WRITE_BACK_S)

        # 4. Once the timer has written the row, a second sync replays it with
        #    the binding's own registration time and the live Proxy-Path.
        time.sleep(WRITE_BACK_S + 2)
        late = sync("harness-sync-late")
        replay = late.get("alpha", {})
        check("alpha" in late, "the second sync, after the write-back, replays alpha")
        replay_at = replay.get("Registered-At")
        check(isinstance(replay_at, int) and isinstance(registered_at, int)
              and abs(replay_at - registered_at) <= 2,
              "the replay's Registered-At is the registration time, not the replay's (%r vs live %r)"
              % (replay_at, registered_at))
        check(replay.get("Proxy-Path") == event.get("Proxy-Path"),
              "the replay names the live Proxy-Path (%r)" % replay.get("Proxy-Path"))

        # 5. An unregister of a contact alpha never registered publishes the
        #    binding that survives, which this request did not register: it
        #    carries no Registered-At, so ecallmgr does not take it for newer
        #    than another SBC's.
        live_events()
        stray = Phone("alpha")
        code = stray.register(expires=0)
        check(code == 200, "an unregister of another contact of alpha is answered (got %s)" % code)
        survivor = {}
        for _ in range(50):
            survivor.update(live_events())
            if "alpha" in survivor:
                break
            time.sleep(0.2)
        survivor = survivor.get("alpha", {})
        check(survivor.get("Status") == "Registered" and ":%d" % phone.port in survivor.get("Contact", ""),
              "it publishes alpha's surviving binding (%r, %r)" % (survivor.get("Status"), survivor.get("Contact")))
        check(survivor != {} and "Registered-At" not in survivor,
              "the survivor carries no Registered-At (%r)" % survivor.get("Registered-At"))
    finally:
        stop.set()
    return 1 if FAILURES else 0


def ready(queue, timeout=300):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if (api("GET", "/queues/%2F/" + queue) or {}).get("consumers", 0) > 0:
                return 0
        except (urllib.error.URLError, OSError, ValueError):
            pass
        time.sleep(1)
    return 1


if __name__ == "__main__":
    if sys.argv[1:2] == ["ready"] and len(sys.argv) == 3:
        sys.exit(ready(sys.argv[2]))
    elif sys.argv[1:2] == ["scenario"]:
        sys.exit(scenario())
    elif sys.argv[1:2] == ["sync"] and len(sys.argv) == 3:
        print(json.dumps(sorted(sync(sys.argv[2]))))
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)
