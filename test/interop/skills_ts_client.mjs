// MCP 2026-07-28 TypeScript SDK host for Arbor.MCP Skills interop tests. It
// walks a server's skills with the SDK's SkillsClient, which verifies every
// file against the server's entry, and prints what it saw as JSON.
import { createHash } from "node:crypto";
import { Client, StreamableHTTPClientTransport } from "@modelcontextprotocol/client";
import { SkillsClient } from "@modelcontextprotocol/client/ext/skills";

const endpoint = process.argv[2];

if (!endpoint) {
  process.stderr.write("Usage: node skills_ts_client.mjs <url>\n");
  process.exit(1);
}

const options = { timeout: 10_000 };
const sha256 = (bytes) => `sha256:${createHash("sha256").update(bytes).digest("hex")}`;
const results = { skills: [], directories: {}, errors: {} };
let client;

const walk = async (skills, uri) => {
  const { resources, cacheScope } = await skills.readDirectory(uri, options);
  results.directories[uri] = { children: resources, cacheScope };

  for (const child of resources) {
    if (child.mimeType === "inode/directory") await walk(skills, child.uri);
  }
};

try {
  client = new Client(
    { name: "ts-skills-interop-client", version: "2.0.0" },
    {
      versionNegotiation: {
        mode: { pin: "2026-07-28" },
        probe: { timeoutMs: 10_000, maxRetries: 0 },
      },
    }
  );

  await client.connect(new StreamableHTTPClientTransport(new URL(endpoint)));

  const skills = new SkillsClient(client);
  results.supported = skills.supported;
  results.directoryRead = skills.directoryRead;

  const listing = await skills.list({}, options);
  results.invalid = listing.invalid;
  results.listing = { ttlMs: listing.ttlMs, cacheScope: listing.cacheScope };

  for (const listed of listing.skills) {
    const { skill } = await skills.get(listed.uri, options);
    const files = [];

    for (const resource of skill.resources) {
      const file = await skills.read(skill, resource.uri, options);

      files.push({
        uri: file.uri,
        mimeType: file.mimeType,
        verified: file.verified,
        text: typeof file.text === "string",
        digest: sha256(file.bytes),
        size: file.bytes.length,
        frontmatter: file.frontmatter,
      });
    }

    results.skills.push({ listed, fetched: skill, files });
    await walk(skills, skill.uri.replace(/\/SKILL\.md$/, ""));
  }

  try {
    await skills.get("skill://missing/SKILL.md", options);
    results.errors.missingSkill = null;
  } catch (error) {
    results.errors.missingSkill = { code: error.code, message: error.message };
  }

  try {
    await skills.readDirectory(listing.skills[0].uri, options);
    results.errors.notADirectory = null;
  } catch (error) {
    results.errors.notADirectory = { code: error.code, message: error.message };
  }

  process.stdout.write(`${JSON.stringify(results)}\n`);
  await client.close();
  process.exit(0);
} catch (error) {
  process.stderr.write(`${JSON.stringify({ error: error.message, stack: error.stack })}\n`);
  try {
    await client?.close();
  } catch {
    // Already closed.
  }
  process.exit(1);
}
