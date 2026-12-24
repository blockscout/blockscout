import assert from "node:assert/strict";
import { execFileSync } from "node:child_process";
import { copyFileSync, mkdirSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import { fileURLToPath } from "node:url";
import yaml from "js-yaml";

function setup(t) {
  // Run the CLI in an isolated package directory without touching generated specs.
  const root = mkdtempSync(fileURLToPath(new URL(".fixture-", import.meta.url)));
  t.after(() => rmSync(root, { recursive: true, force: true }));
  const script = join(root, "scripts", "merge-specs.mjs");
  mkdirSync(join(root, "scripts"));
  copyFileSync(new URL("./merge-specs.mjs", import.meta.url), script);
  const dir = join(root, "openapi");
  mkdirSync(join(dir, "chains"), { recursive: true });

  function writeSpec(name, schema) {
    writeFileSync(join(dir, name), yaml.dump({ components: { schemas: { Status: schema } } }));
  }

  function merge() {
    execFileSync(process.execPath, [script], { stdio: "pipe" });
    return yaml.load(readFileSync(join(dir, "merged.yaml"), "utf8")).components.schemas.Status;
  }

  return { writeSpec, merge };
}

test("merged enums retain their type across specs and detect later type conflicts", (t) => {
  const { writeSpec, merge } = setup(t);
  writeSpec("public.yaml", { type: "string", enum: ["ok"] });
  writeSpec("private.yaml", { type: "string", enum: ["ok", "pending"] });
  const combined = { type: "string", enum: ["ok", "pending"] };
  assert.deepEqual(merge(), combined);

  const numeric = { type: "integer", enum: [1] };
  writeSpec("chains/example.yaml", numeric);
  assert.deepEqual(merge(), { anyOf: [combined, numeric] });
});

test("untyped enum values must fit the declared type before merging", (t) => {
  const { writeSpec, merge } = setup(t);
  const typed = { type: "string", enum: ["ok"] };
  const untyped = { enum: [1] };
  writeSpec("public.yaml", typed);
  writeSpec("private.yaml", untyped);
  assert.deepEqual(merge(), { anyOf: [typed, untyped] });

  writeSpec("public.yaml", untyped);
  writeSpec("private.yaml", typed);
  assert.deepEqual(merge(), { anyOf: [untyped, typed] });

  writeSpec("public.yaml", { enum: ["pending"] });
  assert.deepEqual(merge(), { type: "string", enum: ["pending", "ok"] });
});
