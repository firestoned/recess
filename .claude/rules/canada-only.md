# Cloud resources go in Canada, never the US

Every cloud resource Claude creates for this repository, by any means (the scripts in
`install/cloud/`, a CLI call, a test, a one-off check), is created in a Canadian region:

- **AWS:** `ca-central-1` (or `ca-west-1`). Pass `--region` or set `AWS_REGION` explicitly on
  every call that creates something; never rely on a profile's default region.
- **Azure:** `canadacentral` (or `canadaeast`). Pass `-l`/`--location` or set `LOCATION`
  explicitly; never rely on `az config` defaults.

Never in a US region (`us-*`, `eastus*`, `westus*`, `centralus`, and so on), and not in any
other non-Canadian region either. If a size, instance type or quota is not available in
Canada, stop and ask; do not move the work to another region.

Before creating anything, check the region in the command. Erick asked for this on
2026-12-06.

The scripts' own defaults follow the same rule: `install/cloud/aws.sh` defaults to
`ca-central-1` and `install/cloud/azure.sh` to `canadacentral`. The docs' examples use the same.

Resources that already exist elsewhere in an account (another project's) are not Claude's to
move or delete; mention them, leave them alone.
