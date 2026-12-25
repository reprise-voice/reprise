# Scoped keys

A websocket opened with a Kazoo token may subscribe to anything of the token's account and its descendants. An application can also hand out keys of its own, for a client that should see one thing and nothing else, such as a television showing a wallboard.

## Tokens

The client sends the key as `auth_token`, as it would a Kazoo token. The key starts with the kind of key it is and a colon: `{KIND}:{KEY}`. No Kazoo token has a colon in it. A scoped key is not taken in the `Authorization` header of the websocket request.

## In the application

Bind `blackhole.scope.{KIND}` to `scope/1` of a module that has the callbacks of `blackhole_scope`:

Callback | When | Answers
-------- | ---- | -------
`scope(Key)` | A socket signs in | `{'scope', Scope}`, or `{'error', Reason}` when the key is not one
`allow(Scope, Action, Payload)` | Before each action | Whether the socket may do it
`wants(Scope, Event)` | Before each event is sent | Whether the socket is sent it
`refresh(Scope)` | Every 30 seconds, in a process of its own | `{'ok', Scope}` with the scope as it is now, or `gone` to close the socket

`Scope` is a map with at least `module`, the module the other callbacks are in, and `account_id`, the account the socket is signed in to. The rest is the application's.

Everything is refused unless `allow/3` answers `true`, whatever the action is, so an action that is added to Blackhole later is refused too. A callback that crashes refuses the action or drops the event; a `refresh/1` that crashes leaves the scope as it was.

A subscription that `allow/3` lets through is still checked as any other is. `allow/3` has to look at `data.account_id` as well as the bindings, because Blackhole would otherwise allow the account's descendants.

`bh_wallboard_screens` in the `callcenter` application is an example.
