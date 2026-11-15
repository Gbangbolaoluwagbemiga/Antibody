import { defineConfig } from "@playwright/test";
import base from "./playwright.config";

/** Records the demo walkthrough (e2e/demo/record.ts). Run through video/make.sh, not directly. */
export default defineConfig({
  ...base,
  testDir: "./e2e/demo",
  testMatch: /record\.ts/,
  timeout: 20 * 60_000,
  // Not the base config's device preset: its scale factor cannot be combined with the MetaMask
  // recording's real 1920×1080 window (viewport: null).
  use: {
    baseURL: base.use?.baseURL,
    viewport: { width: 1920, height: 1080 },
    colorScheme: "dark",
    trace: "off",
  },
});
