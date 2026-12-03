import { defineCloudflareConfig } from "@opennextjs/cloudflare";

// Every page is rendered per request (ADR 0005: CSP nonce), so there is no ISR cache to configure.
export default defineCloudflareConfig();
