# Skill fixtures

Two Agent Skills served by the Skills extension tests: `pdf-processing`, with
text and binary supporting files, and `acme/billing/refunds`, under a path
prefix. `test/interop/skills_ts_server.mjs` serves the same tree from the
TypeScript SDK, so both implementations must publish identical manifests.
