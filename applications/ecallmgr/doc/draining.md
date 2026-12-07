# Draining a node

A call is controlled by the ecallmgr node that answered its route request, or
that ran the originate that made it. That node holds the call's command queue
until the call ends. Stopping the node leaves its calls with no control: the
audio of a bridged call goes on, but nothing can transfer, park, record or
hang it up, play a caller the next prompt of a menu, or connect a caller
waiting in a queue to an agent.

Draining takes a node out of service first, and hands the calls it still has
to the other nodes:

```shell
sup -n ecallmgr ecallmgr_maintenance drain          # waits up to fifteen minutes
sup -n ecallmgr ecallmgr_maintenance drain 3600     # or the seconds given
sup -n ecallmgr ecallmgr_maintenance drain_status
```

`drain` does three things.

1. The node stops taking new calls. Its route request listeners withdraw from
   the exchange or queue they share with the other nodes, and its originate
   listeners stop consuming the two originate queues they share. The other
   nodes take those requests from then on. A request a listener had already
   been handed is still answered.
2. It waits for the calls the node controls to end, and for the originates it
   is running to finish. When there are none it offers the channels whose
   events the node still publishes to the nodes that are in service, says how
   many, and returns.
3. At the deadline, it hands the calls the node still controls to the nodes
   that are in service, then offers those channels, and returns.

Handing over takes up to about twenty seconds after the deadline. Give the
drain a deadline that leaves that long before the node is stopped: a node
that is stopped while it is still waiting hands nothing over. A drain that is
waiting can be cut short by asking for another with no wait, `drain 0`, which
hands the calls over at once.

At the deadline it prints, and writes to the node's log, how many calls were
left, what each was doing, how many of them another node took, and which
none did:

| State | The call |
| ----- | -------- |
| an application name, such as `bridge` or `play` | is running that command on the media server |
| `idle` | is between commands, with none waiting |
| `queued` | is between commands, with one waiting to run |
| `ending` | has hung up and is being let go |
| `unknown` | did not say: its route is still being worked out, or it is stopping |

The log has a line for each call, with its call id, media server, state, the
commands queued behind it and its age.

Everything else the node does goes on while it drains: it hears every call
event, answers registration queries, and runs the commands of the calls it
still has.

## Handing a call over

A caller can wait in a queue, or sit on a long call, for longer than a drain
does. Such a call is moved, not waited for.

The node offers each call it still controls on a queue that every node in
service consumes, `ecallmgr_call_handover`. The broker gives an offer to one
of them, so the calls are spread among the nodes that are up, and a node that
is itself draining takes none. A node takes an offer only if it is connected
to the call's media server: one that is not puts the offer back on the
queue for another, and an offer that eight nodes have put back is dropped.
The node that took it starts a control process
for the call and says it is ready; the old process then gives it the command
the media server is running and the ones waiting, and the new process says
it has them. From then on the old process runs nothing more. Until a node is
ready for the call, it is controlled where it was.

Each node hears the media server's events on its own, and two nodes can hear
the same event a moment apart. The node that took a call may have heard the
running command finish, or the call's channel be replaced, just before its
new process listened for it, while the old node had not yet heard it when
the old process let go. So the old process forwards each command finishing
and each replacement that it hears from then on, and the new process acts on
whichever copy reaches it first.

A command sent to the call before the new node answered for its address
reaches only the old process, and can still be waiting there when the new
node says it is ready. The old process acts on those first, so they run
before the commands that reach the new process direct: a flush sent before
a connect still comes first.

The old process reads nothing else while it waits to hear that the call was
taken, for three seconds at most. If it does not hear, because the node that
answered went away or the broker lost what the two said, it keeps the call:
it tells the other process to let go, names its own node on the call's
channels again, carries on with the commands that reached it meanwhile, and
the call is offered again. A call is left with no control only if no node
takes it at all.

A process that is given a call late, after the old one stopped waiting,
names itself on the call's channel before it reads that it is to let go,
and leaves its name there: over the old process's, or over that of the
process that took the call when the drain offered it again. So a process
that kept a call, and one that took a call, names itself a second time five
seconds later, if it still has the call, by when a process from an earlier
offer can no longer be given it. For those seconds the channel can name a
process that has gone; the call's commands reach the process that has the
call all the while, at the address the applications have.

The process that was told to let go may not hear that either. So the old
process also writes the offer on the call's channel, in `Call-Control-Kept`,
and a process that took a call asks the media server five seconds later
whether the channel carries its offer. If it does, the call was kept, and the
process lets go of it. The old process writes there every offer it kept the
call from, the latest eight, since the call can be offered again and kept
once more before a process given it under the first offer asks. Until then both hold the call's commands, and a
command that arrives in those seconds can be run by both.

A call that was being given to another node when the time to hand over ran
out says how that went a moment later, and the drain waits up to four
seconds for it before it counts the calls that moved and the ones that did
not.

The applications commanding the call are told nothing and change nothing.
They go on sending commands to the control queue they were given, which is
the old node's: the node that took the call answers for that address from
then on, for as long as the call lasts, and after the old node is gone. A
call that is handed over again, when the node that took it drains in its
turn, is still reached at every address it has had.

Which node publishes a channel's events to the applications is a variable of
the channel, `ecallmgr_Ecallmgr-Node`, and the media server copies it from
one leg of a call to the other when they are bridged. The node that takes a
call names itself on the call's channel and on the channels bridged to it.
The channels the draining node still publishes for after that, which no
control process speaks for, are offered on the same queue, and the node that
takes each names itself on it. The draining node knows what it publishes for
from the events it has heard, which is a moment behind the media server, so
it leaves out the channels of the calls it has just handed over, and a node
that takes an offer first asks the media server which node the channel names:
one that names any other node than the one that offered it is left alone. A
node whose calls all ended in time offers
such channels too: the two legs an attended transfer leaves bridged, for
one, have no control process and go on until they hang up.

A call that no node takes within five seconds is offered again, for ten
seconds in all. The ones still not taken are listed, and lose their control
when the node stops.

## What a drain does not do

* It does not hand over an originate that is still in progress, a call whose
  route is still being worked out, or a call whose media server no other
  node is connected to.
* It does not stop the node. Stop it afterwards, within a minute or so: a
  node that has handed its calls over still forwards the commands that reach
  it, but publishes no call events for the channels that were taken.
* It cannot be undone. A drained node takes no calls until it is restarted.
* It does not depend on the node's own handover listener to hand its calls
  over. That listener is what takes calls from other nodes, and what offers
  the node's channels when it drains. It has a supervisor to itself: if it
  fails ten times in a minute the node goes on controlling its calls without
  it, takes no call handed over, offers no channel when it drains, and the
  calls it had taken are no longer reached at the addresses they had before.
  The node's log says so as an error, `drain_status` shows whether the
  listener is running, a drain that starts without it warns, and
  `sup -n ecallmgr ecallmgr_maintenance restart_handover_listener` starts it
  again.
* A listener that loses its connection to the broker during a drain withdraws
  again when the connection is back, and may be handed a request in between.
  It answers it, and the drain waits for that call too.
* Originate requests that reach the node from another zone's broker are not
  withdrawn from.

`drain 0` stops the node taking calls and hands over the calls it has at
once.
