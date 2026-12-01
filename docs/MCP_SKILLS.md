# Skills over MCP

ArborMCP implements the MCP Skills extension, `io.modelcontextprotocol/skills`,
for servers and clients. A server publishes skills alongside its tools and
resources; a client lists them, fetches their files and verifies what it reads.

A skill is a directory with a `SKILL.md` and any supporting files, in the
[Agent Skills](https://agentskills.io/specification) format. The extension
adds three methods to MCP `2026-07-28`:

| Method | Purpose |
|---|---|
| `skills/list` | One page of the skills a server lists, each a complete manifest |
| `skills/get` | The manifest of one skill, by the URI of its `SKILL.md` |
| `resources/directory/read` | The direct children of a directory (optional, `directoryRead`) |

Files are read with ordinary `resources/read`. There is no archive form and no
change notification.

ArborMCP tracks the extension's
[beta specification](https://github.com/modelcontextprotocol/ext-skills/blob/c040fe23ec084fbb540390f994a50c8c75e72f7b/specification/beta/skills.mdx).
The API here may change with it before the extension is final.

## Setup

Reading `SKILL.md` frontmatter needs a YAML parser, which is an optional
dependency. Add it to load skills on a server or verify them on a client:

```elixir
{:yamerl, "~> 0.10"}
```

A project that already depends on `:yaml_elixir` has it. Without it, `Arbor.MCP.Skills.load/2` and verification of a `SKILL.md` return
`{:error, :yaml_unavailable}`.

## Serving skills

Load a skill directory and add it to a running server:

```elixir
{:ok, skill} = Arbor.MCP.Skills.load("priv/skills/code-review")
:ok = Arbor.MCP.Server.add_skill(server, skill)
```

From then on the server:

- declares the extension with `directoryRead`, and the `resources` capability
  (a handler that also serves skills of its own changes this; see below);
- lists the skill in `skills/list` and answers `skills/get` for it;
- serves each file through `resources/read`, valid UTF-8 as text and anything
  else as a blob;
- lists the skill's directories through `resources/directory/read`;
- answers `-32602` for a skill, file or directory it does not serve.

`Arbor.MCP.Skills.load_all/2` loads every skill under a directory, including
skills nested in other skills:

```elixir
{:ok, skills} = Arbor.MCP.Skills.load_all("priv/skills", prefix: "acme")
:ok = Arbor.MCP.Server.add_skills(server, skills)
```

`add_skills/3` adds all of them or none.

### URIs

A skill's URI is `skill://<prefix>/<name>/SKILL.md`. The last path segment
before `SKILL.md` is always the `name` in the frontmatter, which must also be
the directory's name. `:prefix` adds segments before it, and `load_all/2` uses
each skill's path below the directory it was given (and, when that directory
is itself a skill, its name too, so nested skills sit below it). To serve under another
scheme, pass `:root_uri`, such as
`root_uri: "github://acme/repo/skills/code-review"`.

### What is checked when a skill is loaded

- `SKILL.md` exists and starts with YAML frontmatter.
- `name` is 1 to 64 lowercase letters, digits and single hyphens, and matches
  the directory.
- `description` is 1 to 1,024 characters.
- The skill has at most 512 files and 16 MiB in total, the limits every host
  must support. Pass `enforce_limits: false` to serve a larger one, which
  hosts may refuse.
- Neither the directory nor anything in it is a symbolic link, and no path
  leaves the directory. The check is made when the directory is read, so load
  only from a directory that untrusted users cannot change while it loads.
- The frontmatter is at most 64 KiB, has only string keys, repeats no key and
  uses no YAML anchors or aliases.

Every other frontmatter field passes through unchanged. `.git` directories and
`.DS_Store` files are left out; `:exclude` replaces that list.

### Content and changes

`load/2` reads every file into memory once. The manifest's digests are computed
from those bytes and the server serves those bytes, whatever happens on disk
later, and `add_skill/3` refuses a skill whose manifest does not describe its
files. To publish a change, load the directory again and call `add_skill/3`
again; `remove_skill/2` withdraws a skill.

A file URI has one content on a server. Skills may share files, as a nested
skill shares its files with the skill around it, so a change to a shared file
must replace every skill that publishes it in one `add_skills/3` call.
Replacing only one returns `{:error, {:uri_conflict, uri}}`.

A skill's file and a resource added with `add_resource/3` cannot share a URI
either: whichever is added second is refused with the same error. A resource
template may match a skill file's URI; the file is still served from the
skill.

Only files are served. An empty directory on disk is not part of a skill and
is not listed.

Clients learn of a change when they next call `skills/list` or `skills/get`.
A client holding the old manifest fails verification on a changed file, which
is how the extension intends a change to surface.

Pass `listed: false` to `add_skill/3` for a skill that is served by URI but
left out of `skills/list`.

### Skills a handler generates

A handler can serve skills itself with three optional callbacks:
`c:Arbor.MCP.Server.Handler.handle_list_skills/2`,
`c:Arbor.MCP.Server.Handler.handle_get_skill/2` and
`c:Arbor.MCP.Server.Handler.handle_read_resource_directory/3`. Exporting
`handle_get_skill/2` declares the extension; `handle_list_skills/2` alone
does not. The handler serves the files from `handle_read_resource/2`.

`directoryRead` promises a listing of every skill directory the server
serves. A handler that answers `handle_get_skill/2` therefore declares it
only by also exporting the directory callback, even when skills added with
`add_skill/3` are present. Entries a handler returns are
`Arbor.MCP.Skills.Skill` structs or maps with string keys.

This is the way to serve a skill whose content is generated per request. Its
entry carries `"resources" => "dynamic"` in place of a manifest:

```elixir
def handle_get_skill("skill://reports/daily/SKILL.md" = uri, state) do
  entry = %{
    "uri" => uri,
    "frontmatter" => %{"name" => "daily", "description" => "Today's report."},
    "resources" => "dynamic"
  }

  {:ok, entry, state}
end

def handle_get_skill(uri, state) do
  {:error, Arbor.MCP.Error.protocol_error(-32602, "No skill is served at #{uri}"), state}
end
```

A dynamic skill has no digests, so a host cannot verify it or bind an approval
to its content, and some hosts decline to load one. Skills added with
`add_skill/3` are answered before the callbacks, replace a handler entry with
the same URI, and are listed on pages of their own after the handler's last
page.

### Other details

- **Protocol revisions.** The three methods exist only in MCP `2026-07-28`. A
  client on an earlier revision gets `-32601` for them and can still read a
  skill's files as resources.
- **Cache hints.** The three results carry `ttlMs` and `cacheScope`, by default
  `0` and `"private"`. Set them per method with the server's `:cache_hints`.
- **Authorization scopes.** `skills/list` and `resources/directory/read` need
  `mcp:resources:list`, and `skills/get` needs `mcp:resources:get`: skill files
  are resources, so a token that can read resources can already read them.
  Note that `skills/list` returns each skill's frontmatter and file manifest
  to a token that holds only `mcp:resources:list`. A deployment that wants to
  grant skills separately can require its own scopes for these methods with
  a custom scope mapper.
- **Resource lists.** Skill files are not added to `resources/list` unless
  asked. `add_skill(server, skill, list_resource: true)` lists the skill's
  `SKILL.md` there, with the frontmatter's `name` and `description` as the
  specification recommends, so a client without the extension can find it.
  Clients are notified when that changes the resource list, including when a
  later call without the option removes the entry.

## Using skills from a client

```elixir
{:ok, %{skills: skills, next_cursor: cursor}} = Arbor.MCP.Client.list_skills(client)

{:ok, %{skill: skill}} = Arbor.MCP.Client.get_skill(client, "skill://code-review/SKILL.md")
{:ok, skill_md} = Arbor.MCP.Client.read_skill_file(client, skill, skill.uri)

{:ok, uri} = Arbor.MCP.Skills.resolve(skill, "references/checklist.md")
{:ok, checklist} = Arbor.MCP.Client.read_skill_file(client, skill, uri)
```

Each skill is an `Arbor.MCP.Skills.Skill` with its `:uri`, `:frontmatter` and
`:resources`, the complete manifest. The four client functions send nothing
to a server that did not declare the extension, and return
`{:error, :skills_not_supported}`. JSON-RPC and transport errors come back as
`Arbor.MCP.Error` structs. A server that answers one of these requests by
asking for input (elicitation, sampling or roots) is refused, not answered,
and the client's handlers are not run.

- `Arbor.MCP.Client.list_skills/2` returns one page. Entries the specification
  forbids loading, such as one with no `resources`, come back under `:invalid`
  with the reason. A listing may be empty or partial, so a skill missing from
  it may still exist: `get_skill/3` answers for any skill the server serves.
- `Arbor.MCP.Client.read_skill_file/4` fetches one file and returns it only if
  it verifies: the file is in the manifest, its size and SHA-256 digest match,
  and for the `SKILL.md` the frontmatter equals the entry's. A file the
  manifest does not list is refused without a request. For a dynamic skill,
  which has no manifest, only the URI's place inside the skill's directory
  and the `SKILL.md` frontmatter are checked. The read uses the client's
  response cache as any resource read does. A copy from the cache that fails
  verification may only be stale, so it is fetched once more from the server,
  within the caller's timeout, before the failure is returned.
- `Arbor.MCP.Client.get_skill/3` also returns the server's `:ttl_ms` and
  `:cache_scope` hints for the entry.
- `Arbor.MCP.Client.read_resource_directory/3` lists a directory on a server
  that declared `directoryRead`. It is a live view and never extends a
  manifest.

When verification fails, the content is not returned. Call `get_skill/3` for a
fresh manifest and treat the skill as changed.

A matching digest shows only that the content is what the entry described.
Digests are unsigned and come from the same server, so they are not a reason
to trust a skill.

## What the host must do

ArborMCP implements the protocol and content verification. The specification
puts further duties on the host, the application that loads a skill into a
model's context. ArborMCP does not do these, and a host built on it must:

- **Get approval, and bind it to the manifest.** Persist an approval against
  every URI and digest in `skill.resources`. When a later entry differs, the
  approval is void. A dynamic skill cannot be bound this way.
- **Keep the origin.** Identify a skill by the server it came from and its
  URI together, in registries, approvals, caches and paths. Name servers by a
  label the host assigns, not the server's `serverInfo.name`. Tag skill content
  with its server when it enters the model's context.
- **Keep skills apart.** Skills from different servers, or a server and the
  local filesystem, may share a name. One must never silently replace another.
- **Bind reads to the origin.** A skill from one server must not cause a read
  from another without the user approving that call.
- **Treat content as untrusted.** Skill text is a prompt-injection surface.
  Ignore `allowed-tools` and other fields that widen permissions unless the
  user approved them for that skill, and gate any code execution the skill
  asks for behind per-skill approval.
- **Fetch lazily.** Read a `SKILL.md` when the skill is loaded and a
  supporting file when it is needed, not when listing or approving.
- **Restrict reads while a skill is loaded.** Read only files in the manifest
  the skill was loaded from, as `read_skill_file/4` enforces.
- **Protect any disk cache.** Keep it where only the host can write, or
  recompute each file's digest on every use. Keep it out of filesystem-skill
  discovery paths.
- **Treat nested skills separately.** Approving a skill does not approve a
  skill nested inside it.

Reading a `SKILL.md` with `Arbor.MCP.Client.read_resource/3` is an ordinary
resource read. It does not load or approve the skill.

## Compatibility

ArborMCP and the official TypeScript SDK's Skills implementation
(`@modelcontextprotocol/server` and `@modelcontextprotocol/client` 2.4.0) are
tested against each other in both directions, serving the same skill
directory. Both publish identical manifests, the SDK's `SkillsClient` verifies
every file an ArborMCP server serves, and the ArborMCP client verifies every
file the SDK serves. The results and errors an ArborMCP server sends are also
validated against the JSON schema the extension publishes.

The official conformance harness (`@modelcontextprotocol/conformance`
`0.2.0-alpha.12`) has three Skills scenarios, all for servers:
`sep-2640-skills-enumeration`, `sep-2640-skills-manifest` and
`sep-2640-skills-directory`. An ArborMCP server passes all three with no
warnings or skips, and CI runs them with the other extension scenarios
(`./scripts/conformance.sh extensions`). That harness version has no Skills
scenarios for clients.

Other hosts and servers are not tested, and the specification is beta.
