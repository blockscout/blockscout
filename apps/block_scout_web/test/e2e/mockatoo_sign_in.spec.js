const { test, expect } = require("@playwright/test");

const baseURL = process.env.BLOCKSCOUT_URL || "http://127.0.0.1:4002";

test("OAuth sign-in reaches Mockatoo", async ({ page }) => {
  await page.goto(`${baseURL}/auth/auth0`);
  await expect(page).toHaveURL(/app\.mockatoo\.globalunderdog\.com\/github\/login\/oauth\/authorize/);
});

test("OAuth sign-in completes with Mockatoo credentials", async ({ browser }) => {
  const email = process.env.MOCKATOO_TEST_EMAIL;
  const password = process.env.MOCKATOO_TEST_PASSWORD;

  test.skip(!email || !password, "MOCKATOO_TEST_EMAIL and MOCKATOO_TEST_PASSWORD are absent");

  const context = await browser.newContext();
  const page = await context.newPage();
  await page.goto(`${baseURL}/auth/auth0`);
  await page.getByLabel("Email", { exact: true }).fill(email);
  await page.getByLabel("Password", { exact: true }).fill(password);
  await page.getByRole("button", { name: "Log in with password" }).click();
  await page.getByRole("button", { name: "Authorize", exact: true }).click();
  await expect(page).not.toHaveURL(/app\.mockatoo\.globalunderdog\.com/);
  await context.close();
});
