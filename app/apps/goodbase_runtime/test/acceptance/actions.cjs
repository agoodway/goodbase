const assert = require("node:assert/strict")
const zones = ["America/Chicago", "Asia/Tokyo"]

async function select(page, zone) {
  const box = page.locator("#account-time-zone-combobox")
  await box.getByRole("combobox").fill(zone)
  await box.locator(`[role=option][data-value="${zone}"]`).click()
  await page.locator(`#account-time-zone-combobox[data-selected='["${zone}"]']`).waitFor()
}

async function save(page, zone) {
  await page.locator("#save-account-settings").click()
  await page.getByText("Account settings saved.", {exact: true}).waitFor()
  const selected = await page.locator("#account-time-zone-combobox").getAttribute("data-selected")
  assert.deepEqual(JSON.parse(selected), [zone])
}

const actions = new Map([
  ["zone.chicago.v1", {
    mfa: "GoodBase.Accounts.update_account_settings/2",
    prepare: page => select(page, zones[0]),
    execute: page => save(page, zones[0]),
  }],
  ["inbox.mark_all.v1", {
    mfa: "GoodBase.Notifications.mark_read/2",
    async prepare(page, {unread}) {
      await page.locator("#notifications > li").nth(unread - 1).waitFor()
      assert.equal(await page.locator("#notifications > li").count(), unread)
    },
    async execute(page) {
      await page.locator("#notifications-mark-all").click()
      await page.locator("#notifications-empty").waitFor()
      assert.equal(await page.locator("#notifications > li").count(), 0)
    },
  }],
])

module.exports = {actions, select, save, zones}
