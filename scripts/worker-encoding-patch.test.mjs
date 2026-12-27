import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");

// The edits in reuse-detected-encoding.cmake were checked against this whisper.cpp revision only.
const WHISPER_COMMIT = "96ec4d9823e9d0211944172da35f9f29134af990";

test("every worker build uses the whisper.cpp revision that the encoding patch was checked on", () => {
  for (const script of ["bundle-workers.sh", "bundle-workers-linux.sh", "bundle-workers-windows.ps1"]) {
    const source = read(`scripts/${script}`);
    assert.ok(source.includes(WHISPER_COMMIT), `${script}: check the encoding patch again after a bump`);
    assert.ok(source.includes("worker-helper"), `${script} must copy the helper directory`);
  }
});

test("the helper build applies the encoding patch and stops when an edit does not match", () => {
  assert.match(read("scripts/worker-helper/CMakeLists.txt"), /^hewn_reuse_detected_encoding\(whisper\)/m);
  const patch = read("scripts/worker-helper/reuse-detected-encoding.cmake");
  assert.equal(patch.match(/^ {4}hewn_replace_once\(code$/gm)?.length, 3);
  assert.match(patch, /message\(FATAL_ERROR "whisper\.cpp changed/);
});
