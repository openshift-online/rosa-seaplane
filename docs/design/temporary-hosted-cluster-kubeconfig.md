# Temporary kubeconfig for cluster creators

> **Status: Proposed, temporary.** This path exists so a cluster creator can use
> `oc` or `kubectl` before AWS IAM authentication for hosted clusters is
> available. Remove it once that design is the way creators reach the
> kube-apiserver. See
> [AWS IAM authentication for hosted clusters](aws-iam-hosted-cluster-authentication.md).

**Last Updated Date**: 2026-12-08

## Summary

The Platform API returns a kubeconfig for a hosted cluster. The file contains the API address, the cluster CA, and a one-hour token for a service account bound to `cluster-admin`. HyperShift's admin kubeconfig stays in its secret on the management cluster.

## Context

A creator can provision a hosted cluster through the Platform API and still has no credential for that cluster's kube-apiserver. HyperShift writes an admin kubeconfig into a secret on the management cluster while it builds the hosted control plane. The login in that file is a `system:admin` client certificate, valid for about a year, and the platform uses it to manage the cluster.

AWS IAM authentication is the lasting design: the creator's own AWS identity is mapped to `cluster-admin`, and `rosactl cluster kubeconfig` already writes an exec kubeconfig that presigns `sts:GetCallerIdentity`. The hosted cluster does not yet accept those tokens. This proposal covers the gap and is deleted when they do.

## Flow

```mermaid
sequenceDiagram
    actor Creator as Cluster creator
    participant API as Platform API
    participant Helper as Helper on the management cluster
    participant Admin as Admin kubeconfig secret
    participant KAS as Hosted kube-apiserver

    Creator->>API: GET /api/v0/clusters/{id}/kubeconfig (SigV4)
    API->>API: Owning account and Cedar check
    API->>Helper: Request a one-hour token
    Helper->>Admin: Read the admin kubeconfig
    Helper->>KAS: TokenRequest for the service account
    KAS-->>Helper: One-hour token
    Helper-->>API: Token only
    API-->>Creator: Kubeconfig file
```

The hosted kube-apiserver runs as a pod on the management cluster and signs credentials for the hosted cluster. The helper shows the `system:admin` certificate only to prove it may request a token. The hosted API then signs a new token for the service account.

## Credential

Each hosted cluster has one service account bound to `cluster-admin`. On each allowed request the helper asks that cluster's kube-apiserver for a token with a lifetime of one hour.

The token is the login inside the file returned to the caller. `kubectl` does not refresh a token embedded in a kubeconfig, so the caller requests a new file when the hour ends. The API server does not store the token. Deleting the service account invalidates every outstanding token for it. That deletion is the emergency brake. There is no per-token revocation list.

The admin kubeconfig remains the platform credential. Returning it would hand out a long-lived `system:admin` certificate that Kubernetes client authentication does not revoke.

The one-hour lifetime is the proposed default. A different lifetime can be chosen without changing the rest of this design.

## Authorization

`GET /api/v0/clusters/{id}/kubeconfig` is allowed only when both of these hold:

- The SigV4 account id owns the cluster.
- Cedar allows the caller the action `GetClusterKubeconfig`.

`GetClusterKubeconfig` is not a member of `ReadOnly`. Permission to describe a cluster does not include permission to become `cluster-admin`. Any principal in the owning account with that action may call the endpoint. The check is account ownership plus the Cedar action, not a match against `creatorARN`. `creatorARN` remains the input for AWS IAM authentication.

The account id is the authenticated SigV4 account. A caller-supplied ARN is not proof of ownership. The regional-cluster principal that skips Cedar on other routes is refused here.

## Helper

The helper runs on the management cluster, where the admin kubeconfig secret is readable. The Platform API calls it with the platform workload role after the checks above succeed. Operators do not invoke it with `zoa run`.

The helper returns the token and nothing else. The token is not written to the ZOA execution output store. Operators can download action output from that store, and a copy there would be a second `cluster-admin` credential.

Existing secret reads refuse hosted-cluster namespaces and secret names containing `kubeconfig`. This helper is a narrow exception to that rule: it reads the admin kubeconfig, uses it for one TokenRequest, and does not return the certificate.

## Audit

Every request writes an audit record with the account id, caller ARN, cluster id, and allow or deny. The record does not include the token or the kubeconfig.

## CLI and documentation

A temporary CLI command downloads the file. `rosactl cluster kubeconfig` stays the AWS IAM exec kubeconfig and is unchanged.

Operator and customer docs for the command state that the file lasts one hour, that deleting the service account cancels outstanding tokens, and that the endpoint, the Cedar action, the service account, the helper, and the command are removed when AWS IAM authentication is live.

## Removal

When creators can authenticate to the kube-apiserver with their own AWS credentials:

- Delete `GET /api/v0/clusters/{id}/kubeconfig` and `GetClusterKubeconfig`.
- Delete the per-cluster service account and its binding.
- Delete the helper.
- Delete the temporary CLI command and its docs.

## Acceptance

- A caller in the owning account with `GetClusterKubeconfig` receives a kubeconfig and can use it with `oc` or `kubectl`.
- A caller from any other account is rejected.
- A caller in the owning account without `GetClusterKubeconfig` is rejected.
- The audit record for the request exists and does not contain the token.
