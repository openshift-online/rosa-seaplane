"""Execute shell boundaries with local fakes, without AWS or containers."""
import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]


class ShellTests(unittest.TestCase):
    def run_shell(self, script, cwd=ROOT, **env):
        return subprocess.run(["bash", "-euc", script], cwd=cwd, capture_output=True, text=True,
                              env={**os.environ, **env})

    def openapi_ui_fixture(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        root = Path(temp.name)
        (root / "scripts").symlink_to(ROOT / "scripts")
        (root / "Makefile").symlink_to(ROOT / "Makefile")
        (root / "terraform/config").mkdir(parents=True)
        (root / "terraform/config/main.tf").touch()
        (root / "api/hack/openapi-ui").mkdir(parents=True)
        (root / "api/Makefile").write_text("""openapi-ui:
\t@test -z "$$AWS_ENDPOINT_URL" && test -z "$$AWS_ENDPOINT_URL_STS"
\t@if test "$$AWS_PROFILE" = developer; then test "$$AWS_CONFIG_FILE" = "$$SEAPLANE_API_DIR/config"; else \\
\t  grep -Fq "[profile $$AWS_PROFILE]" "$$AWS_CONFIG_FILE" && \\
\t  grep -Fq "role_arn = arn:aws:iam::$$EXPECTED_ACCOUNT_ID:role/rosa-seaplane-account-admin" "$$AWS_CONFIG_FILE"; fi
\t@echo "launch $$AWS_PROFILE $$EXPECTED_ACCOUNT_ID $$AWS_REGION $$API_URL"
""")
        accounts = str(root / "accounts.json")
        env = dict(SEAPLANE_API_DIR=str(root / "api"), AWS_CONFIG_FILE=str(root / "api/config"),
                   RRP_ACCOUNTS_INT=accounts, RRP_ACCOUNTS_STAGE=accounts, RRP_ACCOUNTS_DEV=accounts,
                   AWS_ENDPOINT_URL="https://other.example", AWS_ENDPOINT_URL_STS="https://other.example",
                   RRP_AWS_PROFILES_PRESET="", CUSTOMER_PROFILE="", CUSTOMER_ACCOUNT_ID="", ID="")
        return root, env

    def test_openapi_ui_targets_and_accounts(self):
        root, env = self.openapi_ui_fixture()
        gateway = "https://abc123.execute-api.us-west-2.amazonaws.com/prod"
        (root / ".ephemeral-envs").write_text(f"1234 STATE=ready REGION=us-west-2 API_URL={gateway}\n")
        targets = [
            ("int", "", "us-east-1", "https://api.us-east-1.int0.rosa.devshift.org"),
            ("stage", "", "us-east-1", "https://api.us-east-1.stg0.rosa.devshift.org"),
            ("ephemeral", " ID=1234", "us-west-2", gateway),
        ]
        for shared in (False, True):
            if shared:
                record = {"rc_account_id": "111111111111", "mc_account_ids": {"mc01": "222222222222"},
                          "hcp_account_id": "333333333333"}
                (root / "accounts.json").write_text(json.dumps({"control_account_id": "444444444444", "us-east-1": record}))
            for name, args, region, url in targets:
                with self.subTest(target=name, shared=shared):
                    command = f"make {name}-openapi-ui{args} AWS_PROFILE=other AWS_REGION=other API_URL=https://other.example"
                    customer = f"rrp-{name}-customer 333333333333"
                    if not shared:
                        command += " CUSTOMER_PROFILE=developer CUSTOMER_ACCOUNT_ID=123456789012"
                        customer = "developer 123456789012"
                    result = self.run_shell(command, cwd=root, **env)
                    self.assertEqual(result.returncode, 0, result.stderr)
                    self.assertIn(f"launch {customer} {region} {url}", result.stdout)

    def test_openapi_ui_requires_verified_customer(self):
        root, env = self.openapi_ui_fixture()
        region = {"rc_account_id": "111111111111", "mc_account_ids": {"mc01": "222222222222"}}
        (root / "accounts.json").write_text(json.dumps({"control_account_id": "444444444444", "us-east-1": region}))
        for args in ("", "CUSTOMER_PROFILE=developer", "CUSTOMER_ACCOUNT_ID=123456789012",
                     "CUSTOMER_PROFILE=developer CUSTOMER_ACCOUNT_ID=123"):
            result = self.run_shell("make int-openapi-ui " + args, cwd=root, **env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("Set CUSTOMER_PROFILE and", result.stderr)
            self.assertNotIn("launch ", result.stdout)

    def test_ephemeral_openapi_ui_picks_only_ready_environments(self):
        root, env = self.openapi_ui_fixture()
        url = "https://abc123.execute-api.us-east-1.amazonaws.com/prod"
        picker = root / "fzf"
        picker.write_text("#!/bin/sh\ntail -n 1\n")
        picker.chmod(0o755)
        env.update(PATH=f"{root}:{os.environ['PATH']}", RRP_AWS_PROFILES_PRESET="1")
        (root / ".ephemeral-envs").write_text(
            "one STATE=ready REGION=us-east-1 API_URL=https://other.execute-api.us-east-1.amazonaws.com/prod\n"
            f"two STATE=ready REGION=us-east-1 API_URL={url}\n"
            "old STATE=deprovisioned\n")
        result = self.run_shell("make ephemeral-openapi-ui ID=two", cwd=root, **env)
        self.assertNotEqual(result.returncode, 0)
        self.assertIn("Set CUSTOMER_PROFILE and CUSTOMER_ACCOUNT_ID", result.stderr)
        env.update(CUSTOMER_PROFILE="developer", CUSTOMER_ACCOUNT_ID="123456789012")
        result = self.run_shell("make ephemeral-openapi-ui", cwd=root, **env)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(f"launch developer 123456789012 us-east-1 {url}", result.stdout)
        for record, error in [
            (f"STATE=provisioning REGION=us-east-1 API_URL={url}", "ready"),
            (f"STATE=ready REGION=us-east-1 RHOBS_API_URL={url}", "API_URL"),
            (f"STATE=ready API_URL={url}", "REGION"),
            (f"STATE=ready REGION=us-west-2 API_URL={url}", "API_URL"),
        ]:
            (root / ".ephemeral-envs").write_text(f"test {record}\n")
            result = self.run_shell("make ephemeral-openapi-ui ID=test", cwd=root, **env)
            self.assertNotEqual(result.returncode, 0)
            self.assertIn(error, result.stderr)
            self.assertNotIn("launch ", result.stdout)

    def ci_block(self):
        source = (ROOT / "ci/e2e-tests.sh").read_text()
        start = source.index("# Enrollment never supplies")
        return source[start:source.index("platform_rc=0", start)]

    def run_ci(self, directory, transact="", **env):
        """Run the CI enrollment and seeding block with fake aws/awscurl that log every call."""
        log = Path(directory) / "calls"
        script = f"""aws() {{
  if [[ "$1" == configure ]]; then [[ -z "${{NO_CUSTOMER:-}}" ]]; return; fi
  if [[ "$1" == sts ]]; then if [[ "$*" == *rrp-customer* ]]; then echo 222222222222; else echo 111111111111; fi; return; fi
  [[ "$1 $2 $3" == "dynamodb transact-write-items --cli-input-json" ]] || {{ echo "unexpected aws $*" >&2; return 1; }}
  printf 'seed %s %s\\n' "$AWS_PROFILE" "$(jq -c . <<<"$4")" >> "$LOG"
  {transact}
}}
awscurl() {{ printf 'enroll %s\\n' "$*" >> "$LOG"; }}
export -f aws awscurl
""" + self.ci_block() + '\necho suite >> "$LOG"\n'
        env = {"E2E_CUSTOMER_ACCOUNT_ID": "", "E2E_ACCOUNT_ID": "", "ZOA_DEPLOYMENT_NAME": "", **env}
        result = self.run_shell(script, BASE_URL="https://example.test", AWS_DEFAULT_REGION="us-east-1",
                                LOG=str(log), REPO_ROOT=str(ROOT), **env)
        return result, log.read_text().splitlines() if log.exists() else []

    def test_candidate_grant_only_for_disposable_accounts(self):
        script = """aws() {
  if [[ "$*" == *rrp-customer* ]]; then echo 222222222222; else echo 111111111111; fi
}
awscurl() {
  if [[ "$*" == *"/api/v0/feature_gate" ]]; then
    account=111111111111
    if [[ "$AWS_PROFILE" == rrp-customer ]]; then account=222222222222; fi
    jq --arg ns "account-$account" '.metadata.name = "features" | .metadata.namespace //= $ns' <<<"$GATE"
    return
  fi
  printf '%s %s\\n' "$AWS_PROFILE" "$*" >> "$LOG"
}
export -f aws awscurl
ci/e2e-hooks/seed-upgrade-channels.sh
"""
        with tempfile.TemporaryDirectory() as directory:
            tmp = Path(directory)
            log = tmp / "grants"
            endpoint = "https://example.test"
            (tmp / "eph-prefix").write_text("eph-abcxyz")
            (tmp / "regional-terraform-outputs.json").write_text(json.dumps({
                "deployment_name": {"value": "us-east-1-eph-abcxyz"},
                "api_gateway_invoke_url": {"value": endpoint},
            }))
            env = dict(SHARED_DIR=directory, CREDS_DIR=directory, LOG=str(log), RC_AWS_PROFILE="rrp-rc",
                       AWS_DEFAULT_REGION="us-east-1", BASE_URL=endpoint, E2E_ACCOUNT_ID="111111111111",
                       E2E_CUSTOMER_ACCOUNT_ID="222222222222",
                       GATE='{"metadata":{"name":"features"},"spec":{"featureSet":"Default"}}')
            result = self.run_shell(script, **env)
            self.assertEqual(result.returncode, 0, result.stderr)
            grants = log.read_text().splitlines()
            self.assertEqual(len(grants), 2)
            for request, account in zip(grants, ("111111111111", "222222222222")):
                self.assertTrue(request.startswith("rrp-rc "))
                self.assertTrue(request.endswith("/account_feature_gates/" + account))
                self.assertIn("-X POST", request)
                self.assertIn('"featureGates":{"PrivateUpgradeChannels":true}', request)
            log.unlink()
            for overrides, success in [
                ({"BASE_URL": "https://standing.test"}, True),
                ({"E2E_ACCOUNT_ID": "333333333333"}, False),
                ({"GATE": '{"metadata":{"namespace":"account-999999999999"},"spec":{"featureSet":"Default"}}'}, False),
                ({"GATE": '{"spec":{"featureGates":{"PrivateUpgradeChannels":true}}}'}, True),
                ({"GATE": '{"spec":{"featureGates":{"PrivateUpgradeChannels":false}}}'}, False),
                ({"GATE": '{"metadata":{"uid":"exists"},"spec":{"featureGates":{"Other":true}}}'}, False),
            ]:
                result = self.run_shell(script, **{**env, **overrides})
                self.assertEqual(result.returncode == 0, success, result.stderr)
                self.assertFalse(log.exists(), overrides)
            (tmp / "api_url").write_text(endpoint)
            result = self.run_shell(script, **env)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertFalse(log.exists())

    def run_seed_script(self, directory, role_name=None, user_name=None):
        """Run the direct seed script against a fake AWS CLI and return its write payloads."""
        directory = Path(directory)
        fake_bin = directory / "bin"
        fake_bin.mkdir(parents=True, exist_ok=True)
        log = directory / "seed-calls"
        log.unlink(missing_ok=True)
        fake_aws = fake_bin / "aws"
        fake_aws.write_text("""#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2 $3" == "dynamodb transact-write-items --cli-input-json" ]]
printf '%s %s\\n' "$AWS_PROFILE" "$4" >> "$SEED_LOG"
""")
        fake_aws.chmod(0o755)
        env = {**os.environ, "PATH": f"{fake_bin}:{os.environ['PATH']}", "SEED_LOG": str(log)}
        env.pop("ROLE_NAME", None)
        env.pop("USER_NAME", None)
        if role_name is not None:
            env["ROLE_NAME"] = role_name
        if user_name is not None:
            env["USER_NAME"] = user_name
        result = subprocess.run(
            [ROOT / "scripts/dev/seed-authz-grants.sh", "111111111111", "us-east-1-test"],
            cwd=ROOT, capture_output=True, text=True, env=env,
        )
        return result, log.read_text().splitlines() if log.exists() else []

    def test_ci_enrolls_then_seeds_grants(self):
        for prefix, env in (("us-east-1", {}), ("us-east-1-xg4y", {"ZOA_DEPLOYMENT_NAME": "us-east-1-xg4y"})):
            with self.subTest(prefix=prefix), tempfile.TemporaryDirectory() as directory:
                result, calls = self.run_ci(directory, **env)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertIn('{"accountId":"111111111111"}', calls[0])
                self.assertIn('{"accountId":"222222222222"}', calls[1])
                self.assert_seed(self.seed_transactions(calls[2:6]), "111111111111", prefix)
                self.assert_seed(self.seed_transactions(calls[6:10]), "222222222222", prefix)
                self.assert_platform_feature_gate_seed(calls[10:12], "111111111111", prefix)
                self.assertEqual(calls[12], "suite")

    def test_ci_skips_missing_customer_profile(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_ci(directory, NO_CUSTOMER="1")
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertIn('{"accountId":"111111111111"}', calls[0])
            self.assert_seed(self.seed_transactions(calls[1:5]), "111111111111", "us-east-1")
            self.assert_platform_feature_gate_seed(calls[5:7], "111111111111", "us-east-1")
            self.assertEqual(calls[7:], ["suite"])

    def seed_transactions(self, calls):
        """Return one account's seed rows, checking each record is its own rrp-rc transaction."""
        transactions = []
        for call in calls:
            kind, profile, body = call.split(" ", 2)
            self.assertEqual((kind, profile), ("seed", "rrp-rc"))
            transactions.append(json.loads(body)["TransactItems"])
        # A policy, then its attachment's management and lookup rows, per grant.
        self.assertEqual([len(items) for items in transactions], [1, 2, 1, 2])
        return [item for items in transactions for item in items]

    def assert_platform_feature_gate_seed(self, calls, account, prefix):
        self.assertEqual(len(calls), 2)
        policy_rows = json.loads(calls[0].split(" ", 2)[2])["TransactItems"]
        attachment_rows = json.loads(calls[1].split(" ", 2)[2])["TransactItems"]
        self.assertEqual(len(policy_rows), 1)
        self.assertEqual(len(attachment_rows), 2)

        policy_put = policy_rows[0]["Put"]
        policy = policy_put["Item"]
        self.assertEqual((policy_put["TableName"], policy["pk"]["S"], policy["sk"]["S"]),
                         (f"{prefix}-authz-policies", f"ACCOUNT#{account}",
                          "POLICY#platform-account-feature-gate-admin"))
        policy_record = json.loads(policy["record"]["S"])
        self.assertEqual(policy_record["Content"],
                         'permit(principal, action == Seaplane::Action::"ManageAccountFeatureGate", resource);')

        for row in attachment_rows:
            put = row["Put"]
            item = put["Item"]
            self.assertEqual(put["TableName"], f"{prefix}-authz-global")
            self.assertEqual(item["sk"]["S"], "ATTACHMENT#platform-account-feature-gate-admin")
            record = json.loads(item["record"]["S"])
            self.assertEqual(record["Policy"], {"ID": "platform-account-feature-gate-admin", "Kind": "custom"})
            self.assertEqual(record["PrincipalARN"], f"arn:aws:iam::{account}:role/rosa-seaplane-account-admin")

    def assert_seed(self, items, account, prefix):
        """Rows must match the API storage contract exactly (see the API raw-seed contract test)."""
        role_arn = f"arn:aws:iam::{account}:role/rosa-seaplane-account-admin"
        key = f"ACCOUNT#{account}"
        self.assertEqual(len(items), 6)
        for item in items:
            self.assertEqual(item["Put"]["ConditionExpression"], "attribute_not_exists(pk)")
        rows = [{k: v["S"] for k, v in item["Put"]["Item"].items()} | {"table": item["Put"]["TableName"]}
                for item in items]
        contents = {"e2e-all-actions": 'permit(principal, action in Seaplane::Action::"AllActions", resource) '
                                       'unless { context.requestLabels.hasTag("authz-deny-probe") };',
                    "e2e-policy-admin": 'permit(principal, action in Seaplane::Action::"PolicyAdmin", resource);'}
        for index, (policy_id, content) in enumerate(contents.items()):
            policy, attachment, lookup = rows[3 * index:3 * index + 3]
            self.assertEqual((policy["table"], policy["pk"], policy["sk"]),
                             (f"{prefix}-authz-policies", key, f"POLICY#{policy_id}"))
            self.assertEqual(json.loads(policy["record"]), {"ID": policy_id, "OwnerAccountID": account, "Content": content,
                                                            "Revision": policy["revision"], "Kind": "custom"})
            self.assertEqual([(row["table"], row["pk"], row["sk"]) for row in (attachment, lookup)], [
                (f"{prefix}-authz-global", key, f"ATTACHMENT#{policy_id}"),
                (f"{prefix}-authz-global", f"{key}#ROLE#aws/{account}/rosa-seaplane-account-admin", f"ATTACHMENT#{policy_id}")])
            for row in (attachment, lookup):
                self.assertEqual(row["revision"], attachment["revision"])
                self.assertEqual(json.loads(row["record"]), {
                    "Policy": {"ID": policy_id, "Kind": "custom"}, "PrincipalARN": role_arn, "Scope": "global",
                    "ID": policy_id, "OwnerAccountID": account, "Region": "", "Revision": attachment["revision"]})
        revisions = {row["revision"] for row in rows}
        self.assertEqual(len(revisions), 4)
        for revision in revisions:
            self.assertRegex(revision, r"^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$")

    def test_ci_seeding_reruns_and_failures(self):
        # A record is already seeded only when every row's condition failed; one missing row
        # ("None") means a half-written attachment that a rerun cannot repair.
        cases = {"seeded": ("echo 'TransactionCanceledException: [ConditionalCheckFailed, ConditionalCheckFailed]' >&2; return 255", True, ""),
                 "partial": ("echo 'TransactionCanceledException: [ConditionalCheckFailed, None]' >&2; return 255", False, "[ConditionalCheckFailed, None]"),
                 "denied": ("echo 'AccessDeniedException' >&2; return 255", False, "AccessDeniedException")}
        for name, (transact, accepted, error) in cases.items():
            with self.subTest(name), tempfile.TemporaryDirectory() as directory:
                result, calls = self.run_ci(directory, transact=transact)
                self.assertEqual(result.returncode == 0, accepted, result.stderr)
                self.assertEqual(calls[-1] == "suite", accepted)
                if accepted:
                    self.assertIn("already seeded", result.stdout)
                else:
                    self.assertIn(error, result.stderr)

    def test_ci_seeding_repairs_partial_grants(self):
        """An existing record must not stop the account's other records from being written."""
        transact = ('if [[ "$4" == *POLICY#e2e-policy-admin* ]]; then '
                    "echo 'TransactionCanceledException: [ConditionalCheckFailed]' >&2; return 255; fi")
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_ci(directory, transact=transact)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(sum(call.startswith("seed ") for call in calls), 10)
            self.assertEqual(result.stdout.count("POLICY#e2e-policy-admin for"), 2)
            self.assertEqual(result.stdout.count("Seeded authz record"), 8)
            self.assertEqual(calls[-1], "suite")

    def test_seed_script_rejects_bad_arguments(self):
        for args in ([], ["12345", "us-east-1"], ["111111111111", ""]):
            with self.subTest(args=args):
                result = subprocess.run([ROOT / "scripts/dev/seed-authz-grants.sh", *args], capture_output=True, text=True)
                self.assertEqual(result.returncode, 2)
                self.assertIn("usage:", result.stderr)

    def test_seed_script_defaults_to_account_admin_role(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_seed_script(directory)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assertEqual(len(calls), 4)
            self.assertTrue(all(call.startswith("rrp-rc ") for call in calls))
            self.assert_seed(self.seed_transactions(["seed " + call for call in calls]),
                             "111111111111", "us-east-1-test")

    def assert_principal_seed(self, calls, principal_arn, lookup_key, ids):
        account = "111111111111"
        contents = (
            'permit(principal, action in Seaplane::Action::"AllActions", resource) '
            'unless { context.requestLabels.hasTag("authz-deny-probe") };',
            'permit(principal, action in Seaplane::Action::"PolicyAdmin", resource);',
        )
        self.assertEqual(len(calls), 4)
        rows = []
        for call in calls:
            profile, body = call.split(" ", 1)
            self.assertEqual(profile, "rrp-rc")
            rows.extend(json.loads(body)["TransactItems"])
        self.assertEqual(len(rows), 6)
        decoded = []
        for item in rows:
            self.assertEqual(list(item), ["Put"])
            put = item["Put"]
            self.assertEqual(put["ConditionExpression"], "attribute_not_exists(pk)")
            decoded.append({key: value["S"] for key, value in put["Item"].items()} |
                           {"table": put["TableName"]})
        for index, policy_id in enumerate(ids):
            policy, attachment, lookup = decoded[3 * index:3 * index + 3]
            key = f"ACCOUNT#{account}"
            self.assertEqual((policy["table"], policy["pk"], policy["sk"]),
                             ("us-east-1-test-authz-policies", key, f"POLICY#{policy_id}"))
            self.assertEqual(json.loads(policy["record"]), {
                "ID": policy_id, "OwnerAccountID": account, "Content": contents[index],
                "Revision": policy["revision"], "Kind": "custom",
            })
            self.assertEqual([(row["table"], row["pk"], row["sk"]) for row in (attachment, lookup)], [
                ("us-east-1-test-authz-global", key, f"ATTACHMENT#{policy_id}"),
                ("us-east-1-test-authz-global", lookup_key, f"ATTACHMENT#{policy_id}"),
            ])
            for row in (attachment, lookup):
                self.assertEqual(row["revision"], attachment["revision"])
                self.assertEqual(json.loads(row["record"]), {
                    "Policy": {"ID": policy_id, "Kind": "custom"}, "PrincipalARN": principal_arn,
                    "Scope": "global", "ID": policy_id, "OwnerAccountID": account,
                    "Region": "", "Revision": attachment["revision"],
                })

    def assert_role_seed(self, calls, role_name):
        account = "111111111111"
        principal_arn = f"arn:aws:iam::{account}:role/{role_name}"
        lookup_key = f"ACCOUNT#{account}#ROLE#aws/{account}/{role_name}"
        if role_name == "rosa-seaplane-account-admin":
            ids = ("e2e-all-actions", "e2e-policy-admin")
        else:
            suffix = hashlib.sha256(principal_arn.encode()).hexdigest()
            ids = (f"e2e-all-actions-{suffix}", f"e2e-policy-admin-{suffix}")
        self.assert_principal_seed(calls, principal_arn, lookup_key, ids)

    def test_seed_script_targets_exact_user_name(self):
        account = "111111111111"
        user_name = "gbranco"
        principal_arn = f"arn:aws:iam::{account}:user/{user_name}"
        lookup_key = f"ACCOUNT#{account}#EXACT#{principal_arn}"
        suffix = hashlib.sha256(principal_arn.encode()).hexdigest()
        ids = (f"e2e-all-actions-{suffix}", f"e2e-policy-admin-{suffix}")
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_seed_script(directory, user_name=user_name)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assert_principal_seed(calls, principal_arn, lookup_key, ids)

    def test_seed_script_targets_named_role_with_stable_ids(self):
        role_name = "rosa-test-developer"
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_seed_script(directory, role_name)
            self.assertEqual(result.returncode, 0, result.stderr)
            self.assert_role_seed(calls, role_name)
            first_ids = [json.loads(call.split(" ", 1)[1])["TransactItems"][0]["Put"]["Item"]["sk"]["S"]
                         for call in calls]
            result, rerun_calls = self.run_seed_script(directory, role_name)
            self.assertEqual(result.returncode, 0, result.stderr)
            rerun_ids = [json.loads(call.split(" ", 1)[1])["TransactItems"][0]["Put"]["Item"]["sk"]["S"]
                         for call in rerun_calls]
            self.assertEqual(rerun_ids, first_ids)

    def test_seed_script_rejects_invalid_role_name(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_seed_script(directory, "team/developer")
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("ROLE_NAME must be a valid IAM role name", result.stderr)
            self.assertEqual(calls, [])

    def test_seed_script_rejects_invalid_user_name_and_two_targets(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_seed_script(directory, user_name="bad/name")
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("USER_NAME must be a valid IAM user name", result.stderr)
            self.assertEqual(calls, [])

            result, calls = self.run_seed_script(directory, role_name="developer", user_name="gbranco")
            self.assertEqual(result.returncode, 2, result.stderr)
            self.assertIn("set only one of ROLE_NAME or USER_NAME", result.stderr)
            self.assertEqual(calls, [])

    def test_ci_rejects_customer_account_mismatch(self):
        with tempfile.TemporaryDirectory() as directory:
            result, calls = self.run_ci(directory, E2E_CUSTOMER_ACCOUNT_ID="111111111111")
            self.assertNotEqual(result.returncode, 0)
            self.assertIn("rrp-customer account", result.stderr)
            self.assertEqual(calls, [])


if __name__ == "__main__":
    unittest.main()
