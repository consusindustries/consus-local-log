# Deployment verification

The Go tests prove the proxy. Nothing in them can prove a deployment guide,
because what breaks a deployment is everything around the proxy: a load
balancer's timeout, a disk that appears under a different name, a log agent
that truncates. These files build a guide's deployment for real and test it
from the outside. Maintainer tooling; skip it if you are here to deploy.

| File | What it is |
|---|---|
| `azure-government.sh` | Builds what `../azure-government.html` describes in a throwaway resource group (`up`), tests it (`test`), deletes it (`down`). |
| `client-tests.sh` | The client-side checks: slow responses, streaming, long pauses, large prompts. Runs against any deployment whose upstream is the stub. |
| `upstream-stub.py` | A stand-in for the Consus gateway that is slow and chatty on command. Fabricated responses only. |

```sh
az cloud set --name AzureUSGovernment && az login
export SUBSCRIPTION=<a non-production subscription id>
export LOCATION=usgovarizona VM_SIZE=Standard_D2as_v6   # a region and size you have quota for
bash deploy/verify/azure-government.sh up      # ~30 minutes, mostly the gateway
bash deploy/verify/azure-government.sh test    # ~30 minutes, mostly waiting on the log agent
bash deploy/verify/azure-government.sh down
```

`FRONT_DOOR=load-balancer` (on `up`, `test` and `down` alike) builds the
guide's simpler front door instead: an internal load balancer and plain HTTP
in place of the Application Gateway. It is up in under ten minutes, and every
check still applies except the ones about the gateway's public address.

`up` creates one resource group, tagged `temporary=true`, and everything
inside it; `down` deletes that group and nothing else. It also registers the
`Microsoft.Insights` and `Microsoft.Storage` resource providers on the
subscription if they are not already, which is standard and is left in place.
It costs a few dollars a day while it is up, so run `down`.

What `test` checks:

- both VMs installed themselves from first-boot data: service active, log
  disk mounted, archive scheduled, pinned azcopy, cleanup set to 90 days
- the gateway's public address does not answer, and the proxies cannot be
  reached around the gateway
- through the gateway: a 45-second silent response arrives, a stream arrives
  event by event, a stream survives 40-second pauses, a 600 KB prompt passes
  (`LONG=1` adds a five-minute silent response)
- stopping each proxy in turn mid-traffic: in-flight streams finish, the
  stop is seen to wait for them, and the front door stops sending a stopped
  proxy new requests within seconds
- log lines and the service's own log reach the workspace, and the alert
  queries run
- the nightly archive job copies a closed day, and one already compressed, to each host's own path,
  leaves the active file alone and exits 0; a copy of it pointed at a
  storage account that does not exist exits non-zero; both results reach the
  `Syslog` table, and the two archive alert queries in `../alerts.md`, read
  from that file, find what they should
- re-running the first-boot file with a custom port and retention, then an
  upgrade that passes only the version, then the defaults again: each install
  passes its health check and keeps the saved settings
- the proxy subnet can reach the real gateway

`FIREWALL=1` (on `up` and `test`; off by default because it adds about ten
minutes and a Standard Azure Firewall's hourly charge) builds the guide's
"lock the exits" step before the proxies exist: an Azure Firewall with the
guide's allow-list, and a route that sends the proxy subnet's internet
traffic through it instead of the NAT gateway. Every check above then runs
through it, including first boot, and `test` adds two: a host not on the
list is refused, and the firewall logged the refusal. It also prints
everything the firewall refused, which is how the list was found.

When the guide changes, change the script to match, and the other way round.
The script runs the guide's commands, so that a guide nobody ran is a failing
test rather than a customer's first afternoon.
