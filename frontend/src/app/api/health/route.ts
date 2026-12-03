// Liveness for the Docker HEALTHCHECK and the deploy workflow; the only unauthenticated route (CLAUDE.md). `version` is the
// deployed commit (GIT_COMMIT on Cloudflare and the Oracle VM, RENDER_GIT_COMMIT on Render), so the deploy workflow can wait
// for the new build before running the smoke tests.
export function GET() {
  return Response.json(
    { status: "ok", version: process.env.GIT_COMMIT ?? process.env.RENDER_GIT_COMMIT ?? null },
    { headers: { "Cache-Control": "no-store" } },
  );
}
