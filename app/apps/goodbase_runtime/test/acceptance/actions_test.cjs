const assert = require("node:assert/strict")
const test = require("node:test")
const {actions} = require("./actions.cjs")

test("every workload selects a registered action", () => {
  for (const plan of require("./workloads.json")) {
    const action = actions.get(plan.action)
    assert.equal(typeof action?.prepare, "function")
    assert.equal(typeof action?.execute, "function")
  }
})

test("the save action rejects a flash with the wrong selected zone", async () => {
  const page = {
    locator: () => ({click: async () => {}, getAttribute: async () => '["Etc/UTC"]'}),
    getByText: () => ({waitFor: async () => {}}),
  }
  await assert.rejects(actions.get("zone.chicago.v1").execute(page), assert.AssertionError)
})
