"""Exercise the actual guest publication steps without contacting a registry."""

import hashlib
import json
import os
from pathlib import Path
import subprocess
import tempfile
import textwrap
import unittest


WORKFLOW = (Path(__file__).resolve().parents[1] / "workflows" / "guest-assets.yml").read_text()
RECORD = textwrap.dedent(WORKFLOW.split("          # Bind the successful comparison", 1)[1]
                         .split("\n", 1)[1].split("      - name: Record verified", 1)[0])
VERIFY = textwrap.dedent(WORKFLOW.split("          # Both completion events", 1)[1]
                         .split("\n", 1)[1].split("  publish:", 1)[0])


class GuestReceiptTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        assets = []
        for i, name in enumerate(("SHA256SUMS", "guest-runtime.json", "init.rootfs.tar.gz",
                                  "initfs.ext4", "vminit.oci.tar")):
            body = name.encode()
            (self.root / name).write_bytes(body)
            assets.append(dict(id=i, name=name, digest="sha256:" + hashlib.sha256(body).hexdigest(),
                               state="uploaded"))
        self.release = dict(draft=False, prerelease=True, assets=assets, id=123)
        repo = dict(full_name="stephenlclarke/containerization")
        self.run = dict(repository=repo, head_repository=repo, status="completed", conclusion="success",
                        event="workflow_run", path=".github/workflows/guest-assets.yml")
        self.receipt = self.execute(RECORD).removeprefix("receipt=")

    def execute(self, script, **extras):
        output = self.root / "output"
        output.write_text("")
        env = dict(PATH=os.environ["PATH"], GITHUB_REPOSITORY="stephenlclarke/containerization",
                   SHA="a"*40, BUILD="17", build="17", GITHUB_OUTPUT=str(output),
                   GITHUB_STEP_SUMMARY=str(self.root / "summary"), release=json.dumps(self.release),
                   receipt=getattr(self, "receipt", ""), run=json.dumps(self.run))
        stub = """
set -euo pipefail
gh() {
  case "$2" in
    */releases/tags/*) echo "$release" ;;
    */git/ref/tags/*) echo "${target:-$SHA}" ;;
    */artifacts?name=*) if [[ "$2" == */artifacts?name="$receipt" ]]; then echo 42; fi ;;
    */runs/42) echo "$run" ;;
    *) exit 9 ;;
  esac
}
"""
        subprocess.run(["bash", "-c", stub + script], cwd=self.root,
                       env=dict(env, **extras), check=True)
        return output.read_text().strip()

    def test_skip_only_a_successful_matching_publication(self):
        self.release["assets"].reverse()
        self.assertEqual(self.execute(VERIFY), "")
        for change in (dict(receipt=""), dict(build="18"), dict(target="b"*40)):
            self.assertTrue(self.execute(VERIFY, **change))
        for change in (dict(conclusion="failure"), dict(event="pull_request"), dict(path="other")):
            self.assertTrue(self.execute(VERIFY, run=json.dumps(dict(self.run, **change))))
        self.release["assets"][0]["id"] += 1
        self.assertTrue(self.execute(VERIFY))

    def test_wrong_content_cannot_create_or_reuse_a_receipt(self):
        self.release["assets"][1]["digest"] = "sha256:" + "0"*64
        self.assertTrue(self.execute(VERIFY))
        with self.assertRaises(subprocess.CalledProcessError):
            self.execute(RECORD)


if __name__ == "__main__":
    unittest.main()
