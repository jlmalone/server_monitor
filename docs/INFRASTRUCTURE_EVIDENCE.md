# Infrastructure evidence

`sm doctor` exposes a version 1 evidence envelope alongside its existing
component summaries. The envelope adapts local producer records. Adapters
leave native schemas, signing and configuration ownership with their producers.

## Observation fields

| Field | Meaning |
|---|---|
| `component` and `type` | Producer and observation kind |
| `machineId` | Enrolled machine UUID when the producer establishes it |
| `observedAt` | Producer observation time in ISO 8601 |
| `validUntil` | Latest instant at which the adapter accepts this evidence as current |
| `sourceRevision` | Typed revision, such as a catalog revision or packaged source commit |
| `policyGeneration` | Typed policy identity, such as a digest of the enforced policy document |
| `state` | `observed`, `historical`, `declared`, or `unknown` |
| `failureReason` | Reason evidence could not be established |
| `value` | The observation type's payload |

Use `null` for an unavailable field. An observation with an expiration must
remain within that expiration at the time of use. A parent's newer timestamp
cannot renew child evidence. A cached mount reading can establish what was
reported at its observation time. A release declaration can establish what was
packaged. Neither supplies current runtime evidence by itself.

The network adapter checks the producer timestamp and the status file's
modification time. Containment expires at the earlier of the status expiry
and the independent rule observation's expiry. The transfer and supervisor
adapters apply their own freshness limits independently. Catalog revisions and
their local exchange times remain distinct. A current index read cannot renew
an old byte verification or establish how recently an unchanged drive was scanned.

## Identity scopes

| Identity | Scope and source |
|---|---|
| Machine | Operator-enrolled UUID confirmed by Darkmesh or a bound peer observation |
| Catalog origin | Sietch publisher UUID. An operator can bind it to the same machine UUID |
| Physical device | Operator-assigned UUID shared by all enrolled roots on one physical drive |
| Volume | Mounted filesystem identity, independent of its mount path and label |
| Root | Enrolled root UUID within its catalog origin |
| Location | Origin, root and relative path |
| Content | Digest of the file bytes, with its algorithm and size |

An origin remains distinct from machine evidence until a binding is known.
An SSH alias, device label, mount path, or count of catalog locations supplies
no proof of physical independence. A Unix device and inode can bind a current
root observation to a supplied physical mapping. They do not replace that
mapping. Two matching locations on a single mapped physical device count as
one device. Unknown or conflicting mappings supply no independent-copy proof.

CHOAM MOVE cleanup still requires independent, fresh destination and source
verification through its guarded workflow. Historical catalog and storage
observations are available to read-only reconciliation and planning.
