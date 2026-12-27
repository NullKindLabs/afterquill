import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import test from "node:test";

const read = (path) => readFileSync(new URL(`../${path}`, import.meta.url), "utf8");

// The edits in reduce-inference-memory.cmake were checked against this whisper.cpp revision only.
const WHISPER_COMMIT = "96ec4d9823e9d0211944172da35f9f29134af990";

test("every worker build uses the whisper.cpp revision that the memory patch was checked on", () => {
  for (const script of ["bundle-workers.sh", "bundle-workers-linux.sh", "bundle-workers-windows.ps1"]) {
    const source = read(`scripts/${script}`);
    assert.ok(source.includes(WHISPER_COMMIT), `${script}: check the memory patch again after a bump`);
    assert.ok(source.includes("worker-helper"), `${script} must copy the helper directory`);
  }
});

test("the helper build applies the memory patch after the encoding patch and fails closed", () => {
  const cmake = read("scripts/worker-helper/CMakeLists.txt");
  const enc = cmake.indexOf("hewn_reuse_detected_encoding(whisper)");
  const mem = cmake.indexOf("hewn_reduce_inference_memory(whisper)");
  assert.ok(enc !== -1 && mem !== -1 && enc < mem);

  const patch = read("scripts/worker-helper/reduce-inference-memory.cmake");
  assert.equal(patch.match(/^ {4}hewn_mem_replace_once\(code$/gm)?.length, 10);
  assert.match(patch, /message\(FATAL_ERROR "whisper\.cpp changed/);
  assert.match(patch, /#ifdef GGML_USE_METAL/);
});
