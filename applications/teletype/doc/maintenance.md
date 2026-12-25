# Overview

Most operators will be interested in whether emails are sending or not.

## See Receipts

    #> sup teletype_maintenance receipts
      |                                Call or Msg ID | Receipt                                       | To                             | From                           | Time
    1 |              40c4bcd636a9539f2a4dc2673958e378 | Queued as 9EDEB840B11                         | recipient@recipient.tld        | no_reply@kazoo.tld             | 2015-01-16_23-32-48
    2 |              560a2618f1d6def1444b455bc7a50f9f | Queued as E0338840B11                         | recipient@recipient.tld        | no_reply@kazoo.tld             | 2015-01-16_23-32-49
    3 |              19a56c7f364f9e0a49b93a4f1dbc843a | Queued as 75362840B11                         | recipient@recipient.tld        | no_reply@kazoo.tld             | 2015-01-16_23-49-08
    4 |              ca6d835975d41d54411af94ea3ad0d30 | Queued as 34930840B11                         | recipient@recipient.tld        | no_reply@kazoo.tld             | 2015-01-16_23-51-12
    ok

If the relay is a postfix running locally, grep /var/log/mail.log (or equivalent) for the receipt ID.

## Start a Teletype Module

Running `sup teletype_maintenance start_module {MODULE_NAME}` will start the specified teletype
module. If this is not already in `autoload_modules` then it will be added.

## Stop a Teletype Module

Running `sup teletype_maintenance stop_module {MODULE_NAME}` will unbind the specified teletype
module from notification events. This has the effect of disabling the module. If the module is in
`autoload_modules` then it will be removed.

## Restore System Templates

Running this command will restore system templates to the original/initial state by reading templates from the file system.

##### Restoring All Templates
```shell
sup teletype_maintenance restore_system_templates
```

##### Restoring a Specific Template
```shell
sup teletype_maintenance restore_system_templates {TEMPLATE_NAME}
```

## Remove Account's Template Customization

Removes the customization made to an account.

##### Remove All Account's Customizations

```shell
sup teletype_maintenance remove_customization {ACCOUNT_ID}
```

##### Remove a Specific Account's Customization

```shell
sup teletype_maintenance remove_customization {ACCOUNT_ID} {TEMPLATE_NAME}
```

## Force System's Templates on an Account

Will force system default templates to an account by removing all customization on the account and copying system's templates to the account's DB.

##### Force All System's Templates

```shell
sup teletype_maintenance force_system_default {ACCOUNT_ID}
```

##### Force a Specific System's Template

```shell
sup teletype_maintenance force_system_default {ACCOUNT_ID} {TEMPLATE_NAME}
```

## Configuring Basic SMTP Client

For sending email templates you need to have a SMTP server. Use this these settings to configure the Kazoo how to connect to SMTP server:

* `configure_smtp_relay`: URL/IP of SMTP server, default `localhost`
* `configure_smtp_port`: SMTP server port to connect, default `25`
* `configure_smtp_auth`: Is authentication is required by server. Possible values: `always`, `if_available`, `never`. Default `never`.
* `configure_smtp_username`: User name to authenticate with SMTP server
* `configure_smtp_password`: Password to authenticate with SMTP server
* `reload_smtp_configs`: Flush/reload all settings in `smtp_client`

### Using TLS

These settings are in `system_config/smtp_client`:

* `tls`: Ask the server for TLS with `STARTTLS`. Possible values: `always`, `if_available`, `never`. Default `never`. With `if_available` email is sent without TLS when the server does not offer it, or closes the connection while TLS is starting. Somebody who intercepts the connection can cause both, so use `always` or `use_ssl` to protect the email and the relay's password.
* `use_ssl`: Start TLS as soon as the connection is open, usually on port 465. Default `false`.
* `verify_certificate`: Check the server's certificate when TLS is used. Default `true`. Only `false` turns the check off.

The certificate has to come from a CA in the system's CA bundle and has to name the host or IP address in `relay`. This is also the case when `no_mx_lookups` is `false`: the certificate has to name `relay`, not the mail server that the MX record points to. The server has to support TLS 1.2 or 1.3.

When the check fails the email is not sent, and that includes `tls` set to `if_available`. The log has the reason, for example `Unknown CA` or `hostname_check_failed`. For a server with a private CA, add the CA to the system's CA bundle and restart the node. If that is not possible, set `verify_certificate` to `false`. Anybody who can intercept the connection can then read the email and the relay's password.
