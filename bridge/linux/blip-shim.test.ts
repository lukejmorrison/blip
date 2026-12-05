import { describe, expect, test } from "bun:test";
import { join } from "node:path";

describe("blip-shim probe", () => {
  test(
    "a hanging or dead control master reports offline within 10s, does not stack ssh, drops the mux, and recovers",
    async () => {
      const script = join(import.meta.dir, "blip-shim.test.sh");
      const proc = Bun.spawn(["bash", script], {
        cwd: import.meta.dir,
        stdout: "pipe",
        stderr: "pipe",
      });
      const [stdout, stderr, code] = await Promise.all([
        new Response(proc.stdout).text(),
        new Response(proc.stderr).text(),
        proc.exited,
      ]);
      if (code !== 0) {
        throw new Error(`blip-shim.test.sh exited ${code}\n${stdout}\n${stderr}`);
      }
      expect(stdout).toContain("All required checks passed.");
    },
    60000,
  );
});
