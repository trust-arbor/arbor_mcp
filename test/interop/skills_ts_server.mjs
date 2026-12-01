// MCP 2026-07-28 TypeScript SDK server that serves a directory of skills
// with the SDK's Skills extension, for Arbor.MCP client interop tests.
import { McpServer } from "@modelcontextprotocol/server";
import { serveStdio } from "@modelcontextprotocol/server/stdio";
import { loadSkills } from "@modelcontextprotocol/server/ext/skills/node";

const root = process.argv[2];

if (!root) {
  process.stderr.write("Usage: node skills_ts_server.mjs <skills directory>\n");
  process.exit(1);
}

const catalog = await loadSkills(root, { strict: true });

const handle = serveStdio(
  () => {
    const server = new McpServer(
      { name: "ts-skills-interop-server", version: "2.0.0" },
      { capabilities: { resources: {} } }
    );
    catalog.attach(server);
    return server;
  },
  {
    legacy: "reject",
    onerror: (error) => process.stderr.write(`[skills-ts-server] ${error.message}\n`),
  }
);

let shuttingDown = false;
const shutdown = async () => {
  if (shuttingDown) return;
  shuttingDown = true;

  try {
    await handle.close();
  } finally {
    process.exit(0);
  }
};

process.once("SIGTERM", shutdown);
process.once("SIGINT", shutdown);
