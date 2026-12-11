# The `bosh-configs` Block of an Environment File

An environment's `bosh-configs` block says what Genesis does with the BOSH director's configs, its CPIs and its stemcells on the environment's behalf. It is a top-level key, beside `genesis`, `kit` and `params`, and is read merged, so a key in a shared file reaches every environment beneath it.

Nothing in it is required. It holds these keys and no others; any other is refused when the environment is loaded.

| Key | For | What it sets |
|-----|-----|--------------|
| [`cloud`](#cloud-and-director_cloud) | any environment | Overrides to the cloud config the kit generates |
| [`director_cloud`](#cloud-and-director_cloud) | a BOSH director | Overrides to the director's own cloud config |
| [`runtime`](#runtime) | a kit with runtime configs | Which runtime configs are uploaded, and their options |
| [`cpi`](#cpi) | any environment | The CPI the environment's VMs are made under, and the settings of a CPI config the kit generates |
| [`director-cpi`](#director-cpi) | a BOSH director | The CPIs the director itself is given |
| [`stemcells`](#stemcells) | any environment | Which stemcells Genesis looks for |

## `cloud` and `director_cloud`

Both take the same overrides, described in [BOSH Cloud Config Overrides](bosh-config-overrides.md). `cloud` applies to the cloud config made for this environment's deployment, and `director_cloud` to the one a BOSH director's environment makes for the director as a whole.

## `runtime`

Uploaded to the director after a deploy. Described in [Runtime Config Options](runtime-configs.md).

## `cpi`

| Key | Default | What it does |
|-----|---------|--------------|
| `cpi.enabled` | `true` on an OCFP environment, otherwise `false` | Whether the environment uses a named CPI. `false` turns it off on an OCFP environment |
| `cpi.name` | none | The name of the CPI its VMs are made under, as the director has it, where nothing else tells Genesis. See below |
| `cpi.credhub_base` | the environment's own path in the director's CredHub | Where the secrets in a CPI config the kit generates are put |
| `cpi.<property>` | from the kit, and the OCFP configuration | A property of a CPI config the kit generates, by the kit's name for it. Yours wins over the OCFP configuration's |

### Naming the CPI for the stemcell check

Before a deploy, Genesis checks that the director has the stemcells the manifest asks for, under each CPI the manifest's availability zones use. `--fix-stemcells` uploads the ones that are missing, under the same CPIs.

It learns a zone's CPI from two places: the cloud config, where the kit merges it into the manifest, and what an OCFP director advertises. It does not read the cloud config on the director. Where neither says, it takes the zone to be under the director's default CPI, and only a stemcell that was uploaded with no CPI name answers for that. On a director whose CPI has a name, with its stemcells uploaded under that name, the check then fails with the stemcell plainly there:

```
[x] Stemcell default (ubuntu-jammy/1.517) missing for CPI <default>!
```

Name the CPI, in the environment's file or one it inherits from:

```yaml
bosh-configs:
  cpi:
    name: lab-openstack
```

The name to give is the one `bosh stemcells` shows in its CPI column, beside the stemcell that should have been found. A zone the cloud config does give a CPI keeps that one.

With no name given, `cpi.enabled: true` written in the environment's files makes the name the environment's own. A manifest that names no availability zone is checked under one CPI: the name given; else, where CPIs are on, the one an OCFP director advertises as its default, or the environment's own name where it advertises none; else the director's default.

Genesis takes the name on your word. Where the zone really has no CPI in the director's cloud config, BOSH uses the director's default whatever is written here, and wants a stemcell uploaded with no CPI name.

## `director-cpi`

Read only in a BOSH director's own environment, and only where `cpi.enabled` is true. It gives the director CPIs of its own, uploaded to it after it is deployed.

| Key | Default | What it does |
|-----|---------|--------------|
| `director-cpi.cpis` | none | The list of CPIs to upload, each as a `cpis` entry of a BOSH CPI config. A secret in one is put in the director's CredHub |
| `director-cpi.default` | the one CPI, where `cpis` holds one | Which CPI the director's deployments use by default. Required where `cpis` holds more than one, and must be one of them |
| `director-cpi.name` | `default` | The name the CPI config is uploaded under. Refused without `cpis` |

`default` may be given without `cpis`, for a CPI uploaded by some other means: Genesis then tells the director's deployments of it and uploads nothing.

```yaml
bosh-configs:
  cpi:
    enabled: true
  director-cpi:
    default: east
    cpis:
      - name: east
        type: openstack
        properties: { ... }
      - name: west
        type: openstack
        properties: { ... }
```

## `stemcells`

| Key | Default | What it does |
|-----|---------|--------------|
| `stemcells.os` | the manifest's, or the current Ubuntu LTS where it names none | The operating system of the stemcells Genesis looks for, such as `ubuntu-jammy` |
| `stemcells.type` | either, a light one where there is one | `light` or `regular` |
