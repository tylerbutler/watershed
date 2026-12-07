import assert from "node:assert/strict";
import { Session } from "node:inspector";
import {
  hot_path_core,
  hot_path_control_read,
  hot_path_map_delivery,
} from "../build/dev/javascript/watershed/watershed/shared_tree_runtime_test.mjs";
import {
  recursive_hot_path_fixture,
  recursive_hot_path_access,
  recursive_hot_path_declarations,
  recursive_hot_path_close,
} from "../build/dev/javascript/watershed/watershed/shared_tree_typed_context_test.mjs";
import {
  compile,
  root,
  string,
} from "../build/dev/javascript/watershed/watershed/tree/schema_builder.mjs";

const session = new Session();
session.connect();
const post = (method, params = {}) =>
  new Promise((resolve, reject) => {
    session.post(method, params, (error, result) => {
      if (error) reject(error);
      else resolve(result);
    });
  });

const observations = [];
const typedObservations = [];
const compileMetrics = [
  ["/watershed/tree/schema_builder.mjs", "compile"],
  ["/watershed/tree/schema.mjs", "stored_from_json"],
  ["/watershed/tree/schema.mjs", "view_from_json"],
];
const callCount = (coverage, suffix, name) => {
  const script = coverage.find((entry) => entry.url.endsWith(suffix));
  assert.ok(script, `Expected coverage for ${suffix}`);
  const fn = script.functions.find((entry) => entry.functionName === name);
  assert.ok(fn, `Expected a counted control for ${suffix}:${name}`);
  return fn.ranges[0].count;
};
const compileControl = () => {
  const result = compile(root(string()));
  assert.equal(result.isOk(), true, "The control schema must compile");
};
try {
  await post("Profiler.enable");
  await post("Profiler.startPreciseCoverage", {
    callCount: true,
    detailed: true,
  });
  for (const trees of [1, 8]) {
    for (const entries of [1, 256]) {
      for (const operations of [1, 16]) {
        let core = hot_path_core(trees, entries);
        await post("Profiler.takePreciseCoverage");
        for (let index = 0; index < operations; index++) {
          core = hot_path_map_delivery(core);
        }
        hot_path_control_read(core);
        const { result } = await post("Profiler.takePreciseCoverage");
        const kernel = result.find((script) =>
          script.url.endsWith("/watershed/tree_kernel.mjs"),
        );
        assert.ok(kernel, "Expected coverage for the real tree kernel");
        const read = kernel.functions.find((fn) => fn.functionName === "read");
        assert.ok(read, "Expected the real root read function");
        assert.ok(read.ranges[0].count >= 1, "The control read must be counted");
        const materializations = read.ranges[0].count - 1;
        observations.push({ trees, entries, operations, materializations });
      }
    }
  }
  console.log(JSON.stringify(observations));
  for (const observation of observations) {
    assert.equal(
      observation.materializations,
      0,
      `Non-tree delivery must not materialize trees: ${JSON.stringify(observation)}`,
    );
  }
  for (const accesses of [1, 16, 128]) {
    const fixture = recursive_hot_path_fixture();
    try {
      assert.equal(recursive_hot_path_declarations(fixture), 1);
      await post("Profiler.takePreciseCoverage");
      compileControl();
      const { result: control } = await post("Profiler.takePreciseCoverage");
      const expectedControl = compileMetrics.map(([suffix, name]) => {
        const count = callCount(control, suffix, name);
        assert.ok(count > 0, `The ${name} control must execute`);
        return count;
      });
      for (let index = 0; index < accesses; index++) {
        recursive_hot_path_access(fixture);
      }
      compileControl();
      const { result: measured } = await post("Profiler.takePreciseCoverage");
      const fieldCalls = callCount(
        measured,
        "/watershed/tree/schema_builder.mjs",
        "compile_field",
      );
      assert.ok(fieldCalls > 0, "Typed access must exercise codec selection");
      const work = Object.fromEntries(
        compileMetrics.map(([suffix, name], index) => [
          name,
          callCount(measured, suffix, name) - expectedControl[index],
        ]),
      );
      typedObservations.push({ accesses, fieldCalls, ...work });
      assert.equal(recursive_hot_path_declarations(fixture), 1);
      for (const [name, count] of Object.entries(work)) {
        assert.equal(
          count,
          0,
          `Repeated typed access must not run ${name}: ${JSON.stringify({ accesses, work })}`,
        );
      }
    } finally {
      recursive_hot_path_close(fixture);
    }
  }
  console.log(JSON.stringify({ typedAccess: typedObservations }));
} finally {
  await post("Profiler.stopPreciseCoverage");
  session.disconnect();
}
