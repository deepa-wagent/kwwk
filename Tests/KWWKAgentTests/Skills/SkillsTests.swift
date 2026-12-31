import Foundation
import Testing
@testable import KWWKAgent

@Suite("Skills")
struct SkillsTests {
    /// Create an isolated temp directory; caller is responsible for nothing —
    /// the OS reclaims temp space, and tests write under a unique subdir.
    private func makeTempDir() -> String {
        let base = NSTemporaryDirectory()
        let dir = (base as NSString).appendingPathComponent("kwwk-skills-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        return dir
    }

    private func write(_ contents: String, to path: String) {
        let parent = (path as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        try? contents.write(toFile: path, atomically: true, encoding: .utf8)
    }

    @Test("frontmatter parse extracts flat key/value pairs and trims body")
    func frontmatterParse() {
        let content = """
        ---
        name: my-skill
        description: "Does a thing"
        disable-model-invocation: false
        ---

        # Body heading

        Body text.
        """
        let (fm, body) = Skills.parseFrontmatter(content)
        #expect(fm["name"] == "my-skill")
        #expect(fm["description"] == "Does a thing")
        #expect(fm["disable-model-invocation"] == "false")
        #expect(body.hasPrefix("# Body heading"))
        #expect(body.hasSuffix("Body text."))
    }

    @Test("frontmatter parse with no fence returns whole content as body")
    func frontmatterNoFence() {
        let (fm, body) = Skills.parseFrontmatter("just a body\nmore")
        #expect(fm.isEmpty)
        #expect(body == "just a body\nmore")
    }

    @Test("discovery loads a SKILL.md from a skills directory")
    func discoverSkill() {
        let root = makeTempDir()
        let skillDir = (root as NSString).appendingPathComponent("greeter")
        let skillPath = (skillDir as NSString).appendingPathComponent("SKILL.md")
        write("""
        ---
        name: greeter
        description: Greets people warmly
        ---
        Say hello.
        """, to: skillPath)

        let (skills, diagnostics) = Skills.load(directories: [root])
        #expect(skills.count == 1)
        #expect(skills.first?.name == "greeter")
        #expect(skills.first?.description == "Greets people warmly")
        #expect(skills.first?.path == skillPath)
        #expect(skills.first?.body == "Say hello.")
        #expect(diagnostics.isEmpty)
    }

    @Test("name defaults to parent directory when frontmatter omits it")
    func nameDefaultsToParentDir() {
        let root = makeTempDir()
        let skillPath = (((root as NSString).appendingPathComponent("formatter")) as NSString)
            .appendingPathComponent("SKILL.md")
        write("""
        ---
        description: Formats code
        ---
        body
        """, to: skillPath)

        let (skills, _) = Skills.load(directories: [root])
        #expect(skills.first?.name == "formatter")
    }

    @Test("skill missing a description is skipped with a diagnostic")
    func missingDescriptionSkipped() {
        let root = makeTempDir()
        let skillPath = (((root as NSString).appendingPathComponent("broken")) as NSString)
            .appendingPathComponent("SKILL.md")
        write("""
        ---
        name: broken
        ---
        body
        """, to: skillPath)

        let (skills, diagnostics) = Skills.load(directories: [root])
        #expect(skills.isEmpty)
        #expect(diagnostics.contains { $0.code == .invalidMetadata })
    }

    @Test("missing directories are skipped silently")
    func missingDirectorySkipped() {
        let (skills, diagnostics) = Skills.load(directories: ["/no/such/dir/kwwk-test"])
        #expect(skills.isEmpty)
        #expect(diagnostics.isEmpty)
    }

    @Test("available_skills block groups standard directory skills compactly and omits body and hidden skills")
    func availableSkillsBlock() {
        let skills = [
            Skill(name: "greeter", description: "Greets people", path: "/s/greeter/SKILL.md", body: "SECRET BODY"),
            Skill(name: "helper", description: "Helps out", path: "/s/helper/SKILL.md", body: "ALSO SECRET"),
            Skill(name: "custom", description: "Standalone file", path: "/other/custom.md", body: "CUSTOM SECRET"),
            Skill(
                name: "hidden",
                description: "Hidden one",
                path: "/s/hidden/SKILL.md",
                body: "x",
                disableModelInvocation: true
            ),
        ]
        let block = Skills.availableSkillsBlock(skills)
        #expect(block.contains("<available_skills>"))
        #expect(block.contains("</available_skills>"))
        #expect(block.contains("# /s/<name>/SKILL.md"))
        #expect(block.contains("- greeter: Greets people"))
        #expect(block.contains("- helper: Helps out"))
        #expect(block.contains("- custom (/other/custom.md): Standalone file"))
        // Progressive disclosure: body must not appear.
        #expect(!block.contains("SECRET BODY"))
        #expect(!block.contains("ALSO SECRET"))
        #expect(!block.contains("CUSTOM SECRET"))
        // disableModelInvocation skills are excluded.
        #expect(!block.contains("hidden"))
        // Compact format avoids per-skill XML tags.
        #expect(!block.contains("<skill>"))
        #expect(!block.contains("<location>"))
    }

    @Test("available_skills block is empty when no visible skills")
    func emptyBlock() {
        #expect(Skills.availableSkillsBlock([]).isEmpty)
        let onlyHidden = [Skill(name: "h", description: "d", path: "/p", body: "b", disableModelInvocation: true)]
        #expect(Skills.availableSkillsBlock(onlyHidden).isEmpty)
    }

    @Test("available_skills sanitizes newlines and outer closing tags")
    func xmlEscaping() {
        let skills = [Skill(name: "a-b", description: "line1\nbreaks </available_skills> tag", path: "/p", body: "")]
        let block = Skills.availableSkillsBlock(skills)
        #expect(block.contains("line1 breaks &lt;/available_skills&gt; tag"))
        #expect(block.components(separatedBy: "</available_skills>").count == 2)
    }

    @Test("system prompt injects available_skills block when skills exist")
    func systemPromptInjection() {
        let prompt = buildSystemPrompt(SystemPromptOptions(
            cwd: "/tmp/project",
            availableSkills: [Skill(name: "greeter", description: "Greets", path: "/s/SKILL.md", body: "b")],
            date: "2024-06-15"
        ))
        #expect(prompt.contains("<available_skills>"))
        #expect(prompt.contains("- greeter (/s/SKILL.md): Greets"))
    }

    // MARK: - .gitignore honoring (pi parity)

    private func writeSkill(_ name: String, under root: String) {
        let dir = (root as NSString).appendingPathComponent(name)
        let path = (dir as NSString).appendingPathComponent("SKILL.md")
        write("""
        ---
        name: \(name)
        description: Skill named \(name)
        ---
        Body for \(name).
        """, to: path)
    }

    @Test("skill ignored by .gitignore in skills root is skipped")
    func gitignoreSkipsSkill() {
        let root = makeTempDir()
        write("hidden-skill/\n", to: (root as NSString).appendingPathComponent(".gitignore"))
        writeSkill("hidden-skill", under: root)
        writeSkill("visible", under: root)

        let (skills, _) = Skills.load(directories: [root])
        #expect(skills.map(\.name).sorted() == ["visible"])
    }

    @Test("'!' negation re-includes a skill excluded by a broader pattern")
    func ignoreNegationReincludes() {
        let root = makeTempDir()
        write("*\n!keep/\n", to: (root as NSString).appendingPathComponent(".gitignore"))
        writeSkill("keep", under: root)
        writeSkill("drop", under: root)

        let (skills, _) = Skills.load(directories: [root])
        #expect(skills.map(\.name) == ["keep"])
    }

    @Test("prefixIgnorePattern ports pi rules")
    func prefixIgnorePatternRules() {
        #expect(IgnoreMatcher.prefixIgnorePattern("\\#literal", prefix: "sub/") == "sub/#literal")
        #expect(IgnoreMatcher.prefixIgnorePattern("!/foo", prefix: "sub/") == "!sub/foo")
        #expect(IgnoreMatcher.prefixIgnorePattern("# comment", prefix: "") == nil)
        #expect(IgnoreMatcher.prefixIgnorePattern("  ", prefix: "") == nil)
        #expect(IgnoreMatcher.prefixIgnorePattern("name", prefix: "") == "name")
    }

    @Test("a *.ext pattern matches at any depth")
    func ignoreFloatingGlob() {
        let m = IgnoreMatcher()
        m.add(["*.tmp"])
        #expect(m.ignores("foo.tmp"))
        #expect(m.ignores("a/b/foo.tmp"))
        #expect(!m.ignores("foo.md"))
    }
}
