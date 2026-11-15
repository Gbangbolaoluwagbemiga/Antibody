import { defineConfig } from "@playwright/test";
import base from "./playwright.config";

/** Records the demo walkthrough (e2e/demo/record.ts). Run through video/make.sh, not directly. */
export default defineConfig({
  ...base,
  testDir: "./e2e/demo",
  testMatch: /record\.ts/,
  timeout: 20 * 60_000,
  use: {
    ...base.use,
    viewport: { width: 1920, height: 1080 },
    deviceScaleFactor: 1,
    colorScheme: "dark",
    trace: "off",
  },
});
