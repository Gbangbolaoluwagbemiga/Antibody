import { defineConfig, type Plugin } from "vite";
import react from "@vitejs/plugin-react";

/**
 * Serves the attack endpoint (api/attack.ts, a Vercel function in production) from the dev server,
 * so the live sandwich can be fired locally: for the demo recording, or to try it before deploying.
 * Off unless ATTACK_API=1, and it needs DEMO_ATTACKER_KEY, DEMO_VICTIM_KEY, HOOK_ADDRESS, TOKEN0 and
 * TOKEN1 in the environment, exactly as the deployed function does.
 */
function attackApi(): Plugin {
  return {
    name: "antibody-attack-api",
    configureServer(server) {
      server.middlewares.use("/api/attack", async (req, res) => {
        const mod = await server.ssrLoadModule("/api/attack.ts");
        const r = res as typeof res & { status: (c: number) => typeof r; send: (b: string) => void; json: (o: unknown) => void };
        r.status = (code: number) => {
          res.statusCode = code;
          return r;
        };
        r.send = (body: string) => res.end(body);
        r.json = (o: unknown) => {
          res.setHeader("content-type", "application/json");
          res.end(JSON.stringify(o));
        };
        await mod.default(Object.assign(req, { url: `/api/attack${req.url === "/" ? "" : req.url ?? ""}` }), r);
      });
    },
  };
}

export default defineConfig({
  plugins: [react(), ...(process.env.ATTACK_API === "1" ? [attackApi()] : [])],
  server: { port: 5173 },
});
