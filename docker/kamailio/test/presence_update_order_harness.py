"""Plays Kazoo and a BLF watcher for presence-update-order.sh.

Standard library only: it talks to the broker through LavinMQ's HTTP API.
It answers authn_req as Kazoo's registrar would and registers phones over UDP
with digest authentication, which subscribe to the dialog event of one
presentity per round, and records every NOTIFY they receive.

    python3 presence_update_order_harness.py scenario [ROUNDS] [updates|refresh]
    python3 presence_update_order_harness.py ready QUEUE   wait until QUEUE has a consumer

updates (the default): two watchers subscribe to the presentity, and the
round publishes the dialog updates of one answered call as ecallmgr does
(early, then confirmed, back to back, then terminated).

refresh: one watcher subscribes, and the round refreshes the subscription
(an in-dialog SUBSCRIBE) while publishing a dialog update for the presentity,
HARNESS_REFRESH_PAIRS times. Each update starts a call of its own, which ends
before the next pair.

Checked per round and watcher, on its subscription dialog (a retransmission,
the same Via branch again, counts once):
  - no CSeq is used by two NOTIFY transactions (RFC 6665: a watcher drops the
    second as a retransmission, whatever it says)
  - no dialog-info version is used by two
  - CSeqs arrive in increasing order
  - updates: the watcher sees ringing, then the answer (the notifier may merge
    the two into one NOTIFY, but never sends early after confirmed), and is
    left on confirmed, then on terminated once the call ends
  - refresh: the broker routes each update, and a NOTIFY that follows the
    refresh shows that update's call in the state it published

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
    reply = api("POST", "/exchanges/%2F/" + exchange + "/publish",
                {"routing_key": routing_key, "payload": json.dumps(payload),
                 "payload_encoding": "string", "properties": properties})
    return bool((reply or {}).get("routed"))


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
    """What ecallmgr_presence_event_publisher sends for the called leg.
    Returns whether the broker routed it to a queue."""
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
    return publish("presence", "dialog.%s.%s" % (amqp_encode(REALM), amqp_encode(call_id)), payload)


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

    def shows(self, call_id, state):
        """Whether the body has call_id's dialog in that state."""
        return re.search(r"<dialog\b[^>]*%s[^>]*>\s*<state>%s</state>"
                         % (re.escape(call_id), re.escape(state)), self.body) is not None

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

    def authorization(self, code, response, method, uri):
        challenge = header(response, "WWW-Authenticate" if code == 401 else "Proxy-Authenticate")
        params = dict(p.strip().split("=", 1) for p in challenge.split("Digest", 1)[1].split(","))
        nonce = params["nonce"].strip('"')
        ha1 = hashlib.md5(("%s:%s:%s" % (self.user, REALM, PASSWORD)).encode()).hexdigest()
        ha2 = hashlib.md5(("%s:%s" % (method, uri)).encode()).hexdigest()
        digest = hashlib.md5(("%s:%s:%s" % (ha1, nonce, ha2)).encode()).hexdigest()
        return ('%s: Digest username="%s", realm="%s", nonce="%s", uri="%s", response="%s", algorithm=MD5'
                % ("Authorization" if code == 401 else "Proxy-Authorization",
                   self.user, REALM, nonce, uri, digest))

    def transact(self, method, uri, to, call_id, extra):
        """One request, answering a digest challenge if there is one. Returns
        the final response's code, the response and the CSeq it answered."""
        self.send(method, uri, to, call_id, 1, extra)
        code, response = self.final_response(call_id, 1, method)
        if code not in (401, 407):
            return code, response, 1
        self.send(method, uri, to, call_id, 2, extra, self.authorization(code, response, method, uri))
        code, response = self.final_response(call_id, 2, method)
        return code, response, 2

    def register(self):
        return self.transact("REGISTER", "sip:%s" % REALM, "sip:%s@%s" % (self.user, REALM),
                             uuid.uuid4().hex, ["Expires: 600"])[0]

    def subscribe(self, presentity, call_id):
        return self.subscribe_dialog(presentity, call_id)[0]

    def subscribe_dialog(self, presentity, call_id):
        """A new dialog subscription. Returns the final response's code and,
        when it was accepted, what a refresh needs to stay in the dialog."""
        uri = "sip:%s@%s" % (presentity, REALM)
        code, response, cseq = self.transact(
            "SUBSCRIBE", uri, uri, call_id, SUBSCRIBE_HEADERS)
        if code not in (200, 202):
            return code, None
        to_tag = re.search(r";\s*tag=([^;>\s]+)", header(response, "To") or "")
        contact = re.search(r"<([^>]+)>", header(response, "Contact") or "")
        # a UAC's route set is the 2xx's Record-Route in reverse order
        record_route = re.findall(r"^Record-Route\s*:\s*(.*)$", response, re.I | re.M)
        routes = [r.strip() for line in record_route for r in line.split(",")][::-1]
        return code, {"uri": uri, "call_id": call_id, "cseq": cseq,
                      "to_tag": to_tag.group(1) if to_tag else None,
                      "target": contact.group(1) if contact else uri,
                      "routes": routes}

    def refresh(self, dialog):
        """Sends an in-dialog SUBSCRIBE refresh. Its response is collected
        with refresh_response; a challenge is answered there."""
        dialog["cseq"] += 1
        self.send_in_dialog(dialog)

    def send_in_dialog(self, dialog, authorization=None):
        lines = [
            "SUBSCRIBE %s SIP/2.0" % dialog["target"],
            "Via: SIP/2.0/UDP %s:%d;branch=z9hG4bK%s;rport" % (self.ip, self.port, uuid.uuid4().hex[:16]),
            "Max-Forwards: 70",
        ] + ["Route: %s" % r for r in dialog["routes"]] + [
            "From: <sip:%s@%s>;tag=%s" % (self.user, REALM, self.tag),
            "To: <%s>;tag=%s" % (dialog["uri"], dialog["to_tag"]),
            "Call-ID: %s" % dialog["call_id"],
            "CSeq: %d SUBSCRIBE" % dialog["cseq"],
            "Contact: <sip:%s@%s:%d>" % (self.user, self.ip, self.port),
            "User-Agent: presence-order-harness",
        ] + SUBSCRIBE_HEADERS
        if authorization:
            lines.append(authorization)
        lines += ["Content-Length: 0", "", ""]
        self.sock.sendto("\r\n".join(lines).encode(), self.kamailio)

    def refresh_response(self, dialog):
        code, response = self.final_response(dialog["call_id"], dialog["cseq"], "SUBSCRIBE")
        if code in (401, 407):
            dialog["challenged"] = dialog.get("challenged", 0) + 1
            authorization = self.authorization(code, response, "SUBSCRIBE", dialog["target"])
            dialog["cseq"] += 1
            self.send_in_dialog(dialog, authorization)
            code, response = self.final_response(dialog["call_id"], dialog["cseq"], "SUBSCRIBE")
        return code


SUBSCRIBE_HEADERS = ["Event: dialog", "Accept: application/dialog-info+xml", "Expires: 300"]


# -- the scenario -------------------------------------------------------------

def wait_for(condition, timeout):
    deadline = time.time() + timeout
    while time.time() < deadline:
        if condition():
            return True
        time.sleep(0.02)
    return condition()


def one_round(phones, number):
    """Each watcher subscribes to one presentity, which gets one answered
    call. Returns the list of faults, empty when the round is clean, and what
    each watcher saw."""
    presentity = "21%02d" % number
    call = "call-%d-%s" % (number, uuid.uuid4().hex[:12])

    dialogs = {}
    for phone in phones:
        dialog = "blf-order-%d-%s" % (number, uuid.uuid4().hex[:12])
        code = phone.subscribe(presentity, dialog)
        if code not in (200, 202):
            return ["%s: SUBSCRIBE to %s answered %s" % (phone.user, presentity, code)], {}
        dialogs[phone] = dialog
    if not wait_for(lambda: all(phone.notifies_of(d) for phone, d in dialogs.items()), 5):
        return ["no initial NOTIFY for %s" % presentity], {}
    time.sleep(0.2)
    initial = {phone: len(phone.notifies_of(d)) for phone, d in dialogs.items()}

    def last_state_is(states):
        return lambda: all(
            phone.notifies_of(d)
            and ("+".join(phone.notifies_of(d)[-1].states) or "nothing") in states
            for phone, d in dialogs.items())

    # a short ring: ecallmgr publishes the answer right behind the ringing
    dialog_update(presentity, "early", call)
    dialog_update(presentity, "confirmed", call)
    wait_for(last_state_is(("confirmed",)), 5)
    time.sleep(SETTLE)
    answered = {phone: len(phone.notifies_of(d)) for phone, d in dialogs.items()}

    dialog_update(presentity, "terminated", call)
    wait_for(last_state_is(("terminated", "nothing")), 5)
    time.sleep(0.3)

    faults, seen = [], {}
    for phone, dialog in dialogs.items():
        notifies = phone.notifies_of(dialog)
        seen[phone.user] = notifies
        mine = sequence_faults(notifies)
        states = ["+".join(n.states) or "nothing" for n in notifies[initial[phone]:answered[phone]]]
        # early may be merged into confirmed, but never follow it, and the
        # watcher must be left on confirmed
        if (not states or states[-1] != "confirmed"
                or any(s != "early" for s in states[:states.index("confirmed")])
                or any(s != "confirmed" for s in states[states.index("confirmed"):])):
            mine.append("ringing and answer arrived as %s, published as early then confirmed"
                        % (" then ".join(states) or "nothing"))
        final = "+".join(notifies[-1].states) or "nothing"
        if final not in ("terminated", "nothing"):
            mine.append("left on %s after the call ended" % final)
        faults += ["%s: %s" % (phone.user, f) for f in mine]
    return faults, seen


# How long a round waits after the state it expects has arrived, for a NOTIFY
# that should not come: longer than the notifier takes to visit a dialog
# (waitn_time 1).
SETTLE = float(os.environ.get("HARNESS_SETTLE", "1.5"))


def sequence_faults(notifies):
    """A CSeq or a dialog-info version used by two NOTIFY transactions, or a
    CSeq lower than one already received (a watcher answers it with 500,
    RFC 3261 12.2.2, and the presence role then deletes the subscription)."""
    faults = []
    for earlier, later in zip(notifies, notifies[1:]):
        if later.cseq < earlier.cseq:
            faults.append("CSeq %d arrived after CSeq %d" % (later.cseq, earlier.cseq))
    by_cseq, by_version = {}, {}
    for n in notifies:
        by_cseq.setdefault(n.cseq, []).append(n)
        if n.version is not None:
            by_version.setdefault(n.version, []).append(n)
    for cseq, same in sorted(by_cseq.items()):
        if len(same) > 1:
            faults.append("CSeq %d sent %d times (%s)"
                          % (cseq, len(same), " then ".join("+".join(n.states) or "no dialog" for n in same)))
    for version, same in sorted(by_version.items()):
        if len(same) > 1:
            faults.append("dialog-info version %d sent %d times" % (version, len(same)))
    return faults


# How many refresh-and-update pairs each refresh round sends on its
# subscription, and the spread of the delay between publishing the update and
# sending the refresh: the update goes through the broker's HTTP API and AMQP,
# the refresh straight to Kamailio, so the refresh trails by a varying amount
# to land in the same few milliseconds of processing.
REFRESH_PAIRS = int(os.environ.get("HARNESS_REFRESH_PAIRS", "5"))
REFRESH_DELAYS_MS = [0, 2, 4, 6, 8, 10, 15, 20, 30]


def refresh_round(phones, number):
    """One subscription that is refreshed (in-dialog SUBSCRIBE) while a
    dialog update for its presentity is being handled, REFRESH_PAIRS times.
    The refresh is handled by a SIP worker and the update by an AMQP worker,
    and each calls for a NOTIFY in the subscription's dialog (the two may be
    merged). Each pair's update starts a call of its own, and a NOTIFY after
    the refresh must show that call in the state published: a NOTIFY for the
    refresh alone does not pass. The call then ends, so the next pair's call
    is the one the watcher is shown. Returns the faults and what the watcher
    saw."""
    phone = phones[0]
    presentity = "22%02d" % number
    dialog_id = "blf-refresh-%d-%s" % (number, uuid.uuid4().hex[:12])

    code, dialog = phone.subscribe_dialog(presentity, dialog_id)
    if dialog is None:
        return ["SUBSCRIBE to %s answered %s" % (presentity, code)], {}
    if not wait_for(lambda: len(phone.notifies_of(dialog_id)) >= 1, 5):
        return ["no initial NOTIFY for %s" % presentity], {}
    time.sleep(0.2)

    faults = []
    for pair in range(REFRESH_PAIRS):
        before = len(phone.notifies_of(dialog_id))
        call = "call-r%d-%d-%s" % (number, pair, uuid.uuid4().hex[:12])
        state = "early" if pair % 2 == 0 else "confirmed"
        delay = REFRESH_DELAYS_MS[(number * REFRESH_PAIRS + pair) % len(REFRESH_DELAYS_MS)]
        published = {}

        def publish_update():
            try:
                published["routed"] = dialog_update(presentity, state, call)
            except Exception as error:  # reported as the pair's fault below
                published["error"] = error

        publisher = threading.Thread(target=publish_update)
        publisher.start()
        time.sleep(delay / 1000.0)
        phone.refresh(dialog)
        publisher.join()
        code = phone.refresh_response(dialog)
        if code not in (200, 202):
            faults.append("refresh %d answered %s" % (pair, code))
        if "error" in published:
            faults.append("update %d was not published: %s" % (pair, published["error"]))
        elif not published.get("routed"):
            faults.append("the broker routed update %d to no queue" % pair)
        # the refresh's NOTIFY and the update's, or one carrying both: the
        # update's call must be in one of them
        if not wait_for(lambda: any(n.shows(call, state)
                                    for n in phone.notifies_of(dialog_id)[before:]), 5):
            faults.append("no NOTIFY after refresh %d showed its update (%s %s)" % (pair, call, state))
        time.sleep(SETTLE)

        # the call ends, outside the race, so it does not hide the next one
        ended = len(phone.notifies_of(dialog_id))
        if not dialog_update(presentity, "terminated", call):
            faults.append("the broker routed the end of call %d to no queue" % pair)
        if not wait_for(lambda: any(not {"early", "confirmed"} & set(n.states)
                                    for n in phone.notifies_of(dialog_id)[ended:]), 5):
            faults.append("no NOTIFY showed the end of call %d" % pair)
        time.sleep(0.3)
    if dialog.get("challenged"):
        faults.append("the refresh was challenged %d times, which delays it" % dialog["challenged"])

    notifies = phone.notifies_of(dialog_id)
    return sequence_faults(notifies) + faults, {phone.user: notifies}


# scenario: (the round, how many watchers it needs)
SCENARIOS = {"updates": (one_round, 2), "refresh": (refresh_round, 1)}


def scenario(rounds, name="updates"):
    play, watchers = SCENARIOS[name]
    declare_queue(AUTHN_QUEUE, "registrar", "authn.endpoint.req.#")
    stop = threading.Event()
    threading.Thread(target=answer_authn, args=(stop,), daemon=True).start()
    failed = 0
    try:
        phones = []
        for n in range(watchers):
            phone = Phone("watcher-%s-%d" % (name, n + 1))
            code = phone.register()
            if code != 200:
                print("FAIL %s did not register (got %s)" % (phone.user, code), flush=True)
                return 1
            phones.append(phone)
        for number in range(rounds):
            faults, seen = play(phones, number)
            seen = "\n       ".join(
                "%s saw %s" % (user, ", ".join(n.describe() for n in notifies) or "nothing")
                for user, notifies in seen.items())
            if faults:
                failed += 1
                print("FAIL %s round %d: %s\n       %s" % (name, number, "; ".join(faults), seen), flush=True)
            else:
                print("ok   %s round %d:\n       %s" % (name, number, seen), flush=True)
    finally:
        stop.set()
    print("%d of %d %s rounds broke the subscription's order" % (failed, rounds, name), flush=True)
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
    elif (sys.argv[1:2] == ["scenario"] and len(sys.argv) in (2, 3, 4)
          and (len(sys.argv) < 4 or sys.argv[3] in SCENARIOS)):
        sys.exit(scenario(int(sys.argv[2]) if len(sys.argv) >= 3 else 10,
                          sys.argv[3] if len(sys.argv) == 4 else "updates"))
    else:
        sys.stderr.write(__doc__)
        sys.exit(2)
