# BaSyX on the home server: Traefik and access control

How the BaSyX stack on the server (Portainer stack `automation-basyx-aas`) is
published for the internal network and who may use it. The stack file is
[`deploy/basyx-server/automation-basyx-aas.yml`](../deploy/basyx-server/automation-basyx-aas.yml).
For the BaSyx setup itself (Starter Kit) see
[PACKAGE-INSTALL.md §12](PACKAGE-INSTALL.md#12-setting-up-the-basyx-environment-basyx-starter-kit).

## Layout

One host name, `basyx.<DOMAIN>` (here `basyx.borckla.de`), on Traefik's
`https-internal` entry point only. The wildcard DNS entry and certificate of the
domain already cover it; nothing is reachable from the internet entry point.

| Path | Service |
| --- | --- |
| `/` | AAS web UI |
| `/shells`, `/submodels`, `/concept-descriptions`, `/serialization`, `/upload` | AAS environment |
| `/shell-descriptors` | AAS registry |
| `/submodel-descriptors` | Submodel registry |
| `/lookup` | AAS discovery |
| `/api` | Dashboard API |

The web UI is configured with these **same-origin** paths, so the browser's session
covers its API calls. Nothing else is exposed: no `/actuator`, and MongoDB,
Mosquitto, InfluxDB and Telegraf stay on the stack's private network. No service
publishes a host port.

## Who gets in

| Client | How | Used by |
| --- | --- | --- |
| Browser | Authentik single sign-on (`auth-forward@file`) | web UI, manual API calls |
| Machine | HTTP Basic (`Authorization: Basic …`) | Windows-AAS service, Home Assistant |

Every API path has two routers: a Basic-auth router (priority 200) that only matches
requests carrying `Authorization: Basic`, and an SSO router (priority 100). A request
with a wrong password is answered `401` by the Basic router and never falls back to
SSO. Requests without credentials are redirected to Authentik.

Machine users live in one Traefik middleware (`basyx-m2m`), one entry per client so a
client can be revoked on its own:

| User | For |
| --- | --- |
| `windows-aas` | the Windows-AAS service |
| `homeassistant` | Home Assistant |

Passwords are random 32 characters; the stack file only contains their bcrypt hashes.
On the reference machine the plaintext is in
`C:\ProgramData\WindowsAAS\basyx-api-credentials.txt` (administrators only). Delete
that file once the passwords are stored where they are used.

### Add or rotate a machine user

```powershell
# 24 random bytes -> password; bcrypt (cost 8) -> hash for the stack file
$pw = [Convert]::ToBase64String([Security.Cryptography.RandomNumberGenerator]::GetBytes(24)).Replace('+','A').Replace('/','B')
$env:PW = $pw
docker run --rm -e PW --entrypoint python3 ghcr.io/home-assistant/home-assistant:stable `
  -c 'import bcrypt,os;print(bcrypt.hashpw(os.environ["PW"].encode(),bcrypt.gensalt(8)).decode().replace("$2b$","$2y$"))'
```

(`htpasswd -nbB user password` from the `httpd` image gives the same.) In the stack
file, write the hash as `user:<hash>` with **every `$` doubled** (`$$2y$$08$$…`),
separate users with commas, and redeploy the stack.

## Browser access (Authentik)

An Authentik application of type *Proxy provider* (mode *Forward auth, single
application*, external host `https://basyx.borckla.de`) is attached to the proxy
outpost. On the reference setup: provider `Provider for BaSyX`, application
`BaSyX AAS`, outpost `authentik Proxy Outpost`. Without it, the web UI answers
`400` instead of redirecting to the login.

## Deploying

1. In Portainer, edit the stack and paste the stack file. Replace
   `__BASYX_M2M_USERS__` by the user list above. Stack variables stay as they are:
   `DOMAIN`, `SERVER_CONFIGS`, `SERVER_DATA`, `DOCKER_INFLUXDB_INIT_ADMIN_TOKEN`.
2. Deploy. The environment needs a few minutes to become healthy (BaSyX start period).
3. Check:

   ```powershell
   $cred = Get-Credential windows-aas
   Invoke-RestMethod https://basyx.borckla.de/shells -Authentication Basic -Credential $cred   # list of shells
   Invoke-WebRequest https://basyx.borckla.de/ -MaximumRedirection 0 -SkipHttpErrorCheck        # 302 to Authentik
   ```

> **Updating the stack through the Portainer MCP/API replaces all stack variables**
> with the ones in the request, and their values are redacted when read. Deploy from
> the Portainer UI, or send the complete variable list.

## Clients

- **Windows-AAS**: `-AasEnvironmentUrl https://basyx.borckla.de -AasUsername windows-aas
  -AasPassword <secure string>` ([PACKAGE-INSTALL.md §3](PACKAGE-INSTALL.md)).
- **Home Assistant**: see [HOME-ASSISTANT.md](HOME-ASSISTANT.md); the credentials go into
  `secrets.yaml`.

## Not covered

- MongoDB and InfluxDB still use the credentials from the original stack
  (`mongoAdmin`/`mongoPassword`, `admin`/`influxpassword`). They are not reachable from
  outside the stack, but they are weak; change them together with the matching BaSyX
  config files under `${SERVER_CONFIGS}/basyx/`.
- The environment itself has no authorization model: anyone who passes Traefik can
  read and write every AAS. Fine-grained rules need BaSyX's own OIDC/RBAC feature.
