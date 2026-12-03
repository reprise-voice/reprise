"""Plays Kazoo and a BLF watcher for presence-update-order.sh.

Standard library only: it talks to the broker through LavinMQ's HTTP API.
It answers authn_req as Kazoo's registrar would, registers a phone over UDP
with digest authentication and subscribes it to the dialog event of one
presentity per round. Each round then publishes the dialog updates of one
answered call as ecallmgr does (early, then confirmed, back to back, then
terminated) and records every NOTIFY the watcher receives.

    python3 presence_update_order_harness.py scenario [ROUNDS]  the checks below
    python3 presence_update_order_harness.py ready QUEUE   wait until QUEUE has a consumer

Checked per round, on the round's subscription dialog (a retransmission, the
same Via branch again, counts once):
  - no CSeq is used by two NOTIFY transactions (RFC 6665: a watcher drops the
    second as a retransmission, whatever it says)
  - no dialog-info version is used by two
  - the ringing and the answer each arrive as their own NOTIFY, in the order
    they were published: early, then confirmed

The scenario prints one line per round and a summary, and exits 1 if any
round failed.
"""

import base64
import hashlib
import json
import os
import queue
import re
import socket
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid

BROKER = os.environ.get("HARNESS_BROKER_API", "http://lavinmq:15672/api")
CREDENTIALS = os.environ.get("HARNESS_BROKER_CREDENTIALS", "test:test")
KAMAILIO = os.environ.get("HARNESS_KAMAILIO", "kamailio")
REALM = "blf.test"
PASSWORD = "harness-secret"
ACCOUNT_ID = "0123456789abcdef0123456789abcdef"
AUTHN_QUEUE = "harness-authn"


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


def get(queue_name, count=100):
    messages = api("POST", "/queues/%2F/" + queue_name + "/get",
                   {"count": count, "ack_mode": "reject_requeue_false", "encoding": "auto"})
    return [json.loads(m["payload"]) for m in messages or []]


def headers():
    return {"App-Name": "presence-order-harness", "App-Version": "1",
            "Node": "harness@localhost", "Msg-ID": str(uuid.uuid4())}


def amqp_encode(text):
    """kz_amqp_util:encode/1: a routing key segment without dots."""
    return urllib.parse.quote(text, safe="").replace(".", "%2E")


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
                    "Account-ID": ACCOUNT_ID, "Account-Realm": REALM,
                    "Authorizing-ID": "device-" + user,
                    "Username": user, "Realm": REALM,
                },
            })
            publish("targeted", request["Server-ID"], reply)
        time.sleep(0.05)


# -- ecallmgr: the dialog updates of one call to a presentity -----------------

def dialog_update(user, state, call_id):
    """What ecallmgr_presence_event_publisher sends for the called leg."""
    presence_id = "%s@%s" % (user, REALM)
    payload = dict(headers())
    payload.update({
        "Event-Category": "presence", "Event-Name": "dialog_update",
        "Event-Package": "dialog",
        "Presence-ID": presence_id,
        "From": "sip:" + presence_id, "From-User": user, "From-Realm": REALM,
        "To": "sip:2003@" + REALM, "To-User": "2003", "To-Realm": REALM,
        "To-URI": "sip:" + presence_id,
        "Direction": "recipient", "State": state, "Call-ID": call_id,
        "Switch-URI": "sip:media.blf.test:11000",
        "Expires": 20 if state == "terminated" else 0,
    })
    if state != "early":
        payload.update({"From-Tag": "tag-a-" + call_id[-6:], "To-Tag": "tag-b-" + call_id[-6:]})
    publish("presence", "dialog.%s.%s" % (amqp_encode(REALM), amqp_encode(call_id)), payload)


# -- a phone that registers and watches ---------------------------------------

def header(message, name):
    match = re.search(r"^%s\s*:\s*(.*)$" % re.escape(name), message, re.I | re.M)
    return match.group(1).strip() if match else None


class Notify:
    def __init__(self, raw):
        self.at = time.time()
        self.raw = raw
        self.call_id = header(raw, "Call-ID")
        self.cseq = int(header(raw, "CSeq").split()[0])
        branch = re.search(r"branch=([^;,\s]+)", header(raw, "Via") or "")
        self.branch = branch.group(1) if branch else None
        self.subscription_state = header(raw, "Subscription-State") or ""
        body = raw.split("\r\n\r\n", 1)[1] if "\r\n\r\n" in raw else ""
        self.body = body
        version = re.search(r'<dialog-info[^>]*\bversion="(\d+)"', body)
        self.version = int(version.group(1)) if version else None
        self.states = re.findall(r"<state>([^<]*)</state>", body)

    def describe(self):
        return "CSeq %d version %s %s (%d bytes)" % (
            self.cseq, self.version, "+".join(self.states) or "no dialog", len(self.raw))


class Phone:
    """One UDP socket: sends REGISTER and SUBSCRIBE, answers every request it
    is sent (NOTIFY, keepalive OPTIONS) with 200 and keeps the NOTIFYs."""

    def __init__(self, user):
        self.user = user
        self.kamailio = (socket.gethostbyname(KAMAILIO), 5060)
        self.sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        self.sock.bind(("0.0.0.0", 0))
        probe = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        probe.connect(self.kamailio)
        self.ip = probe.getsockname()[0]
        probe.close()
        self.port = self.sock.getsockname()[1]
        self.tag = uuid.uuid4().hex[:8]
        self.responses = queue.Queue()
        self.notifies = []
        self.lock = threading.Lock()
        threading.Thread(target=self.receive, daemon=True).start()

    def receive(self):
        while True:
            data, peer = self.sock.recvfrom(65535)
            message = data.decode(errors="replace")
            first = message.split("\r\n", 1)[0]
            if first.startswith("SIP/2.0 "):
                self.responses.put(message)
                continue
            if first.startswith("NOTIFY "):
                notify = Notify(message)
                with self.lock:
                    if not any((n.call_id, n.cseq, n.branch) == (notify.call_id, notify.cseq, notify.branch)
                               for n in self.notifies):
                        self.notifies.append(notify)
            head = message.split("\r\n\r\n", 1)[0].split("\r\n")[1:]
            kept = [l for l in head
                    if l.split(":", 1)[0].strip().lower() in ("via", "from", "to", "call-id", "cseq")]
            reply = "\r\n".join(["SIP/2.0 200 OK"] + kept + ["Content-Length: 0", "", ""])
            self.sock.sendto(reply.encode(), peer)

    def notifies_of(self, call_id):
        with self.lock:
            return [n for n in self.notifies if n.call_id == call_id]

    def send(self, method, uri, to, call_id, cseq, extra, authorization=None):
        lines = [
            "%s %s SIP/2.0" % (method, uri),
            "Via: SIP/2.0/UDP %s:%d;branch=z9hG4bK%s;rport" % (self.ip, self.port, uuid.uuid4().hex[:16]),
            "Max-Forwards: 70",
            "From: <sip:%s@%s>;tag=%s" % (self.user, REALM, self.tag),
            "To: <%s>" % to,
            "Call-ID: %s" % call_id,
            "CSeq: %d %s" % (cseq, method),
            "Contact: <sip:%s@%s:%d>" % (self.user, self.ip, self.port),
            "User-Agent: presence-order-harness",
        ] + extra
        if authorization:
            lines.append(authorization)
        lines += ["Content-Length: 0", "", ""]
        self.sock.sendto("\r\n".join(lines).encode(), self.kamailio)

    def final_response(self, call_id, cseq, method, timeout=15):
        deadline = time.time() + timeout
        while time.time() < deadline:
            try:
                message = self.responses.get(timeout=0.5)
            except queue.Empty:
                continue
            if header(message, "Call-ID") != call_id:
                continue
            if (header(message, "CSeq") or "").split() != [str(cseq), method]:
                continue
            code = int(message.split()[1])
            if code >= 200:
                return code, message
        return None, None

    def transact(self, method, uri, to, call_id, extra):
        """One request, answering a digest challenge if there is one."""
        self.send(method, uri, to, call_id, 1, extra)
        code, response = self.final_response(call_id, 1, method)
        if code not in (401, 407):
            return code
        challenge = header(response, "WWW-Authenticate" if code == 401 else "Proxy-Authenticate")
        params = dict(p.strip().split("=", 1) for p in challenge.split("Digest", 1)[1].split(","))
        nonce = params["nonce"].strip('"')
        ha1 = hashlib.md5(("%s:%s:%s" % (self.user, REALM, PASSWORD)).encode()).hexdigest()
        ha2 = hashlib.md5(("%s:%s" % (method, uri)).encode()).hexdigest()
        digest = hashlib.md5(("%s:%s:%s" % (ha1, nonce, ha2)).encode()).hexdigest()
        authorization = ('%s: Digest username="%s", realm="%s", nonce="%s", uri="%s", response="%s", algorithm=MD5'
                         % ("Authorization" if code == 401 else "Proxy-Authorization",
                            self.user, REALM, nonce, uri, digest))
        self.send(method, uri, to, call_id, 2, extra, authorization)
        code, _ = self.final_response(call_id, 2, method)
        return code

    def register(self):
        return self.transact("REGISTER", "sip:%s" % REALM, "sip:%s@%s" % (self.user, REALM),
                             uuid.uuid4().hex, ["Expires: 600"])

    def subscribe(self, presentity, call_id):
        uri = "sip:%s@%s" % (presentity, REALM)
        return self.transact("SUBSCRIBE", uri, uri, call_id,
                             ["Event: dialog", "Accept: application/dialog-info+xml", "Expires: 300"])


# -- the scenario -------------------------------------------------------------

def wait_for(condition, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if condition():
            return True
        time.sleep(0.02)
    return condition()


def one_round(phone, number):
    """One subscription and one answered call to its presentity. Returns the
    list of faults, empty when the round is clean."""
    presentity = "21%02d" % number
    dialog = "blf-order-%d-%s" % (number, uuid.uuid4().hex[:12])
    call = "call-%d-%s" % (number, uuid.uuid4().hex[:12])

    code = phone.subscribe(presentity, dialog)
    if code not in (200, 202):
        return ["SUBSCRIBE to %s answered %s" % (presentity, code)], []
    if not wait_for(lambda: len(phone.notifies_of(dialog)) >= 1, 5):
        return ["no initial NOTIFY for %s" % presentity], []
    time.sleep(0.2)
    initial = len(phone.notifies_of(dialog))

    # a short ring: ecallmgr publishes the answer right behind the ringing
    dialog_update(presentity, "early", call)
    dialog_update(presentity, "confirmed", call)
    wait_for(lambda: len(phone.notifies_of(dialog)) >= initial + 2, 5)
    time.sleep(0.5)
    answered = phone.notifies_of(dialog)

    dialog_update(presentity, "terminated", call)
    wait_for(lambda: len(phone.notifies_of(dialog)) >= len(answered) + 1, 5)
    time.sleep(0.3)
    notifies = phone.notifies_of(dialog)

    faults = []
    by_cseq, by_version = {}, {}
    for n in notifies:
        by_cseq.setdefault(n.cseq, []).append(n)
        if n.version is not None:
            by_version.setdefault(n.version, []).append(n)
    for cseq, same in sorted(by_cseq.items()):
        if len(same) > 1:
            faults.append("CSeq %d sent %d times (%s)"
                          % (cseq, len(same), " then ".join("+".join(n.states) for n in same)))
    for version, same in sorted(by_version.items()):
        if len(same) > 1:
            faults.append("dialog-info version %d sent %d times" % (version, len(same)))

    states = ["+".join(n.states) or "nothing" for n in answered[initial:]]
    if states != ["early", "confirmed"]:
        faults.append("ringing and answer arrived as %s, published as early then confirmed"
                      % (" then ".join(states) or "nothing"))
    return faults, notifies


def scenario(rounds):
    declare_queue(AUTHN_QUEUE, "registrar", "authn.endpoint.req.#")
    stop = threading.Event()
    threading.Thread(target=answer_authn, args=(stop,), daemon=True).start()
    failed = 0
    try:
        phone = Phone("watcher")
        code = phone.register()
        if code != 200:
            print("FAIL the watcher did not register (got %s)" % code, flush=True)
            return 1
        for number in range(rounds):
            faults, notifies = one_round(phone, number)
            seen = ", ".join(n.describe() for n in notifies)
            if faults:
                failed += 1
                print("FAIL round %d: %s\n       saw %s" % (number, "; ".join(faults), seen), flush=True)
            else:
                print("ok   round %d: %s" % (number, seen), flush=True)
    finally:
        stop.set()
    print("%d of %d rounds broke the subscription's order" % (failed, rounds), flush=True)
    return 1 if failed else 0


def ready(queue_name, timeout=300):
    deadline = time.time() + timeout
    while time.time() < deadline:
        try:
            if (api("GET", "/queues/%2F/" + queue_name) or {}).get("consumers", 0) > 0:
                return 0
        except (urllib.error.URLError, OSError, ValueError):
            pass
        time.sleep(1)
    return 1


if __name__ == "__main__":
    if sys.argv[1:2] == ["ready"] and len(sys.argv) == 3:
        sys.exit(ready(sys.argv[2]))
    elif sys.argv[1:2] == ["scenario"] and len(sys.argv) in (2, 3):
        sys.exit(scenario(int(sys.argv[2]) if len(sys.argv) == 3 else 10))
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)
