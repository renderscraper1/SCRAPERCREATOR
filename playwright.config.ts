import { defineConfig } from "@playwright/test";
export default defineConfig({
  testDir: "./tests",
  testMatch: "**/*.spec.ts",
  fullyParallel: false,
  forbidOnly: Boolean(process.env.CI),
  retries: process.env.CI ? 1 : 0,
  workers: process.env.CI ? 1 : undefined,
  timeout: 15000,
  globalTimeout: 120000,
  reporter: [["list"],["html",{outputFolder:"playwright-report",open:"never"}]],
  use: { headless:true, trace:"retain-on-failure" },
  projects: [{name:"chromium",use:{browserName:"chromium"}}]
});
