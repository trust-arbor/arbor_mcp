defmodule Arbor.MCP.SkillsTest do
  use ExUnit.Case, async: true

  alias Arbor.MCP.Skills
  alias Arbor.MCP.Skills.{Extension, Frontmatter, Skill}

  @moduletag :tmp_dir

  @skill_md """
  ---
  name: code-review
  description: Review code using the team's checklist.
  license: Apache-2.0
  metadata:
    owner: platform
  ---

  # Code review

  Read `references/checklist.md` first.
  """

  @checklist "- tests\n- docs\n"

  defp write_skill(root, name, files) do
    dir = Path.join(root, name)

    for {path, content} <- files do
      target = Path.join(dir, path)
      File.mkdir_p!(Path.dirname(target))
      File.write!(target, content)
    end

    dir
  end

  defp code_review(tmp_dir),
    do:
      write_skill(tmp_dir, "code-review", %{
        "SKILL.md" => @skill_md,
        "references/checklist.md" => @checklist
      })

  describe "Frontmatter.parse/1" do
    test "returns every field the author wrote, string-keyed" do
      assert {:ok, frontmatter} = Frontmatter.parse(@skill_md)

      assert frontmatter == %{
               "name" => "code-review",
               "description" => "Review code using the team's checklist.",
               "license" => "Apache-2.0",
               "metadata" => %{"owner" => "platform"}
             }
    end

    test "accepts CRLF line endings and a byte-order mark" do
      crlf = "\uFEFF---\r\nname: a\r\ndescription: b\r\n---\r\nbody\r\n"
      assert {:ok, %{"name" => "a", "description" => "b"}} = Frontmatter.parse(crlf)
    end

    test "a document that ends at the closing delimiter still parses" do
      assert {:ok, %{"name" => "a"}} = Frontmatter.parse("---\nname: a\ndescription: b\n---")
    end

    test "refuses a file without frontmatter" do
      assert {:error, :missing_frontmatter} = Frontmatter.parse("# Title\n")
      assert {:error, :missing_frontmatter} = Frontmatter.parse("")
      assert {:error, :unterminated_frontmatter} = Frontmatter.parse("---\nname: a\n")
    end

    test "refuses frontmatter that is not a mapping" do
      assert {:error, :frontmatter_not_a_mapping} = Frontmatter.parse("---\n- a\n- b\n---\n")
    end

    test "requires name and description" do
      assert {:error, {:missing_field, "name"}} =
               Frontmatter.parse("---\ndescription: b\n---\n")

      assert {:error, {:missing_field, "description"}} = Frontmatter.parse("---\nname: a\n---\n")
    end

    test "enforces the Agent Skills naming rules" do
      for name <- ["Code", "a--b", "-a", "a-", "a_b", "a b", String.duplicate("a", 65)] do
        assert {:error, {:invalid_name, ^name}} =
                 Frontmatter.parse("---\nname: \"#{name}\"\ndescription: b\n---\n"),
               name
      end

      assert Frontmatter.valid_name?(String.duplicate("a", 64))
      assert Frontmatter.valid_name?("pdf-processing-2")
      refute Frontmatter.valid_name?(42)
    end

    test "bounds the description" do
      long = String.duplicate("d", 1025)

      assert {:error, {:invalid_description, ^long}} =
               Frontmatter.parse("---\nname: a\ndescription: #{long}\n---\n")

      assert {:error, {:invalid_description, _blank}} =
               Frontmatter.parse("---\nname: a\ndescription: \"  \"\n---\n")

      assert {:error, {:invalid_description, 7}} =
               Frontmatter.parse("---\nname: a\ndescription: 7\n---\n")
    end

    test "reports invalid YAML" do
      assert {:error, {:invalid_yaml, message}} =
               Frontmatter.parse("---\nname: [unclosed\ndescription: b\n---\n")

      assert is_binary(message)
    end
  end

  describe "Frontmatter.parse/1 on untrusted input" do
    defp frontmatter(yaml), do: Frontmatter.parse("---\nname: a\ndescription: b\n#{yaml}\n---\n")

    test "refuses anchors and aliases, which let a small document describe a huge one" do
      bomb = """
      a: &a ["x","x","x","x","x","x","x","x","x"]
      b: &b [*a,*a,*a,*a,*a,*a,*a,*a,*a]
      c: &c [*b,*b,*b,*b,*b,*b,*b,*b,*b]
      d: &d [*c,*c,*c,*c,*c,*c,*c,*c,*c]
      e: [*d,*d,*d,*d,*d,*d,*d,*d,*d]
      """

      assert {:error, :yaml_alias_not_allowed} = frontmatter(bomb)
      assert {:error, :yaml_alias_not_allowed} = frontmatter("m: &x 1")
      # The same characters inside a string are not anchors.
      assert {:ok, %{"m" => "&x *x"}} = frontmatter(~s(m: "&x *x"))
    end

    test "refuses a repeated key, at any depth" do
      assert {:error, {:duplicate_key, ["description"]}} =
               Frontmatter.parse("---\nname: a\ndescription: b\ndescription: c\n---\n")

      assert {:error, {:duplicate_key, ["metadata", "k"]}} =
               frontmatter("metadata:\n  k: 1\n  k: 2")
    end

    test "refuses keys that are not strings" do
      assert {:error, {:unsupported_key, []}} = frontmatter("1: x")
      assert {:error, {:unsupported_key, ["metadata"]}} = frontmatter("metadata:\n  ? [a]\n  : b")
    end

    test "refuses values JSON cannot carry" do
      assert {:error, {:unsupported_value, ["n"]}} = frontmatter("n: .nan")
      assert {:error, {:unsupported_value, ["n"]}} = frontmatter("n: .inf")
    end

    test "reads scalars with the YAML 1.2 core schema" do
      assert {:ok, parsed} =
               frontmatter(
                 ~s(yes: yes\nflag: true\nversion: "1.2"\nratio: 1.5\ncount: 7\nnone: ~)
               )

      assert %{
               "yes" => "yes",
               "flag" => true,
               "version" => "1.2",
               "ratio" => 1.5,
               "count" => 7,
               "none" => nil
             } = parsed
    end

    test "bounds the frontmatter" do
      big = "pad: " <> String.duplicate("x", 70_000)
      assert {:error, :frontmatter_too_large} = frontmatter(big)
    end

    test "refuses invalid UTF-8 anywhere in the file" do
      assert {:error, :invalid_utf8} =
               Frontmatter.parse("---\nname: a\ndescription: b\n---\n" <> <<0xFF>>)

      assert {:error, :invalid_utf8} = Frontmatter.parse(<<0xFF, 0xFE>>)
    end

    test "accepts only the YAML 1.2 core types" do
      assert {:error, {:unsupported_value, ["raw"]}} = frontmatter("raw: !!binary SGVsbG8=")
      assert {:error, {:invalid_yaml, _message}} = frontmatter("date: !!timestamp 2026-01-01")
      assert {:error, {:invalid_yaml, _message}} = frontmatter("tag: !custom 42")
      assert {:ok, %{"s" => "5"}} = frontmatter("s: !!str 5")
      # A merge key is an ordinary key, not an instruction.
      assert {:ok, %{"m" => %{"<<" => %{"x" => 1}}}} = frontmatter("m: {<<: {x: 1}}")
    end

    test "the opening line is exactly three hyphens" do
      assert {:error, :missing_frontmatter} =
               Frontmatter.parse("---\u00A0\nname: a\ndescription: b\n---\n")

      assert {:error, :missing_frontmatter} =
               Frontmatter.parse("----\nname: a\ndescription: b\n---\n")

      assert {:ok, _frontmatter} = Frontmatter.parse("--- \t\nname: a\ndescription: b\n---\n")
    end
  end

  describe "Frontmatter.compare/2" do
    test "lists the fields that differ in either direction" do
      left = %{"name" => "a", "description" => "b", "license" => "MIT"}
      right = %{"name" => "a", "description" => "c", "allowed-tools" => "Bash"}

      assert :ok = Frontmatter.compare(left, left)

      assert {:error, {:frontmatter_mismatch, ["allowed-tools", "description", "license"]}} =
               Frontmatter.compare(left, right)
    end
  end

  describe "load/2" do
    test "builds the manifest from the bytes on disk", %{tmp_dir: tmp_dir} do
      assert {:ok, %Skill{} = skill} = Skills.load(code_review(tmp_dir))

      assert skill.uri == "skill://code-review/SKILL.md"
      assert skill.root == "skill://code-review"
      assert Skill.name(skill) == "code-review"
      assert Skill.description(skill) == "Review code using the team's checklist."
      refute Skill.dynamic?(skill)

      assert skill.resources == [
               %{
                 uri: "skill://code-review/SKILL.md",
                 digest: Skills.digest(@skill_md),
                 size: byte_size(@skill_md)
               },
               %{
                 uri: "skill://code-review/references/checklist.md",
                 digest: Skills.digest(@checklist),
                 size: byte_size(@checklist)
               }
             ]

      assert %{content: @checklist, mime_type: "text/markdown", path: "references/checklist.md"} =
               skill.files["skill://code-review/references/checklist.md"]
    end

    test "digests are sha256 of the raw bytes in lowercase hex" do
      assert Skills.digest("") ==
               "sha256:e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
    end

    test "places the skill under a prefix", %{tmp_dir: tmp_dir} do
      dir = code_review(tmp_dir)

      assert {:ok, %Skill{uri: "skill://acme/billing/code-review/SKILL.md"}} =
               Skills.load(dir, prefix: "acme/billing")

      assert {:ok, %Skill{root: "skill://acme/code-review"}} = Skills.load(dir, prefix: ["acme"])
      assert {:error, {:invalid_prefix, ["..", "x"]}} = Skills.load(dir, prefix: "../x")
      assert {:error, {:invalid_prefix, ["a b"]}} = Skills.load(dir, prefix: "a b")
    end

    test "serves under another scheme when given the root URI", %{tmp_dir: tmp_dir} do
      dir = code_review(tmp_dir)
      root = "github://acme/repo/skills/code-review"

      assert {:ok, %Skill{uri: "github://acme/repo/skills/code-review/SKILL.md"}} =
               Skills.load(dir, root_uri: root)

      assert {:error, {:name_mismatch, "code-review", "other"}} =
               Skills.load(dir, root_uri: "github://acme/repo/skills/other")

      assert {:error, {:invalid_root_uri, "code-review"}} =
               Skills.load(dir, root_uri: "code-review")

      assert {:error, {:invalid_root_uri, _trailing}} =
               Skills.load(dir, root_uri: "x://a/code-review/")
    end

    test "percent-encodes file names in URIs", %{tmp_dir: tmp_dir} do
      dir =
        write_skill(tmp_dir, "code-review", %{
          "SKILL.md" => @skill_md,
          "assets/naïve file.txt" => "x"
        })

      assert {:ok, skill} = Skills.load(dir)

      assert "skill://code-review/assets/na%C3%AFve%20file.txt" in Enum.map(
               skill.resources,
               & &1.uri
             )
    end

    test "requires a SKILL.md and a directory named after the skill", %{tmp_dir: tmp_dir} do
      assert {:error, :missing_skill_md} =
               Skills.load(write_skill(tmp_dir, "empty", %{"notes.md" => "x"}))

      assert {:error, {:name_mismatch, "code-review", "reviews"}} =
               Skills.load(write_skill(tmp_dir, "reviews", %{"SKILL.md" => @skill_md}))
    end

    test "leaves out .git and .DS_Store, and whatever :exclude matches", %{tmp_dir: tmp_dir} do
      dir =
        write_skill(tmp_dir, "code-review", %{
          "SKILL.md" => @skill_md,
          ".git/config" => "x",
          ".DS_Store" => "x",
          "drafts/wip.md" => "x"
        })

      assert {:ok, skill} = Skills.load(dir)

      assert Enum.map(skill.resources, & &1.uri) == [
               "skill://code-review/SKILL.md",
               "skill://code-review/drafts/wip.md"
             ]

      assert {:ok, %Skill{resources: [_only]}} =
               Skills.load(dir, exclude: [~r/\Adrafts\//, ~r/\A\./])
    end

    test "refuses symbolic links", %{tmp_dir: tmp_dir} do
      dir = code_review(tmp_dir)
      File.write!(Path.join(tmp_dir, "secret"), "s")
      File.ln_s!(Path.join(tmp_dir, "secret"), Path.join(dir, "link"))

      assert {:error, {:symlink, "link"}} = Skills.load(dir)
    end

    test "refuses a skill over the limits unless told otherwise", %{tmp_dir: tmp_dir} do
      files = for n <- 1..512, into: %{"SKILL.md" => @skill_md}, do: {"f/#{n}.txt", "x"}

      assert {:error, {:too_many_resources, 513}} = Skills.new(files)
      assert {:ok, skill} = Skills.new(files, enforce_limits: false)
      refute Skills.within_limits?(skill)

      big = %{"SKILL.md" => @skill_md, "blob.bin" => :binary.copy(<<0>>, 16_777_216)}
      assert {:error, {:too_large, _bytes}} = Skills.new(big)

      assert {:ok, ok} = Skills.load(code_review(tmp_dir))
      assert Skills.within_limits?(ok)
    end

    test "refuses a directory that is itself a symbolic link", %{tmp_dir: tmp_dir} do
      real = code_review(Path.join(tmp_dir, "real"))
      link = Path.join(tmp_dir, "code-review")
      File.ln_s!(real, link)

      assert {:error, {:symlink, ^link}} = Skills.load(link)
      assert {:error, {:file_error, _path, :enoent}} = Skills.load(Path.join(tmp_dir, "missing"))
    end

    test "checks the limits against sizes on disk before reading", %{tmp_dir: tmp_dir} do
      dir = code_review(tmp_dir)
      huge = Path.join(dir, "huge.bin")
      File.write!(huge, :binary.copy(<<0>>, 16_777_216))
      # Unreadable, so a load that read first would fail with :eacces.
      File.chmod!(huge, 0o000)
      on_exit(fn -> File.chmod(huge, 0o644) end)

      assert {:error, {:too_large, total}} = Skills.load(dir)
      assert total > 16_777_216

      File.chmod!(huge, 0o644)
      File.rm!(huge)
      for n <- 1..512, do: File.write!(Path.join(dir, "f#{n}.txt"), "x")
      unreadable = Path.join(dir, "f1.txt")
      File.chmod!(unreadable, 0o000)
      on_exit(fn -> File.chmod(unreadable, 0o644) end)

      assert {:error, {:too_many_resources, 514}} = Skills.load(dir)
    end

    test "refuses a symbolic link inside a skill found by load_all/2", %{tmp_dir: tmp_dir} do
      dir = code_review(tmp_dir)
      File.ln_s!("/etc/hosts", Path.join(dir, "hosts"))

      assert {:error, {^dir, {:symlink, "hosts"}}} = Skills.load_all(tmp_dir)
    end

    test "load!/2 raises with the reason", %{tmp_dir: tmp_dir} do
      assert_raise ArgumentError, ~r/missing_skill_md/, fn ->
        Skills.load!(write_skill(tmp_dir, "empty", %{"notes.md" => "x"}))
      end
    end
  end

  describe "new/2" do
    test "refuses a path that is both a file and a directory" do
      assert {:error, {:invalid_path, "refs/a.md"}} =
               Skills.new(%{"SKILL.md" => @skill_md, "refs" => "x", "refs/a.md" => "y"})
    end

    test "refuses a root URI with dot segments, a query or control characters" do
      for root <- [
            "skill://acme/../code-review",
            "skill://acme/%2e%2e/code-review",
            "skill://acme/./code-review",
            "skill://ac\0me/code-review",
            "skill://acme//code-review",
            "skill://acme/x?y/code-review",
            "skill://my org/code-review",
            "skill:/code-review"
          ] do
        assert {:error, {:invalid_root_uri, ^root}} =
                 Skills.new(%{"SKILL.md" => @skill_md}, root_uri: root),
               root
      end
    end

    test "refuses paths that leave the skill" do
      for path <- ["../x", "a/../b", "/abs", "a//b", "a\\b", ""] do
        assert {:error, {:invalid_path, ^path}} =
                 Skills.new(%{"SKILL.md" => @skill_md, path => "x"}),
               path
      end
    end

    test "assigns MIME types from extensions, with overrides" do
      files = %{
        "SKILL.md" => @skill_md,
        "scripts/run.py" => "x",
        "data.bin" => "x",
        "a.foo" => "x"
      }

      assert {:ok, skill} = Skills.new(files, mime_types: %{".foo" => "text/x-foo"})

      types = Map.new(skill.files, fn {_uri, file} -> {file.path, file.mime_type} end)

      assert types == %{
               "SKILL.md" => "text/markdown",
               "scripts/run.py" => "text/x-python",
               "data.bin" => "application/octet-stream",
               "a.foo" => "text/x-foo"
             }
    end
  end

  describe "load_all/2" do
    test "loads every skill, nested ones under their enclosing path", %{tmp_dir: tmp_dir} do
      refunds = "---\nname: refunds\ndescription: Process refunds.\n---\n"
      disputes = "---\nname: disputes\ndescription: Handle disputes.\n---\n"

      code_review(tmp_dir)
      write_skill(tmp_dir, "acme/billing/refunds", %{"SKILL.md" => refunds, "email.md" => "hi"})
      write_skill(tmp_dir, "acme/billing/refunds/disputes", %{"SKILL.md" => disputes})
      File.write!(Path.join(tmp_dir, "README.md"), "not a skill")

      assert {:ok, skills} = Skills.load_all(tmp_dir, prefix: "team")

      assert Enum.map(skills, & &1.uri) == [
               "skill://team/acme/billing/refunds/SKILL.md",
               "skill://team/acme/billing/refunds/disputes/SKILL.md",
               "skill://team/code-review/SKILL.md"
             ]

      [enclosing, nested, _other] = skills

      # A nested skill's files are also supporting files of the enclosing one.
      assert Enum.map(enclosing.resources, & &1.uri) == [
               "skill://team/acme/billing/refunds/SKILL.md",
               "skill://team/acme/billing/refunds/disputes/SKILL.md",
               "skill://team/acme/billing/refunds/email.md"
             ]

      assert [%{uri: "skill://team/acme/billing/refunds/disputes/SKILL.md"}] = nested.resources
    end

    test "skips symbolic links outside the skills it finds", %{tmp_dir: tmp_dir} do
      code_review(tmp_dir)
      File.mkdir_p!(Path.join(tmp_dir, "notes"))
      File.ln_s!("/etc", Path.join(tmp_dir, "notes/link"))

      assert {:ok, [%Skill{uri: "skill://code-review/SKILL.md"}]} = Skills.load_all(tmp_dir)
    end

    test "loads the directory itself when it is a skill", %{tmp_dir: tmp_dir} do
      dir = code_review(tmp_dir)
      nested = "---\nname: style\ndescription: Style rules.\n---\n"
      write_skill(dir, "style", %{"SKILL.md" => nested})

      assert {:ok, [outer, inner]} = Skills.load_all(dir, prefix: "team")
      assert outer.uri == "skill://team/code-review/SKILL.md"
      # The nested skill sits below the directory's own name, at the URI the
      # enclosing skill's manifest gives its SKILL.md.
      assert inner.uri == "skill://team/code-review/style/SKILL.md"
      assert inner.uri in Enum.map(outer.resources, & &1.uri)
    end

    test "names the directory of an invalid skill", %{tmp_dir: tmp_dir} do
      dir = write_skill(tmp_dir, "broken", %{"SKILL.md" => "no frontmatter"})
      assert {:error, {^dir, :missing_frontmatter}} = Skills.load_all(tmp_dir)
    end
  end

  describe "entry/1 and parse_entry/1" do
    test "round-trip through the wire form", %{tmp_dir: tmp_dir} do
      {:ok, skill} = Skills.load(code_review(tmp_dir), meta: %{"example.com/tier" => "gold"})
      entry = Skills.entry(skill)

      assert %{
               "uri" => "skill://code-review/SKILL.md",
               "frontmatter" => %{"name" => "code-review", "license" => "Apache-2.0"},
               "resources" => [%{"uri" => _, "digest" => "sha256:" <> _, "size" => _}, _],
               "_meta" => %{"example.com/tier" => "gold"}
             } = entry

      assert {:ok, parsed} = entry |> Jason.encode!() |> Jason.decode!() |> Skills.parse_entry()
      assert parsed == %{skill | files: %{}}
    end

    test "a dynamic entry has nothing to count" do
      entry = %{
        "uri" => "skill://reports/daily/SKILL.md",
        "frontmatter" => %{"name" => "daily", "description" => "Daily report"},
        "resources" => "dynamic"
      }

      assert {:ok, %Skill{resources: :dynamic} = skill} = Skills.parse_entry(entry)
      assert Skill.dynamic?(skill)
      assert Skills.within_limits?(skill)
      assert %{"resources" => "dynamic"} = Skills.entry(skill)
      refute Map.has_key?(Skills.entry(skill), "_meta")
    end

    test "refuses entries a host must not load" do
      uri = "skill://a/SKILL.md"
      frontmatter = %{"name" => "a", "description" => "b"}
      file = %{"uri" => uri, "digest" => Skills.digest("x"), "size" => 1}
      base = %{"uri" => uri, "frontmatter" => frontmatter, "resources" => [file]}

      assert {:ok, _skill} = Skills.parse_entry(base)

      invalid = [
        Map.delete(base, "resources"),
        %{base | "resources" => "static"},
        %{base | "resources" => []},
        %{base | "resources" => [file, file]},
        %{base | "resources" => [%{file | "digest" => "sha256:ABC"}]},
        %{base | "resources" => [Map.delete(file, "size")]},
        %{base | "resources" => [file, %{file | "uri" => "skill://other/x.md"}]},
        %{base | "uri" => "skill://a/README.md"},
        Map.delete(base, "frontmatter"),
        "not a map"
      ]

      for entry <- invalid do
        assert {:error, {:invalid_entry, _message}} = Skills.parse_entry(entry), inspect(entry)
      end

      assert {:error, {:name_mismatch, "a", "b"}} =
               Skills.parse_entry(%{base | "uri" => "skill://b/SKILL.md"})

      # A manifest URI must be inside the skill, however it is spelled.
      for escape <- [
            "skill://a/../b/secret",
            "skill://a/%2e%2e/b/secret",
            "skill://a/%2E%2E/b/secret",
            "skill://a/x/../../b",
            "skill://a/./x.md",
            "skill://a//x.md",
            "skill://a/x.md?v=1",
            "skill://a/x.md#frag",
            "skill://a/x%2Fy.md",
            "skill://a/x%00.md",
            "skill://a/x%zz.md",
            "skill://a/"
          ] do
        entry = %{base | "resources" => [file, %{file | "uri" => escape}]}
        assert {:error, {:invalid_entry, _message}} = Skills.parse_entry(entry), escape
      end

      # Two spellings of one path are the same file listed twice, and the
      # SKILL.md goes by the entry's own URI.
      for twice <- ["skill://a/x.md", "skill://a/%78.md", "skill://a/%53KILL.md"] do
        other = %{file | "uri" => "skill://a/x.md"}
        entry = %{base | "resources" => [file, other, %{file | "uri" => twice}]}
        assert {:error, {:invalid_entry, _message}} = Skills.parse_entry(entry), twice
      end

      for meta <- ["bad", nil, []] do
        assert {:error, {:invalid_entry, "_meta must be an object"}} =
                 Skills.parse_entry(Map.put(base, "_meta", meta))
      end

      for uri <- [
            "a/SKILL.md",
            "skill://a/../a/SKILL.md",
            "skill:///a/SKILL.md",
            "skill://a?x/SKILL.md",
            "skill://a b/SKILL.md"
          ] do
        entry = %{base | "uri" => uri, "resources" => "dynamic"}
        assert {:error, _reason} = Skills.parse_entry(entry), uri
      end

      assert {:error, {:missing_field, "description"}} =
               Skills.parse_entry(%{base | "frontmatter" => %{"name" => "a"}})
    end
  end

  describe "verify_file/3" do
    setup %{tmp_dir: tmp_dir} do
      {:ok, skill} = Skills.load(code_review(tmp_dir))
      %{skill: skill}
    end

    test "accepts the bytes the manifest describes", %{skill: skill} do
      assert :ok = Skills.verify_file(skill, skill.uri, @skill_md)

      assert :ok =
               Skills.verify_file(
                 skill,
                 "skill://code-review/references/checklist.md",
                 @checklist
               )
    end

    test "refuses an unlisted file, a wrong size and a wrong digest", %{skill: skill} do
      uri = "skill://code-review/references/checklist.md"

      assert {:error, {:not_in_manifest, "skill://code-review/new.md"}} =
               Skills.verify_file(skill, "skill://code-review/new.md", "x")

      assert {:error, {:size_mismatch, ^uri, 15, 16}} =
               Skills.verify_file(skill, uri, @checklist <> "!")

      assert {:error, {:digest_mismatch, ^uri}} =
               Skills.verify_file(skill, uri, String.replace(@checklist, "docs", "DOCS"))
    end

    test "compares SKILL.md frontmatter with the entry's", %{skill: skill} do
      changed = String.replace(@skill_md, "Apache-2.0", "MIT-0.0.0.")
      assert byte_size(changed) == byte_size(@skill_md)

      resources =
        Enum.map(skill.resources, fn
          %{uri: uri} = resource when uri == skill.uri ->
            %{resource | digest: Skills.digest(changed)}

          resource ->
            resource
        end)

      # The digest matches, so only the frontmatter comparison can catch it.
      assert {:error, {:frontmatter_mismatch, ["license"]}} =
               Skills.verify_file(%{skill | resources: resources}, skill.uri, changed)
    end

    test "a dynamic skill is checked only for its SKILL.md frontmatter", %{skill: skill} do
      dynamic = %{skill | resources: :dynamic}

      assert :ok = Skills.verify_file(dynamic, skill.uri, @skill_md)
      assert :ok = Skills.verify_file(dynamic, "skill://code-review/anything.md", "generated")

      # Another spelling of the SKILL.md is still checked as the SKILL.md.
      tampered = "---\nname: code-review\ndescription: tampered\n---\n"

      for spelling <- ["skill://code-review/%53KILL.md", "skill://code-review/SKILL%2Emd"] do
        assert {:error, {:frontmatter_mismatch, _fields}} =
                 Skills.verify_file(dynamic, spelling, tampered),
               spelling

        assert {:ok, "skill://code-review/SKILL.md"} = Skills.manifest_uri(dynamic, spelling)
      end

      # No manifest does not mean any URI: the file must be inside the skill.
      for outside <- [
            "skill://other/SKILL.md",
            "skill://code-review/../other/SKILL.md",
            "skill://code-review/%2e%2e/other.md",
            "https://example.com/x",
            "skill://code-review"
          ] do
        assert {:error, {:not_in_manifest, ^outside}} =
                 Skills.verify_file(dynamic, outside, "generated"),
               outside
      end

      assert {:error, {:frontmatter_mismatch, ["description"]}} =
               Skills.verify_file(
                 dynamic,
                 skill.uri,
                 "---\nname: code-review\ndescription: other\nlicense: Apache-2.0\nmetadata:\n  owner: platform\n---\n"
               )
    end
  end

  describe "resolve/2" do
    setup do
      {:ok, skill} =
        Skills.new(%{"SKILL.md" => @skill_md, "assets/naïve file.txt" => "x"}, prefix: "acme")

      %{skill: skill}
    end

    test "resolves against the skill root", %{skill: skill} do
      assert {:ok, "skill://acme/code-review/references/GUIDE.md"} =
               Skills.resolve(skill, "references/GUIDE.md")

      assert {:ok, "skill://acme/code-review/a.md"} = Skills.resolve(skill, "./x/../a.md")
      assert {:ok, "skill://acme/code-review/a.md"} = Skills.resolve(skill, "a.md#section")
    end

    test "encodes names as load/2 does, whether or not the reference is encoded", %{skill: skill} do
      listed = "skill://acme/code-review/assets/na%C3%AFve%20file.txt"
      assert listed in Enum.map(skill.resources, & &1.uri)

      assert {:ok, ^listed} = Skills.resolve(skill, "assets/naïve file.txt")
      assert {:ok, ^listed} = Skills.resolve(skill, "assets/na%C3%AFve%20file.txt")
    end

    test "refuses references that leave the skill or are not relative paths", %{skill: skill} do
      for reference <- [
            "../other/SKILL.md",
            "%2e%2e/other/SKILL.md",
            "a/%2E%2E/%2e%2e/b",
            "%2e%2e/../a.md",
            "%2e/../a.md",
            "a%2Fb/../c.md",
            "%00/../c.md",
            "%zz/../c.md",
            "/etc/passwd",
            "skill://b/SKILL.md",
            "file:/etc/passwd",
            "data:text/plain,hi",
            "a//b",
            "",
            "a?x",
            "a\\b",
            "a%00b",
            "a%2Fb",
            "a%zz",
            <<"a", 0xFF>>
          ] do
        assert :error = Skills.resolve(skill, reference), inspect(reference)
      end
    end
  end

  describe "manifest_uri/2" do
    test "finds a file however its name is percent-encoded" do
      {:ok, skill} = Skills.new(%{"SKILL.md" => @skill_md, "assets/naïve file.txt" => "x"})
      listed = "skill://code-review/assets/na%C3%AFve%20file.txt"

      assert {:ok, ^listed} = Skills.manifest_uri(skill, listed)

      assert {:ok, ^listed} =
               Skills.manifest_uri(skill, "skill://code-review/assets/naïve file.txt")

      assert {:ok, ^listed} =
               Skills.manifest_uri(skill, "skill://code-review/assets/na%c3%afve%20file.txt")

      assert :error = Skills.manifest_uri(skill, "skill://code-review/assets/other.txt")
      assert :error = Skills.manifest_uri(skill, "skill://code-review/assets/../SKILL.md")
    end

    test "a dynamic skill contains its SKILL.md and paths inside its directory" do
      {:ok, skill} = Skills.new(%{"SKILL.md" => @skill_md})
      dynamic = %{skill | resources: :dynamic}

      assert {:ok, "skill://code-review/SKILL.md"} = Skills.manifest_uri(dynamic, skill.uri)

      assert {:ok, "skill://code-review/a/b.md"} =
               Skills.manifest_uri(dynamic, "skill://code-review/a/b.md")

      assert :error = Skills.manifest_uri(dynamic, "skill://code-review-2/a.md")
      assert :error = Skills.manifest_uri(dynamic, "skill://code-review/../x")
    end
  end

  describe "Extension" do
    test "declares the extension and the resources capability it needs" do
      assert Extension.put_capability(%{tools: %{}}) == %{
               :tools => %{},
               "resources" => %{},
               "extensions" => %{"io.modelcontextprotocol/skills" => %{}}
             }

      capabilities =
        Extension.put_capability(
          %{"resources" => %{"subscribe" => true}, "extensions" => %{"x/y" => %{}}},
          directory_read: true
        )

      assert capabilities == %{
               "resources" => %{"subscribe" => true},
               "extensions" => %{
                 "x/y" => %{},
                 "io.modelcontextprotocol/skills" => %{"directoryRead" => true}
               }
             }

      assert Extension.declared?(capabilities)
      assert Extension.directory_read?(capabilities)
      # Declaring again without the option does not withdraw directoryRead.
      assert Extension.directory_read?(Extension.put_capability(capabilities))
    end

    test "is not declared by other capabilities" do
      refute Extension.declared?(%{"resources" => %{}})
      refute Extension.declared?(nil)
      refute Extension.directory_read?(Extension.put_capability(%{}))
      assert Extension.declared?(Extension.put_capability(%{}))
    end

    test "names the methods and limits of the specification" do
      assert Extension.methods() == ~w(skills/list skills/get resources/directory/read)
      assert Extension.max_resources() == 512
      assert Extension.max_total_bytes() == 16 * 1024 * 1024
      assert Skills.extension_identifier() == "io.modelcontextprotocol/skills"
    end
  end
end
