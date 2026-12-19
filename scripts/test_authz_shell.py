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
        env = {"E2E_CUSTOMER_ACCOUNT_ID": "", "E2E_ACCOUNT_ID": "", "ZOA_DEPLOYMENT_NAME": "",
               "USER_NAME": "", "ROLE_NAME": "", "SEED_POLICY_ADMIN": "true", **env}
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

    def run_seed_script(self, directory, role_name=None, user_name=None, stage_args=None, **inherited):
        """Run the seed script directly or through make stage-seed-authz-shell with local fakes."""
        directory = Path(directory)
        fake_bin = directory / "bin"
        fake_bin.mkdir(parents=True, exist_ok=True)
        log = directory / "seed-calls"
        log.unlink(missing_ok=True)
        fake_aws = fake_bin / "aws"
        fake_aws.write_text("""#!/usr/bin/env bash
set -euo pipefail
case "$1 $2" in
    'configure get') exit 1 ;;
    'configure export-credentials') echo '{"AccessKeyId":"fake","SecretAccessKey":"fake"}'; exit ;;
esac
[[ "$1 $2 $3" == "dynamodb transact-write-items --cli-input-json" ]]
printf '%s %s\\n' "$AWS_PROFILE" "$4" >> "$SEED_LOG"
""")
        fake_aws.chmod(0o755)
        env = {**os.environ, "PATH": f"{fake_bin}:{os.environ['PATH']}", "SEED_LOG": str(log)}
        env.pop("ROLE_NAME", None)
        env.pop("USER_NAME", None)
        env.pop("SEED_POLICY_ADMIN", None)
        env.update(inherited)
        if role_name is not None:
            env["ROLE_NAME"] = role_name
        if user_name is not None:
            env["USER_NAME"] = user_name
        command = [ROOT / "scripts/dev/seed-authz-grants.sh", "111111111111", "us-east-1-test"]
        if stage_args is not None:
            accounts = directory / "accounts.json"
            accounts.write_text(json.dumps({
                "control_account_id": "222222222222",
                "us-east-1": {"rc_account_id": "333333333333", "mc_account_ids": {"mc01": "444444444444"}},
            }))
            engine = fake_bin / "container"
            engine.write_text("""#!/usr/bin/env bash
set -euo pipefail
[[ "$1 $2" != "image inspect" ]] || exit 0
[[ "$1" == run ]]
# Only variables explicitly forwarded with -e reach the seed script.
unset ROLE_NAME USER_NAME SEED_POLICY_ADMIN
while [[ "$1" != rosa-regional-ci ]]; do
    if [[ "$1" == -e ]]; then shift; export "$1"; fi
    shift
done
shift
exec "$@"
""")
            engine.chmod(0o755)
            env.update(CONTAINER_ENGINE=str(engine), RRP_ACCOUNTS_STAGE=str(accounts))
            command = ["make", "stage-seed-authz-shell", "ACCOUNT_ID=111111111111", *stage_args]
        result = subprocess.run(command, cwd=ROOT, capture_output=True, text=True, env=env)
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

    def assert_principal_seed(self, calls, principal_arn, lookup_key, ids, prefix="us-east-1-test"):
        account = "111111111111"
        contents = (
            'permit(principal, action in Seaplane::Action::"AllActions", resource) '
            'unless { context.requestLabels.hasTag("authz-deny-probe") };',
            'permit(principal, action in Seaplane::Action::"PolicyAdmin", resource);',
        )
        self.assertEqual(len(calls), 2 * len(ids))
        rows = []
        for call in calls:
            profile, body = call.split(" ", 1)
            self.assertEqual(profile, "rrp-rc")
            rows.extend(json.loads(body)["TransactItems"])
        self.assertEqual(len(rows), 3 * len(ids))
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
                             (f"{prefix}-authz-policies", key, f"POLICY#{policy_id}"))
            self.assertEqual(json.loads(policy["record"]), {
                "ID": policy_id, "OwnerAccountID": account, "Content": contents[index],
                "Revision": policy["revision"], "Kind": "custom",
            })
            self.assertEqual([(row["table"], row["pk"], row["sk"]) for row in (attachment, lookup)], [
                (f"{prefix}-authz-global", key, f"ATTACHMENT#{policy_id}"),
                (f"{prefix}-authz-global", lookup_key, f"ATTACHMENT#{policy_id}"),
            ])
            for row in (attachment, lookup):
                self.assertEqual(row["revision"], attachment["revision"])
                self.assertEqual(json.loads(row["record"]), {
                    "Policy": {"ID": policy_id, "Kind": "custom"}, "PrincipalARN": principal_arn,
                    "Scope": "global", "ID": policy_id, "OwnerAccountID": account,
                    "Region": "", "Revision": attachment["revision"],
                })

    def test_stage_seed_grants(self):
        account = "111111111111"
        for args, principal, admin in [
            ([], "role/rosa-seaplane-account-admin", True),
            (["ROLE_NAME=rosa-seaplane-account-admin"], "role/rosa-seaplane-account-admin", False),
            (["USER_NAME=developer"], "user/developer", False),
            (["ROLE_NAME=developer"], "role/developer", False),
            (["USER_NAME=developer", "SEED_POLICY_ADMIN=true"], "user/developer", True),
            (["ROLE_NAME=developer", "SEED_POLICY_ADMIN=false"], "role/developer", False),
        ]:
            with self.subTest(args=args), tempfile.TemporaryDirectory() as directory:
                result, calls = self.run_seed_script(directory, stage_args=args)
                self.assertEqual(result.returncode, 0, result.stderr)
                arn = f"arn:aws:iam::{account}:{principal}"
                kind, name = principal.split("/")
                lookup = f"EXACT#{arn}" if kind == "user" else f"ROLE#aws/{account}/{name}"
                suffix = "" if principal == "role/rosa-seaplane-account-admin" else "-" + hashlib.sha256(arn.encode()).hexdigest()
                ids = ["e2e-all-actions" + suffix]
                if admin:
                    ids.append("e2e-policy-admin" + suffix)
                self.assert_principal_seed(calls, arn, f"ACCOUNT#{account}#{lookup}", ids, "us-east-1")

    def test_stage_seed_rejects_inherited_grant_options(self):
        for key in ("USER_NAME", "ROLE_NAME", "SEED_POLICY_ADMIN"):
            with self.subTest(key=key), tempfile.TemporaryDirectory() as directory:
                args = ["USER_NAME=developer"] if key == "SEED_POLICY_ADMIN" else []
                result, calls = self.run_seed_script(directory, stage_args=args, **{key: "true"})
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(f"Pass {key} on the make command line", result.stderr)
                self.assertEqual(calls, [])

    def test_stage_seed_rejects_bad_options_before_writes(self):
        for args, error in [
            (["USER_NAME="], "nonempty"),
            (["USER_NAME=developer", "ROLE_NAME=developer"], "set only one"),
            (["USER_NAME=team/developer"], "valid IAM user name"),
            (["USER_NAME=developer", "SEED_POLICY_ADMIN=yes"], "must be true or false"),
            (["USER_NAME=developer", "SEED_POLICY_ADMIN="], "must be true or false"),
        ]:
            with self.subTest(args=args), tempfile.TemporaryDirectory() as directory:
                result, calls = self.run_seed_script(directory, stage_args=args)
                self.assertNotEqual(result.returncode, 0)
                self.assertIn(error, result.stderr)
                self.assertEqual(calls, [])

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
